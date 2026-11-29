from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

import pytest

import moodle_token_renewal as renewal_module
from moodle_structured_dates import InvalidMoodleResponse, MoodleMobileAuthorization
from moodle_token_renewal import AutoRenewingMoodleClient, MoodleCredentialRecovery
from moodle_token_store import (
    MoodleAuthorizationRequired,
    MoodleTokenMetadata,
    MoodleTokens,
)
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession


def _tokens(webservice: str = "b" * 24, private: str = "a" * 24) -> MoodleTokens:
    return MoodleTokens(webservice, private, "2026-2", 100, None)


@dataclass
class _Sessions:
    value: UFMGSession | None
    deleted: list[str]

    def load(self, _user_id: str, *, now: int) -> UFMGSession | None:
        assert now >= 100
        return self.value

    def delete(self, user_id: str) -> None:
        self.deleted.append(user_id)
        self.value = None


class _Tokens:
    def __init__(self, value: MoodleTokens | None) -> None:
        self.value = value
        self.saved: list[dict[str, object]] = []
        self.load_error = False
        self.save_error = False

    def load(self, _user_id: str, *, now: int) -> MoodleTokens | None:
        assert now >= 100
        if self.load_error:
            raise MoodleAuthorizationRequired("Moodle authorization required")
        return self.value

    def save(
        self,
        _user_id: str,
        *,
        webservice_token: str,
        private_token: str,
        term: str,
        now: int,
    ) -> MoodleTokenMetadata:
        if self.save_error:
            raise RuntimeError("storage unavailable")
        self.saved.append(
            {
                "webservice_token": webservice_token,
                "private_token": private_token,
                "term": term,
                "now": now,
            }
        )
        self.value = MoodleTokens(webservice_token, private_token, term, now, None)
        return MoodleTokenMetadata(first_seen_at=now, expires_at=None)


class _Issuer:
    def __init__(self, result: MoodleMobileAuthorization | Exception) -> None:
        self.result = result
        self.calls: list[tuple[str, str]] = []

    def authorize_mobile_download(
        self, token: str, *, term: str
    ) -> MoodleMobileAuthorization:
        self.calls.append((token, term))
        if isinstance(self.result, Exception):
            raise self.result
        return self.result


def _authorization(
    webservice: str = "c" * 24, private: str | None = "d" * 24, supported: bool = True
) -> MoodleMobileAuthorization:
    return MoodleMobileAuthorization(
        webservice,
        private,
        supported,
        download_files=supported,
        private_file_access=private is not None,
    )


def _recovery(
    *,
    tokens: _Tokens | None = None,
    sessions: _Sessions | None = None,
    issuer: _Issuer | None = None,
    events: list[tuple[str, dict[str, object]]] | None = None,
    clock: Any = lambda: 500,
) -> MoodleCredentialRecovery:
    return MoodleCredentialRecovery(
        "user-1",
        sessions or _Sessions(UFMGSession("session-secret", 200, None), []),
        tokens or _Tokens(_tokens()),
        issuer or _Issuer(_authorization()),
        telemetry=(lambda event, fields: events.append((event, dict(fields))))
        if events is not None
        else None,
        clock=clock,
    )


def test_refresh_issues_and_persists_replacement_using_saved_ufmg_session() -> None:
    tokens = _Tokens(_tokens())
    sessions = _Sessions(UFMGSession("session-secret", 200, 900), [])
    issuer = _Issuer(_authorization())
    events: list[tuple[str, dict[str, object]]] = []
    recovery = _recovery(tokens=tokens, sessions=sessions, issuer=issuer, events=events)

    refreshed = recovery.refresh("b" * 24, term="2026-2", operation="fetch")

    assert refreshed == MoodleTokens("c" * 24, "d" * 24, "2026-2", 500, None)
    assert issuer.calls == [("session-secret", "2026-2")]
    assert tokens.saved == [
        {
            "webservice_token": "c" * 24,
            "private_token": "d" * 24,
            "term": "2026-2",
            "now": 500,
        }
    ]
    assert [event for event, _ in events] == [
        "moodle_token_refresh_started",
        "moodle_token_refresh_succeeded",
    ]
    assert events[-1][1]["old_credential_age_seconds"] == 400
    assert events[-1][1]["ufmg_session_age_seconds"] == 300
    assert events[-1][1]["ufmg_session_expiry_known"] is True
    assert events[-1][1]["ufmg_session_expires_at"] == 900
    assert events[-1][1]["new_credential_expiry_known"] is False
    assert "session-secret" not in repr(events)
    assert "c" * 24 not in repr(events)


