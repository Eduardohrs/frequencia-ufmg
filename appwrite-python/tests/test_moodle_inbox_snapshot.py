import json
from collections.abc import Mapping
from hashlib import sha256
from typing import Any

import pytest

from moodle_inbox_snapshot import (
    MAX_CONVERSATIONS_JSON_BYTES,
    InvalidInboxSnapshot,
    MoodleInboxSnapshotRepository,
    MoodleInboxSnapshotService,
    encode_conversations,
    fit_conversations,
)
from moodle_structured_dates import MAX_INBOX_CONVERSATIONS, InvalidMoodleResponse
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens

NOW = 1_790_000_000  # 2026-09-21T14:13:20Z
TOKENS = MoodleTokens(
    webservice_token="T" * 32,
    private_token="P" * 32,
    term="2026-2",
    first_seen_at=1,
    expires_at=None,
)


def _conversation(
    conversation_id: int,
    *,
    sent: int | None = None,
    unread: int = 0,
    kind: str = "individual",
    text: str = "Oi, tudo bem?",
    **extra: object,
) -> dict[str, object]:
    item: dict[str, object] = {
        "conversation_id": conversation_id,
        "type": kind,
        "name": "Professora Ana",
        "unread_count": unread,
        "favourite": False,
        "muted": False,
        "last_message": {
            "message_id": conversation_id + 1000,
            "text": text,
            "time": sent if sent is not None else 1_789_000_000 + conversation_id,
            "from_me": False,
        },
        "url": f"https://virtual.ufmg.br/20262/message/index.php?convid={conversation_id}",
    }
    item.update(extra)
    return item


class _Firestore:
    def __init__(self, *, fail: bool = False) -> None:
        self.fail = fail
        self.patches: list[tuple[tuple[str, ...], Mapping[str, Any]]] = []

    def patch_user_document(
        self,
        *segments: str,
        fields: Mapping[str, Any],
        update_mask: tuple[str, ...] | None = None,
    ) -> dict[str, Any]:
        assert update_mask is None
        if self.fail:
            raise PermissionError("rejected")
        self.patches.append((segments, fields))
        return {}


def test_repository_writes_the_whole_user_document() -> None:
    firestore = _Firestore()
    conversations = [
        _conversation(3, unread=2, kind="group"),
        _conversation(2, unread=1),
        _conversation(1, last_message=None),
    ]

    MoodleInboxSnapshotRepository(firestore).save("2026-2", conversations, captured_at=NOW)

    ((path, fields),) = firestore.patches
    assert path == ("moodleInbox", "current")
    encoded = fields["conversationsJson"]["stringValue"]
    assert json.loads(encoded) == {"conversations": conversations}
    assert encoded == json.dumps(
        {"conversations": conversations}, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )
    assert fields == {
        "schemaVersion": {"integerValue": "1"},
        "term": {"stringValue": "2026-2"},
        "conversationsJson": {"stringValue": encoded},
        "conversationsHash": {"stringValue": sha256(encoded.encode()).hexdigest()},
        "conversationCount": {"integerValue": "3"},
        "unreadCount": {"integerValue": "3"},
        "capturedAt": {"timestampValue": "2026-09-21T14:13:20Z"},
    }


def test_repository_writes_an_empty_inbox() -> None:
    firestore = _Firestore()
    MoodleInboxSnapshotRepository(firestore).save("2026-2", [], captured_at=NOW)
    ((_, fields),) = firestore.patches
    assert fields["conversationsJson"] == {"stringValue": '{"conversations":[]}'}
    assert fields["conversationCount"] == {"integerValue": "0"}
    assert fields["unreadCount"] == {"integerValue": "0"}


@pytest.mark.parametrize(
    ("term", "conversations"),
    [
        ("2026-3", []),
        (20262, []),
        ("2026-2", [_conversation(1, kind="self")]),
        ("2026-2", [{**_conversation(1), "members": []}]),
        ("2026-2", [{**_conversation(1), "unread_count": -1}]),
        ("2026-2", [{**_conversation(1), "unread_count": True}]),
        ("2026-2", [{**_conversation(1), "last_message": "x"}]),
        ("2026-2", [{**_conversation(1), "last_message": {"text": "x"}}]),
        ("2026-2", [_conversation(1), _conversation(1)]),
        ("2026-2", [_conversation(1), _conversation(2)]),
        ("2026-2", [_conversation(index) for index in range(MAX_INBOX_CONVERSATIONS + 1, 0, -1)]),
    ],
)
def test_repository_rejects_snapshots_outside_the_contract(
    term: Any, conversations: list[dict[str, object]]
) -> None:
    with pytest.raises(InvalidInboxSnapshot):
        MoodleInboxSnapshotRepository(_Firestore()).save(term, conversations, captured_at=NOW)


def test_conversations_are_bounded_by_size_and_fitted_from_the_newest() -> None:
    huge = [
        _conversation(index, text="x" * 1_400) for index in range(MAX_INBOX_CONVERSATIONS, 0, -1)
    ]
    with pytest.raises(InvalidInboxSnapshot):
        encode_conversations(huge)
    kept, trimmed = fit_conversations(huge)
    assert trimmed > 0 and kept == huge[: len(kept)]
    assert len(encode_conversations(kept).encode()) <= MAX_CONVERSATIONS_JSON_BYTES
    # One more conversation would not fit: the bound is exact.
    over = json.dumps(
        {"conversations": huge[: len(kept) + 1]},
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )
    assert len(over.encode()) > MAX_CONVERSATIONS_JSON_BYTES
    assert fit_conversations([]) == ([], 0)


