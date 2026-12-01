import json
from collections.abc import Iterable, Mapping
from hashlib import sha256
from typing import Any

import pytest

from course_service import InvalidCourse
from diario_grade_snapshot import (
    GRADE_SOURCE,
    MAX_ASSESSMENTS_JSON_BYTES,
    DiarioGradeSnapshotRepository,
    DiarioGradeSnapshotService,
    InvalidDiarioSnapshot,
    _course_ids,
    _registros,
    build_update,
)
from diario_grades import DiarioUnavailable, InvalidDiarioResponse

CAPTURED = "2026-12-01T12:00:00Z"


def assessment(grade: object = 85.0) -> dict[str, object]:
    return {
        "order": 1,
        "name": "Prova 1",
        "date_iso": "2026-11-20T14:00:00",
        "max_value": 100.0,
        "weight": 2.0,
        "type": "Prova",
        "grade": grade,
        "public": True,
    }


def course(
    *,
    code: str = "ELE065",
    term: str = "2026-2",
    assessments: object = None,
    situation: object = None,
    faltas: object = 4,
    freq: object = 0.25,
) -> dict[str, object]:
    return {
        "code": code,
        "term": term,
        "assessments": [assessment()] if assessments is None else assessments,
        "final_situation": {"code": "1", "description": "APROVADO"}
        if situation is None
        else situation,
        "total_faltas": faltas,
        "absence_fraction": freq,
        "grade_public": True,
        "assessment_public": True,
    }


def enrollment(code: str = "ELE065", registro: object = "2021043210") -> dict[str, object]:
    return {"code": code, "name": "Circuitos", "term": "2026-2", "numero_do_registro": registro}


class _Firestore:
    def __init__(self, failing: set[str] | None = None) -> None:
        self.failing = failing or set()
        self.patches: list[tuple[tuple[str, ...], Mapping[str, Any]]] = []

    def patch_user_document(self, *segments: str, fields: Mapping[str, Any]) -> dict[str, Any]:
        if segments[1] in self.failing:
            raise PermissionError("rejected")
        self.patches.append((segments, fields))
        return {}


class _Client:
    def __init__(
        self, courses: list[dict[str, object]] | None = None, error: Exception | None = None
    ):
        self._courses = courses if courses is not None else [course()]
        self._error = error
        self.requests = 3
        self.response_bytes = 123
        self.calls: list[tuple[str, list[str]]] = []

    def fetch(self, token: str, *, registros: Iterable[str]) -> list[dict[str, object]]:
        self.calls.append((token, list(registros)))
        if self._error is not None:
            raise self._error
        return self._courses


# ------------------------------------------------------------------- build_update


def test_build_update_encodes_a_full_course() -> None:
    path, fields = build_update("ufmg-2026-2-ele065", course(), captured_at=CAPTURED)
    assert path == ("courses", "ufmg-2026-2-ele065", "gradeSnapshots", GRADE_SOURCE)
    encoded = json.dumps(
        {"assessments": [assessment()]}, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )
    assert fields["schemaVersion"] == {"integerValue": "1"}
    assert fields["term"] == {"stringValue": "2026-2"}
    assert fields["capturedAt"] == {"timestampValue": CAPTURED}
    assert fields["assessmentsJson"] == {"stringValue": encoded}
    assert fields["assessmentsHash"] == {"stringValue": sha256(encoded.encode()).hexdigest()}
    assert fields["finalSituationCode"] == {"stringValue": "1"}
    assert fields["finalSituationDescription"] == {"stringValue": "APROVADO"}
    assert fields["totalFaltas"] == {"integerValue": "4"}
    assert fields["absenceFraction"] == {"doubleValue": 0.25}


def test_build_update_defaults_absent_optional_fields() -> None:
    _, fields = build_update(
        "ufmg-2026-2-ele065",
        course(situation=None, faltas="x", freq=None) | {"final_situation": None},
        captured_at=CAPTURED,
    )
    assert fields["finalSituationCode"] == {"nullValue": None}
    assert fields["finalSituationDescription"] == {"nullValue": None}
    assert fields["totalFaltas"] == {"nullValue": None}
    assert fields["absenceFraction"] == {"nullValue": None}


def test_build_update_rejects_values_outside_the_contract() -> None:
    with pytest.raises(InvalidCourse):
        build_update("bad/id", course(), captured_at=CAPTURED)
    with pytest.raises(InvalidDiarioSnapshot):
        build_update("ufmg-2026-2-ele065", course(term="2026-3"), captured_at=CAPTURED)
    with pytest.raises(InvalidDiarioSnapshot):
        build_update("ufmg-2026-2-ele065", course(assessments="not-a-list"), captured_at=CAPTURED)
    oversized = [assessment(grade=float(i)) for i in range(5000)]
    with pytest.raises(InvalidDiarioSnapshot):
        build_update("ufmg-2026-2-ele065", course(assessments=oversized), captured_at=CAPTURED)
    assert len(
        json.dumps({"assessments": oversized}, separators=(",", ":"))
    ) > MAX_ASSESSMENTS_JSON_BYTES


# ---------------------------------------------------------------------- repository