def test_refresh_reuses_token_replaced_by_another_concurrent_call() -> None:
    tokens = _Tokens(MoodleTokens("c" * 24, "d" * 24, "2026-2", 450, 800))
    issuer = _Issuer(_authorization("e" * 24))
    events: list[tuple[str, dict[str, object]]] = []

    refreshed = _recovery(tokens=tokens, issuer=issuer, events=events).refresh(
        "b" * 24, term="2026-2", operation="fetch"
    )

    assert refreshed.webservice_token == "c" * 24
    assert issuer.calls == []
    assert tokens.saved == []
    assert events[0][0] == "moodle_token_refresh_reused"
    assert events[0][1]["credential_expiry_known"] is True
    assert events[0][1]["credential_expires_at"] == 800


def test_refresh_fails_without_ufmg_session_and_reports_session_age_as_unknown() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    issuer = _Issuer(_authorization())
    recovery = _recovery(sessions=_Sessions(None, []), issuer=issuer, events=events)

    with pytest.raises(UFMGReauthenticationRequired):
        recovery.refresh("b" * 24, term="2026-2", operation="fetch")

    assert issuer.calls == []
    assert events[-1][0] == "moodle_token_refresh_failed"
    assert events[-1][1]["ufmg_session_age_seconds"] is None
    assert events[-1][1]["reason"] == "UFMGReauthenticationRequired"


def test_refresh_propagates_ufmg_reauthentication_failure_without_deleting_credentials() -> None:
    tokens = _Tokens(_tokens())
    sessions = _Sessions(UFMGSession("session-secret", 200, None), [])
    issuer = _Issuer(UFMGReauthenticationRequired("expired"))
    events: list[tuple[str, dict[str, object]]] = []

    with pytest.raises(UFMGReauthenticationRequired):
        _recovery(tokens=tokens, sessions=sessions, issuer=issuer, events=events).refresh(
            "b" * 24, term="2026-2", operation="fetch"
        )

    assert tokens.value == _tokens()
    assert tokens.saved == []
    assert sessions.deleted == ["user-1"]
    assert events[-1][1]["ufmg_session_age_seconds"] == 300


@pytest.mark.parametrize(
    "authorization",
    [
        _authorization("b" * 24),
        _authorization(private=None),
        _authorization(supported=False),
    ],
)
def test_refresh_rejects_same_or_incomplete_replacement(
    authorization: MoodleMobileAuthorization,
) -> None:
    tokens = _Tokens(_tokens())
    events: list[tuple[str, dict[str, object]]] = []

    with pytest.raises(MoodleAuthorizationRequired):
        _recovery(
            tokens=tokens,
            issuer=_Issuer(authorization),
            events=events,
        ).refresh("b" * 24, term="2026-2", operation="fetch")

    assert tokens.saved == []
    assert events[-1][0] == "moodle_token_refresh_failed"


def test_refresh_handles_unreadable_stored_token_and_storage_failure() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    unreadable = _Tokens(_tokens())
    unreadable.load_error = True
    refreshed = _recovery(
        tokens=unreadable, issuer=_Issuer(_authorization()), events=events
    ).refresh("b" * 24, term="2026-2", operation="fetch")
    assert refreshed.webservice_token == "c" * 24
    assert events[-1][1]["old_credential_age_seconds"] is None

    broken_storage = _Tokens(_tokens())
    broken_storage.save_error = True
    with pytest.raises(RuntimeError, match="storage unavailable"):
        _recovery(
            tokens=broken_storage,
            issuer=_Issuer(_authorization()),
            events=events,
        ).refresh("b" * 24, term="2026-2", operation="fetch")
    assert broken_storage.value == _tokens()
    assert events[-1][0] == "moodle_token_refresh_failed"


class _ReadClient:
    def __init__(self, *, fail_retry: bool = False) -> None:
        self.fail_retry = fail_retry
        self.failure: Exception | None = None
        self.rejected_tokens = {"b" * 24}
        self.calls: list[tuple[str, str]] = []

    def read(
        self,
        *,
        webservice_token: str,
        private_token: str,
        term: str,
    ) -> str:
        self.calls.append((webservice_token, private_token))
        if self.failure is not None:
            raise self.failure
        if webservice_token in self.rejected_tokens or self.fail_retry:
            raise MoodleAuthorizationRequired("invalid token")
        return term

    def token_only(self, *, webservice_token: str) -> str:
        return webservice_token

    def token_without_term(self, *, webservice_token: str, other: str) -> str:
        return webservice_token + other

    def read_without_private(self, *, webservice_token: str, term: str) -> str:
        if webservice_token == "b" * 24:
            raise MoodleAuthorizationRequired("invalid token")
        return term

    def opaque_signature(self, *, webservice_token: str, term: str) -> str:
        return webservice_token + term


