from copy import deepcopy
from types import SimpleNamespace
from typing import Any
from urllib.error import HTTPError, URLError

import pytest

from academic_sync_job import AcademicSyncJob
from credential_lifetime import (
    MOODLE_TOKEN,
    UFMG_SESSION,
    CredentialLifetimeRecorder,
    LifetimeTrackingUFMGSessionStore,
    lifetime_recorder,
    record_ufmg_session_success,
)
from firestore_rest import FirestoreNotFound, FirestoreUnavailable
from moodle_token_renewal import MoodleCredentialRecovery
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens
from ufmg_course_import import UFMGEnrollmentClient, UFMGEnrollmentUnavailable
from ufmg_session_service import UFMGSessionService, UFMGSessionVerifier
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession

SECRET = "private-ltpa-token-value"


class Store:
    """In-memory user-scoped Firestore double that records every write."""

    def __init__(self) -> None:
        self.docs: dict[tuple[str, ...], dict[str, Any]] = {}
        self.writes: list[tuple[tuple[str, ...], dict[str, Any], bool]] = []
        self.fail_reads: Exception | None = None
        self.fail_writes: Exception | None = None

    def get_user_document(self, *segments: str) -> dict[str, Any]:
        if self.fail_reads is not None:
            raise self.fail_reads
        if segments not in self.docs:
            raise FirestoreNotFound()
        return {"fields": deepcopy(self.docs[segments])}

    def patch_user_document(self, *segments: str, fields: Any, create_only: bool = False, **_: Any):
        if self.fail_writes is not None:
            raise self.fail_writes
        assert not (create_only and segments in self.docs)
        self.docs[segments] = deepcopy(dict(fields))
        self.writes.append((segments, deepcopy(dict(fields)), create_only))
        return {}

    def events(self) -> list[dict[str, Any]]:
        return [f for path, f, _ in self.writes if path[0] == "credentialLifetimeEvents"]


def recorder(store: Store, events: list | None = None) -> CredentialLifetimeRecorder:
    ids = iter(f"event{index:04d}" for index in range(100))
    return CredentialLifetimeRecorder(
        store,
        telemetry=(lambda event, fields: events.append((event, dict(fields))))
        if events is not None
        else None,
        id_factory=lambda: next(ids),
    )


def session(created_at: int = 1_000) -> UFMGSession:
    return UFMGSession(token=SECRET, created_at=created_at, expires_at=None)


def test_success_state_is_a_lower_bound_bound_to_one_credential():
    store = Store()
    lifetime = recorder(store)
    assert lifetime.last_success(UFMG_SESSION, first_seen_at=1_000) is None

    lifetime.record_success(UFMG_SESSION, first_seen_at=1_000, observed_at=4_600)

    assert store.docs[("credentialState", UFMG_SESSION)] == {
        "schemaVersion": {"integerValue": "1"},
        "firstSeenAt": {"integerValue": "1000"},
        "lastSuccessAt": {"integerValue": "4600"},
    }
    assert lifetime.last_success(UFMG_SESSION, first_seen_at=1_000) == 4_600
    # A reconnected session must not inherit its predecessor's evidence.
    assert lifetime.last_success(UFMG_SESSION, first_seen_at=2_000) is None


def test_event_documents_carry_ages_and_retention_but_never_secrets():
    store = Store()
    events: list = []
    lifetime = recorder(store, events)

    lifetime.record_event(
        UFMG_SESSION, "rejected", first_seen_at=1_000, observed_at=105_400, last_success_at=90_000
    )
    lifetime.record_event(MOODLE_TOKEN, "renewed", first_seen_at=None, observed_at=105_400)

    path, fields, create_only = store.writes[0]
    assert path == ("credentialLifetimeEvents", "event0000") and create_only
    assert fields == {
        "schemaVersion": {"integerValue": "1"},
        "credentialType": {"stringValue": "ufmg_session"},
        "event": {"stringValue": "rejected"},
        "firstSeenAt": {"integerValue": "1000"},
        "observedAt": {"integerValue": "105400"},
        "ageSeconds": {"integerValue": "104400"},
        "lastSuccessAt": {"integerValue": "90000"},
        "expiresAt": {"timestampValue": "1970-02-01T05:16:40Z"},
    }
    assert store.writes[1][1]["ageSeconds"] == {"nullValue": None}
    assert store.writes[1][1]["lastSuccessAt"] == {"nullValue": None}
    assert events == [
        (
            "credential_lifetime_recorded",
            {
                "credential_type": "ufmg_session",
                "event": "rejected",
                "age_seconds": 104_400,
                "last_success_age_seconds": 15_400,
            },
        ),
        (
            "credential_lifetime_recorded",
            {
                "credential_type": "moodle_token",
                "event": "renewed",
                "age_seconds": None,
                "last_success_age_seconds": None,
            },
        ),
    ]
    assert SECRET not in repr(store.writes)


