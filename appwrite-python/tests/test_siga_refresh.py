from copy import deepcopy
from datetime import UTC, datetime
from typing import Any

import pytest

from firestore_rest import FirestoreNotFound
from siga_refresh import DEFAULT_MAX_AGE_DAYS, OnDemandSigaSync, SigaRefreshState, max_age_days
from ufmg_session_store import UFMGReauthenticationRequired

NOW = int(datetime(2026, 12, 1, 12, tzinfo=UTC).timestamp())
DAY = 86_400


def iso(epoch: int) -> str:
    return datetime.fromtimestamp(epoch, UTC).isoformat().replace("+00:00", "Z")


class Store:
    def __init__(self, study_plan: Exception | None = None) -> None:
        self.doc: dict[str, Any] | None = None
        # None: the study plan document exists.
        self.study_plan = study_plan
        self.study_plan_reads = 0

    def get_user_document(self, *segments: str) -> dict[str, Any]:
        if segments == ("studyPlan", "current"):
            self.study_plan_reads += 1
            if self.study_plan is not None:
                raise self.study_plan
            return {"fields": {"schemaVersion": {"integerValue": "1"}}}
        assert segments == ("sigaState", "current")
        if self.doc is None:
            raise FirestoreNotFound()
        return {"fields": deepcopy(self.doc)}

    def patch_user_document(self, *segments: str, fields: Any) -> dict[str, Any]:
        assert segments == ("sigaState", "current")
        self.doc = deepcopy(dict(fields))
        return {}


class Siga:
    def __init__(self, error: Exception | None = None) -> None:
        self.error = error
        self.calls = 0

    def sync_siga(self, user_id, *, now, on_courses_imported=None, on_schedules_imported=None):
        self.calls += 1
        if self.error is not None:
            raise self.error
        if on_courses_imported is not None:
            on_courses_imported()
        if on_schedules_imported is not None:
            on_schedules_imported({"course": []})
        return {
            "courses": {"created": 1, "existing": 8, "total": 9},
            "schedules": {"total": 9},
            "checked_at": iso(now),
            "next_automatic_sync_at": iso(now + 5 * DAY),
        }


def build(store: Store, siga: Siga, *, force: bool = False, events: list | None = None):
    return OnDemandSigaSync(
        siga,
        SigaRefreshState(store),
        force=force,
        max_age_days=7,
        telemetry=(lambda e, f: events.append((e, dict(f)))) if events is not None else None,
    )


def test_first_sync_reads_siga_and_remembers_the_schedule():
    store, siga, events = Store(), Siga(), []
    started: list[str] = []
    result = build(store, siga, events=events).sync_siga(
        "user", now=NOW, on_courses_imported=lambda: started.append("moodle")
    )
    assert siga.calls == 1 and started == ["moodle"]
    assert result["courses"]["total"] == 9
    assert store.doc == {
        "schemaVersion": {"integerValue": "1"},
        "checkedAt": {"timestampValue": iso(NOW)},
        "nextAutomaticSyncAt": {"timestampValue": iso(NOW + 5 * DAY)},
    }
    assert events == [
        (
            "siga_refresh_completed",
            {"trigger": "no_previous_read", "force": False, "snapshot_age_hours": None},
        )
    ]


def test_fresh_snapshot_skips_siga_and_starts_moodle_with_a_legacy_shaped_result():
    store, siga, events = Store(), Siga(), []
    SigaRefreshState(store).save(iso(NOW - DAY), iso(NOW + 2 * DAY))
    started: list[str] = []
    result = build(store, siga, events=events).sync_siga(
        "user", now=NOW, on_courses_imported=lambda: started.append("moodle")
    )
    assert siga.calls == 0 and started == ["moodle"]
    assert set(result) == {"courses", "schedules", "checked_at", "next_automatic_sync_at"}
    assert set(result["courses"]) == {"created", "existing", "total"}
    assert set(result["schedules"]) == {
        "total",
        "updated",
        "unchanged",
        "conflicts",
        "missing_courses",
        "meetings_imported",
        "pendencies_created",
    }
    assert result["checked_at"] == iso(NOW - DAY)
    assert events[0][0] == "siga_refresh_skipped" and events[0][1]["snapshot_age_hours"] == 24.0
    # Reused results never call back without a Moodle starter.
    build(store, siga).sync_siga("user", now=NOW)


@pytest.mark.parametrize(
    ("checked", "next_at", "force", "trigger"),
    [
        (NOW - DAY, NOW - 1, False, "scheduled_refresh_due"),
        (NOW - 8 * DAY, NOW + DAY, False, "snapshot_too_old"),
        (NOW - DAY, NOW + DAY, True, "user_requested"),
    ],
)
def test_refresh_triggers(checked, next_at, force, trigger):
    store, siga, events = Store(), Siga(), []
    SigaRefreshState(store).save(iso(checked), iso(next_at))
    build(store, siga, force=force, events=events).sync_siga("user", now=NOW)
    assert siga.calls == 1
    assert events[-1][1]["trigger"] == trigger