class _Client:
    def __init__(self, result: object) -> None:
        self.result = result
        self.calls: list[tuple[str, str]] = []

    def fetch_message_conversations(
        self, *, webservice_token: str, term: str
    ) -> list[dict[str, object]]:
        self.calls.append((webservice_token, term))
        if isinstance(self.result, Exception):
            raise self.result
        return self.result  # type: ignore[return-value]


class _Tokens:
    def __init__(self, tokens: MoodleTokens | None | Exception) -> None:
        self.tokens = tokens

    def load(self, user_id: str, *, now: int) -> MoodleTokens | None:
        assert user_id == "user-1" and now == NOW
        if isinstance(self.tokens, Exception):
            raise self.tokens
        return self.tokens


class _Repository:
    def __init__(self, error: Exception | None = None) -> None:
        self.error = error
        self.saved: list[tuple[str, list[dict[str, object]], int]] = []

    def save(self, term: str, conversations: list[dict[str, object]], *, captured_at: int) -> None:
        if self.error is not None:
            raise self.error
        self.saved.append((term, conversations, captured_at))


def _service(
    client: _Client, repository: _Repository, events: list[tuple[str, dict[str, object]]]
) -> MoodleInboxSnapshotService:
    return MoodleInboxSnapshotService(
        client,
        _Tokens(TOKENS),
        repository,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )


def test_service_saves_the_inbox_with_counts_only_telemetry() -> None:
    conversations = [
        _conversation(3, unread=2, kind="group", name="Turma"),
        _conversation(2, unread=1),
        _conversation(1, last_message=None),
    ]
    client = _Client(conversations)
    repository = _Repository()
    events: list[tuple[str, dict[str, object]]] = []

    summary = _service(client, repository, events).sync("user-1", now=NOW, content=None)

    assert summary == {"updated": 1, "kept_previous": 0, "trimmed_conversations": 0}
    assert client.calls == [(TOKENS.webservice_token, "2026-2")]
    assert repository.saved == [("2026-2", conversations, NOW)]
    ((event, fields),) = events
    assert event == "moodle_inbox_snapshot_completed"
    assert fields["conversation_count"] == 3
    assert fields["group_conversation_count"] == 1
    assert fields["unread_total"] == 3
    assert fields["unread_conversation_count"] == 2
    assert fields["empty_conversation_count"] == 1
    assert isinstance(fields["json_bytes"], int) and fields["json_bytes"] > 0
    dumped = json.dumps(events)
    assert "Ana" not in dumped and "tudo" not in dumped and "Turma" not in dumped
    assert TOKENS.webservice_token not in dumped


def test_service_trims_conversations_that_do_not_fit() -> None:
    huge = [
        _conversation(index, text="x" * 1_400) for index in range(MAX_INBOX_CONVERSATIONS, 0, -1)
    ]
    repository = _Repository()
    summary = _service(_Client(huge), repository, []).sync("user-1", now=NOW, content={})
    assert summary["updated"] == 1 and summary["trimmed_conversations"] > 0
    assert len(repository.saved[0][1]) == MAX_INBOX_CONVERSATIONS - summary["trimmed_conversations"]


@pytest.mark.parametrize(
    ("tokens"),
    [None, MoodleAuthorizationRequired("expired")],
)
def test_service_skips_without_a_token(tokens: MoodleTokens | None | Exception) -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = _Client([])
    repository = _Repository()
    summary = MoodleInboxSnapshotService(
        client,
        _Tokens(tokens),
        repository,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    ).sync("user-1", now=NOW)
    assert summary == {"updated": 0, "kept_previous": 0, "trimmed_conversations": 0}
    assert client.calls == [] and repository.saved == []
    assert events == [
        (
            "moodle_inbox_snapshot_skipped",
            {"reason": "moodle_token_unavailable", "preserved_existing_data": True},
        )
    ]


@pytest.mark.parametrize(
    ("error", "reason"),
    [
        (InvalidMoodleResponse("conversations_shape"), "conversations_shape"),
        (MoodleAuthorizationRequired("rejected"), "MoodleAuthorizationRequired"),
    ],
)
def test_service_keeps_the_previous_inbox_when_the_read_fails(
    error: Exception, reason: str
) -> None:
    events: list[tuple[str, dict[str, object]]] = []
    repository = _Repository()
    summary = _service(_Client(error), repository, events).sync("user-1", now=NOW, content=None)
    assert summary == {"updated": 0, "kept_previous": 1, "trimmed_conversations": 0}
    assert repository.saved == []
    assert events == [
        (
            "moodle_inbox_snapshot_skipped",
            {"reason": reason, "term": "2026-2", "preserved_existing_data": True},
        )
    ]


def test_service_keeps_the_previous_inbox_when_the_write_fails() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    summary = _service(
        _Client([_conversation(1)]), _Repository(PermissionError("rejected")), events
    ).sync("user-1", now=NOW, content=None)
    assert summary["kept_previous"] == 1 and summary["updated"] == 0
    assert events[0][1]["reason"] == "PermissionError"
