"""Read Moodle activities for an owned course; attachment bytes stay at Moodle."""

import json
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from functools import partial
from mimetypes import guess_type
from threading import Lock
from time import monotonic
from typing import Any, Protocol, cast

from activity_snapshot_repository import (
    ActivitySnapshotMissing,
    ActivitySnapshotRepository,
    InvalidActivitySnapshot,
)
from course_repository import CourseRepository
from course_sync_policy import CourseSyncPolicy
from moodle_material_catalog_repository import MoodleMaterialCatalogRepository
from moodle_structured_dates import (
    InvalidMoodleResponse,
    MoodleStructuredDatesClient,
    MoodleUnavailable,
    _private_file_url,
)
from moodle_token_store import (
    AppwriteMoodleTokenStore,
    MoodleAuthorizationRequired,
    MoodleTokenStoreUnavailable,
)
from sync_timing import Telemetry, _emit, timed_stage
from ufmg_session_store import (
    UFMGReauthenticationRequired,
    UFMGSession,
)

# Keep activity snapshot work bounded; deployments can lower this through
# ``MOODLE_ACTIVITY_SNAPSHOT_CONCURRENCY`` if Moodle rate-limits the account.
DEFAULT_ACTIVITY_SNAPSHOT_CONCURRENCY = 8
MIN_ACTIVITY_SNAPSHOT_CONCURRENCY = 1
MAX_ACTIVITY_SNAPSHOT_CONCURRENCY = 8
MAX_REPORTED_FAILED_COURSES = 20
EMPTY_DESCRIPTION_RECHECK_SECONDS = 60 * 60
SUBMISSION_RECHECK_SECONDS = 60 * 60
# Sentinel for "caller did not load the previous snapshot" so a sync run can
# pass an explicit None (no previous snapshot) without a second Firestore read.
_PREVIOUS_UNSET: Any = object()


class _Sessions(Protocol):
    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...


class CourseMoodleNotLinked(ValueError):
    """Synchronize Moodle once before opening the course activity catalogue."""


class ActivitySnapshotCaptureFailed(Exception):
    """Structured Moodle capture was incomplete; the previous snapshot is retained."""

    def __init__(
        self,
        failed_count: int,
        first_reason: str,
        *,
        metrics: dict[str, object] | None = None,
    ) -> None:
        self.failed_count = failed_count
        self.first_reason = first_reason
        self.metrics = metrics or {}
        super().__init__(f"{failed_count} activity detail(s) unavailable ({first_reason})")


def _bounded_status(value: object) -> int | None:
    if isinstance(value, int) and not isinstance(value, bool) and 100 <= value <= 599:
        return value
    return None


def _classify_upstream(error: BaseException) -> tuple[str, int | None]:
    """Bounded upstream classification for telemetry; never bodies, cookies or tokens."""
    if isinstance(error, MoodleUnavailable):
        if error.timed_out:
            return "timeout", _bounded_status(error.upstream_status)
        status = _bounded_status(error.upstream_status)
        if status is not None:
            return f"http_{status}", status
        return "unavailable", None
    if isinstance(error, InvalidMoodleResponse):
        status = _bounded_status(error.details.get("upstream_status"))
        if status is not None:
            return f"http_{status}", status
        return "parser", None
    return "error", None


def _load_previous_snapshot(
    snapshots: ActivitySnapshotRepository, course_id: str, term: str
) -> dict[str, Any] | None:
    try:
        previous = snapshots.load(course_id)
    except (ActivitySnapshotMissing, InvalidActivitySnapshot):
        return None
    return _validate_previous(previous, term)


def _validate_previous(previous: object, term: str) -> dict[str, Any] | None:
    """Return the previous snapshot only when it belongs to the current term."""
    if not isinstance(previous, dict) or previous.get("term") != term:
        return None
    activities = previous.get("activities")
    if not isinstance(activities, list) or any(not isinstance(item, dict) for item in activities):
        return None
    return previous


class _LazyUFMGSession:
    """Load the saved UFMG session on first use of its token, at most once."""

    def __init__(self, sessions: Any, user_id: str, now: int) -> None:
        self._sessions = sessions
        self._user_id = user_id
        self._now = now
        self._session: UFMGSession | None = None

    @property
    def token(self) -> str:
        if self._session is None:
            session = self._sessions.load(self._user_id, now=self._now)
            if session is None:
                raise UFMGReauthenticationRequired("UFMG reauthentication required")
            self._session = session
        return self._session.token


def _snapshot_by_source(previous: dict[str, Any] | None) -> dict[str, dict[str, Any]]:
    if previous is None:
        return {}
    return {
        str(activity["source_id"]): activity
        for activity in cast(list[dict[str, Any]], previous["activities"])
        if "source_id" in activity
    }


def _snapshot_epoch(previous: dict[str, Any]) -> int | None:
    value = previous.get("synced_at")
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        timestamp = parsed.timestamp()
    except (TypeError, ValueError, OverflowError):
        return None
    if timestamp < 0:
        return None
    return int(timestamp)


def _same_activity_index(old: dict[str, Any], current: dict[str, Any]) -> bool:
    keys = ("source_id", "kind", "title", "url", "relevance")
    return all(old.get(key) == current.get(key) for key in keys)


def _detail_is_complete(activity: dict[str, Any]) -> bool:
    required = {
        "description",
        "dates_text",
        "has_due_date",
        "submission_state",
        "submission_text",
        "attachments",
    }
    return required.issubset(activity) and isinstance(activity.get("attachments"), list)


def _detail_can_be_reused(
    activity: dict[str, Any], *, snapshot_epoch: int | None, now: int
) -> bool:
    """Reuse stable details, but bound fields Moodle can change silently.

    Moodle can hide an assignment description until its opening time without
    changing the activity index or reporting an update.  An empty cached
    description therefore needs a bounded retry window; otherwise it would
    remain empty forever after the activity opens.  Submission status is also
    user-specific: for group assignments, a teammate's submission may not be
    reported by the current-user change feed. Bound assignment reuse so the
    next refresh eventually re-reads the structured student-status endpoint.
    """

    if not _detail_is_complete(activity):
        return False
    if activity.get("kind") == "assignment":
        if snapshot_epoch is None or now < snapshot_epoch:
            return False
        if now - snapshot_epoch >= SUBMISSION_RECHECK_SECONDS:
            return False
    description = activity.get("description")
    if not isinstance(description, str) or description.strip():
        return True
    if snapshot_epoch is None or now < snapshot_epoch:
        return False
    return now - snapshot_epoch < EMPTY_DESCRIPTION_RECHECK_SECONDS


