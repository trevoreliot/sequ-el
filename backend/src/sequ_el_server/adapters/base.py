"""Database adapter ABC, error types, and wire type normalization/serialization."""

from __future__ import annotations

import datetime
import json
import math
import re
import threading
from abc import ABC, abstractmethod
from collections.abc import Callable, Iterator
from contextlib import AbstractContextManager
from dataclasses import dataclass, field
from decimal import Decimal
from typing import Any, Literal

ColumnKind = Literal[
    "int",
    "float",
    "decimal",
    "string",
    "date",
    "datetime",
    "bool",
    "json",
    "binary",
    "unknown",
]

VALID_COLUMN_KINDS: frozenset[str] = frozenset(
    {
        "int",
        "float",
        "decimal",
        "string",
        "date",
        "datetime",
        "bool",
        "json",
        "binary",
        "unknown",
    }
)


# Structured JSON-RPC 2.0 error codes (GEMINI.md Section 3.6)
ERR_PARSE = -32700
ERR_INVALID_REQUEST = -32600
ERR_METHOD_NOT_FOUND = -32601
ERR_INVALID_PARAMS = -32602
ERR_INTERNAL = -32603

ERR_SQL = -32001
ERR_AUTH = -32002
ERR_CONNECTION = -32003
ERR_TASK_CANCELLED = -32004
ERR_EXPORT = -32005
ERR_READ_ONLY = -32006


class SequElError(Exception):
    """Base error carrying a structured JSON-RPC error code and optional data."""

    code: int = ERR_INTERNAL
    error_type: str = "INTERNAL_ERROR"

    def __init__(
        self,
        message: str,
        *,
        code: int | None = None,
        error_type: str | None = None,
        data: dict[str, Any] | None = None,
    ) -> None:
        super().__init__(message)
        if code is not None:
            self.code = code
        if error_type is not None:
            self.error_type = error_type
        self.data: dict[str, Any] = dict(data) if data else {}

    def to_rpc_error(self) -> dict[str, Any]:
        payload_data = {"type": self.error_type, **self.data}
        return {
            "code": self.code,
            "message": str(self),
            "data": payload_data,
        }


class SqlExecutionError(SequElError):
    code = ERR_SQL
    error_type = "SQL_ERROR"


class AuthError(SequElError):
    code = ERR_AUTH
    error_type = "AUTH_ERROR"


class ConnectionError(SequElError):  # noqa: A001 - intentional domain name
    code = ERR_CONNECTION
    error_type = "CONNECTION_ERROR"


class TaskCancelledError(SequElError):
    code = ERR_TASK_CANCELLED
    error_type = "TASK_CANCELLED"


class ExportError(SequElError):
    code = ERR_EXPORT
    error_type = "EXPORT_ERROR"


class ReadOnlyViolationError(SequElError):
    code = ERR_READ_ONLY
    error_type = "READ_ONLY_VIOLATION"


@dataclass(slots=True)
class ConnectionConfig:
    """Normalized connection configuration sent via connection/connect."""

    conn_id: str
    dialect: str
    params: dict[str, Any] = field(default_factory=dict)
    auth: dict[str, Any] = field(default_factory=lambda: {"type": "none"})
    schemas: list[str] | None = None
    read_only: bool = False


@dataclass(slots=True)
class ColumnMeta:
    """Wire metadata for a single result column."""

    name: str
    raw_type: str
    kind: ColumnKind
    nullable: bool = True

    def to_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "raw_type": self.raw_type,
            "kind": self.kind,
            "nullable": self.nullable,
        }


@dataclass(slots=True)
class QueryResult:
    """Structured result for query/execute."""

    columns: list[ColumnMeta]
    rows: list[list[Any]]
    truncated_cells: list[list[int]]
    row_count: int
    has_more: bool
    exec_ms: int
    fetch_ms: int
    payload_bytes: int
    warnings: list[str] = field(default_factory=list)

    def to_dict(self) -> dict[str, Any]:
        return {
            "columns": [col.to_dict() for col in self.columns],
            "rows": self.rows,
            "truncated_cells": self.truncated_cells,
            "row_count": self.row_count,
            "has_more": self.has_more,
            "exec_ms": self.exec_ms,
            "fetch_ms": self.fetch_ms,
            "payload_bytes": self.payload_bytes,
            "warnings": self.warnings,
        }


@dataclass(slots=True)
class ExplainResult:
    """Structured result for query/explain."""

    plan_text: str
    exec_ms: int

    def to_dict(self) -> dict[str, Any]:
        return {
            "plan_text": self.plan_text,
            "exec_ms": self.exec_ms,
        }


