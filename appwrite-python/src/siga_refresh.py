"""Refresh SIGA only when it can have changed, and never block Moodle on it.

Enrollment and schedules change at the start of a term, not daily. Normal and
background syncs therefore reuse the last SIGA import (courses and meetings
already persisted in Firestore) and run Moodle on the mobile token, which
outlives the UFMG LTPA. SIGA is re-read when:

* the user asks for it ("Sincronizar tudo" with "Atualizar também matrícula e
  planos" -> ``force``);
* the stored ``next_automatic_sync_at`` (daily near enrollment, then the next
  term change) has passed;
* the last successful read is older than ``max_age_days`` (default 7);
* no SIGA read was ever recorded;
* the SIGA study plan (``users/{uid}/studyPlan/current``) was never saved, so
  accounts that predate the study plan get it on their next sync with a valid
  UFMG session. This costs one document GET, only when every other rule would
  skip SIGA and the last SIGA read is at least 6 h old (so a plan that keeps
  failing is retried at most every 6 h); if that read fails, the other rules
  decide alone.

When a non-forced refresh finds no usable UFMG session, the sync continues
without SIGA; the existing ``GET /v1/ufmg/session`` status tells the app to
offer reconnection. A forced refresh keeps raising so the reconnect flow runs.
"""

from collections.abc import Callable, Mapping
from datetime import UTC, datetime, timedelta
from typing import Any, Protocol

from firestore_rest import FirestoreNotFound
from sync_timing import Telemetry, _emit
from ufmg_session_store import UFMGReauthenticationRequired

DEFAULT_MAX_AGE_DAYS = 7
_COLLECTION = "sigaState"
_DOCUMENT = "current"
_STUDY_PLAN = ("studyPlan", "current")
_STUDY_PLAN_RETRY = timedelta(hours=6)


class _Store(Protocol):
    def get_user_document(self, *segments: str) -> dict[str, Any]: ...

    def patch_user_document(self, *segments: str, fields: Mapping[str, Any]) -> dict[str, Any]: ...


class _Siga(Protocol):
    def sync_siga(
        self,
        user_id: str,
        *,
        now: int,
        on_courses_imported: Callable[[], None] | None = None,
        on_schedules_imported: Callable[[dict[str, list[dict[str, object]]]], None] | None = None,
    ) -> dict[str, object]: ...


def max_age_days(raw: str) -> int:
    """Parse ``SIGA_REFRESH_MAX_AGE_DAYS`` into 1..30 days."""

    try:
        value = int(raw.strip())
    except ValueError:
        return DEFAULT_MAX_AGE_DAYS
    return min(max(value, 1), 30)


class SigaRefreshState:
    """Last successful SIGA read, stored below the user's own Firestore path."""

    def __init__(self, store: _Store) -> None:
        self._store = store

    def read(self) -> tuple[str, str] | None:
        try:
            fields = self._store.get_user_document(_COLLECTION, _DOCUMENT)["fields"]
            return (
                fields["checkedAt"]["timestampValue"],
                fields["nextAutomaticSyncAt"]["timestampValue"],
            )
        except (FirestoreNotFound, KeyError, TypeError):
            return None

    def study_plan_missing(self) -> bool:
        """True only when Firestore confirms the study plan was never saved."""

        try:
            self._store.get_user_document(*_STUDY_PLAN)
        except FirestoreNotFound:
            return True
        except Exception:
            # Best effort: an unreadable document never forces a SIGA read.
            return False
        return False

    def save(self, checked_at: str, next_automatic_sync_at: str) -> None:
        self._store.patch_user_document(
            _COLLECTION,
            _DOCUMENT,
            fields={
                "schemaVersion": {"integerValue": "1"},
                "checkedAt": {"timestampValue": checked_at},
                "nextAutomaticSyncAt": {"timestampValue": next_automatic_sync_at},
            },
        )