def _bulk_detail_has_missing_required_fields(
    detail: dict[str, Any], *, kind: str | None = None
) -> bool:
    """Reject explicit invalid/incomplete structured payloads.

    Optional empty fields are normalized as empty by the API adapters, so a
    ``False`` provenance flag means the adapter detected an incomplete
    response. When ``kind`` is an assignment, the student-specific submission
    state is also required; it comes from ``mod_assign_get_submission_status``
    and is never replaced by an activity HTML page. Test doubles from older
    callers omit the flags and remain compatible.
    """

    return any(
        detail.get(flag) is False
        for flag in (
            "_bulk_description_present",
            "_bulk_attachments_present",
        )
    ) or (kind == "assign" and detail.get("_bulk_submission_complete") is False)


def _module_prefetch_covers_activities(
    entries: list[dict[str, Any]],
    positions: set[int],
    *,
    default_course_id: object,
    details: dict[tuple[int, str], dict[str, dict[str, object]]],
    kinds: set[str],
) -> bool:
    """Use the type-specific batch as the sole detail source when complete.

    Submission state is enriched later in the module stage, so only the
    course-independent description and attachment fields are checked here.
    """
    if not positions:
        return False
    for position in positions:
        entry = entries[position]
        kind = entry.get("kind")
        if not isinstance(kind, str) or kind not in kinds:
            return False
        try:
            owner = _entry_moodle_course_id(entry, default_course_id)
        except InvalidMoodleResponse:
            return False
        detail = details.get((owner, kind), {}).get(str(entry.get("source_id")))
        if not isinstance(detail, dict) or _bulk_detail_has_missing_required_fields(detail):
            return False
    return True


def _clean_bulk_detail(detail: dict[str, Any]) -> dict[str, Any]:
    """Remove parser-only provenance flags before persisting a snapshot."""

    return {key: value for key, value in detail.items() if not key.startswith("_bulk_")}


def _entry_moodle_course_id(entry: dict[str, Any], default: object) -> int:
    """Return the Moodle course that owns an indexed activity."""

    raw_course_id = entry.get("moodle_course_id", default)
    try:
        moodle_course_id = int(str(raw_course_id))
    except (TypeError, ValueError):
        raise InvalidMoodleResponse("activity_course_id") from None
    if not 1 <= moodle_course_id <= 2_147_483_647:
        raise InvalidMoodleResponse("activity_course_id")
    return moodle_course_id


def _metric(result: dict[str, object], key: str) -> int:
    value = result.get(key, 0)
    return value if type(value) is int and value >= 0 else 0


def _metric_map(result: dict[str, object], key: str) -> dict[str, int]:
    value = result.get(key)
    if not isinstance(value, dict):
        return {}
    return {str(name): count for name, count in value.items() if type(count) is int and count >= 0}


def _merge_metric_map(target: dict[str, int], result: dict[str, object], key: str) -> None:
    for name, count in _metric_map(result, key).items():
        target[name] = target.get(name, 0) + count


def _count_structured_failure(
    by_kind: dict[str, int], by_reason: dict[str, int], kind: str, reason: str
) -> None:
    """Classify one structured capture failure for the run summary."""
    by_kind[kind] = by_kind.get(kind, 0) + 1
    by_reason[reason] = by_reason.get(reason, 0) + 1


