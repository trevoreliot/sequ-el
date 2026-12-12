# sequ-el — Project Architecture & Engineering Rules

`sequ-el` is a Doom Emacs minor mode and persistent Python backend for fast, read-heavy SQL analytics, exploration, and query tuning. It replaces DataGrip's analytical workflows inside `sql-mode` without attempting DBA administration (no DDL designers, user management, session admin, or migration tooling).

---

## 1. Core Architectural Invariants

1. **`sql-mode` remains the editing major mode.** `sequ-el-mode` is strictly a minor mode layered onto `sql-mode` (and `sql-ts-mode`) so native folding (`hs-minor-mode`, `treesit-fold`, Evil `za`/`zc`/`zo`), font-lock, indentation, and external formatters keep working unmodified.
2. **Thin Elisp UI + Persistent Python Daemon.** All database I/O, schema introspection, statement lexing, and file exports run in a long-lived Python subprocess launched via `uv`. Emacs never blocks the main thread on network or disk I/O.
3. **Zero database calls during typing.** Autocomplete reads exclusively from an in-memory Elisp hash table hydrated from a local SQLite schema cache (`~/.cache/sequ-el/schema_cache.db`). Catalog queries only run on first connect (if cache is empty) or explicit `M-x sequ-el-refresh-schema`.
4. **Never rewrite user SQL for preview limits.** Use DB-API `cursor.fetchmany(limit + 1)` on the backend to enforce preview row limits (default `500`) and determine `has_more` safely across all dialects.
5. **Exports always run on the backend.** Never scrape the Emacs results buffer for exports; stream directly from the database on a short-lived worker connection so native data types and full row counts are preserved.
6. **Secrets never touch CLI args or disk caches.** Elisp resolves secret-lookup lambdas (`pass` on Linux, macOS Keychain on macOS) lazily at connect time and sends credentials strictly inside the JSON-RPC `connection/connect` payload over `stdin`.

---

## 2. Repository Layout

```text
sequ-el/
├── GEMINI.md                     # This specification (source of truth)
├── todo.org                      # Phased roadmap & acceptance criteria
├── lisp/
│   ├── sequ-el.el                # Entry point, sequ-el-mode, Doom keybindings, connection config
│   ├── sequ-el-rpc.el            # jsonrpc.el process lifecycle, framing, task registry
│   ├── sequ-el-status.el         # Ghostel-style mode-line spinner, header-line status, task drawer
│   ├── sequ-el-results.el        # Custom propertized grid, sorting, filtering, yank, 5-slot history ring
│   ├── sequ-el-record.el         # Vertical record viewer & column profiler popup
│   ├── sequ-el-capf.el           # In-memory schema cache, alias/CTE parser, Corfu-compatible CAPF
│   └── sequ-el-treemacs.el       # Dedicated *sequ-el Explorer* Treemacs buffer & fuzzy table finder
├── backend/
│   ├── pyproject.toml            # uv-managed Python 3.12+ project
│   └── src/sequ_el_server/
│       ├── __main__.py           # Entry point (stdin/stdout LSP framing, stderr logging)
│       ├── rpc.py                # JSON-RPC 2.0 dispatcher, ThreadPoolExecutor, cancellation registry
│       ├── lexer.py              # Statement-at-point boundary finder & bind param extractor
│       ├── cache.py              # Local SQLite schema cache (~/.cache/sequ-el/schema_cache.db)
│       ├── exporter.py           # Streaming writers (.csv, .txt, .xlsx, .pkl, .parquet)
│       ├── auth.py               # Pluggable auth providers (password, azure_entra + token cache)
│       └── adapters/
│           ├── base.py           # DatabaseAdapter ABC & normalized type mapping
│           ├── sqlite_adapter.py # Milestone 1 dev/test adapter
│           ├── postgres.py       # psycopg (v3) adapter
│           ├── mssql.py          # pyodbc (ODBC Driver 18) adapter (Phase 2)
│           ├── oracle.py         # python-oracledb thin-mode adapter (Phase 2)
│           └── fabric.py         # FabricAdapter(MSSQLAdapter) w/ Entra token injection (Phase 2)
└── tests/
    ├── python/                   # pytest unit + integration tests (SQLite always; Postgres via env var)
    └── elisp/                    # ERT tests for grid sorting, history eviction, CAPF alias parsing
```

---

## 3. JSON-RPC 2.0 Wire Contract

### 3.1 Transport & Framing
- **Transport:** `stdin`/`stdout` via Emacs built-in `jsonrpc-process-connection`.
- **Framing:** Standard LSP `Content-Length: <byte-length>\r\n\r\n<utf-8-json>`.
- **Stream hygiene:** `stdout` is strictly reserved for JSON-RPC frames. All Python `logging` and uncaught tracebacks MUST route to `stderr`. Guard against C-driver stdout noise.
- **Launch command:** `uv run --directory <backend-dir> python -m sequ_el_server`.

