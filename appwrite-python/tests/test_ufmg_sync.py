import threading
from datetime import UTC, datetime

import pytest

from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession
from ufmg_sync import UFMGSyncService, _date


def _enrollment() -> dict[str, object]:
    return {
        "code": "ELE028",
        "name": "Circuitos",
        "workload": 30,
        "term": "2026-2",
        "starts_on": "2026-08-03T00:00:00Z",
        "ends_on": "2026-12-05T00:00:00Z",
        "meetings": [{"weekday": 1, "start_minutes": 450, "lesson_count": 2}],
    }


class _Sessions:
    def __init__(self, session: UFMGSession | None) -> None:
        self.session = session
        self.deleted = False

    def load(self, user_id: str, *, now: int) -> UFMGSession | None:
        assert user_id == "user"
        assert now == 10
        return self.session

    def delete(self, user_id: str) -> None:
        assert user_id == "user"
        self.deleted = True
        self.session = None


class _Enrollments:
    def __init__(self, values: list[dict[str, object]]) -> None:
        self.values = values
        self.calls = 0
        self.failure: Exception | None = None

    def fetch(self, token: str) -> list[dict[str, object]]:
        assert token == "private-token"
        self.calls += 1
        if self.failure is not None:
            raise self.failure
        return self.values


class _CourseImporter:
    def __init__(self) -> None:
        self.received: list[dict[str, object]] | None = None

    def import_enrollments(self, values: list[dict[str, object]]) -> dict[str, int]:
        self.received = values
        return {"created": 1, "existing": 0, "total": 1}


class _ScheduleImporter:
    def __init__(self, courses: _CourseImporter) -> None:
        self._courses = courses
        self.received: list[dict[str, object]] | None = None
        self.user_id: str | None = None

    def import_enrollments(
        self,
        values: list[dict[str, object]],
        *,
        user_id: str,
        on_schedules_imported=None,
    ) -> dict[str, int]:
        assert self._courses.received is values
        assert user_id == "user"
        self.received = values
        self.user_id = user_id
        if on_schedules_imported is not None:
            on_schedules_imported({"ele028": [{"weekday": 1, "start_minutes": 450}]})
        return {
            "total": 1,
            "updated": 1,
            "unchanged": 0,
            "conflicts": 0,
            "missing_courses": 0,
            "meetings_imported": 1,
            "pendencies_created": 0,
        }


class _DateImporter:
    def __init__(self, schedules: _ScheduleImporter) -> None:
        self._schedules = schedules
        self.called = False

    def import_dates(self, user_id: str, *, now: int) -> dict[str, int]:
        assert self._schedules.received is not None
        assert (user_id, now) == ("user", 10)
        self.called = True
        return {
            "total": 2,
            "matched": 1,
            "unmatched": 1,
            "created": 1,
            "updated": 0,
            "unchanged": 0,
        }


def _service(
    now: datetime,
    *,
    sessions: _Sessions | None = None,
    enrollments: _Enrollments | None = None,
) -> tuple[
    UFMGSyncService, _Sessions, _Enrollments, _CourseImporter, _ScheduleImporter, _DateImporter
]:
    session_store = sessions or _Sessions(UFMGSession("private-token", 1, 99))
    client = enrollments or _Enrollments([_enrollment()])
    courses = _CourseImporter()
    schedules = _ScheduleImporter(courses)
    dates = _DateImporter(schedules)
    return (
        UFMGSyncService(
            session_store,
            client,
            courses,
            schedules,
            dates,
            clock=lambda: now,
        ),
        session_store,
        client,
        courses,
        schedules,
        dates,
    )


def test_sync_fetches_once_and_reuses_the_snapshot_for_every_stage() -> None:
    service, _, client, courses, schedules, dates = _service(datetime(2026, 8, 10, 12, tzinfo=UTC))

    result = service.sync("user", now=10)

    assert client.calls == 1
    assert courses.received is schedules.received
    assert schedules.user_id == "user"
    assert dates.called
    assert result == {
        "courses": {"created": 1, "existing": 0, "total": 1},
        "schedules": {
            "total": 1,
            "updated": 1,
            "unchanged": 0,
            "conflicts": 0,
            "missing_courses": 0,
            "meetings_imported": 1,
            "pendencies_created": 0,
        },
        "dates": {
            "total": 2,
            "matched": 1,
            "unmatched": 1,
            "created": 1,
            "updated": 0,
            "unchanged": 0,
        },
        "checked_at": "2026-08-10T12:00:00Z",
        "next_automatic_sync_at": "2026-08-11T12:00:00Z",
    }