_TYPE_QUALIFIER_RE = re.compile(r"\(.*\)")

_BOOL_TYPES = frozenset({"bool", "boolean", "bit"})
_INT_TYPES = frozenset(
    {
        "int",
        "int2",
        "int4",
        "int8",
        "integer",
        "tinyint",
        "smallint",
        "mediumint",
        "bigint",
        "serial",
        "serial2",
        "serial4",
        "serial8",
        "smallserial",
        "bigserial",
        "unsigned big int",
    }
)
_FLOAT_TYPES = frozenset(
    {
        "float",
        "float4",
        "float8",
        "real",
        "double",
        "double precision",
        "binary_float",
        "binary_double",
    }
)
_DECIMAL_TYPES = frozenset({"decimal", "dec", "numeric", "number", "money", "smallmoney"})
_DATE_TYPES = frozenset({"date"})
_DATETIME_TYPES = frozenset(
    {
        "datetime",
        "datetime2",
        "smalldatetime",
        "datetimeoffset",
        "timestamp",
        "timestamptz",
        "timestamp with time zone",
        "timestamp without time zone",
        "timestamp with local time zone",
        "time",
        "timetz",
        "time with time zone",
        "time without time zone",
    }
)
_JSON_TYPES = frozenset({"json", "jsonb"})
_BINARY_TYPES = frozenset(
    {"blob", "bytea", "binary", "varbinary", "image", "raw", "long raw"}
)
_STRING_TYPES = frozenset(
    {
        "char",
        "nchar",
        "bpchar",
        "varchar",
        "nvarchar",
        "varchar2",
        "nvarchar2",
        "character",
        "character varying",
        "text",
        "ntext",
        "clob",
        "nclob",
        "string",
        "uuid",
        "uniqueidentifier",
        "xml",
        "citext",
        "name",
    }
)


def normalize_type_name(raw_type: str | None) -> ColumnKind:
    """Normalize a dialect-specific SQL type string into the closed ColumnKind set."""
    if not raw_type:
        return "unknown"
    cleaned = _TYPE_QUALIFIER_RE.sub("", raw_type).strip().lower()
    cleaned = " ".join(cleaned.split())
    if cleaned.endswith("[]"):
        return "json"
    if cleaned in _BOOL_TYPES:
        return "bool"
    if cleaned in _INT_TYPES:
        return "int"
    if cleaned in _FLOAT_TYPES:
        return "float"
    if cleaned in _DECIMAL_TYPES:
        return "decimal"
    if cleaned in _DATE_TYPES:
        return "date"
    if cleaned in _DATETIME_TYPES:
        return "datetime"
    if cleaned in _JSON_TYPES:
        return "json"
    if cleaned in _BINARY_TYPES:
        return "binary"
    if cleaned in _STRING_TYPES:
        return "string"
    if "timestamp" in cleaned or "datetime" in cleaned:
        return "datetime"
    if "int" in cleaned:
        return "int"
    if "char" in cleaned or "text" in cleaned or "clob" in cleaned:
        return "string"
    if "blob" in cleaned or "binary" in cleaned:
        return "binary"
    if "float" in cleaned or "double" in cleaned or "real" in cleaned:
        return "float"
    if "dec" in cleaned or "num" in cleaned:
        return "decimal"
    return "unknown"


def infer_column_kind_from_values(values: list[Any]) -> tuple[ColumnKind, str]:
    """Infer (kind, raw_type) from Python cell values when cursor metadata lacks types."""
    non_null = [v for v in values if v is not None]
    if not non_null:
        return ("unknown", "UNKNOWN")

    seen_kinds: set[ColumnKind] = set()
    for val in non_null:
        if isinstance(val, bool):
            seen_kinds.add("bool")
        elif isinstance(val, int):
            seen_kinds.add("int")
        elif isinstance(val, float):
            seen_kinds.add("float")
        elif isinstance(val, Decimal):
            seen_kinds.add("decimal")
        elif isinstance(val, datetime.datetime):
            seen_kinds.add("datetime")
        elif isinstance(val, datetime.date):
            seen_kinds.add("date")
        elif isinstance(val, (bytes, bytearray, memoryview)):
            seen_kinds.add("binary")
        elif isinstance(val, (dict, list)):
            seen_kinds.add("json")
        elif isinstance(val, str):
            seen_kinds.add("string")
        else:
            seen_kinds.add("unknown")

    if len(seen_kinds) == 1:
        kind = next(iter(seen_kinds))
        raw_map: dict[ColumnKind, str] = {
            "bool": "BOOLEAN",
            "int": "INTEGER",
            "float": "REAL",
            "decimal": "DECIMAL",
            "date": "DATE",
            "datetime": "DATETIME",
            "binary": "BLOB",
            "json": "JSON",
            "string": "TEXT",
            "unknown": "UNKNOWN",
        }
        return (kind, raw_map[kind])

    if seen_kinds == {"int", "float"}:
        return ("float", "REAL")
    if seen_kinds <= {"int", "decimal"}:
        return ("decimal", "DECIMAL")
    return ("unknown", "UNKNOWN")