def test_evidence_failures_are_reported_and_never_raised():
    store = Store()
    events: list = []
    lifetime = recorder(store, events)
    store.fail_reads = FirestoreUnavailable()
    store.fail_writes = FirestoreUnavailable()

    assert lifetime.last_success(UFMG_SESSION, first_seen_at=1) is None
    lifetime.record_success(UFMG_SESSION, first_seen_at=1, observed_at=2)
    lifetime.record_event(UFMG_SESSION, "rejected", first_seen_at=1, observed_at=2)

    assert [fields["operation"] for _, fields in events] == ["read", "success", "event"]
    assert {event for event, _ in events} == {"credential_lifetime_write_failed"}


def test_invalid_credential_types_and_events_are_rejected():
    lifetime = recorder(Store())
    with pytest.raises(ValueError):
        lifetime.record_success("password", first_seen_at=1, observed_at=2)
    with pytest.raises(ValueError):
        lifetime.record_event(UFMG_SESSION, "stolen", first_seen_at=1, observed_at=2)


class Sessions:
    def __init__(self, loaded: UFMGSession | None = None, error: Exception | None = None):
        self.loaded = loaded
        self.error = error
        self.deleted: list[str] = []

    def load(self, user_id: str, *, now: int) -> UFMGSession | None:
        if self.error is not None:
            raise self.error
        return self.loaded

    def delete(self, user_id: str) -> None:
        self.deleted.append(user_id)


def test_tracking_store_records_rejection_with_lower_and_upper_bounds():
    store = Store()
    lifetime = recorder(store)
    inner = Sessions(session(1_000))
    tracked = LifetimeTrackingUFMGSessionStore(inner, lifetime, clock=lambda: 105_490.7)

    loaded = tracked.load("user", now=50_000)
    assert loaded is not None
    record_ufmg_session_success(tracked, "user", loaded, now=50_000)
    record_ufmg_session_success(tracked, "user", loaded, now=60_000)  # once per request
    tracked.delete("user")
    tracked.delete("user")  # nothing loaded any more: not a second rejection

    assert inner.deleted == ["user", "user"]
    assert store.docs[("credentialState", UFMG_SESSION)]["lastSuccessAt"] == {
        "integerValue": "50000"
    }
    (rejection,) = store.events()
    assert rejection["ageSeconds"] == {"integerValue": "104490"}
    assert rejection["lastSuccessAt"] == {"integerValue": "50000"}
    assert lifetime_recorder(tracked) is lifetime
    assert lifetime_recorder(inner) is None


def test_tracking_store_records_untrusted_saved_sessions_and_passes_missing_ones():
    store = Store()
    tracked = LifetimeTrackingUFMGSessionStore(
        Sessions(error=UFMGReauthenticationRequired()), recorder(store)
    )
    with pytest.raises(UFMGReauthenticationRequired):
        tracked.load("user", now=7)
    (event,) = store.events()
    assert event["firstSeenAt"] == {"nullValue": None}

    assert LifetimeTrackingUFMGSessionStore(Sessions(), recorder(store)).load("u", now=1) is None
    # Plain stores silently ignore success evidence.
    record_ufmg_session_success(Sessions(), "user", session(), now=1)


class Probe:
    def __init__(self, error: Exception | None = None) -> None:
        self.error = error
        self.tokens: list[str] = []

    def probe(self, token: str) -> None:
        self.tokens.append(token)
        if self.error is not None:
            raise self.error


class Authenticator:
    def login(self, username: str, password: str) -> Any:
        return SimpleNamespace(token=SECRET, expires_at=None)


class SavingSessions(Sessions):
    def save(self, user_id: str, token: str, *, now: int, upstream_expires_at=None):
        return SimpleNamespace(created_at=now, expires_at=upstream_expires_at)


