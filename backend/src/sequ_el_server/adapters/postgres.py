"""PostgreSQL database adapter built on psycopg v3."""

from __future__ import annotations

import contextlib
import threading
import time
from collections.abc import Callable, Iterator
from typing import Any

import psycopg
from psycopg import errors as pg_errors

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
    normalize_type_name,
    offset_to_line_col,
    serialize_rows,
)
from sequ_el_server.auth import AuthError, AuthProvider, parse_auth_config
from sequ_el_server.lexer import bind_params_for_dialect

_PG_CATALOG_BULK_SQL = """
SELECT
    'column' AS entry_type,
    n.nspname AS schema_name,
    c.relname AS object_name,
    c.relkind::text AS object_kind,
    a.attname AS column_name,
    pg_catalog.format_type(a.atttypid, a.atttypmod) AS raw_type,
    NOT a.attnotnull AS nullable,
    a.attnum::integer AS ordinal
FROM pg_catalog.pg_class c
JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f')
  AND a.attnum > 0
  AND NOT a.attisdropped
  AND {schema_filter}
UNION ALL
SELECT
    'function' AS entry_type,
    n.nspname AS schema_name,
    p.proname AS object_name,
    p.prokind::text AS object_kind,
    pg_catalog.pg_get_function_identity_arguments(p.oid) AS column_name,
    pg_catalog.format_type(p.prorettype, NULL) AS raw_type,
    TRUE AS nullable,
    0 AS ordinal
FROM pg_catalog.pg_proc p
JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
WHERE p.prokind IN ('f', 'p')
  AND {schema_filter}
ORDER BY entry_type, schema_name, object_name, ordinal
"""


def _is_auth_failure(exc: psycopg.Error) -> bool:
    sqlstate = getattr(exc, "sqlstate", None) or ""
    if sqlstate.startswith("28"):
        return True
    msg = str(exc).lower()
    return any(
        needle in msg
        for needle in (
            "password authentication failed",
            "fe_sendauth",
            "no password supplied",
            "authentication failed",
            "role ",
        )
        if needle != "role " or "does not exist" in msg
    )


def _extract_pg_error_data(exc: psycopg.Error, sql: str) -> tuple[str, dict[str, Any]]:
    """Extract clean message and structured line/column/sqlstate metadata from psycopg.Error."""
    diag = getattr(exc, "diag", None)
    primary = getattr(diag, "message_primary", None) if diag is not None else None
    message = primary or str(exc).strip()
    data: dict[str, Any] = {}

    sqlstate = getattr(exc, "sqlstate", None) or (
        getattr(diag, "sqlstate", None) if diag is not None else None
    )
    if sqlstate:
        data["sqlstate"] = sqlstate

    raw_pos = getattr(diag, "statement_position", None) if diag is not None else None
    if raw_pos is not None:
        with contextlib.suppress(ValueError, TypeError):
            pos_int = int(raw_pos)
            line, col = offset_to_line_col(sql, pos_int)
            data["line"] = line
            data["column"] = col
            data["position"] = pos_int

    if diag is not None:
        detail = getattr(diag, "message_detail", None)
        hint = getattr(diag, "message_hint", None)
        if detail:
            data["detail"] = detail
        if hint:
            data["hint"] = hint

    return (message, data)


