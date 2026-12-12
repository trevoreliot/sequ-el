# sequ-el

**Fast, read-heavy SQL analytics, exploration, and query tuning for Doom Emacs (and vanilla Emacs 29.1+).**

`sequ-el` replaces DataGrip's analytical workflows right inside Emacs's native `sql-mode` and `sql-ts-mode` — keeping native folding (`hs-minor-mode`, `treesit-fold`, Evil `za`/`zc`/`zo`), font-lock, indentation, and SQL formatters untouched while offloading all database I/O, schema introspection, and exports to a persistent Python backend over JSON-RPC 2.0.

---

## Highlights

- **Non-blocking persistent backend:** All DB connections, query execution, schema introspection, and exports run in a long-lived `uv`-managed Python daemon (`sequ_el_server`). Emacs never blocks on network or disk I/O.
- **Multi-dialect support:**
  - **SQLite** (built-in)
  - **PostgreSQL** (`psycopg` v3, included by default)
  - **Microsoft SQL Server (MSSQL)** (`pyodbc` + Microsoft ODBC Driver 18)
  - **Oracle Database** (`python-oracledb` pure-Python **thin mode** — no Instant Client required)
  - **Microsoft Fabric / Azure SQL** (Entra ID / Azure AD token auth via `az login`, interactive browser, or `DefaultAzureCredential` with silent token refresh)
- **Zero database calls while typing:** Schema metadata is cached locally in SQLite (`~/.cache/sequ-el/schema_cache.db`) and hydrated into an in-memory Elisp hash table for sub-millisecond Corfu/CAPF autocomplete with table alias, multi-join, and CTE resolution.
- **Safe preview limits without rewriting SQL:** Uses DB-API `cursor.fetchmany(limit + 1)` (default `500` rows) to cap previews and detect `has_more` safely across dialects without touching your query text.
- **High-speed results grid:** Single-pass propertized grid with frozen column headers, type-aware sorting, live filtering, 5-query rolling history ring per SQL buffer (with 15 MB soft memory budget), vertical record viewer, full cell inspector, and client/server column profiling.
- **Backend streaming exports:** Stream full query results directly from the database on a separate worker connection (so interactive queries stay responsive) to `.csv`, `.txt` (custom delimiter), `.xlsx`, `.pkl` (Pandas DataFrame), or `.parquet`.
- **Execution plans & parameterized ETL:** One-key `EXPLAIN` / `EXPLAIN ANALYZE` across all five dialects, plus interactive prompting & per-buffer memory for `:param`, `@param`, and `%(param)s` bind variables.
- **Read-only guardrails & lazy secrets:** Hard-blocks mutating statements on `:read-only t` connections (and sets read-only transactions server-side), prompts before `DELETE`/`UPDATE`/`DROP`/`TRUNCATE`/`ALTER` on writable connections, and resolves secrets lazily via `pass` or macOS Keychain (never written to disk or CLI args).

---

## Prerequisites

