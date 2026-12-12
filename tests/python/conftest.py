"""Shared pytest fixtures for sequ-el backend tests."""

from __future__ import annotations

import os
import sqlite3
import subprocess
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import Any

import pytest

from sequ_el_server.rpc import encode_frame, read_frame


@pytest.fixture()
def seeded_sqlite_db(tmp_path: Path) -> Path:
    """Create an ephemeral SQLite database seeded with diverse types and 1,200 rows."""
    db_path = tmp_path / "analytics.db"
    conn = sqlite3.connect(db_path)
    try:
        conn.execute(
            """
            CREATE TABLE events (
                id INTEGER PRIMARY KEY,
                name TEXT,
                amount REAL,
                payload BLOB,
                created_at TEXT,
                notes TEXT
            )
            """
        )
        rows = [
            (
                i,
                f"event_{i}_café",
                round(i * 1.25, 2) if i % 10 != 0 else None,
                bytes([i % 256]) * (i % 16 + 1) if i % 5 == 0 else None,
                f"2026-12-{(i % 28) + 1:02d}T12:00:00",
                ("x" * 6000) if i == 1 else f"note_{i}",
            )
            for i in range(1, 1201)
        ]
        conn.executemany(
            "INSERT INTO events (id, name, amount, payload, created_at, notes) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            rows,
        )
        conn.commit()
    finally:
        conn.close()
    return db_path


class SubprocessRpcClient:
    """Strict LSP-framed JSON-RPC 2.0 client over subprocess stdin/stdout pipes."""

    def __init__(self, proc: subprocess.Popen[bytes]) -> None:
        self.proc = proc
        self.notifications: list[dict[str, Any]] = []
        self._responses: dict[Any, dict[str, Any]] = {}
        self._next_id = 1

    def send(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        *,
        req_id: Any = None,
    ) -> Any:
        if req_id is None:
            req_id = self._next_id
            self._next_id += 1
        msg: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        assert self.proc.stdin is not None
        self.proc.stdin.write(encode_frame(msg))
        self.proc.stdin.flush()
        return req_id

    def read_next_message(self) -> dict[str, Any]:
        assert self.proc.stdout is not None
        msg = read_frame(self.proc.stdout)
        assert msg is not None, "Server stdout closed unexpectedly"
        return msg

    def wait_response(self, req_id: Any) -> dict[str, Any]:
        if req_id in self._responses:
            return self._responses.pop(req_id)
        while True:
            msg = self.read_next_message()
            if "id" in msg and msg["id"] is not None:
                if msg["id"] == req_id:
                    return msg
                self._responses[msg["id"]] = msg
            else:
                self.notifications.append(msg)

    def request(self, method: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        req_id = self.send(method, params)
        return self.wait_response(req_id)


@pytest.fixture()
def rpc_client(tmp_path: Path) -> Iterator[SubprocessRpcClient]:
    """Launch python -m sequ_el_server as a subprocess with piped stdio and isolated cache."""
    env = os.environ.copy()
    env["SEQU_EL_CACHE_DB"] = str(tmp_path / "schema_cache.db")
    proc = subprocess.Popen(
        [sys.executable, "-m", "sequ_el_server"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    client = SubprocessRpcClient(proc)
    try:
        yield client
    finally:
        if proc.stdin and not proc.stdin.closed:
            proc.stdin.close()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)
