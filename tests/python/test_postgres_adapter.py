"""Unit tests (mocked psycopg v3) and optional live integration tests for PostgresAdapter."""

from __future__ import annotations

import os
import threading
import time
from types import SimpleNamespace
from typing import Any

import psycopg
import pytest
from psycopg import errors as pg_errors

from sequ_el_server.adapters.base import (
    AuthError,
    ConnectionConfig,
    ConnectionError,
    ReadOnlyViolationError,
    SqlExecutionError,
    TaskCancelledError,
)
from sequ_el_server.adapters.postgres import PostgresAdapter


class FakeTypesRegistry:
    def __init__(self, mapping: dict[int, str]) -> None:
        self._mapping = mapping

    def get(self, oid: int) -> Any:
        name = self._mapping.get(oid)
        return SimpleNamespace(name=name) if name else None


class FakeCursor:
    def __init__(self, conn: FakePgConnection) -> None:
        self._conn = conn
        self.description: list[Any] | None = None
        self._rows: list[tuple[Any, ...]] = []
        self._pos = 0
        self.closed = False

    def __enter__(self) -> FakeCursor:
        return self

    def __exit__(self, *_args: object) -> None:
        self.close()

    def execute(self, sql: str, params: Any = None) -> None:
        self._conn.executed.append((sql, params))
        if self._conn.on_execute is not None:
            self._conn.on_execute(self, sql, params)
            return
        if sql.strip().upper() == "SHOW SERVER_VERSION":
            self.description = [SimpleNamespace(name="server_version", type_code=25, null_ok=False)]
            self._rows = [("16.4",)]
            self._pos = 0
            return
        self.description = None
        self._rows = []
        self._pos = 0

    def fetchone(self) -> tuple[Any, ...] | None:
        if self._pos >= len(self._rows):
            return None
        row = self._rows[self._pos]
        self._pos += 1
        return row

    def fetchmany(self, size: int) -> list[tuple[Any, ...]]:
        chunk = self._rows[self._pos : self._pos + size]
        self._pos += len(chunk)
        return chunk

    def fetchall(self) -> list[tuple[Any, ...]]:
        chunk = self._rows[self._pos :]
        self._pos = len(self._rows)
        return chunk

    def close(self) -> None:
        self.closed = True


class FakePgConnection:
    def __init__(self, on_execute: Any = None) -> None:
        self.executed: list[tuple[str, Any]] = []
        self.on_execute = on_execute
        self.cancelled = False
        self.closed = False
        self.notice_handlers: list[Any] = []
        self.adapters = SimpleNamespace(
            types=FakeTypesRegistry(
                {
                    20: "int8",
                    25: "text",
                    1184: "timestamptz",
                    16: "bool",
                    1700: "numeric",
                    3802: "jsonb",
                }
            )
        )

    def cursor(self) -> FakeCursor:
        return FakeCursor(self)

    def cancel(self) -> None:
        self.cancelled = True

    def close(self) -> None:
        self.closed = True

    def add_notice_handler(self, fn: Any) -> None:
        self.notice_handlers.append(fn)

    def remove_notice_handler(self, fn: Any) -> None:
        if fn in self.notice_handlers:
            self.notice_handlers.remove(fn)


def test_postgres_connect_params_read_only_and_version() -> None:
    captured_kwargs: dict[str, Any] = {}
    fake_conn = FakePgConnection()

    def _connect(**kwargs: Any) -> FakePgConnection:
        captured_kwargs.update(kwargs)
        return fake_conn

    cfg = ConnectionConfig(
        conn_id="pg-ro",
        dialect="postgres",
        params={"host": "127.0.0.1", "port": 5432, "database": "analytics"},
        auth={"type": "password", "user": "analyst", "password": "pw"},
        read_only=True,
    )
    adapter = PostgresAdapter(cfg, connect_fn=_connect)
    ver = adapter.connect()
    try:
        assert ver == "PostgreSQL 16.4"
        assert captured_kwargs["host"] == "127.0.0.1"
        assert captured_kwargs["dbname"] == "analytics"
        assert captured_kwargs["user"] == "analyst"
        assert captured_kwargs["password"] == "pw"
        assert captured_kwargs["autocommit"] is True
        # Read-only session characteristic was enforced on connect
        assert any(
            "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY" in sql
            for sql, _ in fake_conn.executed
        )
    finally:
        adapter.disconnect()
    assert fake_conn.closed is True


