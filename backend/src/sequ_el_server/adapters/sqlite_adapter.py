"""SQLite database adapter for Milestone 1 development and testing."""

from __future__ import annotations

import contextlib
import sqlite3
import threading
import time
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any
from urllib.parse import quote

from sequ_el_server.adapters.base import (
    ColumnMeta,
    ConnectionConfig,
    ConnectionError,
    DatabaseAdapter,
    ExplainResult,
    ProgressCallback,
    QueryResult,
    ReadOnlyViolationError,
    SqlExecutionError,
    TaskCancelledError,
    detect_mutating_keyword,
    infer_column_kind_from_values,
    normalize_type_name,
    serialize_rows,
)
from sequ_el_server.lexer import bind_params_for_dialect


class SQLiteAdapter(DatabaseAdapter):
    """SQLite3 adapter supporting fetchmany(limit + 1), split timing, and interrupt()."""

    def __init__(self, config: ConnectionConfig) -> None:
        super().__init__(config)
        self._conn: sqlite3.Connection | None = None

    def _resolve_db_target(self) -> tuple[str, bool]:
        raw_path = (
            self.config.params.get("database")
            or self.config.params.get("path")
            or ":memory:"
        )
        db_str = str(raw_path)
        if db_str == ":memory:":
            return (":memory:", False)

        expanded = str(Path(db_str).expanduser())
        if self.config.read_only:
            if not Path(expanded).exists():
                raise ConnectionError(f"SQLite database file not found: {expanded}")
            uri = f"file:{quote(expanded)}?mode=ro"
            return (uri, True)
        return (expanded, False)

    def connect(self) -> str:
        target, use_uri = self._resolve_db_target()
        try:
            conn = sqlite3.connect(
                target,
                uri=use_uri,
                check_same_thread=False,
                isolation_level=None,
            )
            if self.config.read_only:
                conn.execute("PRAGMA query_only = ON")
        except sqlite3.Error as exc:
            raise ConnectionError(f"Failed to connect to SQLite ({target}): {exc}") from exc

        self._conn = conn
        return f"SQLite {sqlite3.sqlite_version}"

    def disconnect(self) -> None:
        with self._exec_lock:
            conn = self._conn
            self._conn = None
            if conn is not None:
                with contextlib.suppress(sqlite3.Error):
                    conn.close()

    def cancel_active(self) -> bool:
        conn = self._conn
        if conn is None:
            return False
        conn.interrupt()
        return True

    def execute(
        self,
        sql: str,
        *,
        limit: int = 500,
        max_cell_chars: int = 4096,
        params: dict[str, Any] | None = None,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
    ) -> QueryResult:
        conn = self._conn
        if conn is None:
            raise ConnectionError(f"Connection '{self.config.conn_id}' is not connected")

        if self.config.read_only:
            mut_kw = detect_mutating_keyword(sql)
            if mut_kw is not None:
                raise ReadOnlyViolationError(
                    f"{mut_kw} statement blocked on read-only connection '{self.config.conn_id}'"
                )

        with self._exec_lock:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Query cancelled before execution")

            if self._conn is None:
                raise ConnectionError(f"Connection '{self.config.conn_id}' is disconnected")

            cursor = self._conn.cursor()
            try:
                if on_progress is not None:
                    on_progress("executing", "Executing SQL statement")

                t_exec_start = time.perf_counter()
                if params:
                    bound_sql, bound_params = bind_params_for_dialect(sql, params, "sqlite")
                    cursor.execute(bound_sql, bound_params)
                else:
                    cursor.execute(sql)
                t_exec_end = time.perf_counter()
                exec_ms = int(round((t_exec_end - t_exec_start) * 1000))

                if cancel_event is not None and cancel_event.is_set():
                    raise TaskCancelledError("Query cancelled after execution")

                t_fetch_start = time.perf_counter()
                if cursor.description is None:
                    raw_rows: list[tuple[Any, ...]] = []
                    has_more = False
                    columns: list[ColumnMeta] = []
                else:
                    if on_progress is not None:
                        on_progress("fetching", "Fetching result rows")
                    if limit > 0:
                        fetched = cursor.fetchmany(limit + 1)
                        has_more = len(fetched) > limit
                        raw_rows = fetched[:limit]
                    else:
                        raw_rows = cursor.fetchall()
                        has_more = False

                    col_names = [desc[0] for desc in cursor.description]
                    columns = []
                    for col_idx, name in enumerate(col_names):
                        col_values = [row[col_idx] for row in raw_rows]
                        kind, raw_type = infer_column_kind_from_values(col_values)
                        columns.append(
                            ColumnMeta(
                                name=name,
                                raw_type=raw_type,
                                kind=kind,
                                nullable=True,
                            )
                        )
                t_fetch_end = time.perf_counter()
                fetch_ms = int(round((t_fetch_end - t_fetch_start) * 1000))

                rows, truncated_cells, payload_bytes = serialize_rows(
                    raw_rows,
                    max_cell_chars=max_cell_chars,
                )
                return QueryResult(
                    columns=columns,
                    rows=rows,
                    truncated_cells=truncated_cells,
                    row_count=len(rows),
                    has_more=has_more,
                    exec_ms=exec_ms,
                    fetch_ms=fetch_ms,
                    payload_bytes=payload_bytes,
                    warnings=[],
                )
            except sqlite3.OperationalError as exc:
                msg = str(exc)
                lower = msg.lower()
                if (cancel_event is not None and cancel_event.is_set()) or "interrupted" in lower:
                    raise TaskCancelledError("Query cancelled") from exc
                if self.config.read_only and ("readonly" in lower or "read-only" in lower):
                    raise ReadOnlyViolationError(
                        f"Write statement blocked on read-only connection: {msg}"
                    ) from exc
                raise SqlExecutionError(msg) from exc
            except sqlite3.Error as exc:
                raise SqlExecutionError(str(exc)) from exc
            finally:
                with contextlib.suppress(sqlite3.Error):
                    cursor.close()

    @staticmethod
    def _quote_ident(name: str) -> str:
        return '"' + name.replace('"', '""') + '"'

    def _introspect_with_conn(
        self,
        conn: sqlite3.Connection,
        schemas: list[str] | None,
        cancel_event: threading.Event | None,
        on_progress: ProgressCallback | None,
    ) -> dict[str, Any]:
        allow = set(schemas) if schemas else None
        tree: dict[str, dict[str, Any]] = {}

        db_rows = conn.execute("PRAGMA database_list").fetchall()
        schema_names = [str(r[1]) for r in db_rows if allow is None or str(r[1]) in allow]

        for schema_name in schema_names:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Schema refresh cancelled")

            if on_progress is not None:
                on_progress("introspecting", f"Inspecting SQLite schema '{schema_name}'")

            q_schema = self._quote_ident(schema_name)
            obj_rows = conn.execute(
                f"SELECT name, type FROM {q_schema}.sqlite_master "
                "WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' "
                "ORDER BY name"
            ).fetchall()

            tables: dict[str, list[dict[str, Any]]] = {}
            views: dict[str, list[dict[str, Any]]] = {}
            for obj_name_raw, obj_type_raw in obj_rows:
                if cancel_event is not None and cancel_event.is_set():
                    raise TaskCancelledError("Schema refresh cancelled")

                obj_name = str(obj_name_raw)
                obj_type = str(obj_type_raw).lower()
                q_obj = self._quote_ident(obj_name)
                col_rows = conn.execute(f"PRAGMA {q_schema}.table_info({q_obj})").fetchall()
                cols = [
                    {
                        "name": str(col[1]),
                        "raw_type": str(col[2] or "UNKNOWN"),
                        "kind": normalize_type_name(str(col[2] or "")),
                        "nullable": not bool(col[3]),
                    }
                    for col in col_rows
                ]
                if obj_type == "view":
                    views[obj_name] = cols
                else:
                    tables[obj_name] = cols

            tree[schema_name] = {
                "tables": tables,
                "views": views,
                "functions": [],
            }

        return tree

    def introspect_schema(
        self,
        schemas: list[str] | None = None,
        *,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
        register_cancel: Callable[[Callable[[], bool]], None] | None = None,
    ) -> dict[str, Any]:
        """Introspect SQLite sqlite_master and PRAGMA table_info metadata."""
        if self._conn is None:
            raise ConnectionError(f"Connection '{self.config.conn_id}' is not connected")

        effective_schemas = schemas if schemas is not None else self.config.schemas
        raw_path = (
            self.config.params.get("database")
            or self.config.params.get("path")
            or ":memory:"
        )
        db_str = str(raw_path)

        # In-memory DBs cannot be opened on a separate connection; reuse interactive conn safely
        if db_str == ":memory:":
            if register_cancel is not None:
                register_cancel(self.cancel_active)
            with self._exec_lock:
                if self._conn is None:
                    raise ConnectionError(f"Connection '{self.config.conn_id}' is disconnected")
                try:
                    return self._introspect_with_conn(
                        self._conn, effective_schemas, cancel_event, on_progress
                    )
                except sqlite3.OperationalError as exc:
                    if (
                        cancel_event is not None and cancel_event.is_set()
                    ) or "interrupted" in str(exc).lower():
                        raise TaskCancelledError("Schema refresh cancelled") from exc
                    raise SqlExecutionError(str(exc)) from exc

        # File-backed DB: open a dedicated short-lived read-only worker connection
        expanded = str(Path(db_str).expanduser())
        uri = f"file:{quote(expanded)}?mode=ro"
        worker = sqlite3.connect(uri, uri=True, check_same_thread=False, isolation_level=None)
        if register_cancel is not None:
            def _cancel_worker() -> bool:
                worker.interrupt()
                return True

            register_cancel(_cancel_worker)
        try:
            return self._introspect_with_conn(worker, effective_schemas, cancel_event, on_progress)
        except sqlite3.OperationalError as exc:
            if (
                cancel_event is not None and cancel_event.is_set()
            ) or "interrupted" in str(exc).lower():
                raise TaskCancelledError("Schema refresh cancelled") from exc
            raise SqlExecutionError(str(exc)) from exc
        finally:
            with contextlib.suppress(sqlite3.Error):
                worker.close()

    @contextlib.contextmanager
    def open_export_stream(
        self,
        sql: str,
        *,
        batch_size: int = 10_000,
        limit: int | None = None,
        params: dict[str, Any] | None = None,
        cancel_event: threading.Event | None = None,
        register_cancel: Callable[[Callable[[], bool]], None] | None = None,
    ) -> Iterator[tuple[list[ColumnMeta], Iterator[list[tuple[Any, ...]]]]]:
        """Stream rows on a dedicated short-lived SQLite worker connection."""
        if self._conn is None:
            raise ConnectionError(f"Connection '{self.config.conn_id}' is not connected")

        if self.config.read_only:
            mut_kw = detect_mutating_keyword(sql)
            if mut_kw is not None:
                raise ReadOnlyViolationError(
                    f"{mut_kw} statement blocked on read-only connection '{self.config.conn_id}'"
                )

        if cancel_event is not None and cancel_event.is_set():
            raise TaskCancelledError("Export cancelled before execution")

        target, use_uri = self._resolve_db_target()
        is_memory = target == ":memory:"

        if is_memory:
            lock_ctx: contextlib.AbstractContextManager[Any] = self._exec_lock
            worker = self._conn
            close_worker = False
        else:
            lock_ctx = contextlib.nullcontext()
            try:
                worker = sqlite3.connect(
                    target,
                    uri=use_uri,
                    check_same_thread=False,
                    isolation_level=None,
                )
                if self.config.read_only:
                    worker.execute("PRAGMA query_only = ON")
            except sqlite3.Error as exc:
                raise ConnectionError(
                    f"Failed to open SQLite worker connection: {exc}"
                ) from exc
            close_worker = True

        if register_cancel is not None:
            def _cancel_worker() -> bool:
                worker.interrupt()
                return True

            register_cancel(_cancel_worker)

        with lock_ctx:
            cursor = worker.cursor()
            try:
                if params:
                    bound_sql, bound_params = bind_params_for_dialect(sql, params, "sqlite")
                    cursor.execute(bound_sql, bound_params)
                else:
                    cursor.execute(sql)

                if cursor.description is None:
                    columns: list[ColumnMeta] = []
                else:
                    columns = [
                        ColumnMeta(
                            name=str(desc[0]),
                            raw_type="UNKNOWN",
                            kind="unknown",
                            nullable=True,
                        )
                        for desc in cursor.description
                    ]

                def _batches() -> Iterator[list[tuple[Any, ...]]]:
                    if cursor.description is None:
                        return
                    yielded = 0
                    while True:
                        if cancel_event is not None and cancel_event.is_set():
                            raise TaskCancelledError("Export cancelled")
                        fetch_n = batch_size
                        if limit is not None:
                            remaining = limit - yielded
                            if remaining <= 0:
                                break
                            fetch_n = min(batch_size, remaining)
                        try:
                            chunk = cursor.fetchmany(fetch_n)
                        except sqlite3.OperationalError as exc:
                            msg = str(exc).lower()
                            if (
                                cancel_event is not None and cancel_event.is_set()
                            ) or "interrupted" in msg:
                                raise TaskCancelledError("Export cancelled") from exc
                            raise SqlExecutionError(str(exc)) from exc
                        if not chunk:
                            break
                        yielded += len(chunk)
                        yield chunk

                yield (columns, _batches())
            except sqlite3.OperationalError as exc:
                msg = str(exc)
                lower = msg.lower()
                if (
                    cancel_event is not None and cancel_event.is_set()
                ) or "interrupted" in lower:
                    raise TaskCancelledError("Export cancelled") from exc
                if self.config.read_only and ("readonly" in lower or "read-only" in lower):
                    raise ReadOnlyViolationError(msg) from exc
                raise SqlExecutionError(msg) from exc
            except sqlite3.Error as exc:
                raise SqlExecutionError(str(exc)) from exc
            finally:
                with contextlib.suppress(sqlite3.Error):
                    cursor.close()
                if close_worker:
                    with contextlib.suppress(sqlite3.Error):
                        worker.close()

    def explain(
        self,
        sql: str,
        *,
        analyze: bool = False,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
    ) -> ExplainResult:
        """Execute SQLite EXPLAIN QUERY PLAN (plus optional timed run for analyze)."""
        if self._conn is None:
            raise ConnectionError(f"Connection '{self.config.conn_id}' is not connected")

        if analyze and self.config.read_only:
            mut_kw = detect_mutating_keyword(sql)
            if mut_kw is not None:
                raise ReadOnlyViolationError(
                    f"EXPLAIN ANALYZE of {mut_kw} blocked on read-only connection "
                    f"'{self.config.conn_id}'"
                )

        with self._exec_lock:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Explain cancelled before execution")
            if self._conn is None:
                raise ConnectionError(f"Connection '{self.config.conn_id}' is disconnected")

            cursor = self._conn.cursor()
            try:
                if on_progress is not None:
                    on_progress("explaining", "Running EXPLAIN QUERY PLAN")
                t0 = time.perf_counter()
                cursor.execute(f"EXPLAIN QUERY PLAN {sql}")
                plan_rows = cursor.fetchall()

                # Build indented tree from SQLite (id, parent, notused, detail) rows
                depths: dict[int, int] = {0: 0}
                lines = ["QUERY PLAN"]
                for row in plan_rows:
                    if len(row) >= 4:
                        node_id, parent_id, _notused, detail = row[0], row[1], row[2], row[3]
                        depth = depths.get(int(parent_id), 0) + 1
                        depths[int(node_id)] = depth
                        indent = "   " * (depth - 1)
                        lines.append(f"{indent}|--{detail}")
                    else:
                        lines.append(" | ".join(str(v) for v in row))

                if analyze:
                    if on_progress is not None:
                        on_progress("explaining", "Timing actual SQLite execution")
                    t_run = time.perf_counter()
                    cursor.execute(sql)
                    actual_rows = 0
                    if cursor.description is not None:
                        while True:
                            if cancel_event is not None and cancel_event.is_set():
                                raise TaskCancelledError("Explain cancelled")
                            chunk = cursor.fetchmany(10_000)
                            if not chunk:
                                break
                            actual_rows += len(chunk)
                    run_ms = (time.perf_counter() - t_run) * 1000.0
                    lines.append("")
                    lines.append(f"Actual execution: {actual_rows} rows in {run_ms:.2f} ms")

                exec_ms = int(round((time.perf_counter() - t0) * 1000))
                return ExplainResult(plan_text="\n".join(lines), exec_ms=exec_ms)
            except sqlite3.OperationalError as exc:
                msg = str(exc)
                lower = msg.lower()
                if (cancel_event is not None and cancel_event.is_set()) or "interrupted" in lower:
                    raise TaskCancelledError("Explain cancelled") from exc
                if self.config.read_only and ("readonly" in lower or "read-only" in lower):
                    raise ReadOnlyViolationError(msg) from exc
                raise SqlExecutionError(msg) from exc
            except sqlite3.Error as exc:
                raise SqlExecutionError(str(exc)) from exc
            finally:
                with contextlib.suppress(sqlite3.Error):
                    cursor.close()