def _truncate_str(text: str, max_cell_chars: int) -> tuple[str, bool]:
    if max_cell_chars > 0 and len(text) > max_cell_chars:
        return (text[:max_cell_chars], True)
    return (text, False)


def _serialize_decimal(value: Decimal, max_cell_chars: int) -> tuple[Any, bool]:
    if value.is_nan():
        return ("NaN", False)
    if value.is_infinite():
        return ("-Infinity" if value.is_signed() else "Infinity", False)

    normalized = value.normalize()
    tup = normalized.as_tuple()
    sig_digits = len(tup.digits)
    if sig_digits <= 15:
        as_float = float(value)
        if math.isfinite(as_float) and Decimal(str(as_float)) == value:
            if isinstance(tup.exponent, int) and tup.exponent >= 0:
                int_val = int(value)
                if abs(int_val) <= (1 << 53) - 1:
                    return (int_val, False)
            return (as_float, False)

    return _truncate_str(format(value, "f"), max_cell_chars)


def serialize_cell(value: Any, max_cell_chars: int = 4096) -> tuple[Any, bool]:
    """Convert a Python DB value to a JSON-safe wire value.

    Returns (serialized_value, was_truncated).
    """
    if value is None:
        return (None, False)
    if isinstance(value, bool):
        return (value, False)
    if isinstance(value, int):
        return (value, False)
    if isinstance(value, float):
        if math.isnan(value):
            return ("NaN", False)
        if math.isinf(value):
            return ("-Infinity" if value < 0 else "Infinity", False)
        return (value, False)
    if isinstance(value, Decimal):
        return _serialize_decimal(value, max_cell_chars)
    if isinstance(value, datetime.datetime):
        return (value.isoformat(), False)
    if isinstance(value, datetime.date):
        return (value.isoformat(), False)
    if isinstance(value, datetime.time):
        return (value.isoformat(), False)
    if isinstance(value, (bytes, bytearray, memoryview)):
        return (f"<binary {len(value)} B>", False)
    if isinstance(value, (dict, list)):
        text = json.dumps(value, ensure_ascii=False, separators=(",", ":"), default=str)
        return _truncate_str(text, max_cell_chars)
    if isinstance(value, str):
        return _truncate_str(value, max_cell_chars)
    return _truncate_str(str(value), max_cell_chars)


