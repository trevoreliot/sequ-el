"""Unit tests (mocked pyodbc) and optional live integration hook for MSSQLAdapter."""

from __future__ import annotations

import datetime
import os
import struct
import threading
import uuid
from decimal import Decimal
from typing import Any

import pytest

from sequ_el_server.adapters.base import (
    AuthError,
    ConnectionConfig,
    ConnectionError,
    ReadOnlyViolationError,
    SqlExecutionError,
    TaskCancelledError,
)
from sequ_el_server.adapters.mssql import (
    SQL_SS_TIMESTAMPOFFSET,
    MSSQLAdapter,
    decode_datetimeoffset,
)


class FakeOdbcError(Exception):
    """Mimics pyodbc.Error(sqlstate, message)."""


class FakePyodbcCursor:
    def __init__(self, conn: FakePyodbcConnection) -> None:
        self._conn = conn
        self.description: list[tuple[Any, ...]] | None = None
        self._rows: list[tuple[Any, ...]] = []
        self._pos = 0
        self.cancelled = False
        self.closed = False

    def execute(self, sql: str, params: Any = None) -> None:
        self._conn.executed.append((sql, params))
        if self._conn.on_execute is not None:
            self._conn.on_execute(self, sql, params)
            return
        if "SERVERPROPERTY" in sql:
            self.description = [("ver", str, None, 128, 128, 0, False)]
            self._rows = [("16.0.4135.4",)]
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

    def cancel(self) -> None:
        self.cancelled = True
        self._conn.cancel_calls += 1

    def close(self) -> None:
        self.closed = True


class FakePyodbcConnection:
    def __init__(self, on_execute: Any = None) -> None:
        self.executed: list[tuple[str, Any]] = []
        self.on_execute = on_execute
        self.converters: dict[int, Any] = {}
        self.cancel_calls = 0
        self.closed = False

    def add_output_converter(self, sqltype: int, func: Any) -> None:
        self.converters[sqltype] = func

    def cursor(self) -> FakePyodbcCursor:
        return FakePyodbcCursor(self)

    def close(self) -> None:
        self.closed = True


def test_decode_datetimeoffset_binary_struct() -> None:
    # 2026-12-10 14:30:45.123456 -08:00
    packed = struct.pack("<6hI2h", 2026, 12, 10, 14, 30, 45, 123_456_000, -8, 0)
    dt = decode_datetimeoffset(packed)
    assert dt.year == 2026
    assert dt.month == 12
    assert dt.day == 10
    assert dt.hour == 14
    assert dt.minute == 30
    assert dt.second == 45
    assert dt.microsecond == 123456
    assert dt.isoformat() == "2026-12-10T14:30:45.123456-08:00"


def test_mssql_connect_driver18_conn_string_and_readonly_intent() -> None:
    captured: dict[str, Any] = {}
    fake_conn = FakePyodbcConnection()

    def _connect(conn_str: str, **kwargs: Any) -> FakePyodbcConnection:
        captured["conn_str"] = conn_str
        captured["kwargs"] = kwargs
        return fake_conn

    cfg = ConnectionConfig(
        conn_id="sql-prod",
        dialect="mssql",
        params={
            "host": "sql.internal",
            "port": 1433,
            "database": "warehouse",
            "trust_server_certificate": False,
            "timeout": 15,
        },
        auth={"type": "password", "user": "analyst", "password": "p;w}secret"},
        read_only=True,
    )
    adapter = MSSQLAdapter(cfg, connect_fn=_connect)
    ver = adapter.connect()
    try:
        assert ver == "MSSQL 16.0.4135.4"
        cs = captured["conn_str"]
        assert "DRIVER={ODBC Driver 18 for SQL Server}" in cs
        assert "SERVER=sql.internal,1433" in cs
        assert "DATABASE=warehouse" in cs
        assert "Encrypt=yes" in cs
        assert "TrustServerCertificate=no" in cs
        assert "ApplicationIntent=ReadOnly" in cs
        assert "UID=analyst" in cs
        assert "PWD={p;w}}secret}" in cs
        assert captured["kwargs"] == {"autocommit": True, "timeout": 15}
        assert SQL_SS_TIMESTAMPOFFSET in fake_conn.converters
    finally:
        adapter.disconnect()
    assert fake_conn.closed is True


