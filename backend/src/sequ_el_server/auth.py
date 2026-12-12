"""Pluggable authentication configuration, Azure Entra ID provider, and token caching."""

from __future__ import annotations

import struct
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any, Literal

from sequ_el_server.adapters.base import AuthError

AuthType = Literal["none", "password", "azure_entra"]
EntraMethod = Literal["cli", "browser", "default"]

DEFAULT_AZURE_SQL_SCOPE = "https://database.windows.net/.default"
SQL_COPT_SS_ACCESS_TOKEN = 1256

VALID_AUTH_TYPES: frozenset[str] = frozenset({"none", "password", "azure_entra"})
VALID_ENTRA_METHODS: frozenset[str] = frozenset({"cli", "browser", "default"})


@dataclass(slots=True, frozen=True)
class AuthConfig:
    """Validated authentication configuration matching GEMINI.md Section 3.7."""

    auth_type: AuthType = "none"
    user: str | None = None
    password: str | None = None
    method: EntraMethod = "cli"
    tenant_id: str | None = None
    scope: str = DEFAULT_AZURE_SQL_SCOPE


@dataclass(slots=True)
class CachedToken:
    """In-memory OAuth access token with expiration timestamp (epoch seconds)."""

    access_token: str
    expires_at: float

    def is_expiring(self, buffer_seconds: float = 300.0, now: float | None = None) -> bool:
        """Return True if token is expired or within buffer_seconds of expiry."""
        current = time.time() if now is None else now
        return current >= (self.expires_at - buffer_seconds)


def pack_odbc_access_token(access_token: str) -> bytes:
    """Pack a Microsoft Entra ID JWT into the ODBC Driver 18 UTF-16-LE token struct.

    Format required by SQL_COPT_SS_ACCESS_TOKEN (1256):
      4-byte little-endian unsigned byte length followed by UTF-16-LE encoded bytes.
    """
    token_bytes = access_token.encode("utf-16-le")
    return struct.pack(f"<I{len(token_bytes)}s", len(token_bytes), token_bytes)


def parse_auth_config(raw: dict[str, Any] | None) -> AuthConfig:
    """Validate and normalize a raw JSON-RPC AuthConfig dictionary."""
    if not raw:
        return AuthConfig(auth_type="none")
    if not isinstance(raw, dict):
        raise AuthError("Auth configuration must be a JSON object")

    raw_type = str(raw.get("type", "none")).lower()
    if raw_type not in VALID_AUTH_TYPES:
        raise AuthError(f"Unsupported auth type: {raw_type!r}")

    if raw_type == "none":
        return AuthConfig(auth_type="none")

    if raw_type == "password":
        user = raw.get("user")
        password = raw.get("password")
        if user is not None and not isinstance(user, str):
            raise AuthError("Password auth 'user' must be a string")
        if password is not None and not isinstance(password, str):
            raise AuthError("Password auth 'password' must be a string")
        return AuthConfig(
            auth_type="password",
            user=user,
            password=password,
        )

    # azure_entra
    raw_method = str(raw.get("method") or "cli").lower()
    if raw_method not in VALID_ENTRA_METHODS:
        raise AuthError(f"Unsupported azure_entra method: {raw_method!r}")

    tenant_id = raw.get("tenant_id")
    if tenant_id is not None and not isinstance(tenant_id, str):
        raise AuthError("azure_entra 'tenant_id' must be a string or null")

    scope = raw.get("scope") or DEFAULT_AZURE_SQL_SCOPE
    if not isinstance(scope, str) or not scope:
        raise AuthError("azure_entra 'scope' must be a non-empty string")

    return AuthConfig(
        auth_type="azure_entra",
        method=raw_method,  # type: ignore[arg-type]
        tenant_id=tenant_id,
        scope=scope,
    )


def _import_azure_identity() -> Any:
    try:
        import azure.identity as azure_identity
    except ImportError as exc:
        raise AuthError(
            "azure-identity is not installed. Install with `uv sync --extra fabric` "
            "to enable Microsoft Entra ID authentication."
        ) from exc
    return azure_identity


