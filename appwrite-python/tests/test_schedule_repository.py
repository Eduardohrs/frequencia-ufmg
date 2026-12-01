from datetime import UTC, datetime
from typing import Any

import pytest

import schedule_repository as module
from course_service import course_to_firestore
from schedule_repository import DestructiveScheduleChange, ScheduleRepository
from schedule_service import InvalidSchedule, ScheduleOverlap

NOW = datetime(2026, 10, 5, 12, tzinfo=UTC)


def _course(course_id: str = "poo", code: str = "DCC203") -> dict[str, object]:
    return {
        "id": course_id,
        "code": code,
        "name": code,
        "workload": 1,
        "term": "2026-2",
        "starts_on": "2026-08-04T00:00:00Z",
        "ends_on": "2026-08-18T00:00:00Z",
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }


def _meeting(meeting_id: str = "tuesday-19", start: int = 1140) -> dict[str, object]:
    return {
        "id": meeting_id,
        "weekday": 2,
        "start_minutes": start,
        "end_minutes": start + 100,
        "lesson_count": 2,
        "call_count": 1,
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }


def _session(day: int, *, attended: bool = False) -> dict[str, object]:
    return {
        "id": f"2026-08-{day:02}--tuesday-19",
        "starts_at": f"2026-08-{day:02}T22:00:00Z",
        "ends_at": f"2026-08-{day:02}T23:40:00Z",
        "lesson_count": 2,
        "call_count": 1,
        "first_ping": None,
        "second_ping": None,
        "attendance_status": "presente" if attended else None,
        "absences": 0 if attended else None,
        "calendar_status": "scheduled",
        "assessment_title": None,
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }


def _document(identifier: str, fields: dict[str, Any]) -> dict[str, Any]:
    return {"name": f"root/{identifier}", "fields": fields}


def _meeting_fields(value: dict[str, object]) -> dict[str, Any]:
    return {
        "schemaVersion": {"integerValue": "1"},
        "weekday": {"integerValue": str(value["weekday"])},
        "startMinutes": {"integerValue": str(value["start_minutes"])},
        "endMinutes": {"integerValue": str(value["end_minutes"])},
        "lessonCount": {"integerValue": str(value["lesson_count"])},
        "callCount": {"integerValue": str(value["call_count"])},
        "createdAt": {"timestampValue": value["created_at"]},
        "updatedAt": {"timestampValue": value["updated_at"]},
    }


def _session_fields(value: dict[str, object]) -> dict[str, Any]:
    def nullable(item: object, kind: str) -> dict[str, Any]:
        return {"nullValue": None} if item is None else {kind: str(item)}

    return {
        "schemaVersion": {"integerValue": "1"},
        "startsAt": {"timestampValue": value["starts_at"]},
        "endsAt": {"timestampValue": value["ends_at"]},
        "lessonCount": {"integerValue": str(value["lesson_count"])},
        "callCount": {"integerValue": str(value["call_count"])},
        "firstPing": nullable(value["first_ping"], "stringValue"),
        "secondPing": nullable(value["second_ping"], "stringValue"),
        "attendanceStatus": nullable(value["attendance_status"], "stringValue"),
        "absences": nullable(value["absences"], "integerValue"),
        "calendarStatus": {"stringValue": value["calendar_status"]},
        "assessmentTitle": nullable(value["assessment_title"], "stringValue"),
        "createdAt": {"timestampValue": value["created_at"]},
        "updatedAt": {"timestampValue": value["updated_at"]},
    }


