"""Local SQLite schema cache (~/.cache/sequ-el/schema_cache.db)."""

from __future__ import annotations

import contextlib
import os
import sqlite3
import threading
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

DEFAULT_CACHE_PATH = Path("~/.cache/sequ-el/schema_cache.db")

_SCHEMA_DDL = """
CREATE TABLE IF NOT EXISTS cache_meta (
    conn_id TEXT PRIMARY KEY,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS cached_objects (
    conn_id TEXT NOT NULL,
    schema_name TEXT NOT NULL,
    object_name TEXT NOT NULL,
    object_type TEXT NOT NULL,
    PRIMARY KEY (conn_id, schema_name, object_name)
);

CREATE TABLE IF NOT EXISTS cached_columns (
    conn_id TEXT NOT NULL,
    schema_name TEXT NOT NULL,
    object_name TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    column_name TEXT NOT NULL,
    raw_type TEXT NOT NULL,
    kind TEXT NOT NULL,
    nullable INTEGER NOT NULL,
    PRIMARY KEY (conn_id, schema_name, object_name, ordinal)
);

CREATE TABLE IF NOT EXISTS cached_functions (
    conn_id TEXT NOT NULL,
    schema_name TEXT NOT NULL,
    function_name TEXT NOT NULL,
    arguments TEXT NOT NULL,
    return_type TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_cached_objects_conn
    ON cached_objects (conn_id, schema_name);

CREATE INDEX IF NOT EXISTS idx_cached_columns_conn
    ON cached_columns (conn_id, schema_name, object_name);

CREATE INDEX IF NOT EXISTS idx_cached_functions_conn
    ON cached_functions (conn_id, schema_name);
"""


def resolve_cache_path(db_path: Path | str | None = None) -> Path:
    """Resolve the schema cache SQLite file path."""
    if db_path is not None:
        return Path(db_path).expanduser()
    env_path = os.environ.get("SEQU_EL_CACHE_DB")
    if env_path:
        return Path(env_path).expanduser()
    return DEFAULT_CACHE_PATH.expanduser()