def test_postgres_connect_auth_and_connection_errors() -> None:
    def _fail_auth(**_kwargs: Any) -> Any:
        raise psycopg.OperationalError("FATAL: password authentication failed for user")

    def _fail_net(**_kwargs: Any) -> Any:
        raise psycopg.OperationalError("connection refused")

    cfg = ConnectionConfig(conn_id="pg", dialect="postgres", params={"host": "bad"})
    with pytest.raises(AuthError):
        PostgresAdapter(cfg, connect_fn=_fail_auth).connect()
    with pytest.raises(ConnectionError):
        PostgresAdapter(cfg, connect_fn=_fail_net).connect()


def test_postgres_execute_types_limits_notices_and_line_col_error() -> None:
    def _on_exec(cur: FakeCursor, sql: str, _params: Any) -> None:
        if sql.strip().upper() == "SHOW SERVER_VERSION":
            cur.description = [SimpleNamespace(name="server_version", type_code=25, null_ok=False)]
            cur._rows = [("16.4",)]
            return
        if "BAD_SYNTAX" in sql:
            err = pg_errors.SyntaxError('syntax error at or near "BAD_SYNTAX"')
            # Simulate psycopg diag metadata
            err._diag = SimpleNamespace(  # type: ignore[attr-defined]
                message_primary='syntax error at or near "BAD_SYNTAX"',
                sqlstate="42601",
                statement_position="12",
                message_detail=None,
                message_hint="Check SQL syntax",
            )
            # Patch diag property via subclass instance
            class _DiagErr(pg_errors.SyntaxError):
                sqlstate = "42601"

                @property
                def diag(self) -> Any:
                    return SimpleNamespace(
                        message_primary='syntax error at or near "BAD_SYNTAX"',
                        sqlstate="42601",
                        statement_position="12",
                        message_detail=None,
                        message_hint="Check SQL syntax",
                    )

            raise _DiagErr('syntax error at or near "BAD_SYNTAX"')

        # Emit a Postgres NOTICE
        for handler in cur._conn.notice_handlers:
            handler(SimpleNamespace(message_primary="NOTICE: sample warning"))
        cur.description = [
            SimpleNamespace(name="id", type_code=20, null_ok=False),
            SimpleNamespace(name="payload", type_code=3802, null_ok=True),
        ]
        cur._rows = [(1, {"k": "v"}), (2, None), (3, {"x": 1})]
        cur._pos = 0

    fake_conn = FakePgConnection(on_execute=_on_exec)
    adapter = PostgresAdapter(
        ConnectionConfig(conn_id="pg", dialect="postgres"),
        connect_fn=lambda **_kw: fake_conn,
    )
    adapter.connect()
    try:
        res = adapter.execute("SELECT id, payload FROM events", limit=2)
        assert res.row_count == 2
        assert res.has_more is True
        assert [c.kind for c in res.columns] == ["int", "json"]
        assert [c.raw_type for c in res.columns] == ["int8", "jsonb"]
        assert res.warnings == ["NOTICE: sample warning"]

        with pytest.raises(SqlExecutionError) as exc_info:
            adapter.execute("SELECT 1,\n  BAD_SYNTAX")
        assert exc_info.value.data["line"] == 2
        assert exc_info.value.data["column"] == 2
        assert exc_info.value.data["sqlstate"] == "42601"
        assert exc_info.value.data["hint"] == "Check SQL syntax"
    finally:
        adapter.disconnect()


