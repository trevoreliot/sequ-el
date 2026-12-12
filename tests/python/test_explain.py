"""Tests for dialect-aware query/explain across SQLite, Postgres, MSSQL, and Oracle."""

from __future__ import annotations

from pathlib import Path
from types import SimpleNamespace
from typing import Any

import pytest

from conftest import SubprocessRpcClient
from sequ_el_server.adapters.base import ConnectionConfig, ReadOnlyViolationError
from sequ_el_server.adapters.mssql import MSSQLAdapter
from sequ_el_server.adapters.oracle import OracleAdapter
from sequ_el_server.adapters.postgres import PostgresAdapter


def test_rpc_sqlite_explain_estimate_and_analyze(
    rpc_client: SubprocessRpcClient,
    seeded_sqlite_db: Path,
) -> None:
    rpc_client.request(
        "connection/connect",
        {
            "conn_id": "exp_sq",
            "dialect": "sqlite",
            "params": {"database": str(seeded_sqlite_db)},
        },
    )

    est = rpc_client.request(
        "query/explain",
        {
            "task_id": "ex-1",
            "conn_id": "exp_sq",
            "sql": "SELECT id, name FROM events WHERE id = 10",
            "analyze": False,
        },
    )
    assert "result" in est
    assert "QUERY PLAN" in est["result"]["plan_text"]
    assert "SEARCH events" in est["result"]["plan_text"]
    assert est["result"]["exec_ms"] >= 0

    ana = rpc_client.request(
        "query/explain",
        {
            "task_id": "ex-2",
            "conn_id": "exp_sq",
            "sql": "SELECT id, name FROM events ORDER BY name LIMIT 5",
            "analyze": True,
        },
    )
    assert "result" in ana
    assert "SCAN events" in ana["result"]["plan_text"]
    assert "Actual execution: 5 rows" in ana["result"]["plan_text"]

    # Verify explain progress notifications were emitted
    phases = [
        n["params"]["phase"]
        for n in rpc_client.notifications
        if n.get("method") == "task/progress"
        and n["params"].get("task_id") == "ex-2"
        and n["params"].get("kind") == "explain"
    ]
    assert "explaining" in phases
    assert "complete" in phases


def test_postgres_explain_buffers_and_analyze() -> None:
    executed: list[str] = []

    class _Cur:
        def __enter__(self) -> _Cur:
            return self

        def __exit__(self, *_a: object) -> None:
            pass

        def execute(self, sql: str, _params: Any = None) -> None:
            executed.append(sql)

        def fetchone(self) -> tuple[Any, ...]:
            return ("16.4",)

        def fetchall(self) -> list[tuple[Any, ...]]:
            return [
                ("Seq Scan on events  (cost=0.00..25.00 rows=1200 width=32)",),
                ("  Buffers: shared hit=8",),
            ]

        def close(self) -> None:
            pass

    class _Conn:
        closed = False

        def cursor(self) -> _Cur:
            return _Cur()

        def close(self) -> None:
            self.closed = True

    adapter = PostgresAdapter(
        ConnectionConfig(conn_id="pg", dialect="postgres", read_only=True),
        connect_fn=lambda **_kw: _Conn(),
    )
    adapter.connect()
    try:
        est = adapter.explain("SELECT * FROM events", analyze=False)
        assert "Seq Scan on events" in est.plan_text
        assert executed[-1] == "EXPLAIN (BUFFERS, FORMAT TEXT) SELECT * FROM events"

        ana = adapter.explain("SELECT * FROM events", analyze=True)
        assert "Buffers: shared hit=8" in ana.plan_text
        assert executed[-1] == "EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT) SELECT * FROM events"

        # EXPLAIN ANALYZE of mutating SQL blocked on read-only connection
        with pytest.raises(ReadOnlyViolationError):
            adapter.explain("DELETE FROM events", analyze=True)
    finally:
        adapter.disconnect()


