import json
from collections.abc import Mapping
from hashlib import sha256
from typing import Any

import pytest

from course_service import InvalidCourse
from moodle_notice_snapshot import (
    MAX_NOTICES_JSON_BYTES,
    InvalidNoticeSnapshot,
    MoodleNoticeSnapshotRepository,
    MoodleNoticeSnapshotService,
    encode_notices,
    fit_notices,
)
from moodle_structured_dates import InvalidMoodleResponse
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens

NOW = 1_790_000_000  # 2026-09-21T14:13:20Z
TOKENS = MoodleTokens(
    webservice_token="T" * 32,
    private_token="P" * 32,
    term="2026-2",
    first_seen_at=1,
    expires_at=None,
)


def _announcement(
    discussion: int, moodle_course_id: int = 101, *, modified: int | None = None, **extra: object
) -> dict[str, object]:
    item: dict[str, object] = {
        "discussion_id": discussion,
        "post_id": discussion + 5000,
        "forum_id": 11,
        "cmid": 1011,
        "moodle_course_id": moodle_course_id,
        "subject": "Prova remarcada",
        "author": "Professora Ana",
        "created": 1_789_000_000,
        "modified": modified if modified is not None else 1_789_000_000 + discussion,
        "pinned": False,
        "has_attachment": False,
        "text": "Texto",
        "url": f"https://virtual.ufmg.br/20262/mod/forum/discuss.php?d={discussion}",
    }
    item.update(extra)
    return item


def _notice(discussion: int, origin: str = "canonical", **extra: object) -> dict[str, object]:
    return {**_announcement(discussion, **extra), "origin": origin}


class _Firestore:
    def __init__(self, failing: set[str] | None = None) -> None:
        self.failing = failing or set()
        self.patches: list[tuple[tuple[str, ...], Mapping[str, Any], tuple[str, ...] | None]] = []

    def patch_user_document(
        self,
        *segments: str,
        fields: Mapping[str, Any],
        update_mask: tuple[str, ...] | None = None,
    ) -> dict[str, Any]:
        if segments[1] in self.failing:
            raise PermissionError("rejected")
        self.patches.append((segments, fields, update_mask))
        return {}


def test_repository_writes_the_whole_snapshot_document() -> None:
    firestore = _Firestore()
    notices = [_notice(2, pinned=True), _notice(3), _notice(1, "metaturma")]

    failures = MoodleNoticeSnapshotRepository(firestore).save_batch(
        [("course-a", "2026-2", notices), ("course-b", "2026-2", [])], captured_at=NOW
    )

    assert failures == {}
    (path_a, fields_a, mask_a), (path_b, fields_b, _) = firestore.patches
    assert path_a == ("courses", "course-a", "noticeSnapshots", "moodle")
    assert mask_a is None
    encoded = fields_a["noticesJson"]["stringValue"]
    assert json.loads(encoded) == {"notices": notices}
    assert encoded == json.dumps(
        {"notices": notices}, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )
    assert fields_a == {
        "schemaVersion": {"integerValue": "1"},
        "term": {"stringValue": "2026-2"},
        "noticesJson": {"stringValue": encoded},
        "noticesHash": {"stringValue": sha256(encoded.encode()).hexdigest()},
        "capturedAt": {"timestampValue": "2026-09-21T14:13:20Z"},
        "announcementCount": {"integerValue": "3"},
    }
    assert path_b[1] == "course-b"
    assert fields_b["noticesJson"] == {"stringValue": '{"notices":[]}'}
    assert fields_b["announcementCount"] == {"integerValue": "0"}


def test_repository_isolates_a_rejected_course() -> None:
    firestore = _Firestore(failing={"course-b"})
    failures = MoodleNoticeSnapshotRepository(firestore).save_batch(
        [("course-a", "2026-2", []), ("course-b", "2026-2", [])], captured_at=NOW
    )
    assert failures == {"course-b": "PermissionError"}
    assert [path[1] for path, _, _ in firestore.patches] == ["course-a"]
    assert MoodleNoticeSnapshotRepository(firestore).save_batch([], captured_at=NOW) == {}


