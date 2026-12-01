"""Renew a rejected Moodle web-service token through the saved UFMG SSO session."""

from collections.abc import Callable
from functools import wraps
from hashlib import sha256
from inspect import signature
from threading import Lock
from time import perf_counter, time
from typing import Any, Protocol

from credential_lifetime import (
    MOODLE_TOKEN,
    UFMG_SESSION,
    CredentialLifetimeRecorder,
)
from moodle_structured_dates import MoodleMobileAuthorization
from moodle_token_store import (
    MoodleAuthorizationRequired,
    MoodleTokens,
    credential_lifetime_fields,
)
from sync_timing import Telemetry, _emit
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession


class _Sessions(Protocol):
    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...

    def delete(self, user_id: str) -> None: ...


class _Tokens(Protocol):
    def load(self, user_id: str, *, now: int) -> MoodleTokens | None: ...

    def save(
        self,
        user_id: str,
        *,
        webservice_token: str,
        private_token: str,
        term: str,
        now: int,
    ) -> object: ...


class _Issuer(Protocol):
    def authorize_mobile_download(self, token: str, *, term: str) -> MoodleMobileAuthorization: ...


class MoodleCredentialRecovery:
    """Reuse a concurrent replacement or issue one through the stored SSO cookie."""

    def __init__(
        self,
        user_id: str,
        sessions: _Sessions,
        tokens: _Tokens,
        issuer: _Issuer,
        *,
        telemetry: Telemetry | None = None,
        clock: Callable[[], float] = time,
        lifetime: CredentialLifetimeRecorder | None = None,
    ) -> None:
        self._lifetime = lifetime
        self._user_id = user_id
        self._sessions = sessions
        self._tokens = tokens
        self._issuer = issuer
        self._telemetry = telemetry
        self._clock = clock
        self._lock = Lock()

    def refresh(self, rejected_token: str, *, term: str, operation: str) -> MoodleTokens:
        started = perf_counter()
        now = int(self._clock())
        with self._lock:
            current: MoodleTokens | None
            try:
                current = self._tokens.load(self._user_id, now=now)
            except MoodleAuthorizationRequired:
                current = None

            if (
                current is not None
                and current.term == term
                and current.webservice_token != rejected_token
            ):
                _emit(
                    self._telemetry,
                    "moodle_token_refresh_reused",
                    {
                        "term": term,
                        "operation": operation,
                        "reason": "concurrent_refresh_already_replaced_token",
                        "credential_age_seconds": max(0, now - current.first_seen_at),
                        "credential_expiry_known": current.expires_at is not None,
                        "credential_expires_at": current.expires_at,
                    },
                )
                return current

            old_lifetime = credential_lifetime_fields(current, now) if current is not None else {}
            old_first_seen_at = current.first_seen_at if current is not None else None
            if self._lifetime is not None:
                self._lifetime.record_event(
                    MOODLE_TOKEN, "rejected", first_seen_at=old_first_seen_at, observed_at=now
                )
            _emit(
                self._telemetry,
                "moodle_token_refresh_started",
                {
                    "term": term,
                    "operation": operation,
                    "trigger": "confirmed_invalid_token",
                    "credential_age_seconds": old_lifetime.get("credential_age_seconds"),
                    "credential_expiry_known": old_lifetime.get("credential_expiry_known"),
                    "credential_expires_at": old_lifetime.get("credential_expires_at"),
                },
            )
            session: UFMGSession | None = None
            try:
                session = self._sessions.load(self._user_id, now=now)
                if session is None:
                    raise UFMGReauthenticationRequired("UFMG reauthentication required")
                try:
                    issued = self._issuer.authorize_mobile_download(session.token, term=term)
                except UFMGReauthenticationRequired:
                    # Moodle SSO confirmed the saved IdP session is no longer valid.
                    self._sessions.delete(self._user_id)
                    raise
                if (
                    not issued.direct_download_supported
                    or issued.private_token is None
                    or issued.webservice_token == rejected_token
                ):
                    raise MoodleAuthorizationRequired("Moodle token renewal was not confirmed")
                metadata = self._tokens.save(
                    self._user_id,
                    webservice_token=issued.webservice_token,
                    private_token=issued.private_token,
                    term=term,
                    now=now,
                )
                refreshed = MoodleTokens(
                    webservice_token=issued.webservice_token,
                    private_token=issued.private_token,
                    term=term,
                    first_seen_at=getattr(metadata, "first_seen_at", now),
                    expires_at=getattr(metadata, "expires_at", None),
                )
            except Exception as error:
                if self._lifetime is not None:
                    self._lifetime.record_event(
                        MOODLE_TOKEN,
                        "renewal_failed",
                        first_seen_at=old_first_seen_at,
                        observed_at=now,
                    )
                reason = getattr(error, "reason", type(error).__name__)
                _emit(
                    self._telemetry,
                    "moodle_token_refresh_failed",
                    {
                        "term": term,
                        "operation": operation,
                        "trigger": "confirmed_invalid_token",
                        "reason": reason if isinstance(reason, str) else type(error).__name__,
                        "duration_ms": round((perf_counter() - started) * 1_000, 3),
                        "old_credential_age_seconds": old_lifetime.get("credential_age_seconds"),
                        "old_credential_expiry_known": old_lifetime.get("credential_expiry_known"),
                        "old_credential_expires_at": old_lifetime.get("credential_expires_at"),
                        "ufmg_session_age_seconds": (
                            max(0, now - session.created_at) if session is not None else None
                        ),
                        "ufmg_session_expiry_known": (
                            session.expires_at is not None if session is not None else None
                        ),
                        "ufmg_session_expires_at": (
                            session.expires_at if session is not None else None
                        ),
                    },
                )
                raise

            if self._lifetime is not None:
                self._lifetime.record_event(
                    MOODLE_TOKEN, "renewed", first_seen_at=old_first_seen_at, observed_at=now
                )
                # Moodle accepted the saved UFMG session through SAML.
                self._lifetime.record_success(
                    UFMG_SESSION, first_seen_at=session.created_at, observed_at=now
                )
            _emit(
                self._telemetry,
                "moodle_token_refresh_succeeded",
                {
                    "term": term,
                    "operation": operation,
                    "trigger": "confirmed_invalid_token",
                    "duration_ms": round((perf_counter() - started) * 1_000, 3),
                    "old_credential_age_seconds": old_lifetime.get("credential_age_seconds"),
                    "old_credential_expiry_known": old_lifetime.get("credential_expiry_known"),
                    "old_credential_expires_at": old_lifetime.get("credential_expires_at"),
                    "ufmg_session_age_seconds": max(0, now - session.created_at),
                    "ufmg_session_expiry_known": session.expires_at is not None,
                    "ufmg_session_expires_at": session.expires_at,
                    "new_credential_expiry_known": refreshed.expires_at is not None,
                },
            )
            return refreshed


