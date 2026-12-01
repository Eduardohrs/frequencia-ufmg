import json
from collections.abc import Mapping
from hashlib import sha256
from typing import Any

import pytest

from course_service import InvalidCourse
from moodle_grade_snapshot import (
    InvalidGradeSnapshot,
    MoodleGradeSnapshotRepository,
    MoodleGradeSnapshotService,
    encode_items,
    moodle_course_links,
)
from moodle_structured_dates import InvalidMoodleResponse, MoodleUnavailable
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens

NOW = 1_790_000_000  # 2026-09-21T14:13:20Z
TOKENS = MoodleTokens(
    webservice_token="T" * 32,
    private_token="P" * 32,
    term="2026-2",
    first_seen_at=1,
    expires_at=None,
)
ITEM = {
    "id": 7,
    "type": "mod",
    "module": "assign",
    "cmid": 900,
    "name": "Lista 1",
    "grade": "8,00",
    "range": "0,00-10,00",
    "percentage": "80,00 %",
    "feedback": None,
    "graded_at": 1_789_000_000,
}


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


def _total(moodle_course_id: int, origin: str, grade: str | None) -> dict[str, object]:
    return {
        "mapValue": {
            "fields": {
                "moodleCourseId": {"integerValue": str(moodle_course_id)},
                "origin": {"stringValue": origin},
                "grade": {"nullValue": None} if grade is None else {"stringValue": grade},
            }
        }
    }


def test_repository_writes_totals_and_items_with_an_update_mask() -> None:
    firestore = _Firestore()
    items = [
        {"moodle_course_id": 101, "origin": "canonical", "items": [ITEM]},
        {"moodle_course_id": 301, "origin": "metaturma", "items": []},
    ]
    failures = MoodleGradeSnapshotRepository(firestore).save_batch(
        [
            ("course-a", "2026-2", [(101, "canonical", "8,50"), (301, "metaturma", None)], items),
            ("course-b", "2026-2", [(102, "canonical", None)], None),
        ],
        captured_at=NOW,
    )

    assert failures == {}
    (path_a, fields_a, mask_a), (_, fields_b, mask_b) = firestore.patches
    assert path_a == ("courses", "course-a", "gradeSnapshots", "moodle")
    encoded = fields_a["itemsJson"]["stringValue"]
    assert json.loads(encoded) == {"courses": items}
    assert fields_a == {
        "schemaVersion": {"integerValue": "1"},
        "term": {"stringValue": "2026-2"},
        "totals": {
            "arrayValue": {
                "values": [_total(101, "canonical", "8,50"), _total(301, "metaturma", None)]
            }
        },
        "capturedAt": {"timestampValue": "2026-09-21T14:13:20Z"},
        "itemsJson": {"stringValue": encoded},
        "itemsHash": {"stringValue": sha256(encoded.encode()).hexdigest()},
        "itemsCapturedAt": {"timestampValue": "2026-09-21T14:13:20Z"},
    }
    assert mask_a == tuple(fields_a)
    # Without fresh items only the totals are masked in: saved items survive.
    assert mask_b == ("schemaVersion", "term", "totals", "capturedAt")
    assert set(fields_b) == set(mask_b)


def test_repository_isolates_a_rejected_course() -> None:
    firestore = _Firestore(failing={"course-b"})
    failures = MoodleGradeSnapshotRepository(firestore).save_batch(
        [
            ("course-a", "2026-2", [(101, "canonical", "8")], None),
            ("course-b", "2026-2", [(102, "canonical", "9")], None),
        ],
        captured_at=NOW,
    )

    assert failures == {"course-b": "PermissionError"}
    assert [path[1] for path, _, _ in firestore.patches] == ["course-a"]
    assert MoodleGradeSnapshotRepository(firestore).save_batch([], captured_at=NOW) == {}


def _items(moodle_course_id: int, origin: str, items: object, **extra: object) -> list[object]:
    return [{"moodle_course_id": moodle_course_id, "origin": origin, "items": items, **extra}]