class FakeFirestore:
    def __init__(self, *, protected: bool = False, overlap: bool = False) -> None:
        courses = [_course()]
        if overlap:
            courses.append(_course("other", "MAT001"))
        self.courses = [_document(str(item["id"]), course_to_firestore(item)) for item in courses]
        self.meetings = {
            "poo": [_document("tuesday-19", _meeting_fields(_meeting()))],
            "other": [_document("other-meeting", _meeting_fields(_meeting("other-meeting")))],
        }
        self.sessions = {
            "poo": [
                _document(str(item["id"]), _session_fields(item))
                for item in (
                    _session(4, attended=protected),
                    _session(11),
                    _session(18),
                )
            ]
        }
        self.commits: list[tuple[list[Any], list[Any]]] = []
        self.reads: list[tuple[str, ...]] = []

    def get_user_document(self, *segments: str) -> dict[str, Any]:
        self.reads.append(segments)
        return next(item for item in self.courses if item["name"].endswith(segments[-1]))

    def list_user_documents(self, *segments: str) -> list[dict[str, Any]]:
        self.reads.append(segments)
        if segments == ("courses",):
            return self.courses
        values = self.meetings if segments[-1] == "meetings" else self.sessions
        return values.get(segments[1], [])

    def commit_user_documents(self, *, updates: list[Any], deletes: list[Any]) -> None:
        self.commits.append((updates, deletes))


def _repository(store: FakeFirestore) -> ScheduleRepository:
    return ScheduleRepository(store, now=lambda: NOW)  # type: ignore[arg-type]


def test_get_schedule_is_a_read_only_noop_preview() -> None:
    store = FakeFirestore()

    result = _repository(store).get_schedule("poo")

    assert result["course"]["id"] == "poo"
    assert result["meetings"][0]["id"] == "tuesday-19"
    assert result["changes"] == {
        "meeting_upserts": 0,
        "meeting_deletes": 0,
        "session_upserts": 0,
        "session_deletes": 0,
        "destructive_deletes": 0,
    }
    assert store.commits == []


def test_import_snapshot_reuses_other_schedules_without_n_plus_one_reads() -> None:
    store = FakeFirestore(overlap=True)
    repository = _repository(store)
    courses = [_course(), _course("other", "MAT001")]

    schedules = repository.load_import_schedules(courses)
    repository.save_import_schedule(
        "poo",
        {
            "starts_on": "2026-08-04T00:00:00Z",
            "ends_on": "2026-08-18T00:00:00Z",
            "meetings": [
                {
                    "id": "tuesday-15",
                    "weekday": 2,
                    "start_minutes": 900,
                    "lesson_count": 2,
                    "call_count": 1,
                }
            ],
            "confirm_destructive": False,
        },
        schedules,
    )

    assert store.reads == [
        ("courses", "poo", "meetings"),
        ("courses", "other", "meetings"),
        ("courses", "poo"),
        ("courses", "poo", "meetings"),
        ("courses", "poo", "sessions"),
    ]


def test_import_snapshot_rejects_duplicate_course_ids() -> None:
    repository = _repository(FakeFirestore())

    with pytest.raises(InvalidSchedule):
        repository.load_import_schedules([_course(), _course()])


@pytest.mark.parametrize(
    "invalid_state",
    [
        {"course": None, "meetings": []},
        {"course": _course("other", "MAT001"), "meetings": [None]},
    ],
)
def test_import_save_rejects_invalid_shared_schedule_state(
    invalid_state: dict[str, Any],
) -> None:
    repository = _repository(FakeFirestore())

    with pytest.raises(InvalidSchedule):
        repository.save_import_schedule(
            "poo",
            {
                "starts_on": "2026-08-04T00:00:00Z",
                "ends_on": "2026-08-18T00:00:00Z",
                "meetings": [],
                "confirm_destructive": False,
            },
            {"poo": {"course": _course(), "meetings": []}, "other": invalid_state},
        )


def test_save_noop_does_not_issue_an_empty_commit() -> None:
    store = FakeFirestore()
    payload = {
        "starts_on": "2026-08-04T00:00:00Z",
        "ends_on": "2026-08-18T00:00:00Z",
        "meetings": [
            {
                "id": "tuesday-19",
                "weekday": 2,
                "start_minutes": 1140,
                "lesson_count": 2,
                "call_count": 1,
            }
        ],
        "confirm_destructive": False,
    }

    _repository(store).save_schedule("poo", payload)

    assert store.commits == []