def test_auto_renewing_client_retries_once_with_both_replacement_tokens() -> None:
    client = _ReadClient()
    events: list[tuple[str, dict[str, object]]] = []
    proxy = AutoRenewingMoodleClient(
        client,
        _recovery(events=events),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )

    assert proxy.read(
        webservice_token="b" * 24,
        private_token="a" * 24,
        term="2026-2",
    ) == "2026-2"
    assert client.calls == [("b" * 24, "a" * 24), ("c" * 24, "d" * 24)]
    assert events[-1] == (
        "moodle_token_refresh_retry_succeeded",
        {"term": "2026-2", "operation": "read", "retry_count": 1},
    )
    assert "b" * 24 not in repr(events)
    assert "c" * 24 not in repr(events)


def test_auto_renewing_client_renews_again_if_cached_replacement_is_rejected() -> None:
    client = _ReadClient()
    tokens = _Tokens(_tokens())
    issuer = _Issuer(_authorization("c" * 24))
    proxy = AutoRenewingMoodleClient(
        client,
        _recovery(tokens=tokens, issuer=issuer),
    )

    # First request replaces b with c. Later, Moodle rejects c too; the next
    # call must treat c (not the original b) as rejected and issue a new token.
    assert proxy.read(
        webservice_token="b" * 24,
        private_token="a" * 24,
        term="2026-2",
    ) == "2026-2"
    client.rejected_tokens.add("c" * 24)
    issuer.result = _authorization("e" * 24, private="f" * 24)

    assert proxy.read(
        webservice_token="b" * 24,
        private_token="a" * 24,
        term="2026-2",
    ) == "2026-2"

    assert client.calls == [
        ("b" * 24, "a" * 24),
        ("c" * 24, "d" * 24),
        ("c" * 24, "d" * 24),
        ("e" * 24, "f" * 24),
    ]
    assert [token for token, _ in issuer.calls] == ["session-secret", "session-secret"]


def test_auto_renewing_client_stops_after_one_rejected_retry() -> None:
    client = _ReadClient(fail_retry=True)
    events: list[tuple[str, dict[str, object]]] = []
    proxy = AutoRenewingMoodleClient(
        client,
        _recovery(events=events),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )

    with pytest.raises(MoodleAuthorizationRequired):
        proxy.read(
            webservice_token="b" * 24,
            private_token="a" * 24,
            term="2026-2",
        )

    assert len(client.calls) == 2
    assert events[-1][0] == "moodle_token_refresh_retry_failed"


def test_auto_renewing_client_does_not_refresh_for_permission_or_shape_errors() -> None:
    client = _ReadClient()
    client.failure = InvalidMoodleResponse("accessdenied")
    issuer = _Issuer(_authorization())
    proxy = AutoRenewingMoodleClient(client, _recovery(issuer=issuer))

    with pytest.raises(InvalidMoodleResponse):
        proxy.read(
            webservice_token="b" * 24,
            private_token="a" * 24,
            term="2026-2",
        )

    assert issuer.calls == []
    assert len(client.calls) == 1


def test_auto_renewing_client_skips_methods_without_recovery_context_and_reuses_cache() -> None:
    client = _ReadClient()
    proxy = AutoRenewingMoodleClient(client, _recovery())

    assert proxy.token_only(webservice_token="b" * 24) == "b" * 24
    assert proxy.token_without_term(webservice_token="b" * 24, other="x") == "b" * 24 + "x"
    assert proxy.read(
        webservice_token="b" * 24,
        private_token="a" * 24,
        term="2026-2",
    ) == "2026-2"
    assert proxy.read(
        webservice_token="b" * 24,
        private_token="a" * 24,
        term="2026-2",
    ) == "2026-2"
    assert len(client.calls) == 3


def test_auto_renewing_client_handles_methods_without_private_token() -> None:
    client = _ReadClient()
    proxy = AutoRenewingMoodleClient(client, _recovery())

    assert proxy.read_without_private(webservice_token="b" * 24, term="2026-2") == "2026-2"


def test_auto_renewing_client_skips_uninspectable_methods(monkeypatch: pytest.MonkeyPatch) -> None:
    client = _ReadClient()
    original_signature = renewal_module.signature

    def signature(method: Callable[..., Any]) -> Any:
        if getattr(method, "__name__", "") == "opaque_signature":
            raise ValueError("no signature")
        return original_signature(method)

    monkeypatch.setattr(renewal_module, "signature", signature)
    proxy = AutoRenewingMoodleClient(client, _recovery())

    assert proxy.opaque_signature(webservice_token="t" * 24, term="2026-2") == "t" * 24 + "2026-2"
