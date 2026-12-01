"""Persist the student's Moodle direct-message inbox as a best-effort snapshot.

One read of ``core_message_get_conversations`` per sync is stored as one
bounded JSON string in ``users/{uid}/moodleInbox/current``: each conversation
with its name, unread count and latest message as plain text, newest first.
Messages are personal: they live only in the owner's document and never in
telemetry, which carries counts only.  Nothing is marked as read in Moodle.
A failed read or write keeps the previous document.
"""

import json
import re
from collections.abc import Mapping
from datetime import UTC, datetime
from hashlib import sha256
from typing import Any, Protocol, cast

from moodle_structured_dates import MAX_INBOX_CONVERSATIONS, conversation_order
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens
from sync_timing import Telemetry, _emit

MAX_CONVERSATIONS_JSON_BYTES = 200_000
_TERM = re.compile(r"20[2-9][0-9]-[12]")
_CONVERSATION_KEYS = frozenset(
    {
        "conversation_id",
        "type",
        "name",
        "unread_count",
        "favourite",
        "muted",
        "last_message",
        "url",
    }
)
_MESSAGE_KEYS = frozenset({"message_id", "text", "time", "from_me"})
_JSON_PREFIX = '{"conversations":['
_JSON_SUFFIX = "]}"

Conversation = dict[str, object]


class InvalidInboxSnapshot(Exception):
    """An inbox snapshot would violate the stored contract."""


class _Firestore(Protocol):
    def patch_user_document(
        self,
        *segments: str,
        fields: Mapping[str, Any],
        update_mask: tuple[str, ...] | None = None,
    ) -> dict[str, Any]: ...


class _Client(Protocol):
    def fetch_message_conversations(
        self, *, webservice_token: str, term: str
    ) -> list[dict[str, object]]: ...


class _Tokens(Protocol):
    def load(self, user_id: str, *, now: int) -> MoodleTokens | None: ...


class MoodleInboxSnapshotRepository:
    """Write ``users/{uid}/moodleInbox/current`` for the verified user."""

    def __init__(self, firestore: _Firestore) -> None:
        self._firestore = firestore

    def save(self, term: str, conversations: list[Conversation], *, captured_at: int) -> None:
        self._firestore.patch_user_document(
            "moodleInbox",
            "current",
            fields=build_fields(term, conversations, captured_at=captured_at),
        )


def build_fields(
    term: str, conversations: list[Conversation], *, captured_at: int
) -> dict[str, Any]:
    """Return the typed Firestore fields of one inbox snapshot."""

    if not isinstance(term, str) or _TERM.fullmatch(term) is None:
        raise InvalidInboxSnapshot("invalid inbox snapshot term")
    encoded = encode_conversations(conversations)
    return {
        "schemaVersion": {"integerValue": "1"},
        "term": {"stringValue": term},
        "conversationsJson": {"stringValue": encoded},
        "conversationsHash": {"stringValue": sha256(encoded.encode()).hexdigest()},
        "conversationCount": {"integerValue": str(len(conversations))},
        "unreadCount": {"integerValue": str(unread_total(conversations))},
        "capturedAt": {
            "timestampValue": datetime.fromtimestamp(captured_at, UTC).strftime(
                "%Y-%m-%dT%H:%M:%SZ"
            )
        },
    }


def unread_total(conversations: list[Conversation]) -> int:
    return sum(cast(int, conversation["unread_count"]) for conversation in conversations)


def encode_conversations(conversations: list[Conversation]) -> str:
    """Encode validated, ordered conversations compactly with sorted keys."""

    if len(conversations) > MAX_INBOX_CONVERSATIONS:
        raise InvalidInboxSnapshot("inbox snapshot too many conversations")
    for conversation in conversations:
        last = conversation.get("last_message")
        unread = conversation.get("unread_count")
        if (
            set(conversation) != _CONVERSATION_KEYS
            or conversation["type"] not in {"individual", "group"}
            or type(unread) is not int
            or unread < 0
            or (last is not None and (not isinstance(last, dict) or set(last) != _MESSAGE_KEYS))
        ):
            raise InvalidInboxSnapshot("invalid inbox snapshot item")
    identifiers = [conversation["conversation_id"] for conversation in conversations]
    if len(set(identifiers)) != len(identifiers) or conversations != sorted(
        conversations, key=conversation_order
    ):
        raise InvalidInboxSnapshot("invalid inbox snapshot order")
    encoded = _encode(conversations)
    if len(encoded.encode()) > MAX_CONVERSATIONS_JSON_BYTES:
        raise InvalidInboxSnapshot("inbox snapshot too large")
    return encoded