def test_save_rejects_a_plan_larger_than_one_atomic_commit(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    store = FakeFirestore()
    monkeypatch.setattr(
        module,
        "_writes",
        lambda *_: ([(("courses", "poo"), {})] * 501, []),
    )
    payload = {
        "starts_on": "2026-08-04T00:00:00Z",
        "ends_on": "2026-08-18T00:00:00Z",
        "meetings": [
            {
                "id": "tuesday-19",
                "weekday": 2,
                "start_minutes": 1140,
                "lesson_count": 2,
                "call_count": 1,
            }
        ],
        "confirm_destructive": False,
    }

    with pytest.raises(InvalidSchedule):
        _repository(store).save_schedule("poo", payload)

    assert store.commits == []


def test_save_schedule_commits_period_meetings_and_sessions_atomically() -> None:
    store = FakeFirestore()
    payload = {
        "starts_on": "2026-08-04T00:00:00Z",
        "ends_on": "2026-08-25T00:00:00Z",
        "meetings": [
            {
                "id": "tuesday-20",
                "weekday": 2,
                "start_minutes": 1200,
                "lesson_count": 2,
                "call_count": 1,
            }
        ],
        "confirm_destructive": False,
    }

    result = _repository(store).save_schedule("poo", payload)

    assert result["changes"] == {
        "meeting_upserts": 1,
        "meeting_deletes": 1,
        "session_upserts": 4,
        "session_deletes": 3,
        "destructive_deletes": 0,
    }
    updates, deletes = store.commits[0]
    assert len(updates) == 6
    assert len(deletes) == 4


def test_save_requires_confirmation_before_deleting_evidence() -> None:
    store = FakeFirestore(protected=True)
    payload: dict[str, Any] = {
        "starts_on": None,
        "ends_on": None,
        "meetings": [],
        "confirm_destructive": False,
    }

    with pytest.raises(DestructiveScheduleChange) as caught:
        _repository(store).save_schedule("poo", payload)

    assert caught.value.count == 1
    assert store.commits == []
    payload["confirm_destructive"] = True
    _repository(store).save_schedule("poo", payload)
    assert len(store.commits) == 1


def test_save_rejects_overlap_with_another_active_course() -> None:
    store = FakeFirestore(overlap=True)
    payload = {
        "starts_on": "2026-08-04T00:00:00Z",
        "ends_on": "2026-08-18T00:00:00Z",
        "meetings": [
            {
                "id": "tuesday-19",
                "weekday": 2,
                "start_minutes": 1140,
                "lesson_count": 2,
                "call_count": 1,
            }
        ],
        "confirm_destructive": False,
    }

    with pytest.raises(ScheduleOverlap):
        _repository(store).save_schedule("poo", payload)

    assert store.commits == []


@pytest.mark.parametrize(
    "payload",
    [
        {},
        {"starts_on": None, "ends_on": None, "meetings": [], "confirm_destructive": 1},
    ],
)
def test_save_rejects_malformed_mutations(payload: dict[str, object]) -> None:
    with pytest.raises(InvalidSchedule):
        _repository(FakeFirestore()).save_schedule("poo", payload)


def test_decoders_accept_legacy_optional_session_fields() -> None:
    value = _session(4)
    fields = _session_fields(value)
    del fields["calendarStatus"]
    del fields["assessmentTitle"]

    decoded = module._decode_session(_document(str(value["id"]), fields))

    assert decoded["calendar_status"] == "scheduled"
    assert decoded["assessment_title"] is None


@pytest.mark.parametrize(
    ("decoder", "document"),
    [
        (
            module._decode_meeting,
            _document(
                "meeting",
                {**_meeting_fields(_meeting()), "schemaVersion": {"integerValue": "2"}},
            ),
        ),
        (module._decode_session, _document("session", {"schemaVersion": {"integerValue": "2"}})),
        (module._decode_meeting, {"name": 3, "fields": {}}),
        (module._decode_session, {"name": "root/id", "fields": []}),
        (
            module._decode_meeting,
            _document(
                "meeting", {**_meeting_fields(_meeting()), "createdAt": {"timestampValue": 3}}
            ),
        ),
        (
            module._decode_session,
            _document("session", {**_session_fields(_session(4)), "firstPing": {"stringValue": 3}}),
        ),
        (
            module._decode_session,
            _document(
                "session", {**_session_fields(_session(4)), "calendarStatus": {"stringValue": 3}}
            ),
        ),
    ],
)
def test_decoders_reject_malformed_firestore_documents(
    decoder: Any, document: dict[str, Any]
) -> None:
    with pytest.raises(InvalidSchedule):
        decoder(document)


def _makeup(
    identifier: str, starts_at: str, ends_at: str, *, status: str = "makeup"
) -> dict[str, Any]:
    return _document(
        identifier,
        _session_fields(
            {
                **_session(4),
                "id": identifier,
                "starts_at": starts_at,
                "ends_at": ends_at,
                "calendar_status": status,
            }
        ),
    )


def _extended_payload() -> dict[str, Any]:
    # Extends the period by one Tuesday: 25/08 19:00-20:40 BRT is a new class.
    return {
        "starts_on": "2026-08-04T00:00:00Z",
        "ends_on": "2026-08-25T00:00:00Z",
        "meetings": [
            {
                "id": "tuesday-19",
                "weekday": 2,
                "start_minutes": 1140,
                "lesson_count": 2,
                "call_count": 1,
            }
        ],
        "confirm_destructive": False,
    }


def test_save_rejects_weekly_class_over_a_makeup_of_the_same_course() -> None:
    """CW23: a new weekly class cannot land on an active makeup session."""
    store = FakeFirestore()
    store.sessions["poo"].append(
        _makeup("makeup-a", "2026-08-25T23:00:00Z", "2026-08-26T00:40:00Z")
    )

    with pytest.raises(ScheduleOverlap):
        _repository(store).save_schedule("poo", _extended_payload())

    assert store.commits == []


def test_save_ignores_cancelled_and_reclassified_makeups_and_untouched_classes() -> None:
    store = FakeFirestore()
    store.sessions["poo"].extend(
        [
            # Cancelled makeup no longer occupies the time.
            _makeup(
                "makeup-cancelled",
                "2026-08-25T22:00:00Z",
                "2026-08-25T23:40:00Z",
                status="cancelled",
            ),
            # Legacy overlap with an unchanged class is not re-validated.
            _makeup("makeup-legacy", "2026-08-11T22:30:00Z", "2026-08-12T00:10:00Z"),
            # A generated class reclassified as makeup is updated in place.
            _makeup("2026-08-25--tuesday-19", "2026-08-25T21:00:00Z", "2026-08-25T22:40:00Z"),
        ]
    )

    result = _repository(store).save_schedule("poo", _extended_payload())

    assert result["changes"]["session_upserts"] == 1
    assert len(store.commits) == 1


def test_save_rejects_weekly_class_over_a_makeup_of_another_course() -> None:
    """CW23: makeups of other in-person disciplines also block the time."""
    store = FakeFirestore()
    other = {**_course("other", "MAT001"), "starts_on": None, "ends_on": None}
    online = {**_course("remote", "EAD001"), "modality": "online"}
    store.courses.extend(
        _document(str(item["id"]), course_to_firestore(item)) for item in (other, online)
    )
    store.meetings["other"] = []
    store.sessions["other"] = [
        _makeup("makeup-other", "2026-08-25T22:30:00Z", "2026-08-26T00:10:00Z")
    ]
    store.sessions["remote"] = [
        _makeup("makeup-remote", "2026-08-25T22:00:00Z", "2026-08-25T23:40:00Z")
    ]

    with pytest.raises(ScheduleOverlap):
        _repository(store).save_schedule("poo", _extended_payload())

    assert store.commits == []
    assert ("courses", "remote", "sessions") not in store.reads
    store.sessions["other"] = [
        _makeup("makeup-other", "2026-08-25T22:30:00Z", "2026-08-26T00:10:00Z", status="no_call")
    ]
    _repository(store).save_schedule("poo", _extended_payload())
    assert len(store.commits) == 1
