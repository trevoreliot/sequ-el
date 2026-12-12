"""SQL statement boundary finder and named bind-parameter extractor/rewriter."""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Any

from sequ_el_server.adapters.base import SqlExecutionError

_DOLLAR_TAG_RE = re.compile(r"\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$")
_IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_PYFORMAT_RE = re.compile(r"%\(([A-Za-z_][A-Za-z0-9_]*)\)s")


@dataclass(slots=True, frozen=True)
class ParamOccurrence:
    """A single named bind parameter token inside SQL outside strings/comments."""

    name: str
    start: int
    end: int
    style: str  # "colon" | "at" | "pyformat"


def _is_ident_char(ch: str) -> bool:
    return ch.isalnum() or ch == "_"


def scan_bind_params(sql: str) -> list[ParamOccurrence]:
    """Scan SQL for :param, @param, and %(param)s tokens outside strings/comments.

    Ignores Postgres casts (::type), assignment (:=), T-SQL globals (@@ROWCOUNT),
    single/double quoted strings, -- and nested /* */ comments, and $$ dollar quotes.
    """
    occurrences: list[ParamOccurrence] = []
    n = len(sql)
    i = 0

    while i < n:
        ch = sql[i]
        nxt = sql[i + 1] if i + 1 < n else ""
        prev = sql[i - 1] if i > 0 else ""

        # Line comment: -- ... \n
        if ch == "-" and nxt == "-":
            i += 2
            while i < n and sql[i] != "\n":
                i += 1
            continue

        # Block comment (nested): /* ... */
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

        # Postgres dollar-quoted string: $$...$$ or $tag$...$tag$
        if ch == "$":
            match = _DOLLAR_TAG_RE.match(sql, i)
            if match:
                tag = match.group(0)
                end_idx = sql.find(tag, match.end())
                i = n if end_idx == -1 else end_idx + len(tag)
                continue

        # :param (skip :: cast, := assignment, and identifier-preceded colons)
        if ch == ":":
            if nxt == ":" or nxt == "=":
                i += 2
                continue
            if prev != ":" and not _is_ident_char(prev):
                ident = _IDENT_RE.match(sql, i + 1)
                if ident:
                    occurrences.append(
                        ParamOccurrence(
                            name=ident.group(0),
                            start=i,
                            end=ident.end(),
                            style="colon",
                        )
                    )
                    i = ident.end()
                    continue
            i += 1
            continue

        # @param (skip @@ T-SQL system globals and email/identifier-preceded @)
        if ch == "@":
            if nxt == "@":
                i += 2
                while i < n and _is_ident_char(sql[i]):
                    i += 1
                continue
            if prev != "@" and not _is_ident_char(prev):
                ident = _IDENT_RE.match(sql, i + 1)
                if ident:
                    occurrences.append(
                        ParamOccurrence(
                            name=ident.group(0),
                            start=i,
                            end=ident.end(),
                            style="at",
                        )
                    )
                    i = ident.end()
                    continue
            i += 1
            continue

        # %(param)s
        if ch == "%":
            pyf = _PYFORMAT_RE.match(sql, i)
            if pyf:
                occurrences.append(
                    ParamOccurrence(
                        name=pyf.group(1),
                        start=i,
                        end=pyf.end(),
                        style="pyformat",
                    )
                )
                i = pyf.end()
                continue
            i += 1
            continue

        i += 1

    return occurrences


def extract_bind_params(sql: str) -> list[str]:
    """Return unique named bind parameters in SQL in first-seen order."""
    seen: set[str] = set()
    names: list[str] = []
    for occ in scan_bind_params(sql):
        if occ.name not in seen:
            seen.add(occ.name)
            names.append(occ.name)
    return names


