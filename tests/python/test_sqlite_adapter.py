"""Tests for SQLiteAdapter preview limits, timing, errors, read-only mode, and cancellation."""

from __future__ import annotations

import threading
import time
from pathlib import Path

import pytest

from sequ_el_server.adapters.base import (
    ConnectionConfig,
    ReadOnlyViolationError,
    SqlExecutionError,
    TaskCancelledError,
)
from sequ_el_server.adapters.sqlite_adapter import SQLiteAdapter


def test_sqlite_preview_limit_and_split_timing(seeded_sqlite_db: Path) -> None:
    adapter = SQLiteAdapter(
        ConnectionConfig(
            conn_id="local",
            dialect="sqlite",
            params={"database": str(seeded_sqlite_db)},
        )
    )
    version = adapter.connect()
    try:
        assert version.startswith("SQLite ")

        # 1,200 rows in DB, limit=500 -> returns 500 and has_more=True
        res = adapter.execute("SELECT id, name, amount, payload, notes FROM events ORDER BY id")
        assert res.row_count == 500
        assert len(res.rows) == 500
        assert res.has_more is True
        assert res.exec_ms >= 0
        assert res.fetch_ms >= 0
        assert res.payload_bytes > 0

        kinds = {col.name: col.kind for col in res.columns}
        assert kinds == {
            "id": "int",
            "name": "string",
            "amount": "float",
            "payload": "binary",
            "notes": "string",
        }

        # Row 0 has a 6000-char notes string -> truncated at default 4096
        assert [0, 4] in res.truncated_cells
        assert len(res.rows[0][4]) == 4096

        # Exact boundary: 500 rows returned with limit=500 -> has_more=False
        exact = adapter.execute("SELECT id FROM events LIMIT 500", limit=500)
        assert exact.row_count == 500
        assert exact.has_more is False

        # Never rewrite user SQL: user LIMIT 5 is honored even with preview limit=500
        small = adapter.execute("SELECT id FROM events ORDER BY id LIMIT 5", limit=500)
        assert small.row_count == 5
        assert small.has_more is False
        assert [r[0] for r in small.rows] == [1, 2, 3, 4, 5]
    finally:
        adapter.disconnect()


def test_sqlite_bind_params_and_custom_truncation(seeded_sqlite_db: Path) -> None:
    adapter = SQLiteAdapter(
        ConnectionConfig(
            conn_id="local",
            dialect="sqlite",
            params={"database": str(seeded_sqlite_db)},
        )
    )
    adapter.connect()
    try:
        res = adapter.execute(
            "SELECT id, name, notes FROM events WHERE id = :target_id",
            params={"target_id": 1},
            max_cell_chars=12,
        )
        assert res.row_count == 1
        assert res.rows[0][0] == 1
        assert res.rows[0][2] == "x" * 12
        assert [0, 2] in res.truncated_cells
    finally:
        adapter.disconnect()


def test_sqlite_read_only_blocks_writes(seeded_sqlite_db: Path) -> None:
    adapter = SQLiteAdapter(
        ConnectionConfig(
            conn_id="ro",
            dialect="sqlite",
            params={"database": str(seeded_sqlite_db)},
            read_only=True,
        )
    )
    adapter.connect()
    try:
        # Reads succeed
        res = adapter.execute("SELECT COUNT(*) AS cnt FROM events")
        assert res.rows == [[1200]]

        # Writes raise READ_ONLY_VIOLATION (-32006)
        with pytest.raises(ReadOnlyViolationError):
            adapter.execute("DELETE FROM events WHERE id = 1")
    finally:
        adapter.disconnect()


def test_sqlite_syntax_error_maps_to_sql_error() -> None:
    adapter = SQLiteAdapter(
        ConnectionConfig(conn_id="mem", dialect="sqlite", params={"database": ":memory:"})
    )
    adapter.connect()
    try:
        with pytest.raises(SqlExecutionError):
            adapter.execute("SELEC 1")
    finally:
        adapter.disconnect()


def test_sqlite_interrupt_cancels_long_query() -> None:
    adapter = SQLiteAdapter(
        ConnectionConfig(conn_id="mem", dialect="sqlite", params={"database": ":memory:"})
    )
    adapter.connect()
    cancel_event = threading.Event()
    started = threading.Event()

    def _on_progress(phase: str, _detail: str) -> None:
        if phase == "executing":
            started.set()

    def _cancel_soon() -> None:
        assert started.wait(timeout=2)
        time.sleep(0.05)
        cancel_event.set()
        adapter.cancel_active()

    canceller = threading.Thread(target=_cancel_soon)
    canceller.start()
    try:
        slow_sql = (
            "WITH RECURSIVE cnt(x) AS ("
            "  SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 50000000"
            ") SELECT COUNT(*) FROM cnt"
        )
        with pytest.raises(TaskCancelledError):
            adapter.execute(slow_sql, cancel_event=cancel_event, on_progress=_on_progress)

        # Connection remains usable after cancellation
        follow_up = adapter.execute("SELECT 42 AS answer")
        assert follow_up.rows == [[42]]
    finally:
        canceller.join(timeout=2)
        adapter.disconnect()