class CourseActivityService:
    def __init__(
        self,
        courses: CourseRepository,
        catalog: MoodleMaterialCatalogRepository,
        sessions: _Sessions,
        client: MoodleStructuredDatesClient,
        tokens: AppwriteMoodleTokenStore,
        *,
        telemetry: Telemetry | None = None,
        policy: CourseSyncPolicy | None = None,
        force: bool = False,
        max_workers: int = DEFAULT_ACTIVITY_SNAPSHOT_CONCURRENCY,
        update_workers: int = 1,
    ) -> None:
        self._courses, self._catalog, self._sessions = courses, catalog, sessions
        self._client, self._tokens = client, tokens
        self._telemetry = telemetry
        self._policy, self._force = policy, force
        self._max_workers = min(
            max(MIN_ACTIVITY_SNAPSHOT_CONCURRENCY, max_workers), MAX_ACTIVITY_SNAPSHOT_CONCURRENCY
        )
        if not 1 <= update_workers <= MAX_ACTIVITY_SNAPSHOT_CONCURRENCY:
            raise ValueError("invalid activity update concurrency")
        self._update_workers = update_workers
        self._catalog_reads = 0
        self._catalog_reads_lock = Lock()

    def _source(
        self,
        user_id: str,
        course_id: str,
        now: int,
        discovered: dict[str, dict[str, object]] | None = None,
    ) -> tuple[dict[str, Any], "_LazyUFMGSession", int]:
        course = self._courses.get_course(course_id)
        entry: dict[str, object] | None = None
        if discovered is not None:
            candidate = discovered.get(course_id)
            if isinstance(candidate, dict):
                entry = candidate
        if entry is None:
            # Only reached outside a full sync or for courses the shared
            # discovery result did not cover; counted for read telemetry.
            with self._catalog_reads_lock:
                self._catalog_reads += 1
            catalogs = self._catalog.list_catalog([course])
            entry = catalogs[0] if catalogs else None
        if (
            entry is None
            or entry.get("status") not in {"found", "empty"}
            or entry.get("moodle_course_id") is None
        ):
            raise CourseMoodleNotLinked("course Moodle link unavailable")
        # Loaded only if a step really needs the UFMG SSO session (activity
        # index without shared discovery, or change detection without a
        # mobile token). Token-only syncs keep working after the LTPA expires.
        return course, _LazyUFMGSession(self._sessions, user_id, now), int(
            str(entry["moodle_course_id"])
        )

    def sync_snapshots(
        self,
        user_id: str,
        *,
        now: int,
        snapshots: ActivitySnapshotRepository,
        discovered: list[dict[str, object]] | None = None,
    ) -> dict[str, object]:
        started = monotonic()
        updated = 0
        reused_total = 0
        failed_activities = 0
        reused_activities = 0
        bulk_activities = 0
        bulk_submission_unknown = 0
        bulk_detail_gaps = 0
        structured_detail_failures = 0
        module_bulk_activities = 0
        module_bulk_calls = 0
        module_bulk_failures = 0
        submission_bulk_calls = 0
        submission_bulk_failures = 0
        submission_bulk_statuses = 0
        updates_checked = 0
        updates_changed = 0
        activity_entries_seen = 0
        fallback_by_kind: dict[str, int] = {}
        fallback_reasons: dict[str, int] = {}
        failed: list[dict[str, object]] = []
        pending_snapshots: list[tuple[str, dict[str, Any]]] = []
        pending_policy_updates: list[tuple[str, str, dict[str, Any]]] = []
        courses = self._courses.list_courses()
        discovered_map = (
            {
                str(course["course_id"]): course
                for course in discovered
                if isinstance(course, dict) and isinstance(course.get("course_id"), str)
            }
            if discovered is not None
            else None
        )
        policy_state_reads = 0
        self._catalog_reads = 0
        mobile_tokens = None
        try:
            mobile_tokens = self._tokens.load(user_id, now=now)
        except (MoodleAuthorizationRequired, MoodleTokenStoreUnavailable, ValueError) as error:
            _emit(
                self._telemetry,
                "moodle_activity_bulk_unavailable",
                {"reason": type(error).__name__, "stage": "token_load"},
            )
        prefetched_snapshots: dict[str, Any] = {}
        prefetched_states: dict[str, Any] = {}
        if self._force and courses:
            # Independent reads overlap; consume each future inside the existing
            # per-course error boundary so a bad document stays best-effort.
            with ThreadPoolExecutor(max_workers=8) as read_pool:
                prefetched_snapshots = {
                    course["id"]: read_pool.submit(snapshots.load, course["id"])
                    for course in courses
                }
                if self._policy is not None:
                    prefetched_states = {
                        course["id"]: read_pool.submit(
                            self._policy.state, course["id"], "activities"
                        )
                        for course in courses
                    }
        summary_lock = Lock()
        course_workers = min(4, self._max_workers, len(courses))
        module_bulk_prefetched: dict[tuple[int, str], dict[str, dict[str, object]]] = {}
        module_bulk_prefetched_kinds: set[str] = set()
        batch_module_method = getattr(self._client, "fetch_activity_modules_bulk", None)
        if (
            self._force
            and callable(batch_module_method)
            and mobile_tokens is not None
            and discovered_map is not None
        ):
            course_ids_by_kind: dict[str, set[int]] = {"assign": set(), "quiz": set()}
            for item in discovered_map.values():
                if item.get("term") != getattr(mobile_tokens, "term", None):
                    continue
                candidates = item.get("activity_candidates")
                if not isinstance(candidates, list):
                    continue
                try:
                    default_course_id = int(str(item.get("moodle_course_id")))
                except (TypeError, ValueError):
                    continue
                for candidate in candidates:
                    if not isinstance(candidate, dict):
                        continue
                    kind = candidate.get("kind")
                    if kind not in course_ids_by_kind:
                        continue
                    try:
                        course_ids_by_kind[kind].add(
                            _entry_moodle_course_id(candidate, default_course_id)
                        )
                    except InvalidMoodleResponse:
                        continue

            webservice_token = getattr(mobile_tokens, "webservice_token", None)
            private_token = getattr(mobile_tokens, "private_token", None)
            if (
                isinstance(webservice_token, str)
                and isinstance(private_token, str)
                and any(course_ids_by_kind.values())
            ):

                def fetch_module_kind(kind: str) -> tuple[str, dict[str, dict[str, object]]]:
                    ids = sorted(course_ids_by_kind[kind])
                    result = timed_stage(
                        "activity_snapshot_module_bulk_prefetch",
                        partial(
                            batch_module_method,
                            webservice_token=webservice_token,
                            private_token=private_token,
                            term=str(mobile_tokens.term),
                            course_ids=ids,
                            kind=kind,
                        ),
                        telemetry=self._telemetry,
                        fields={"kind": kind, "course_count": len(ids), "batch": True},
                    )
                    if not isinstance(result, dict) or any(
                        not isinstance(key, str) or not isinstance(value, dict)
                        for key, value in result.items()
                    ):
                        raise InvalidMoodleResponse("activity_module_batch_shape")
                    return kind, cast(dict[str, dict[str, object]], result)

                available_kinds = [kind for kind, ids in course_ids_by_kind.items() if ids]
                with ThreadPoolExecutor(
                    max_workers=min(len(available_kinds), 2),
                    thread_name_prefix="moodle-module-bulk",
                ) as pool:
                    futures = [pool.submit(fetch_module_kind, kind) for kind in available_kinds]
                    for kind, future in zip(available_kinds, futures, strict=True):
                        try:
                            kind, result = future.result()
                        except Exception as error:
                            _emit(
                                self._telemetry,
                                "moodle_activity_module_bulk_prefetch_unavailable",
                                {
                                    "kind": kind,
                                    "reason": type(error).__name__,
                                    "upstream_class": _classify_upstream(error)[0],
                                    "fallback": "per_course_bulk",
                                },
                            )
                            continue
                        module_bulk_prefetched_kinds.add(kind)
                        for key, detail in result.items():
                            owner, separator, source_id = key.partition(":")
                            if not separator or not owner.isdecimal() or not source_id.isdecimal():
                                _emit(
                                    self._telemetry,
                                    "moodle_activity_module_bulk_prefetch_item_rejected",
                                    {"kind": kind, "reason": "invalid_owner_key"},
                                )
                                continue
                            course_key = (int(owner), kind)
                            module_bulk_prefetched.setdefault(course_key, {})[source_id] = detail
                module_bulk_calls = len(module_bulk_prefetched_kinds)

        def add_capture_metrics(result: dict[str, object]) -> None:
            """Accumulate one course's capture metrics; caller holds summary_lock."""
            nonlocal reused_activities, bulk_activities, bulk_submission_unknown
            nonlocal bulk_detail_gaps, structured_detail_failures
            nonlocal module_bulk_activities, module_bulk_calls, module_bulk_failures
            nonlocal submission_bulk_calls, submission_bulk_failures
            nonlocal submission_bulk_statuses, updates_checked, updates_changed
            reused_activities += _metric(result, "reused_count")
            bulk_activities += _metric(result, "bulk_count")
            bulk_submission_unknown += _metric(result, "bulk_submission_unknown")
            bulk_detail_gaps += _metric(result, "bulk_detail_gaps")
            structured_detail_failures += _metric(result, "structured_detail_failures")
            module_bulk_activities += _metric(result, "module_bulk_count")
            module_bulk_calls += _metric(result, "module_bulk_calls")
            module_bulk_failures += _metric(result, "module_bulk_failures")
            submission_bulk_calls += _metric(result, "submission_bulk_calls")
            submission_bulk_failures += _metric(result, "submission_bulk_failures")
            submission_bulk_statuses += _metric(result, "submission_bulk_statuses")
            updates_checked += _metric(result, "updates_checked")
            updates_changed += _metric(result, "updates_changed")
            _merge_metric_map(fallback_by_kind, result, "fallback_by_kind")
            _merge_metric_map(fallback_reasons, result, "fallback_reasons")

        def sync_course(course: dict[str, Any]) -> None:
            nonlocal updated, reused_total, failed_activities, policy_state_reads
            nonlocal activity_entries_seen, reused_activities, bulk_activities
            nonlocal bulk_submission_unknown, bulk_detail_gaps
            nonlocal structured_detail_failures, module_bulk_activities
            nonlocal module_bulk_calls, module_bulk_failures, submission_bulk_calls
            nonlocal submission_bulk_failures, submission_bulk_statuses
            nonlocal updates_checked, updates_changed
            course_id = course["id"]
            fields = {
                "course_id": course_id,
                "course_code": course["code"],
                "term": course["term"],
            }
            course_started = monotonic()
            course_pending_snapshots: list[tuple[str, dict[str, Any]]] = []
            course_policy_updates: list[tuple[str, str, dict[str, Any]]] = []

            try:
                # One snapshot read and at most one policy-state read per
                # course: both are reused by the capture step below instead of
                # being loaded again per consumer.
                try:
                    raw_previous = (
                        prefetched_snapshots[course_id].result()
                        if course_id in prefetched_snapshots
                        else snapshots.load(course_id)
                    )
                except (ActivitySnapshotMissing, InvalidActivitySnapshot):
                    raw_previous = None
                policy_state: dict[str, Any] | None = None
                if course_id in prefetched_states:
                    policy_state = prefetched_states[course_id].result()
                    with summary_lock:
                        policy_state_reads += 1
                elif self._policy is not None and raw_previous is None:
                    policy_state = self._policy.state(course_id, "activities")
                    with summary_lock:
                        policy_state_reads += 1
                previous_snapshot = _validate_previous(raw_previous, course["term"])
                capture = partial(
                    self._capture_snapshot,
                    user_id,
                    course,
                    now,
                    snapshots,
                    mobile_tokens=mobile_tokens,
                    module_bulk_prefetched=module_bulk_prefetched,
                    module_bulk_prefetched_kinds=module_bulk_prefetched_kinds,
                    pending_saves=course_pending_snapshots,
                    previous_snapshot=previous_snapshot,
                    discovered=discovered_map,
                )
                force = self._force
                reused = False
                capture_result: dict[str, object] | None = None
                if self._policy is not None:
                    if raw_previous is not None:
                        force = force or raw_previous["term"] != course["term"]
                    else:
                        force = force or bool((policy_state or {}).get("result"))
                    capture_result, reused = self._policy.run(
                        course_id,
                        "activities",
                        course["term"],
                        now=now,
                        fetch=capture,
                        force=force,
                        defer_success=lambda course, source, state: course_policy_updates.append(
                            (course, source, state)
                        ),
                        state=policy_state,
                    )
                else:
                    capture_result = capture()
                with summary_lock:
                    if reused:
                        reused_total += 1
                    else:
                        updated += 1
                        if capture_result is not None:
                            activity_entries_seen += _metric(capture_result, "activity_count")
                            add_capture_metrics(capture_result)
                _emit(
                    self._telemetry,
                    "activity_snapshot_course_decision",
                    {
                        **fields,
                        "outcome": "reused" if reused else "refreshed",
                        "force": force,
                        "duration_ms": round((monotonic() - course_started) * 1_000, 3),
                        "activity_count": _metric(capture_result, "activity_count")
                        if capture_result is not None
                        else None,
                        "consumer": "discipline_activity_view_and_offline_snapshot",
                    },
                )
            except Exception as error:
                with summary_lock:
                    if isinstance(error, ActivitySnapshotCaptureFailed):
                        reason = error.first_reason
                        failed_activities += error.failed_count
                        # Structured calls made before the course failed still
                        # count toward the run's request and failure totals.
                        add_capture_metrics(error.metrics)
                    elif isinstance(error, InvalidMoodleResponse):
                        reason = error.reason
                    else:
                        reason = type(error).__name__
                    issue = {
                        **fields,
                        "reason": reason,
                        "retained_previous": True,
                    }
                    failed.append(issue)
                _emit(self._telemetry, "activity_snapshot_sync_failed", issue)
                _emit(
                    self._telemetry,
                    "activity_snapshot_course_decision",
                    {
                        **fields,
                        "outcome": "failed_retained_previous",
                        "force": self._force,
                        "duration_ms": round((monotonic() - course_started) * 1_000, 3),
                        "reason": reason,
                        "consumer": "discipline_activity_view_and_offline_snapshot",
                    },
                )
            with summary_lock:
                pending_snapshots.extend(course_pending_snapshots)
                pending_policy_updates.extend(course_policy_updates)

        if courses:
            with ThreadPoolExecutor(
                max_workers=course_workers, thread_name_prefix="moodle-course-snapshot"
            ) as pool:
                list(pool.map(sync_course, courses))
        if pending_snapshots:
            payload_bytes = sum(
                len(json.dumps(snapshot, ensure_ascii=False, separators=(",", ":")).encode())
                for _, snapshot in pending_snapshots
            )

            def persist_snapshots() -> dict[str, str]:
                save_batch = getattr(snapshots, "save_batch", None)
                if callable(save_batch):
                    result = save_batch(pending_snapshots)
                    return result if isinstance(result, dict) else {}
                # Compatibility path for small in-memory fakes and older
                # embedders.  Production uses the repository's atomic commit.
                failures: dict[str, str] = {}
                for course_id, snapshot in pending_snapshots:
                    try:
                        snapshots.save(course_id, snapshot)
                    except Exception as error:
                        failures[course_id] = type(error).__name__
                return failures

            persistence_failures = timed_stage(
                "activity_snapshot_persist",
                persist_snapshots,
                telemetry=self._telemetry,
                fields={
                    "snapshot_count": len(pending_snapshots),
                    "snapshot_payload_bytes": payload_bytes,
                    "batch": True,
                },
            )
            for course_id, reason in persistence_failures.items():
                course = next(
                    (item for item in courses if item["id"] == course_id),
                    {"id": course_id, "code": "unknown", "term": "unknown"},
                )
                issue = {
                    "course_id": course_id,
                    "course_code": course["code"],
                    "term": course["term"],
                    "reason": "firestore_snapshot_write_failed",
                    "exception_type": reason,
                    "retained_previous": True,
                    "stage": "activity_snapshot_persist",
                }
                failed.append(issue)
                updated = max(0, updated - 1)
                _emit(self._telemetry, "activity_snapshot_persistence_failed", issue)
            if persistence_failures:
                pending_policy_updates = [
                    item for item in pending_policy_updates if item[0] not in persistence_failures
                ]
            if self._policy is not None:
                # One batched commit for every deferred policy success instead of
                # one Firestore patch per course.
                self._policy.persist_success_batch(pending_policy_updates)
        _emit(
            self._telemetry,
            "sync_read_cache",
            {
                "stage": "moodle_activity_snapshots",
                "snapshot_reads": len(courses),
                "policy_state_reads": policy_state_reads,
                "catalog_reads": self._catalog_reads,
                "discovery_shared_courses": len(courses) - self._catalog_reads,
                "policy_write_batch": bool(pending_policy_updates),
                "snapshot_write_batch": bool(pending_snapshots),
            },
        )
        _emit(
            self._telemetry,
            "activity_snapshots_synced",
            {
                "total_courses": len(courses),
                "force": self._force,
                "updated": updated,
                "failed": len(failed),
                **({"reused": reused_total} if self._policy is not None else {}),
                "failed_activities": failed_activities,
                "structured_detail_failures": structured_detail_failures,
                "reused_activities": reused_activities,
                "bulk_activities": bulk_activities,
                "bulk_submission_unknown": bulk_submission_unknown,
                "bulk_detail_gaps": bulk_detail_gaps,
                # Kept at zero for dashboard compatibility: activity details
                # no longer have an HTML fallback.
                "bulk_fallbacks": 0,
                "html_activities": 0,
                "html_skipped_count": 0,
                "module_bulk_activities": module_bulk_activities,
                "module_bulk_calls": module_bulk_calls,
                "module_bulk_batched_calls": len(module_bulk_prefetched_kinds),
                "module_bulk_failures": module_bulk_failures,
                "submission_bulk_calls": submission_bulk_calls,
                "submission_bulk_failures": submission_bulk_failures,
                "submission_bulk_statuses": submission_bulk_statuses,
                "updates_checked": updates_checked,
                "updates_changed": updates_changed,
                "activity_entries_seen": activity_entries_seen,
                "fallback_by_kind": fallback_by_kind,
                "fallback_reasons": fallback_reasons,
                "concurrency": self._max_workers,
                "course_concurrency": course_workers,
                "duration_ms": round((monotonic() - started) * 1000),
            },
        )
        return {
            "updated": updated,
            "failed": len(failed),
            "failed_courses": failed[:MAX_REPORTED_FAILED_COURSES],
            **({"reused": reused_total} if self._policy is not None else {}),
        }

    def _capture_snapshot(
        self,
        user_id: str,
        course: dict[str, Any],
        now: int,
        snapshots: ActivitySnapshotRepository,
        *,
        mobile_tokens: object | None = None,
        pending_saves: list[tuple[str, dict[str, Any]]] | None = None,
        previous_snapshot: Any = _PREVIOUS_UNSET,
        discovered: dict[str, dict[str, object]] | None = None,
        module_bulk_prefetched: dict[tuple[int, str], dict[str, dict[str, object]]] | None = None,
        module_bulk_prefetched_kinds: set[str] | None = None,
    ) -> dict[str, object]:
        course_id = course["id"]
        fields = {"course_id": course_id, "course_code": course["code"], "term": course["term"]}
        course, session, moodle_id = self._source(user_id, course_id, now, discovered=discovered)
        discovered_entry = discovered.get(course_id) if discovered is not None else None
        index = self._activity_index(course, session, moodle_id, discovered_entry)
        entries = cast(list[dict[str, Any]], index["activities"])
        activities: list[dict[str, Any] | None] = [None] * len(entries)
        if previous_snapshot is _PREVIOUS_UNSET:
            previous = _load_previous_snapshot(snapshots, course_id, course["term"])
        else:
            previous = _validate_previous(previous_snapshot, course["term"])
        previous_by_source = _snapshot_by_source(previous)
        fallback_by_kind: dict[str, int] = {}
        fallback_reasons: dict[str, int] = {}
        incremental_supported = callable(getattr(self._client, "activity_updates_since", None))
        # A force sync is an explicit request to refresh activity details. It
        # must not spend the activity stage probing every Moodle course with
        # ``updates_since`` only to reuse the same snapshot afterwards.
        # Incremental probes remain the fast path for ordinary refreshes;
        # force runs go directly through the structured bulk path.
        reuse_allowed = incremental_supported and previous is not None and not self._force
        changed_positions = set(range(len(entries)))
        reused_count = 0
        updates_checked = 0
        updates_changed = 0

        if reuse_allowed:
            previous = cast(dict[str, Any], previous)
            previous_epoch = _snapshot_epoch(previous)
            for position, entry in enumerate(entries):
                old = previous_by_source.get(str(entry["source_id"]))
                if (
                    old is not None
                    and _same_activity_index(old, entry)
                    and _detail_can_be_reused(old, snapshot_epoch=previous_epoch, now=now)
                ):
                    activities[position] = {**old, **entry}
                    changed_positions.discard(position)
                    reused_count += 1
            since = _snapshot_epoch(previous)
            if since is None:
                changed_positions = set(range(len(entries)))
                activities = [None] * len(entries)
                reused_count = 0
            else:
                try:
                    # A canonical discipline may contain activities imported
                    # from one or more metaturmas.  Probe every Moodle course
                    # represented by the index; checking only the canonical
                    # course would silently keep stale metaturma dates.
                    course_by_position: dict[int, int] = {}
                    for position, entry in enumerate(entries):
                        course_by_position[position] = _entry_moodle_course_id(
                            entry, index["moodle_course_id"]
                        )

                    changed_by_course: dict[int, set[int]] = {}
                    update_course_ids = sorted(set(course_by_position.values()))

                    token_updates = getattr(
                        self._client, "activity_updates_since_with_webservice_token", None
                    )
                    update_token = (
                        getattr(mobile_tokens, "webservice_token", None)
                        if mobile_tokens is not None
                        and getattr(mobile_tokens, "term", None) == course["term"]
                        else None
                    )

                    def fetch_updates(moodle_course_id: int) -> tuple[int, set[int]]:
                        # Prefer the mobile web-service token: it needs no UFMG
                        # SSO session, so change detection keeps working after
                        # the LTPA expires and skips the SAML Moodle login.
                        if callable(token_updates) and isinstance(update_token, str):
                            changed_ids = token_updates(
                                webservice_token=update_token,
                                term=course["term"],
                                course_id=moodle_course_id,
                                since=since,
                            )
                        else:
                            changed_ids = self._client.activity_updates_since(
                                session.token,
                                term=course["term"],
                                course_id=moodle_course_id,
                                since=since,
                            )
                        if not isinstance(changed_ids, set) or not all(
                            type(value) is int for value in changed_ids
                        ):
                            raise InvalidMoodleResponse("activity_updates_shape")
                        return moodle_course_id, changed_ids

                    if self._update_workers == 1 or len(update_course_ids) <= 1:
                        update_results = [
                            fetch_updates(course_id) for course_id in update_course_ids
                        ]
                    else:
                        with ThreadPoolExecutor(
                            max_workers=min(self._update_workers, len(update_course_ids)),
                            thread_name_prefix="moodle-activity-updates",
                        ) as pool:
                            update_futures = [
                                pool.submit(fetch_updates, course_id)
                                for course_id in update_course_ids
                            ]
                            update_results = [future.result() for future in update_futures]
                    updates_checked += len(update_results)
                    changed_by_course.update(update_results)
                    for position, entry in enumerate(entries):
                        if int(str(entry["source_id"])) in changed_by_course.get(
                            course_by_position[position], set()
                        ):
                            changed_positions.add(position)
                            if activities[position] is not None:
                                activities[position] = None
                                reused_count -= 1
                    updates_changed = sum(
                        1
                        for position, entry in enumerate(entries)
                        if int(str(entry["source_id"]))
                        in changed_by_course.get(course_by_position[position], set())
                    )
                except Exception as error:
                    _emit(
                        self._telemetry,
                        "moodle_activity_updates_unavailable",
                        {
                            **fields,
                            "reason": type(error).__name__,
                            "upstream_class": _classify_upstream(error)[0],
                        },
                    )
                    # A failed change check cannot prove that reused details are
                    # current; refresh the complete index through the bulk path.
                    changed_positions = set(range(len(entries)))
                    activities = [None] * len(entries)
                    reused_count = 0

        bulk_count = 0
        bulk_submission_unknown = 0
        bulk_detail_gaps = 0
        module_bulk_count = 0
        module_bulk_calls = 0
        module_bulk_failures = 0
        submission_bulk_calls = 0
        submission_bulk_failures = 0
        submission_bulk_statuses = 0
        unresolved_positions = set(changed_positions)
        structured_failure_reasons: dict[int, str] = {
            position: "no_structured_detail" for position in changed_positions
        }
        bulk_gap_fields: dict[int, list[str]] = {}
        bulk_method = getattr(self._client, "fetch_course_activity_bulk", None)
        bulk_details_complete = getattr(self._client, "bulk_activity_details_complete", True)
        module_batch_complete = _module_prefetch_covers_activities(
            entries,
            changed_positions,
            default_course_id=index["moodle_course_id"],
            details=module_bulk_prefetched or {},
            kinds=module_bulk_prefetched_kinds or set(),
        )
        if module_batch_complete:
            kinds_count: dict[str, int] = {}
            for position in changed_positions:
                kind = str(entries[position].get("kind", "unknown"))
                kinds_count[kind] = kinds_count.get(kind, 0) + 1
            _emit(
                self._telemetry,
                "moodle_activity_course_bulk_skipped",
                {
                    **fields,
                    "reason": "module_bulk_prefetch_complete",
                    "activity_count": len(changed_positions),
                    "kind_counts": kinds_count,
                },
            )
        if (
            changed_positions
            and not module_batch_complete
            and callable(bulk_method)
            and bulk_details_complete is True
            and mobile_tokens is not None
            and getattr(mobile_tokens, "term", None) == course["term"]
        ):
            webservice_token = getattr(mobile_tokens, "webservice_token", None)
            private_token = getattr(mobile_tokens, "private_token", None)
            if isinstance(webservice_token, str) and isinstance(private_token, str):
                try:
                    positions_by_course: dict[int, set[int]] = {}
                    for position in changed_positions:
                        moodle_course_id = _entry_moodle_course_id(
                            entries[position], index["moodle_course_id"]
                        )
                        positions_by_course.setdefault(moodle_course_id, set()).add(position)

                    # Metaturma activities are owned by their own Moodle
                    # course.  Read each distinct course once instead of
                    # sending a metaturma activity to the canonical endpoint.
                    for moodle_course_id, positions in sorted(positions_by_course.items()):
                        bulk_details = timed_stage(
                            "activity_snapshot_bulk_capture",
                            partial(
                                bulk_method,
                                webservice_token=webservice_token,
                                private_token=private_token,
                                term=course["term"],
                                course_id=moodle_course_id,
                            ),
                            telemetry=self._telemetry,
                            fields={
                                **fields,
                                "moodle_course_id": moodle_course_id,
                                "activity_count": len(positions),
                            },
                        )
                        if not isinstance(bulk_details, dict):
                            raise InvalidMoodleResponse("course_activity_bulk_shape")
                        for position in positions:
                            entry = entries[position]
                            detail = bulk_details.get(str(entry["source_id"]))
                            if not isinstance(detail, dict):
                                bulk_detail_gaps += 1
                                reason = "activity_missing_from_bulk_response"
                                structured_failure_reasons[position] = reason
                                bulk_gap_fields[position] = ["activity"]
                                _emit(
                                    self._telemetry,
                                    "moodle_activity_bulk_detail_gap",
                                    {
                                        **fields,
                                        "source_id": entry["source_id"],
                                        "kind": entry["kind"],
                                        "reason": reason,
                                        "missing_fields": ["activity"],
                                        "resolution_stage": "awaiting_module_bulk",
                                    },
                                )
                                continue
                            if _bulk_detail_has_missing_required_fields(
                                detail, kind=str(entry["kind"])
                            ):
                                bulk_detail_gaps += 1
                                reason = "missing_bulk_fields"
                                structured_failure_reasons[position] = reason
                                missing_fields = [
                                    field
                                    for field, flag in (
                                        ("description", "_bulk_description_present"),
                                        ("attachments", "_bulk_attachments_present"),
                                        ("submission_state", "_bulk_submission_complete"),
                                    )
                                    if detail.get(flag) is False
                                    and (field != "submission_state" or entry["kind"] == "assign")
                                ]
                                bulk_gap_fields[position] = missing_fields
                                _emit(
                                    self._telemetry,
                                    "moodle_activity_bulk_detail_gap",
                                    {
                                        **fields,
                                        "source_id": entry["source_id"],
                                        "kind": entry["kind"],
                                        "reason": reason,
                                        "missing_fields": missing_fields,
                                        "resolution_stage": "awaiting_module_bulk",
                                    },
                                )
                                continue
                            clean_detail = _clean_bulk_detail(detail)
                            activities[position] = {
                                **entry,
                                **clean_detail,
                                "files": [],
                                "term": course["term"],
                            }
                            unresolved_positions.discard(position)
                            bulk_count += 1
                            bulk_submission_unknown += int(
                                clean_detail.get("submission_state") == "unknown"
                            )
                except Exception as error:
                    for position in unresolved_positions:
                        structured_failure_reasons[position] = "bulk_unavailable"
                    _emit(
                        self._telemetry,
                        "moodle_activity_bulk_unavailable",
                        {
                            **fields,
                            "reason": type(error).__name__,
                            "upstream_class": _classify_upstream(error)[0],
                            "activity_count": len(changed_positions),
                        },
                    )
        elif changed_positions and callable(bulk_method) and bulk_details_complete is False:
            for position in changed_positions:
                structured_failure_reasons[position] = "bulk_skipped_incomplete"
            _emit(
                self._telemetry,
                "moodle_activity_bulk_skipped",
                {
                    **fields,
                    "reason": "page_only_fields_incomplete",
                    "activity_count": len(changed_positions),
                },
            )

        module_bulk_method = getattr(self._client, "fetch_course_activity_module_bulk", None)
        if (
            unresolved_positions
            and callable(module_bulk_method)
            and mobile_tokens is not None
            and getattr(mobile_tokens, "term", None) == course["term"]
        ):
            webservice_token = getattr(mobile_tokens, "webservice_token", None)
            private_token = getattr(mobile_tokens, "private_token", None)
            if isinstance(webservice_token, str) and isinstance(private_token, str):
                positions_by_module: dict[tuple[int, str], set[int]] = {}
                for position in unresolved_positions:
                    entry = entries[position]
                    key = (
                        _entry_moodle_course_id(entry, index["moodle_course_id"]),
                        str(entry["kind"]),
                    )
                    positions_by_module.setdefault(key, set()).add(position)
                for (moodle_course_id, kind), positions in sorted(positions_by_module.items()):
                    if kind not in {"assign", "quiz"}:
                        continue
                    prefetched_kind = (
                        module_bulk_prefetched_kinds is not None
                        and kind in module_bulk_prefetched_kinds
                    )
                    if not prefetched_kind:
                        module_bulk_calls += 1
                    submission_failures: set[int] = set()
                    try:
                        module_details = (
                            (module_bulk_prefetched or {}).get((moodle_course_id, kind), {})
                            if prefetched_kind
                            else timed_stage(
                                "activity_snapshot_module_bulk_capture",
                                partial(
                                    module_bulk_method,
                                    webservice_token=webservice_token,
                                    private_token=private_token,
                                    term=course["term"],
                                    course_id=moodle_course_id,
                                    kind=kind,
                                ),
                                telemetry=self._telemetry,
                                fields={
                                    **fields,
                                    "moodle_course_id": moodle_course_id,
                                    "kind": kind,
                                    "activity_count": len(positions),
                                },
                            )
                        )
                        if not isinstance(module_details, dict):
                            raise InvalidMoodleResponse("activity_module_bulk_shape")
                        submission_method = getattr(
                            self._client, "fetch_assignment_submissions_bulk", None
                        )
                        if kind == "assign" and callable(submission_method):
                            assignment_ids: list[int] = []
                            for position in positions:
                                indexed_entry = entries[position]
                                detail = module_details.get(str(indexed_entry["source_id"]))
                                if (
                                    isinstance(detail, dict)
                                    and type(detail.get("_bulk_assignment_id")) is int
                                ):
                                    assignment_ids.append(int(detail["_bulk_assignment_id"]))
                            assignment_ids = sorted(set(assignment_ids))
                            if assignment_ids:
                                submission_bulk_calls += 1
                                try:
                                    submission_details = timed_stage(
                                        "activity_snapshot_submission_bulk_capture",
                                        partial(
                                            submission_method,
                                            webservice_token=webservice_token,
                                            term=course["term"],
                                            assignment_ids=assignment_ids,
                                        ),
                                        telemetry=self._telemetry,
                                        fields={
                                            **fields,
                                            "moodle_course_id": moodle_course_id,
                                            "assignment_count": len(assignment_ids),
                                        },
                                    )
                                    if not isinstance(submission_details, dict):
                                        raise InvalidMoodleResponse("assignment_submission_shape")
                                    failed_assignment_ids = submission_details.get(
                                        "_bulk_failed_assignment_ids", []
                                    )
                                    if not isinstance(failed_assignment_ids, list) or any(
                                        type(value) is not int for value in failed_assignment_ids
                                    ):
                                        raise InvalidMoodleResponse(
                                            "assignment_submission_failure_shape"
                                        )
                                    submission_bulk_failures += len(failed_assignment_ids)
                                    submission_failures.update(failed_assignment_ids)
                                    for source_id, detail in list(module_details.items()):
                                        if not isinstance(detail, dict):
                                            continue
                                        assignment_id = detail.get("_bulk_assignment_id")
                                        status = submission_details.get(str(assignment_id))
                                        if isinstance(status, dict):
                                            module_details[source_id] = {**detail, **status}
                                            submission_bulk_statuses += 1
                                    _emit(
                                        self._telemetry,
                                        "moodle_activity_submission_bulk_completed",
                                        {
                                            **fields,
                                            "moodle_course_id": moodle_course_id,
                                            "assignment_count": len(assignment_ids),
                                            "status_count": len(submission_details) - 1,
                                            "failed_count": len(failed_assignment_ids),
                                        },
                                    )
                                except Exception as error:
                                    submission_bulk_failures += 1
                                    submission_failures.update(assignment_ids)
                                    _emit(
                                        self._telemetry,
                                        "moodle_activity_submission_bulk_unavailable",
                                        {
                                            **fields,
                                            "moodle_course_id": moodle_course_id,
                                            "assignment_count": len(assignment_ids),
                                            "reason": type(error).__name__,
                                            "upstream_class": _classify_upstream(error)[0],
                                        },
                                    )
                    except Exception as error:
                        module_bulk_failures += 1
                        for position in positions:
                            structured_failure_reasons[position] = "module_bulk_unavailable"
                        _emit(
                            self._telemetry,
                            "moodle_activity_module_bulk_unavailable",
                            {
                                **fields,
                                "moodle_course_id": moodle_course_id,
                                "kind": kind,
                                "reason": (
                                    error.reason
                                    if isinstance(error, InvalidMoodleResponse)
                                    else type(error).__name__
                                ),
                                "upstream_class": _classify_upstream(error)[0],
                                "activity_count": len(positions),
                            },
                        )
                        continue
                    module_bulk_successes = 0
                    for position in positions:
                        entry = entries[position]
                        detail = module_details.get(str(entry["source_id"]))
                        assignment_id = (
                            detail.get("_bulk_assignment_id") if isinstance(detail, dict) else None
                        )
                        if type(assignment_id) is int and assignment_id in submission_failures:
                            # The student-status endpoint is required for an
                            # assignment; keep it unresolved so the course
                            # snapshot fails and the previous one is retained.
                            unresolved_positions.add(position)
                            structured_failure_reasons[position] = (
                                "assignment_submission_unavailable"
                            )
                            continue
                        if not isinstance(detail, dict) or _bulk_detail_has_missing_required_fields(
                            detail, kind=kind
                        ):
                            reason = (
                                "activity_missing_from_module_bulk_response"
                                if not isinstance(detail, dict)
                                else "missing_module_bulk_fields"
                            )
                            # A type-specific response can reveal a missing
                            # required field even when the generic bulk path
                            # had marked that activity complete. Keep it
                            # unresolved so only this course is marked failed.
                            unresolved_positions.add(position)
                            structured_failure_reasons[position] = reason
                            _emit(
                                self._telemetry,
                                "moodle_activity_module_bulk_detail_failed",
                                {
                                    **fields,
                                    "source_id": entry["source_id"],
                                    "kind": kind,
                                    "reason": reason,
                                },
                            )
                            continue
                        clean_detail = _clean_bulk_detail(detail)
                        activities[position] = {
                            **entry,
                            **clean_detail,
                            "files": [],
                            "term": course["term"],
                        }
                        unresolved_positions.discard(position)
                        module_bulk_count += 1
                        module_bulk_successes += 1
                        unresolved_fields = bulk_gap_fields.pop(position, None)
                        if unresolved_fields:
                            _emit(
                                self._telemetry,
                                "moodle_activity_bulk_detail_resolved",
                                {
                                    **fields,
                                    "source_id": entry["source_id"],
                                    "kind": kind,
                                    "missing_fields": unresolved_fields,
                                    "resolved_by": "module_bulk",
                                    "endpoint": (
                                        "mod_assign_get_assignments"
                                        if kind == "assign"
                                        else "mod_quiz_get_quizzes_by_courses"
                                    ),
                                    "description_present": (
                                        detail.get("_bulk_description_present") is True
                                    ),
                                    "attachment_count": len(
                                        clean_detail.get("attachments", [])
                                        if isinstance(clean_detail.get("attachments"), list)
                                        else []
                                    ),
                                },
                            )
                        bulk_submission_unknown += int(
                            clean_detail.get("submission_state") == "unknown"
                        )
                    if module_bulk_successes:
                        _emit(
                            self._telemetry,
                            "moodle_activity_structured_detail_completed",
                            {
                                **fields,
                                "moodle_course_id": moodle_course_id,
                                "kind": kind,
                                "reason": "module_bulk_fields_complete",
                                "activity_count": module_bulk_successes,
                            },
                        )
        structured_failures: list[dict[str, object]] = []
        for position in sorted(unresolved_positions):
            entry = entries[position]
            reason = structured_failure_reasons.get(position, "structured_detail_unavailable")
            kind = str(entry["kind"])
            _count_structured_failure(fallback_by_kind, fallback_reasons, kind, reason)
            failure: dict[str, object] = {
                **fields,
                "source_id": entry["source_id"],
                "kind": kind,
                "reason": reason,
                "stage": "moodle_structured_activity_detail",
                "endpoint_strategy": "structured_only",
            }
            gap_fields = bulk_gap_fields.get(position)
            if gap_fields:
                failure["missing_fields"] = gap_fields
            structured_failures.append(failure)
            _emit(self._telemetry, "activity_snapshot_activity_failed", failure)
            _emit(self._telemetry, "moodle_activity_structured_detail_failed", failure)
        metrics: dict[str, object] = {
            "reused_count": reused_count,
            "bulk_count": bulk_count,
            "bulk_submission_unknown": bulk_submission_unknown,
            "bulk_detail_gaps": bulk_detail_gaps,
            "structured_detail_failures": len(structured_failures),
            "module_bulk_count": module_bulk_count,
            "module_bulk_calls": module_bulk_calls,
            "module_bulk_failures": module_bulk_failures,
            "submission_bulk_calls": submission_bulk_calls,
            "submission_bulk_failures": submission_bulk_failures,
            "submission_bulk_statuses": submission_bulk_statuses,
            "updates_checked": updates_checked,
            "updates_changed": updates_changed,
            "fallback_by_kind": fallback_by_kind,
            "fallback_reasons": fallback_reasons,
        }
        if structured_failures:
            raise ActivitySnapshotCaptureFailed(
                failed_count=len(structured_failures),
                first_reason=str(structured_failures[0]["reason"]),
                metrics=metrics,
            )
        snapshot = {
            "course_id": course_id,
            "term": course["term"],
            "synced_at": datetime.fromtimestamp(now, UTC).isoformat().replace("+00:00", "Z"),
            "activities": cast(list[dict[str, Any]], activities),
        }
        payload_bytes = len(
            json.dumps(snapshot, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
        )

        def persist() -> None:
            if pending_saves is None:
                snapshots.save(course_id, snapshot)
                return
            validate_snapshot = getattr(snapshots, "validate_snapshot", None)
            if callable(validate_snapshot):
                validate_snapshot(course_id, snapshot)
            pending_saves.append((course_id, snapshot))

        timed_stage(
            "activity_snapshot_queue" if pending_saves is not None else "activity_snapshot_persist",
            persist,
            telemetry=self._telemetry,
            fields={
                **fields,
                "activity_count": len(activities),
                "snapshot_payload_bytes": payload_bytes,
                "reused_count": reused_count,
                "bulk_count": bulk_count,
                "bulk_submission_unknown": bulk_submission_unknown,
                "bulk_detail_gaps": bulk_detail_gaps,
                "submission_bulk_calls": submission_bulk_calls,
                "submission_bulk_failures": submission_bulk_failures,
                "submission_bulk_statuses": submission_bulk_statuses,
                "updates_checked": updates_checked,
                "updates_changed": updates_changed,
            },
        )
        return {
            "activity_count": len(activities),
            "snapshot_payload_bytes": payload_bytes,
            **metrics,
        }

    def authorize_saved(
        self, user_id: str, course_id: str, detail: dict[str, Any], *, now: int
    ) -> dict[str, Any]:
        # A normal read never calls Moodle, renews a session or refreshes a token.
        files = []
        try:
            tokens = self._tokens.load(user_id, now=now)
            if tokens is not None and tokens.term == detail["term"]:
                for attachment in detail["attachments"]:
                    files.append(
                        {
                            "name": attachment["name"],
                            "url": _private_file_url(
                                attachment["url"],
                                "/" + detail["term"].replace("-", ""),
                                tokens.private_token,
                            ),
                            "size": 0,
                            "mime_type": guess_type(attachment["name"])[0]
                            or "application/octet-stream",
                        }
                    )
        except (MoodleTokenStoreUnavailable, ValueError) as error:
            _emit(
                self._telemetry,
                "activity_snapshot_download_unavailable",
                {
                    "course_id": course_id,
                    "source_id": detail["source_id"],
                    "reason": type(error).__name__,
                    "stage": "saved_download_authorization",
                },
            )
        return {**detail, "files": files}

    def list_activities(self, user_id: str, course_id: str, *, now: int) -> dict[str, object]:
        course, session, moodle_id = self._source(user_id, course_id, now)
        return self._activity_index(course, session, moodle_id)

    def _activity_index(
        self,
        course: dict[str, Any],
        session: "_LazyUFMGSession",
        moodle_id: int,
        discovered_entry: dict[str, object] | None = None,
    ) -> dict[str, object]:
        course_id = course["id"]

        shared_candidates = (
            discovered_entry.get("activity_candidates")
            if isinstance(discovered_entry, dict)
            else None
        )
        if isinstance(shared_candidates, list) and all(
            isinstance(candidate, dict) for candidate in shared_candidates
        ):
            entries = cast(list[dict[str, object]], shared_candidates)
            _emit(
                self._telemetry,
                "moodle_activity_index_reused",
                {
                    "course_id": course_id,
                    "course_code": course["code"],
                    "moodle_course_id": moodle_id,
                    "activity_count": len(entries),
                    "source": "shared_course_discovery",
                },
            )
            timed_stage(
                "course_activity_index",
                lambda: None,
                telemetry=self._telemetry,
                fields={
                    "course_id": course_id,
                    "course_code": course["code"],
                    "moodle_course_id": moodle_id,
                    "cache_hit": True,
                    "activity_count": len(entries),
                },
            )
            return {
                "activities": entries,
                "course_id": course_id,
                "term": course["term"],
                "moodle_course_id": str(moodle_id),
            }

        entries = timed_stage(
            "course_activity_index",
            lambda: self._client.list_activities(
                session.token, term=course["term"], course_id=moodle_id, course_code=course["code"]
            ),
            telemetry=self._telemetry,
            fields={
                "course_id": course_id,
                "course_code": course["code"],
                "moodle_course_id": moodle_id,
            },
        )
        _emit(
            self._telemetry,
            "course_activities_loaded",
            {"course_id": course_id, "activity_count": len(entries), "term": course["term"]},
        )
        return {
            "activities": entries,
            "course_id": course_id,
            "term": course["term"],
            "moodle_course_id": str(moodle_id),
        }