def test_status_verifies_upstream_and_reports_rejection_in_the_legacy_shape():
    store = Store()
    sessions = SavingSessions(session(1_000))
    probe = Probe(UFMGReauthenticationRequired())
    service = UFMGSessionService(
        Authenticator(), sessions, UFMGSessionVerifier(probe, recorder(store))
    )

    assert service.status("user", now=105_490) == {
        "connected": False,
        "reauthentication_required": True,
    }
    assert service.last_verification == "rejected"
    assert sessions.deleted == ["user"]
    assert probe.tokens == [SECRET]
    (event,) = store.events()
    assert event["ageSeconds"] == {"integerValue": "104490"}


def test_status_skips_probe_after_recent_success_and_keeps_unknown_as_connected():
    store = Store()
    sessions = SavingSessions(session(1_000))
    probe = Probe()
    verifier = UFMGSessionVerifier(probe, recorder(store), freshness_seconds=600)
    service = UFMGSessionService(Authenticator(), sessions, verifier)

    connected = service.status("user", now=5_000)
    assert connected["connected"] is True and service.last_verification == "verified"
    assert set(connected) == {
        "connected",
        "created_at",
        "expires_at",
        "age_seconds",
        "upstream_expiry_known",
        "reauthentication_required",
    }
    assert service.status("user", now=5_300)["connected"] is True
    assert service.last_verification == "recent"
    assert probe.tokens == [SECRET]

    probe.error = UFMGEnrollmentUnavailable("timeout")
    assert service.status("user", now=9_000)["connected"] is True
    assert service.last_verification == "unverified"
    assert sessions.deleted == []

    service.connect("user", "student", "password", now=20_000)
    assert store.docs[("credentialState", UFMG_SESSION)]["firstSeenAt"] == {
        "integerValue": "20000"
    }


class _ProbeResponse:
    def __init__(self, url: str) -> None:
        self._url = url
        self.status = 200

    def __enter__(self) -> "_ProbeResponse":
        return self

    def __exit__(self, *_: object) -> None:
        return None

    def geturl(self) -> str:
        return self._url

    def read(self, *_: object) -> bytes:  # pragma: no cover - must never be called
        raise AssertionError("probe must not read the enrollment body")


@pytest.mark.parametrize(
    ("opened", "expected", "outcome"),
    [
        (
            _ProbeResponse("https://sistemas.ufmg.br/siga-ws/seam/resource/rest/WsMatriculas"),
            None,
            "succeeded",
        ),
        (
            _ProbeResponse("https://sistemas.ufmg.br/idp/Authn/UserPassword"),
            UFMGReauthenticationRequired,
            "reauthentication_required",
        ),
        (
            HTTPError("https://sistemas.ufmg.br/redacted", 503, "private", {}, None),  # type: ignore[arg-type]
            UFMGEnrollmentUnavailable,
            "upstream_error",
        ),
        (URLError("private network detail"), UFMGEnrollmentUnavailable, "network_error"),
    ],
)
def test_probe_classifies_the_ltpa_without_reading_or_leaking_it(opened, expected, outcome):
    events: list = []
    requests: list = []

    def open_response(request: Any, *, timeout: float) -> Any:
        requests.append(request)
        if isinstance(opened, Exception):
            raise opened
        return opened

    client = UFMGEnrollmentClient(
        open_response=open_response, telemetry=lambda e, f: events.append((e, dict(f)))
    )
    if expected is None:
        client.probe(SECRET)
    else:
        with pytest.raises(expected):
            client.probe(SECRET)

    assert requests[0].get_header("Cookie") == f"LtpaToken2={SECRET}"
    ((event, fields),) = events
    assert event == "siga_session_probe_completed" and fields["outcome"] == outcome
    assert SECRET not in repr(events)


class Tokens:
    def __init__(self, current: MoodleTokens | None) -> None:
        self.current = current

    def load(self, user_id: str, *, now: int) -> MoodleTokens | None:
        if self.current is None:
            raise MoodleAuthorizationRequired("missing")
        return self.current

    def save(self, user_id: str, **_: Any) -> Any:
        return SimpleNamespace(first_seen_at=_["now"], expires_at=None)


class Issuer:
    def __init__(self, error: Exception | None = None) -> None:
        self.error = error

    def authorize_mobile_download(self, token: str, *, term: str) -> Any:
        if self.error is not None:
            raise self.error
        return SimpleNamespace(
            direct_download_supported=True,
            private_token="new-private",
            webservice_token="new-webservice",
        )