def test_postgres_read_only_and_cancel() -> None:
    def _on_exec(cur: FakeCursor, sql: str, _params: Any) -> None:
        if sql.strip().upper() == "SHOW SERVER_VERSION":
            cur.description = [SimpleNamespace(name="server_version", type_code=25, null_ok=False)]
            cur._rows = [("16.4",)]
            return
        if "SET SESSION CHARACTERISTICS" in sql:
            return
        if "CALL_MUTATING_FN" in sql:
            raise pg_errors.ReadOnlySqlTransaction(
                "cannot execute INSERT in a read-only transaction"
            )
        if "PG_SLEEP" in sql:
            raise pg_errors.QueryCanceled("canceling statement due to user request")

    fake_conn = FakePgConnection(on_execute=_on_exec)
    adapter = PostgresAdapter(
        ConnectionConfig(conn_id="pg-ro", dialect="postgres", read_only=True),
        connect_fn=lambda **_kw: fake_conn,
    )
    adapter.connect()
    try:
        # Pre-flight guardrail blocks DROP/DELETE before touching DB
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("DROP TABLE events")
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("WITH x AS (SELECT 1) DELETE FROM events")

        # Server-side ReadOnlySqlTransaction also maps cleanly to ReadOnlyViolationError
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("SELECT CALL_MUTATING_FN()")

        # Native cancel_active() calls conn.cancel() and QueryCanceled -> TaskCancelledError
        assert adapter.cancel_active() is True
        assert fake_conn.cancelled is True
        with pytest.raises(TaskCancelledError):
            adapter.execute("SELECT PG_SLEEP(10)")
    finally:
        adapter.disconnect()


def test_postgres_pg_catalog_introspection() -> None:
    def _on_exec(cur: FakeCursor, sql: str, _params: Any) -> None:
        if "FROM pg_catalog.pg_class" in sql and "UNION ALL" in sql:
            cur._rows = [
                ("column", "public", "users", "r", "id", "bigint", False, 1),
                ("column", "public", "users", "r", "email", "character varying(255)", True, 2),
                ("column", "analytics", "active_users", "v", "id", "bigint", True, 1),
                ("function", "public", "calc_total", "f", "integer, numeric", "numeric", True, 0),
            ]
        cur._pos = 0

    fake_conn = FakePgConnection(on_execute=_on_exec)
    adapter = PostgresAdapter(
        ConnectionConfig(
            conn_id="pg",
            dialect="postgres",
            schemas=["public", "analytics"],
        ),
        connect_fn=lambda **_kw: fake_conn,
    )
    tree = adapter.introspect_schema()
    # Single DB round-trip populates tables, views, columns, and functions
    assert len(fake_conn.executed) == 1
    assert "public" in tree
    assert "analytics" in tree
    assert len(tree["public"]["tables"]["users"]) == 2
    assert tree["public"]["tables"]["users"][0]["kind"] == "int"
    assert tree["public"]["tables"]["users"][0]["nullable"] is False
    assert tree["public"]["tables"]["users"][1]["kind"] == "string"
    assert "active_users" in tree["analytics"]["views"]
    assert tree["public"]["functions"] == [
        {"name": "calc_total", "arguments": "integer, numeric", "return_type": "numeric"}
    ]
    # Verify allowlist parameter was passed to the bulk pg_catalog query
    assert fake_conn.executed[0][1] == (["public", "analytics"], ["public", "analytics"])


PG_DSN = os.environ.get("SEQU_EL_TEST_PG_DSN")


@pytest.mark.skipif(not PG_DSN, reason="SEQU_EL_TEST_PG_DSN not set")
def test_postgres_live_integration() -> None:
    assert PG_DSN is not None
    adapter = PostgresAdapter(
        ConnectionConfig(
            conn_id="live-pg",
            dialect="postgres",
            params={"dsn": PG_DSN},
            read_only=True,
        )
    )
    version = adapter.connect()
    try:
        assert version.startswith("PostgreSQL ")
        res = adapter.execute("SELECT generate_series(1, 10) AS n", limit=5)
        assert res.row_count == 5
        assert res.has_more is True
        assert res.columns[0].kind == "int"

        # Read-only blocks DDL/DML
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("CREATE TEMP TABLE should_fail(id int)")

        # Syntax error includes line/column
        with pytest.raises(SqlExecutionError) as err_info:
            adapter.execute("SELECT 1,\n  FROM")
        assert err_info.value.data.get("line") == 2

        # Native cancel interrupts pg_sleep
        cancel_ev = threading.Event()
        t = threading.Timer(0.15, lambda: (cancel_ev.set(), adapter.cancel_active()))
        t.start()
        t0 = time.monotonic()
        try:
            with pytest.raises(TaskCancelledError):
                adapter.execute("SELECT pg_sleep(5)", cancel_event=cancel_ev)
        finally:
            t.cancel()
        assert (time.monotonic() - t0) < 2.0

        # Introspection runs cleanly
        schema_tree = adapter.introspect_schema(schemas=["public"])
        assert isinstance(schema_tree, dict)
    finally:
        adapter.disconnect()
