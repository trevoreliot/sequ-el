"""JSON-RPC 2.0 server with LSP Content-Length framing and threaded dispatch."""

from __future__ import annotations

import json
import logging
import threading
import time
from collections.abc import Callable
from concurrent.futures import Future, ThreadPoolExecutor
from dataclasses import dataclass
from typing import Any, BinaryIO

from sequ_el_server.adapters.base import (
    ERR_INTERNAL,
    ERR_INVALID_PARAMS,
    ERR_INVALID_REQUEST,
    ERR_METHOD_NOT_FOUND,
    ERR_PARSE,
    ConnectionConfig,
    ConnectionError,
    DatabaseAdapter,
    SequElError,
)
from sequ_el_server.adapters.fabric import FabricAdapter
from sequ_el_server.adapters.mssql import MSSQLAdapter
from sequ_el_server.adapters.oracle import OracleAdapter
from sequ_el_server.adapters.postgres import PostgresAdapter
from sequ_el_server.adapters.sqlite_adapter import SQLiteAdapter
from sequ_el_server.cache import SchemaCache
from sequ_el_server.exporter import SUPPORTED_FORMATS, export_query

logger = logging.getLogger(__name__)


class FramingParseError(Exception):
    """Raised when an incoming LSP frame has invalid headers or malformed JSON."""


def encode_frame(payload: dict[str, Any]) -> bytes:
    """Encode a JSON-RPC message with LSP Content-Length framing."""
    body = json.dumps(
        payload,
        ensure_ascii=False,
        allow_nan=False,
        separators=(",", ":"),
    ).encode("utf-8")
    header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
    return header + body


