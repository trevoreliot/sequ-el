"""Unit tests (mocked python-oracledb thin mode) and optional live hook for OracleAdapter."""

from __future__ import annotations

import datetime
import os
from decimal import Decimal
from types import SimpleNamespace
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
from sequ_el_server.adapters.oracle import OracleAdapter, _strip_oracle_trailing_semicolon


class FakeOraErrorObj:
    def __init__(self, code: int, message: str, offset: int = 0) -> None:
        self.code = code
        self.message = message
        self.offset = offset

    def __str__(self) -> str:
        return self.message


class FakeOracleError(Exception):
    pass


class FakeClob:
    type = SimpleNamespace(name="DB_TYPE_CLOB")

    def __init__(self, text: str) -> None:
        self._text = text
        self.read_calls: list[tuple[int | None, int | None]] = []

    def read(self, offset: int = 1, amount: int | None = None) -> str:
        self.read_calls.append((offset, amount))
        start = max(0, offset - 1)
        if amount is None:
            return self._text[start:]
        return self._text[start : start + amount]

    def size(self) -> int:
        return len(self._text)


class FakeBlob:
    type = SimpleNamespace(name="DB_TYPE_BLOB")

    def __init__(self, data: bytes) -> None:
        self._data = data
        self.was_read = False

    def size(self) -> int:
        return len(self._data)

    def read(self) -> bytes:
        self.was_read = True
        return self._data


class FakeOracleCursor:
    def __init__(self, conn: FakeOracleConnection) -> None:
        self._conn = conn
        self.description: list[tuple[Any, ...]] | None = None
        self._rows: list[tuple[Any, ...]] = []
        self._pos = 0
        self.closed = False

    def execute(self, sql: str, params: Any = None) -> None:
        self._conn.executed.append((sql, params))
        if self._conn.on_execute is not None:
            self._conn.on_execute(self, sql, params)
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


class FakeOracleConnection:
    def __init__(self, on_execute: Any = None, version: str = "23.5.0.24.07") -> None:
        self.version = version
        self.autocommit = False
        self.executed: list[tuple[str, Any]] = []
        self.on_execute = on_execute
        self.cancelled = False
        self.rollbacks = 0
        self.closed = False

    def cursor(self) -> FakeOracleCursor:
        return FakeOracleCursor(self)

    def cancel(self) -> None:
        self.cancelled = True

    def rollback(self) -> None:
        self.rollbacks += 1

    def close(self) -> None:
        self.closed = True


def test_strip_oracle_trailing_semicolon() -> None:
    assert _strip_oracle_trailing_semicolon("SELECT 1 FROM DUAL;") == "SELECT 1 FROM DUAL"
    assert _strip_oracle_trailing_semicolon("BEGIN NULL; END;") == "BEGIN NULL; END;"
    assert (
        _strip_oracle_trailing_semicolon("DECLARE x NUMBER; BEGIN x := 1; END;")
        == "DECLARE x NUMBER; BEGIN x := 1; END;"
    )


def test_oracle_connect_thin_mode_kwargs() -> None:
    captured: dict[str, Any] = {}
    fake_conn = FakeOracleConnection()

    def _connect(**kwargs: Any) -> FakeOracleConnection:
        captured.update(kwargs)
        return fake_conn

    cfg = ConnectionConfig(
        conn_id="ora-prod",
        dialect="oracle",
        params={"host": "ora.internal", "port": 1521, "service_name": "ORCLPDB1"},
        auth={"type": "password", "user": "analytics", "password": "secret"},
        read_only=True,
    )
    adapter = OracleAdapter(cfg, connect_fn=_connect)
    ver = adapter.connect()
    try:
        assert ver == "Oracle 23.5.0.24.07"
        assert captured["dsn"] == "ora.internal:1521/ORCLPDB1"
        assert captured["user"] == "analytics"
        assert captured["password"] == "secret"
        assert fake_conn.autocommit is False
    finally:
        adapter.disconnect()
    assert fake_conn.closed is True


