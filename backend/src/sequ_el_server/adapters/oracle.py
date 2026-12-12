"""Oracle thin-mode database adapter built on pure-Python python-oracledb."""

from __future__ import annotations

import contextlib
import datetime
import re
import threading
import time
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
    offset_to_line_col,
    serialize_rows,
)
from sequ_el_server.auth import AuthError, AuthProvider, parse_auth_config
from sequ_el_server.lexer import bind_params_for_dialect

_ORACLE_SYSTEM_OWNERS = (
    "'SYS', 'SYSTEM', 'CTXSYS', 'DBSNMP', 'MDSYS', 'OLAPSYS', 'ORDSYS', "
    "'OUTLN', 'XDB', 'WMSYS', 'AUDSYS', 'GSMADMIN_INTERNAL', 'OJVMSYS', "
    "'ORDDATA', 'DVSYS', 'LBACSYS', 'DBSFWUSER'"
)

_ORACLE_CATALOG_BULK_SQL = """
SELECT
    'column' AS entry_type,
    o.OWNER AS schema_name,
    o.OBJECT_NAME AS object_name,
    o.OBJECT_TYPE AS object_kind,
    c.COLUMN_NAME AS column_name,
    CASE
        WHEN c.DATA_TYPE IN ('VARCHAR2', 'NVARCHAR2', 'CHAR', 'NCHAR')
             AND c.CHAR_LENGTH IS NOT NULL AND c.CHAR_LENGTH > 0 THEN
            c.DATA_TYPE || '(' || c.CHAR_LENGTH || ')'
        WHEN c.DATA_TYPE = 'NUMBER' AND c.DATA_PRECISION IS NOT NULL THEN
            c.DATA_TYPE || '(' || c.DATA_PRECISION ||
            CASE WHEN c.DATA_SCALE IS NOT NULL THEN ',' || c.DATA_SCALE ELSE '' END || ')'
        ELSE c.DATA_TYPE
    END AS raw_type,
    c.NULLABLE AS nullable,
    c.COLUMN_ID AS ordinal
FROM ALL_OBJECTS o
JOIN ALL_TAB_COLUMNS c
  ON c.OWNER = o.OWNER AND c.TABLE_NAME = o.OBJECT_NAME
WHERE o.OBJECT_TYPE IN ('TABLE', 'VIEW', 'MATERIALIZED VIEW')
  AND {owner_filter}
UNION ALL
SELECT
    'function' AS entry_type,
    o.OWNER AS schema_name,
    o.OBJECT_NAME AS object_name,
    o.OBJECT_TYPE AS object_kind,
    '' AS column_name,
    o.OBJECT_TYPE AS raw_type,
    'Y' AS nullable,
    0 AS ordinal
FROM ALL_OBJECTS o
WHERE o.OBJECT_TYPE IN ('FUNCTION', 'PROCEDURE')
  AND {owner_filter}
ORDER BY 1, 2, 3, 8
"""

_PLSQL_LEAD_RE = re.compile(
    r"^\s*(?:DECLARE|BEGIN|CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE|PACKAGE|TRIGGER))\b",
    re.IGNORECASE,
)
_ORA_CODE_RE = re.compile(r"\bORA-(\d{5})\b")
_DPY_CODE_RE = re.compile(r"\bDPY-(\d{4})\b")


def _strip_oracle_trailing_semicolon(sql: str) -> str:
    """Strip trailing semicolon on non-PL/SQL statements to avoid ORA-00933."""
    trimmed = sql.strip()
    if trimmed.endswith(";") and not _PLSQL_LEAD_RE.match(trimmed):
        return trimmed.rstrip(";").rstrip()
    return trimmed


def _extract_oracle_error_obj(exc: Exception) -> Any:
    args = getattr(exc, "args", ())
    if args and hasattr(args[0], "code"):
        return args[0]
    return None


def _extract_ora_code(exc: Exception) -> int | None:
    err_obj = _extract_oracle_error_obj(exc)
    if err_obj is not None:
        code = getattr(err_obj, "code", None)
        if isinstance(code, int):
            return code
    match = _ORA_CODE_RE.search(str(exc))
    return int(match.group(1)) if match else None