def test_mssql_explain_showplan_and_statistics_profile() -> None:
    executed: list[str] = []

    class _Cur:
        def __init__(self) -> None:
            self.description: list[tuple[Any, ...]] | None = None
            self._sets: list[tuple[list[tuple[Any, ...]], list[tuple[Any, ...]]]] = []
            self._set_idx = 0
            self.messages: list[tuple[str, str]] = []

        def execute(self, sql: str, _params: Any = None) -> None:
            executed.append(sql)
            self._set_idx = 0
            if "SERVERPROPERTY" in sql:
                self.description = [("v", str)]
                self._sets = [([("v", str)], [("16.0",)])]
            elif sql.startswith("SET "):
                self.description = None
                self._sets = []
            elif (
                "SET STATISTICS PROFILE ON" in executed
                and "SET STATISTICS PROFILE OFF" not in executed
            ):
                self._sets = [
                    ([("id", int)], [(1,), (2,)]),
                    (
                        [
                            ("Rows", int),
                            ("Executes", int),
                            ("StmtText", str),
                            ("TotalSubtreeCost", float),
                        ],
                        [(2, 1, "  |--Clustered Index Scan(OBJECT:([dbo].[events]))", 0.0032)],
                    ),
                ]
                self.description = self._sets[0][0]
                self.messages = [("01000", "Table 'events'. Scan count 1, logical reads 4.")]
            else:
                self._sets = [
                    ([("StmtText", str)], [("  |--Table Scan(OBJECT:([dbo].[events]))",)])
                ]
                self.description = self._sets[0][0]

        def fetchone(self) -> tuple[Any, ...] | None:
            return self._sets[0][1][0] if self._sets else None

        def fetchall(self) -> list[tuple[Any, ...]]:
            return self._sets[self._set_idx][1] if self._set_idx < len(self._sets) else []

        def nextset(self) -> bool:
            self._set_idx += 1
            if self._set_idx < len(self._sets):
                self.description = self._sets[self._set_idx][0]
                return True
            return False

        def close(self) -> None:
            pass

    class _Conn:
        def cursor(self) -> _Cur:
            return _Cur()

        def close(self) -> None:
            pass

    adapter = MSSQLAdapter(
        ConnectionConfig(conn_id="ms", dialect="mssql"),
        connect_fn=lambda _cs, **_kw: _Conn(),
    )
    adapter.connect()
    try:
        est = adapter.explain("SELECT * FROM dbo.events", analyze=False)
        assert "Table Scan" in est.plan_text
        assert "SET SHOWPLAN_TEXT ON" in executed
        assert "SET SHOWPLAN_TEXT OFF" in executed

        executed.clear()
        ana = adapter.explain("SELECT id FROM dbo.events", analyze=True)
        assert "Clustered Index Scan" in ana.plan_text
        assert "rows=2" in ana.plan_text
        assert "logical reads 4" in ana.plan_text
        assert "SET STATISTICS PROFILE OFF" in executed
        assert "SET STATISTICS IO OFF" in executed
        assert "SET STATISTICS TIME OFF" in executed
    finally:
        adapter.disconnect()


def test_oracle_explain_dbms_xplan() -> None:
    executed: list[str] = []

    class _Cur:
        def __init__(self) -> None:
            self.description: list[Any] | None = None
            self._rows: list[tuple[Any, ...]] = []
            self._pos = 0

        def execute(self, sql: str, _params: Any = None) -> None:
            executed.append(sql)
            self._pos = 0
            if "DBMS_XPLAN.DISPLAY_CURSOR" in sql:
                self.description = [("PLAN_TABLE_OUTPUT", SimpleNamespace(name="DB_TYPE_VARCHAR"))]
                self._rows = [
                    ("Plan hash value: 999",),
                    ("| 0 | SELECT STATEMENT | | 10 |",),
                ]
            elif "DBMS_XPLAN.DISPLAY(" in sql:
                self.description = [("PLAN_TABLE_OUTPUT", SimpleNamespace(name="DB_TYPE_VARCHAR"))]
                self._rows = [
                    ("Plan hash value: 123",),
                    ("| 1 | TABLE ACCESS FULL | EVENTS |",),
                ]
            else:
                self.description = [("ID", SimpleNamespace(name="DB_TYPE_NUMBER"))]
                self._rows = [(1,)]

        def fetchall(self) -> list[tuple[Any, ...]]:
            return self._rows

        def fetchmany(self, size: int) -> list[tuple[Any, ...]]:
            chunk = self._rows[self._pos : self._pos + size]
            self._pos += len(chunk)
            return chunk

        def close(self) -> None:
            pass

    class _Conn:
        version = "23.5"

        def cursor(self) -> _Cur:
            return _Cur()

        def rollback(self) -> None:
            pass

        def close(self) -> None:
            pass

    adapter = OracleAdapter(
        ConnectionConfig(conn_id="ora", dialect="oracle"),
        connect_fn=lambda **_kw: _Conn(),
    )
    adapter.connect()
    try:
        est = adapter.explain("SELECT * FROM EVENTS;", analyze=False)
        assert "TABLE ACCESS FULL" in est.plan_text
        assert "EXPLAIN PLAN FOR SELECT * FROM EVENTS" in executed

        ana = adapter.explain("SELECT * FROM EVENTS;", analyze=True)
        assert "Plan hash value: 999" in ana.plan_text
        assert any("DBMS_XPLAN.DISPLAY_CURSOR" in s for s in executed)
    finally:
        adapter.disconnect()
