from datetime import UTC, datetime

import pytest

from teaching_plan_reconciliation import (
    InvalidTeachingPlanReconciliation,
    _occurrence,
    _source_occurrence_exclusion,
    reconcile_teaching_plan_schedule,
)

NOW = datetime(2026, 10, 24, 12, tzinfo=UTC)


def _row(day: str, start: str = "19:00", end: str = "20:40") -> dict[str, object]:
    return {
        "sequence": 1,
        "occurrence_key": f"{day}T{start}-{end}",
        "date": day,
        "weekday": "Seg",
        "lesson_count": 2,
        "starts_at": start,
        "ends_at": end,
        "kind": "Teórica",
        "subject": "Polimorfismo",
    }


def _session(
    identifier: str,
    starts_at: str,
    ends_at: str,
    *,
    attendance: str | None = None,
) -> dict[str, object]:
    return {
        "id": identifier,
        "starts_at": starts_at,
        "ends_at": ends_at,
        "lesson_count": 2,
        "call_count": 1,
        "first_ping": None,
        "second_ping": None,
        "attendance_status": attendance,
        "absences": 0 if attendance else None,
        "calendar_status": "scheduled",
        "assessment_title": None,
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }


def test_preview_matches_exact_occurrence_without_writes() -> None:
    result = reconcile_teaching_plan_schedule(
        [_row("2026-08-10")],
        [_session("manual", "2026-08-10T22:00:00Z", "2026-08-10T23:40:00Z")],
        now=NOW,
    )

    assert result.counts["matched"] == 1
    assert result.counts["missing"] == 0
    assert result.counts["conflicting"] == 0
    assert result.creates == ()
    assert result.conflicts == ()


def test_preview_creates_only_a_truly_missing_occurrence() -> None:
    result = reconcile_teaching_plan_schedule([_row("2026-08-10")], [], now=NOW)

    assert result.counts["matched"] == 0
    assert result.counts["missing"] == 1
    assert result.counts["conflicting"] == 0
    assert result.creates[0]["id"] == "2026-08-10--diario-1900-2040"
    assert result.creates[0]["starts_at"] == "2026-08-10T22:00:00Z"
    assert result.creates[0]["ends_at"] == "2026-08-10T23:40:00Z"
    assert result.creates[0]["attendance_status"] is None


def test_preview_imports_occurrence_outside_weekly_schedule_as_makeup() -> None:
    friday = {
        "id": "friday-1900",
        "weekday": 5,
        "start_minutes": 19 * 60,
        "end_minutes": 20 * 60 + 40,
        "lesson_count": 2,
        "call_count": 1,
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }
    result = reconcile_teaching_plan_schedule(
        [_row("2026-11-22"), _row("2026-11-23")],
        [],
        meetings=[friday],
        now=NOW,
    )

    assert len(result.creates) == 2
    assert all(item["calendar_status"] == "makeup" for item in result.creates)
    assert all(item["attendance_status"] is None for item in result.creates)
    assert result.counts["outside_schedule"] == 2
    assert {item["action"] for item in result.changes} == {"create_makeup"}
    assert result.excluded == ()


def test_preview_classifies_existing_outside_schedule_import_as_makeup() -> None:
    friday = {
        "id": "friday-1900",
        "weekday": 5,
        "start_minutes": 1140,
        "end_minutes": 1240,
        "lesson_count": 2,
        "call_count": 1,
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }
    imported = _session(
        "2026-11-23--diario-1900-2040",
        "2026-11-23T22:00:00Z",
        "2026-11-23T23:40:00Z",
    )
    result = reconcile_teaching_plan_schedule(
        [_row("2026-11-23")], [imported], meetings=[friday], now=NOW
    )

    assert result.delete_ids == ()
    assert result.updates[0]["id"] == "2026-11-23--diario-1900-2040"
    assert result.updates[0]["calendar_status"] == "makeup"
    assert result.changes[0]["action"] == "classify_as_makeup"
    assert result.counts["outside_schedule"] == 1
    protected = {**imported, "attendance_status": "presente", "absences": 0}
    preserved = reconcile_teaching_plan_schedule(
        [_row("2026-11-23")], [protected], meetings=[friday], now=NOW
    )
    assert preserved.delete_ids == ()
    assert preserved.updates[0]["calendar_status"] == "makeup"
    assert preserved.updates[0]["attendance_status"] == "presente"
    assert preserved.updates[0]["absences"] == 0