- **Emacs 29.1+** (uses built-in `jsonrpc.el`; designed for Doom Emacs with Evil + Corfu + Vertico, also works in vanilla Emacs)
- **[uv](https://docs.astral.sh/uv/)** and **Python 3.12+**
- **Optional dialect requirements:**
  - **MSSQL / Fabric:** [Microsoft ODBC Driver 18 for SQL Server](https://learn.microsoft.com/en-us/sql/connect/odbc/download-odbc-driver-for-sql-server) installed on your machine
  - **Fabric / Azure Entra CLI auth:** [Azure CLI (`az`)](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli) logged in via `az login` (or use `:method "browser"` for interactive login)

---

## Installation

### 1. Clone and set up the Python backend

```bash
git clone https://github.com/trevoreliot/sequ-el.git ~/.local/src/sequ-el
cd ~/.local/src/sequ-el/backend

# Core install (SQLite + PostgreSQL + all export formats):
uv sync

# Or include optional enterprise drivers as needed:
uv sync --extra mssql    # pyodbc (SQL Server)
uv sync --extra oracle   # python-oracledb (thin mode)
uv sync --extra fabric   # pyodbc + azure-identity (Fabric / Azure SQL)
uv sync --extra all      # all optional drivers
```

### 2. Load the Elisp package

#### Option A: Doom Emacs (local clone — recommended for testing)

In `~/.doom.d/config.el`:

```elisp
(add-to-list 'load-path (expand-file-name "~/.local/src/sequ-el/lisp"))
(require 'sequ-el)
```

Because `lisp/` and `backend/` stay siblings inside `~/.local/src/sequ-el`, `sequ-el-backend-directory` resolves automatically.

#### Option B: Doom Emacs via `packages.el`

In `~/.doom.d/packages.el`:

```elisp
(package! sequ-el
  :recipe (:host github
           :repo "trevoreliot/sequ-el"
           :files ("lisp/*.el")))
```

Run `doom sync`, then run `uv sync` (with any desired `--extra` flags) inside Straight's cloned repo (`~/.config/emacs/.local/straight/repos/sequ-el/backend` or `~/.emacs.d/.local/straight/repos/sequ-el/backend`) and point `sequ-el-backend-directory` to it in `~/.doom.d/config.el`:

```elisp
(use-package! sequ-el
  :after sql
  :config
  (setq sequ-el-backend-directory
        (expand-file-name "~/.config/emacs/.local/straight/repos/sequ-el/backend")))
```

#### Option C: Vanilla Emacs

```elisp
(add-to-list 'load-path (expand-file-name "~/.local/src/sequ-el/lisp"))
(require 'sequ-el)
```

Loading `sequ-el` automatically enables `sequ-el-mode` on `sql-mode-hook` and `sql-ts-mode-hook` and registers Doom localleader bindings (`SPC m ...`) when Doom/Evil is present.

---

## Configuration

Define your database connections in `sequ-el-connections` (an alist of `(CONN-ID . PLIST)`).

Secrets are resolved lazily at connect time via zero-argument lambdas:
- **Linux (`pass`):** `(sequ-el-pass-secret "db/prod-pg")` (wraps `auth-source-pass-get`)
- **macOS Keychain:** `(sequ-el-keychain-secret "prod-pg" "analyst")` (wraps `security find-generic-password -w`)

```elisp
(setq sequ-el-connections
      `(
        ;; 1. Local SQLite file
        ("local-sqlite"
         :dialect "sqlite"
         :params (:path "~/data/analytics.db")
         :auth (:type "none"))

        ;; 2. PostgreSQL (with lazy `pass` secret & read-only protection)
        ("analytics-pg"
         :dialect "postgres"
         :params (:host "pg.internal"
                  :port 5432
                  :database "warehouse"
                  :sslmode "require")
         :auth (:type "password"
                :user "analyst"
                :password ,(sequ-el-pass-secret "work/analytics-pg"))
         :schemas ("public" "analytics" "mart")
         :read-only t)

        ;; 3. Microsoft SQL Server (ODBC Driver 18)
        ("erp-mssql"
         :dialect "mssql"
         :params (:server "sql.internal"
                  :port 1433
                  :database "ERP"
                  :driver "ODBC Driver 18 for SQL Server"
                  :encrypt "yes"
                  :trust_server_certificate "no")
         :auth (:type "password"
                :user "reporting"
                :password ,(sequ-el-keychain-secret "erp-mssql" "reporting"))
         :schemas ("dbo" "finance")
         :read-only t)

        ;; 4. Oracle Database (thin mode — no Instant Client needed)
        ("billing-oracle"
         :dialect "oracle"
         :params (:host "ora.internal"
                  :port 1521
                  :service_name "PRODDB")
         :auth (:type "password"
                :user "BILLING_RO"
                :password ,(sequ-el-pass-secret "work/billing-oracle"))
         :schemas ("BILLING" "CORE")
         :read-only t)

        ;; 5. Microsoft Fabric / Azure SQL (Entra ID via `az login` or browser)
        ("fabric-lakehouse"
         :dialect "fabric"
         :params (:server "xxxx.datawarehouse.fabric.microsoft.com"
                  :database "SalesLakehouse"
                  :encrypt "yes")
         :auth (:type "azure_entra"
                :method "cli"          ;; "cli", "browser", or "default"
                :tenant_id nil         ;; optional tenant GUID
                :scope "https://database.windows.net/.default")
         :schemas ("dbo" "gold")
         :read-only t)))
```

> **Tip:** Set `:schemas '("schema1" "schema2")` on large enterprise databases (Oracle, MSSQL, Fabric, Postgres) to keep schema introspection fast and focused on the schemas you actually query.

### File-Local Connection Pinning

Add a comment within the first 10 lines of any `.sql` file to bind it automatically to a connection whenever you open the file:

```sql
-- sequ-el: conn=analytics-pg

SELECT customer_id, SUM(amount) AS total
FROM analytics.orders
GROUP BY customer_id;
```

### Useful Customization Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `sequ-el-connections` | `nil` | Alist of configured connections |
| `sequ-el-default-limit` | `500` | Default preview row cap (`fetchmany(limit + 1)`) |
| `sequ-el-max-cell-chars` | `4096` | Max characters per cell sent over the wire |
| `sequ-el-history-max-bytes` | `15728640` (15 MB) | Soft payload budget across a buffer's 5-slot history ring |
| `sequ-el-prompt-bind-params` | `t` | Prompt interactively for `:param` / `@param` / `%(param)s` bind vars |
| `sequ-el-confirm-write-keywords` | `("DELETE" "UPDATE" "DROP" "TRUNCATE" "ALTER")` | Verbs requiring `yes-or-no-p` on writable connections |
| `sequ-el-backend-directory` | `../backend` | Path to the `uv` Python backend directory |
| `sequ-el-uv-executable` | `"uv"` | Path to the `uv` binary |
| `sequ-el-rpc-timeout` | `300` | JSON-RPC request timeout in seconds |

---

## Workflow & Usage

### 1. Connect & Explore

1. Open any `.sql` file (triggers `sql-mode` and `sequ-el-mode` automatically).
2. Press **`SPC m c`** (`C-c C-s` in vanilla Emacs) to pick a connection from `sequ-el-connections`.
   - If the local schema cache is empty, `sequ-el` automatically introspects your configured schemas in the background and hydrates Corfu autocomplete and the Explorer.
   - Subsequent sessions load the schema instantaneously from `~/.cache/sequ-el/schema_cache.db` with zero remote queries. Press **`SPC m R`** anytime to refresh the cache.
3. Press **`SPC m t`** to toggle the `*sequ-el Explorer*` sidebar, or **`SPC m f`** (`M-x sequ-el-find-table`) to fuzzy-find any table/view and preview its first 100 rows.

### 2. Write & Execute SQL

- **Autocomplete (Corfu / CAPF):** Just type normally — after `FROM `, `JOIN `, `schema.`, `alias.`, or inside CTEs (`WITH active AS (...) SELECT a.`), `sequ-el-capf` completes schemas, tables, views, CTEs, and columns directly from memory (`< 0.1 ms`, zero DB calls).
- **Execute statement at point:** Place the cursor anywhere inside a statement and press **`SPC m e`** (`C-c C-c`). The executed statement flashes briefly and runs asynchronously.
  - Statement splitting respects `'...'` strings, `--` / `/* */` comments, and Postgres `$$` dollar-quoted blocks.
- **Execute region or buffer:** Select a region and press **`SPC m r`** (`C-c C-r`), or run the entire buffer with **`SPC m b`** (`C-c C-b`).
- **Parameterized queries:** Write queries with `:start_date`, `@region`, or `%(tenant_id)s`. `sequ-el` prompts for each parameter (remembering your last values per buffer; prefix with **`C-u`** to force re-prompting) and binds them safely using each dialect's native placeholder syntax. Postgres `::type` casts, `:=`, and `@@global` variables are ignored.
- **Execution plans:** Press **`SPC m E`** for `EXPLAIN` (or **`C-u SPC m E`** for `EXPLAIN ANALYZE` / actual runtime statistics) in a dedicated `*sequ-el explain*` buffer.

### 3. Inspect, Sort, Filter, Profile & Yank Results

Results open in a dedicated `*sequ-el: <buffer>*` grid window with:
- Frozen column headers (with `▲` / `▼` sort indicators) and execution timing banner in the header line
- Right-aligned numbers, distinct faces per data type, and dim italic `NULL` values (which always sort last)
- A **5-query rolling history ring** (`[` / `]` to step backward/forward, `g` to re-run or re-hydrate an evicted slot)

### 4. Export Full Results

Press **`SPC m x`** from a SQL buffer or **`x`** inside a results grid:
- Choose format: `csv`, `txt` (prompts for delimiter such as `\t` or `|`), `xlsx`, `pkl` (Pandas DataFrame), or `parquet`.
- Exports stream directly from the database on a dedicated worker connection without row-limit truncation or blocking interactive queries.

### 5. Monitor & Cancel Tasks

While queries, exports, or schema refreshes run, a live braille spinner and elapsed timer appear in your mode-line (e.g., `⠋ 1.4s [analytics-pg]`) and results header line:
- Press **`SPC m k`** (`C-c C-k`) to cancel the active task (sends real database-level cancel via `conn.cancel()` / `cursor.cancel()` / `conn.interrupt()`).
- Press **`SPC m T`** (`C-c T`) — or click the mode-line status badge — to open the interactive **`*sequ-el tasks*`** drawer to inspect running/recent tasks, cancel individual or all tasks, or jump to the backend stderr log (`*sequ-el-server-stderr*`).

---

## Keybinding Reference

### SQL Buffer (`sql-mode` / `sql-ts-mode`)

| Doom (`SPC m`) | Vanilla (`C-c`) | Command | Description |
| :--- | :--- | :--- | :--- |
| `SPC m c` | `C-c C-s` | `sequ-el-connect` | Connect or switch buffer connection |
| `SPC m e` | `C-c C-c` | `sequ-el-execute-at-point` | Execute statement at point (`C-u` re-prompts bind params) |
| `SPC m r` | `C-c C-r` | `sequ-el-execute-region` | Execute active region |
| `SPC m b` | `C-c C-b` | `sequ-el-execute-buffer` | Execute entire buffer |
| `SPC m x` | `C-c x` | `sequ-el-export` | Stream query export (`.csv`, `.txt`, `.xlsx`, `.pkl`, `.parquet`) |
| `SPC m E` | `C-c E` | `sequ-el-explain` | Explain statement at point (`C-u` for `EXPLAIN ANALYZE`) |
| `SPC m k` | `C-c C-k` | `sequ-el-cancel-task` | Cancel active task |
| `SPC m T` | `C-c T` | `sequ-el-task-drawer` | Open `*sequ-el tasks*` drawer |
| `SPC m R` | `C-c R` | `sequ-el-refresh-schema` | Refresh local SQLite schema cache from database |
| `SPC m t` | `C-c t` | `sequ-el-explorer-toggle` | Toggle `*sequ-el Explorer*` side buffer |
| `SPC m f` | `C-c f` | `sequ-el-find-table` | Fuzzy-find table/view across cached schemas |

### Results Grid (`sequ-el-results-mode`)

| Key | Command | Description |
| :--- | :--- | :--- |
| `s` | `sequ-el-results-cycle-sort` | Cycle column sort (`ASC` -> `DESC` -> original order) |
| `f` | `sequ-el-results-filter` | Live filter rows (substring / regex) |
| `F` | `sequ-el-results-clear-filter` | Clear active filter |
| `y` | `sequ-el-results-yank-cell` | Yank raw cell value |
| `Y` | `sequ-el-results-yank-row-csv` | Yank current row as RFC 4180 CSV |
| `I` | `sequ-el-results-yank-column-sql-in` | Yank visible column values as SQL `IN (...)` |
| `P` | `sequ-el-results-yank-column-python-list` | Yank visible column values as Python `[...]` list |
| `v` | `sequ-el-record-view-row` | Open vertical single-record view (`column \| value`) |
| `RET` | `sequ-el-record-view-cell` | Inspect full cell text (pretty-prints JSON automatically) |
| `p` | `sequ-el-record-profile-column` | Column profile on preview (`C-u p` runs server-side profile) |
| `[` / `]` | `sequ-el-results-history-prev` / `next` | Step backward/forward through 5-query history ring |
| `g` | `sequ-el-results-rerun` | Re-run current history slot |
| `x` | `sequ-el-export` | Export current query from the backend |
| `q` | `quit-window` | Close results window |

### Database Explorer (`*sequ-el Explorer*`)

| Key | Description |
| :--- | :--- |
| `TAB` / `za` / `zo` / `zc` / `l` / `h` | Toggle / expand / collapse connection, schema, or table node |
| `RET` | On table/view: run `SELECT * ...` preview (100 rows); on container: toggle |
| `y` | Yank schema-qualified object name (e.g., `analytics.orders`) |
| `d` | Describe table columns & types in a popup |
| `r` | Refresh schema cache for connection at point |
| `q` | Close Explorer |

### Task Drawer (`*sequ-el tasks*`)

| Key | Description |
| :--- | :--- |
| `k` | Cancel running task at point |
| `K` | Cancel all running tasks |
| `RET` | Inspect full task metadata, SQL, and error details |
| `l` | Open backend `*sequ-el-server-stderr*` log buffer |
| `c` | Clear finished tasks and error badge |
| `g` | Refresh task drawer |
| `q` | Close task drawer |

---

## Troubleshooting

- **Inspect backend logs:** Open `*sequ-el-server-stderr*` (or press `l` in `*sequ-el tasks*`) to see Python tracebacks, driver load errors, and connection diagnostics.
- **Restart the backend daemon:** Run `M-x sequ-el-rpc-stop-server`; the daemon restarts transparently on your next command.
- **Missing optional driver:** If connecting to MSSQL, Oracle, or Fabric reports a missing package, run `cd backend && uv sync --extra mssql` (or `oracle`, `fabric`, `all`).
- **Entra ID token issues on Fabric:** Verify `az account show` works in your terminal (for `:method "cli"`), or switch to `:method "browser"` in `:auth`.

---

## Development & Testing

```bash
# Python unit & integration tests (SQLite runs always)
cd backend && uv run pytest

# Optional live integration tests against real servers
SEQU_EL_TEST_PG_DSN="postgresql://..." uv run pytest
SEQU_EL_TEST_MSSQL_DSN="DRIVER={ODBC Driver 18 for SQL Server};..." uv run pytest
SEQU_EL_TEST_ORACLE_DSN="user/pass@host:1521/service" uv run pytest

# Python linter
cd backend && uv run ruff check . ../tests/python

# Elisp strict byte-compilation (warnings as errors)
emacs --batch -L lisp --eval '(setq byte-compile-error-on-warn t)' \
  -f batch-byte-compile lisp/*.el && rm -f lisp/*.elc

# Elisp ERT test suite
emacs --batch -L lisp -L tests/elisp -l ert -l sequ-el-tests.el \
  -f ert-run-tests-batch-and-exit
```

See [GEMINI.md](GEMINI.md) for the full architecture and JSON-RPC 2.0 wire specification, and [todo.org](todo.org) for the completed milestone roadmap.
