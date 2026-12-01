"""Credential-minimizing orchestration for the UFMG session lifecycle."""

from typing import Any, Literal, Protocol

from credential_lifetime import UFMG_SESSION, CredentialLifetimeRecorder
from ufmg_auth import UFMGAuthenticationResult
from ufmg_course_import import UFMGEnrollmentUnavailable
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession

# A session that SIGA accepted this recently is reported as connected without
# another upstream round trip; the app polls this route on several screens.
VERIFICATION_FRESHNESS_SECONDS = 10 * 60

Verification = Literal["recent", "verified", "rejected", "unverified"]


class _Authenticator(Protocol):
    def login(self, username: str, password: str) -> UFMGAuthenticationResult: ...


class _SessionStore(Protocol):
    def save(
        self,
        user_id: str,
        token: str,
        *,
        now: int,
        upstream_expires_at: int | None = None,
    ) -> Any: ...

    def delete(self, user_id: str) -> None: ...

    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...


class _Probe(Protocol):
    def probe(self, token: str) -> None: ...


class UFMGSessionVerifier:
    """Check a saved LTPA against SIGA, cheaply and at most every few minutes."""

    def __init__(
        self,
        probe: _Probe,
        lifetime: CredentialLifetimeRecorder,
        *,
        freshness_seconds: int = VERIFICATION_FRESHNESS_SECONDS,
    ) -> None:
        self._probe = probe
        self._lifetime = lifetime
        self._freshness_seconds = freshness_seconds

    def verify(self, session: UFMGSession, *, now: int) -> Verification:
        last_success = self._lifetime.last_success(UFMG_SESSION, first_seen_at=session.created_at)
        if last_success is not None and 0 <= now - last_success < self._freshness_seconds:
            return "recent"
        try:
            self._probe.probe(session.token)
        except UFMGReauthenticationRequired:
            self._lifetime.record_event(
                UFMG_SESSION,
                "rejected",
                first_seen_at=session.created_at,
                observed_at=now,
                last_success_at=last_success,
            )
            return "rejected"
        except UFMGEnrollmentUnavailable:
            # UFMG unreachable is not proof of expiry; keep the saved session.
            return "unverified"
        self.record_success(session.created_at, now=now)
        return "verified"

    def record_success(self, first_seen_at: int, *, now: int) -> None:
        self._lifetime.record_success(UFMG_SESSION, first_seen_at=first_seen_at, observed_at=now)


class UFMGSessionService:
    """Exchange ephemeral credentials and expose only non-secret state."""

    def __init__(
        self,
        authenticator: _Authenticator,
        store: _SessionStore,
        verifier: UFMGSessionVerifier | None = None,
    ) -> None:
        self._authenticator = authenticator
        self._store = store
        self._verifier = verifier
        self.last_verification: Verification | None = None

    def connect(
        self,
        user_id: str,
        username: str,
        password: str,
        *,
        now: int,
    ) -> dict[str, object]:
        authenticated = self._authenticator.login(username, password)
        metadata = self._store.save(
            user_id,
            authenticated.token,
            now=now,
            upstream_expires_at=authenticated.expires_at,
        )
        if self._verifier is not None:
            self._verifier.record_success(metadata.created_at, now=now)
        return {
            "connected": True,
            "created_at": metadata.created_at,
            "expires_at": metadata.expires_at,
            "age_seconds": 0,
            "upstream_expiry_known": metadata.expires_at is not None,
            "reauthentication_required": False,
        }

    def status(self, user_id: str, *, now: int) -> dict[str, object]:
        try:
            session = self._store.load(user_id, now=now)
        except UFMGReauthenticationRequired:
            return {"connected": False, "reauthentication_required": True}
        if session is None:
            return {"connected": False, "reauthentication_required": False}
        if self._verifier is not None:
            self.last_verification = self._verifier.verify(session, now=now)
            if self.last_verification == "rejected":
                # Response keys stay identical for installed clients, which
                # validate this shape exactly.
                self._store.delete(user_id)
                return {"connected": False, "reauthentication_required": True}
        return {
            "connected": True,
            "created_at": session.created_at,
            "expires_at": session.expires_at,
            "age_seconds": max(0, now - session.created_at),
            "upstream_expiry_known": session.expires_at is not None,
            "reauthentication_required": False,
        }

    def disconnect(self, user_id: str) -> dict[str, bool]:
        self._store.delete(user_id)
        return {"connected": False}