def test_outside_schedule_occurrence_never_overwrites_an_overlapping_session() -> None:
    friday = {
        "id": "friday-1900",
        "weekday": 5,
        "start_minutes": 1140,
        "end_minutes": 1240,
        "lesson_count": 2,
        "call_count": 1,
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }
    overlapping = _session(
        "manual-1930", "2026-11-23T22:30:00Z", "2026-11-24T00:10:00Z", attendance="presente"
    )
    already_makeup = {
        **_session("2026-11-24--diario-1900-2040", "2026-11-24T22:00:00Z", "2026-11-24T23:40:00Z"),
        "calendar_status": "makeup",
    }

    result = reconcile_teaching_plan_schedule(
        [_row("2026-11-23"), _row("2026-11-24")],
        [overlapping, already_makeup],
        meetings=[friday],
        now=NOW,
    )

    assert result.creates == ()
    assert result.updates == ()
    assert result.conflicts == (
        {
            "occurrence_key": "2026-11-23T19:00-20:40",
            "reason": "overlapping_session",
            "existing_session_ids": ["manual-1930"],
        },
    )
    assert result.counts["matched"] == 1
    assert result.counts["outside_schedule"] == 2


def test_preview_describes_each_proposed_calendar_change() -> None:
    monday = {
        "id": "monday-1900",
        "weekday": 1,
        "start_minutes": 19 * 60,
        "end_minutes": 20 * 60 + 40,
        "lesson_count": 2,
        "call_count": 2,
        "created_at": "2026-08-01T12:00:00Z",
        "updated_at": "2026-08-01T12:00:00Z",
    }
    result = reconcile_teaching_plan_schedule([_row("2026-08-10")], [], meetings=[monday], now=NOW)

    assert result.creates[0]["call_count"] == 2
    assert result.changes == (
        {
            "action": "create_session",
            "occurrence_key": "2026-08-10T19:00-20:40",
            "date": "2026-08-10",
            "starts_at": "19:00",
            "ends_at": "20:40",
            "subject": "Polimorfismo",
        },
    )


def test_preview_reports_overlap_and_never_overwrites_attendance() -> None:
    existing = _session(
        "existing",
        "2026-08-10T22:30:00Z",
        "2026-08-11T00:10:00Z",
        attendance="presente",
    )

    result = reconcile_teaching_plan_schedule([_row("2026-08-10")], [existing], now=NOW)

    assert result.counts["matched"] == 0
    assert result.counts["missing"] == 0
    assert result.counts["conflicting"] == 1
    assert result.creates == ()
    assert result.conflicts == (
        {
            "occurrence_key": "2026-08-10T19:00-20:40",
            "reason": "overlapping_session",
            "existing_session_ids": ["existing"],
        },
    )
    assert existing["attendance_status"] == "presente"


def test_preview_is_idempotent_after_applying_its_create() -> None:
    first = reconcile_teaching_plan_schedule([_row("2026-08-10")], [], now=NOW)
    second = reconcile_teaching_plan_schedule([_row("2026-08-10")], list(first.creates), now=NOW)

    assert second.counts["matched"] == 1
    assert second.counts["missing"] == 0
    assert second.counts["conflicting"] == 0
    assert second.creates == ()


def test_reconciliation_links_assessment_to_matching_existing_session() -> None:
    existing = _session("existing", "2026-08-10T22:00:00Z", "2026-08-10T23:40:00Z")
    result = reconcile_teaching_plan_schedule(
        [_row("2026-08-10")],
        [existing],
        assessments=[
            {
                "code": "AV1",
                "kind": "PROVA",
                "title": "Primeira prova",
                "scheduled_at": "2026-08-10T19:30:00-03:00",
                "location": "Sala 1",
                "value": "30.00",
                "weight": "1.00",
            }
        ],
        now=NOW,
    )

    assert result.updates[0]["id"] == "existing"
    assert result.updates[0]["assessment_title"] == "Primeira prova"
    assert result.updates[0]["attendance_status"] is None
    assert result.counts["assessments_linked"] == 1