def test_oracle_execute_clob_blob_number_date_and_truncation() -> None:
    big_clob = FakeClob("A" * 100)
    big_blob = FakeBlob(b"\x01\x02\x03\x04\x05")

    def _on_exec(cur: FakeOracleCursor, sql: str, _params: Any) -> None:
        if sql == "SET TRANSACTION READ ONLY":
            return
        cur.description = [
            ("ID", SimpleNamespace(name="DB_TYPE_NUMBER"), 11, None, 10, 0, False),
            ("PRICE", SimpleNamespace(name="DB_TYPE_NUMBER"), 20, None, 18, 4, True),
            ("CREATED_DT", SimpleNamespace(name="DB_TYPE_DATE"), 23, None, 0, 0, False),
            ("BODY", SimpleNamespace(name="DB_TYPE_CLOB"), None, None, 0, 0, True),
            ("RAW_DATA", SimpleNamespace(name="DB_TYPE_BLOB"), None, None, 0, 0, True),
        ]
        cur._rows = [
            (
                101,
                Decimal("1234.56"),
                datetime.datetime(2026, 12, 11, 8, 30, 0),
                big_clob,
                big_blob,
            ),
            (
                102,
                Decimal("9999999999999999.1234"),
                datetime.datetime(2026, 12, 11, 9, 0, 0),
                None,
                None,
            ),
            (103, Decimal("0"), datetime.datetime(2026, 12, 11, 10, 0, 0), None, None),
        ]
        cur._pos = 0

    fake_conn = FakeOracleConnection(on_execute=_on_exec)
    adapter = OracleAdapter(
        ConnectionConfig(conn_id="ora", dialect="oracle"),
        connect_fn=lambda **_kw: fake_conn,
    )
    adapter.connect()
    try:
        res = adapter.execute("SELECT * FROM ORDERS;", limit=2, max_cell_chars=30)
        assert res.row_count == 2
        assert res.has_more is True
        # Trailing semicolon stripped on SELECT
        assert fake_conn.executed[-1][0] == "SELECT * FROM ORDERS"

        assert [(c.name, c.raw_type, c.kind) for c in res.columns] == [
            ("ID", "NUMBER(10,0)", "int"),
            ("PRICE", "NUMBER(18,4)", "decimal"),
            ("CREATED_DT", "DATE", "date"),
            ("BODY", "CLOB", "string"),
            ("RAW_DATA", "BLOB", "binary"),
        ]
        # CLOB read bounded to max_cell_chars + 1 and recorded in truncated_cells
        assert big_clob.read_calls == [(1, 31)]
        assert res.rows[0][3] == "A" * 30
        assert [0, 3] in res.truncated_cells
        # BLOB preview uses size() without reading full payload
        assert big_blob.was_read is False
        assert res.rows[0][4] == "<binary 5 B>"
        # NUMBER exact vs high-precision string
        assert res.rows[0][1] == 1234.56
        assert res.rows[1][1] == "9999999999999999.1234"
        assert res.rows[0][2] == "2026-12-11T08:30:00"
    finally:
        adapter.disconnect()


def test_oracle_readonly_guard_cancel_and_error_offset() -> None:
    def _on_exec(cur: FakeOracleCursor, sql: str, _params: Any) -> None:
        if sql == "SET TRANSACTION READ ONLY":
            return
        if "RO_PROC" in sql:
            raise FakeOracleError(
                FakeOraErrorObj(
                    1456,
                    "ORA-01456: may not perform insert/delete/update "
                    "inside a READ ONLY transaction",
                )
            )
        if "SLOW_FN" in sql:
            raise FakeOracleError(
                FakeOraErrorObj(1013, "ORA-01013: user requested cancel of current operation")
            )
        if "NO_SUCH_TBL" in sql:
            raise FakeOracleError(
                FakeOraErrorObj(942, "ORA-00942: table or view does not exist", offset=16)
            )
        cur.description = [("N", SimpleNamespace(name="DB_TYPE_NUMBER"), 10, None, 10, 0, False)]
        cur._rows = [(1,)]
        cur._pos = 0

    fake_conn = FakeOracleConnection(on_execute=_on_exec)
    adapter = OracleAdapter(
        ConnectionConfig(conn_id="ora-ro", dialect="oracle", read_only=True),
        connect_fn=lambda **_kw: fake_conn,
    )
    adapter.connect()
    try:
        # Read executes inside SET TRANSACTION READ ONLY and rolls back cleanly
        res = adapter.execute("SELECT 1 FROM DUAL")
        assert res.rows == [[1]]
        assert any(sql == "SET TRANSACTION READ ONLY" for sql, _ in fake_conn.executed)
        assert fake_conn.rollbacks >= 1

        # Pre-flight guardrail blocks DROP / DELETE
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("DROP TABLE ORDERS")
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("DELETE FROM ORDERS")

        # Server-side ORA-01456 maps to ReadOnlyViolationError
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("SELECT RO_PROC() FROM DUAL")

        # Native conn.cancel() + ORA-01013 -> TaskCancelledError
        assert adapter.cancel_active() is True
        assert fake_conn.cancelled is True
        with pytest.raises(TaskCancelledError):
            adapter.execute("SELECT SLOW_FN() FROM DUAL")

        # ORA-00942 offset converts to 1-based line/column
        with pytest.raises(SqlExecutionError) as err_info:
            adapter.execute("SELECT *\n  FROM NO_SUCH_TBL")
        assert err_info.value.data["ora_code"] == "ORA-00942"
        assert err_info.value.data["line"] == 2
        assert err_info.value.data["column"] == 8
    finally:
        adapter.disconnect()

    # Auth and connection errors on connect
    cfg = ConnectionConfig(conn_id="ora-err", dialect="oracle", params={"dsn": "bad:1521/orcl"})
    with pytest.raises(AuthError):
        OracleAdapter(
            cfg,
            connect_fn=lambda **_kw: (_ for _ in ()).throw(
                FakeOracleError(FakeOraErrorObj(1017, "ORA-01017: invalid username/password"))
            ),
        ).connect()
    with pytest.raises(ConnectionError):
        OracleAdapter(
            cfg,
            connect_fn=lambda **_kw: (_ for _ in ()).throw(
                FakeOracleError(FakeOraErrorObj(12541, "ORA-12541: TNS:no listener"))
            ),
        ).connect()


