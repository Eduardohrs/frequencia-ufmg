"""Durable, secret-free evidence about how long upstream credentials really last.

Appwrite keeps only a short window of execution logs, so lifetime telemetry
alone cannot answer "how long does a UFMG session or Moodle token survive?".
This module writes small documents below the verified user's own Firestore
path:

* ``users/{uid}/credentialState/{credential}`` keeps ``firstSeenAt`` and the
  latest confirmed upstream success (a lower bound on the lifetime);
* ``users/{uid}/credentialLifetimeEvents/{id}`` records each rejection or
  renewal with its observed age (an upper bound), expiring through
  ``expiresAt`` like the operational logs.

No token, cookie or other credential material is ever written. Every write
is best effort: evidence collection must never fail the request it observes.
"""

from collections.abc import Callable, Mapping
from datetime import UTC, datetime, timedelta
from time import time
from typing import Any, Final, Protocol
from uuid import uuid4

from firestore_rest import FirestoreNotFound
from sync_timing import Telemetry, _emit
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession

UFMG_SESSION: Final = "ufmg_session"
MOODLE_TOKEN: Final = "moodle_token"
CREDENTIAL_TYPES: Final = frozenset({UFMG_SESSION, MOODLE_TOKEN})
EVENTS: Final = frozenset({"rejected", "renewed", "renewal_failed"})
EVENT_RETENTION_DAYS: Final = 30
_STATE_COLLECTION: Final = "credentialState"
_EVENT_COLLECTION: Final = "credentialLifetimeEvents"


class _Store(Protocol):
    def get_user_document(self, *segments: str) -> dict[str, Any]: ...

    def patch_user_document(
        self,
        *segments: str,
        fields: Mapping[str, Any],
        update_mask: tuple[str, ...] | None = None,
        expected_update_time: str | None = None,
        create_only: bool = False,
    ) -> dict[str, Any]: ...


class CredentialLifetimeRecorder:
    """Persist first-seen, last-success and rejection evidence for one user."""

    def __init__(
        self,
        store: _Store,
        *,
        telemetry: Telemetry | None = None,
        id_factory: Callable[[], str] = lambda: uuid4().hex,
    ) -> None:
        self._store = store
        self._telemetry = telemetry
        self._id_factory = id_factory

    def last_success(self, credential: str, *, first_seen_at: int) -> int | None:
        """Return the last confirmed success for this exact credential, if known."""

        _validate_credential(credential)
        try:
            document = self._store.get_user_document(_STATE_COLLECTION, credential)
            fields = document["fields"]
            stored_first_seen = int(fields["firstSeenAt"]["integerValue"])
            last_success = int(fields["lastSuccessAt"]["integerValue"])
        except FirestoreNotFound:
            return None
        except Exception as error:
            self._failed("read", credential, error)
            return None
        # A reconnect creates a new credential; its predecessor's success is
        # not evidence about the new one.
        return last_success if stored_first_seen == first_seen_at else None

    def record_success(self, credential: str, *, first_seen_at: int, observed_at: int) -> None:
        """Remember that upstream accepted the credential at ``observed_at``."""

        _validate_credential(credential)
        try:
            self._store.patch_user_document(
                _STATE_COLLECTION,
                credential,
                fields={
                    "schemaVersion": {"integerValue": "1"},
                    "firstSeenAt": {"integerValue": str(first_seen_at)},
                    "lastSuccessAt": {"integerValue": str(max(observed_at, first_seen_at))},
                },
            )
        except Exception as error:
            self._failed("success", credential, error)

    def record_event(
        self,
        credential: str,
        event: str,
        *,
        first_seen_at: int | None,
        observed_at: int,
        last_success_at: int | None = None,
    ) -> None:
        """Append one rejection/renewal observation with its age, never a secret."""

        _validate_credential(credential)
        if event not in EVENTS:
            raise ValueError("invalid credential lifetime event")
        age_seconds = max(0, observed_at - first_seen_at) if first_seen_at is not None else None
        expires_at = datetime.fromtimestamp(observed_at, UTC) + timedelta(days=EVENT_RETENTION_DAYS)
        try:
            self._store.patch_user_document(
                _EVENT_COLLECTION,
                self._id_factory(),
                fields={
                    "schemaVersion": {"integerValue": "1"},
                    "credentialType": {"stringValue": credential},
                    "event": {"stringValue": event},
                    "firstSeenAt": _nullable_integer(first_seen_at),
                    "observedAt": {"integerValue": str(observed_at)},
                    "ageSeconds": _nullable_integer(age_seconds),
                    "lastSuccessAt": _nullable_integer(last_success_at),
                    "expiresAt": {"timestampValue": expires_at.strftime("%Y-%m-%dT%H:%M:%SZ")},
                },
                create_only=True,
            )
        except Exception as error:
            self._failed("event", credential, error)
            return
        _emit(
            self._telemetry,
            "credential_lifetime_recorded",
            {
                "credential_type": credential,
                "event": event,
                "age_seconds": age_seconds,
                "last_success_age_seconds": (
                    max(0, observed_at - last_success_at) if last_success_at is not None else None
                ),
            },
        )

    def _failed(self, operation: str, credential: str, error: Exception) -> None:
        _emit(
            self._telemetry,
            "credential_lifetime_write_failed",
            {
                "operation": operation,
                "credential_type": credential,
                "reason": type(error).__name__,
            },
        )


