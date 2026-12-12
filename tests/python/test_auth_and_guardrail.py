"""Unit tests for auth.py config/token caching and SQL read-only guardrail helpers."""

from __future__ import annotations

import time

import pytest

from sequ_el_server.adapters.base import (
    AuthError,
    detect_mutating_keyword,
    offset_to_line_col,
)
from sequ_el_server.auth import (
    DEFAULT_AZURE_SQL_SCOPE,
    AuthConfig,
    AuthProvider,
    CachedToken,
    parse_auth_config,
)


def test_parse_auth_config_variants() -> None:
    assert parse_auth_config(None) == AuthConfig(auth_type="none")
    assert parse_auth_config({"type": "none"}) == AuthConfig(auth_type="none")

    pw = parse_auth_config({"type": "password", "user": "analyst", "password": "secret"})
    assert pw.auth_type == "password"
    assert pw.user == "analyst"
    assert pw.password == "secret"

    entra = parse_auth_config({"type": "azure_entra", "method": "cli", "tenant_id": "t-1"})
    assert entra.auth_type == "azure_entra"
    assert entra.method == "cli"
    assert entra.tenant_id == "t-1"
    assert entra.scope == DEFAULT_AZURE_SQL_SCOPE

    with pytest.raises(AuthError):
        parse_auth_config({"type": "kerberos"})

    with pytest.raises(AuthError):
        parse_auth_config({"type": "azure_entra", "method": "magic"})


def test_auth_provider_caches_and_refreshes_entra_tokens() -> None:
    calls: list[str] = []
    reauth_events: list[str] = []
    now = time.time()
    tokens = [
        CachedToken(access_token="tok-1", expires_at=now + 600),
        CachedToken(access_token="tok-2", expires_at=now + 1200),
    ]

    def _fetcher(cfg: AuthConfig) -> CachedToken:
        calls.append(cfg.scope)
        return tokens[len(calls) - 1]

    cfg = parse_auth_config({"type": "azure_entra", "method": "cli"})
    provider = AuthProvider(cfg, token_fetcher=_fetcher, on_reauthenticate=reauth_events.append)

    t1 = provider.get_access_token()
    assert t1.access_token == "tok-1"
    assert len(calls) == 1
    assert len(reauth_events) == 1

    # Second call within valid window returns cached token without re-fetching
    t1_cached = provider.get_access_token()
    assert t1_cached.access_token == "tok-1"
    assert len(calls) == 1

    # Force refresh fetches next token and emits reauth callback
    t2 = provider.get_access_token(force_refresh=True)
    assert t2.access_token == "tok-2"
    assert len(calls) == 2
    assert len(reauth_events) == 2


@pytest.mark.parametrize(
    ("sql", "expected"),
    [
        ("DELETE FROM users WHERE id = 1", "DELETE"),
        ("  -- lead comment\n  /* block */ DROP TABLE events;", "DROP"),
        ("UPDATE orders SET status = 'x'", "UPDATE"),
        ("TRUNCATE TABLE logs", "TRUNCATE"),
        ("ALTER TABLE t ADD COLUMN c int", "ALTER"),
        ("INSERT INTO t VALUES (1)", "INSERT"),
        ("WITH old AS (SELECT id FROM t) DELETE FROM t USING old WHERE t.id = old.id", "DELETE"),
        ("WITH cte AS (SELECT 1) UPDATE t SET x = 2", "UPDATE"),
        ("SET TRANSACTION READ WRITE", "SET"),
        ("SELECT * FROM deleted_users", None),
        ("SELECT 'DROP TABLE users' AS txt -- DELETE FROM x", None),
        ("SELECT $$TRUNCATE TABLE x;$$ AS body", None),
        ("WITH cte AS (SELECT 1) SELECT * FROM cte", None),
        ("EXPLAIN SELECT * FROM users", None),
        ("   -- comment only", None),
    ],
)
def test_detect_mutating_keyword(sql: str, expected: str | None) -> None:
    assert detect_mutating_keyword(sql) == expected


def test_offset_to_line_col() -> None:
    sql = "SELECT 1,\n  bad_col\nFROM events"
    assert offset_to_line_col(sql, 1) == (1, 1)
    assert offset_to_line_col(sql, 8) == (1, 8)
    # Position 13 is 'b' on line 2 (10 chars on line 1 incl '\n' + 2 spaces -> col 3)
    assert offset_to_line_col(sql, 13) == (2, 3)
    # Position 21 is 'F' on line 3 col 1
    assert offset_to_line_col(sql, 21) == (3, 1)