def test_missing_study_plan_reads_siga_even_when_the_snapshot_is_fresh():
    store, siga, events = Store(study_plan=FirestoreNotFound()), Siga(), []
    SigaRefreshState(store).save(iso(NOW - DAY), iso(NOW + 2 * DAY))
    build(store, siga, events=events).sync_siga("user", now=NOW)
    assert siga.calls == 1 and store.study_plan_reads == 1
    assert events[-1][0] == "siga_refresh_completed"
    assert events[-1][1]["trigger"] == "study_plan_missing"


def test_study_plan_is_not_read_when_siga_is_already_due():
    store, siga = Store(study_plan=FirestoreNotFound()), Siga()
    build(store, siga).sync_siga("user", now=NOW)
    assert siga.calls == 1 and store.study_plan_reads == 0


def test_unreadable_study_plan_falls_back_to_the_schedule():
    store, siga, events = Store(study_plan=OSError("offline")), Siga(), []
    SigaRefreshState(store).save(iso(NOW - DAY), iso(NOW + 2 * DAY))
    build(store, siga, events=events).sync_siga("user", now=NOW)
    assert siga.calls == 0 and store.study_plan_reads == 1
    assert events[-1] == (
        "siga_refresh_skipped",
        {"reason": "fresh_snapshot", "force": False, "snapshot_age_hours": 24.0},
    )


def test_missing_study_plan_without_ufmg_session_is_deferred():
    store, events = Store(study_plan=FirestoreNotFound()), []
    SigaRefreshState(store).save(iso(NOW - DAY), iso(NOW + 2 * DAY))
    sync = build(store, Siga(UFMGReauthenticationRequired()), events=events)
    result = sync.sync_siga("user", now=NOW)
    assert sync.deferred_without_ufmg_session is True
    assert result["checked_at"] == iso(NOW - DAY)
    assert events[-1][1] == {
        "reason": "ufmg_session_required",
        "trigger": "study_plan_missing",
        "force": False,
        "snapshot_age_hours": 24.0,
    }


def test_missing_ufmg_session_defers_siga_for_background_syncs_only():
    store, events = Store(), []
    SigaRefreshState(store).save(iso(NOW - 8 * DAY), iso(NOW - DAY))
    background = build(store, Siga(UFMGReauthenticationRequired()), events=events)
    started: list[str] = []
    result = background.sync_siga(
        "user", now=NOW, on_courses_imported=lambda: started.append("moodle")
    )
    assert background.deferred_without_ufmg_session is True
    assert started == ["moodle"] and result["checked_at"] == iso(NOW - 8 * DAY)
    assert events[-1][0] == "siga_refresh_deferred"
    assert events[-1][1]["reason"] == "ufmg_session_required"

    never_read = build(Store(), Siga(UFMGReauthenticationRequired()))
    fallback = never_read.sync_siga("user", now=NOW)
    assert fallback["checked_at"] == iso(NOW)
    assert fallback["next_automatic_sync_at"] == iso(NOW + DAY)

    with pytest.raises(UFMGReauthenticationRequired):
        build(store, Siga(UFMGReauthenticationRequired()), force=True).sync_siga("user", now=NOW)


def test_state_tolerates_malformed_documents_and_bounds_configuration():
    store = Store()
    store.doc = {"checkedAt": {"stringValue": "x"}}
    assert SigaRefreshState(store).read() is None
    assert max_age_days("3") == 3
    assert max_age_days("0") == 1
    assert max_age_days("999") == 30
    assert max_age_days("") == DEFAULT_MAX_AGE_DAYS
    with pytest.raises(ValueError):
        OnDemandSigaSync(Siga(), SigaRefreshState(store), force=False, max_age_days=0)
    store.doc = {
        "checkedAt": {"timestampValue": "2026-12-01T00:00:00"},
        "nextAutomaticSyncAt": {"timestampValue": "2026-12-02T00:00:00"},
    }
    with pytest.raises(ValueError):
        build(store, Siga()).sync_siga("user", now=NOW)


def test_join_side_work_is_delegated_when_the_wrapped_sync_supports_it():
    class WithSideWork(Siga):
        joined = 0

        def join_side_work(self):
            WithSideWork.joined += 1

    wrapped = WithSideWork()
    build(Store(), wrapped).join_side_work()
    assert WithSideWork.joined == 1
    build(Store(), Siga()).join_side_work()  # nothing to join


def test_missing_study_plan_is_retried_at_most_every_six_hours():
    # A SIGA read 2 h ago (whose plan save failed) must not trigger another
    # SIGA read on every sync; the plan document is not even read.
    store, siga, events = Store(study_plan=FirestoreNotFound()), Siga(), []
    SigaRefreshState(store).save(iso(NOW - 2 * 3600), iso(NOW + 2 * DAY))
    build(store, siga, events=events).sync_siga("user", now=NOW)
    assert siga.calls == 0 and store.study_plan_reads == 0
    assert events[-1][1]["reason"] == "fresh_snapshot"
