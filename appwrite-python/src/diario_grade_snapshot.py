"""Persist the Diário de Classe per-assessment grades as a per-course snapshot.

Diário de Classe mobile API, authorized by UFMG/DTI per Edu's in-thread
statement on 2026-12-01; the app reads the student's own grades with their own
SSO (LtpaToken2) session. Read-only (GET only).

One best-effort capture on the SIGA refresh path writes
``courses/{courseId}/gradeSnapshots/diario`` for every enrolled course the
Diário reports.  Each course is isolated: a Diário course that fails to save
keeps its previous snapshot, and a failed whole read keeps every snapshot.  The
capture never raises and reports counts only -- never a grade, a name or the
registration number.
"""

import json
import re
from collections.abc import Callable, Iterable, Mapping
from hashlib import sha256
from time import perf_counter
from typing import Any, Protocol

from course_repository import validate_course_id
from diario_grades import (
    DiarioUnavailable,
    InvalidDiarioResponse,
    normalize_code,
)
from sync_timing import Telemetry, _emit

GRADE_SOURCE = "diario"
MAX_ASSESSMENTS_JSON_BYTES = 100_000
_TERM = re.compile(r"20[2-9][0-9]-[12]")
_REGISTRO = re.compile(r"[0-9]{1,20}")


class InvalidDiarioSnapshot(Exception):
    """A Diário snapshot would violate the stored contract."""


class _Firestore(Protocol):
    def patch_user_document(self, *segments: str, fields: Mapping[str, Any]) -> dict[str, Any]: ...


class _Client(Protocol):
    requests: int
    response_bytes: int

    def fetch(self, token: str, *, registros: Iterable[str]) -> list[dict[str, object]]: ...


class DiarioGradeSnapshotRepository:
    """Write ``courses/{courseId}/gradeSnapshots/diario`` for the verified user."""

    def __init__(self, firestore: _Firestore) -> None:
        self._firestore = firestore

    def save_batch(
        self, snapshots: list[tuple[str, dict[str, object]]], *, captured_at: str
    ) -> dict[str, str]:
        """Persist each course independently; return failures by course id."""

        updates = [
            build_update(course_id, course, captured_at=captured_at)
            for course_id, course in snapshots
        ]
        if len({path[1] for path, _ in updates}) != len(updates):
            raise InvalidDiarioSnapshot("duplicate diario snapshot course")
        failures: dict[str, str] = {}
        for path, fields in updates:
            try:
                self._firestore.patch_user_document(*path, fields=fields)
            except Exception as error:  # noqa: BLE001 - one course never fails another
                failures[path[1]] = type(error).__name__
        return failures


def build_update(
    course_id: str, course: Mapping[str, object], *, captured_at: str
) -> tuple[tuple[str, ...], dict[str, Any]]:
    """Return the Firestore path and typed fields for one course snapshot."""

    identifier = validate_course_id(course_id)
    term = course.get("term")
    if not isinstance(term, str) or _TERM.fullmatch(term) is None:
        raise InvalidDiarioSnapshot("invalid diario snapshot term")
    assessments = course.get("assessments")
    if not isinstance(assessments, list):
        raise InvalidDiarioSnapshot("invalid diario snapshot assessments")
    encoded = json.dumps(
        {"assessments": assessments}, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )
    if len(encoded.encode()) > MAX_ASSESSMENTS_JSON_BYTES:
        raise InvalidDiarioSnapshot("diario snapshot too large")
    situation = course.get("final_situation")
    code = situation.get("code") if isinstance(situation, Mapping) else None
    description = situation.get("description") if isinstance(situation, Mapping) else None
    fields: dict[str, Any] = {
        "schemaVersion": {"integerValue": "1"},
        "term": {"stringValue": term},
        "capturedAt": {"timestampValue": captured_at},
        "assessmentsJson": {"stringValue": encoded},
        "assessmentsHash": {"stringValue": sha256(encoded.encode()).hexdigest()},
        "finalSituationCode": _nullable_string(code),
        "finalSituationDescription": _nullable_string(description),
        "totalFaltas": _nullable_int(course.get("total_faltas")),
        # Fraction of course hours missed (numeroTotalFaltas / cargaHoraria);
        # UFMG fails at >= 0.25. Stored raw (0-1), not an attendance percent.
        "absenceFraction": _nullable_double(course.get("absence_fraction")),
    }
    return ("courses", identifier, "gradeSnapshots", GRADE_SOURCE), fields