def test_moodle_renewal_records_rejection_renewal_and_saml_success():
    store = Store()
    lifetime = recorder(store)
    old = MoodleTokens(
        webservice_token="old-webservice",
        private_token="old-private",
        term="2026-2",
        first_seen_at=100,
        expires_at=None,
    )
    recovery = MoodleCredentialRecovery(
        "user",
        Sessions(session(500)),
        Tokens(old),
        Issuer(),
        clock=lambda: 3_700,
        lifetime=lifetime,
    )

    recovery.refresh("old-webservice", term="2026-2", operation="contents")

    assert [e["event"]["stringValue"] for e in store.events()] == ["rejected", "renewed"]
    assert store.events()[0]["ageSeconds"] == {"integerValue": "3600"}
    assert store.docs[("credentialState", UFMG_SESSION)]["lastSuccessAt"] == {
        "integerValue": "3700"
    }
    assert "webservice" not in repr(store.writes)


def test_moodle_renewal_failure_is_recorded_without_a_known_first_seen():
    store = Store()
    recovery = MoodleCredentialRecovery(
        "user",
        Sessions(session(500)),
        Tokens(None),
        Issuer(MoodleAuthorizationRequired("refused")),
        clock=lambda: 3_700,
        lifetime=recorder(store),
    )
    with pytest.raises(MoodleAuthorizationRequired):
        recovery.refresh("old-webservice", term="2026-2", operation="contents")
    assert [e["event"]["stringValue"] for e in store.events()] == ["rejected", "renewal_failed"]
    assert store.events()[1]["firstSeenAt"] == {"nullValue": None}


def test_job_status_adds_a_typed_reauthentication_error():
    from test_academic_sync_job import Store as JobStore

    job = AcademicSyncJob(JobStore(), now=lambda: 1000)
    job.start("operation-123", lambda: None)
    job.fail("operation-123", "MoodleUnavailable")
    assert "error" not in job.read()
    job.start("operation-456", lambda: None)
    job.fail("operation-456", "UFMGReauthenticationRequired")
    state = job.read()
    assert state["failure_code"] == "UFMGReauthenticationRequired"
    assert state["error"] == "ufmg_reauthentication_required"


def test_worker_answers_reauthentication_with_a_typed_401(monkeypatch):
    from test_academic_sync_job import Store as JobStore
    from test_main import FakeContext, FakeRequest

    import main as function

    monkeypatch.setattr(
        function,
        "_job_cipher",
        lambda: SimpleNamespace(open=lambda *a, **k: ("user", "operation-123", "token")),
    )
    monkeypatch.setattr(function, "_firestore", lambda *_: JobStore())
    failures: list = []

    class Job:
        def __init__(self, deliver_fails: bool) -> None:
            self.deliver_fails = deliver_fails

        def claim(self, operation: str) -> bool:
            return True

        def read(self) -> dict:
            return {}

        def fail(self, operation: str, reason: str) -> None:
            failures.append(reason)
            if self.deliver_fails:
                raise FirestoreUnavailable()

    def expired(*_args: Any, **_kwargs: Any) -> Any:
        return SimpleNamespace(sync=lambda *a, **k: (_ for _ in ()).throw(
            UFMGReauthenticationRequired("UFMG reauthentication required")
        ))

    monkeypatch.setattr(function, "_unified_academic_sync_service", expired)
    for deliver_fails in (False, True):
        monkeypatch.setattr(function, "_sync_job", lambda *a, d=deliver_fails: Job(d))
        context = FakeContext(FakeRequest("POST", "/internal/academic-sync"))
        response = function.main(context)
        assert response["status"] == 401
        assert response["body"] == {"completed": False, "error": "ufmg_reauthentication_required"}
        assert "academic_sync_worker_reauthentication_required" in str(context.logs)
        assert "academic_sync_worker_failed" not in str(context.errors)
        assert ("academic_sync_worker_state_delivery_failed" in str(context.errors)) is (
            deliver_fails
        )
    assert failures == ["UFMGReauthenticationRequired"] * 2


def test_session_route_logs_verification_and_builds_a_verifier(monkeypatch):
    import main as function

    monkeypatch.setattr(function, "_ufmg_session_store", lambda _headers: Sessions())
    monkeypatch.setattr(function, "_firestore", lambda *_: Store())
    service = function._ufmg_session_service({}, "user")
    assert isinstance(service._verifier, UFMGSessionVerifier)
    assert function._ufmg_session_service({})._verifier is None

    def broken(*_: Any) -> Any:
        raise ValueError("no Firebase configuration")

    monkeypatch.setattr(function, "_firestore", broken)
    assert function._ufmg_session_service({}, "user")._verifier is None
    plain = Sessions()
    assert function._tracked_sessions({}, "user", plain) is plain