class PostgresAdapter(DatabaseAdapter):
    """PostgreSQL adapter using psycopg v3 with native cancel() and pg_catalog introspection."""

    def __init__(
        self,
        config: ConnectionConfig,
        *,
        connect_fn: Any = None,
    ) -> None:
        super().__init__(config)
        self._auth_provider = AuthProvider(parse_auth_config(config.auth))
        self._connect_fn = connect_fn or psycopg.connect
        self._conn: Any = None

    def _build_connect_kwargs(self) -> tuple[str | None, dict[str, Any]]:
        params = dict(self.config.params)
        dsn = params.pop("dsn", None) or params.pop("conninfo", None)

        kwargs: dict[str, Any] = {"autocommit": True}
        if "database" in params and "dbname" not in params:
            params["dbname"] = params.pop("database")

        for key in (
            "host",
            "port",
            "dbname",
            "sslmode",
            "connect_timeout",
            "options",
            "application_name",
        ):
            if key in params and params[key] is not None:
                kwargs[key] = params[key]

        kwargs.setdefault("application_name", "sequ-el")

        user, password = self._auth_provider.get_password_credentials()
        if user is not None:
            kwargs["user"] = user
        elif "user" in params and params["user"] is not None:
            kwargs["user"] = params["user"]
        if password is not None:
            kwargs["password"] = password
        elif "password" in params and params["password"] is not None:
            kwargs["password"] = params["password"]

        return (str(dsn) if dsn else None, kwargs)

    def _open_connection(self) -> Any:
        dsn, kwargs = self._build_connect_kwargs()
        try:
            conn = self._connect_fn(dsn, **kwargs) if dsn else self._connect_fn(**kwargs)
            if self.config.read_only:
                with conn.cursor() as cur:
                    cur.execute("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY")
            return conn
        except psycopg.Error as exc:
            if _is_auth_failure(exc):
                raise AuthError(f"PostgreSQL authentication failed: {exc}") from exc
            raise ConnectionError(f"Failed to connect to PostgreSQL: {exc}") from exc

    def connect(self) -> str:
        conn = self._open_connection()
        try:
            with conn.cursor() as cur:
                cur.execute("SHOW server_version")
                row = cur.fetchone()
            ver = row[0] if row else "unknown"
        except psycopg.Error as exc:
            with contextlib.suppress(Exception):
                conn.close()
            raise ConnectionError(f"Failed to query PostgreSQL server version: {exc}") from exc

        self._conn = conn
        return f"PostgreSQL {ver}"

    def disconnect(self) -> None:
        with self._exec_lock:
            conn = self._conn
            self._conn = None
            if conn is not None:
                with contextlib.suppress(Exception):
                    conn.close()

    def cancel_active(self) -> bool:
        conn = self._conn
        if conn is None:
            return False
        conn.cancel()
        return True

    def _resolve_raw_type(self, conn: Any, type_code: int | None) -> str:
        if type_code is None:
            return "unknown"
        adapters = getattr(conn, "adapters", None)
        types_reg = getattr(adapters, "types", None) if adapters is not None else None
        if types_reg is not None:
            info = types_reg.get(type_code)
            if info is not None and getattr(info, "name", None):
                return str(info.name)
        return str(type_code)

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
        if self._conn is None:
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

            conn = self._conn
            if conn is None:
                raise ConnectionError(f"Connection '{self.config.conn_id}' is disconnected")

            warnings: list[str] = []

            def _notice_handler(diag: Any) -> None:
                msg = getattr(diag, "message_primary", None) or str(diag)
                if msg:
                    warnings.append(str(msg))

            has_notice_api = hasattr(conn, "add_notice_handler") and hasattr(
                conn, "remove_notice_handler"
            )
            if has_notice_api:
                conn.add_notice_handler(_notice_handler)

            cursor = conn.cursor()
            try:
                if on_progress is not None:
                    on_progress("executing", "Executing SQL statement")

                t_exec_start = time.perf_counter()
                if params:
                    bound_sql, bound_params = bind_params_for_dialect(sql, params, "postgres")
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

                    columns = []
                    for desc in cursor.description:
                        raw_type = self._resolve_raw_type(conn, getattr(desc, "type_code", None))
                        null_ok = getattr(desc, "null_ok", None)
                        columns.append(
                            ColumnMeta(
                                name=str(desc.name if hasattr(desc, "name") else desc[0]),
                                raw_type=raw_type,
                                kind=normalize_type_name(raw_type),
                                nullable=True if null_ok is None else bool(null_ok),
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
                    warnings=warnings,
                )
            except pg_errors.QueryCanceled as exc:
                raise TaskCancelledError("Query cancelled") from exc
            except pg_errors.ReadOnlySqlTransaction as exc:
                raise ReadOnlyViolationError(
                    f"Write statement blocked by PostgreSQL read-only transaction: {exc}"
                ) from exc
            except psycopg.Error as exc:
                if cancel_event is not None and cancel_event.is_set():
                    raise TaskCancelledError("Query cancelled") from exc
                sqlstate = getattr(exc, "sqlstate", None) or ""
                if sqlstate == "57014":
                    raise TaskCancelledError("Query cancelled") from exc
                if sqlstate == "25006":
                    raise ReadOnlyViolationError(
                        f"Write statement blocked by PostgreSQL read-only transaction: {exc}"
                    ) from exc
                if sqlstate.startswith("08") or getattr(conn, "closed", False):
                    raise ConnectionError(f"PostgreSQL connection error: {exc}") from exc
                msg, data = _extract_pg_error_data(exc, sql)
                raise SqlExecutionError(msg, data=data) from exc
            finally:
                with contextlib.suppress(Exception):
                    cursor.close()
                if has_notice_api:
                    with contextlib.suppress(Exception):
                        conn.remove_notice_handler(_notice_handler)

    def introspect_schema(
        self,
        schemas: list[str] | None = None,
        *,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
        register_cancel: Callable[[Callable[[], bool]], None] | None = None,
    ) -> dict[str, Any]:
        """Bulk-introspect pg_catalog tables, views, columns, and functions in one round-trip."""
        effective_schemas = schemas if schemas is not None else self.config.schemas
        if effective_schemas:
            schema_filter = "n.nspname = ANY(%s)"
            schema_list = list(effective_schemas)
            query_params: tuple[Any, ...] | None = (schema_list, schema_list)
        else:
            schema_filter = (
                "n.nspname NOT IN ('pg_catalog', 'information_schema') "
                "AND n.nspname NOT LIKE 'pg_toast%%'"
            )
            query_params = None

        tree: dict[str, dict[str, Any]] = {}

        def _ensure_schema(name: str) -> dict[str, Any]:
            if name not in tree:
                tree[name] = {"tables": {}, "views": {}, "functions": []}
            return tree[name]

        if cancel_event is not None and cancel_event.is_set():
            raise TaskCancelledError("Schema refresh cancelled")

        worker = self._open_connection()
        if register_cancel is not None:
            def _cancel_worker() -> bool:
                worker.cancel()
                return True

            register_cancel(_cancel_worker)

        try:
            if on_progress is not None:
                on_progress("introspecting", "Querying pg_catalog metadata")
            with worker.cursor() as cur:
                bulk_sql = _PG_CATALOG_BULK_SQL.format(schema_filter=schema_filter)
                if query_params is not None:
                    cur.execute(bulk_sql, query_params)
                else:
                    cur.execute(bulk_sql)
                for (
                    entry_type,
                    schema_name,
                    obj_name,
                    obj_kind,
                    col_or_args,
                    raw_type,
                    nullable,
                    _ordinal,
                ) in cur.fetchall():
                    entry = _ensure_schema(str(schema_name))
                    if entry_type == "function":
                        entry["functions"].append(
                            {
                                "name": str(obj_name),
                                "arguments": str(col_or_args or ""),
                                "return_type": str(raw_type or ""),
                            }
                        )
                    else:
                        bucket = "views" if obj_kind in ("v", "m") else "tables"
                        entry[bucket].setdefault(str(obj_name), []).append(
                            {
                                "name": str(col_or_args),
                                "raw_type": str(raw_type),
                                "kind": normalize_type_name(str(raw_type)),
                                "nullable": bool(nullable),
                            }
                        )
        except pg_errors.QueryCanceled as exc:
            raise TaskCancelledError("Schema refresh cancelled") from exc
        except psycopg.Error as exc:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Schema refresh cancelled") from exc
            msg, data = _extract_pg_error_data(exc, "")
            raise SqlExecutionError(f"Schema introspection failed: {msg}", data=data) from exc
        finally:
            with contextlib.suppress(Exception):
                worker.close()

        return tree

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
        """Stream rows on a dedicated short-lived PostgreSQL worker connection."""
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

        worker = self._open_connection()
        if register_cancel is not None:
            def _cancel_worker() -> bool:
                worker.cancel()
                return True

            register_cancel(_cancel_worker)

        cursor = worker.cursor()
        try:
            if params:
                bound_sql, bound_params = bind_params_for_dialect(sql, params, "postgres")
                cursor.execute(bound_sql, bound_params)
            else:
                cursor.execute(sql)

            if cursor.description is None:
                columns: list[ColumnMeta] = []
            else:
                columns = []
                for desc in cursor.description:
                    raw_type = self._resolve_raw_type(worker, getattr(desc, "type_code", None))
                    null_ok = getattr(desc, "null_ok", None)
                    columns.append(
                        ColumnMeta(
                            name=str(desc.name if hasattr(desc, "name") else desc[0]),
                            raw_type=raw_type,
                            kind=normalize_type_name(raw_type),
                            nullable=True if null_ok is None else bool(null_ok),
                        )
                    )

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
                    except pg_errors.QueryCanceled as exc:
                        raise TaskCancelledError("Export cancelled") from exc
                    except psycopg.Error as exc:
                        if cancel_event is not None and cancel_event.is_set():
                            raise TaskCancelledError("Export cancelled") from exc
                        msg, data = _extract_pg_error_data(exc, sql)
                        raise SqlExecutionError(msg, data=data) from exc
                    if not chunk:
                        break
                    yielded += len(chunk)
                    yield chunk

            yield (columns, _batches())
        except pg_errors.QueryCanceled as exc:
            raise TaskCancelledError("Export cancelled") from exc
        except pg_errors.ReadOnlySqlTransaction as exc:
            raise ReadOnlyViolationError(
                f"Write statement blocked by PostgreSQL read-only transaction: {exc}"
            ) from exc
        except psycopg.Error as exc:
            if cancel_event is not None and cancel_event.is_set():
                raise TaskCancelledError("Export cancelled") from exc
            msg, data = _extract_pg_error_data(exc, sql)
            raise SqlExecutionError(msg, data=data) from exc
        finally:
            with contextlib.suppress(Exception):
                cursor.close()
            with contextlib.suppress(Exception):
                worker.close()

    def explain(
        self,
        sql: str,
        *,
        analyze: bool = False,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
    ) -> ExplainResult:
        """Execute PostgreSQL EXPLAIN (BUFFERS, FORMAT TEXT) or EXPLAIN (ANALYZE, BUFFERS)."""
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
            conn = self._conn
            if conn is None:
                raise ConnectionError(f"Connection '{self.config.conn_id}' is disconnected")

            explain_prefix = (
                "EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)"
                if analyze
                else "EXPLAIN (BUFFERS, FORMAT TEXT)"
            )
            cursor = conn.cursor()
            try:
                if on_progress is not None:
                    on_progress("explaining", f"Running {explain_prefix}")
                t0 = time.perf_counter()
                cursor.execute(f"{explain_prefix} {sql}")
                rows = cursor.fetchall()
                exec_ms = int(round((time.perf_counter() - t0) * 1000))
                plan_text = "\n".join(str(r[0]) for r in rows)
                return ExplainResult(plan_text=plan_text, exec_ms=exec_ms)
            except pg_errors.QueryCanceled as exc:
                raise TaskCancelledError("Explain cancelled") from exc
            except pg_errors.ReadOnlySqlTransaction as exc:
                raise ReadOnlyViolationError(
                    f"EXPLAIN ANALYZE blocked by PostgreSQL read-only transaction: {exc}"
                ) from exc
            except psycopg.Error as exc:
                if cancel_event is not None and cancel_event.is_set():
                    raise TaskCancelledError("Explain cancelled") from exc
                msg, data = _extract_pg_error_data(exc, sql)
                raise SqlExecutionError(msg, data=data) from exc
            finally:
                with contextlib.suppress(Exception):
                    cursor.close()
