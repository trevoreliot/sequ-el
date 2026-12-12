"""Microsoft Fabric / Azure SQL adapter with Microsoft Entra ID token auth."""

from __future__ import annotations

import contextlib
import threading
from typing import Any

from sequ_el_server.adapters.base import (
    AuthError,
    ConnectionConfig,
    ConnectionError,
    ExplainResult,
    ProgressCallback,
    QueryResult,
)
from sequ_el_server.adapters.mssql import MSSQLAdapter
from sequ_el_server.auth import (
    SQL_COPT_SS_ACCESS_TOKEN,
    AuthProvider,
    CachedToken,
    TokenFetcher,
    pack_odbc_access_token,
    parse_auth_config,
)

DEFAULT_TOKEN_REFRESH_BUFFER_SECONDS = 300.0


def _is_token_expiry_error(exc: Exception) -> bool:
    """Return True if exc indicates an expired or rejected Entra access token."""
    if isinstance(exc, AuthError):
        return True
    msg = str(exc).lower()
    return any(
        needle in msg
        for needle in (
            "token",
            "expired",
            "login failed",
            "(18456)",
            "communication link failure",
            "08s01",
        )
    )


class FabricAdapter(MSSQLAdapter):
    """Azure Fabric / Azure SQL adapter subclassing MSSQLAdapter with Entra ID tokens."""

    def __init__(
        self,
        config: ConnectionConfig,
        *,
        connect_fn: Any = None,
        token_fetcher: TokenFetcher | None = None,
        refresh_buffer_seconds: float = DEFAULT_TOKEN_REFRESH_BUFFER_SECONDS,
    ) -> None:
        effective_auth = config.auth
        if not effective_auth or str(effective_auth.get("type", "none")).lower() == "none":
            effective_auth = {"type": "azure_entra", "method": "cli"}

        super().__init__(config, connect_fn=connect_fn)
        self._auth_provider = AuthProvider(
            parse_auth_config(effective_auth),
            token_fetcher=token_fetcher,
        )
        self._refresh_buffer_seconds = refresh_buffer_seconds
        self._conn_token: CachedToken | None = None
        self._server_version: str = ""
        self._reauth_lock = threading.Lock()

    def _uses_entra_token(self) -> bool:
        return self._auth_provider.config.auth_type == "azure_entra"

    def _include_password_in_conn_str(self) -> bool:
        if self._uses_entra_token():
            return False
        return super()._include_password_in_conn_str()

    def _build_connection_string(self) -> str:
        conn_str = super()._build_connection_string()
        if not self._uses_entra_token():
            return conn_str

        # ODBC Driver 18 forbids UID/PWD/Authentication alongside SQL_COPT_SS_ACCESS_TOKEN
        filtered_parts = []
        has_encrypt = False
        for part in conn_str.split(";"):
            stripped = part.strip()
            if not stripped:
                continue
            key = stripped.split("=", 1)[0].strip().lower()
            if key in ("uid", "pwd", "authentication"):
                continue
            if key == "encrypt":
                has_encrypt = True
            filtered_parts.append(stripped)
        if not has_encrypt:
            filtered_parts.append("Encrypt=yes")
        return ";".join(filtered_parts)

    def _build_connect_kwargs(self) -> dict[str, Any]:
        kwargs = super()._build_connect_kwargs()
        if self._uses_entra_token():
            token = self._auth_provider.get_access_token(
                refresh_buffer_seconds=self._refresh_buffer_seconds
            )
            kwargs["attrs_before"] = {
                SQL_COPT_SS_ACCESS_TOKEN: pack_odbc_access_token(token.access_token)
            }
            self._last_opened_token = token
        return kwargs

    def connect(self) -> str:
        self._last_opened_token: CachedToken | None = None
        version = super().connect()
        self._conn_token = self._last_opened_token
        self._server_version = version.replace("MSSQL ", "Fabric ", 1)
        return self._server_version

    def disconnect(self) -> None:
        self._conn_token = None
        super().disconnect()

    def _reconnect_with_fresh_token(self, reason: str) -> None:
        """Refresh Entra token and seamlessly swap the interactive ODBC connection."""
        with self._reauth_lock:
            self.emit_status("reauthenticating", reason)
            try:
                self._auth_provider.invalidate_token()
                fresh_token = self._auth_provider.get_access_token(
                    force_refresh=True,
                    refresh_buffer_seconds=self._refresh_buffer_seconds,
                )
                new_conn = self._open_connection()
            except Exception as exc:  # noqa: BLE001
                self.emit_status("error", str(exc))
                if isinstance(exc, (AuthError, ConnectionError)):
                    raise
                raise AuthError(f"Fabric reauthentication failed: {exc}") from exc

            with self._exec_lock:
                old_conn = self._conn
                self._conn = new_conn
                self._conn_token = fresh_token
            if old_conn is not None:
                with contextlib.suppress(Exception):
                    old_conn.close()

            self.emit_status("connected", self._server_version or "Reauthenticated")

    def _ensure_fresh_token(self) -> None:
        if (
            self._uses_entra_token()
            and self._conn is not None
            and (
                self._conn_token is None
                or self._conn_token.is_expiring(buffer_seconds=self._refresh_buffer_seconds)
            )
        ):
            self._reconnect_with_fresh_token("Entra access token expiring; refreshing")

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

        self._ensure_fresh_token()

        try:
            return super().execute(
                sql,
                limit=limit,
                max_cell_chars=max_cell_chars,
                params=params,
                cancel_event=cancel_event,
                on_progress=on_progress,
            )
        except (AuthError, ConnectionError) as exc:
            if not self._uses_entra_token() or not _is_token_expiry_error(exc):
                raise
            if cancel_event is not None and cancel_event.is_set():
                raise
            # Silent token expiry recovery: reauthenticate and retry once
            self._reconnect_with_fresh_token("Token expired; reauthenticating")
            return super().execute(
                sql,
                limit=limit,
                max_cell_chars=max_cell_chars,
                params=params,
                cancel_event=cancel_event,
                on_progress=on_progress,
            )

    def explain(
        self,
        sql: str,
        *,
        analyze: bool = False,
        cancel_event: threading.Event | None = None,
        on_progress: ProgressCallback | None = None,
    ) -> ExplainResult:
        if self._conn is None:
            raise ConnectionError(f"Connection '{self.config.conn_id}' is not connected")
        self._ensure_fresh_token()
        return super().explain(
            sql,
            analyze=analyze,
            cancel_event=cancel_event,
            on_progress=on_progress,
        )
