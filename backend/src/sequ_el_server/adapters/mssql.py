"""Microsoft SQL Server adapter built on pyodbc + ODBC Driver 18."""

from __future__ import annotations

import contextlib
import datetime
import re
import struct
import threading
import time
import uuid
from collections.abc import Callable, Iterator
from decimal import Decimal
from typing import Any

from sequ_el_server.adapters.base import (
    ColumnKind,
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
    serialize_rows,
)
from sequ_el_server.auth import AuthError, AuthProvider, parse_auth_config
from sequ_el_server.lexer import bind_params_for_dialect

DEFAULT_ODBC_DRIVER = "ODBC Driver 18 for SQL Server"
SQL_SS_TIMESTAMPOFFSET = -155

_MSSQL_CATALOG_BULK_SQL = """
SELECT
    'column' AS entry_type,
    s.name AS schema_name,
    o.name AS object_name,
    RTRIM(o.type) AS object_kind,
    c.name AS column_name,
    CASE
        WHEN t.name IN ('nvarchar', 'nchar') THEN
            t.name + '(' + CASE WHEN c.max_length = -1 THEN 'max'
                                ELSE CAST(c.max_length / 2 AS varchar(10)) END + ')'
        WHEN t.name IN ('varchar', 'char', 'varbinary', 'binary') THEN
            t.name + '(' + CASE WHEN c.max_length = -1 THEN 'max'
                                ELSE CAST(c.max_length AS varchar(10)) END + ')'
        WHEN t.name IN ('decimal', 'numeric') THEN
            t.name + '(' + CAST(c.precision AS varchar(10)) + ','
                         + CAST(c.scale AS varchar(10)) + ')'
        WHEN t.name IN ('datetime2', 'datetimeoffset', 'time') THEN
            t.name + '(' + CAST(c.scale AS varchar(10)) + ')'
        ELSE t.name
    END AS raw_type,
    c.is_nullable AS nullable,
    c.column_id AS ordinal
FROM sys.objects o
JOIN sys.schemas s ON s.schema_id = o.schema_id
JOIN sys.columns c ON c.object_id = o.object_id
JOIN sys.types t ON t.user_type_id = c.user_type_id
WHERE o.type IN ('U', 'V')
  AND o.is_ms_shipped = 0
  AND {schema_filter}
UNION ALL
SELECT
    'function' AS entry_type,
    s.name AS schema_name,
    o.name AS object_name,
    RTRIM(o.type) AS object_kind,
    '' AS column_name,
    o.type_desc AS raw_type,
    CAST(1 AS bit) AS nullable,
    0 AS ordinal
FROM sys.objects o
JOIN sys.schemas s ON s.schema_id = o.schema_id
WHERE o.type IN ('FN', 'IF', 'TF', 'P')
  AND o.is_ms_shipped = 0
  AND {schema_filter}
ORDER BY entry_type, schema_name, object_name, ordinal
"""

_LINE_RE = re.compile(r"\bLine\s+(\d+)\b", re.IGNORECASE)
_UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)