def _encode(conversations: list[Conversation]) -> str:
    return json.dumps(
        {"conversations": conversations},
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )


def fit_conversations(conversations: list[Conversation]) -> tuple[list[Conversation], int]:
    """Keep the newest conversations that fit the stored size bound."""

    size = len((_JSON_PREFIX + _JSON_SUFFIX).encode())
    kept: list[Conversation] = []
    for conversation in conversations:
        item = len(
            json.dumps(
                conversation, ensure_ascii=False, sort_keys=True, separators=(",", ":")
            ).encode()
        ) + (1 if kept else 0)
        if size + item > MAX_CONVERSATIONS_JSON_BYTES:
            break
        size += item
        kept.append(conversation)
    return kept, len(conversations) - len(kept)


class _Repository(Protocol):
    def save(self, term: str, conversations: list[Conversation], *, captured_at: int) -> None: ...


class MoodleInboxSnapshotService:
    """Read the Moodle inbox once per sync and save it for the user."""

    def __init__(
        self,
        client: _Client,
        tokens: _Tokens,
        repository: _Repository,
        *,
        telemetry: Telemetry | None = None,
    ) -> None:
        self._client = client
        self._tokens = tokens
        self._repository = repository
        self._telemetry = telemetry

    def sync(
        self, user_id: str, *, now: int, content: dict[str, object] | None = None
    ) -> dict[str, int]:
        """Refresh the inbox; ``content`` is unused (the inbox is not per course)."""

        summary = {"updated": 0, "kept_previous": 0, "trimmed_conversations": 0}
        try:
            tokens = self._tokens.load(user_id, now=now)
        except MoodleAuthorizationRequired:
            tokens = None
        if tokens is None:
            self._skipped("moodle_token_unavailable")
            return summary
        try:
            conversations = self._client.fetch_message_conversations(
                webservice_token=tokens.webservice_token, term=tokens.term
            )
        except Exception as error:
            # The previous inbox stays; a rejected token was already retried
            # once by the renewing client.
            summary["kept_previous"] = 1
            self._skipped(_reason(error), term=tokens.term)
            return summary
        kept, trimmed = fit_conversations(conversations)
        summary["trimmed_conversations"] = trimmed
        try:
            self._repository.save(tokens.term, kept, captured_at=now)
        except Exception as error:
            summary["kept_previous"] = 1
            self._skipped(_reason(error), term=tokens.term)
            return summary
        summary["updated"] = 1
        _emit(
            self._telemetry,
            "moodle_inbox_snapshot_completed",
            {
                "term": tokens.term,
                "conversation_count": len(kept),
                "group_conversation_count": sum(item["type"] == "group" for item in kept),
                "unread_total": unread_total(kept),
                "unread_conversation_count": sum(
                    cast(int, item["unread_count"]) > 0 for item in kept
                ),
                "empty_conversation_count": sum(item["last_message"] is None for item in kept),
                "json_bytes": len(_encode(kept).encode()),
                **summary,
                "consumer": "moodle_inbox_page",
            },
        )
        return summary

    def _skipped(self, reason: str, *, term: str | None = None) -> None:
        _emit(
            self._telemetry,
            "moodle_inbox_snapshot_skipped",
            {
                "reason": reason,
                **({"term": term} if term is not None else {}),
                "preserved_existing_data": True,
            },
        )


def _reason(error: Exception) -> str:
    reason = getattr(error, "reason", None)
    return reason if isinstance(reason, str) else type(error).__name__