def _nullable_string(value: object) -> dict[str, Any]:
    return {"stringValue": value} if isinstance(value, str) else {"nullValue": None}


def _nullable_int(value: object) -> dict[str, Any]:
    return (
        {"integerValue": str(value)}
        if not isinstance(value, bool) and isinstance(value, int)
        else {"nullValue": None}
    )


def _nullable_double(value: object) -> dict[str, Any]:
    return (
        {"doubleValue": float(value)}
        if not isinstance(value, bool) and isinstance(value, int | float)
        else {"nullValue": None}
    )


class _Repository(Protocol):
    def save_batch(
        self, snapshots: list[tuple[str, dict[str, object]]], *, captured_at: str
    ) -> dict[str, str]: ...


class DiarioGradeSnapshotService:
    """Best-effort capture on the SIGA refresh path; ``capture`` never raises."""

    def __init__(
        self,
        client: _Client,
        repository: _Repository,
        *,
        telemetry: Telemetry | None = None,
        clock: Callable[[], float] = perf_counter,
    ) -> None:
        self._client = client
        self._repository = repository
        self._telemetry = telemetry
        self._clock = clock

    def capture(
        self, token: str, enrollments: Iterable[Mapping[str, object]], *, captured_at: str
    ) -> bool:
        started = self._clock()
        outcome = "failed"
        reason = ""
        status: int | None = None
        courses: list[dict[str, object]] = []
        matched = 0
        failed = 0
        try:
            enrolled = list(enrollments)
            registros = _registros(enrolled)
            if not registros:
                outcome, reason = "skipped", "no_registro"
                return False
            courses = self._client.fetch(token, registros=registros)
            course_ids = _course_ids(enrolled)
            snapshots: list[tuple[str, dict[str, object]]] = []
            for course in courses:
                course_id = course_ids.get((str(course.get("code")), str(course.get("term"))))
                if course_id is not None:
                    snapshots.append((course_id, course))
            failures = self._repository.save_batch(snapshots, captured_at=captured_at)
            failed = len(failures)
            matched = len(snapshots) - failed
            outcome = "succeeded"
            return True
        except DiarioUnavailable as error:
            reason, status = error.reason, error.upstream_status
            return False
        except InvalidDiarioResponse as error:
            outcome, reason = "parse_error", error.reason
            return False
        except Exception as error:  # noqa: BLE001 - the sync must never fail here
            reason = type(error).__name__
            return False
        finally:
            assessments = [a for c in courses for a in _list(c.get("assessments"))]
            _emit(
                self._telemetry,
                "diario_grade_snapshot_completed",
                {
                    "host": "sistemas.ufmg.br",
                    "paths": ["WsDiarioAluno", "notaFrequencia"],
                    "outcome": outcome,
                    "reason": reason,
                    "status_code": status,
                    "duration_ms": round((self._clock() - started) * 1_000, 3),
                    "request_count": getattr(self._client, "requests", 0),
                    "response_bytes": getattr(self._client, "response_bytes", 0),
                    "course_count": len(courses),
                    "assessment_count": len(assessments),
                    "graded_count": sum(a.get("grade") is not None for a in assessments),
                    "matched_count": matched,
                    "failed_count": failed,
                    "consumer": "course_hub_grade_summary",
                },
            )


def _registros(enrollments: list[Mapping[str, object]]) -> list[str]:
    registros: list[str] = []
    for enrollment in enrollments:
        value = enrollment.get("numero_do_registro")
        if isinstance(value, str) and _REGISTRO.fullmatch(value) and value not in registros:
            registros.append(value)
    return registros


def _course_ids(enrollments: list[Mapping[str, object]]) -> dict[tuple[str, str], str]:
    """Map each enrolled course's normalized code and term to its courseId."""

    course_ids: dict[tuple[str, str], str] = {}
    for enrollment in enrollments:
        code = enrollment.get("code")
        term = enrollment.get("term")
        normalized = normalize_code(code)
        if normalized is None or not isinstance(term, str):
            continue
        # The SIGA course import writes ``ufmg-{term}-{code.lower()}``.
        course_ids.setdefault((normalized, term), f"ufmg-{term}-{str(code).lower()}")
    return course_ids


def _list(value: object) -> list[Any]:
    return value if isinstance(value, list) else []