def _is_oracle_auth_error(exc: Exception) -> bool:
    code = _extract_ora_code(exc)
    if code in (1005, 1017, 1045, 28000, 28001):
        return True
    msg = str(exc).lower()
    return "invalid username/password" in msg or "ora-01017" in msg


def _is_oracle_cancel_error(exc: Exception) -> bool:
    code = _extract_ora_code(exc)
    if code == 1013:
        return True
    return "ora-01013" in str(exc).lower() or "user requested cancel" in str(exc).lower()


def _is_oracle_readonly_error(exc: Exception) -> bool:
    code = _extract_ora_code(exc)
    if code in (1456, 16000):
        return True
    msg = str(exc).lower()
    return "read only transaction" in msg or "read-only" in msg


def _is_oracle_connection_error(exc: Exception) -> bool:
    code = _extract_ora_code(exc)
    if code in (3113, 3114, 3135, 12154, 12514, 12541, 12545):
        return True
    dpy = _DPY_CODE_RE.search(str(exc))
    if dpy and dpy.group(1) in ("4011", "6005", "6001", "1001"):
        return True
    msg = str(exc).lower()
    return any(
        needle in msg
        for needle in (
            "not connected",
            "cannot connect",
            "connection closed",
            "end-of-file on communication channel",
        )
    )


def _extract_oracle_error_data(exc: Exception, sql: str) -> tuple[str, dict[str, Any]]:
    err_obj = _extract_oracle_error_obj(exc)
    message = (
        str(getattr(err_obj, "message", "") or "").strip()
        if err_obj is not None
        else str(exc).strip()
    )
    data: dict[str, Any] = {}
    code = _extract_ora_code(exc)
    if code is not None:
        data["ora_code"] = f"ORA-{code:05d}"

    offset = getattr(err_obj, "offset", None) if err_obj is not None else None
    if isinstance(offset, int) and offset >= 0 and sql:
        line, col = offset_to_line_col(sql, offset + 1)
        data["line"] = line
        data["column"] = col
        data["offset"] = offset

    return (message or str(exc).strip(), data)


def _is_lob_object(val: Any) -> bool:
    return hasattr(val, "read") and callable(val.read) and not isinstance(
        val, (str, bytes, bytearray, memoryview)
    )


def _materialize_oracle_cell(val: Any, *, max_cell_chars: int | None) -> Any:
    """Safely read Oracle CLOB/NCLOB/BLOB locators without unbounded preview memory."""
    if not _is_lob_object(val):
        return val

    lob_type_name = str(getattr(getattr(val, "type", None), "name", "") or "").upper()
    is_binary_lob = "BLOB" in lob_type_name or "BFILE" in lob_type_name

    if is_binary_lob:
        if max_cell_chars is not None and hasattr(val, "size") and callable(val.size):
            size = int(val.size())
            return f"<binary {size} B>"
        data = val.read()
        return bytes(data) if isinstance(data, (bytes, bytearray, memoryview)) else data

    # CLOB / NCLOB
    if max_cell_chars is not None and max_cell_chars > 0:
        try:
            # Oracle LOB.read(offset, amount) uses 1-based character offset
            return val.read(1, max_cell_chars + 1)
        except TypeError:
            return val.read()
    return val.read()


