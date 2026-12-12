"""Tests for LSP framing, concurrency, cancellation, notifications, and stdio pipe hygiene."""

from __future__ import annotations

import io
import threading
import time
from pathlib import Path
from typing import Any

import pytest

from conftest import SubprocessRpcClient
from sequ_el_server.adapters.base import (
    ERR_CONNECTION,
    ERR_INVALID_PARAMS,
    ERR_METHOD_NOT_FOUND,
    ERR_PARSE,
    ERR_READ_ONLY,
    ERR_SQL,
    ERR_TASK_CANCELLED,
)
from sequ_el_server.rpc import FramingParseError, encode_frame, read_frame, write_frame


class ChunkedReader(io.RawIOBase):
    """Stream yielding small byte chunks to verify partial pipe read handling."""

    def __init__(self, data: bytes, chunk_size: int = 3) -> None:
        self._buf = data
        self._pos = 0
        self._chunk_size = chunk_size

    def readable(self) -> bool:
        return True

    def readinto(self, b: bytearray | memoryview) -> int:
        if self._pos >= len(self._buf):
            return 0
        n = min(len(b), self._chunk_size, len(self._buf) - self._pos)
        b[:n] = self._buf[self._pos : self._pos + n]
        self._pos += n
        return n


def test_lsp_framing_multibyte_utf8_and_partial_reads() -> None:
    payload = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "query/execute",
        "params": {"sql": "SELECT '日本語🚀'"},
    }
    raw = encode_frame(payload)

    # Content-Length must equal UTF-8 byte length, not character length
    header_bytes, body_bytes = raw.split(b"\r\n\r\n", 1)
    assert header_bytes == f"Content-Length: {len(body_bytes)}".encode("ascii")

    stream = io.BufferedReader(ChunkedReader(raw, chunk_size=5))
    parsed = read_frame(stream)
    assert parsed == payload
    assert read_frame(stream) is None


def test_lsp_framing_ignores_extra_headers_and_rejects_bad_frames() -> None:
    body = b'{"jsonrpc":"2.0","id":1,"method":"ping"}'
    frame = (
        b"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n"
        + f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
        + body
    )
    assert read_frame(io.BytesIO(frame)) == {"jsonrpc": "2.0", "id": 1, "method": "ping"}

    with pytest.raises(FramingParseError):
        read_frame(io.BytesIO(b"X-Other: 1\r\n\r\n{}"))

    with pytest.raises(FramingParseError):
        read_frame(io.BytesIO(b"Content-Length: 4\r\n\r\n{bad"))