def decode_datetimeoffset(dto_value: bytes) -> datetime.datetime:
    """Decode SQL Server DATETIMEOFFSET (-155) binary struct to aware datetime."""
    year, month, day, hour, minute, second, frac_ns, tz_hour, tz_min = struct.unpack(
        "<6hI2h", dto_value
    )
    tz = datetime.timezone(datetime.timedelta(hours=tz_hour, minutes=tz_min))
    microsecond = min(999_999, frac_ns // 1000)
    return datetime.datetime(year, month, day, hour, minute, second, microsecond, tzinfo=tz)


def _escape_odbc_value(value: str) -> str:
    """Escape ODBC connection-string values containing special characters."""
    if any(ch in value for ch in (";", "{", "}", " ")):
        return "{" + value.replace("}", "}}") + "}"
    return value


def _extract_odbc_sqlstate(exc: Exception) -> str:
    args = getattr(exc, "args", ())
    if args and isinstance(args[0], str) and len(args[0]) == 5:
        return args[0].upper()
    return ""


def _is_odbc_auth_error(exc: Exception) -> bool:
    sqlstate = _extract_odbc_sqlstate(exc)
    if sqlstate == "28000":
        return True
    msg = str(exc).lower()
    return "login failed" in msg or "(18456)" in msg or "token" in msg and "expired" in msg


def _is_odbc_cancel_error(exc: Exception) -> bool:
    sqlstate = _extract_odbc_sqlstate(exc)
    if sqlstate == "HY008":
        return True
    msg = str(exc).lower()
    return "operation canceled" in msg or "query canceled" in msg


def _is_odbc_readonly_error(exc: Exception) -> bool:
    msg = str(exc).lower()
    return "read-only" in msg or "readonly" in msg or "(3906)" in msg


def _is_odbc_connection_error(exc: Exception) -> bool:
    sqlstate = _extract_odbc_sqlstate(exc)
    if sqlstate.startswith("08"):
        return True
    msg = str(exc).lower()
    return any(
        needle in msg
        for needle in (
            "tcp provider",
            "server was not found",
            "communication link failure",
            "login timeout expired",
            "connection is closed",
        )
    )


def _extract_mssql_error_data(exc: Exception) -> tuple[str, dict[str, Any]]:
    msg = str(exc).strip()
    data: dict[str, Any] = {}
    sqlstate = _extract_odbc_sqlstate(exc)
    if sqlstate:
        data["sqlstate"] = sqlstate
    line_match = _LINE_RE.search(msg)
    if line_match:
        data["line"] = int(line_match.group(1))
    return (msg, data)


def _normalize_pyodbc_column(
    desc: tuple[Any, ...],
    sample_values: list[Any],
) -> ColumnMeta:
    """Map pyodbc cursor.description tuple into normalized ColumnMeta."""
    name = str(desc[0])
    type_code = desc[1] if len(desc) > 1 else None
    precision = desc[4] if len(desc) > 4 else None
    scale = desc[5] if len(desc) > 5 else None
    null_ok = desc[6] if len(desc) > 6 else None
    nullable = True if null_ok is None else bool(null_ok)

    if isinstance(type_code, str):
        raw_type = type_code
        kind = normalize_type_name(raw_type)
        return ColumnMeta(name=name, raw_type=raw_type, kind=kind, nullable=nullable)

    raw_type: str
    kind: ColumnKind
    if type_code is bool:
        raw_type, kind = ("bit", "bool")
    elif type_code is int:
        raw_type, kind = ("bigint", "int")
    elif type_code is float:
        raw_type, kind = ("float", "float")
    elif type_code is Decimal:
        raw_type = (
            f"decimal({precision},{scale})" if precision and scale is not None else "decimal"
        )
        kind = "decimal"
    elif type_code is datetime.datetime:
        raw_type, kind = ("datetime2", "datetime")
    elif type_code is datetime.date:
        raw_type, kind = ("date", "date")
    elif type_code is datetime.time:
        raw_type, kind = ("time", "datetime")
    elif type_code in (bytes, bytearray):
        raw_type, kind = ("varbinary", "binary")
    elif type_code is uuid.UUID:
        raw_type, kind = ("uniqueidentifier", "string")
    elif type_code is str:
        non_null = [v for v in sample_values if isinstance(v, str)]
        if non_null and all(_UUID_RE.match(v) for v in non_null[:10]):
            raw_type, kind = ("uniqueidentifier", "string")
        else:
            raw_type, kind = ("nvarchar", "string")
    else:
        raw_type, kind = ("unknown", "unknown")

    return ColumnMeta(name=name, raw_type=raw_type, kind=kind, nullable=nullable)


def _import_pyodbc() -> Any:
    try:
        import pyodbc
    except ImportError as exc:
        raise ConnectionError(
            "pyodbc is not installed. Install with `uv sync --extra mssql` "
            "and ensure Microsoft ODBC Driver 18 for SQL Server is available."
        ) from exc
    return pyodbc


class MSSQLAdapter(DatabaseAdapter):
    """Microsoft SQL Server adapter using pyodbc + ODBC Driver 18."""

    def __init__(
        self,
        config: ConnectionConfig,
        *,
        connect_fn: Any = None,
    ) -> None:
        super().__init__(config)
        self._auth_provider = AuthProvider(parse_auth_config(config.auth))
        self._connect_fn = connect_fn
        self._conn: Any = None
        self._cursor_lock = threading.Lock()
        self._active_cursor: Any = None

    def _get_connect_fn(self) -> Any:
        if self._connect_fn is not None:
            return self._connect_fn
        return _import_pyodbc().connect

    def _include_password_in_conn_str(self) -> bool:
        """Hook overridden by FabricAdapter (which injects Entra token via attrs_before)."""
        return self._auth_provider.config.auth_type == "password"

    def _build_connection_string(self) -> str:
        params = dict(self.config.params)
        raw_dsn = params.get("dsn") or params.get("connection_string")
        if raw_dsn:
            conn_str = str(raw_dsn)
            if self.config.read_only and "applicationintent=" not in conn_str.lower():
                sep = "" if conn_str.endswith(";") else ";"
                conn_str = f"{conn_str}{sep}ApplicationIntent=ReadOnly"
            return conn_str

        driver = str(params.get("driver") or DEFAULT_ODBC_DRIVER)
        server = str(params.get("server") or params.get("host") or "localhost")
        port = params.get("port")
        if port is not None and "," not in server:
            server = f"{server},{port}"

        database = params.get("database") or params.get("dbname")
        encrypt = params.get("encrypt", "yes")
        trust_cert = params.get("trust_server_certificate")
        app_intent = params.get("application_intent")
        if app_intent is None and self.config.read_only:
            app_intent = "ReadOnly"

        parts = [
            f"DRIVER={{{driver}}}",
            f"SERVER={_escape_odbc_value(server)}",
        ]
        if database:
            parts.append(f"DATABASE={_escape_odbc_value(str(database))}")
        if encrypt is not None:
            enc_val = "yes" if encrypt is True else ("no" if encrypt is False else str(encrypt))
            parts.append(f"Encrypt={enc_val}")
        if trust_cert is not None:
            tc_val = (
                "yes"
                if trust_cert is True
                else ("no" if trust_cert is False else str(trust_cert))
            )
            parts.append(f"TrustServerCertificate={tc_val}")
        if app_intent:
            parts.append(f"ApplicationIntent={app_intent}")

        if params.get("authentication"):
            parts.append(f"Authentication={params['authentication']}")

        if self._include_password_in_conn_str():
            user, password = self._auth_provider.get_password_credentials()
            if user is not None:
                parts.append(f"UID={_escape_odbc_value(user)}")
            if password is not None:
                parts.append(f"PWD={_escape_odbc_value(password)}")

        return ";".join(parts)

    def _build_connect_kwargs(self) -> dict[str, Any]:
        kwargs: dict[str, Any] = {"autocommit": True}
        timeout = self.config.params.get("timeout") or self.config.params.get("connect_timeout")
        if timeout is not None:
            kwargs["timeout"] = int(timeout)
        return kwargs

    def _configure_connection(self, conn: Any) -> None:
        if hasattr(conn, "add_output_converter"):
            conn.add_output_converter(SQL_SS_TIMESTAMPOFFSET, decode_datetimeoffset)

    def _open_connection(self) -> Any:
        connect_fn = self._get_connect_fn()
        conn_str = self._build_connection_string()
        kwargs = self._build_connect_kwargs()
        try:
            conn = connect_fn(conn_str, **kwargs)
            self._configure_connection(conn)
            return conn
        except Exception as exc:  # noqa: BLE001
            if _is_odbc_auth_error(exc):
                raise AuthError(f"MSSQL authentication failed: {exc}") from exc
            raise ConnectionError(f"Failed to connect to MSSQL: {exc}") from exc

    def connect(self) -> str:
        conn = self._open_connection()
        try:
            cur = conn.cursor()
            try:
                cur.execute("SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128))")
                row = cur.fetchone()
                ver = str(row[0]) if row and row[0] else "unknown"
            finally:
                with contextlib.suppress(Exception):
                    cur.close()
        except Exception as exc:  # noqa: BLE001
            with contextlib.suppress(Exception):
                conn.close()
            raise ConnectionError(f"Failed to query MSSQL server version: {exc}") from exc

        self._conn = conn
        return f"MSSQL {ver}"

    def disconnect(self) -> None:
        with self._exec_lock:
            conn = self._conn
            self._conn = None
            if conn is not None:
                with contextlib.suppress(Exception):
                    conn.close()

    def cancel_active(self) -> bool:
        with self._cursor_lock:
            cur = self._active_cursor
        if cur is None:
            return False
        cur.cancel()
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

            cursor = conn.cursor()
            with self._cursor_lock:
                self._active_cursor = cursor

            try:
                if on_progress is not None:
                    on_progress("executing", "Executing SQL statement")

                t_exec_start = time.perf_counter()
                if params:
                    bound_sql, bound_params = bind_params_for_dialect(sql, params, "mssql")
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
                        raw_rows = [tuple(r) for r in fetched[:limit]]
                    else:
                        raw_rows = [tuple(r) for r in cursor.fetchall()]
                        has_more = False

                    columns = [
                        _normalize_pyodbc_column(
                            desc,
                            [r[c_idx] for r in raw_rows if c_idx < len(r)],
                        )
                        for c_idx, desc in enumerate(cursor.description)
                    ]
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
            except TaskCancelledError:
                raise
            except ReadOnlyViolationError:
                raise
            except Exception as exc:  # noqa: BLE001
                if (cancel_event is not None and cancel_event.is_set()) or _is_odbc_cancel_error(
                    exc
                ):
                    raise TaskCancelledError("Query cancelled") from exc
                if _is_odbc_readonly_error(exc):
                    raise ReadOnlyViolationError(
                        f"Write statement blocked on read-only MSSQL database: {exc}"
                    ) from exc
                if _is_odbc_auth_error(exc):
                    raise AuthError(f"MSSQL authentication error: {exc}") from exc
                if _is_odbc_connection_error(exc):
                    raise ConnectionError(f"MSSQL connection error: {exc}") from exc
                msg, data = _extract_mssql_error_data(exc)
                raise SqlExecutionError(msg, data=data) from exc
            finally:
                with self._cursor_lock:
                    if self._active_cursor is cursor:
                        self._active_cursor = None
                with contextlib.suppress(Exception):
                    cursor.close()

    def introspect_schema(
        self,
        schemas: list[str] | None = None,
        *,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
        register_cancel: Callable[[Callable[[], bool]], None] | None = None,
    ) -> dict[str, Any]:
        """Bulk-introspect sys.schemas/sys.objects/sys.columns/sys.types in one round-trip."""
        effective_schemas = schemas if schemas is not None else self.config.schemas
        if effective_schemas:
            placeholders = ", ".join("?" for _ in effective_schemas)
            schema_filter = f"s.name IN ({placeholders})"
            schema_list = list(effective_schemas)
            query_params: list[Any] | None = schema_list + schema_list
        else:
            schema_filter = (
                "s.name NOT IN ('sys', 'INFORMATION_SCHEMA', 'guest') "
                "AND s.name NOT LIKE 'db_%'"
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
        cursor = worker.cursor()
        if register_cancel is not None:
            def _cancel_worker() -> bool:
                cursor.cancel()
                return True

            register_cancel(_cancel_worker)

        try:
            if on_progress is not None:
                on_progress("introspecting", "Querying SQL Server sys.* catalog")
            bulk_sql = _MSSQL_CATALOG_BULK_SQL.format(schema_filter=schema_filter)
            if query_params is not None:
                cursor.execute(bulk_sql, query_params)
            else:
                cursor.execute(bulk_sql)

            for row in cursor.fetchall():
                (
                    entry_type,
                    schema_name,
                    obj_name,
                    obj_kind,
                    col_name,
                    raw_type,
                    nullable,
                    _ordinal,
                ) = row
                entry = _ensure_schema(str(schema_name))
                if str(entry_type) == "function":
                    entry["functions"].append(
                        {
                            "name": str(obj_name),
                            "arguments": "",
                            "return_type": str(raw_type or ""),
                        }
                    )
                else:
                    bucket = "views" if str(obj_kind).strip().upper() == "V" else "tables"
                    entry[bucket].setdefault(str(obj_name), []).append(
                        {
                            "name": str(col_name),
                            "raw_type": str(raw_type),
                            "kind": normalize_type_name(str(raw_type)),
                            "nullable": bool(nullable),
                        }
                    )
        except Exception as exc:  # noqa: BLE001
            if (cancel_event is not None and cancel_event.is_set()) or _is_odbc_cancel_error(exc):
                raise TaskCancelledError("Schema refresh cancelled") from exc
            msg, data = _extract_mssql_error_data(exc)
            raise SqlExecutionError(f"Schema introspection failed: {msg}", data=data) from exc
        finally:
            with contextlib.suppress(Exception):
                cursor.close()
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
        """Stream rows on a dedicated short-lived MSSQL worker connection."""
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
        cursor = worker.cursor()
        if register_cancel is not None:
            def _cancel_worker() -> bool:
                cursor.cancel()
                return True

            register_cancel(_cancel_worker)

        try:
            if params:
                bound_sql, bound_params = bind_params_for_dialect(sql, params, "mssql")
                cursor.execute(bound_sql, bound_params)
            else:
                cursor.execute(sql)

            columns = (
                [_normalize_pyodbc_column(desc, []) for desc in cursor.description]
                if cursor.description is not None
                else []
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
                    except Exception as exc:  # noqa: BLE001
                        if (
                            cancel_event is not None and cancel_event.is_set()
                        ) or _is_odbc_cancel_error(exc):
                            raise TaskCancelledError("Export cancelled") from exc
                        msg, data = _extract_mssql_error_data(exc)
                        raise SqlExecutionError(msg, data=data) from exc
                    if not chunk:
                        break
                    yielded += len(chunk)
                    yield [tuple(r) for r in chunk]

            yield (columns, _batches())
        except TaskCancelledError:
            raise
        except ReadOnlyViolationError:
            raise
        except Exception as exc:  # noqa: BLE001
            if (cancel_event is not None and cancel_event.is_set()) or _is_odbc_cancel_error(exc):
                raise TaskCancelledError("Export cancelled") from exc
            msg, data = _extract_mssql_error_data(exc)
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
        """Execute MSSQL/Fabric SHOWPLAN_TEXT (estimate) or STATISTICS PROFILE/IO/TIME (analyze)."""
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

            cursor = conn.cursor()
            with self._cursor_lock:
                self._active_cursor = cursor

            try:
                t0 = time.perf_counter()
                if analyze:
                    if on_progress is not None:
                        on_progress("explaining", "Running STATISTICS PROFILE / IO / TIME")
                    cursor.execute("SET STATISTICS PROFILE ON")
                    cursor.execute("SET STATISTICS IO ON")
                    cursor.execute("SET STATISTICS TIME ON")
                    cursor.execute(sql)
                    lines: list[str] = []
                    set_idx = 0
                    while True:
                        if cursor.description is not None:
                            cols = [str(d[0]) for d in cursor.description]
                            rows = cursor.fetchall()
                            if "StmtText" in cols:
                                stmt_i = cols.index("StmtText")
                                rows_i = cols.index("Rows") if "Rows" in cols else None
                                exec_i = cols.index("Executes") if "Executes" in cols else None
                                cost_i = (
                                    cols.index("TotalSubtreeCost")
                                    if "TotalSubtreeCost" in cols
                                    else None
                                )
                                for r in rows:
                                    meta_parts = []
                                    if rows_i is not None:
                                        meta_parts.append(f"rows={r[rows_i]}")
                                    if exec_i is not None:
                                        meta_parts.append(f"execs={r[exec_i]}")
                                    if cost_i is not None and r[cost_i] is not None:
                                        meta_parts.append(f"cost={r[cost_i]}")
                                    suffix = f"  [{', '.join(meta_parts)}]" if meta_parts else ""
                                    lines.append(f"{r[stmt_i]}{suffix}")
                            elif set_idx == 0:
                                lines.append(f"(Query returned {len(rows)} rows)")
                            set_idx += 1
                        nextset = getattr(cursor, "nextset", None)
                        if not callable(nextset) or not nextset():
                            break
                    for msg in getattr(cursor, "messages", []) or []:
                        text = msg[1] if isinstance(msg, tuple) and len(msg) > 1 else str(msg)
                        if text:
                            lines.append(str(text))
                    plan_text = "\n".join(lines)
                else:
                    if on_progress is not None:
                        on_progress("explaining", "Running SHOWPLAN_TEXT")
                    cursor.execute("SET SHOWPLAN_TEXT ON")
                    cursor.execute(sql)
                    lines = []
                    while True:
                        if cursor.description is not None:
                            for r in cursor.fetchall():
                                lines.append(str(r[0]))
                        nextset = getattr(cursor, "nextset", None)
                        if not callable(nextset) or not nextset():
                            break
                    plan_text = "\n".join(lines)

                exec_ms = int(round((time.perf_counter() - t0) * 1000))
                return ExplainResult(plan_text=plan_text, exec_ms=exec_ms)
            except TaskCancelledError:
                raise
            except ReadOnlyViolationError:
                raise
            except Exception as exc:  # noqa: BLE001
                if (cancel_event is not None and cancel_event.is_set()) or _is_odbc_cancel_error(
                    exc
                ):
                    raise TaskCancelledError("Explain cancelled") from exc
                if _is_odbc_readonly_error(exc):
                    raise ReadOnlyViolationError(str(exc)) from exc
                msg, data = _extract_mssql_error_data(exc)
                raise SqlExecutionError(msg, data=data) from exc
            finally:
                with contextlib.suppress(Exception):
                    if analyze:
                        cursor.execute("SET STATISTICS PROFILE OFF")
                        cursor.execute("SET STATISTICS IO OFF")
                        cursor.execute("SET STATISTICS TIME OFF")
                    else:
                        cursor.execute("SET SHOWPLAN_TEXT OFF")
                with self._cursor_lock:
                    if self._active_cursor is cursor:
                        self._active_cursor = None
                with contextlib.suppress(Exception):
                    cursor.close()