def _normalize_oracle_column(desc: Any) -> ColumnMeta:
    """Map python-oracledb cursor.description tuple into normalized ColumnMeta."""
    name = str(desc[0])
    db_type = desc[1] if len(desc) > 1 else None
    precision = desc[4] if len(desc) > 4 else None
    scale = desc[5] if len(desc) > 5 else None
    null_ok = desc[6] if len(desc) > 6 else None
    nullable = True if null_ok is None else bool(null_ok)

    type_name = (
        str(getattr(db_type, "name", "") or "").upper()
        if db_type is not None and not isinstance(db_type, (str, type))
        else (db_type.upper() if isinstance(db_type, str) else "")
    )

    raw_type: str
    kind: ColumnKind

    if type_name in ("DB_TYPE_NUMBER", "NUMBER"):
        if precision and scale is not None:
            raw_type = f"NUMBER({precision},{scale})"
            kind = "int" if scale == 0 else "decimal"
        elif scale == 0 and precision:
            raw_type = f"NUMBER({precision},0)"
            kind = "int"
        else:
            raw_type = "NUMBER"
            kind = "decimal"
    elif type_name in ("DB_TYPE_BINARY_INTEGER", "DB_TYPE_INTEGER", "INTEGER"):
        raw_type, kind = ("INTEGER", "int")
    elif type_name in ("DB_TYPE_BINARY_FLOAT", "DB_TYPE_BINARY_DOUBLE", "BINARY_DOUBLE"):
        raw_type = type_name.removeprefix("DB_TYPE_")
        kind = "float"
    elif type_name in ("DB_TYPE_DATE", "DATE"):
        raw_type, kind = ("DATE", "date")
    elif "TIMESTAMP" in type_name:
        raw_type = type_name.removeprefix("DB_TYPE_")
        kind = "datetime"
    elif type_name in ("DB_TYPE_CLOB", "DB_TYPE_NCLOB", "CLOB", "NCLOB"):
        raw_type = type_name.removeprefix("DB_TYPE_")
        kind = "string"
    elif type_name in (
        "DB_TYPE_VARCHAR",
        "DB_TYPE_NVARCHAR",
        "DB_TYPE_CHAR",
        "DB_TYPE_NCHAR",
        "DB_TYPE_LONG",
        "VARCHAR2",
    ):
        raw_type = (
            "VARCHAR2"
            if type_name == "DB_TYPE_VARCHAR"
            else type_name.removeprefix("DB_TYPE_")
        )
        kind = "string"
    elif type_name in ("DB_TYPE_BLOB", "DB_TYPE_RAW", "DB_TYPE_LONG_RAW", "DB_TYPE_BFILE", "BLOB"):
        raw_type = type_name.removeprefix("DB_TYPE_")
        kind = "binary"
    elif type_name in ("DB_TYPE_BOOLEAN", "BOOLEAN"):
        raw_type, kind = ("BOOLEAN", "bool")
    elif type_name in ("DB_TYPE_JSON", "JSON"):
        raw_type, kind = ("JSON", "json")
    elif db_type is int:
        raw_type, kind = ("NUMBER", "int")
    elif db_type is float:
        raw_type, kind = ("BINARY_DOUBLE", "float")
    elif db_type is Decimal:
        raw_type, kind = ("NUMBER", "decimal")
    elif db_type is datetime.datetime:
        raw_type, kind = ("TIMESTAMP", "datetime")
    elif db_type is datetime.date:
        raw_type, kind = ("DATE", "date")
    elif db_type is bool:
        raw_type, kind = ("BOOLEAN", "bool")
    elif db_type in (bytes, bytearray):
        raw_type, kind = ("BLOB", "binary")
    elif db_type is str:
        raw_type, kind = ("VARCHAR2", "string")
    else:
        raw_type = type_name.removeprefix("DB_TYPE_") or "UNKNOWN"
        kind = normalize_type_name(raw_type)

    return ColumnMeta(name=name, raw_type=raw_type, kind=kind, nullable=nullable)


def _import_oracledb() -> Any:
    try:
        import oracledb
    except ImportError as exc:
        raise ConnectionError(
            "python-oracledb is not installed. Install with `uv sync --extra oracle` "
            "(uses pure-Python thin mode with zero Instant Client dependency)."
        ) from exc
    return oracledb