def test_mssql_execute_type_normalization_and_limits() -> None:
    uid1 = uuid.UUID("12345678-1234-5678-1234-567812345678")
    uid2 = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    def _on_exec(cur: FakePyodbcCursor, sql: str, _params: Any) -> None:
        if "SERVERPROPERTY" in sql:
            cur.description = [("ver", str, None, 128, 128, 0, False)]
            cur._rows = [("16.0.1000.6",)]
            return
        cur.description = [
            ("id", int, None, 8, 19, 0, False),
            ("guid_obj", uuid.UUID, None, 16, 36, 0, False),
            ("guid_str", str, None, 36, 36, 0, True),
            ("amount", Decimal, None, 19, 18, 4, True),
            ("created_at", datetime.datetime, None, 27, 27, 7, False),
            ("active", bool, None, 1, 1, 0, False),
            ("raw", bytes, None, 16, 16, 0, True),
        ]
        cur._rows = [
            (
                1,
                uid1,
                uid2,
                Decimal("123.45"),
                datetime.datetime(2026, 12, 10, 9, 15, 0, 123456),
                True,
                b"\x01\x02\x03",
            ),
            (
                2,
                uid1,
                None,
                Decimal("1234567890123456.7890"),
                datetime.datetime(2026, 12, 10, 10, 0, 0),
                False,
                None,
            ),
            (3, uid1, uid2, Decimal("0.00"), datetime.datetime(2026, 12, 10, 11, 0, 0), True, None),
        ]
        cur._pos = 0

    fake_conn = FakePyodbcConnection(on_execute=_on_exec)
    adapter = MSSQLAdapter(
        ConnectionConfig(conn_id="ms", dialect="mssql"),
        connect_fn=lambda _cs, **_kw: fake_conn,
    )
    adapter.connect()
    try:
        res = adapter.execute("SELECT * FROM dbo.orders", limit=2)
        assert res.row_count == 2
        assert res.has_more is True
        assert [(c.name, c.raw_type, c.kind) for c in res.columns] == [
            ("id", "bigint", "int"),
            ("guid_obj", "uniqueidentifier", "string"),
            ("guid_str", "uniqueidentifier", "string"),
            ("amount", "decimal(18,4)", "decimal"),
            ("created_at", "datetime2", "datetime"),
            ("active", "bit", "bool"),
            ("raw", "varbinary", "binary"),
        ]
        assert res.rows[0] == [
            1,
            str(uid1),
            uid2,
            123.45,
            "2026-12-10T09:15:00.123456",
            True,
            "<binary 3 B>",
        ]
        # High-precision Decimal (> 15 sig digits) preserved as exact string
        assert res.rows[1][3] == "1234567890123456.7890"
        assert res.rows[1][2] is None
    finally:
        adapter.disconnect()


def test_mssql_cancel_readonly_and_error_mapping() -> None:
    started = threading.Event()
    proceed = threading.Event()

    def _on_exec(cur: FakePyodbcCursor, sql: str, _params: Any) -> None:
        if "SERVERPROPERTY" in sql:
            cur.description = [("ver", str, None, 128, 128, 0, False)]
            cur._rows = [("16.0.1000.6",)]
            return
        if "WAITFOR" in sql:
            started.set()
            proceed.wait(timeout=2.0)
            raise FakeOdbcError("HY008", "[ODBC Driver 18] Operation canceled")
        if "BAD_SQL" in sql:
            raise FakeOdbcError(
                "42000",
                "[SQL Server] Incorrect syntax near 'BAD_SQL'. (102) (Line 3)",
            )
        if "READONLY_PROC" in sql:
            raise FakeOdbcError(
                "42000",
                "[SQL Server] Failed to update database 'wh' because "
                "the database is read-only. (3906)",
            )

    fake_conn = FakePyodbcConnection(on_execute=_on_exec)
    adapter = MSSQLAdapter(
        ConnectionConfig(conn_id="ms-ro", dialect="mssql", read_only=True),
        connect_fn=lambda _cs, **_kw: fake_conn,
    )
    adapter.connect()
    try:
        # Pre-flight guardrail blocks DROP/DELETE on read-only connection
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("DROP TABLE dbo.orders")
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("WITH cte AS (SELECT 1) DELETE FROM dbo.orders")

        # Server-side read-only database error maps to ReadOnlyViolationError
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("SELECT READONLY_PROC()")

        # Syntax error extracts SQLSTATE and Line number
        with pytest.raises(SqlExecutionError) as err_info:
            adapter.execute("SELECT 1\n\nBAD_SQL")
        assert err_info.value.data["sqlstate"] == "42000"
        assert err_info.value.data["line"] == 3

        # cursor.cancel() invoked from another thread cancels active query
        cancel_ev = threading.Event()

        def _canceller() -> None:
            assert started.wait(timeout=2.0)
            cancel_ev.set()
            assert adapter.cancel_active() is True
            proceed.set()

        t = threading.Thread(target=_canceller)
        t.start()
        try:
            with pytest.raises(TaskCancelledError):
                adapter.execute("WAITFOR DELAY '00:00:10'", cancel_event=cancel_ev)
        finally:
            t.join(timeout=2.0)
        assert fake_conn.cancel_calls == 1
    finally:
        adapter.disconnect()

    # Connect-time auth and network errors
    cfg = ConnectionConfig(conn_id="ms-err", dialect="mssql", params={"host": "bad"})
    with pytest.raises(AuthError):
        MSSQLAdapter(
            cfg,
            connect_fn=lambda *_a, **_kw: (_ for _ in ()).throw(
                FakeOdbcError("28000", "Login failed for user 'analyst'. (18456)")
            ),
        ).connect()
    with pytest.raises(ConnectionError):
        MSSQLAdapter(
            cfg,
            connect_fn=lambda *_a, **_kw: (_ for _ in ()).throw(
                FakeOdbcError("08001", "TCP Provider: server was not found")
            ),
        ).connect()