@pytest.mark.parametrize(
    "snapshot",
    [
        ("c", "2026-3", [(1, "canonical", "8")], None),
        ("c", "2026-2", [], None),
        ("c", "2026-2", [(index, "metaturma", "8") for index in range(1, 8)], None),
        ("c", "2026-2", [(1, "canonical", "8"), (1, "metaturma", "8")], None),
        ("c", "2026-2", [(0, "canonical", "8")], None),
        ("c", "2026-2", [(True, "canonical", "8")], None),
        ("c", "2026-2", [(1, "diario", "8")], None),
        ("c", "2026-2", [(1, "canonical", "")], None),
        ("c", "2026-2", [(1, "canonical", "9" * 65)], None),
        ("c", "2026-2", [(1, "canonical", 8)], None),
        ("c", "2026-2", [(1, "canonical", "8")], []),
        ("c", "2026-2", [(1, "canonical", "8")], _items(2, "canonical", [])),
        ("c", "2026-2", [(1, "canonical", "8")], _items(1, "metaturma", [])),
        ("c", "2026-2", [(1, "canonical", "8")], _items(1, "canonical", {})),
        ("c", "2026-2", [(1, "canonical", "8")], _items(1, "canonical", [], x=1)),
    ],
)
def test_repository_rejects_snapshots_outside_the_contract(snapshot: Any) -> None:
    with pytest.raises(InvalidGradeSnapshot):
        MoodleGradeSnapshotRepository(_Firestore()).save_batch([snapshot], captured_at=NOW)


def test_items_are_bounded_by_size() -> None:
    huge: Any = _items(1, "canonical", [{"name": "x" * 300_001}])
    with pytest.raises(InvalidGradeSnapshot):
        encode_items(huge, [(1, "canonical", None)])


def test_repository_rejects_duplicate_courses_and_invalid_course_ids() -> None:
    repository = MoodleGradeSnapshotRepository(_Firestore())
    total: list[tuple[int, str, str | None]] = [(1, "canonical", "8")]
    with pytest.raises(InvalidGradeSnapshot):
        repository.save_batch(
            [("c", "2026-2", total, None), ("c", "2026-2", total, None)], captured_at=NOW
        )
    with pytest.raises(InvalidCourse):
        repository.save_batch([("a/b", "2026-2", total, None)], captured_at=NOW)


def _course(
    course_id: str,
    moodle_course_id: str | None,
    *,
    term: str = "2026-2",
    candidates: list[object] | None = None,
    activity_candidates: object = None,
) -> dict[str, object]:
    course: dict[str, object] = {
        "course_id": course_id,
        "course_code": course_id.upper(),
        "term": term,
        "moodle_course_id": moodle_course_id,
        "status": "found" if moodle_course_id else "unmatched",
        "candidates": candidates or [],
    }
    if activity_candidates is not None:
        course["activity_candidates"] = activity_candidates
    return course


def test_course_links_keep_canonical_and_each_metaturma_separately() -> None:
    courses = [
        _course(
            "a",
            "101",
            candidates=[
                {"origin": "canonical", "moodle_course_id": "101"},
                {"origin": "metaturma", "moodle_course_id": "302"},
                "not-a-candidate",
            ],
            activity_candidates=[
                {"origin": "metaturma", "moodle_course_id": "301"},
                {"origin": "metaturma", "moodle_course_id": "302"},
                {"origin": "metaturma", "moodle_course_id": "101"},
                {"origin": "metaturma", "moodle_course_id": "0"},
                {"origin": "metaturma", "moodle_course_id": "9999999999"},
                {"origin": "metaturma", "moodle_course_id": 303},
            ],
        ),
        _course("b", "102", activity_candidates="invalid"),
        _course("c", None),
        _course("d", "103", term="2026-1"),
        _course("e", "9999999999"),
        {"course_id": 5, "term": "2026-2", "moodle_course_id": "104"},
    ]

    assert moodle_course_links(courses, term="2026-2") == {
        "a": [(101, "canonical"), (301, "metaturma"), (302, "metaturma")],
        "b": [(102, "canonical")],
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
    def __init__(
        self,
        grades: dict[int, str | None] | Exception,
        items: Any = None,
    ) -> None:
        self.grades = grades
        self.items = items if items is not None else {}
        self.calls: list[tuple[str, str]] = []
        self.item_calls: list[list[int]] = []

    def fetch_course_grades(self, *, webservice_token: str, term: str) -> dict[int, str | None]:
        self.calls.append((webservice_token, term))
        if isinstance(self.grades, Exception):
            raise self.grades
        return self.grades

    def fetch_user_grade_items(
        self, *, webservice_token: str, term: str, course_ids: list[int]
    ) -> dict[int, list[dict[str, object]] | None]:
        assert webservice_token == "T" * 32 and term == "2026-2"
        self.item_calls.append(course_ids)
        if isinstance(self.items, Exception):
            raise self.items
        return {course_id: self.items.get(course_id) for course_id in course_ids}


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
            _course(
                "a",
                "101",
                activity_candidates=[{"origin": "metaturma", "moodle_course_id": "301"}],
            ),
            _course("b", "102"),
            _course("c", "103"),
            _course(
                "d",
                "104",
                activity_candidates=[
                    {"origin": "metaturma", "moodle_course_id": str(400 + index)}
                    for index in range(6)
                ],
            ),
        ]
    }


