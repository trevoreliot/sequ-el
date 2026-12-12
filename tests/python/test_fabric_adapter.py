"""Tests for Azure Entra ID token provider and FabricAdapter silent token refresh."""

from __future__ import annotations

import struct
import time
from types import SimpleNamespace
from typing import Any

import pytest

from sequ_el_server.adapters.base import AuthError, ConnectionConfig
from sequ_el_server.adapters.fabric import FabricAdapter
from sequ_el_server.auth import (
    DEFAULT_AZURE_SQL_SCOPE,
    SQL_COPT_SS_ACCESS_TOKEN,
    AuthConfig,
    CachedToken,
    fetch_azure_entra_token,
    pack_odbc_access_token,
    parse_auth_config,
)


class FakeOdbcError(Exception):
    pass


class FakeFabricCursor:
    def __init__(self, conn: FakeFabricConn) -> None:
        self._conn = conn
        self.description: list[tuple[Any, ...]] | None = None
        self._rows: list[tuple[Any, ...]] = []
        self._pos = 0

    def execute(self, sql: str, params: Any = None) -> None:
        self._conn.executed.append((sql, params))
        if "SERVERPROPERTY" in sql:
            self.description = [("ver", str, None, 128, 128, 0, False)]
            self._rows = [("12.0.2000.8",)]
            self._pos = 0
            return
        if self._conn.fail_with_expired:
            raise FakeOdbcError(
                "28000",
                "Login failed for user '<token-identified principal>'. Token is expired. (18456)",
            )
        self.description = [("val", int, None, 8, 19, 0, False)]
        self._rows = [(42,)]
        self._pos = 0

    def fetchone(self) -> tuple[Any, ...] | None:
        if self._pos >= len(self._rows):
            return None
        r = self._rows[self._pos]
        self._pos += 1
        return r

    def fetchmany(self, size: int) -> list[tuple[Any, ...]]:
        chunk = self._rows[self._pos : self._pos + size]
        self._pos += len(chunk)
        return chunk

    def fetchall(self) -> list[tuple[Any, ...]]:
        chunk = self._rows[self._pos :]
        self._pos = len(self._rows)
        return chunk

    def cancel(self) -> None:
        pass

    def close(self) -> None:
        pass


class FakeFabricConn:
    def __init__(self, *, fail_with_expired: bool = False) -> None:
        self.executed: list[tuple[str, Any]] = []
        self.fail_with_expired = fail_with_expired
        self.closed = False

    def cursor(self) -> FakeFabricCursor:
        return FakeFabricCursor(self)

    def close(self) -> None:
        self.closed = True


def test_pack_odbc_access_token_utf16le_struct() -> None:
    jwt = "eyJhbGciOiJSUzI1NiJ9.payload.sig"
    packed = pack_odbc_access_token(jwt)
    (byte_len,) = struct.unpack("<I", packed[:4])
    payload = packed[4:]
    assert byte_len == len(payload)
    assert byte_len == len(jwt) * 2
    assert payload.decode("utf-16-le") == jwt


@pytest.mark.parametrize(
    ("method", "expected_cls"),
    [
        ("cli", "AzureCliCredential"),
        ("browser", "InteractiveBrowserCredential"),
        ("default", "DefaultAzureCredential"),
    ],
)
def test_fetch_azure_entra_token_all_credential_methods(
    method: str,
    expected_cls: str,
) -> None:
    calls: list[tuple[str, dict[str, Any], str]] = []

    def _make_cred_cls(name: str) -> type:
        class _Cred:
            def __init__(self, **kwargs: Any) -> None:
                self._kwargs = kwargs

            def get_token(self, scope: str) -> Any:
                calls.append((name, self._kwargs, scope))
                return SimpleNamespace(token=f"tok-{name}", expires_on=1893456000)

        return _Cred

    fake_az = SimpleNamespace(
        AzureCliCredential=_make_cred_cls("AzureCliCredential"),
        InteractiveBrowserCredential=_make_cred_cls("InteractiveBrowserCredential"),
        DefaultAzureCredential=_make_cred_cls("DefaultAzureCredential"),
    )

    cfg = parse_auth_config(
        {"type": "azure_entra", "method": method, "tenant_id": "tenant-xyz"}
    )
    tok = fetch_azure_entra_token(cfg, azure_identity_module=fake_az)
    assert tok.access_token == f"tok-{expected_cls}"
    assert tok.expires_at == 1893456000.0
    assert len(calls) == 1
    assert calls[0][0] == expected_cls
    assert calls[0][2] == DEFAULT_AZURE_SQL_SCOPE

    # Failures wrap cleanly as AuthError with actionable hint for CLI
    def _broken_cred(**_kw: Any) -> Any:
        raise RuntimeError("Please run 'az login' to setup account")

    broken_az = SimpleNamespace(AzureCliCredential=_broken_cred)
    with pytest.raises(AuthError, match="az login"):
        fetch_azure_entra_token(
            AuthConfig(auth_type="azure_entra", method="cli"),
            azure_identity_module=broken_az,
        )