def test_mssql_sys_catalog_introspection_and_export_stream() -> None:
    def _on_exec(cur: FakePyodbcCursor, sql: str, _params: Any) -> None:
        if "SERVERPROPERTY" in sql:
            cur.description = [("ver", str, None, 128, 128, 0, False)]
            cur._rows = [("16.0.1000.6",)]
            return
        if "FROM sys.objects" in sql:
            cur._rows = [
                ("column", "dbo", "orders", "U", "order_id", "uniqueidentifier", 0, 1),
                ("column", "dbo", "orders", "U", "total", "decimal(18,2)", 1, 2),
                ("column", "analytics", "v_daily", "V", "day", "datetime2(7)", 0, 1),
                ("function", "dbo", "fn_calc", "FN", "", "SQL_SCALAR_FUNCTION", 1, 0),
            ]
            cur._pos = 0
            return
        cur.description = [("id", int, None, 8, 19, 0, False)]
        cur._rows = [(1,), (2,), (3,)]
        cur._pos = 0

    connections: list[FakePyodbcConnection] = []

    def _connect(_cs: str, **_kw: Any) -> FakePyodbcConnection:
        c = FakePyodbcConnection(on_execute=_on_exec)
        connections.append(c)
        return c

    adapter = MSSQLAdapter(
        ConnectionConfig(conn_id="ms", dialect="mssql", schemas=["dbo", "analytics"]),
        connect_fn=_connect,
    )
    adapter.connect()
    try:
        tree = adapter.introspect_schema()
        # Dedicated short-lived worker opened & closed, single round-trip query
        worker = connections[-1]
        assert worker.closed is True
        assert len(worker.executed) == 1
        assert worker.executed[0][1] == ["dbo", "analytics", "dbo", "analytics"]

        assert tree["dbo"]["tables"]["orders"] == [
            {
                "name": "order_id",
                "raw_type": "uniqueidentifier",
                "kind": "string",
                "nullable": False,
            },
            {"name": "total", "raw_type": "decimal(18,2)", "kind": "decimal", "nullable": True},
        ]
        assert tree["analytics"]["views"]["v_daily"][0]["kind"] == "datetime"
        assert tree["dbo"]["functions"][0]["name"] == "fn_calc"

        # Streaming export runs on a dedicated worker connection
        with adapter.open_export_stream(
            "SELECT id FROM dbo.orders", batch_size=2
        ) as (cols, batches):
            assert [c.name for c in cols] == ["id"]
            collected = [row for batch in batches for row in batch]
            assert collected == [(1,), (2,), (3,)]
        assert connections[-1].closed is True
    finally:
        adapter.disconnect()


MSSQL_DSN = os.environ.get("SEQU_EL_TEST_MSSQL_DSN")


@pytest.mark.skipif(not MSSQL_DSN, reason="SEQU_EL_TEST_MSSQL_DSN not set")
def test_mssql_live_integration() -> None:
    assert MSSQL_DSN is not None
    adapter = MSSQLAdapter(
        ConnectionConfig(
            conn_id="live-mssql",
            dialect="mssql",
            params={"dsn": MSSQL_DSN},
            read_only=True,
        )
    )
    version = adapter.connect()
    try:
        assert version.startswith("MSSQL ")
        res = adapter.execute("SELECT 1 AS n, SYSDATETIMEOFFSET() AS ts, NEWID() AS uid")
        assert res.row_count == 1
        assert [c.kind for c in res.columns] == ["int", "datetime", "string"]
        schema_tree = adapter.introspect_schema(schemas=["dbo"])
        assert isinstance(schema_tree, dict)
    finally:
        adapter.disconnect()