def test_service_saves_totals_and_items_per_course_and_reports_counts_only() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = _Client(
        {
            101: "8,50",
            301: None,
            102: None,
            104: "7",
            **{400 + index: "1" for index in range(6)},
            999: "10",
        },
        # Course "a" has every linked Moodle course read; "b" failed.
        {101: [ITEM], 301: [], 102: None},
    )
    repository = _Repository(failures={"b": "PermissionError"})

    summary = MoodleGradeSnapshotService(
        client,
        _Tokens(TOKENS),
        repository,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    ).sync("owner", now=NOW, content=_content())

    assert client.calls == [("T" * 32, "2026-2")]
    assert client.item_calls == [[101, 102, 301]]
    assert repository.captured_at == NOW
    assert repository.saved == [
        (
            "a",
            "2026-2",
            [(101, "canonical", "8,50"), (301, "metaturma", None)],
            [
                {"moodle_course_id": 101, "origin": "canonical", "items": [ITEM]},
                {"moodle_course_id": 301, "origin": "metaturma", "items": []},
            ],
        ),
        ("b", "2026-2", [(102, "canonical", None)], None),
    ]
    assert summary == {
        "updated": 1,
        "absent": 1,
        "failed": 1,
        "over_limit": 1,
        "unlinked_moodle_courses": 1,
        "items_updated": 1,
        "items_kept_previous": 1,
    }
    assert events == [
        (
            "moodle_grade_snapshot_completed",
            {
                "term": "2026-2",
                "moodle_course_count": 11,
                "linked_course_count": 4,
                "graded_total_count": 1,
                "ungraded_total_count": 2,
                "metaturma_total_count": 1,
                "grade_item_count": 1,
                "items_reason": "ok",
                **summary,
                "failure_types": ["PermissionError"],
                "consumer": "course_hub_grade_summary",
            },
        )
    ]
    assert "8,50" not in str(events) and "Lista" not in str(events)


@pytest.mark.parametrize(
    ("failure", "reason"),
    [
        (InvalidMoodleResponse("site_info_userid"), "site_info_userid"),
        (MoodleUnavailable(), "MoodleUnavailable"),
        (MoodleAuthorizationRequired(), "MoodleAuthorizationRequired"),
    ],
)
def test_item_read_failure_keeps_previous_items_but_refreshes_totals(
    failure: Exception, reason: str
) -> None:
    events: list[tuple[str, dict[str, object]]] = []
    repository = _Repository()
    summary = MoodleGradeSnapshotService(
        _Client({102: "9"}, failure),
        _Tokens(TOKENS),
        repository,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    ).sync("owner", now=NOW, content={"courses": [_course("b", "102")]})

    assert repository.saved == [("b", "2026-2", [(102, "canonical", "9")], None)]
    assert summary["items_kept_previous"] == 1
    assert events[0][1]["items_reason"] == reason


def test_oversized_items_keep_previous_items() -> None:
    repository = _Repository()
    MoodleGradeSnapshotService(
        _Client({102: "9"}, {102: [{"name": "x" * 300_001}]}),
        _Tokens(TOKENS),
        repository,
    ).sync("owner", now=NOW, content={"courses": [_course("b", "102")]})
    assert repository.saved == [("b", "2026-2", [(102, "canonical", "9")], None)]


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

    summary = MoodleGradeSnapshotService(
        client,
        _Tokens(tokens),
        repository,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    ).sync("owner", now=NOW, content=content)

    assert summary["updated"] == 0
    assert client.calls == [] and repository.saved == []
    assert events == [
        ("moodle_grade_snapshot_skipped", {"reason": reason, "preserved_existing_data": True})
    ]


def test_service_propagates_total_read_failure_before_any_write() -> None:
    repository = _Repository()
    with pytest.raises(InvalidMoodleResponse):
        MoodleGradeSnapshotService(
            _Client(InvalidMoodleResponse("nopermissions")), _Tokens(TOKENS), repository
        ).sync("owner", now=NOW, content=_content())
    assert repository.saved == []