def test_fabric_connect_packs_token_and_strips_uid_pwd() -> None:
    connect_calls: list[tuple[str, dict[str, Any]]] = []
    now = time.time()

    def _connect(conn_str: str, **kwargs: Any) -> FakeFabricConn:
        connect_calls.append((conn_str, kwargs))
        return FakeFabricConn()

    def _fetcher(_cfg: AuthConfig) -> CachedToken:
        return CachedToken(access_token="initial-jwt", expires_at=now + 3600)

    cfg = ConnectionConfig(
        conn_id="fab-dw",
        dialect="fabric",
        params={
            "server": "abc.datawarehouse.fabric.microsoft.com",
            "database": "lakehouse_prod",
            "authentication": "ActiveDirectoryInteractive",
        },
        auth={"type": "azure_entra", "method": "cli"},
        read_only=True,
    )
    adapter = FabricAdapter(cfg, connect_fn=_connect, token_fetcher=_fetcher)
    ver = adapter.connect()
    try:
        assert ver == "Fabric 12.0.2000.8"
        assert len(connect_calls) == 1
        conn_str, kwargs = connect_calls[0]
        assert "Encrypt=yes" in conn_str
        assert "ApplicationIntent=ReadOnly" in conn_str
        assert "UID=" not in conn_str
        assert "PWD=" not in conn_str
        assert "Authentication=" not in conn_str
        assert SQL_COPT_SS_ACCESS_TOKEN in kwargs["attrs_before"]
        assert kwargs["attrs_before"][SQL_COPT_SS_ACCESS_TOKEN] == pack_odbc_access_token(
            "initial-jwt"
        )
    finally:
        adapter.disconnect()


def test_fabric_proactive_pre_expiry_silent_reconnect() -> None:
    now = time.time()
    tokens = [
        CachedToken(access_token="expiring-jwt", expires_at=now + 60),  # inside 300s buffer
        CachedToken(access_token="fresh-jwt", expires_at=now + 3600),
    ]
    fetch_idx = 0
    conns: list[FakeFabricConn] = []
    packed_tokens: list[bytes] = []
    status_events: list[tuple[str, str]] = []

    def _fetcher(_cfg: AuthConfig) -> CachedToken:
        nonlocal fetch_idx
        tok = tokens[min(fetch_idx, len(tokens) - 1)]
        fetch_idx += 1
        return tok

    def _connect(_cs: str, **kwargs: Any) -> FakeFabricConn:
        packed_tokens.append(kwargs["attrs_before"][SQL_COPT_SS_ACCESS_TOKEN])
        c = FakeFabricConn()
        conns.append(c)
        return c

    adapter = FabricAdapter(
        ConnectionConfig(
            conn_id="fab-proactive",
            dialect="fabric",
            params={"server": "ws.fabric.microsoft.com", "database": "wh"},
            auth={"type": "azure_entra", "method": "cli"},
        ),
        connect_fn=_connect,
        token_fetcher=_fetcher,
        refresh_buffer_seconds=300.0,
    )
    adapter.set_status_callback(lambda state, detail: status_events.append((state, detail)))
    adapter.connect()
    try:
        res = adapter.execute("SELECT 42 AS val")
        assert res.rows == [[42]]
        # Proactive refresh closed first conn, opened fresh conn with fresh-jwt, emitted status
        assert len(conns) == 2
        assert conns[0].closed is True
        assert packed_tokens[0] == pack_odbc_access_token("expiring-jwt")
        assert packed_tokens[1] == pack_odbc_access_token("fresh-jwt")
        assert [s for s, _ in status_events] == ["reauthenticating", "connected"]
    finally:
        adapter.disconnect()


def test_fabric_reactive_expired_token_silent_retry() -> None:
    now = time.time()
    tokens = [
        CachedToken(access_token="stale-jwt", expires_at=now + 3600),
        CachedToken(access_token="recovered-jwt", expires_at=now + 7200),
    ]
    fetch_idx = 0
    conns: list[FakeFabricConn] = []
    packed_tokens: list[bytes] = []
    status_events: list[tuple[str, str]] = []

    def _fetcher(_cfg: AuthConfig) -> CachedToken:
        nonlocal fetch_idx
        tok = tokens[min(fetch_idx, len(tokens) - 1)]
        fetch_idx += 1
        return tok

    def _connect(_cs: str, **kwargs: Any) -> FakeFabricConn:
        packed_tokens.append(kwargs["attrs_before"][SQL_COPT_SS_ACCESS_TOKEN])
        # First connection rejects queries with expired token error; second succeeds
        c = FakeFabricConn(fail_with_expired=(len(conns) == 0))
        conns.append(c)
        return c

    adapter = FabricAdapter(
        ConnectionConfig(
            conn_id="fab-reactive",
            dialect="fabric",
            params={"server": "ws.fabric.microsoft.com", "database": "wh"},
            auth={"type": "azure_entra", "method": "cli"},
        ),
        connect_fn=_connect,
        token_fetcher=_fetcher,
    )
    adapter.set_status_callback(lambda state, detail: status_events.append((state, detail)))
    adapter.connect()
    try:
        res = adapter.execute("SELECT 42 AS val")
        assert res.rows == [[42]]
        assert len(conns) == 2
        assert conns[0].closed is True
        assert packed_tokens[1] == pack_odbc_access_token("recovered-jwt")
        assert [s for s, _ in status_events] == ["reauthenticating", "connected"]
    finally:
        adapter.disconnect()