def _read_exact(stream: BinaryIO, num_bytes: int) -> bytes:
    """Read exactly num_bytes from a binary stream, handling partial pipe reads."""
    chunks: list[bytes] = []
    remaining = num_bytes
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            raise EOFError(
                f"Unexpected EOF while reading frame body ({remaining} bytes remaining)"
            )
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_frame(stream: BinaryIO) -> dict[str, Any] | None:
    """Read one Content-Length framed JSON-RPC message. Returns None on clean EOF."""
    headers: dict[str, str] = {}
    saw_any_line = False

    while True:
        line = stream.readline()
        if not line:
            if not saw_any_line:
                return None
            raise EOFError("Unexpected EOF while reading RPC headers")
        saw_any_line = True

        if line in (b"\r\n", b"\n"):
            break

        try:
            decoded = line.decode("ascii").strip()
        except UnicodeDecodeError as exc:
            raise FramingParseError(f"Non-ASCII header line: {exc}") from exc

        if ":" not in decoded:
            raise FramingParseError(f"Malformed header line: {decoded!r}")
        key, value = decoded.split(":", 1)
        headers[key.strip().lower()] = value.strip()

    if "content-length" not in headers:
        raise FramingParseError("Missing Content-Length header")

    try:
        content_length = int(headers["content-length"])
    except ValueError as exc:
        raise FramingParseError(
            f"Invalid Content-Length header: {headers['content-length']!r}"
        ) from exc

    if content_length < 0:
        raise FramingParseError(f"Negative Content-Length: {content_length}")

    raw_body = _read_exact(stream, content_length)
    try:
        message = json.loads(raw_body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise FramingParseError(f"Invalid JSON payload: {exc}") from exc

    if not isinstance(message, dict):
        raise FramingParseError("JSON-RPC payload must be a JSON object")
    return message


def write_frame(stream: BinaryIO, payload: dict[str, Any], lock: threading.Lock) -> None:
    """Write a framed JSON-RPC message atomically under a lock."""
    frame = encode_frame(payload)
    with lock:
        stream.write(frame)
        stream.flush()


@dataclass(slots=True)
class TaskHandle:
    """Active cancellable task tracked by task_id."""

    task_id: str
    conn_id: str
    kind: str
    started_at: float
    cancel_event: threading.Event
    cancel_fn: Callable[[], bool] | None = None


class RpcServer:
    """Persistent JSON-RPC 2.0 server with ThreadPoolExecutor dispatch."""

    def __init__(
        self,
        in_stream: BinaryIO,
        out_stream: BinaryIO,
        *,
        max_workers: int = 8,
        adapters: dict[str, type[DatabaseAdapter]] | None = None,
        cache: SchemaCache | None = None,
    ) -> None:
        self._in_stream = in_stream
        self._out_stream = out_stream
        self._write_lock = threading.Lock()
        self._cache = cache if cache is not None else SchemaCache()

        self._adapters: dict[str, type[DatabaseAdapter]] = (
            dict(adapters)
            if adapters is not None
            else {
                "sqlite": SQLiteAdapter,
                "postgres": PostgresAdapter,
                "postgresql": PostgresAdapter,
                "mssql": MSSQLAdapter,
                "sqlserver": MSSQLAdapter,
                "oracle": OracleAdapter,
                "fabric": FabricAdapter,
                "azure_sql": FabricAdapter,
                "synapse": FabricAdapter,
            }
        )
        self._conn_lock = threading.Lock()
        self._connections: dict[str, DatabaseAdapter] = {}

        self._tasks_lock = threading.Lock()
        self._active_tasks: dict[str, TaskHandle] = {}

        self._executor = ThreadPoolExecutor(
            max_workers=max_workers,
            thread_name_prefix="sequ-el-rpc",
        )
        self._control_executor = ThreadPoolExecutor(
            max_workers=4,
            thread_name_prefix="sequ-el-ctrl",
        )
        self._futures_lock = threading.Lock()
        self._pending_futures: set[Future[None]] = set()
        self._stop_event = threading.Event()
        self._shutdown_lock = threading.Lock()
        self._is_shutdown = False

        self._handlers: dict[str, Callable[[dict[str, Any]], dict[str, Any]]] = {
            "connection/connect": self._handle_connection_connect,
            "connection/disconnect": self._handle_connection_disconnect,
            "query/execute": self._handle_query_execute,
            "query/export": self._handle_query_export,
            "query/explain": self._handle_query_explain,
            "schema/get": self._handle_schema_get,
            "schema/refresh": self._handle_schema_refresh,
            "task/cancel": self._handle_task_cancel,
        }

    def send_response(self, req_id: Any, result: Any) -> None:
        write_frame(
            self._out_stream,
            {"jsonrpc": "2.0", "id": req_id, "result": result},
            self._write_lock,
        )

    def send_error(
        self,
        req_id: Any,
        code: int,
        message: str,
        data: dict[str, Any] | None = None,
    ) -> None:
        err: dict[str, Any] = {"code": code, "message": message}
        if data is not None:
            err["data"] = data
        write_frame(
            self._out_stream,
            {"jsonrpc": "2.0", "id": req_id, "error": err},
            self._write_lock,
        )

    def send_notification(self, method: str, params: dict[str, Any]) -> None:
        write_frame(
            self._out_stream,
            {"jsonrpc": "2.0", "method": method, "params": params},
            self._write_lock,
        )

    def emit_progress(
        self,
        *,
        task_id: str,
        conn_id: str,
        kind: str,
        phase: str,
        detail: str,
        started_at: float,
    ) -> None:
        elapsed_ms = int(round((time.monotonic() - started_at) * 1000))
        self.send_notification(
            "task/progress",
            {
                "task_id": task_id,
                "conn_id": conn_id,
                "kind": kind,
                "phase": phase,
                "detail": detail,
                "elapsed_ms": elapsed_ms,
            },
        )

    def emit_connection_status(self, conn_id: str, state: str, detail: str) -> None:
        self.send_notification(
            "connection/status",
            {
                "conn_id": conn_id,
                "state": state,
                "detail": detail,
            },
        )

    def serve_forever(self) -> None:
        """Main read loop on stdin; dispatches requests to worker threads."""
        logger.info("sequ-el JSON-RPC server started")
        try:
            while not self._stop_event.is_set():
                try:
                    message = read_frame(self._in_stream)
                except FramingParseError as exc:
                    logger.warning("RPC framing/parse error: %s", exc)
                    self.send_error(None, ERR_PARSE, str(exc))
                    continue
                except EOFError as exc:
                    logger.warning("RPC stream closed mid-frame: %s", exc)
                    break

                if message is None:
                    logger.info("RPC stdin reached EOF; draining pending requests")
                    break

                self._submit_message(message)
        finally:
            self.shutdown(cancel_active=False)

    def _submit_message(self, message: dict[str, Any]) -> None:
        method = message.get("method")
        pool = self._control_executor if method == "task/cancel" else self._executor
        future = pool.submit(self._dispatch_message, message)
        with self._futures_lock:
            self._pending_futures.add(future)
        future.add_done_callback(self._on_future_done)

    def _on_future_done(self, future: Future[None]) -> None:
        with self._futures_lock:
            self._pending_futures.discard(future)
        exc = future.exception()
        if exc is not None:
            logger.exception("Unhandled exception in RPC worker", exc_info=exc)

    def _dispatch_message(self, message: dict[str, Any]) -> None:
        has_id = "id" in message
        req_id = message.get("id")
        method = message.get("method")
        params = message.get("params", {})

        if not isinstance(method, str) or not method:
            if has_id:
                self.send_error(req_id, ERR_INVALID_REQUEST, "Missing or invalid 'method'")
            return

        if params is None:
            params = {}
        if not isinstance(params, dict):
            if has_id:
                self.send_error(req_id, ERR_INVALID_PARAMS, "'params' must be an object")
            return

        handler = self._handlers.get(method)
        if handler is None:
            if has_id:
                self.send_error(req_id, ERR_METHOD_NOT_FOUND, f"Method not found: {method}")
            return

        try:
            result = handler(params)
        except SequElError as exc:
            logger.debug("RPC method %s failed with %s: %s", method, exc.error_type, exc)
            if has_id:
                rpc_err = exc.to_rpc_error()
                self.send_error(req_id, rpc_err["code"], rpc_err["message"], rpc_err["data"])
        except Exception as exc:  # noqa: BLE001
            logger.exception("Internal error handling RPC method %s", method)
            if has_id:
                self.send_error(req_id, ERR_INTERNAL, f"Internal error: {exc}")
        else:
            if has_id:
                self.send_response(req_id, result)

    def _require_str(self, params: dict[str, Any], key: str) -> str:
        val = params.get(key)
        if not isinstance(val, str) or not val:
            raise SequElError(
                f"Parameter '{key}' must be a non-empty string",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )
        return val

    def _handle_connection_connect(self, params: dict[str, Any]) -> dict[str, Any]:
        conn_id = self._require_str(params, "conn_id")
        dialect = self._require_str(params, "dialect").lower()

        conn_params = params.get("params") or {}
        if not isinstance(conn_params, dict):
            raise SequElError(
                "Parameter 'params' must be an object",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        auth = params.get("auth") or {"type": "none"}
        if not isinstance(auth, dict):
            raise SequElError(
                "Parameter 'auth' must be an object",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        schemas = params.get("schemas")
        if schemas is not None and (
            not isinstance(schemas, list) or not all(isinstance(s, str) for s in schemas)
        ):
            raise SequElError(
                "Parameter 'schemas' must be a list of strings or null",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        read_only = bool(params.get("read_only", False))

        adapter_cls = self._adapters.get(dialect)
        if adapter_cls is None:
            raise SequElError(
                f"Unsupported dialect: {dialect}",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        config = ConnectionConfig(
            conn_id=conn_id,
            dialect=dialect,
            params=conn_params,
            auth=auth,
            schemas=schemas,
            read_only=read_only,
        )
        adapter = adapter_cls(config)
        adapter.set_status_callback(
            lambda state, detail: self.emit_connection_status(conn_id, state, detail)
        )
        server_version = adapter.connect()

        previous: DatabaseAdapter | None = None
        with self._conn_lock:
            previous = self._connections.get(conn_id)
            self._connections[conn_id] = adapter
        if previous is not None:
            previous.disconnect()

        cache_present, cache_updated_at = self._cache.get_meta(conn_id)
        self.emit_connection_status(conn_id, "connected", server_version)
        return {
            "conn_id": conn_id,
            "server_version": server_version,
            "cache_present": cache_present,
            "cache_updated_at": cache_updated_at,
        }

    def _handle_connection_disconnect(self, params: dict[str, Any]) -> dict[str, Any]:
        conn_id = self._require_str(params, "conn_id")
        with self._conn_lock:
            adapter = self._connections.pop(conn_id, None)
        if adapter is not None:
            adapter.disconnect()
        self.emit_connection_status(conn_id, "disconnected", "Disconnected")
        return {"disconnected": True}

    def _handle_query_execute(self, params: dict[str, Any]) -> dict[str, Any]:
        task_id = self._require_str(params, "task_id")
        conn_id = self._require_str(params, "conn_id")

        sql = params.get("sql")
        if not isinstance(sql, str):
            raise SequElError(
                "Parameter 'sql' must be a string",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        limit = params.get("limit", 500)
        if not isinstance(limit, int) or isinstance(limit, bool) or limit < 1:
            raise SequElError(
                "Parameter 'limit' must be a positive integer",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        max_cell_chars = params.get("max_cell_chars", 4096)
        if (
            not isinstance(max_cell_chars, int)
            or isinstance(max_cell_chars, bool)
            or max_cell_chars < 0
        ):
            raise SequElError(
                "Parameter 'max_cell_chars' must be a non-negative integer",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        bind_params = params.get("params")
        if bind_params is not None and not isinstance(bind_params, dict):
            raise SequElError(
                "Parameter 'params' must be an object or null",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        with self._conn_lock:
            adapter = self._connections.get(conn_id)
        if adapter is None:
            raise ConnectionError(f"Connection '{conn_id}' is not connected")

        started_at = time.monotonic()
        handle = TaskHandle(
            task_id=task_id,
            conn_id=conn_id,
            kind="execute",
            started_at=started_at,
            cancel_event=threading.Event(),
            cancel_fn=adapter.cancel_active,
        )

        with self._tasks_lock:
            if task_id in self._active_tasks:
                raise SequElError(
                    f"Task '{task_id}' is already active",
                    code=ERR_INVALID_PARAMS,
                    error_type="INVALID_PARAMS",
                )
            self._active_tasks[task_id] = handle

        def _on_progress(phase: str, detail: str) -> None:
            self.emit_progress(
                task_id=task_id,
                conn_id=conn_id,
                kind="execute",
                phase=phase,
                detail=detail,
                started_at=started_at,
            )

        try:
            result = adapter.execute(
                sql,
                limit=limit,
                max_cell_chars=max_cell_chars,
                params=bind_params,
                cancel_event=handle.cancel_event,
                on_progress=_on_progress,
            )
            _on_progress("complete", f"{result.row_count} rows")
            return result.to_dict()
        finally:
            with self._tasks_lock:
                self._active_tasks.pop(task_id, None)

    def _handle_query_export(self, params: dict[str, Any]) -> dict[str, Any]:
        task_id = self._require_str(params, "task_id")
        conn_id = self._require_str(params, "conn_id")
        path = self._require_str(params, "path")
        fmt = self._require_str(params, "format").lower().lstrip(".")
        if fmt not in SUPPORTED_FORMATS:
            raise SequElError(
                f"Unsupported export format: {fmt!r} (expected one of {sorted(SUPPORTED_FORMATS)})",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        sql = params.get("sql")
        if not isinstance(sql, str):
            raise SequElError(
                "Parameter 'sql' must be a string",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        delimiter = params.get("delimiter")
        if delimiter is not None and (not isinstance(delimiter, str) or len(delimiter) != 1):
            raise SequElError(
                "Parameter 'delimiter' must be a single-character string or null",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        limit = params.get("limit")
        if limit is not None and (
            not isinstance(limit, int) or isinstance(limit, bool) or limit < 1
        ):
            raise SequElError(
                "Parameter 'limit' must be a positive integer or null",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        bind_params = params.get("params")
        if bind_params is not None and not isinstance(bind_params, dict):
            raise SequElError(
                "Parameter 'params' must be an object or null",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        with self._conn_lock:
            adapter = self._connections.get(conn_id)
        if adapter is None:
            raise ConnectionError(f"Connection '{conn_id}' is not connected")

        started_at = time.monotonic()
        handle = TaskHandle(
            task_id=task_id,
            conn_id=conn_id,
            kind="export",
            started_at=started_at,
            cancel_event=threading.Event(),
            cancel_fn=None,
        )

        with self._tasks_lock:
            if task_id in self._active_tasks:
                raise SequElError(
                    f"Task '{task_id}' is already active",
                    code=ERR_INVALID_PARAMS,
                    error_type="INVALID_PARAMS",
                )
            self._active_tasks[task_id] = handle

        def _on_progress(phase: str, detail: str) -> None:
            self.emit_progress(
                task_id=task_id,
                conn_id=conn_id,
                kind="export",
                phase=phase,
                detail=detail,
                started_at=started_at,
            )

        def _register_cancel(fn: Callable[[], bool]) -> None:
            with self._tasks_lock:
                handle.cancel_fn = fn

        try:
            result = export_query(
                adapter,
                sql=sql,
                path=path,
                fmt=fmt,
                delimiter=delimiter,
                limit=limit,
                params=bind_params,
                cancel_event=handle.cancel_event,
                on_progress=_on_progress,
                register_cancel=_register_cancel,
            )
            _on_progress("complete", f"{result.row_count:,} rows exported")
            return result.to_dict()
        finally:
            with self._tasks_lock:
                self._active_tasks.pop(task_id, None)

    def _handle_query_explain(self, params: dict[str, Any]) -> dict[str, Any]:
        task_id = self._require_str(params, "task_id")
        conn_id = self._require_str(params, "conn_id")

        sql = params.get("sql")
        if not isinstance(sql, str):
            raise SequElError(
                "Parameter 'sql' must be a string",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        analyze = bool(params.get("analyze", False))

        with self._conn_lock:
            adapter = self._connections.get(conn_id)
        if adapter is None:
            raise ConnectionError(f"Connection '{conn_id}' is not connected")

        started_at = time.monotonic()
        handle = TaskHandle(
            task_id=task_id,
            conn_id=conn_id,
            kind="explain",
            started_at=started_at,
            cancel_event=threading.Event(),
            cancel_fn=adapter.cancel_active,
        )

        with self._tasks_lock:
            if task_id in self._active_tasks:
                raise SequElError(
                    f"Task '{task_id}' is already active",
                    code=ERR_INVALID_PARAMS,
                    error_type="INVALID_PARAMS",
                )
            self._active_tasks[task_id] = handle

        def _on_progress(phase: str, detail: str) -> None:
            self.emit_progress(
                task_id=task_id,
                conn_id=conn_id,
                kind="explain",
                phase=phase,
                detail=detail,
                started_at=started_at,
            )

        try:
            result = adapter.explain(
                sql,
                analyze=analyze,
                cancel_event=handle.cancel_event,
                on_progress=_on_progress,
            )
            _on_progress("complete", f"Plan generated in {result.exec_ms}ms")
            return result.to_dict()
        finally:
            with self._tasks_lock:
                self._active_tasks.pop(task_id, None)

    def _handle_schema_get(self, params: dict[str, Any]) -> dict[str, Any]:
        conn_id = self._require_str(params, "conn_id")
        schemas, updated_at = self._cache.get_schema(conn_id)
        return {
            "schemas": schemas,
            "updated_at": updated_at,
        }

    def _handle_schema_refresh(self, params: dict[str, Any]) -> dict[str, Any]:
        task_id = self._require_str(params, "task_id")
        conn_id = self._require_str(params, "conn_id")

        schemas = params.get("schemas")
        if schemas is not None and (
            not isinstance(schemas, list) or not all(isinstance(s, str) for s in schemas)
        ):
            raise SequElError(
                "Parameter 'schemas' must be a list of strings or null",
                code=ERR_INVALID_PARAMS,
                error_type="INVALID_PARAMS",
            )

        with self._conn_lock:
            adapter = self._connections.get(conn_id)
        if adapter is None:
            raise ConnectionError(f"Connection '{conn_id}' is not connected")

        started_at = time.monotonic()
        handle = TaskHandle(
            task_id=task_id,
            conn_id=conn_id,
            kind="schema",
            started_at=started_at,
            cancel_event=threading.Event(),
            cancel_fn=None,
        )

        with self._tasks_lock:
            if task_id in self._active_tasks:
                raise SequElError(
                    f"Task '{task_id}' is already active",
                    code=ERR_INVALID_PARAMS,
                    error_type="INVALID_PARAMS",
                )
            self._active_tasks[task_id] = handle

        def _on_progress(phase: str, detail: str) -> None:
            self.emit_progress(
                task_id=task_id,
                conn_id=conn_id,
                kind="schema",
                phase=phase,
                detail=detail,
                started_at=started_at,
            )

        def _register_cancel(fn: Callable[[], bool]) -> None:
            with self._tasks_lock:
                handle.cancel_fn = fn

        try:
            _on_progress("introspecting", "Refreshing database schema")
            tree = adapter.introspect_schema(
                schemas=schemas,
                cancel_event=handle.cancel_event,
                on_progress=_on_progress,
                register_cancel=_register_cancel,
            )
            _on_progress("caching", "Writing schema cache")
            _updated_at, table_count, column_count = self._cache.save_schema(conn_id, tree)
            elapsed_ms = int(round((time.monotonic() - started_at) * 1000))
            _on_progress("complete", f"{table_count} objects, {column_count} columns")
            return {
                "schemas": tree,
                "table_count": table_count,
                "column_count": column_count,
                "elapsed_ms": elapsed_ms,
            }
        finally:
            with self._tasks_lock:
                self._active_tasks.pop(task_id, None)

    def _handle_task_cancel(self, params: dict[str, Any]) -> dict[str, Any]:
        task_id = self._require_str(params, "task_id")
        with self._tasks_lock:
            handle = self._active_tasks.get(task_id)

        if handle is None:
            return {"cancelled": False}

        handle.cancel_event.set()
        if handle.cancel_fn is not None:
            try:
                handle.cancel_fn()
            except Exception as exc:  # noqa: BLE001
                logger.warning("Cancel callback for task %s raised: %s", task_id, exc)

        self.emit_progress(
            task_id=handle.task_id,
            conn_id=handle.conn_id,
            kind=handle.kind,
            phase="cancelling",
            detail="Cancellation requested",
            started_at=handle.started_at,
        )
        return {"cancelled": True}

    def cancel_all_tasks(self) -> None:
        """Signal cancellation for every currently active task."""
        with self._tasks_lock:
            handles = list(self._active_tasks.values())
        for handle in handles:
            handle.cancel_event.set()
            if handle.cancel_fn is not None:
                try:
                    handle.cancel_fn()
                except Exception:  # noqa: BLE001
                    logger.debug("Ignoring cancel error during shutdown", exc_info=True)

    def request_stop(self, *, cancel_active: bool = True) -> None:
        """Request the read loop to stop, optionally cancelling active tasks."""
        self._stop_event.set()
        if cancel_active:
            self.cancel_all_tasks()

    def shutdown(self, *, cancel_active: bool = False) -> None:
        """Shut down thread pools and close all open database connections."""
        with self._shutdown_lock:
            if self._is_shutdown:
                return
            self._is_shutdown = True

        self._stop_event.set()
        if cancel_active:
            self.cancel_all_tasks()

        self._control_executor.shutdown(wait=True)
        self._executor.shutdown(wait=True)

        with self._conn_lock:
            adapters = list(self._connections.values())
            self._connections.clear()
        for adapter in adapters:
            try:
                adapter.disconnect()
            except Exception:  # noqa: BLE001
                logger.debug("Ignoring disconnect error during shutdown", exc_info=True)
        self._cache.close()
        logger.info("sequ-el JSON-RPC server stopped")