### 3.2 Concurrency & Cancellation
- The main Python thread ONLY reads frames, dispatches jobs to a `ThreadPoolExecutor`, and writes response/notification frames under a write lock.
- Each connection maintains **one persistent interactive session** for `query/execute`, while `query/export` and `schema/refresh` open **short-lived worker connections** reusing the cached auth config/token so long exports never block interactive queries.
- Active jobs register in `active_tasks[task_id] = TaskHandle(conn, cursor, cancel_event)` so `task/cancel` can invoke `cursor.cancel()` / `conn.cancel()` immediately from another thread.

### 3.3 RPC Methods (Elisp -> Python)

1. **`connection/connect`**
   - Params: `{"conn_id": str, "dialect": "sqlite"|"postgres"|"mssql"|"oracle"|"fabric", "params": dict, "auth": AuthConfig, "schemas": list[str]|null, "read_only": bool}`
   - Result: `{"conn_id": str, "server_version": str, "cache_present": bool, "cache_updated_at": str|null}`

2. **`connection/disconnect`**
   - Params: `{"conn_id": str}`
   - Result: `{"disconnected": true}`

3. **`query/execute`**
   - Params: `{"task_id": str, "conn_id": str, "sql": str, "limit": int, "max_cell_chars": int, "params": dict|null}`
   - Result:
     ```json
     {
       "columns": [{"name": "ID", "raw_type": "int8", "kind": "int", "nullable": false}],
       "rows": [[101, "2026-12-09T14:30:00", null]],
       "truncated_cells": [[row_idx, col_idx]],
       "row_count": 500,
       "has_more": true,
       "exec_ms": 1840,
       "fetch_ms": 120,
       "payload_bytes": 245120,
       "warnings": []
     }
     ```

4. **`query/export`**
   - Params: `{"task_id": str, "conn_id": str, "sql": str, "path": str, "format": "csv"|"txt"|"xlsx"|"pkl"|"parquet", "delimiter": str|null, "limit": int|null, "params": dict|null}`
   - Result: `{"path": str, "row_count": int, "bytes_written": int, "elapsed_ms": int}`

5. **`query/explain`** *(Phase 2)*
   - Params: `{"task_id": str, "conn_id": str, "sql": str, "analyze": bool}`
   - Result: `{"plan_text": str, "exec_ms": int}`

6. **`schema/get`**
   - Params: `{"conn_id": str}`
   - Result: Cached schema tree (`{"schemas": {...}, "updated_at": str|null}`) from local SQLite without touching the remote DB.

7. **`schema/refresh`**
   - Params: `{"task_id": str, "conn_id": str, "schemas": list[str]|null}`
   - Result: Refreshed schema tree + counts (`{"schemas": {...}, "table_count": int, "column_count": int, "elapsed_ms": int}`).

8. **`task/cancel`**
   - Params: `{"task_id": str}`
   - Result: `{"cancelled": bool}`

### 3.4 Notifications (Python -> Elisp)

1. **`task/progress`**
   - Params: `{"task_id": str, "conn_id": str, "kind": "connect"|"execute"|"export"|"schema"|"explain", "phase": str, "detail": str, "elapsed_ms": int}`
2. **`connection/status`**
   - Params: `{"conn_id": str, "state": "connected"|"reauthenticating"|"error"|"disconnected", "detail": str}`

### 3.5 Wire Data Types & Normalization
`columns[].kind` MUST be one of: `"int"`, `"float"`, `"decimal"`, `"string"`, `"date"`, `"datetime"`, `"bool"`, `"json"`, `"binary"`, `"unknown"`.
- `NULL` -> JSON `null` (Elisp renders dim italic `NULL`, always sorts last).
- `NaN` / `Infinity` -> `"NaN"` / `"Infinity"`.
- `Decimal` -> JSON number when exact in IEEE-754 (<= 15 significant digits), otherwise string.
- `date` / `datetime` -> ISO-8601 strings (lexicographic sort == chronological sort).
- `bytes` / `VARBINARY` -> `"<binary N B>"` preview string.
- String cells exceeding `max_cell_chars` (default `4096`) are truncated on the wire and recorded in `truncated_cells`.

### 3.6 Structured Error Codes
- `-32001` `SQL_ERROR` (database syntax/runtime error; include `line`/`column` in `data` when available)
- `-32002` `AUTH_ERROR` (invalid credentials, missing `az login`, expired token)
- `-32003` `CONNECTION_ERROR` (network drop, host unreachable)
- `-32004` `TASK_CANCELLED` (user-initiated cancel; not an error toast)
- `-32005` `EXPORT_ERROR` (filesystem, permission, or serialization failure)
- `-32006` `READ_ONLY_VIOLATION` (write statement blocked on a `:read-only t` connection)