def test_repository_saves_each_course_and_reports_failures() -> None:
    store = _Firestore(failing={"ufmg-2026-2-mat001"})
    repository = DiarioGradeSnapshotRepository(store)
    failures = repository.save_batch(
        [("ufmg-2026-2-ele065", course()), ("ufmg-2026-2-mat001", course(code="MAT001"))],
        captured_at=CAPTURED,
    )
    assert failures == {"ufmg-2026-2-mat001": "PermissionError"}
    assert [segments[1] for segments, _ in store.patches] == ["ufmg-2026-2-ele065"]


def test_repository_rejects_duplicate_courses() -> None:
    repository = DiarioGradeSnapshotRepository(_Firestore())
    with pytest.raises(InvalidDiarioSnapshot):
        repository.save_batch(
            [("ufmg-2026-2-ele065", course()), ("ufmg-2026-2-ele065", course())],
            captured_at=CAPTURED,
        )


# ------------------------------------------------------------------------- service


def _service(
    store: _Firestore, client: _Client, telemetry: list[tuple[str, dict[str, object]]] | None = None
) -> DiarioGradeSnapshotService:
    return DiarioGradeSnapshotService(
        client,
        DiarioGradeSnapshotRepository(store),
        telemetry=None if telemetry is None else (lambda e, f: telemetry.append((e, dict(f)))),
    )


def test_service_captures_and_matches_by_code_and_term() -> None:
    store = _Firestore()
    client = _Client([course(code="ELE065"), course(code="MAT999")])
    events: list[tuple[str, dict[str, object]]] = []

    ok = _service(store, client, events).capture(
        "token", [enrollment("ELE065"), enrollment("LA631")], captured_at=CAPTURED
    )

    assert ok is True
    assert client.calls == [("token", ["2021043210"])]
    # Only the enrolled course is written; MAT999 has no local course.
    assert [segments[1] for segments, _ in store.patches] == ["ufmg-2026-2-ele065"]
    event = dict(events[-1][1])
    assert events[-1][0] == "diario_grade_snapshot_completed"
    assert event["outcome"] == "succeeded"
    assert event["course_count"] == 2
    assert event["assessment_count"] == 2
    assert event["graded_count"] == 2
    assert event["matched_count"] == 1
    assert event["failed_count"] == 0
    assert event["request_count"] == 3
    assert event["response_bytes"] == 123
    assert "APROVADO" not in str(event) and "2021043210" not in str(event)


def test_service_skipped_without_a_registration() -> None:
    store = _Firestore()
    client = _Client()
    events: list[tuple[str, dict[str, object]]] = []

    ok = _service(store, client, events).capture(
        "token", [enrollment(registro="not-a-number")], captured_at=CAPTURED
    )

    assert ok is False
    assert client.calls == []
    assert store.patches == []
    assert events[-1][1]["outcome"] == "skipped"
    assert events[-1][1]["reason"] == "no_registro"


def test_service_keeps_snapshots_when_the_read_is_unavailable() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = _Client(error=DiarioUnavailable("http_error", upstream_status=503))
    ok = _service(_Firestore(), client, events).capture(
        "token", [enrollment()], captured_at=CAPTURED
    )
    assert ok is False
    assert events[-1][1]["reason"] == "http_error"
    assert events[-1][1]["status_code"] == 503


def test_service_reports_a_parse_error() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = _Client(error=InvalidDiarioResponse("unexpected_payload"))
    ok = _service(_Firestore(), client, events).capture(
        "token", [enrollment()], captured_at=CAPTURED
    )
    assert ok is False
    assert events[-1][1]["outcome"] == "parse_error"
    assert events[-1][1]["reason"] == "unexpected_payload"


def test_service_swallows_unexpected_errors() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = _Client(error=ValueError("boom"))
    ok = _service(_Firestore(), client, events).capture(
        "token", [enrollment()], captured_at=CAPTURED
    )
    assert ok is False
    assert events[-1][1]["reason"] == "ValueError"


def test_service_reports_failed_saves() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    store = _Firestore(failing={"ufmg-2026-2-ele065"})
    ok = _service(store, _Client([course(code="ELE065")]), events).capture(
        "token", [enrollment("ELE065")], captured_at=CAPTURED
    )
    assert ok is True  # a failed course never fails the whole capture
    assert events[-1][1]["matched_count"] == 0
    assert events[-1][1]["failed_count"] == 1


# --------------------------------------------------------------------------- helpers


def test_registros_are_validated_and_deduplicated() -> None:
    assert _registros(
        [
            enrollment(registro="2021043210"),
            enrollment(registro="2021043210"),
            enrollment(registro=42),
        ]
    ) == ["2021043210"]


def test_course_ids_skip_bad_codes_and_terms() -> None:
    mapping = _course_ids(
        [
            {"code": "DIG-ELE065", "term": "2026-2"},
            {"code": "!!", "term": "2026-2"},
            {"code": "MAT001", "term": 2026},
            {"code": "ELE065", "term": "2026-2"},  # duplicate normalized key -> first wins
        ]
    )
    assert mapping == {("ELE065", "2026-2"): "ufmg-2026-2-dig-ele065"}
