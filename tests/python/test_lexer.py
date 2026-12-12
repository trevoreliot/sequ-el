"""Tests for lexer.py bind parameter extraction, dialect rewriting, and statement boundaries."""

from __future__ import annotations

import csv
from pathlib import Path

import pytest

from conftest import SubprocessRpcClient
from sequ_el_server.adapters.base import SqlExecutionError
from sequ_el_server.lexer import (
    bind_params_for_dialect,
    extract_bind_params,
    statement_at_offset,
)


def test_extract_bind_params_all_styles_and_exclusions() -> None:
    sql = """
    -- ignored :in_line_comment @also_ignored %(nope)s
    /* ignored /* nested :nested_param */ :still_comment */
    SELECT
        created_at::date,
        amount::numeric(10,2),
        'literal :not_a_param @nope %(no)s' AS s1,
        'it''s :still_literal' AS s2,
        "quoted:ident" AS q1,
        $$dollar :ignored_param @nope$$ AS d1,
        $tag$tagged :ignored_too$tag$ AS d2,
        @@ROWCOUNT AS sys_global
    FROM events
    WHERE id >= :min_id
      AND id <= @max_id
      AND name LIKE %(name_pat)s
      AND id <> :min_id
    """
    assert extract_bind_params(sql) == ["min_id", "max_id", "name_pat"]


def test_extract_bind_params_ignores_assignment_and_emails() -> None:
    sql = "SELECT 'a' WHERE x := 1 AND email = user@example.com AND tag = :real_param"
    assert extract_bind_params(sql) == ["real_param"]


def test_bind_params_for_dialect_rewrites_safely() -> None:
    sql = "SELECT id::int FROM t WHERE a = :x AND b = @y AND c = %(x)s AND note = ':x'"
    params = {"x": 10, "y": "ok", "unused": 99}

    pg_sql, pg_params = bind_params_for_dialect(sql, params, "postgres")
    assert (
        pg_sql
        == "SELECT id::int FROM t WHERE a = %(x)s AND b = %(y)s AND c = %(x)s AND note = ':x'"
    )
    assert pg_params == {"x": 10, "y": "ok"}

    ms_sql, ms_params = bind_params_for_dialect(sql, params, "mssql")
    assert ms_sql == "SELECT id::int FROM t WHERE a = ? AND b = ? AND c = ? AND note = ':x'"
    assert ms_params == [10, "ok", 10]

    sq_sql, sq_params = bind_params_for_dialect(sql, params, "sqlite")
    assert sq_sql == "SELECT id::int FROM t WHERE a = :x AND b = :y AND c = :x AND note = ':x'"
    assert sq_params == {"x": 10, "y": "ok"}

    with pytest.raises(SqlExecutionError, match="Missing values"):
        bind_params_for_dialect("SELECT :missing_p", {"other": 1}, "sqlite")


def test_rpc_execute_and_export_with_mixed_named_params(
    rpc_client: SubprocessRpcClient,
    seeded_sqlite_db: Path,
    tmp_path: Path,
) -> None:
    rpc_client.request(
        "connection/connect",
        {
            "conn_id": "param_db",
            "dialect": "sqlite",
            "params": {"database": str(seeded_sqlite_db)},
        },
    )

    sql = (
        "SELECT id, name FROM events "
        "WHERE id >= :lo AND id <= @hi AND name LIKE %(pat)s ORDER BY id"
    )
    exec_resp = rpc_client.request(
        "query/execute",
        {
            "task_id": "p-exec",
            "conn_id": "param_db",
            "sql": sql,
            "params": {"lo": 1, "hi": 5, "pat": "event_%"},
        },
    )
    assert "result" in exec_resp
    assert exec_resp["result"]["row_count"] == 5
    assert [r[0] for r in exec_resp["result"]["rows"]] == [1, 2, 3, 4, 5]

    csv_out = tmp_path / "param_export.csv"
    exp_resp = rpc_client.request(
        "query/export",
        {
            "task_id": "p-exp",
            "conn_id": "param_db",
            "sql": sql,
            "path": str(csv_out),
            "format": "csv",
            "params": {"lo": 10, "hi": 12, "pat": "event_%"},
        },
    )
    assert exp_resp["result"]["row_count"] == 3
    with csv_out.open("r", encoding="utf-8", newline="") as fh:
        rows = list(csv.reader(fh))
    assert [r[0] for r in rows[1:]] == ["10", "11", "12"]


def test_statement_at_offset_handles_quotes_comments_and_dollar_quotes() -> None:
    sql = "SELECT 'a;b'; -- comment ; here\nSELECT $$c;d$$;"
    b1 = statement_at_offset(sql, 4)
    assert b1 is not None
    assert sql[b1[0] : b1[1]] == "SELECT 'a;b'"

    b2 = statement_at_offset(sql, len(sql) - 2)
    assert b2 is not None
    assert sql[b2[0] : b2[1]] == "SELECT $$c;d$$"