class _SessionStore(Protocol):
    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...

    def delete(self, user_id: str) -> None: ...


class LifetimeTrackingUFMGSessionStore:
    """Wrap a sync-path session store and record UFMG session lifetime evidence.

    On sync paths ``delete`` is only called after UFMG rejected the saved
    session, so it is recorded as a rejection. User-initiated disconnects use
    the unwrapped store and are never recorded as rejections.
    """

    def __init__(
        self,
        store: _SessionStore,
        lifetime: CredentialLifetimeRecorder,
        *,
        clock: Callable[[], float] = time,
    ) -> None:
        self._store = store
        self.lifetime = lifetime
        self._clock = clock
        self._loaded: dict[str, UFMGSession] = {}
        self._success_recorded: set[tuple[str, int]] = set()

    def load(self, user_id: str, *, now: int) -> UFMGSession | None:
        try:
            session = self._store.load(user_id, now=now)
        except UFMGReauthenticationRequired:
            # Saved material expired or could not be trusted; the store
            # already removed it. Its creation time is not readable.
            self.lifetime.record_event(
                UFMG_SESSION, "rejected", first_seen_at=None, observed_at=now
            )
            raise
        if session is not None:
            self._loaded[user_id] = session
        return session

    def delete(self, user_id: str) -> None:
        self._store.delete(user_id)
        session = self._loaded.pop(user_id, None)
        if session is None:
            return
        observed_at = int(self._clock())
        self.lifetime.record_event(
            UFMG_SESSION,
            "rejected",
            first_seen_at=session.created_at,
            observed_at=observed_at,
            last_success_at=self.lifetime.last_success(
                UFMG_SESSION, first_seen_at=session.created_at
            ),
        )

    def record_success(self, user_id: str, session: UFMGSession, *, now: int) -> None:
        """Persist one confirmed SIGA/SAML success per request and credential."""

        key = (user_id, session.created_at)
        if key in self._success_recorded:
            return
        self._success_recorded.add(key)
        self.lifetime.record_success(
            UFMG_SESSION, first_seen_at=session.created_at, observed_at=now
        )


def record_ufmg_session_success(
    store: object, user_id: str, session: UFMGSession, *, now: int
) -> None:
    """Record a confirmed upstream success when the store tracks lifetimes."""

    recorder = getattr(store, "record_success", None)
    if callable(recorder):
        recorder(user_id, session, now=now)


def lifetime_recorder(store: object) -> CredentialLifetimeRecorder | None:
    """Return the recorder attached to a lifetime-tracking session store."""

    lifetime = getattr(store, "lifetime", None)
    return lifetime if isinstance(lifetime, CredentialLifetimeRecorder) else None


def _validate_credential(credential: str) -> None:
    if credential not in CREDENTIAL_TYPES:
        raise ValueError("invalid credential type")


def _nullable_integer(value: int | None) -> dict[str, str | None]:
    return {"nullValue": None} if value is None else {"integerValue": str(value)}