class AutoRenewingMoodleClient:
    """Retry one read call once after Moodle explicitly rejects its token."""

    def __init__(
        self,
        client: Any,
        recovery: MoodleCredentialRecovery,
        *,
        telemetry: Telemetry | None = None,
    ) -> None:
        self._client = client
        self._recovery = recovery
        self._telemetry = telemetry
        self._replacements: dict[bytes, MoodleTokens] = {}
        self._lock = Lock()
        self._wrapped: dict[str, Callable[..., Any]] = {}
        for name in dir(client):
            method = getattr(client, name)
            if not callable(method):
                continue
            try:
                method_signature = signature(method)
            except (TypeError, ValueError):
                continue
            if "webservice_token" not in method_signature.parameters:
                continue
            self._wrapped[name] = self._wrap(name, method, method_signature)

    def __getattr__(self, name: str) -> Any:
        wrapped = self._wrapped.get(name)
        return wrapped if wrapped is not None else getattr(self._client, name)

    def _wrap(
        self,
        name: str,
        method: Callable[..., Any],
        method_signature: Any,
    ) -> Callable[..., Any]:
        @wraps(method)
        def call(*args: Any, **kwargs: Any) -> Any:
            bound = method_signature.bind(*args, **kwargs)
            supplied = bound.arguments.get("webservice_token")
            term = bound.arguments.get("term")
            if not isinstance(supplied, str) or not isinstance(term, str):
                return method(*args, **kwargs)

            effective = self._replacement_for(supplied)
            if effective is not None:
                self._apply(bound, effective)
            try:
                return method(*bound.args, **bound.kwargs)
            except MoodleAuthorizationRequired:
                # If a cached replacement was rejected, treat that replacement
                # as the rejected credential. Passing the original token here
                # would make recovery incorrectly reuse the same bad replacement.
                rejected_token = effective.webservice_token if effective is not None else supplied
                _emit(
                    self._telemetry,
                    "moodle_token_rejected",
                    {
                        "term": term,
                        "operation": name,
                        "trigger": "confirmed_invalid_token",
                        "retry_limit": 1,
                    },
                )
                replacement = self._recovery.refresh(rejected_token, term=term, operation=name)
                self._remember(supplied, replacement)
                if rejected_token != supplied:
                    self._remember(rejected_token, replacement)
                self._apply(bound, replacement)
                try:
                    result = method(*bound.args, **bound.kwargs)
                except MoodleAuthorizationRequired:
                    _emit(
                        self._telemetry,
                        "moodle_token_refresh_retry_failed",
                        {
                            "term": term,
                            "operation": name,
                            "reason": "replacement_token_rejected",
                        },
                    )
                    raise
                _emit(
                    self._telemetry,
                    "moodle_token_refresh_retry_succeeded",
                    {"term": term, "operation": name, "retry_count": 1},
                )
                return result

        return call

    def _replacement_for(self, token: str) -> MoodleTokens | None:
        key = sha256(token.encode()).digest()
        with self._lock:
            return self._replacements.get(key)

    def _remember(self, rejected_token: str, replacement: MoodleTokens) -> None:
        with self._lock:
            self._replacements[sha256(rejected_token.encode()).digest()] = replacement

    @staticmethod
    def _apply(bound: Any, credentials: MoodleTokens) -> None:
        bound.arguments["webservice_token"] = credentials.webservice_token
        if "private_token" in bound.arguments:
            bound.arguments["private_token"] = credentials.private_token
