"""Persist Moodle grades per discipline as a best-effort, source-scoped snapshot.

Two Moodle reads feed ``courses/{courseId}/gradeSnapshots/moodle``:

* ``gradereport_overview_get_course_grades`` (one call per sync) gives the
  formatted course total of every enrolled Moodle course (``totals``);
* ``gradereport_user_get_grade_items`` (one call per linked Moodle course)
  gives the visible grade items (``itemsJson``).

Every Moodle course linked to a local discipline stays a separate, labeled
entry: a metaturma grade is never merged into, or averaged with, the canonical
course grade, an ungraded value stays ``None`` instead of becoming zero, and a
failed read or write keeps the previous snapshot.  Totals and items are
written with an update mask, so a failed item read leaves the previously saved
items (and their own capture time) untouched while the totals refresh.
"""

import json
import re
from collections.abc import Mapping
from datetime import UTC, datetime
from hashlib import sha256
from typing import Any, Protocol

from course_repository import validate_course_id
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens
from sync_timing import Telemetry, _emit

GRADE_SOURCE = "moodle"
MAX_GRADE_ITEMS = 6
MAX_ITEMS_JSON_BYTES = 300_000
_MOODLE_COURSE_ID = re.compile(r"[1-9][0-9]{0,9}")
_TERM = re.compile(r"20[2-9][0-9]-[12]")

GradeTotal = tuple[int, str, str | None]
CourseItems = list[dict[str, object]]
Snapshot = tuple[str, str, list[GradeTotal], CourseItems | None]


class InvalidGradeSnapshot(Exception):
    """A grade snapshot would violate the stored contract."""


class _Firestore(Protocol):
    def patch_user_document(
        self,
        *segments: str,
        fields: Mapping[str, Any],
        update_mask: tuple[str, ...] | None = None,
    ) -> dict[str, Any]: ...


class _Client(Protocol):
    def fetch_course_grades(self, *, webservice_token: str, term: str) -> dict[int, str | None]: ...

    def fetch_user_grade_items(
        self, *, webservice_token: str, term: str, course_ids: list[int]
    ) -> dict[int, list[dict[str, object]] | None]: ...


class _Tokens(Protocol):
    def load(self, user_id: str, *, now: int) -> MoodleTokens | None: ...


class MoodleGradeSnapshotRepository:
    """Write ``courses/{courseId}/gradeSnapshots/moodle`` for the verified user."""

    def __init__(self, firestore: _Firestore) -> None:
        self._firestore = firestore

    def save_batch(self, snapshots: list[Snapshot], *, captured_at: int) -> dict[str, str]:
        """Persist each course independently; return failures by course id."""

        updates = [build_update(*snapshot, captured_at=captured_at) for snapshot in snapshots]
        if len({path[1] for path, _ in updates}) != len(updates):
            raise InvalidGradeSnapshot("duplicate grade snapshot course")
        failures: dict[str, str] = {}
        for path, fields in updates:
            try:
                # The mask leaves previously saved items untouched when this
                # sync could only refresh the totals.
                self._firestore.patch_user_document(*path, fields=fields, update_mask=tuple(fields))
            except Exception as error:
                failures[path[1]] = type(error).__name__
        return failures