@pytest.mark.parametrize(
    "snapshot",
    [
        ("c", "2026-3", []),
        ("c", 20262, []),
        ("c", "2026-2", [_notice(1, "diario")]),
        ("c", "2026-2", [{**_notice(1), "numunread": 1}]),
        ("c", "2026-2", [_announcement(1)]),
        ("c", "2026-2", [_notice(1), _notice(1)]),
        ("c", "2026-2", [_notice(1), _notice(2)]),
        ("c", "2026-2", [_notice(1), _notice(2, pinned=True)]),
    ],
)
def test_repository_rejects_snapshots_outside_the_contract(snapshot: Any) -> None:
    with pytest.raises(InvalidNoticeSnapshot):
        MoodleNoticeSnapshotRepository(_Firestore()).save_batch([snapshot], captured_at=NOW)


def test_repository_rejects_duplicate_courses_and_invalid_course_ids() -> None:
    repository = MoodleNoticeSnapshotRepository(_Firestore())
    with pytest.raises(InvalidNoticeSnapshot):
        repository.save_batch([("c", "2026-2", []), ("c", "2026-2", [])], captured_at=NOW)
    with pytest.raises(InvalidCourse):
        repository.save_batch([("a/b", "2026-2", [])], captured_at=NOW)


def test_notices_are_bounded_by_size_and_fitted_from_the_newest() -> None:
    huge = [_notice(index, text="x" * 4_000) for index in range(100, 0, -1)]
    with pytest.raises(InvalidNoticeSnapshot):
        encode_notices(huge)
    kept, trimmed = fit_notices(huge)
    assert trimmed > 0 and kept == huge[: len(kept)]
    encoded = encode_notices(kept)
    assert len(encoded.encode()) <= MAX_NOTICES_JSON_BYTES
    # One more notice would not fit: the bound is exact, not approximate.
    assert len(encode_notices_unchecked(huge[: len(kept) + 1]).encode()) > MAX_NOTICES_JSON_BYTES
    assert fit_notices([]) == ([], 0)


def encode_notices_unchecked(notices: list[dict[str, object]]) -> str:
    return json.dumps(
        {"notices": notices}, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )


def _course(
    course_id: str, moodle_course_id: str | None, *, metaturmas: list[str] | None = None
) -> dict[str, object]:
    return {
        "course_id": course_id,
        "course_code": course_id.upper(),
        "term": "2026-2",
        "moodle_course_id": moodle_course_id,
        "candidates": [
            {"origin": "metaturma", "moodle_course_id": value} for value in metaturmas or []
        ],
    }


class _Tokens:
    def __init__(self, result: MoodleTokens | Exception | None) -> None:
        self.result = result

    def load(self, user_id: str, *, now: int) -> MoodleTokens | None:
        assert user_id == "owner" and now == NOW
        if isinstance(self.result, Exception):
            raise self.result
        return self.result


class _Client:
    def __init__(self, reads: dict[int, list[dict[str, object]] | None] | Exception) -> None:
        self.reads = reads
        self.calls: list[list[int]] = []

    def fetch_course_announcements(
        self, *, webservice_token: str, term: str, course_ids: list[int]
    ) -> dict[int, list[dict[str, object]] | None]:
        assert webservice_token == "T" * 32 and term == "2026-2"
        self.calls.append(course_ids)
        if isinstance(self.reads, Exception):
            raise self.reads
        return {course_id: self.reads.get(course_id) for course_id in course_ids}


class _Repository:
    def __init__(self, failures: dict[str, str] | None = None) -> None:
        self.failures = failures or {}
        self.saved: list[Any] = []
        self.captured_at: int | None = None

    def save_batch(self, snapshots: list[Any], *, captured_at: int) -> dict[str, str]:
        self.saved.extend(snapshots)
        self.captured_at = captured_at
        return self.failures