def test_reconciliation_preserves_divergent_manual_assessment() -> None:
    existing = _session("existing", "2026-08-10T22:00:00Z", "2026-08-10T23:40:00Z")
    existing["assessment_title"] = "Título corrigido"
    result = reconcile_teaching_plan_schedule(
        [_row("2026-08-10")],
        [existing],
        assessments=[
            {
                "code": "AV1",
                "kind": "PROVA",
                "title": "Primeira prova",
                "scheduled_at": "2026-08-10T19:30:00-03:00",
                "location": "Sala 1",
                "value": "30.00",
                "weight": "1.00",
            }
        ],
        now=NOW,
    )

    assert result.updates == ()
    assert result.counts["assessment_conflicts"] == 1
    assert result.conflicts[-1]["reason"] == "assessment_title_mismatch"


def test_reconciliation_keeps_equal_assessment_and_links_new_session() -> None:
    assessment = {
        "title": "Primeira prova",
        "scheduled_at": "2026-08-10T19:30:00-03:00",
    }
    existing = _session("existing", "2026-08-10T22:00:00Z", "2026-08-10T23:40:00Z")
    existing["assessment_title"] = "Primeira prova"
    equal = reconcile_teaching_plan_schedule(
        [_row("2026-08-10")], [existing], assessments=[assessment], now=NOW
    )
    created = reconcile_teaching_plan_schedule(
        [_row("2026-08-10")], [], assessments=[assessment], now=NOW
    )

    assert equal.updates == ()
    assert equal.counts["assessment_conflicts"] == 0
    assert created.creates[0]["assessment_title"] == "Primeira prova"
    assert created.counts["assessments_linked"] == 1


@pytest.mark.parametrize(
    "assessments",
    ["invalid", [1], [{}], [{"title": "Prova", "scheduled_at": "invalid"}]],
)
def test_reconciliation_rejects_invalid_assessments(assessments: object) -> None:
    with pytest.raises(InvalidTeachingPlanReconciliation, match="assessment"):
        reconcile_teaching_plan_schedule([_row("2026-08-10")], [], assessments=assessments, now=NOW)


def test_reconciliation_leaves_assessment_outside_class_as_standalone() -> None:
    result = reconcile_teaching_plan_schedule(
        [_row("2026-08-10")],
        [],
        assessments=[
            {
                "title": "Trabalho",
                "scheduled_at": "2026-08-11T19:30:00-03:00",
            }
        ],
        now=NOW,
    )

    assert result.creates[0]["assessment_title"] is None
    assert result.counts["assessments_linked"] == 0


def test_reconciliation_rejects_invalid_saved_sessions_and_clock() -> None:
    invalid = _session("broken", "2026-08-10T22:00:00Z", "2026-08-10T23:40:00Z")
    invalid.pop("first_ping")
    with pytest.raises(InvalidTeachingPlanReconciliation, match="invalid saved session"):
        reconcile_teaching_plan_schedule([], [invalid], now=NOW)
    with pytest.raises(InvalidTeachingPlanReconciliation, match="invalid clock"):
        reconcile_teaching_plan_schedule([], [], now=datetime(2026, 10, 24, 12))
    with pytest.raises(InvalidTeachingPlanReconciliation, match="invalid saved meeting"):
        reconcile_teaching_plan_schedule([], [], meetings=[{}], now=NOW)


@pytest.mark.parametrize(
    "schedule",
    [
        "invalid",
        [_row("2026-08-10")] * 451,
        [{}],
        [{**_row("2026-08-10"), "occurrence_key": "wrong"}],
        [{**_row("2019-08-10"), "occurrence_key": "2019-08-10T19:00-20:40"}],
    ],
)
def test_reconciliation_rejects_invalid_occurrences(schedule: object) -> None:
    with pytest.raises(InvalidTeachingPlanReconciliation):
        reconcile_teaching_plan_schedule(schedule, [], now=NOW)


def test_reconciliation_skips_unrepresentable_source_rows_but_keeps_valid_dates() -> None:
    valid = _row("2026-08-10")
    unsupported = {**_row("2026-08-11"), "lesson_count": 3}
    mismatched = {
        **_row("2026-08-12", end="20:00"),
        "occurrence_key": "2026-08-12T19:00-20:00",
    }

    result = reconcile_teaching_plan_schedule([valid, unsupported, mismatched], [], now=NOW)

    assert [item["id"] for item in result.creates] == ["2026-08-10--diario-1900-2040"]
    assert [item["reason"] for item in result.excluded] == [
        "unsupported_lesson_count",
        "duration_does_not_match_lesson_count",
    ]
    assert result.excluded[0]["lesson_count"] == 3


