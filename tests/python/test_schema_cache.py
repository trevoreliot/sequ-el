"""Tests for local SQLite SchemaCache, SQLite introspection, and schema/* RPC methods."""

from __future__ import annotations

import sqlite3
import time
from pathlib import Path
from typing import Any

from conftest import SubprocessRpcClient
from sequ_el_server.adapters.base import ConnectionConfig
from sequ_el_server.adapters.sqlite_adapter import SQLiteAdapter
from sequ_el_server.cache import SchemaCache


def _seed_rich_sqlite(db_path: Path) -> None:
    conn = sqlite3.connect(db_path)
    try:
        conn.executescript(
            """
            CREATE TABLE users (
                id INTEGER PRIMARY KEY NOT NULL,
                email TEXT NOT NULL,
                created_at DATETIME,
                balance NUMERIC(12, 2)
            );
            CREATE TABLE orders (
                order_id INTEGER PRIMARY KEY NOT NULL,
                user_id INTEGER NOT NULL,
                total REAL,
                raw_blob BLOB
            );
            CREATE VIEW active_orders AS
                SELECT o.order_id, u.email, o.total
                FROM orders o
                JOIN users u ON u.id = o.user_id;
            """
        )
        conn.commit()
    finally:
        conn.close()


def test_schema_cache_roundtrip_isolation_and_speed(tmp_path: Path) -> None:
    cache = SchemaCache(tmp_path / "schema_cache.db")
    try:
        assert cache.get_meta("conn_a") == (False, None)
        assert cache.get_schema("conn_a") == ({}, None)

        sample: dict[str, Any] = {
            "public": {
                "tables": {
                    "users": [
                        {"name": "id", "raw_type": "bigint", "kind": "int", "nullable": False},
                        {"name": "email", "raw_type": "text", "kind": "string", "nullable": True},
                    ]
                },
                "views": {
                    "v_users": [
                        {"name": "id", "raw_type": "bigint", "kind": "int", "nullable": True}
                    ]
                },
                "functions": [
                    {"name": "fn_x", "arguments": "integer", "return_type": "text"}
                ],
            }
        }
        updated_at, tbl_cnt, col_cnt = cache.save_schema("conn_a", sample)
        assert updated_at
        assert tbl_cnt == 2
        assert col_cnt == 3
        assert cache.get_meta("conn_a") == (True, updated_at)

        loaded, loaded_ts = cache.get_schema("conn_a")
        assert loaded == sample
        assert loaded_ts == updated_at

        # Scale benchmark: 100 tables x 15 columns -> get_schema must complete in < 20ms
        big_tables = {
            f"table_{t:03d}": [
                {
                    "name": f"col_{c:02d}",
                    "raw_type": "varchar(128)" if c % 2 else "bigint",
                    "kind": "string" if c % 2 else "int",
                    "nullable": c != 0,
                }
                for c in range(15)
            ]
            for t in range(100)
        }
        cache.save_schema(
            "big_conn",
            {"analytics": {"tables": big_tables, "views": {}, "functions": []}},
        )

        t0 = time.perf_counter()
        big_loaded, _ = cache.get_schema("big_conn")
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        assert len(big_loaded["analytics"]["tables"]) == 100
        assert elapsed_ms < 20.0

        # Delete removes only target conn_id
        cache.delete_schema("conn_a")
        assert cache.get_meta("conn_a") == (False, None)
        assert cache.get_meta("big_conn")[0] is True
    finally:
        cache.close()


def test_sqlite_adapter_introspect_schema_and_allowlist(tmp_path: Path) -> None:
    db_path = tmp_path / "catalog.db"
    _seed_rich_sqlite(db_path)

    adapter = SQLiteAdapter(
        ConnectionConfig(
            conn_id="cat",
            dialect="sqlite",
            params={"database": str(db_path)},
        )
    )
    adapter.connect()
    try:
        tree = adapter.introspect_schema()
        assert "main" in tree
        tables = tree["main"]["tables"]
        views = tree["main"]["views"]
        assert set(tables.keys()) == {"orders", "users"}
        assert set(views.keys()) == {"active_orders"}

        user_cols = {c["name"]: c for c in tables["users"]}
        assert user_cols["id"]["kind"] == "int"
        assert user_cols["id"]["nullable"] is False
        assert user_cols["email"]["kind"] == "string"
        assert user_cols["email"]["nullable"] is False
        assert user_cols["created_at"]["kind"] == "datetime"
        assert user_cols["created_at"]["nullable"] is True
        assert user_cols["balance"]["kind"] == "decimal"

        # Allowlist excludes non-matching schemas
        filtered = adapter.introspect_schema(schemas=["nonexistent"])
        assert filtered == {}
    finally:
        adapter.disconnect()


def test_rpc_schema_refresh_and_offline_get_under_20ms(
    rpc_client: SubprocessRpcClient,
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "offline_test.db"
    _seed_rich_sqlite(db_path)

    # Initial connect: cache not present yet
    c1 = rpc_client.request(
        "connection/connect",
        {
            "conn_id": "cat_db",
            "dialect": "sqlite",
            "params": {"database": str(db_path)},
        },
    )
    assert c1["result"]["cache_present"] is False
    assert c1["result"]["cache_updated_at"] is None

    # Cache-only schema/get before refresh returns empty schemas
    g0 = rpc_client.request("schema/get", {"conn_id": "cat_db"})
    assert g0["result"] == {"schemas": {}, "updated_at": None}

    # schema/refresh populates local SQLite cache and emits task/progress notifications
    ref = rpc_client.request(
        "schema/refresh",
        {"task_id": "sch-1", "conn_id": "cat_db", "schemas": ["main"]},
    )
    assert "result" in ref
    assert ref["result"]["table_count"] == 3  # users, orders, active_orders
    assert ref["result"]["column_count"] == 11
    assert "users" in ref["result"]["schemas"]["main"]["tables"]
    assert "active_orders" in ref["result"]["schemas"]["main"]["views"]

    prog_phases = [
        n["params"]["phase"]
        for n in rpc_client.notifications
        if n.get("method") == "task/progress"
        and n["params"].get("task_id") == "sch-1"
        and n["params"].get("kind") == "schema"
    ]
    assert "introspecting" in prog_phases
    assert "caching" in prog_phases
    assert "complete" in prog_phases

    # Re-connecting now reports cache_present: True
    c2 = rpc_client.request(
        "connection/connect",
        {
            "conn_id": "cat_db",
            "dialect": "sqlite",
            "params": {"database": str(db_path)},
        },
    )
    assert c2["result"]["cache_present"] is True
    assert c2["result"]["cache_updated_at"] is not None

    # Disconnect and delete underlying DB file to prove zero DB hit
    rpc_client.request("connection/disconnect", {"conn_id": "cat_db"})
    db_path.unlink()

    t0 = time.perf_counter()
    g1 = rpc_client.request("schema/get", {"conn_id": "cat_db"})
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    assert "result" in g1
    assert "users" in g1["result"]["schemas"]["main"]["tables"]
    assert "active_orders" in g1["result"]["schemas"]["main"]["views"]
    assert g1["result"]["updated_at"] is not None
    assert elapsed_ms < 20.0