def test_oracle_all_objects_introspection_and_export_stream() -> None:
    export_clob = FakeClob("full clob payload")

    def _on_exec(cur: FakeOracleCursor, sql: str, _params: Any) -> None:
        if sql == "SET TRANSACTION READ ONLY":
            return
        if "FROM ALL_OBJECTS" in sql:
            cur._rows = [
                ("column", "FINANCE", "LEDGER", "TABLE", "ID", "NUMBER(10,0)", "N", 1),
                ("column", "FINANCE", "LEDGER", "TABLE", "MEMO", "CLOB", "Y", 2),
                ("column", "FINANCE", "V_BALANCES", "VIEW", "AS_OF", "DATE", "Y", 1),
                ("function", "FINANCE", "CALC_FX", "FUNCTION", "", "FUNCTION", "Y", 0),
            ]
            cur._pos = 0
            return
        cur.description = [
            ("ID", SimpleNamespace(name="DB_TYPE_NUMBER"), 10, None, 10, 0, False),
            ("MEMO", SimpleNamespace(name="DB_TYPE_CLOB"), None, None, 0, 0, True),
        ]
        cur._rows = [(1, export_clob)]
        cur._pos = 0

    connections: list[FakeOracleConnection] = []

    def _connect(**_kw: Any) -> FakeOracleConnection:
        c = FakeOracleConnection(on_execute=_on_exec)
        connections.append(c)
        return c

    adapter = OracleAdapter(
        ConnectionConfig(
            conn_id="ora",
            dialect="oracle",
            schemas=["finance"],
            read_only=True,
        ),
        connect_fn=_connect,
    )
    adapter.connect()
    try:
        tree = adapter.introspect_schema()
        worker = connections[-1]
        assert worker.closed is True
        assert len(worker.executed) == 1
        assert worker.executed[0][1] == {"s0": "FINANCE"}

        assert tree["FINANCE"]["tables"]["LEDGER"] == [
            {"name": "ID", "raw_type": "NUMBER(10,0)", "kind": "decimal", "nullable": False},
            {"name": "MEMO", "raw_type": "CLOB", "kind": "string", "nullable": True},
        ]
        assert tree["FINANCE"]["views"]["V_BALANCES"][0]["kind"] == "date"
        assert tree["FINANCE"]["functions"][0]["name"] == "CALC_FX"

        # Streaming export materializes full CLOB on a short-lived worker connection
        with adapter.open_export_stream("SELECT ID, MEMO FROM FINANCE.LEDGER;") as (cols, batches):
            assert [c.name for c in cols] == ["ID", "MEMO"]
            rows = [r for batch in batches for r in batch]
            assert rows == [(1, "full clob payload")]
        assert connections[-1].closed is True
    finally:
        adapter.disconnect()


ORACLE_DSN = os.environ.get("SEQU_EL_TEST_ORACLE_DSN")


@pytest.mark.skipif(not ORACLE_DSN, reason="SEQU_EL_TEST_ORACLE_DSN not set")
def test_oracle_live_integration() -> None:
    assert ORACLE_DSN is not None
    adapter = OracleAdapter(
        ConnectionConfig(
            conn_id="live-oracle",
            dialect="oracle",
            params={"dsn": ORACLE_DSN},
            auth={
                "type": "password",
                "user": os.environ.get("SEQU_EL_TEST_ORACLE_USER", ""),
                "password": os.environ.get("SEQU_EL_TEST_ORACLE_PASSWORD", ""),
            },
            read_only=True,
        )
    )
    version = adapter.connect()
    try:
        assert version.startswith("Oracle ")
        res = adapter.execute("SELECT 1 AS n, SYSDATE AS dt, TO_CLOB('hello') AS txt FROM DUAL")
        assert res.row_count == 1
        assert res.rows[0][0] == 1
        assert res.rows[0][2] == "hello"
    finally:
        adapter.disconnect()