def test_siga_sync_fetches_once_without_contacting_moodle() -> None:
    service, _, client, courses, schedules, dates = _service(datetime(2026, 8, 10, 12, tzinfo=UTC))

    result = service.sync_siga("user", now=10)

    assert client.calls == 1
    assert courses.received is schedules.received
    assert not dates.called
    assert result == {
        "courses": {"created": 1, "existing": 0, "total": 1},
        "schedules": {
            "total": 1,
            "updated": 1,
            "unchanged": 0,
            "conflicts": 0,
            "missing_courses": 0,
            "meetings_imported": 1,
            "pendencies_created": 0,
        },
        "checked_at": "2026-08-10T12:00:00Z",
        "next_automatic_sync_at": "2026-08-11T12:00:00Z",
    }


def test_siga_notifies_after_course_import_and_before_schedule_import() -> None:
    service, _, _, courses, schedules, _ = _service(datetime(2026, 8, 10, 12, tzinfo=UTC))
    order: list[str] = []
    import_courses = courses.import_enrollments
    import_schedules = schedules.import_enrollments

    def record_course_import(values):
        result = import_courses(values)
        order.append("courses")
        return result

    def record_schedule_import(values, *, user_id, on_schedules_imported=None):
        order.append("schedule")
        return import_schedules(
            values, user_id=user_id, on_schedules_imported=on_schedules_imported
        )

    courses.import_enrollments = record_course_import
    schedules.import_enrollments = record_schedule_import

    snapshots: list[dict[str, list[dict[str, object]]]] = []
    service.sync_siga(
        "user",
        now=10,
        on_courses_imported=lambda: order.append("callback"),
        on_schedules_imported=lambda value: (order.append("snapshot"), snapshots.append(value)),
    )

    assert order == ["courses", "callback", "schedule", "snapshot"]
    assert snapshots == [{"ele028": [{"weekday": 1, "start_minutes": 450}]}]


def test_siga_sync_reports_the_duration_of_each_internal_stage() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    ticks = iter([0.0, 0.1, 0.1, 0.7, 0.7, 0.9, 0.9, 1.2])
    service, sessions, client, courses, schedules, dates = _service(
        datetime(2026, 8, 10, 12, tzinfo=UTC)
    )
    service = UFMGSyncService(
        sessions,
        client,
        courses,
        schedules,
        dates,
        clock=lambda: datetime(2026, 8, 10, 12, tzinfo=UTC),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        monotonic=lambda: next(ticks),
    )

    service.sync_siga("user", now=10)

    assert events[:4] == [
        ("academic_sync_stage_completed", {"stage": "ufmg_session_load", "duration_ms": 100}),
        (
            "academic_sync_stage_completed",
            {"stage": "siga_enrollment_fetch", "duration_ms": 600},
        ),
        ("academic_sync_stage_completed", {"stage": "siga_course_import", "duration_ms": 200}),
        (
            "academic_sync_stage_completed",
            {"stage": "siga_schedule_import", "duration_ms": 300},
        ),
    ]
    assert events[4][0] == "academic_sync_lineage"
    expected = {
        "source": "siga_enrollment",
        "dataset": "courses_and_schedule",
        "consumer": "course_repository_and_schedule_repository",
        "enrollment_count": 1,
        "courses_created": 1,
        "courses_updated": 0,
        "courses_unchanged": 0,
        "meetings_imported": 1,
        "schedule_conflicts": 0,
    }
    assert {key: events[4][1][key] for key in expected} == expected
    assert events[4][1]["endpoints"] == [
        "GET https://sistemas.ufmg.br/siga-ws/seam/resource/rest/WsMatriculas"
    ]
    assert (
        "listaObj[0].matriculas[].turma.atividadeAcademica.codigo"
        in events[4][1]["response_fields_used"]
    )
    assert any(
        destination["path"] == "courses/{course_id}/meetings/{meeting_id}"
        for destination in events[4][1]["destinations"]
    )


@pytest.mark.parametrize(
    ("now", "expected"),
    [
        (
            datetime(2026, 10, 13, 12, tzinfo=UTC),
            "2026-12-06T00:00:00Z",
        ),
        (
            datetime(2026, 12, 20, 12, tzinfo=UTC),
            "2026-12-27T12:00:00Z",
        ),
    ],
)
def test_sync_backs_off_after_enrollment_window_and_between_terms(
    now: datetime, expected: str
) -> None:
    service, *_ = _service(now)

    result = service.sync("user", now=10)

    assert result["next_automatic_sync_at"] == expected