def fetch_azure_entra_token(
    config: AuthConfig,
    *,
    azure_identity_module: Any = None,
) -> CachedToken:
    """Acquire a Microsoft Entra ID access token via azure-identity.

    Supports `cli' (AzureCliCredential), `browser' (InteractiveBrowserCredential),
    and `default' (DefaultAzureCredential) targeting `config.scope'
    (default `https://database.windows.net/.default').
    """
    az = azure_identity_module if azure_identity_module is not None else _import_azure_identity()

    try:
        if config.method == "cli":
            cred_kwargs: dict[str, Any] = {}
            if config.tenant_id:
                cred_kwargs["tenant_id"] = config.tenant_id
            credential = az.AzureCliCredential(**cred_kwargs)
        elif config.method == "browser":
            cred_kwargs = {}
            if config.tenant_id:
                cred_kwargs["tenant_id"] = config.tenant_id
            credential = az.InteractiveBrowserCredential(**cred_kwargs)
        else:  # default
            cred_kwargs = {}
            if config.tenant_id:
                cred_kwargs["interactive_browser_tenant_id"] = config.tenant_id
                cred_kwargs["visual_studio_code_tenant_id"] = config.tenant_id
            credential = az.DefaultAzureCredential(**cred_kwargs)

        token = credential.get_token(config.scope)
    except AuthError:
        raise
    except Exception as exc:  # noqa: BLE001
        hint = " (try running `az login`)" if config.method == "cli" else ""
        raise AuthError(
            f"Microsoft Entra ID ({config.method}) authentication failed{hint}: {exc}"
        ) from exc

    access_token = getattr(token, "token", None)
    expires_on = getattr(token, "expires_on", None)
    if not isinstance(access_token, str) or not access_token:
        raise AuthError("Microsoft Entra ID returned an empty access token")
    if not isinstance(expires_on, (int, float)):
        raise AuthError("Microsoft Entra ID token is missing numeric 'expires_on'")

    return CachedToken(access_token=access_token, expires_at=float(expires_on))


TokenFetcher = Callable[[AuthConfig], CachedToken]


class AuthProvider:
    """Resolves connection credentials and caches Entra tokens in memory only."""

    def __init__(
        self,
        config: AuthConfig,
        *,
        token_fetcher: TokenFetcher | None = None,
        on_reauthenticate: Callable[[str], None] | None = None,
    ) -> None:
        self.config = config
        self._token_fetcher = token_fetcher or fetch_azure_entra_token
        self._on_reauthenticate = on_reauthenticate
        self._lock = threading.Lock()
        self._cached_token: CachedToken | None = None

    def get_password_credentials(self) -> tuple[str | None, str | None]:
        """Return (user, password) for password auth, or (None, None) for none auth."""
        if self.config.auth_type == "password":
            return (self.config.user, self.config.password)
        return (None, None)

    def get_access_token(
        self,
        *,
        force_refresh: bool = False,
        refresh_buffer_seconds: float = 300.0,
    ) -> CachedToken:
        """Return a valid cached Entra token, refreshing transparently when expiring."""
        if self.config.auth_type != "azure_entra":
            raise AuthError(
                "Access tokens are only supported for 'azure_entra' auth "
                f"(got {self.config.auth_type!r})"
            )

        with self._lock:
            if (
                not force_refresh
                and self._cached_token is not None
                and not self._cached_token.is_expiring(buffer_seconds=refresh_buffer_seconds)
            ):
                return self._cached_token

            if self._on_reauthenticate is not None:
                self._on_reauthenticate("Refreshing Microsoft Entra ID access token")

            token = self._token_fetcher(self.config)
            self._cached_token = token
            return token

    def invalidate_token(self) -> None:
        """Clear any cached in-memory token."""
        with self._lock:
            self._cached_token = None