class OracleAdapter(DatabaseAdapter):
    """Pure-Python thin-mode Oracle adapter built on python-oracledb."""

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

    def _get_connect_fn(self) -> Any:
        if self._connect_fn is not None:
            return self._connect_fn
        # Thin mode is the default in python-oracledb (never calls init_oracle_client)
        return _import_oracledb().connect

    def _build_connect_kwargs(self) -> dict[str, Any]:
        params = dict(self.config.params)
        kwargs: dict[str, Any] = {}

        dsn = params.get("dsn") or params.get("connect_string")
        if dsn:
            kwargs["dsn"] = str(dsn)
        else:
            host = str(params.get("host") or "localhost")
            port = int(params.get("port") or 1521)
            service_name = params.get("service_name") or params.get("database")
            sid = params.get("sid")
            if service_name:
                kwargs["dsn"] = f"{host}:{port}/{service_name}"
            elif sid:
                kwargs["host"] = host
                kwargs["port"] = port
                kwargs["sid"] = str(sid)
            else:
                kwargs["dsn"] = f"{host}:{port}"

        for opt in ("config_dir", "wallet_location", "wallet_password", "tcp_connect_timeout"):
            if params.get(opt) is not None:
                kwargs[opt] = params[opt]

        user, password = self._auth_provider.get_password_credentials()
        if user is not None:
            kwargs["user"] = user
        elif params.get("user") is not None:
            kwargs["user"] = str(params["user"])
        if password is not None:
            kwargs["password"] = password
        elif params.get("password") is not None:
            kwargs["password"] = str(params["password"])

        return kwargs

    def _open_connection(self) -> Any:
        connect_fn = self._get_connect_fn()
        kwargs = self._build_connect_kwargs()
        try:
            conn = connect_fn(**kwargs)
            # Keep autocommit disabled on read-only connections so SET TRANSACTION READ ONLY works
            if hasattr(conn, "autocommit"):
                conn.autocommit = not self.config.read_only
            return conn
        except Exception as exc:  # noqa: BLE001
            if _is_oracle_auth_error(exc):
                raise AuthError(f"Oracle authentication failed: {exc}") from exc
            raise ConnectionError(f"Failed to connect to Oracle: {exc}") from exc

    def connect(self) -> str:
        conn = self._open_connection()
        version = getattr(conn, "version", None)
        if not version:
            try:
                cur = conn.cursor()
                try:
                    cur.execute("SELECT BANNER FROM V$VERSION WHERE ROWNUM = 1")
                    row = cur.fetchone()
                    version = str(row[0]) if row and row[0] else "unknown"
                finally:
                    with contextlib.suppress(Exception):
                        cur.close()
            except Exception:  # noqa: BLE001
                version = "unknown"
        self._conn = conn
        return f"Oracle {version}"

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

        clean_sql = _strip_oracle_trailing_semicolon(sql)

        if self.config.read_only:
            mut_kw = detect_mutating_keyword(clean_sql)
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
            try:
                if self.config.read_only:
                    with contextlib.suppress(Exception):
                        conn.rollback()
                    cursor.execute("SET TRANSACTION READ ONLY")

                if on_progress is not None:
                    on_progress("executing", "Executing SQL statement")

                t_exec_start = time.perf_counter()
                if params:
                    bound_sql, bound_params = bind_params_for_dialect(clean_sql, params, "oracle")
                    cursor.execute(bound_sql, bound_params)
                else:
                    cursor.execute(clean_sql)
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
                        limited = fetched[:limit]
                    else:
                        limited = cursor.fetchall()
                        has_more = False

                    raw_rows = [
                        tuple(
                            _materialize_oracle_cell(cell, max_cell_chars=max_cell_chars)
                            for cell in row
                        )
                        for row in limited
                    ]
                    columns = [_normalize_oracle_column(desc) for desc in cursor.description]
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
                if (cancel_event is not None and cancel_event.is_set()) or _is_oracle_cancel_error(
                    exc
                ):
                    raise TaskCancelledError("Query cancelled") from exc
                if _is_oracle_readonly_error(exc):
                    raise ReadOnlyViolationError(
                        f"Write statement blocked by Oracle read-only transaction: {exc}"
                    ) from exc
                if _is_oracle_auth_error(exc):
                    raise AuthError(f"Oracle authentication error: {exc}") from exc
                if _is_oracle_connection_error(exc):
                    raise ConnectionError(f"Oracle connection error: {exc}") from exc
                msg, data = _extract_oracle_error_data(exc, clean_sql)
                raise SqlExecutionError(msg, data=data) from exc
            finally:
                with contextlib.suppress(Exception):
                    cursor.close()
                if self.config.read_only:
                    with contextlib.suppress(Exception):
                        conn.rollback()

    def introspect_schema(
        self,
        schemas: list[str] | None = None,
        *,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
        register_cancel: Callable[[Callable[[], bool]], None] | None = None,
    ) -> dict[str, Any]:
        """Bulk-introspect ALL_OBJECTS and ALL_TAB_COLUMNS filtered by owner allowlist."""
        effective_owners = schemas if schemas is not None else self.config.schemas
        if effective_owners:
            bind_names = [f":s{i}" for i in range(len(effective_owners))]
            owner_filter = f"o.OWNER IN ({', '.join(bind_names)})"
            query_params: dict[str, Any] | None = {
                f"s{i}": owner.upper() for i, owner in enumerate(effective_owners)
            }
        else:
            owner_filter = (
                f"o.OWNER NOT IN ({_ORACLE_SYSTEM_OWNERS}) AND o.OWNER NOT LIKE 'APEX_%'"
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

        cursor = worker.cursor()
        try:
            if on_progress is not None:
                on_progress("introspecting", "Querying Oracle ALL_OBJECTS/ALL_TAB_COLUMNS")
            bulk_sql = _ORACLE_CATALOG_BULK_SQL.format(owner_filter=owner_filter)
            if query_params is not None:
                cursor.execute(bulk_sql, query_params)
            else:
                cursor.execute(bulk_sql)

            for row in cursor.fetchall():
                (
                    entry_type,
                    owner_name,
                    obj_name,
                    obj_kind,
                    col_name,
                    raw_type,
                    nullable,
                    _ordinal,
                ) = row
                entry = _ensure_schema(str(owner_name))
                if str(entry_type) == "function":
                    entry["functions"].append(
                        {
                            "name": str(obj_name),
                            "arguments": "",
                            "return_type": str(raw_type or ""),
                        }
                    )
                else:
                    is_view = "VIEW" in str(obj_kind).upper()
                    bucket = "views" if is_view else "tables"
                    entry[bucket].setdefault(str(obj_name), []).append(
                        {
                            "name": str(col_name),
                            "raw_type": str(raw_type),
                            "kind": normalize_type_name(str(raw_type)),
                            "nullable": str(nullable).upper() != "N",
                        }
                    )
        except Exception as exc:  # noqa: BLE001
            if (cancel_event is not None and cancel_event.is_set()) or _is_oracle_cancel_error(exc):
                raise TaskCancelledError("Schema refresh cancelled") from exc
            msg, data = _extract_oracle_error_data(exc, "")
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
        """Stream rows on a dedicated short-lived Oracle thin-mode worker connection."""
        if self._conn is None:
            raise ConnectionError(f"Connection '{self.config.conn_id}' is not connected")

        clean_sql = _strip_oracle_trailing_semicolon(sql)

        if self.config.read_only:
            mut_kw = detect_mutating_keyword(clean_sql)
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
            if self.config.read_only:
                cursor.execute("SET TRANSACTION READ ONLY")

            if params:
                bound_sql, bound_params = bind_params_for_dialect(clean_sql, params, "oracle")
                cursor.execute(bound_sql, bound_params)
            else:
                cursor.execute(clean_sql)

            columns = (
                [_normalize_oracle_column(desc) for desc in cursor.description]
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
                        ) or _is_oracle_cancel_error(exc):
                            raise TaskCancelledError("Export cancelled") from exc
                        msg, data = _extract_oracle_error_data(exc, clean_sql)
                        raise SqlExecutionError(msg, data=data) from exc
                    if not chunk:
                        break
                    yielded += len(chunk)
                    yield [
                        tuple(_materialize_oracle_cell(c, max_cell_chars=None) for c in row)
                        for row in chunk
                    ]

            yield (columns, _batches())
        except TaskCancelledError:
            raise
        except ReadOnlyViolationError:
            raise
        except Exception as exc:  # noqa: BLE001
            if (cancel_event is not None and cancel_event.is_set()) or _is_oracle_cancel_error(exc):
                raise TaskCancelledError("Export cancelled") from exc
            if _is_oracle_readonly_error(exc):
                raise ReadOnlyViolationError(
                    f"Write statement blocked by Oracle read-only transaction: {exc}"
                ) from exc
            msg, data = _extract_oracle_error_data(exc, clean_sql)
            raise SqlExecutionError(msg, data=data) from exc
        finally:
            with contextlib.suppress(Exception):
                cursor.close()
            if self.config.read_only:
                with contextlib.suppress(Exception):
                    worker.rollback()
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
        """Execute Oracle EXPLAIN PLAN + DBMS_XPLAN.DISPLAY (or DISPLAY_CURSOR for analyze)."""
        if self._conn is None:
            raise ConnectionError(f"Connection '{self.config.conn_id}' is not connected")

        clean_sql = _strip_oracle_trailing_semicolon(sql)
        if analyze and self.config.read_only:
            mut_kw = detect_mutating_keyword(clean_sql)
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
            try:
                t0 = time.perf_counter()
                if analyze:
                    if on_progress is not None:
                        on_progress("explaining", "Executing for DBMS_XPLAN runtime stats")
                    if self.config.read_only:
                        with contextlib.suppress(Exception):
                            conn.rollback()
                        cursor.execute("SET TRANSACTION READ ONLY")
                    cursor.execute(clean_sql)
                    if cursor.description is not None:
                        while cursor.fetchmany(10_000):
                            if cancel_event is not None and cancel_event.is_set():
                                raise TaskCancelledError("Explain cancelled")
                    try:
                        cursor.execute(
                            "SELECT PLAN_TABLE_OUTPUT FROM "
                            "TABLE(DBMS_XPLAN.DISPLAY_CURSOR(NULL, NULL, 'ALLSTATS LAST'))"
                        )
                        rows = cursor.fetchall()
                    except Exception:  # noqa: BLE001
                        cursor.execute(f"EXPLAIN PLAN FOR {clean_sql}")
                        cursor.execute(
                            "SELECT PLAN_TABLE_OUTPUT FROM "
                            "TABLE(DBMS_XPLAN.DISPLAY(NULL, NULL, 'TYPICAL'))"
                        )
                        rows = cursor.fetchall()
                else:
                    if on_progress is not None:
                        on_progress("explaining", "Running EXPLAIN PLAN + DBMS_XPLAN.DISPLAY")
                    cursor.execute(f"EXPLAIN PLAN FOR {clean_sql}")
                    cursor.execute(
                        "SELECT PLAN_TABLE_OUTPUT FROM "
                        "TABLE(DBMS_XPLAN.DISPLAY(NULL, NULL, 'TYPICAL'))"
                    )
                    rows = cursor.fetchall()

                exec_ms = int(round((time.perf_counter() - t0) * 1000))
                plan_text = "\n".join(str(r[0]) for r in rows)
                return ExplainResult(plan_text=plan_text, exec_ms=exec_ms)
            except TaskCancelledError:
                raise
            except ReadOnlyViolationError:
                raise
            except Exception as exc:  # noqa: BLE001
                if (cancel_event is not None and cancel_event.is_set()) or _is_oracle_cancel_error(
                    exc
                ):
                    raise TaskCancelledError("Explain cancelled") from exc
                if _is_oracle_readonly_error(exc):
                    raise ReadOnlyViolationError(str(exc)) from exc
                msg, data = _extract_oracle_error_data(exc, clean_sql)
                raise SqlExecutionError(msg, data=data) from exc
            finally:
                with contextlib.suppress(Exception):
                    cursor.close()
                if self.config.read_only:
                    with contextlib.suppress(Exception):
                        conn.rollback()
