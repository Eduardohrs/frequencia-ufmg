"""Safely verify Moodle mobile download support for the current semester."""

from datetime import UTC, datetime
from typing import Protocol

from moodle_structured_dates import MoodleMobileAuthorization
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession


class _Sessions(Protocol):
    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...

    def delete(self, user_id: str) -> None: ...


class _Client(Protocol):
    def authorize_mobile_download(self, token: str, *, term: str) -> MoodleMobileAuthorization: ...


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

    def delete(self, user_id: str) -> None: ...


class MoodleMobileCapabilityService:
    def __init__(self, sessions: _Sessions, client: _Client, tokens: _Tokens) -> None:
        self._sessions = sessions
        self._client = client
        self._tokens = tokens

    def probe(self, user_id: str, *, now: int) -> dict[str, object]:
        current = datetime.fromtimestamp(now, UTC)
        term = f"{current.year}-{'1' if current.month <= 6 else '2'}"
        try:
            saved = self._tokens.load(user_id, now=now)
        except MoodleAuthorizationRequired:
            saved = None
        if saved is not None and saved.term == term:
            return {
                "term": term,
                "direct_download_supported": True,
                "download_files": True,
                "private_file_access": True,
                "webservice_token_issued": False,
                "credential_first_seen_at": saved.first_seen_at,
                "credential_age_seconds": max(0, now - saved.first_seen_at),
                "credential_expiry_known": saved.expires_at is not None,
                "credential_expires_at": saved.expires_at,
            }
        # Moodle download credentials remain useful after the separate UFMG
        # session expires. Only ask UFMG to mint new Moodle credentials when
        # there is no valid current-term Moodle token set to reuse.
        session = self._sessions.load(user_id, now=now)
        if session is None:
            raise UFMGReauthenticationRequired("UFMG reauthentication required")
        try:
            authorization = self._client.authorize_mobile_download(session.token, term=term)
        except UFMGReauthenticationRequired:
            self._sessions.delete(user_id)
            raise
        if authorization.direct_download_supported and authorization.private_token is not None:
            metadata = self._tokens.save(
                user_id,
                webservice_token=authorization.webservice_token,
                private_token=authorization.private_token,
                term=term,
                now=now,
            )
        else:
            self._tokens.delete(user_id)
        result: dict[str, object] = authorization.safe_capabilities() | {"term": term}
        if authorization.direct_download_supported and authorization.private_token is not None:
            first_seen_at = getattr(metadata, "first_seen_at", now)
            expires_at = getattr(metadata, "expires_at", None)
            result.update(
                {
                    "credential_first_seen_at": first_seen_at,
                    "credential_age_seconds": max(0, now - first_seen_at),
                    "credential_expiry_known": expires_at is not None,
                    "credential_expires_at": expires_at,
                }
            )
        return result