class OnDemandSigaSync:
    """Decide per sync whether SIGA is read, reused, or deferred."""

    def __init__(
        self,
        siga: _Siga,
        state: SigaRefreshState,
        *,
        force: bool,
        max_age_days: int = DEFAULT_MAX_AGE_DAYS,
        telemetry: Telemetry | None = None,
    ) -> None:
        if not 1 <= max_age_days <= 30:
            raise ValueError("invalid SIGA refresh age")
        self._siga = siga
        self._state = state
        self._force = force
        self._max_age = timedelta(days=max_age_days)
        self._telemetry = telemetry
        self.deferred_without_ufmg_session = False

    def sync_siga(
        self,
        user_id: str,
        *,
        now: int,
        on_courses_imported: Callable[[], None] | None = None,
        on_schedules_imported: Callable[[dict[str, list[dict[str, object]]]], None] | None = None,
    ) -> dict[str, object]:
        stored = self._state.read()
        reason = self._refresh_reason(stored, now)
        if (
            reason is None
            and stored is not None
            and datetime.fromtimestamp(now, UTC) - _parse(stored[0]) >= _STUDY_PLAN_RETRY
            and self._state.study_plan_missing()
        ):
            # Bounded: a SIGA read updates checkedAt, so a plan that keeps
            # failing to save is retried at most once per _STUDY_PLAN_RETRY.
            reason = "study_plan_missing"
        if reason is None:
            assert stored is not None
            self._emit("siga_refresh_skipped", {"reason": "fresh_snapshot"}, stored, now)
            return self._reused(stored, on_courses_imported)
        try:
            result = self._siga.sync_siga(
                user_id,
                now=now,
                on_courses_imported=on_courses_imported,
                on_schedules_imported=on_schedules_imported,
            )
        except UFMGReauthenticationRequired:
            if self._force:
                raise
            self.deferred_without_ufmg_session = True
            self._emit(
                "siga_refresh_deferred",
                {"reason": "ufmg_session_required", "trigger": reason},
                stored,
                now,
            )
            fallback = stored or (_timestamp(now), _timestamp(now + 86_400))
            return self._reused(fallback, on_courses_imported)
        self._state.save(str(result["checked_at"]), str(result["next_automatic_sync_at"]))
        self._emit("siga_refresh_completed", {"trigger": reason}, stored, now)
        return result

    def join_side_work(self) -> None:
        """Wait for best-effort work the wrapped SIGA sync started."""

        join = getattr(self._siga, "join_side_work", None)
        if callable(join):
            join()

    def _refresh_reason(self, stored: tuple[str, str] | None, now: int) -> str | None:
        if self._force:
            return "user_requested"
        if stored is None:
            return "no_previous_read"
        checked_at, next_at = (_parse(value) for value in stored)
        current = datetime.fromtimestamp(now, UTC)
        if current >= next_at:
            return "scheduled_refresh_due"
        if current - checked_at >= self._max_age:
            return "snapshot_too_old"
        return None

    @staticmethod
    def _reused(
        stored: tuple[str, str], on_courses_imported: Callable[[], None] | None
    ) -> dict[str, object]:
        # Courses and meetings from the last SIGA read are already persisted;
        # Moodle can start at once. The response keeps the shape installed
        # clients validate, reporting no changes.
        if on_courses_imported is not None:
            on_courses_imported()
        return {
            "courses": {"created": 0, "existing": 0, "total": 0},
            "schedules": {
                "total": 0,
                "updated": 0,
                "unchanged": 0,
                "conflicts": 0,
                "missing_courses": 0,
                "meetings_imported": 0,
                "pendencies_created": 0,
            },
            "checked_at": stored[0],
            "next_automatic_sync_at": stored[1],
        }

    def _emit(
        self,
        event: str,
        fields: Mapping[str, object],
        stored: tuple[str, str] | None,
        now: int,
    ) -> None:
        age_hours = (
            round((now - _parse(stored[0]).timestamp()) / 3600, 2) if stored is not None else None
        )
        _emit(
            self._telemetry,
            event,
            {**fields, "force": self._force, "snapshot_age_hours": age_hours},
        )


def _parse(value: str) -> datetime:
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("invalid SIGA timestamp")
    return parsed.astimezone(UTC)


def _timestamp(epoch: int) -> str:
    return datetime.fromtimestamp(epoch, UTC).isoformat().replace("+00:00", "Z")