def build_update(
    course_id: str,
    term: str,
    totals: list[GradeTotal],
    items: CourseItems | None,
    *,
    captured_at: int,
) -> tuple[tuple[str, ...], dict[str, Any]]:
    """Return the Firestore path and typed fields for one course snapshot."""

    identifier = validate_course_id(course_id)
    if _TERM.fullmatch(term) is None:
        raise InvalidGradeSnapshot("invalid grade snapshot term")
    if not 1 <= len(totals) <= MAX_GRADE_ITEMS:
        raise InvalidGradeSnapshot("invalid grade snapshot size")
    if len({moodle_course_id for moodle_course_id, _, _ in totals}) != len(totals):
        raise InvalidGradeSnapshot("duplicate grade snapshot item")
    values: list[dict[str, object]] = []
    for moodle_course_id, origin, grade in totals:
        if (
            type(moodle_course_id) is not int
            or not 1 <= moodle_course_id <= 2_147_483_647
            or origin not in {"canonical", "metaturma"}
            or (grade is not None and (not isinstance(grade, str) or not 1 <= len(grade) <= 64))
        ):
            raise InvalidGradeSnapshot("invalid grade snapshot item")
        values.append(
            {
                "mapValue": {
                    "fields": {
                        "moodleCourseId": {"integerValue": str(moodle_course_id)},
                        "origin": {"stringValue": origin},
                        "grade": {"nullValue": None} if grade is None else {"stringValue": grade},
                    }
                }
            }
        )
    captured = {
        "timestampValue": datetime.fromtimestamp(captured_at, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    }
    fields: dict[str, Any] = {
        "schemaVersion": {"integerValue": "1"},
        "term": {"stringValue": term},
        "totals": {"arrayValue": {"values": values}},
        "capturedAt": captured,
    }
    if items is not None:
        encoded = encode_items(items, totals)
        fields.update(
            itemsJson={"stringValue": encoded},
            itemsHash={"stringValue": sha256(encoded.encode()).hexdigest()},
            itemsCapturedAt=captured,
        )
    return ("courses", identifier, "gradeSnapshots", GRADE_SOURCE), fields


def encode_items(items: CourseItems, totals: list[GradeTotal]) -> str:
    """Encode per-Moodle-course grade items in the same order and labels as totals."""

    expected = [(moodle_course_id, origin) for moodle_course_id, origin, _ in totals]
    actual = [(course.get("moodle_course_id"), course.get("origin")) for course in items]
    if actual != expected or any(
        set(course) != {"moodle_course_id", "origin", "items"}
        or not isinstance(course["items"], list)
        for course in items
    ):
        raise InvalidGradeSnapshot("invalid grade item snapshot")
    encoded = json.dumps(
        {"courses": items}, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )
    if len(encoded.encode()) > MAX_ITEMS_JSON_BYTES:
        raise InvalidGradeSnapshot("grade item snapshot too large")
    return encoded


class _Repository(Protocol):
    def save_batch(self, snapshots: list[Snapshot], *, captured_at: int) -> dict[str, str]: ...


class MoodleGradeSnapshotService:
    """Read Moodle grades once per sync and save them per linked discipline."""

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

    def sync(self, user_id: str, *, now: int, content: dict[str, object] | None) -> dict[str, int]:
        summary = {
            "updated": 0,
            "absent": 0,
            "failed": 0,
            "over_limit": 0,
            "unlinked_moodle_courses": 0,
            "items_updated": 0,
            "items_kept_previous": 0,
        }
        courses = content.get("courses") if isinstance(content, dict) else None
        if not isinstance(courses, list) or any(not isinstance(item, dict) for item in courses):
            self._skipped("discovery_unavailable")
            return summary
        try:
            tokens = self._tokens.load(user_id, now=now)
        except MoodleAuthorizationRequired:
            tokens = None
        if tokens is None:
            self._skipped("moodle_token_unavailable")
            return summary
        linked = moodle_course_links(courses, term=tokens.term)
        if not linked:
            self._skipped("no_linked_courses")
            return summary
        grades = self._client.fetch_course_grades(
            webservice_token=tokens.webservice_token, term=tokens.term
        )
        planned: list[tuple[str, list[GradeTotal]]] = []
        linked_ids: set[int] = set()
        for course_id, links in linked.items():
            linked_ids.update(moodle_course_id for moodle_course_id, _ in links)
            totals: list[GradeTotal] = [
                (moodle_course_id, origin, grades[moodle_course_id])
                for moodle_course_id, origin in links
                if moodle_course_id in grades
            ]
            if not totals:
                # Moodle did not report this course: keep the previous snapshot.
                summary["absent"] += 1
            elif len(totals) > MAX_GRADE_ITEMS:
                summary["over_limit"] += 1
            else:
                planned.append((course_id, totals))
        item_reads, items_reason = self._read_items(tokens, planned)
        snapshots: list[Snapshot] = []
        for course_id, totals in planned:
            items = _course_items(totals, item_reads)
            summary["items_updated" if items is not None else "items_kept_previous"] += 1
            snapshots.append((course_id, tokens.term, totals, items))
        failures = self._repository.save_batch(snapshots, captured_at=now)
        summary["failed"] = len(failures)
        summary["updated"] = len(snapshots) - len(failures)
        summary["unlinked_moodle_courses"] = len(set(grades) - linked_ids)
        saved = [total for _, _, totals, _ in snapshots for total in totals]
        _emit(
            self._telemetry,
            "moodle_grade_snapshot_completed",
            {
                "term": tokens.term,
                "moodle_course_count": len(grades),
                "linked_course_count": len(linked),
                "graded_total_count": sum(grade is not None for _, _, grade in saved),
                "ungraded_total_count": sum(grade is None for _, _, grade in saved),
                "metaturma_total_count": sum(origin == "metaturma" for _, origin, _ in saved),
                "grade_item_count": sum(len(read or []) for read in item_reads.values()),
                "items_reason": items_reason,
                **summary,
                "failure_types": sorted(set(failures.values())),
                "consumer": "course_hub_grade_summary",
            },
        )
        return summary

    def _read_items(
        self, tokens: MoodleTokens, planned: list[tuple[str, list[GradeTotal]]]
    ) -> tuple[dict[int, CourseItems | None], str]:
        course_ids = sorted(
            {moodle_course_id for _, totals in planned for moodle_course_id, _, _ in totals}
        )
        try:
            return (
                self._client.fetch_user_grade_items(
                    webservice_token=tokens.webservice_token,
                    term=tokens.term,
                    course_ids=course_ids,
                ),
                "ok",
            )
        except Exception as error:
            # Totals still refresh; every course keeps its previous items.  A
            # rejected token was already retried once by the renewing client.
            reason = getattr(error, "reason", None)
            return {}, reason if isinstance(reason, str) else type(error).__name__

    def _skipped(self, reason: str) -> None:
        _emit(
            self._telemetry,
            "moodle_grade_snapshot_skipped",
            {"reason": reason, "preserved_existing_data": True},
        )


def _course_items(
    totals: list[GradeTotal], reads: dict[int, CourseItems | None]
) -> CourseItems | None:
    """Items for one discipline, or ``None`` to keep its previous items."""

    items: CourseItems = []
    for moodle_course_id, origin, _ in totals:
        read = reads.get(moodle_course_id)
        if read is None:
            return None
        items.append({"moodle_course_id": moodle_course_id, "origin": origin, "items": read})
    try:
        encode_items(items, totals)
    except InvalidGradeSnapshot:
        return None
    return items


def moodle_course_links(
    courses: list[dict[str, Any]], *, term: str
) -> dict[str, list[tuple[int, str]]]:
    """Map each local course of ``term`` to its canonical and metaturma Moodle ids.

    The canonical id is the course discovery's ``moodle_course_id``; metaturma
    ids come from the discovered material/activity candidates whose origin is
    ``metaturma``.  Every id keeps its own label and is never merged.
    """

    links: dict[str, list[tuple[int, str]]] = {}
    for course in courses:
        course_id = course.get("course_id")
        canonical = course.get("moodle_course_id")
        if (
            course.get("term") != term
            or not isinstance(course_id, str)
            or not isinstance(canonical, str)
            or _MOODLE_COURSE_ID.fullmatch(canonical) is None
            or int(canonical) > 2_147_483_647
        ):
            continue
        canonical_id = int(canonical)
        metaturmas: set[int] = set()
        for key in ("candidates", "activity_candidates"):
            candidates = course.get(key)
            if not isinstance(candidates, list):
                continue
            for candidate in candidates:
                if not isinstance(candidate, dict):
                    continue
                raw = candidate.get("moodle_course_id")
                if (
                    candidate.get("origin") == "metaturma"
                    and isinstance(raw, str)
                    and _MOODLE_COURSE_ID.fullmatch(raw) is not None
                    and int(raw) <= 2_147_483_647
                    and int(raw) != canonical_id
                ):
                    metaturmas.add(int(raw))
        links[course_id] = [(canonical_id, "canonical")] + [
            (moodle_course_id, "metaturma") for moodle_course_id in sorted(metaturmas)
        ]
    return links