def test_sync_requires_a_live_session_and_deletes_a_rejected_one() -> None:
    missing, *_ = _service(datetime(2026, 8, 10, tzinfo=UTC), sessions=_Sessions(None))
    with pytest.raises(UFMGReauthenticationRequired):
        missing.sync("user", now=10)

    sessions = _Sessions(UFMGSession("private-token", 1, 99))
    enrollments = _Enrollments([_enrollment()])
    enrollments.failure = UFMGReauthenticationRequired()
    expired, sessions, *_ = _service(
        datetime(2026, 8, 10, tzinfo=UTC),
        sessions=sessions,
        enrollments=enrollments,
    )

    with pytest.raises(UFMGReauthenticationRequired):
        expired.sync("user", now=10)

    assert sessions.deleted


def test_sync_uses_a_bounded_retry_when_no_enrollment_is_available() -> None:
    service, *_ = _service(
        datetime(2026, 8, 10, 12, tzinfo=UTC),
        enrollments=_Enrollments([]),
    )

    result = service.sync("user", now=10)

    assert result["next_automatic_sync_at"] == "2026-08-17T12:00:00Z"


@pytest.mark.parametrize("value", [None, 1, "2026-08-03T00:00:00"])
def test_sync_rejects_untrusted_or_timezone_free_dates(value: object) -> None:
    with pytest.raises(ValueError, match="invalid enrollment date"):
        _date(value)


class _StudyPlan:
    def __init__(self) -> None:
        self.calls: list[tuple[str, list[dict[str, object]], str]] = []
        self.release = threading.Event()

    def capture(self, token, enrollments, *, captured_at) -> bool:
        self.release.wait(5)
        self.calls.append((token, enrollments, captured_at))
        return False


def _with_study_plan(
    study_plan: _StudyPlan,
) -> tuple[UFMGSyncService, _CourseImporter]:
    sessions = _Sessions(UFMGSession("private-token", 1, 99))
    client = _Enrollments([_enrollment()])
    courses = _CourseImporter()
    schedules = _ScheduleImporter(courses)
    service = UFMGSyncService(
        sessions,
        client,
        courses,
        schedules,
        _DateImporter(schedules),
        clock=lambda: datetime(2026, 8, 10, 12, tzinfo=UTC),
        study_plan=study_plan,
    )
    return service, courses


def test_siga_refresh_reads_the_study_plan_in_parallel_and_waits_for_it() -> None:
    study_plan = _StudyPlan()
    service, courses = _with_study_plan(study_plan)
    import_courses = courses.import_enrollments

    def courses_while_plan_runs(values):
        # The plan capture is still blocked here: imports do not wait for it.
        assert study_plan.calls == []
        study_plan.release.set()
        return import_courses(values)

    courses.import_enrollments = courses_while_plan_runs

    result = service.sync_siga("user", now=10)
    # sync_siga returns without waiting; the unified sync joins at its end.
    service.join_side_work()
    service.join_side_work()  # idempotent once drained

    assert study_plan.calls == [("private-token", [_enrollment()], "2026-08-10T12:00:00Z")]
    assert set(result) == {"courses", "schedules", "checked_at", "next_automatic_sync_at"}


def test_study_plan_is_joined_even_when_an_import_fails() -> None:
    study_plan = _StudyPlan()
    study_plan.release.set()
    service, courses = _with_study_plan(study_plan)

    def broken(values):
        raise ValueError("invalid")

    courses.import_enrollments = broken

    with pytest.raises(ValueError):
        service.sync_siga("user", now=10)
    service.join_side_work()
    assert len(study_plan.calls) == 1


def test_siga_refresh_reads_the_diario_grades_in_parallel_with_the_study_plan() -> None:
    study_plan = _StudyPlan()
    study_plan.release.set()
    diario = _StudyPlan()
    diario.release.set()
    sessions = _Sessions(UFMGSession("private-token", 1, 99))
    courses = _CourseImporter()
    schedules = _ScheduleImporter(courses)
    service = UFMGSyncService(
        sessions,
        _Enrollments([_enrollment()]),
        courses,
        schedules,
        _DateImporter(schedules),
        clock=lambda: datetime(2026, 8, 10, 12, tzinfo=UTC),
        study_plan=study_plan,
        diario_grades=diario,
    )

    result = service.sync_siga("user", now=10)
    service.join_side_work()

    expected = ("private-token", [_enrollment()], "2026-08-10T12:00:00Z")
    assert study_plan.calls == [expected]
    assert diario.calls == [expected]
    assert set(result) == {"courses", "schedules", "checked_at", "next_automatic_sync_at"}