def serialize_rows(
    raw_rows: list[tuple[Any, ...]] | list[list[Any]],
    max_cell_chars: int = 4096,
) -> tuple[list[list[Any]], list[list[int]], int]:
    """Serialize all fetched rows, returning (rows, truncated_cells, payload_bytes)."""
    rows: list[list[Any]] = []
    truncated_cells: list[list[int]] = []
    for r_idx, raw_row in enumerate(raw_rows):
        out_row: list[Any] = []
        for c_idx, cell in enumerate(raw_row):
            serialized, truncated = serialize_cell(cell, max_cell_chars=max_cell_chars)
            out_row.append(serialized)
            if truncated:
                truncated_cells.append([r_idx, c_idx])
        rows.append(out_row)

    payload_bytes = len(
        json.dumps(rows, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")
    )
    return (rows, truncated_cells, payload_bytes)


ProgressCallback = Callable[[str, str], None]

_MUTATING_KEYWORDS: frozenset[str] = frozenset(
    {
        "INSERT",
        "UPDATE",
        "DELETE",
        "DROP",
        "TRUNCATE",
        "ALTER",
        "CREATE",
        "MERGE",
        "REPLACE",
        "GRANT",
        "REVOKE",
        "VACUUM",
        "COPY",
    }
)

_DOLLAR_TAG_RE = re.compile(r"\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$")


def _top_level_sql_words(sql: str) -> list[str]:
    """Extract uppercase SQL keywords at parenthesis depth 0, ignoring comments/strings."""
    words: list[str] = []
    n = len(sql)
    i = 0
    paren_depth = 0

    while i < n:
        ch = sql[i]
        nxt = sql[i + 1] if i + 1 < n else ""

        # Line comment: -- ... \n
        if ch == "-" and nxt == "-":
            i += 2
            while i < n and sql[i] != "\n":
                i += 1
            continue

        # Block comment (supports nesting): /* ... */
        if ch == "/" and nxt == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if i + 1 < n and sql[i] == "/" and sql[i + 1] == "*":
                    depth += 1
                    i += 2
                elif i + 1 < n and sql[i] == "*" and sql[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            continue

        # Single-quoted string or double-quoted identifier
        if ch in ("'", '"'):
            quote = ch
            i += 1
            while i < n:
                if sql[i] == quote:
                    if i + 1 < n and sql[i + 1] == quote:
                        i += 2
                    else:
                        i += 1
                        break
                else:
                    i += 1
            continue

        # Dollar-quoted string: $$...$$ or $tag$...$tag$
        if ch == "$":
            match = _DOLLAR_TAG_RE.match(sql, i)
            if match:
                tag = match.group(0)
                end_idx = sql.find(tag, match.end())
                i = n if end_idx == -1 else end_idx + len(tag)
                continue

        if ch == "(":
            paren_depth += 1
            i += 1
            continue
        if ch == ")":
            paren_depth = max(0, paren_depth - 1)
            i += 1
            continue

        if paren_depth == 0 and (ch.isalpha() or ch == "_"):
            start = i
            i += 1
            while i < n and (sql[i].isalnum() or sql[i] == "_"):
                i += 1
            words.append(sql[start:i].upper())
            continue

        i += 1

    return words


def detect_mutating_keyword(sql: str) -> str | None:
    """Return the mutating SQL verb if SQL performs DML/DDL/read-write escalation, else None."""
    words = _top_level_sql_words(sql)
    if not words:
        return None

    first = words[0]
    if first in _MUTATING_KEYWORDS:
        return first

    if first == "WITH":
        for word in words[1:]:
            if word in _MUTATING_KEYWORDS:
                return word
            if word in ("SELECT", "VALUES", "TABLE"):
                return None

    if first == "SET":
        joined = " ".join(words[:6])
        if "READ WRITE" in joined or "DEFAULT_TRANSACTION_READ_ONLY" in joined:
            return "SET"

    return None


def offset_to_line_col(sql: str, position_1based: int) -> tuple[int, int]:
    """Convert a 1-based character offset in SQL into (line, column), both 1-based."""
    pos = max(1, min(position_1based, len(sql) + 1))
    prefix = sql[: pos - 1]
    line = prefix.count("\n") + 1
    last_nl = prefix.rfind("\n")
    col = pos if last_nl == -1 else (len(prefix) - last_nl)
    return (line, col)


class DatabaseAdapter(ABC):
    """Abstract base class for dialect-specific database adapters."""

    def __init__(self, config: ConnectionConfig) -> None:
        self.config = config
        self._exec_lock = threading.Lock()
        self._on_status: Callable[[str, str], None] | None = None

    def set_status_callback(self, callback: Callable[[str, str], None] | None) -> None:
        """Attach a connection/status notification callback (state, detail)."""
        self._on_status = callback

    def emit_status(self, state: str, detail: str) -> None:
        """Emit a connection/status update if a callback is attached."""
        if self._on_status is not None:
            self._on_status(state, detail)

    @abstractmethod
    def connect(self) -> str:
        """Open the persistent interactive connection and return server_version."""

    @abstractmethod
    def disconnect(self) -> None:
        """Close the persistent interactive connection."""

    @abstractmethod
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
        """Execute a SQL statement without rewriting it, fetching at most limit rows."""

    @abstractmethod
    def cancel_active(self) -> bool:
        """Cancel the currently executing query on the interactive connection."""

    def introspect_schema(
        self,
        schemas: list[str] | None = None,
        *,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
        register_cancel: Callable[[Callable[[], bool]], None] | None = None,
    ) -> dict[str, Any]:
        """Introspect database catalog metadata filtered by optional schemas allowlist."""
        raise NotImplementedError(f"Schema introspection not implemented for {self.config.dialect}")

    def open_export_stream(
        self,
        sql: str,
        *,
        batch_size: int = 10_000,
        limit: int | None = None,
        params: dict[str, Any] | None = None,
        cancel_event: threading.Event | None = None,
        register_cancel: Callable[[Callable[[], bool]], None] | None = None,
    ) -> AbstractContextManager[tuple[list[ColumnMeta], Iterator[list[tuple[Any, ...]]]]]:
        """Open a dedicated short-lived worker connection streaming batches of rows."""
        raise NotImplementedError(f"Streaming export not implemented for {self.config.dialect}")

    def explain(
        self,
        sql: str,
        *,
        analyze: bool = False,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
    ) -> ExplainResult:
        """Return a dialect-specific execution plan (estimate or analyze)."""
        raise NotImplementedError(f"EXPLAIN not implemented for {self.config.dialect}")
