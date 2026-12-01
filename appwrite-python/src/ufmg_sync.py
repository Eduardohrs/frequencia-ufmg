"""Coordinate bounded UFMG synchronization from one enrollment snapshot."""

from collections.abc import Callable, Iterable, Mapping
from datetime import UTC, datetime, timedelta
from threading import Thread
from typing import Protocol

from academic_sync_lineage import SIGA_ENROLLMENT
from credential_lifetime import record_ufmg_session_success
from sync_timing import Telemetry, _emit, timed_stage
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession


class _SessionStore(Protocol):
    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...

    def delete(self, user_id: str) -> None: ...


class _EnrollmentClient(Protocol):
    def fetch(self, token: str) -> list[dict[str, object]]: ...


class _Importer(Protocol):
    def import_enrollments(self, enrollments: list[dict[str, object]]) -> dict[str, int]: ...


class _ScheduleImporter(Protocol):
    def import_enrollments(
        self,
        enrollments: list[dict[str, object]],
        *,
        user_id: str,
        on_schedules_imported: Callable[[dict[str, list[dict[str, object]]]], None] | None = None,
    ) -> dict[str, int]: ...


class _DateImporter(Protocol):
    def import_dates(self, user_id: str, *, now: int) -> dict[str, int]: ...


class _StudyPlanCapture(Protocol):
    def capture(
        self, token: str, enrollments: Iterable[Mapping[str, object]], *, captured_at: str
    ) -> bool: ...


class _DiarioCapture(Protocol):
    def capture(
        self, token: str, enrollments: Iterable[Mapping[str, object]], *, captured_at: str
    ) -> bool: ...


class UFMGSyncService:
    """Run every ready import stage without fetching the same source twice."""

    def __init__(
        self,
        sessions: _SessionStore,
        enrollments: _EnrollmentClient,
        courses: _Importer,
        schedules: _ScheduleImporter,
        dates: _DateImporter,
        *,
        clock: Callable[[], datetime] | None = None,
        telemetry: Telemetry | None = None,
        monotonic: Callable[[], float] | None = None,
        study_plan: _StudyPlanCapture | None = None,
        diario_grades: _DiarioCapture | None = None,
    ) -> None:
        self._sessions = sessions
        self._enrollments = enrollments
        self._courses = courses
        self._schedules = schedules
        self._dates = dates
        self._clock = clock or (lambda: datetime.now(UTC))
        self._telemetry = telemetry
        self._monotonic = monotonic
        self._study_plan = study_plan
        self._diario_grades = diario_grades
        self._side_work: list[Thread] = []

    def join_side_work(self) -> None:
        """Wait for best-effort work started by sync_siga (study plan, Diário)."""

        while self._side_work:
            self._side_work.pop().join()

    def sync(self, user_id: str, *, now: int) -> dict[str, object]:
        result = self.sync_siga(user_id, now=now)
        self.join_side_work()
        result["dates"] = self._dates.import_dates(user_id, now=now)
        return result

    def sync_siga(
        self,
        user_id: str,
        *,
        now: int,
        on_courses_imported: Callable[[], None] | None = None,
        on_schedules_imported: Callable[[dict[str, list[dict[str, object]]]], None] | None = None,
    ) -> dict[str, object]:
        """Synchronize disciplines and schedules from one SIGA snapshot."""

        session = self._timed("ufmg_session_load", lambda: self._sessions.load(user_id, now=now))
        if session is None:
            raise UFMGReauthenticationRequired("UFMG reauthentication required")
        try:
            enrollments = self._timed(
                "siga_enrollment_fetch", lambda: self._enrollments.fetch(session.token)
            )
        except UFMGReauthenticationRequired:
            self._sessions.delete(user_id)
            raise
        record_ufmg_session_success(self._sessions, user_id, session, now=now)

        checked_at = self._clock().astimezone(UTC)
        # The study plan (session 55.5) and the Diário de Classe per-assessment
        # grades are read on the same refresh, in parallel with the imports.
        # Both are best effort: capture() never raises and each is bounded by
        # its own request budget.
        captured_at = _timestamp(checked_at)
        side_work: list[Thread] = []
        for capture, name in (
            (self._study_plan, "siga-study-plan"),
            (self._diario_grades, "siga-diario-grades"),
        ):
            if capture is not None:
                side_work.append(
                    Thread(
                        target=capture.capture,
                        args=(session.token, enrollments),
                        kwargs={"captured_at": captured_at},
                        name=name,
                        daemon=True,
                    )
                )
        for thread in side_work:
            thread.start()
        try:
            course_result = self._timed(
                "siga_course_import", lambda: self._courses.import_enrollments(enrollments)
            )
            if on_courses_imported is not None:
                on_courses_imported()
            schedule_result = self._timed(
                "siga_schedule_import",
                lambda: self._schedules.import_enrollments(
                    enrollments, user_id=user_id, on_schedules_imported=on_schedules_imported
                ),
            )
        finally:
            # Joined by join_side_work() at the end of the whole sync, so a slow
            # SIGA plan page or Diário read never delays Moodle or the teaching
            # plans that wait for this stage.
            self._side_work.extend(side_work)
        _emit(
            self._telemetry,
            "academic_sync_lineage",
            {
                **SIGA_ENROLLMENT,
                "source": "siga_enrollment",
                "dataset": "courses_and_schedule",
                "consumer": "course_repository_and_schedule_repository",
                "enrollment_count": len(enrollments),
                "courses_created": course_result.get("created", 0),
                "courses_updated": course_result.get("updated", 0),
                "courses_unchanged": course_result.get("unchanged", 0),
                "meetings_imported": schedule_result.get("meetings_imported", 0),
                "schedule_conflicts": schedule_result.get("conflicts", 0),
            },
        )
        schedule_fields = (
            "total",
            "updated",
            "unchanged",
            "conflicts",
            "missing_courses",
            "meetings_imported",
            "pendencies_created",
        )
        return {
            "courses": course_result,
            "schedules": {field: schedule_result[field] for field in schedule_fields},
            "checked_at": _timestamp(checked_at),
            "next_automatic_sync_at": _timestamp(_next_automatic_sync(checked_at, enrollments)),
        }

    def _timed[T](self, stage: str, action: Callable[[], T]) -> T:
        options: dict[str, object] = {"telemetry": self._telemetry}
        if self._monotonic is not None:
            options["clock"] = self._monotonic
        return timed_stage(stage, action, **options)  # type: ignore[arg-type]


def _next_automatic_sync(checked_at: datetime, enrollments: list[dict[str, object]]) -> datetime:
    """Poll daily near enrollment, then sleep until the semester changes."""

    if not enrollments:
        return checked_at + timedelta(days=7)
    starts = [_date(item["starts_on"]) for item in enrollments]
    ends = [_date(item["ends_on"]) for item in enrollments]
    enrollment_window_end = min(starts) + timedelta(days=30)
    if checked_at <= enrollment_window_end:
        return checked_at + timedelta(days=1)
    semester_change = max(ends) + timedelta(days=1)
    if checked_at < semester_change:
        return semester_change
    return checked_at + timedelta(days=7)


def _date(value: object) -> datetime:
    if not isinstance(value, str):
        raise ValueError("invalid enrollment date")
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("invalid enrollment date")
    return parsed.astimezone(UTC)


def _timestamp(value: datetime) -> str:
    return value.astimezone(UTC).isoformat().replace("+00:00", "Z")