class SchemaCache:
    """Thread-safe local SQLite store for per-connection database catalog metadata."""

    def __init__(self, db_path: Path | str | None = None) -> None:
        self.db_path = resolve_cache_path(db_path)
        self._lock = threading.Lock()
        self._conn: sqlite3.Connection | None = None
        self._init_db()

    def _init_db(self) -> None:
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(
            str(self.db_path),
            check_same_thread=False,
            isolation_level=None,
        )
        conn.execute("PRAGMA journal_mode = WAL")
        conn.execute("PRAGMA synchronous = NORMAL")
        conn.executescript(_SCHEMA_DDL)
        self._conn = conn

    def close(self) -> None:
        """Close the local SQLite cache connection."""
        with self._lock:
            conn = self._conn
            self._conn = None
            if conn is not None:
                with contextlib.suppress(sqlite3.Error):
                    conn.close()

    def get_meta(self, conn_id: str) -> tuple[bool, str | None]:
        """Return (cache_present, updated_at) for conn_id without loading full schema."""
        with self._lock:
            if self._conn is None:
                return (False, None)
            row = self._conn.execute(
                "SELECT updated_at FROM cache_meta WHERE conn_id = ?",
                (conn_id,),
            ).fetchone()
            if row is None:
                return (False, None)
            return (True, str(row[0]))

    def save_schema(self, conn_id: str, schemas: dict[str, Any]) -> tuple[str, int, int]:
        """Atomically replace cached schema metadata for conn_id.

        Returns (updated_at_iso, table_count, column_count).
        """
        updated_at = datetime.now(UTC).isoformat()
        object_rows: list[tuple[str, str, str, str]] = []
        column_rows: list[tuple[str, str, str, int, str, str, str, int]] = []
        function_rows: list[tuple[str, str, str, str, str]] = []

        table_count = 0
        column_count = 0

        for schema_name, entry in schemas.items():
            tables = entry.get("tables") or {}
            views = entry.get("views") or {}
            functions = entry.get("functions") or []

            for obj_type, mapping in (("table", tables), ("view", views)):
                for obj_name, cols in mapping.items():
                    object_rows.append((conn_id, schema_name, obj_name, obj_type))
                    table_count += 1
                    for ordinal, col in enumerate(cols, start=1):
                        column_rows.append(
                            (
                                conn_id,
                                schema_name,
                                obj_name,
                                ordinal,
                                str(col["name"]),
                                str(col.get("raw_type", "UNKNOWN")),
                                str(col.get("kind", "unknown")),
                                1 if col.get("nullable", True) else 0,
                            )
                        )
                        column_count += 1

            for fn in functions:
                function_rows.append(
                    (
                        conn_id,
                        schema_name,
                        str(fn["name"]),
                        str(fn.get("arguments", "")),
                        str(fn.get("return_type", "")),
                    )
                )

        with self._lock:
            if self._conn is None:
                raise RuntimeError("SchemaCache is closed")
            cur = self._conn.cursor()
            try:
                cur.execute("BEGIN IMMEDIATE")
                cur.execute("DELETE FROM cached_objects WHERE conn_id = ?", (conn_id,))
                cur.execute("DELETE FROM cached_columns WHERE conn_id = ?", (conn_id,))
                cur.execute("DELETE FROM cached_functions WHERE conn_id = ?", (conn_id,))

                if object_rows:
                    cur.executemany(
                        "INSERT INTO cached_objects "
                        "(conn_id, schema_name, object_name, object_type) "
                        "VALUES (?, ?, ?, ?)",
                        object_rows,
                    )
                if column_rows:
                    cur.executemany(
                        "INSERT INTO cached_columns "
                        "(conn_id, schema_name, object_name, ordinal, column_name, "
                        "raw_type, kind, nullable) "
                        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                        column_rows,
                    )
                if function_rows:
                    cur.executemany(
                        "INSERT INTO cached_functions "
                        "(conn_id, schema_name, function_name, arguments, return_type) "
                        "VALUES (?, ?, ?, ?, ?)",
                        function_rows,
                    )
                cur.execute(
                    "INSERT INTO cache_meta (conn_id, updated_at) VALUES (?, ?) "
                    "ON CONFLICT(conn_id) DO UPDATE SET updated_at = excluded.updated_at",
                    (conn_id, updated_at),
                )
                cur.execute("COMMIT")
            except Exception:
                with contextlib.suppress(sqlite3.Error):
                    cur.execute("ROLLBACK")
                raise
            finally:
                with contextlib.suppress(sqlite3.Error):
                    cur.close()

        return (updated_at, table_count, column_count)

    def get_schema(self, conn_id: str) -> tuple[dict[str, Any], str | None]:
        """Load cached schema tree for conn_id strictly from local SQLite."""
        with self._lock:
            if self._conn is None:
                return ({}, None)
            meta_row = self._conn.execute(
                "SELECT updated_at FROM cache_meta WHERE conn_id = ?",
                (conn_id,),
            ).fetchone()
            if meta_row is None:
                return ({}, None)
            updated_at = str(meta_row[0])

            obj_rows = self._conn.execute(
                "SELECT schema_name, object_name, object_type "
                "FROM cached_objects WHERE conn_id = ? "
                "ORDER BY schema_name, object_name",
                (conn_id,),
            ).fetchall()

            col_rows = self._conn.execute(
                "SELECT schema_name, object_name, column_name, raw_type, kind, nullable "
                "FROM cached_columns WHERE conn_id = ? "
                "ORDER BY schema_name, object_name, ordinal",
                (conn_id,),
            ).fetchall()

            fn_rows = self._conn.execute(
                "SELECT schema_name, function_name, arguments, return_type "
                "FROM cached_functions WHERE conn_id = ? "
                "ORDER BY schema_name, function_name",
                (conn_id,),
            ).fetchall()

        tree: dict[str, dict[str, Any]] = {}
        obj_types: dict[tuple[str, str], str] = {}

        def _ensure_schema(name: str) -> dict[str, Any]:
            if name not in tree:
                tree[name] = {"tables": {}, "views": {}, "functions": []}
            return tree[name]

        for schema_name, obj_name, obj_type in obj_rows:
            entry = _ensure_schema(str(schema_name))
            bucket = "views" if obj_type == "view" else "tables"
            entry[bucket][str(obj_name)] = []
            obj_types[(str(schema_name), str(obj_name))] = bucket

        for schema_name, obj_name, col_name, raw_type, kind, nullable in col_rows:
            s_name = str(schema_name)
            o_name = str(obj_name)
            entry = _ensure_schema(s_name)
            bucket = obj_types.get((s_name, o_name), "tables")
            entry[bucket].setdefault(o_name, []).append(
                {
                    "name": str(col_name),
                    "raw_type": str(raw_type),
                    "kind": str(kind),
                    "nullable": bool(nullable),
                }
            )

        for schema_name, fn_name, arguments, return_type in fn_rows:
            entry = _ensure_schema(str(schema_name))
            entry["functions"].append(
                {
                    "name": str(fn_name),
                    "arguments": str(arguments),
                    "return_type": str(return_type),
                }
            )

        return (tree, updated_at)

    def delete_schema(self, conn_id: str) -> None:
        """Remove all cached metadata for conn_id."""
        with self._lock:
            if self._conn is None:
                return
            cur = self._conn.cursor()
            try:
                cur.execute("BEGIN IMMEDIATE")
                cur.execute("DELETE FROM cached_objects WHERE conn_id = ?", (conn_id,))
                cur.execute("DELETE FROM cached_columns WHERE conn_id = ?", (conn_id,))
                cur.execute("DELETE FROM cached_functions WHERE conn_id = ?", (conn_id,))
                cur.execute("DELETE FROM cache_meta WHERE conn_id = ?", (conn_id,))
                cur.execute("COMMIT")
            except Exception:
                with contextlib.suppress(sqlite3.Error):
                    cur.execute("ROLLBACK")
                raise
            finally:
                with contextlib.suppress(sqlite3.Error):
                    cur.close()