def _content() -> dict[str, object]:
    return {
        "courses": [
            _course("a", "101", metaturmas=["301"]),
            _course("b", "102"),
            _course("c", "103"),
            _course("d", "104", metaturmas=["301"]),
        ]
    }


def test_service_merges_labeled_notices_per_course_and_reports_counts_only() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = _Client(
        {
            101: [_announcement(5, 101, pinned=True), _announcement(1, 101)],
            301: [_announcement(3, 301)],
            102: [],
            # 103 failed to read and 104 is missing: both keep their snapshot.
            103: None,
        }
    )
    repository = _Repository(failures={"b": "PermissionError"})

    summary = MoodleNoticeSnapshotService(
        client,
        _Tokens(TOKENS),
        repository,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    ).sync("owner", now=NOW, content=_content())

    assert client.calls == [[101, 102, 103, 104, 301]]
    assert repository.captured_at == NOW
    assert repository.saved == [
        (
            "a",
            "2026-2",
            [
                {**_announcement(5, 101, pinned=True), "origin": "canonical"},
                {**_announcement(3, 301), "origin": "metaturma"},
                {**_announcement(1, 101), "origin": "canonical"},
            ],
        ),
        ("b", "2026-2", []),
    ]
    assert summary == {"updated": 1, "kept_previous": 2, "failed": 1, "trimmed_notices": 0}
    assert events == [
        (
            "moodle_notice_snapshot_completed",
            {
                "term": "2026-2",
                "linked_course_count": 4,
                "moodle_course_count": 5,
                "notice_count": 3,
                "pinned_notice_count": 1,
                "metaturma_notice_count": 1,
                "empty_course_count": 1,
                **summary,
                "failure_types": ["PermissionError"],
                "consumer": "course_hub_notices",
            },
        )
    ]
    assert "Prova" not in str(events) and "Ana" not in str(events)


def test_service_trims_the_oldest_notices_that_do_not_fit() -> None:
    reads: dict[int, list[dict[str, object]] | None] = {
        102: [_announcement(index, 102, text="x" * 4_000) for index in range(100, 0, -1)]
    }
    repository = _Repository()
    summary = MoodleNoticeSnapshotService(_Client(reads), _Tokens(TOKENS), repository).sync(
        "owner", now=NOW, content={"courses": [_course("b", "102")]}
    )
    (_, _, kept) = repository.saved[0]
    assert summary["trimmed_notices"] == 100 - len(kept) > 0
    assert kept[0]["discussion_id"] == 100


@pytest.mark.parametrize(
    ("tokens", "content", "reason"),
    [
        (TOKENS, None, "discovery_unavailable"),
        (TOKENS, {"courses": ["bad"]}, "discovery_unavailable"),
        (None, _content(), "moodle_token_unavailable"),
        (MoodleAuthorizationRequired(), _content(), "moodle_token_unavailable"),
        (TOKENS, {"courses": [_course("x", None)]}, "no_linked_courses"),
    ],
)
def test_service_skips_without_reading_moodle_or_touching_snapshots(
    tokens: Any, content: Any, reason: str
) -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = _Client({})
    repository = _Repository()

    summary = MoodleNoticeSnapshotService(
        client,
        _Tokens(tokens),
        repository,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    ).sync("owner", now=NOW, content=content)

    assert summary["updated"] == 0
    assert client.calls == [] and repository.saved == []
    assert events == [
        ("moodle_notice_snapshot_skipped", {"reason": reason, "preserved_existing_data": True})
    ]


def test_service_propagates_a_forum_list_failure_before_any_write() -> None:
    repository = _Repository()
    with pytest.raises(InvalidMoodleResponse):
        MoodleNoticeSnapshotService(
            _Client(InvalidMoodleResponse("nopermissions")), _Tokens(TOKENS), repository
        ).sync("owner", now=NOW, content=_content())
    assert repository.saved == []