def test_occurrence_validation_rejects_unsupported_count_and_duration() -> None:
    unsupported = {**_row("2026-08-11"), "lesson_count": 3}
    mismatched = {**_row("2026-08-12"), "lesson_count": 1}

    with pytest.raises(InvalidTeachingPlanReconciliation, match="unsupported_lesson_count"):
        _occurrence(unsupported, NOW)
    with pytest.raises(InvalidTeachingPlanReconciliation, match="lesson_duration_mismatch"):
        _occurrence(mismatched, NOW)

    unsupported_type = {**_row("2026-08-13"), "lesson_count": 2.0}
    with pytest.raises(InvalidTeachingPlanReconciliation) as error:
        _occurrence(unsupported_type, NOW)
    assert error.value.details["lesson_count"] is None


def test_source_exclusion_leaves_malformed_rows_to_strict_validation() -> None:
    invalid_count = {**_row("2026-08-11"), "lesson_count": 2.0}
    invalid_clock = {**_row("2026-08-12"), "starts_at": "not-a-time"}

    assert _source_occurrence_exclusion(invalid_count) is None
    assert _source_occurrence_exclusion(invalid_clock) is None


def test_reconciliation_rejects_duplicate_occurrence_keys() -> None:
    with pytest.raises(InvalidTeachingPlanReconciliation, match="duplicate"):
        reconcile_teaching_plan_schedule([_row("2026-08-10"), _row("2026-08-10")], [], now=NOW)


def test_workload_validates_lesson_units_without_generating_sessions() -> None:
    scheduled = _session("scheduled", "2026-08-10T22:00:00Z", "2026-08-10T23:40:00Z")
    no_call = {
        **_session("no-call", "2026-08-17T22:00:00Z", "2026-08-17T23:40:00Z"),
        "calendar_status": "no_call",
    }
    makeup = {
        **_session("makeup", "2026-08-24T22:00:00Z", "2026-08-24T23:40:00Z"),
        "calendar_status": "makeup",
    }
    cancelled = {
        **_session("cancelled", "2026-08-31T22:00:00Z", "2026-08-31T23:40:00Z"),
        "calendar_status": "cancelled",
    }
    holiday = {
        **_session("holiday", "2026-09-07T22:00:00Z", "2026-09-07T23:40:00Z"),
        "calendar_status": "holiday",
    }

    result = reconcile_teaching_plan_schedule(
        [],
        [scheduled, no_call, makeup, cancelled, holiday],
        workload=6,
        now=NOW,
    )

    assert result.creates == ()
    assert result.workload_validation == {
        "status": "aligned",
        "expected_lesson_units": 6,
        "actual_lesson_units": 6,
        "difference_lesson_units": 0,
        "expected_typical_meetings": 3,
        "active_encounters": 3,
        "excluded_encounters": 2,
        "scheduled_lesson_units": 2,
        "no_call_lesson_units": 2,
        "makeup_lesson_units": 2,
    }


@pytest.mark.parametrize(
    ("workload", "session_total", "status", "difference"),
    [(30, 14, "below_expected", -2), (60, 31, "above_expected", 2)],
)
def test_workload_reports_30_and_60_hour_divergences_without_mutation(
    workload: int, session_total: int, status: str, difference: int
) -> None:
    sessions = [
        _session(
            f"session-{index}",
            f"2026-08-{index + 1:02d}T22:00:00Z",
            f"2026-08-{index + 1:02d}T23:40:00Z",
        )
        for index in range(session_total)
    ]

    result = reconcile_teaching_plan_schedule([], sessions, workload=workload, now=NOW)

    assert result.creates == ()
    assert result.delete_ids == ()
    assert result.workload_validation["status"] == status
    assert result.workload_validation["difference_lesson_units"] == difference
    assert result.workload_validation["expected_typical_meetings"] == workload // 2


def test_workload_rejects_invalid_unit_total() -> None:
    with pytest.raises(InvalidTeachingPlanReconciliation, match="workload"):
        reconcile_teaching_plan_schedule([], [], workload=0, now=NOW)