def test_write_frame_is_thread_safe() -> None:
    buf = io.BytesIO()
    lock = threading.Lock()
    num_threads = 10
    msgs_per_thread = 25

    def _writer(tid: int) -> None:
        for i in range(msgs_per_thread):
            write_frame(buf, {"jsonrpc": "2.0", "id": f"{tid}-{i}", "result": {"ok": True}}, lock)

    threads = [threading.Thread(target=_writer, args=(t,)) for t in range(num_threads)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    buf.seek(0)
    seen: list[dict[str, Any]] = []
    while True:
        msg = read_frame(buf)
        if msg is None:
            break
        seen.append(msg)
    assert len(seen) == num_threads * msgs_per_thread


def test_subprocess_connect_execute_notifications_and_disconnect(
    rpc_client: SubprocessRpcClient,
    seeded_sqlite_db: Path,
) -> None:
    conn_resp = rpc_client.request(
        "connection/connect",
        {
            "conn_id": "test_db",
            "dialect": "sqlite",
            "params": {"database": str(seeded_sqlite_db)},
            "auth": {"type": "none"},
            "schemas": None,
            "read_only": False,
        },
    )
    assert "result" in conn_resp
    assert conn_resp["result"]["conn_id"] == "test_db"
    assert conn_resp["result"]["server_version"].startswith("SQLite ")
    assert conn_resp["result"]["cache_present"] is False
    assert conn_resp["result"]["cache_updated_at"] is None

    exec_resp = rpc_client.request(
        "query/execute",
        {
            "task_id": "t-1",
            "conn_id": "test_db",
            "sql": "SELECT id, name, amount, payload, notes FROM events ORDER BY id",
            "limit": 25,
            "max_cell_chars": 100,
        },
    )
    assert "result" in exec_resp
    res = exec_resp["result"]
    assert res["row_count"] == 25
    assert res["has_more"] is True
    assert [0, 4] in res["truncated_cells"]
    assert len(res["rows"][0][4]) == 100
    assert res["exec_ms"] >= 0
    assert res["fetch_ms"] >= 0
    assert res["payload_bytes"] > 0

    # Verify progress and connection status notifications were emitted
    conn_notifs = [n for n in rpc_client.notifications if n.get("method") == "connection/status"]
    assert any(
        n["params"]["conn_id"] == "test_db" and n["params"]["state"] == "connected"
        for n in conn_notifs
    )

    prog_notifs = [
        n
        for n in rpc_client.notifications
        if n.get("method") == "task/progress" and n["params"]["task_id"] == "t-1"
    ]
    phases = [n["params"]["phase"] for n in prog_notifs]
    assert "executing" in phases
    assert "fetching" in phases
    assert "complete" in phases

    disc_resp = rpc_client.request("connection/disconnect", {"conn_id": "test_db"})
    assert disc_resp["result"] == {"disconnected": True}

    # Executing after disconnect returns CONNECTION_ERROR (-32003)
    err_resp = rpc_client.request(
        "query/execute",
        {"task_id": "t-after", "conn_id": "test_db", "sql": "SELECT 1"},
    )
    assert err_resp["error"]["code"] == ERR_CONNECTION


def test_subprocess_concurrent_queries_and_cancellation(
    rpc_client: SubprocessRpcClient,
) -> None:
    # Connect two separate in-memory SQLite connections
    for cid in ("slow_conn", "fast_conn"):
        resp = rpc_client.request(
            "connection/connect",
            {"conn_id": cid, "dialect": "sqlite", "params": {"database": ":memory:"}},
        )
        assert "result" in resp

    # Start a long-running recursive CTE on slow_conn
    slow_sql = (
        "WITH RECURSIVE cnt(x) AS ("
        "  SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 100000000"
        ") SELECT COUNT(*) FROM cnt"
    )
    slow_req_id = rpc_client.send(
        "query/execute",
        {"task_id": "t-slow", "conn_id": "slow_conn", "sql": slow_sql},
    )

    # Wait briefly until slow query has started executing
    deadline = time.monotonic() + 3.0
    started = False
    while time.monotonic() < deadline:
        msg = rpc_client.read_next_message()
        if msg.get("method") == "task/progress" and msg["params"].get("task_id") == "t-slow":
            started = True
            break
        rpc_client.notifications.append(msg)
    assert started, "Expected task/progress notification for slow query"

    # While slow_conn is busy, fast_conn responds immediately (concurrent ThreadPoolExecutor)
    t0 = time.monotonic()
    fast_resp = rpc_client.request(
        "query/execute",
        {"task_id": "t-fast", "conn_id": "fast_conn", "sql": "SELECT 123 AS num"},
    )
    fast_elapsed = time.monotonic() - t0
    assert fast_resp["result"]["rows"] == [[123]]
    assert fast_elapsed < 1.0

    # Cancel the slow query via task/cancel
    cancel_resp = rpc_client.request("task/cancel", {"task_id": "t-slow"})
    assert cancel_resp["result"] == {"cancelled": True}

    slow_resp = rpc_client.wait_response(slow_req_id)
    assert "error" in slow_resp
    assert slow_resp["error"]["code"] == ERR_TASK_CANCELLED
    assert slow_resp["error"]["data"]["type"] == "TASK_CANCELLED"

    # Cancelling an unknown/completed task returns cancelled: False
    cancel_missing = rpc_client.request("task/cancel", {"task_id": "does-not-exist"})
    assert cancel_missing["result"] == {"cancelled": False}

    # slow_conn remains healthy after cancellation
    recovery_resp = rpc_client.request(
        "query/execute",
        {"task_id": "t-recover", "conn_id": "slow_conn", "sql": "SELECT 'ok' AS status"},
    )
    assert recovery_resp["result"]["rows"] == [["ok"]]


def test_subprocess_structured_errors_and_malformed_frame_recovery(
    rpc_client: SubprocessRpcClient,
    seeded_sqlite_db: Path,
) -> None:
    # Unknown method -> -32601
    unknown = rpc_client.request("nonexistent/method", {})
    assert unknown["error"]["code"] == ERR_METHOD_NOT_FOUND

    # Invalid params -> -32602
    bad_params = rpc_client.request("connection/connect", {"conn_id": "", "dialect": "sqlite"})
    assert bad_params["error"]["code"] == ERR_INVALID_PARAMS

    # Read-only connection -> -32006
    rpc_client.request(
        "connection/connect",
        {
            "conn_id": "ro_db",
            "dialect": "sqlite",
            "params": {"database": str(seeded_sqlite_db)},
            "read_only": True,
        },
    )
    ro_err = rpc_client.request(
        "query/execute",
        {"task_id": "t-ro", "conn_id": "ro_db", "sql": "DROP TABLE events"},
    )
    assert ro_err["error"]["code"] == ERR_READ_ONLY

    # SQL error -> -32001
    sql_err = rpc_client.request(
        "query/execute",
        {"task_id": "t-sql", "conn_id": "ro_db", "sql": "SELECT * FROM no_such_table"},
    )
    assert sql_err["error"]["code"] == ERR_SQL

    # Malformed JSON frame triggers -32700 Parse error and server stays alive
    assert rpc_client.proc.stdin is not None
    rpc_client.proc.stdin.write(b"Content-Length: 5\r\n\r\n{bad!")
    rpc_client.proc.stdin.flush()

    parse_err = rpc_client.read_next_message()
    assert parse_err["id"] is None
    assert parse_err["error"]["code"] == ERR_PARSE

    # Server continues handling valid requests afterward
    ok = rpc_client.request(
        "query/execute",
        {"task_id": "t-ok", "conn_id": "ro_db", "sql": "SELECT 1"},
    )
    assert ok["result"]["rows"] == [[1]]


def test_subprocess_stream_hygiene_zero_non_rpc_bytes(
    seeded_sqlite_db: Path,
) -> None:
    """Server via stdin pipe emits strictly framed JSON-RPC on stdout; logs go to stderr."""
    import subprocess
    import sys

    req_connect = encode_frame(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "connection/connect",
            "params": {
                "conn_id": "pipe_db",
                "dialect": "sqlite",
                "params": {"database": str(seeded_sqlite_db)},
            },
        }
    )
    proc = subprocess.Popen(
        [sys.executable, "-m", "sequ_el_server"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert proc.stdin is not None
    assert proc.stdout is not None
    assert proc.stderr is not None

    # Send connect, read its response, then send query + disconnect and close stdin
    proc.stdin.write(req_connect)
    proc.stdin.flush()

    first_frames: list[dict[str, Any]] = []
    while True:
        msg = read_frame(proc.stdout)
        assert msg is not None
        first_frames.append(msg)
        if msg.get("id") == 1:
            break

    proc.stdin.write(
        encode_frame(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "query/execute",
                "params": {
                    "task_id": "pipe-t1",
                    "conn_id": "pipe_db",
                    "sql": "SELECT COUNT(*) AS n FROM events",
                },
            }
        )
    )
    proc.stdin.flush()

    while True:
        msg = read_frame(proc.stdout)
        assert msg is not None
        first_frames.append(msg)
        if msg.get("id") == 2:
            assert msg["result"]["rows"] == [[1200]]
            break

    proc.stdin.close()
    remaining = proc.stdout.read()
    stderr_text = proc.stderr.read().decode("utf-8", errors="replace")
    retcode = proc.wait(timeout=5)

    assert retcode == 0
    # Parse any trailing frames; zero unframed bytes may remain on stdout
    if remaining:
        rem_buf = io.BytesIO(remaining)
        while read_frame(rem_buf) is not None:
            pass
        assert rem_buf.tell() == len(remaining)
    assert "sequ-el JSON-RPC server started" in stderr_text