### 3.7 Auth Payload Schema
```json
{ "type": "password", "user": "analyst", "password": "..." }
```
```json
{ "type": "none" }
```
```json
{
  "type": "azure_entra",
  "method": "cli",
  "tenant_id": null,
  "scope": "[https://database.windows.net/.default](https://database.windows.net/.default)"
}
```
For `azure_entra`, Python caches the token + `expires_at` in memory and transparently refreshes before expiry, emitting `connection/status` (`state: "reauthenticating"`).

---

## 4. Elisp UI & Coding Conventions

- Every `.el` file MUST declare `;;; -*- lexical-binding: t; -*-` and use the `sequ-el-` public prefix (`sequ-el--` for internal helpers).
- **No external heavy dependencies** beyond what Doom Emacs already ships (`jsonrpc`, `ring`, `treemacs`, `evil` optional via `with-eval-after-load`).
- **Connection declarations (`sequ-el-connections`):** Support lazy secret lambdas using `auth-source-pass-get` (Linux) or macOS Keychain lookup, optional `:schemas '("public" "analytics")` allowlist, and optional `:read-only t`.
- **File-local connection pinning:** Parse `-- sequ-el: conn=<conn-id>` within the first 10 lines of a `.sql` buffer to auto-bind the buffer's active connection.
- **Statement-at-point + Flash:** Split statements accurately respecting single-quoted strings, `--` / `/* */` comments, and Postgres `$$` dollar quotes. Flash the executed region via `pulse-momentary-highlight-region`.
- **Read-only guardrail:** Prompt `yes-or-no-p` before sending `DELETE`, `UPDATE`, `DROP`, `TRUNCATE`, or `ALTER`; hard-block on `:read-only t` connections (and enforce `SET TRANSACTION READ ONLY` where dialect supports it).
- **Custom Results Grid (`sequ-el-results-mode`):**
  - Store raw typed data in buffer-local state (`sequ-el--columns`, `sequ-el--rows`, `sequ-el--sort-state`, `sequ-el--filter-term`, `sequ-el--history-ring`).
  - Render in a single `insert` pass with monospace padding, right-aligned numbers, `propertize` faces per `kind`, and `'sequ-el-cell (row-idx . col-idx)` text properties.
  - Display frozen column headers (with `▲`/`▼` sort indicator) + status banner (`500/500+ rows | exec: 1.84s | fetch: 0.12s [sorted: preview]`) in `header-line-format`.
  - **Rolling 5-query history per SQL buffer:** Backed by `ring.el` (`make-ring 5`) with a configurable soft byte budget (`sequ-el-history-max-bytes`, default 15 MB). If exceeded, evict `rows` from oldest slots while keeping `sql` and metadata (`[Payload evicted — press g to re-run]`).
- **Grid Evil Normal-State Bindings:**
  - `s` cycle sort (`ASC -> DESC -> original`), `f` live filter, `F` clear filter
  - `y` yank raw cell, `Y` yank row as CSV, `I` yank column as SQL `IN (...)`, `P` yank column as Python list
  - `v` vertical record view, `RET` inspect full cell text, `p` column profile (`C-u p` server-side)
  - `[` / `]` step through rolling 5-query history, `g` re-run current history slot, `x` export query, `q` quit window
- **Doom Localleader Bindings (`sql-mode`):**
  - `SPC m c` connect / switch connection
  - `SPC m e` execute statement at point, `SPC m r` execute region, `SPC m b` execute buffer
  - `SPC m x` export query (`csv`, `txt`, `xlsx`, `pkl`, `parquet`)
  - `SPC m t` toggle Treemacs `*sequ-el Explorer*`
  - `SPC m f` fuzzy find table (`sequ-el-find-table`)
  - `SPC m R` refresh schema cache
  - `SPC m E` explain (`C-u` explain analyze) *(Phase 2)*
  - `SPC m k` cancel active task / open task drawer

---

## 5. Development & Verification Rules for Agents

1. **Always read `todo.org` first** and work one task at a time, updating task state (`TODO` -> `IN-PROGRESS` -> `DONE`) and checking off subtasks as you go.
2. **Test-first on SQLite, then verify on local Postgres:** Every backend adapter and RPC method must have `pytest` coverage against a seeded ephemeral SQLite database. Postgres tests run when `SEQU_EL_TEST_PG_DSN` is set in the environment.
3. **Never silently alter the JSON-RPC contract.** If an implementation detail requires changing a field or error code, update Section 3 of `GEMINI.md` in the same commit.
4. **Verification gate before marking any task `DONE`:**
   - Python: `cd backend && uv run pytest` passes cleanly and `uv run ruff check .` reports zero errors.
   - Elisp: byte-compile all changed `.el` files (`emacs --batch -L lisp -f batch-byte-compile lisp/*.el`) with zero warnings, and run `emacs --batch -L lisp -L tests/elisp -l ert -l sequ-el-tests.el -f ert-run-tests-batch-and-exit`.
5. **Keep PRs/commits focused per milestone task.** Do not bundle Phase 2 features into Phase 1 tasks.