def bind_params_for_dialect(
    sql: str,
    params: dict[str, Any] | None,
    dialect: str,
) -> tuple[str, Any]:
    """Rewrite named parameter placeholders (:p, @p, %(p)s) for the target DB driver.

    Returns (rewritten_sql, driver_params) where driver_params is:
      - dict for sqlite / oracle (:name) and postgres (%(name)s)
      - positional list for mssql / fabric (?)
      - None if params is None or empty.
    """
    if not params:
        return (sql, None)

    occurrences = scan_bind_params(sql)
    if not occurrences:
        return (sql, params)

    missing = [occ.name for occ in occurrences if occ.name not in params]
    if missing:
        unique_missing = list(dict.fromkeys(missing))
        raise SqlExecutionError(
            f"Missing values for bind parameter(s): {', '.join(unique_missing)}"
        )

    norm_dialect = dialect.lower()
    parts: list[str] = []
    cursor = 0

    if norm_dialect in ("mssql", "sqlserver", "fabric", "azure_sql", "synapse"):
        positional: list[Any] = []
        for occ in occurrences:
            parts.append(sql[cursor : occ.start])
            parts.append("?")
            positional.append(params[occ.name])
            cursor = occ.end
        parts.append(sql[cursor:])
        return ("".join(parts), positional)

    if norm_dialect in ("postgres", "postgresql"):
        for occ in occurrences:
            parts.append(sql[cursor : occ.start])
            parts.append(f"%({occ.name})s")
            cursor = occ.end
        parts.append(sql[cursor:])
        used = {occ.name: params[occ.name] for occ in occurrences}
        return ("".join(parts), used)

    # sqlite, oracle -> :name
    for occ in occurrences:
        parts.append(sql[cursor : occ.start])
        parts.append(f":{occ.name}")
        cursor = occ.end
    parts.append(sql[cursor:])
    used = {occ.name: params[occ.name] for occ in occurrences}
    return ("".join(parts), used)


def statement_at_offset(sql: str, offset: int) -> tuple[int, int] | None:
    """Return (start, end) 0-based bounds of the SQL statement containing offset."""
    n = len(sql)
    pos = 0
    seg_start = 0
    code_start: int | None = None
    code_end: int | None = None
    stmts: list[tuple[int, int, int, int]] = []

    while pos < n:
        ch = sql[pos]
        nxt = sql[pos + 1] if pos + 1 < n else ""

        if ch == "-" and nxt == "-":
            pos += 2
            while pos < n and sql[pos] != "\n":
                pos += 1
            continue

        if ch == "/" and nxt == "*":
            depth = 1
            pos += 2
            while pos < n and depth > 0:
                if pos + 1 < n and sql[pos] == "/" and sql[pos + 1] == "*":
                    depth += 1
                    pos += 2
                elif pos + 1 < n and sql[pos] == "*" and sql[pos + 1] == "/":
                    depth -= 1
                    pos += 2
                else:
                    pos += 1
            continue

        if ch in ("'", '"'):
            if code_start is None:
                code_start = pos
            quote = ch
            pos += 1
            while pos < n:
                if sql[pos] == quote:
                    if pos + 1 < n and sql[pos + 1] == quote:
                        pos += 2
                    else:
                        pos += 1
                        break
                else:
                    pos += 1
            code_end = pos
            continue

        if ch == "$":
            match = _DOLLAR_TAG_RE.match(sql, pos)
            if match:
                if code_start is None:
                    code_start = pos
                tag = match.group(0)
                end_idx = sql.find(tag, match.end())
                pos = n if end_idx == -1 else end_idx + len(tag)
                code_end = pos
                continue

        if ch == ";":
            if code_start is not None and code_end is not None:
                stmts.append((seg_start, pos, code_start, code_end))
            pos += 1
            seg_start = pos
            code_start = None
            code_end = None
            continue

        if ch in (" ", "\t", "\n", "\r", "\f"):
            pos += 1
            continue

        if code_start is None:
            code_start = pos
        pos += 1
        code_end = pos

    if code_start is not None and code_end is not None:
        stmts.append((seg_start, n, code_start, code_end))

    if not stmts:
        return None

    pt = max(0, min(offset, n))
    for _ss, _se, s, e in stmts:
        if s <= pt <= e:
            return (s, e)
    for ss, se, s, e in stmts:
        if ss <= pt <= se:
            return (s, e)
    return (stmts[-1][2], stmts[-1][3])
