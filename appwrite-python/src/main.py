"""Appwrite Function entrypoint for the Frequência UFMG API."""

import json
import re
import secrets
from collections.abc import Callable, Mapping
from contextvars import ContextVar
from os import environ
from pathlib import Path
from sys import path as module_search_path
from threading import Lock
from time import perf_counter, time
from typing import Any, cast

from appwrite.client import Client
from appwrite.enums.execution_method import ExecutionMethod
from appwrite.services.functions import Functions
from appwrite.services.tables_db import TablesDB

module_search_path.insert(0, str(Path(__file__).resolve().parent))
development_domain = Path(__file__).resolve().parents[2] / "backend" / "src"
module_search_path.insert(0, str(development_domain))

from frequencia_ufmg.models import DecisaoHorario, RascunhoCadastro  # noqa: E402

from academic_date_repository import (  # noqa: E402
    AcademicDateRepository,
    InvalidAcademicDate,
)
from academic_sync_job import (  # noqa: E402
    REAUTHENTICATION_FAILURE_CODE,
    AcademicSyncJob,
    InvalidJob,
    JobCipher,
)
from academic_sync_progress import AcademicSyncProgress  # noqa: E402
from activity_snapshot_repository import (  # noqa: E402
    ActivitySnapshotMissing,
    ActivitySnapshotRepository,
    InvalidActivitySnapshot,
)
from appwrite_storage import StorageNotProvisioned, StorageUnavailable  # noqa: E402
from attendance_service import InvalidAttendanceRequest, evaluate_attendance  # noqa: E402
from checkpoint_service import validate_checkpoint_payload  # noqa: E402
from course_activities import (  # noqa: E402
    DEFAULT_ACTIVITY_SNAPSHOT_CONCURRENCY,
    MAX_ACTIVITY_SNAPSHOT_CONCURRENCY,
    MIN_ACTIVITY_SNAPSHOT_CONCURRENCY,
    CourseActivityService,
    CourseMoodleNotLinked,
)
from course_repository import (  # noqa: E402
    CourseRepository,
    DuplicateCourseCode,
    validate_course_id,
)
from course_service import InvalidCourse  # noqa: E402
from course_sync_policy import AdaptiveTeachingPlanImporter, CourseSyncPolicy  # noqa: E402
from credential_lifetime import (  # noqa: E402
    CredentialLifetimeRecorder,
    LifetimeTrackingUFMGSessionStore,
    lifetime_recorder,
)
from diario_grade_snapshot import (  # noqa: E402
    DiarioGradeSnapshotRepository,
    DiarioGradeSnapshotService,
)
from diario_grades import DiarioGradesClient  # noqa: E402
from draft_repository import DraftRepository  # noqa: E402
from firebase_app_check import (  # noqa: E402
    FirebaseAppIdentity,
    InvalidAppCheck,
    verify_firebase_app_check,
)
from firebase_identity import (  # noqa: E402
    InvalidIdentity,
    firebase_bearer_token,
    verify_firebase_identity,
)
from firestore_rest import (  # noqa: E402
    FirestoreAccessDenied,
    FirestoreConflict,
    FirestoreNotFound,
    FirestoreRateLimited,
    FirestoreRequestRejected,
    FirestoreRestClient,
    FirestoreUnavailable,
)
from moodle_calendar_state import MoodleCalendarState  # noqa: E402
from moodle_content_discovery import MoodleContentDiscoveryService  # noqa: E402
from moodle_date_import import MoodleDateImportService  # noqa: E402
from moodle_diario_plan import MoodleDiarioPlanService  # noqa: E402
from moodle_grade_snapshot import (  # noqa: E402
    MoodleGradeSnapshotRepository,
    MoodleGradeSnapshotService,
)
from moodle_inbox_snapshot import (  # noqa: E402
    MoodleInboxSnapshotRepository,
    MoodleInboxSnapshotService,
)
from moodle_material import MoodleMaterialService  # noqa: E402
from moodle_material_catalog import MoodleMaterialCatalogService  # noqa: E402
from moodle_material_catalog_repository import (  # noqa: E402
    InvalidMoodleMaterialCatalog,
    MoodleMaterialCatalogRepository,
)
from moodle_mobile_capability import MoodleMobileCapabilityService  # noqa: E402
from moodle_notice_snapshot import (  # noqa: E402
    MoodleNoticeSnapshotRepository,
    MoodleNoticeSnapshotService,
)
from moodle_structured_dates import (  # noqa: E402
    InvalidMoodleResponse,
    MoodleStructuredDatesClient,
    MoodleUnavailable,
)
from moodle_sync import MoodleSyncService  # noqa: E402
from moodle_teaching_plan_import import MoodleTeachingPlanImportService  # noqa: E402
from moodle_token_renewal import (  # noqa: E402
    AutoRenewingMoodleClient,
    MoodleCredentialRecovery,
)
from moodle_token_store import (  # noqa: E402
    AppwriteMoodleTokenStore,
    MoodleAuthorizationRequired,
    MoodleTokenCipher,
    MoodleTokenStoreUnavailable,
    RequestCachedMoodleTokenStore,
)
from official_calendar_repository import OfficialCalendarSessionRepository  # noqa: E402
from official_calendar_service import (  # noqa: E402
    InvalidOfficialCalendarRequest,
    OfficialCalendarService,
)
from overview_repository import (  # noqa: E402
    AcademicOverviewRepository,
    OverviewTooLarge,
)
from pendency_repository import PendencyRepository  # noqa: E402
from quota_guard import (  # noqa: E402
    AppwriteSecurityStore,
    RateLimitExceeded,
    ReplayDetected,
    SecurityStoreUnavailable,
)
from schedule_repository import (  # noqa: E402
    DestructiveScheduleChange,
    ScheduleRepository,
)
from schedule_service import InvalidSchedule, ScheduleOverlap  # noqa: E402
from session_repository import SessionMutationRepository  # noqa: E402
from session_service import (  # noqa: E402
    InactiveAttendanceSession,
    InvalidSessionMutation,
)
from siga_offers import (  # noqa: E402
    InvalidOffers,
    OfferRefresh,
    OfferRepository,
    OffersUnavailable,
    SigaOfferClient,
)
from siga_refresh import OnDemandSigaSync, SigaRefreshState  # noqa: E402
from siga_refresh import max_age_days as siga_max_age_days  # noqa: E402
from siga_study_plan import (  # noqa: E402
    SigaStudyPlanClient,
    SigaStudyPlanSync,
    StudyPlanRepository,
)
from teaching_plan_reconciliation import InvalidTeachingPlanReconciliation  # noqa: E402
from teaching_plan_reconciliation_repository import (  # noqa: E402
    TeachingPlanReconciliationRepository,
)
from teaching_plan_repository import (  # noqa: E402
    InvalidTeachingPlan,
    TeachingPlanNotFound,
    TeachingPlanRepository,
)
from telemetry_guard import production_telemetry  # noqa: E402
from ufmg_auth import (  # noqa: E402
    InvalidUFMGCredentials,
    UFMGAuthenticationUnavailable,
    UFMGAuthenticator,
)
from ufmg_course_import import (  # noqa: E402
    InvalidUFMGEnrollmentResponse,
    UFMGCourseImportService,
    UFMGEnrollmentClient,
    UFMGEnrollmentUnavailable,
)
from ufmg_mail import InvalidMail, MailUnavailable, UfmgMailClient  # noqa: E402
from ufmg_official_calendar import (  # noqa: E402
    InvalidOfficialCalendar,
    OfficialCalendarClient,
    OfficialCalendarUnavailable,
)
from ufmg_schedule_import import UFMGScheduleImportService  # noqa: E402
from ufmg_session_service import UFMGSessionService, UFMGSessionVerifier  # noqa: E402
from ufmg_session_store import (  # noqa: E402
    AppwriteUFMGSessionStore,
    InvalidUFMGSession,
    RequestCachedUFMGSessionStore,
    UFMGReauthenticationRequired,
    UFMGSessionCipher,
    UFMGSessionSecrets,
    UFMGSessionStoreUnavailable,
)
from ufmg_sync import UFMGSyncService  # noqa: E402
from unified_academic_sync import UnifiedAcademicSyncService  # noqa: E402

MAX_REQUEST_BYTES = 16_384
_REQUEST_ID: ContextVar[str] = ContextVar("request_id", default="")
_RESPONSE_STATUS: ContextVar[int] = ContextVar("response_status", default=200)
_REQUEST_METRICS: ContextVar["_RequestMetrics | None"] = ContextVar("request_metrics", default=None)
_SAFE_REQUEST_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}")
# 24h: the browser caches the preflight, so reopening the app skips OPTIONS
_PREFLIGHT_MAX_AGE = "86400"


class _RequestMetrics:
    """Accumulate dependency counts safely across overview worker threads."""

    def __init__(
        self, telemetry: Callable[[str, Mapping[str, object]], None] | None = None
    ) -> None:
        self._lock = Lock()
        self._telemetry = telemetry
        self._dependency_sequence = 0
        self._reads = 0
        self._writes = 0
        self._failures = 0
        self._not_found = 0
        self._duration_ms = 0.0
        self._read_duration_ms = 0.0
        self._write_duration_ms = 0.0

    def record(self, event: str, fields: Mapping[str, object]) -> None:
        with self._lock:
            if fields.get("kind") == "read":
                self._reads += 1
            else:
                self._writes += 1
            outcome = fields.get("outcome")
            if outcome == "not_found":
                self._not_found += 1
            elif outcome != "succeeded":
                self._failures += 1
            duration = fields.get("duration_ms")
            if isinstance(duration, int | float):
                self._duration_ms += duration
                if fields.get("kind") == "read":
                    self._read_duration_ms += duration
                else:
                    self._write_duration_ms += duration
            self._dependency_sequence += 1
            enriched = {
                **fields,
                # This makes every dependency call independently searchable;
                # the deduplicator must not collapse two identical reads.
                "dependency_sequence": self._dependency_sequence,
            }
        if self._telemetry is not None:
            try:
                self._telemetry(event, enriched)
            except Exception:
                # Dependency diagnostics must never break the request.
                return

    def snapshot(self) -> dict[str, int | float]:
        with self._lock:
            return {
                "firestore_duration_ms": round(self._duration_ms, 3),
                "firestore_read_duration_ms": round(self._read_duration_ms, 3),
                "firestore_write_duration_ms": round(self._write_duration_ms, 3),
                "firestore_failures": self._failures,
                "firestore_not_found": self._not_found,
                "firestore_reads": self._reads,
                "firestore_writes": self._writes,
            }


def main(context: Any) -> Any:
    """Dispatch one correlated request without making telemetry a dependency."""

    started = perf_counter()
    method = context.req.method.upper()
    path = context.req.path.rstrip("/") or "/"
    request_id = _validated_request_id(context.req.headers)
    metrics = _RequestMetrics(
        lambda event, fields: _academic_sync_telemetry(
            context, event, {"request_id": request_id, **fields}
        )
    )
    request_token = _REQUEST_ID.set(request_id)
    status_token = _RESPONSE_STATUS.set(200)
    metrics_token = _REQUEST_METRICS.set(metrics)
    try:
        result = _dispatch(context)
        _log(
            context,
            "request_completed",
            duration_ms=_elapsed_ms(started),
            method=method,
            request_id=request_id,
            route=_route_name(path),
            status=_RESPONSE_STATUS.get(),
            **metrics.snapshot(),
        )
        return result
    except FirestoreRateLimited as error:
        _error(
            context,
            "resource_exhausted",
            duration_ms=_elapsed_ms(started),
            error_code=error.error_code,
            method=method,
            request_id=request_id,
            retry_after=error.retry_after,
            route=_route_name(path),
            status_code=error.status_code,
            **metrics.snapshot(),
        )
        extra_headers = (
            {"Retry-After": str(error.retry_after)} if error.retry_after is not None else None
        )
        return _respond(
            context,
            {"error": "rate_limited", "error_code": error.error_code},
            error.status_code,
            _allowed_origin(_header(context.req.headers, "origin")),
            extra_headers,
        )
    except Exception:
        _error(
            context,
            "request_failed",
            duration_ms=_elapsed_ms(started),
            method=method,
            request_id=request_id,
            route=_route_name(path),
            **metrics.snapshot(),
        )
        raise
    finally:
        _REQUEST_METRICS.reset(metrics_token)
        _RESPONSE_STATUS.reset(status_token)
        _REQUEST_ID.reset(request_token)


def _dispatch(context: Any) -> Any:
    """Apply bounded browser, payload, authentication, and route guards."""

    method = context.req.method.upper()
    path = context.req.path.rstrip("/") or "/"
    headers = context.req.headers
    if method == "POST" and path == "/internal/academic-sync":
        return _academic_sync_worker(context)
    origin = _header(headers, "origin")
    allowed_origin = _allowed_origin(origin)

    if origin and allowed_origin is None:
        _error(context, "origin_rejected")
        return _respond(context, {"error": "origin_forbidden"}, 403)
    if method == "OPTIONS" and _is_public_api_path(path):
        return _respond(
            context,
            {},
            204,
            allowed_origin,
            {
                "Access-Control-Allow-Headers": (
                    "Authorization,Content-Type,X-Firebase-AppCheck,X-Request-ID,X-Academic-Contract"
                ),
                "Access-Control-Allow-Methods": "GET,POST,PUT,DELETE,OPTIONS",
                "Access-Control-Max-Age": _PREFLIGHT_MAX_AGE,
            },
        )

    payload_error = _payload_error(headers, context.req.body_binary)
    if payload_error:
        status = 413 if payload_error == "payload_too_large" else 400
        _error(context, payload_error)
        return _respond(context, {"error": payload_error}, status, allowed_origin)

    if method == "GET" and path == "/v1/identity":
        return _identity(context, allowed_origin)
    if method == "POST" and path == "/v1/attendance/evaluate":
        return _attendance(context, allowed_origin)
    if method == "GET" and path == "/v1/overview":
        return _overview(context, allowed_origin)
    if method == "GET" and path == "/v1/courses":
        return _courses_list(context, allowed_origin)
    if method == "GET" and path == "/v1/moodle/dates":
        return _academic_dates(context, allowed_origin)
    if method == "GET" and path == "/v1/moodle/materials":
        return _moodle_material_catalog(context, allowed_origin)
    if path == "/v1/ufmg/session" and method in {"GET", "POST", "DELETE"}:
        return _ufmg_session(context, allowed_origin, method)
    if path == "/v1/account/data" and method == "DELETE":
        return _account_data_delete(context, allowed_origin)
    if path == "/v1/ufmg/import/courses" and method == "POST":
        return _ufmg_course_import(context, allowed_origin)
    if path == "/v1/ufmg/import/schedules" and method == "POST":
        return _ufmg_schedule_import(context, allowed_origin)
    if path == "/v1/ufmg/import/dates" and method == "POST":
        return _moodle_date_import(context, allowed_origin)
    if path == "/v1/ufmg/discover/content" and method == "POST":
        return _moodle_content_discovery(context, allowed_origin)
    if path == "/v1/ufmg/moodle/capabilities" and method == "POST":
        return _moodle_mobile_capability(context, allowed_origin)
    if path == "/v1/ufmg/moodle/token-diagnostics" and method == "POST":
        return _moodle_token_diagnostics(context, allowed_origin)
    if path == "/v1/ufmg/moodle/material-files" and method == "POST":
        return _moodle_material_files(context, allowed_origin)
    if path == "/v1/ufmg/moodle/diario-plan" and method == "POST":
        return _moodle_diario_plan(context, allowed_origin)
    if path == "/v1/ufmg/import/teaching-plan" and method == "POST":
        return _moodle_teaching_plan_import(context, allowed_origin)
    if path == "/v1/ufmg/import/teaching-plans" and method == "POST":
        return _moodle_teaching_plan_import_batch(context, allowed_origin)
    if path == "/v1/ufmg/reconcile/teaching-plan" and method == "POST":
        return _teaching_plan_reconciliation(context, allowed_origin)
    if path == "/v1/ufmg/sync/moodle" and method == "POST":
        return _moodle_sync(context, allowed_origin)
    if path == "/v1/ufmg/sync/job" and method == "GET":
        return _academic_sync_job_status(context, allowed_origin)
    if path == "/v1/ufmg/sync/all" and method == "POST":
        return _unified_academic_sync(context, allowed_origin)
    if path == "/v1/calendar/official/preview" and method == "POST":
        return _official_calendar(context, allowed_origin, apply=False)
    if path == "/v1/calendar/official/apply" and method == "POST":
        return _official_calendar(context, allowed_origin, apply=True)
    if path == "/v1/ufmg/sync" and method == "POST":
        return _ufmg_sync(context, allowed_origin)
    if path == "/v1/ufmg/sync/siga" and method == "POST":
        return _ufmg_sync(context, allowed_origin, siga_only=True)
    if path == "/v1/offers/refresh" and method == "POST":
        return _class_offers_refresh(context, allowed_origin)
    if path == "/v1/ufmg/mail" and method == "GET":
        return _ufmg_mail(context, allowed_origin, None)
    mail_message = re.fullmatch(r"/v1/ufmg/mail/messages/([0-9A-F]{32})", path)
    if mail_message and method == "GET":
        return _ufmg_mail(context, allowed_origin, mail_message.group(1))
    if path == "/v1/schedule/pendencies" and method == "GET":
        return _schedule_pendencies_list(context, allowed_origin)
    pendency_decision = re.fullmatch(r"/v1/schedule/pendencies/([^/]+)/decision", path)
    if pendency_decision and method == "POST":
        return _schedule_pendency_decision(context, allowed_origin, pendency_decision.group(1))
    if path == "/v1/registration/drafts" and method == "POST":
        return _registration_draft_save(context, allowed_origin)
    if path == "/v1/registration/drafts" and method == "GET":
        return _registration_drafts_list(context, allowed_origin)
    draft_delete = re.fullmatch(r"/v1/registration/drafts/([^/]+)", path)
    if draft_delete and method == "DELETE":
        return _registration_draft_delete(context, allowed_origin, draft_delete.group(1))
    session_mutation = _session_mutation_path(path)
    if method == "PUT" and session_mutation is not None:
        course_id, session_id, mutation = session_mutation
        return _session_mutation(
            context,
            allowed_origin,
            course_id,
            session_id,
            mutation,
        )
    if (
        path.startswith("/v1/courses/")
        and path.endswith("/schedule")
        and method
        in {
            "GET",
            "PUT",
        }
    ):
        course_id = path.removeprefix("/v1/courses/").removesuffix("/schedule")
        return _schedule(context, allowed_origin, method, course_id)
    policy_route = re.fullmatch(r"/v1/courses/([^/]+)/plan-sync", path)
    if policy_route and method in {"GET", "PUT"}:
        return _course_plan_sync_policy(context, allowed_origin, method, policy_route.group(1))
    workspace = re.fullmatch(r"/v1/courses/([^/]+)/(dates|plan|activities)(?:/([^/]+))?", path)
    if workspace and method in {"GET", "PUT", "DELETE"}:
        return _course_workspace(
            context,
            allowed_origin,
            method,
            workspace.group(1),
            workspace.group(2),
            workspace.group(3),
        )
    if path.startswith("/v1/courses/") and method in {"PUT", "DELETE"}:
        return _course_mutation(context, allowed_origin, method, path.removeprefix("/v1/courses/"))
    return _respond(context, {"error": "not_found"}, 404, allowed_origin)


def _schedule(context: Any, origin: str | None, method: str, course_id: str) -> Any:
    user_id, rejected = _authentication(context, origin, f"/v1/courses/schedule/{method.lower()}")
    if rejected is not None:
        return rejected
    if method == "PUT" and environ.get("ENABLE_SCHEDULE_WRITES", "").lower() != "true":
        return _schedule_error(context, origin, "schedule_writes_disabled", 503)
    try:
        valid_id = validate_course_id(course_id)
        repository = _schedule_repository(context.req.headers, cast(str, user_id))
        result = (
            repository.get_schedule(valid_id)
            if method == "GET"
            else repository.save_schedule(valid_id, context.req.body_json)
        )
    except ScheduleOverlap:
        return _schedule_error(context, origin, "schedule_overlap", 409)
    except DestructiveScheduleChange as error:
        return _schedule_error(
            context,
            origin,
            "schedule_destructive_conflict",
            409,
            destructive_sessions=error.count,
        )
    except (InvalidSchedule, InvalidCourse, TypeError, ValueError):
        error_code = "schedule_data_invalid" if method == "GET" else "schedule_rejected"
        return _schedule_error(context, origin, error_code, 500 if method == "GET" else 400)
    except FirestoreRequestRejected:
        error_code = "schedule_data_invalid" if method == "GET" else "schedule_rejected"
        return _schedule_error(context, origin, error_code, 500 if method == "GET" else 400)
    except FirestoreNotFound:
        return _schedule_error(context, origin, "course_not_found", 404)
    except FirestoreAccessDenied:
        return _schedule_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _schedule_error(context, origin, "course_store_unavailable", 503)
    event = "schedule_preview_succeeded" if method == "GET" else "schedule_save_succeeded"
    _log(context, event, **result["changes"])
    return _respond(context, result, origin=origin)


def _appwrite_client(headers: dict[str, str]) -> Client:
    """Build the Appwrite client used by the persistence repositories."""
    values = {
        "endpoint": environ.get("APPWRITE_FUNCTION_API_ENDPOINT"),
        "project": environ.get("APPWRITE_FUNCTION_PROJECT_ID"),
        "key": _header(headers, "x-appwrite-key"),
    }
    if any(not value for value in values.values()):
        raise SecurityStoreUnavailable("appwrite client unavailable")
    return (
        Client()
        .set_endpoint(cast(str, values["endpoint"]))
        .set_project(cast(str, values["project"]))
        .set_key(cast(str, values["key"]))
    )


def _appwrite_database_id() -> str:
    """Banco existente (SECURITY_DATABASE_ID) que guarda segurança/sessões,
    pendências de horário e rascunhos de cadastro."""
    database = environ.get("SECURITY_DATABASE_ID", "")
    if not database:
        raise SecurityStoreUnavailable("appwrite database not configured")
    return database


def _pendency_repository(headers: dict[str, str]) -> PendencyRepository:
    return PendencyRepository(_appwrite_client(headers), database_id=_appwrite_database_id())


def _draft_repository(headers: dict[str, str]) -> DraftRepository:
    return DraftRepository(_appwrite_client(headers), database_id=_appwrite_database_id())


def _public_pendency(document: Mapping[str, Any]) -> dict[str, Any]:
    """Expose one persisted pendency without its internal apply payload."""
    return {
        "id": str(document.get("$id", "")),
        "course_id": document.get("course_id"),
        "course_code": document.get("course_code"),
        "course_name": document.get("course_name"),
        "current_schedule": document.get("current_schedule"),
        "new_schedule": document.get("new_schedule"),
        "reason": document.get("reason"),
        "decision": document.get("decision"),
        "status": document.get("status"),
        "created_at": document.get("created_at"),
        "updated_at": document.get("updated_at"),
    }


def _pend_error(context: Any, origin: str | None, error: str, status: int, **fields: Any) -> Any:
    _error(context, error, **fields)
    return _respond(context, {"error": error, **fields}, status, origin)


def _draft_error(context: Any, origin: str | None, error: str, status: int, **fields: Any) -> Any:
    _error(context, error, **fields)
    return _respond(context, {"error": error, **fields}, status, origin)


def _schedule_pendencies_list(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/schedule/pendencies/get")
    if rejected is not None:
        return rejected
    try:
        documents = _pendency_repository(context.req.headers).list_pendencies(
            user_id=cast(str, user_id)
        )
    except SecurityStoreUnavailable:
        return _pend_error(context, origin, "pendency_store_unavailable", 503)
    except (StorageNotProvisioned, StorageUnavailable):
        return _pend_error(context, origin, "pendency_store_unavailable", 503)
    items = [_public_pendency(document) for document in documents]
    _log(context, "schedule_pendencies_listed", count=len(items))
    return _respond(context, {"pendencies": items}, origin=origin)


def _apply_pendency_payload(context: Any, user_id: str, document: Mapping[str, Any]) -> bool:
    """Apply the stored schedule change through the safe update flow.

    Every other course schedule is loaded so the overlap check sees the real
    conflict, and ``confirm_destructive`` stays False so sessions with
    attendance evidence raise ``DestructiveScheduleChange`` instead of being
    deleted.
    """
    raw = document.get("payload")
    if not isinstance(raw, str) or not raw:
        return False
    payload = json.loads(raw)
    if not isinstance(payload, Mapping):
        raise ValueError("invalid pendency payload")
    course_id = str(document.get("course_id", ""))
    course_repository = _course_repository(context.req.headers, user_id)
    course = course_repository.get_course(course_id)
    all_courses = course_repository.list_courses()
    if not any(str(item.get("id")) == course_id for item in all_courses):
        all_courses.append(course)
    schedule_repository = _schedule_repository(context.req.headers, user_id)
    schedules = schedule_repository.load_import_schedules(all_courses)
    schedule_repository.save_import_schedule(
        course_id,
        {**payload, "confirm_destructive": False},
        schedules,
    )
    return True


def _schedule_pendency_decision(context: Any, origin: str | None, pendency_id: str) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/schedule/pendencies/decision/post")
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if not isinstance(payload, Mapping) or not isinstance(payload.get("decision"), str):
        return _pend_error(context, origin, "pendency_decision_invalid", 400)
    try:
        decisao = DecisaoHorario(cast(str, payload["decision"]))
    except ValueError:
        return _pend_error(context, origin, "pendency_decision_invalid", 400)
    if decisao is DecisaoHorario.PENDENTE:
        return _pend_error(context, origin, "pendency_decision_invalid", 400)
    try:
        repository = _pendency_repository(context.req.headers)
    except SecurityStoreUnavailable:
        return _pend_error(context, origin, "pendency_store_unavailable", 503)
    try:
        document = repository.get_pendency(pendency_id, cast(str, user_id))
    except (StorageNotProvisioned, StorageUnavailable):
        return _pend_error(context, origin, "pendency_store_unavailable", 503)
    if document is None:
        return _pend_error(context, origin, "pendency_not_found", 404)
    applied = False
    if decisao is DecisaoHorario.APLICAR_MUDANCA:
        try:
            applied = _apply_pendency_payload(context, cast(str, user_id), document)
        except DestructiveScheduleChange as error:
            return _pend_error(
                context,
                origin,
                "pendency_apply_conflict",
                409,
                destructive_sessions=error.count,
            )
        except ScheduleOverlap:
            return _pend_error(context, origin, "pendency_apply_conflict", 409)
        except FirestoreNotFound:
            return _pend_error(context, origin, "course_not_found", 404)
        except FirestoreAccessDenied:
            return _pend_error(context, origin, "course_access_denied", 403)
        except (
            FirestoreUnavailable,
            FirestoreRequestRejected,
            InvalidSchedule,
            InvalidCourse,
            TypeError,
            ValueError,
        ):
            return _pend_error(context, origin, "pendency_apply_failed", 503)
    try:
        updated = repository.update_decision(
            pendency_id, cast(str, user_id), decisao.value, "resolved"
        )
    except (StorageNotProvisioned, StorageUnavailable):
        updated = False
    if not updated:
        return _pend_error(context, origin, "pendency_store_unavailable", 503)
    _log(
        context,
        "schedule_pendency_decided",
        applied=applied,
        course_id=document.get("course_id"),
        decision=decisao.value,
        pendency_id=pendency_id,
    )
    return _respond(
        context,
        {
            "applied": applied,
            "pendency": {
                **_public_pendency(document),
                "decision": decisao.value,
                "id": pendency_id,
                "status": "resolved",
            },
        },
        origin=origin,
    )


def _public_draft(document: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "id": str(document.get("$id", "")),
        "course_id": document.get("course_id"),
        "course_code": document.get("course_code"),
        "session_id": document.get("session_id"),
        "form_data": document.get("form_data"),
        "last_error": document.get("last_error"),
        "attempt_count": document.get("attempt_count"),
        "created_at": document.get("created_at"),
        "updated_at": document.get("updated_at"),
    }


def _registration_draft_save(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/registration/drafts/post")
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if not isinstance(payload, Mapping):
        return _draft_error(context, origin, "draft_rejected", 400)
    course_id = payload.get("course_id")
    course_code = payload.get("course_code")
    session_id = payload.get("session_id")
    form_data = payload.get("form_data")
    if (
        not isinstance(course_id, str)
        or not isinstance(course_code, str)
        or not isinstance(session_id, str)
        or not isinstance(form_data, dict)
    ):
        return _draft_error(context, origin, "draft_rejected", 400)
    try:
        validate_course_id(course_id)
    except (InvalidCourse, ValueError):
        return _draft_error(context, origin, "draft_rejected", 400)
    last_error = payload.get("last_error")
    if not isinstance(last_error, str):
        last_error = None
    attempt_count = payload.get("attempt_count", 1)
    if not isinstance(attempt_count, int) or isinstance(attempt_count, bool) or attempt_count < 1:
        attempt_count = 1
    try:
        repository = _draft_repository(context.req.headers)
    except SecurityStoreUnavailable:
        return _draft_error(context, origin, "draft_store_unavailable", 503)
    rascunho = RascunhoCadastro(course_code, session_id, form_data)
    try:
        draft_id = repository.save_draft(
            user_id=cast(str, user_id),
            course_id=course_id,
            course_code=course_code,
            session_id=session_id,
            form_data=rascunho.dados,
            last_error=last_error,
            attempt_count=attempt_count,
        )
    except (InvalidCourse, TypeError, ValueError):
        return _draft_error(context, origin, "draft_rejected", 400)
    except (StorageNotProvisioned, StorageUnavailable):
        return _draft_error(context, origin, "draft_store_unavailable", 503)
    _log(
        context,
        "registration_draft_saved",
        attempt_count=attempt_count,
        course_code=course_code,
        course_id=course_id,
        draft_id=draft_id,
        session_id=session_id,
    )
    return _respond(context, {"draft": {"id": draft_id}}, origin=origin)


def _registration_drafts_list(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/registration/drafts/get")
    if rejected is not None:
        return rejected
    try:
        documents = _draft_repository(context.req.headers).list_drafts(user_id=cast(str, user_id))
    except SecurityStoreUnavailable:
        return _draft_error(context, origin, "draft_store_unavailable", 503)
    except (StorageNotProvisioned, StorageUnavailable):
        return _draft_error(context, origin, "draft_store_unavailable", 503)
    items = [_public_draft(document) for document in documents]
    _log(context, "registration_drafts_listed", count=len(items))
    return _respond(context, {"drafts": items}, origin=origin)


def _registration_draft_delete(context: Any, origin: str | None, draft_id: str) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/registration/drafts/delete")
    if rejected is not None:
        return rejected
    try:
        repository = _draft_repository(context.req.headers)
    except SecurityStoreUnavailable:
        return _draft_error(context, origin, "draft_store_unavailable", 503)
    try:
        deleted = repository.delete_draft(draft_id, cast(str, user_id))
    except (StorageNotProvisioned, StorageUnavailable):
        return _draft_error(context, origin, "draft_store_unavailable", 503)
    if not deleted:
        return _draft_error(context, origin, "draft_not_found", 404)
    _log(context, "registration_draft_deleted", draft_id=draft_id)
    return _respond(context, {"deleted": True, "id": draft_id}, origin=origin)


def _identity(context: Any, origin: str | None) -> Any:
    _, rejected = _authentication(context, origin, "/v1/identity")
    if rejected is not None:
        return rejected
    _log(context, "request_authenticated")
    return _respond(context, {"authenticated": True}, origin=origin)


def _official_calendar(context: Any, origin: str | None, *, apply: bool) -> Any:
    action = "apply" if apply else "preview"
    user_id, rejected = _authentication(context, origin, f"/v1/calendar/official/{action}/post")
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if not isinstance(payload, Mapping) or (not apply and payload):
        return _official_calendar_error(
            context, origin, "official_calendar_request_rejected", 400, action=action
        )
    try:
        service = _official_calendar_service(
            context.req.headers,
            cast(str, user_id),
            _request_scoped_telemetry(context),
        )
        result = service.apply(payload) if apply else service.preview()
    except InvalidOfficialCalendarRequest:
        return _official_calendar_error(
            context, origin, "official_calendar_request_rejected", 400, action=action
        )
    except OfficialCalendarUnavailable:
        return _official_calendar_error(
            context, origin, "official_calendar_unavailable", 503, action=action
        )
    except InvalidOfficialCalendar:
        return _official_calendar_error(
            context, origin, "official_calendar_response_invalid", 502, action=action
        )
    except FirestoreAccessDenied:
        return _official_calendar_error(
            context, origin, "official_calendar_access_denied", 403, action=action
        )
    except FirestoreUnavailable:
        return _official_calendar_error(
            context, origin, "official_calendar_store_unavailable", 503, action=action
        )
    except (
        FirestoreNotFound,
        FirestoreRequestRejected,
        InvalidSchedule,
        InvalidCourse,
        TypeError,
        ValueError,
    ):
        return _official_calendar_error(
            context, origin, "official_calendar_reconciliation_rejected", 409, action=action
        )
    log_fields = result.get("counts", result)
    _log(
        context,
        f"official_calendar_{action}_succeeded",
        **cast(Mapping[str, object], log_fields),
    )
    return _respond(context, result, origin=origin)


def _ufmg_session(context: Any, origin: str | None, method: str) -> Any:
    user_id, rejected = _authentication(context, origin, f"/v1/ufmg/session/{method.lower()}")
    if rejected is not None:
        return rejected
    try:
        payload: Mapping[str, Any] = {}
        if method == "POST":
            raw_payload = context.req.body_json
            if (
                not isinstance(raw_payload, Mapping)
                or set(raw_payload) != {"username", "password"}
                or not isinstance(raw_payload["username"], str)
                or not isinstance(raw_payload["password"], str)
            ):
                raise InvalidUFMGSession
            payload = raw_payload
        service = _ufmg_session_service(
            context.req.headers, cast(str, user_id), _request_scoped_telemetry(context)
        )
        result: dict[str, Any]
        if method == "GET":
            result = service.status(cast(str, user_id), now=int(time()))
            event = "ufmg_session_status_succeeded"
        elif method == "POST":
            result = service.connect(
                cast(str, user_id),
                payload["username"],
                payload["password"],
                now=int(time()),
            )
            event = "ufmg_session_connect_succeeded"
        else:
            result = service.disconnect(cast(str, user_id))
            _moodle_token_store(context.req.headers).delete(cast(str, user_id))
            event = "ufmg_session_disconnect_succeeded"
    except InvalidUFMGCredentials as error:
        _error(context, "ufmg_credentials_invalid", reason=error.reason)
        return _respond(context, {"error": "ufmg_credentials_invalid"}, 401, origin)
    except UFMGAuthenticationUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "ufmg_authentication_unavailable",
            503,
            reason=error.reason,
        )
    except (UFMGSessionStoreUnavailable, MoodleTokenStoreUnavailable):
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except InvalidUFMGSession:
        return _ufmg_session_error(context, origin, "ufmg_session_rejected", 400)
    except ValueError:
        return _ufmg_session_error(context, origin, "ufmg_session_configuration_invalid", 503)
    _log(
        context,
        event,
        verification=getattr(service, "last_verification", None),
        connected=result.get("connected", False),
        created_at=result.get("created_at"),
        age_seconds=result.get("age_seconds"),
        upstream_expiry_known=result.get("upstream_expiry_known", False),
    )
    return _respond(context, result, origin=origin)


def _account_data_delete(context: Any, origin: str | None) -> Any:
    """Erase everything this backend holds for the caller (account deletion).

    Firestore documents are deleted by the client under the owner rules; this
    refuses while an academic sync job is still queued or running, then covers
    the server-only stores: the UFMG session, the Moodle token, and the
    registration drafts and schedule pendencies in Appwrite. Repeating the call
    is safe: every step is a no-op once its data is gone.
    """
    user_id, rejected = _authentication(context, origin, "/v1/account/data/delete")
    if rejected is not None:
        return rejected
    uid = cast(str, user_id)
    # A running sync worker could recreate courses after the client erased
    # them; deletion waits until the job ends or its lease expires.
    try:
        job_status = _sync_job(context, uid).read()["status"]
    except FirestoreUnavailable:
        _error(context, "account_data_delete_failed", stage="sync_job")
        return _respond(context, {"error": "account_data_store_unavailable"}, 503, origin)
    if job_status in ("queued", "running"):
        _log(context, "account_data_delete_deferred", reason="academic_sync_running")
        return _respond(context, {"error": "academic_sync_running"}, 409, origin)
    try:
        _ufmg_session_service(
            context.req.headers, uid, _request_scoped_telemetry(context)
        ).disconnect(uid)
        _moodle_token_store(context.req.headers).delete(uid)
        drafts = _draft_repository(context.req.headers)
        draft_ids = [str(item.get("$id", "")) for item in drafts.list_drafts(user_id=uid)]
        for draft_id in draft_ids:
            drafts.delete_draft(draft_id, uid)
        pendencies = _pendency_repository(context.req.headers)
        pendency_ids = [
            str(item.get("$id", "")) for item in pendencies.list_pendencies(user_id=uid)
        ]
        for pendency_id in pendency_ids:
            pendencies.delete_pendency(pendency_id, uid)
    except (
        UFMGSessionStoreUnavailable,
        MoodleTokenStoreUnavailable,
        SecurityStoreUnavailable,
        StorageNotProvisioned,
        StorageUnavailable,
        ValueError,
    ):
        _error(context, "account_data_delete_failed")
        return _respond(context, {"error": "account_data_store_unavailable"}, 503, origin)
    _log(
        context,
        "account_data_deleted",
        drafts=len(draft_ids),
        pendencies=len(pendency_ids),
    )
    return _respond(context, {"deleted": True}, origin=origin)


def _ufmg_course_import(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/import/courses/post")
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "ufmg_course_import_rejected", 400)
    try:
        result = _ufmg_course_import_service(
            context.req.headers, cast(str, user_id)
        ).import_courses(cast(str, user_id), now=int(time()))
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except UFMGEnrollmentUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "ufmg_enrollment_unavailable",
            503,
            reason=error.reason,
            upstream_status=error.upstream_status,
        )
    except InvalidUFMGEnrollmentResponse:
        return _ufmg_session_error(context, origin, "ufmg_enrollment_invalid", 502)
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    except (InvalidCourse, FirestoreRequestRejected, DuplicateCourseCode):
        return _course_error(context, origin, "course_import_rejected", 502)
    _log(context, "ufmg_course_import_succeeded", **result)
    return _respond(context, result, origin=origin)


def _ufmg_schedule_import(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/import/schedules/post")
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "ufmg_schedule_import_rejected", 400)
    if environ.get("ENABLE_SCHEDULE_WRITES", "").lower() != "true":
        return _schedule_error(context, origin, "schedule_writes_disabled", 503)
    try:
        result = _ufmg_schedule_import_service(
            context.req.headers, cast(str, user_id)
        ).import_schedules(cast(str, user_id), now=int(time()))
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except UFMGEnrollmentUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "ufmg_enrollment_unavailable",
            503,
            reason=error.reason,
            upstream_status=error.upstream_status,
        )
    except InvalidUFMGEnrollmentResponse:
        return _ufmg_session_error(context, origin, "ufmg_enrollment_invalid", 502)
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    except (InvalidSchedule, FirestoreRequestRejected, TypeError, ValueError):
        return _schedule_error(context, origin, "schedule_import_rejected", 502)
    _log(context, "ufmg_schedule_import_succeeded", **result)
    public_fields = (
        "total",
        "updated",
        "unchanged",
        "conflicts",
        "missing_courses",
        "meetings_imported",
        "pendencies_created",
    )
    return _respond(
        context,
        {field: result[field] for field in public_fields},
        origin=origin,
    )


def _ufmg_sync(context: Any, origin: str | None, *, siga_only: bool = False) -> Any:
    route = "/v1/ufmg/sync/siga/post" if siga_only else "/v1/ufmg/sync/post"
    user_id, rejected = _authentication(context, origin, route)
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "ufmg_sync_rejected", 400)
    if environ.get("ENABLE_SCHEDULE_WRITES", "").lower() != "true":
        return _schedule_error(context, origin, "schedule_writes_disabled", 503)
    try:
        service = _ufmg_sync_service(context.req.headers, cast(str, user_id))
        operation = service.sync_siga if siga_only else service.sync
        result = operation(cast(str, user_id), now=int(time()))
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except UFMGEnrollmentUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "ufmg_enrollment_unavailable",
            503,
            reason=error.reason,
            upstream_status=error.upstream_status,
        )
    except InvalidUFMGEnrollmentResponse:
        return _ufmg_session_error(context, origin, "ufmg_enrollment_invalid", 502)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            reason=error.reason,
            **error.details,
        )
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    except (
        DuplicateCourseCode,
        InvalidAcademicDate,
        InvalidCourse,
        InvalidSchedule,
        FirestoreRequestRejected,
        TypeError,
        ValueError,
    ):
        return _ufmg_session_error(context, origin, "ufmg_sync_rejected", 502)
    courses = cast(Mapping[str, int], result["courses"])
    schedules = cast(Mapping[str, int], result["schedules"])
    fields = {
        "course_created": courses["created"],
        "course_total": courses["total"],
        "schedule_conflicts": schedules["conflicts"],
        "schedule_pendencies_created": schedules.get("pendencies_created", 0),
        "schedule_total": schedules["total"],
        "schedule_updated": schedules["updated"],
    }
    if not siga_only:
        dates = cast(Mapping[str, int], result["dates"])
        fields.update(
            date_created=dates["created"],
            date_matched=dates["matched"],
            date_total=dates["total"],
            date_unmatched=dates["unmatched"],
        )
    _log(context, "ufmg_siga_sync_succeeded" if siga_only else "ufmg_sync_succeeded", **fields)
    return _respond(context, result, origin=origin)


def _ufmg_mail(context: Any, origin: str | None, message_id: str | None) -> Any:
    """Read the UFMG inbox (or one message) with the user's saved UFMG session.

    Read-only and stateless: nothing read is stored, logged or marked as read.
    """

    route = "/v1/ufmg/mail" if message_id is None else "/v1/ufmg/mail/messages"
    user_id, rejected = _authentication(context, origin, route)
    if rejected is not None:
        return rejected
    telemetry = _request_scoped_telemetry(context)
    try:
        session = _ufmg_session_store(context.req.headers).load(cast(str, user_id), now=int(time()))
        if session is None:
            raise UFMGReauthenticationRequired("no UFMG session")
        client = _ufmg_mail_client(telemetry)
        if message_id is None:
            result = client.inbox(session.token, timeout=_UFMG_MAIL_TIMEOUT)
            _log(
                context,
                "ufmg_mail_inbox_succeeded",
                messages=len(result["messages"]),
                unread=result["unread_count"],
            )
            return _respond(context, result, origin=origin)
        text = client.message_text(session.token, message_id, timeout=_UFMG_MAIL_TIMEOUT)
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except MailUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "ufmg_mail_unavailable",
            503,
            reason=error.reason,
            upstream_status=error.upstream_status,
        )
    except InvalidMail as error:
        return _ufmg_session_error(context, origin, "ufmg_mail_invalid", 502, reason=error.reason)
    _log(context, "ufmg_mail_message_succeeded", characters=len(text))
    return _respond(context, {"text": text}, origin=origin)


_UFMG_MAIL_TIMEOUT = 12.0


def _ufmg_mail_client(telemetry: Any) -> UfmgMailClient:
    return UfmgMailClient(telemetry=telemetry)


def _class_offers_refresh(context: Any, origin: str | None) -> Any:
    """Read the followed class-offer maps with the user's saved UFMG session."""

    user_id, rejected = _authentication(context, origin, "/v1/offers/refresh/post")
    if rejected is not None:
        return rejected
    body = context.req.body_json
    if (
        not isinstance(body, Mapping)
        or not set(body) <= {"force"}
        or not isinstance(body.get("force", False), bool)
    ):
        return _ufmg_session_error(context, origin, "class_offers_rejected", 400)
    try:
        refresh = _class_offer_refresh(
            context.req.headers, cast(str, user_id), _request_scoped_telemetry(context)
        )
        result = refresh.run(cast(str, user_id), now=int(time()), force=body.get("force", False))
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except OffersUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "class_offers_unavailable",
            503,
            reason=error.reason,
            upstream_status=error.upstream_status,
        )
    except InvalidOffers as error:
        return _ufmg_session_error(
            context, origin, "class_offers_invalid", 502, reason=error.reason
        )
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except FirestoreConflict:
        return _ufmg_session_error(context, origin, "class_offers_conflict", 409)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except (FirestoreUnavailable, FirestoreRequestRejected):
        return _course_error(context, origin, "course_store_unavailable", 503)
    _log(context, "class_offers_refresh_succeeded", **result)
    return _respond(context, result, origin=origin)


def _moodle_date_import(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/import/dates/post")
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "moodle_date_import_rejected", 400)
    try:
        result = _moodle_date_import_service(
            context.req.headers,
            cast(str, user_id),
            _request_scoped_telemetry(context),
        ).import_dates(cast(str, user_id), now=int(time()))
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            reason=error.reason,
            **error.details,
        )
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    except (
        InvalidAcademicDate,
        InvalidCourse,
        FirestoreRequestRejected,
        TypeError,
        ValueError,
    ):
        return _ufmg_session_error(context, origin, "moodle_date_import_rejected", 502)
    _log(context, "moodle_date_import_succeeded", **result)
    return _respond(context, result, origin=origin)


def _moodle_sync(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/sync/moodle/post")
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "moodle_sync_rejected", 400)
    try:
        result = _moodle_sync_service(
            context.req.headers,
            cast(str, user_id),
            _request_scoped_telemetry(context),
        ).sync(cast(str, user_id), now=int(time()))
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context, origin, "moodle_response_invalid", 502, reason=error.reason
        )
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    except (
        InvalidAcademicDate,
        InvalidCourse,
        InvalidMoodleMaterialCatalog,
        FirestoreRequestRejected,
        TypeError,
        ValueError,
    ):
        return _ufmg_session_error(context, origin, "moodle_sync_rejected", 502)
    dates = cast(Mapping[str, int], result["dates"])
    content = cast(Mapping[str, object], result["content"])
    capabilities = cast(Mapping[str, object] | None, result["capabilities"])
    saml_connections = cast(int, result["saml_connections"])
    content_fields = (
        "course_total",
        "candidate_total",
        "metaturma_candidate_total",
        "found",
        "empty",
        "unmatched",
        "ambiguous",
    )
    body = {
        **({"activities": result["activities"]} if "activities" in result else {}),
        "dates": dict(dates),
        "content": {field: content[field] for field in content_fields},
        "capabilities": dict(capabilities) if capabilities is not None else None,
    }
    _log(
        context,
        "moodle_sync_succeeded",
        date_total=dates["total"],
        candidate_total=content["candidate_total"],
        mobile_authorization_available=capabilities is not None,
        saml_connections=saml_connections,
    )
    return _respond(context, body, origin=origin)


def _unified_academic_sync(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/sync/all/post")
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if (
        not isinstance(payload, Mapping)
        or set(payload) - {"progress_id", "background", "force"}
        or ("force" in payload and type(payload["force"]) is not bool)
        or ("background" in payload and payload["background"] is not True)
        or (
            "progress_id" in payload
            and (
                not isinstance(payload["progress_id"], str)
                or re.fullmatch(r"[A-Za-z0-9_-]{8,80}", payload["progress_id"]) is None
            )
        )
    ):
        return _ufmg_session_error(context, origin, "academic_sync_rejected", 400)
    if environ.get("ENABLE_SCHEDULE_WRITES", "").lower() != "true":
        return _schedule_error(context, origin, "schedule_writes_disabled", 503)
    if payload.get("background") is True:
        return _enqueue_academic_sync(context, origin, cast(str, user_id), payload)
    try:
        progress = _academic_sync_progress(context, cast(str, user_id), payload.get("progress_id"))
        request_id = _REQUEST_ID.get()

        def telemetry(event: str, fields: Mapping[str, object]) -> None:
            enriched = dict(fields)
            enriched["request_id"] = request_id
            _academic_sync_telemetry(context, event, enriched)
            if progress is not None:
                progress.observe(event, fields)

        service = (
            _unified_academic_sync_service(
                context.req.headers, cast(str, user_id), telemetry, force=True
            )
            if payload.get("force") is True
            else _unified_academic_sync_service(context.req.headers, cast(str, user_id), telemetry)
        )

        def run() -> dict[str, object]:
            return service.sync(cast(str, user_id), now=int(time()))

        result = progress.run(run) if progress is not None else run()
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except UFMGEnrollmentUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "ufmg_enrollment_unavailable",
            503,
            reason=error.reason,
            upstream_status=error.upstream_status,
        )
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            reason=error.reason,
            **error.details,
        )
    except (UFMGSessionStoreUnavailable, MoodleTokenStoreUnavailable):
        return _ufmg_session_error(context, origin, "academic_sync_store_unavailable", 503)
    except FirestoreAccessDenied:
        return _ufmg_session_error(context, origin, "academic_sync_access_denied", 403)
    except FirestoreUnavailable:
        return _ufmg_session_error(context, origin, "academic_sync_store_unavailable", 503)
    except (
        DuplicateCourseCode,
        InvalidAcademicDate,
        InvalidCourse,
        InvalidMoodleMaterialCatalog,
        InvalidSchedule,
        InvalidTeachingPlan,
        InvalidTeachingPlanReconciliation,
        FirestoreNotFound,
        FirestoreRequestRejected,
        TypeError,
        ValueError,
    ):
        return _ufmg_session_error(context, origin, "academic_sync_rejected", 502)
    plans = cast(Mapping[str, int], result["teaching_plans"])
    exceptions = cast(list[dict[str, object]], result["exceptions"])
    _log(
        context,
        "academic_sync_succeeded",
        plan_available=plans["available"],
        plan_imported=plans["imported"],
        plan_applied=plans["applied"],
        plan_unchanged=plans["unchanged"],
        review_required=plans["review_required"],
        exception_reasons=[item["reason"] for item in exceptions],
        exception_course_codes=[item["course_code"] for item in exceptions],
    )
    return _respond(context, result, origin=origin)


def _job_cipher() -> JobCipher:
    secrets = UFMGSessionSecrets.from_environment(environ)
    return JobCipher(secrets.encryption_keys, secrets.active_version)


def _sync_job(context: Any, user_id: str, headers: dict[str, str] | None = None) -> AcademicSyncJob:
    return AcademicSyncJob(
        _firestore(headers if headers is not None else context.req.headers, user_id),
        now=lambda: int(time()),
        telemetry=_request_scoped_telemetry(context),
    )


def _enqueue_academic_sync(
    context: Any, origin: str | None, uid: str, payload: Mapping[str, Any]
) -> Any:
    operation = payload.get("progress_id") or "sync-" + secrets.token_hex(12)
    job = _sync_job(context, uid)

    def enqueue() -> None:
        envelope = _job_cipher().seal(
            uid, operation, firebase_bearer_token(context.req.headers), now=int(time())
        )
        client = (
            Client()
            .set_endpoint(environ["APPWRITE_FUNCTION_API_ENDPOINT"])
            .set_project(environ["APPWRITE_FUNCTION_PROJECT_ID"])
            .set_key(_header(context.req.headers, "x-appwrite-key"))
        )
        execution = Functions(client).create_execution(
            function_id=environ["APPWRITE_FUNCTION_ID"],
            body=json.dumps(envelope),
            xasync=True,
            path="/internal/academic-sync",
            method=ExecutionMethod.POST,
        )
        _log(
            context,
            "academic_sync_execution_dispatched",
            operation_id=operation,
            execution_id=execution.id,
        )

    try:
        value = job.start(operation, enqueue, force=payload.get("force", False))
    except Exception as error:
        return _ufmg_session_error(
            context,
            origin,
            "academic_sync_enqueue_failed",
            503,
            reason=type(error).__name__,
            operation_id=operation,
        )
    return _respond(context, value, 202, origin)


def _academic_sync_job_status(context: Any, origin: str | None) -> Any:
    uid, rejected = _authentication(context, origin, "/v1/ufmg/sync/job/get")
    if rejected is not None:
        return rejected
    try:
        return _respond(context, _sync_job(context, cast(str, uid)).read(), origin=origin)
    except FirestoreUnavailable:
        return _ufmg_session_error(context, origin, "academic_sync_store_unavailable", 503)


def _academic_sync_worker(context: Any) -> Any:
    try:
        uid, operation, token = _job_cipher().open(context.req.body_json, now=int(time()))
    except InvalidJob:
        return _ufmg_session_error(context, None, "academic_sync_worker_rejected", 403)
    headers = {**context.req.headers, "authorization": "Bearer " + token}
    job = _sync_job(context, uid, headers)
    try:
        claimed = job.claim(operation)
    except Exception as error:
        _error(
            context,
            "academic_sync_worker_claim_failed",
            operation_id=operation,
            reason=type(error).__name__,
            stage="claim",
        )
        return _respond(context, {"completed": False}, 503)
    if not claimed:
        _log(context, "academic_sync_worker_duplicate_skipped", operation_id=operation)
        return _respond(context, {"accepted": False})
    progress = AcademicSyncProgress(
        _firestore(headers, uid),
        operation,
        telemetry=_request_scoped_telemetry(context, operation_id=operation),
    )
    worker_telemetry = _request_scoped_telemetry(context, operation_id=operation)

    def telemetry(event: str, fields: Mapping[str, object]) -> None:
        worker_telemetry(event, fields)
        progress.observe(event, fields)

    try:
        service = (
            _unified_academic_sync_service(headers, uid, telemetry, force=True)
            if job.read().get("force") is True
            else _unified_academic_sync_service(headers, uid, telemetry)
        )
        result = progress.run(lambda: service.sync(uid, now=int(time())))
        job.finish(operation, result)
    except UFMGReauthenticationRequired:
        # An expired UFMG session is an expected user state, not a worker crash:
        # record it on the job for the client's reconnect flow and answer typed.
        try:
            job.fail(operation, REAUTHENTICATION_FAILURE_CODE)
        except Exception as state_error:
            _error(
                context,
                "academic_sync_worker_state_delivery_failed",
                operation_id=operation,
                reason=type(state_error).__name__,
                original_reason=REAUTHENTICATION_FAILURE_CODE,
                stage="terminal_state",
            )
        _log(context, "academic_sync_worker_reauthentication_required", operation_id=operation)
        return _respond(
            context, {"completed": False, "error": "ufmg_reauthentication_required"}, 401
        )
    except Exception as error:
        try:
            job.fail(operation, type(error).__name__)
        except Exception as state_error:
            _error(
                context,
                "academic_sync_worker_state_delivery_failed",
                operation_id=operation,
                reason=type(state_error).__name__,
                original_reason=type(error).__name__,
                stage="terminal_state",
            )
        _error(
            context,
            "academic_sync_worker_failed",
            operation_id=operation,
            reason=type(error).__name__,
        )
        return _respond(context, {"completed": False}, 500)
    return _respond(context, {"completed": True})


def _academic_sync_telemetry(context: Any, event: str, fields: Mapping[str, object]) -> None:
    writer = _error if event.endswith("_failed") else _log
    writer(context, event, **{"request_id": _REQUEST_ID.get(), **fields})


def _request_scoped_telemetry(
    context: Any, *, operation_id: str | None = None
) -> Callable[[str, Mapping[str, object]], None]:
    """Keep request correlation when a service emits telemetry from a worker.

    ``ContextVar`` values are intentionally not inherited by the thread pool used
    for Moodle activity details.  Capture the validated request id at the route
    boundary, then attach it explicitly to every event emitted by that service.
    This makes per-request endpoint timing reconstructable even when requests
    finish on different worker threads.
    """

    request_id = _REQUEST_ID.get()

    def emit(event: str, fields: Mapping[str, object]) -> None:
        enriched = dict(fields)
        enriched["request_id"] = request_id
        if operation_id is not None:
            enriched["operation_id"] = operation_id
        _academic_sync_telemetry(context, event, enriched)

    return emit


def _academic_sync_progress(
    context: Any,
    user_id: str,
    operation_id: str | None,
) -> AcademicSyncProgress | None:
    if operation_id is None:
        return None
    return AcademicSyncProgress(
        _firestore(context.req.headers, user_id),
        operation_id,
        telemetry=_request_scoped_telemetry(context, operation_id=operation_id),
    )


def _moodle_content_discovery(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/discover/content/post")
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "moodle_content_discovery_rejected", 400)
    try:
        result = _moodle_content_discovery_service(
            context.req.headers,
            cast(str, user_id),
            telemetry=_request_scoped_telemetry(context),
        ).discover(cast(str, user_id), now=int(time()))
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context, origin, "moodle_response_invalid", 502, reason=error.reason
        )
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    except (
        InvalidCourse,
        InvalidMoodleMaterialCatalog,
        FirestoreRequestRejected,
        TypeError,
        ValueError,
    ) as error:
        reason = {
            InvalidCourse: "invalid_course",
            InvalidMoodleMaterialCatalog: "invalid_material_catalog",
            FirestoreRequestRejected: "firestore_request_rejected",
            TypeError: "type_error",
            ValueError: "value_error",
        }[type(error)]
        return _ufmg_session_error(
            context,
            origin,
            "moodle_content_discovery_rejected",
            502,
            reason=reason,
        )
    catalog = cast(Mapping[str, int], result["catalog"])
    _log(
        context,
        "moodle_content_discovery_succeeded",
        course_total=result["course_total"],
        candidate_total=result["candidate_total"],
        found=result["found"],
        empty=result["empty"],
        unmatched=result["unmatched"],
        ambiguous=result["ambiguous"],
        metaturma_candidates=result["metaturma_candidate_total"],
        catalog_created=catalog["created"],
        catalog_updated=catalog["updated"],
        catalog_unchanged=catalog["unchanged"],
        catalog_removed=catalog["removed"],
        catalog_writes=catalog["writes"],
    )
    return _respond(context, _legacy_moodle_content_payload(result), origin=origin)


def _legacy_moodle_content_payload(result: Mapping[str, Any]) -> dict[str, Any]:
    """Keep the established discovery response stable for installed clients."""
    courses = []
    for raw_course in cast(list[Mapping[str, Any]], result["courses"]):
        course = dict(raw_course)
        course["candidates"] = [
            {key: value for key, value in candidate.items() if key != "moodle_course_id"}
            for candidate in cast(list[Mapping[str, Any]], course["candidates"])
        ]
        courses.append(course)
    return {
        key: courses if key == "courses" else value
        for key, value in result.items()
        if key != "catalog"
    }


def _moodle_material_catalog(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/moodle/materials")
    if rejected is not None:
        return rejected
    try:
        result = _moodle_material_catalog_service(
            context.req.headers, cast(str, user_id)
        ).list_catalog()
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    except (
        InvalidCourse,
        InvalidMoodleMaterialCatalog,
        FirestoreRequestRejected,
        TypeError,
        ValueError,
    ):
        return _ufmg_session_error(context, origin, "moodle_material_catalog_rejected", 502)
    _log(
        context,
        "moodle_material_catalog_listed",
        course_total=result["course_total"],
        candidate_total=result["candidate_total"],
        metaturma_candidates=result["metaturma_candidate_total"],
    )
    return _respond(context, result, origin=origin)


def _moodle_mobile_capability(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(
        context,
        origin,
        "/v1/ufmg/moodle/capabilities/post",
    )
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "moodle_mobile_capability_rejected", 400)
    try:
        result = _moodle_mobile_capability_service(context.req.headers).probe(
            cast(str, user_id),
            now=int(time()),
        )
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            reason=error.reason,
        )
    except (UFMGSessionStoreUnavailable, MoodleTokenStoreUnavailable):
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except (TypeError, ValueError):
        return _ufmg_session_error(context, origin, "moodle_mobile_capability_rejected", 502)
    _log(context, "moodle_mobile_capability_succeeded", **result)
    return _respond(context, result, origin=origin)


def _moodle_token_diagnostics(context: Any, origin: str | None) -> Any:
    """Probe read-only Moodle APIs using only this user's saved mobile token."""
    user_id, rejected = _authentication(
        context,
        origin,
        "/v1/ufmg/moodle/token-diagnostics/post",
    )
    if rejected is not None:
        return rejected
    if not isinstance(context.req.body_json, Mapping) or context.req.body_json:
        return _ufmg_session_error(context, origin, "moodle_token_diagnostics_rejected", 400)
    now = int(time())
    try:
        tokens = _moodle_token_store(context.req.headers).load(cast(str, user_id), now=now)
        if tokens is None:
            return _ufmg_session_error(context, origin, "moodle_authorization_required", 401)
        result = MoodleStructuredDatesClient(
            telemetry=_request_scoped_telemetry(context)
        ).probe_mobile_read_functions(
            webservice_token=tokens.webservice_token,
            term=tokens.term,
            now=now,
        )
    except MoodleAuthorizationRequired:
        return _ufmg_session_error(context, origin, "moodle_authorization_required", 401)
    except MoodleUnavailable as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_unavailable",
            503,
            upstream_status=error.upstream_status,
            timed_out=error.timed_out,
        )
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            reason=error.reason,
        )
    except MoodleTokenStoreUnavailable:
        return _ufmg_session_error(context, origin, "moodle_token_store_unavailable", 503)
    _log(context, "moodle_token_diagnostics_completed", **result)
    return _respond(context, result, origin=origin)


def _moodle_material_files(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(
        context,
        origin,
        "/v1/ufmg/moodle/material-files/post",
    )
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if (
        not isinstance(payload, Mapping)
        or set(payload) != {"term", "course_id", "source_id"}
        or not isinstance(payload["term"], str)
        or re.fullmatch(r"20[2-9][0-9]-[12]", payload["term"]) is None
        or type(payload["course_id"]) is not int
        or not 1 <= payload["course_id"] <= 2_147_483_647
        or type(payload["source_id"]) is not int
        or not 1 <= payload["source_id"] <= 2_147_483_647
    ):
        return _ufmg_session_error(context, origin, "moodle_material_request_rejected", 400)
    try:
        result = _moodle_material_service(
            context.req.headers, cast(str, user_id), _request_scoped_telemetry(context)
        ).list_files(
            cast(str, user_id),
            term=payload["term"],
            course_id=payload["course_id"],
            source_id=payload["source_id"],
            now=int(time()),
        )
    except MoodleAuthorizationRequired:
        return _ufmg_session_error(context, origin, "moodle_authorization_required", 401)
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            reason=error.reason,
        )
    except (MoodleTokenStoreUnavailable, UFMGSessionStoreUnavailable):
        return _ufmg_session_error(context, origin, "moodle_token_store_unavailable", 503)
    except (TypeError, ValueError):
        return _ufmg_session_error(context, origin, "moodle_material_request_rejected", 400)
    _log(context, "moodle_material_files_succeeded", file_count=result["count"])
    return _respond(context, result, origin=origin)


def _moodle_diario_plan(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(
        context,
        origin,
        "/v1/ufmg/moodle/diario-plan/post",
    )
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if (
        not isinstance(payload, Mapping)
        or set(payload) != {"term", "source_id"}
        or not isinstance(payload["term"], str)
        or re.fullmatch(r"20[2-9][0-9]-[12]", payload["term"]) is None
        or type(payload["source_id"]) is not int
        or not 1 <= payload["source_id"] <= 2_147_483_647
    ):
        return _ufmg_session_error(context, origin, "moodle_diario_plan_rejected", 400)
    try:
        result = _moodle_diario_plan_service(context.req.headers).probe(
            cast(str, user_id),
            term=payload["term"],
            source_id=payload["source_id"],
            now=int(time()),
        )
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            reason=error.reason,
        )
    except UFMGSessionStoreUnavailable:
        return _ufmg_session_error(context, origin, "ufmg_session_store_unavailable", 503)
    except (TypeError, ValueError):
        return _ufmg_session_error(context, origin, "moodle_diario_plan_rejected", 400)
    _log(
        context,
        "moodle_diario_plan_succeeded",
        delivery=result["delivery"],
        format=result["format"],
        content_length=result["content_length"],
    )
    return _respond(context, result, origin=origin)


def _moodle_teaching_plan_import(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/import/teaching-plan/post")
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if (
        not isinstance(payload, Mapping)
        or set(payload) != {"course_id", "term", "source_id"}
        or not isinstance(payload["course_id"], str)
        or not isinstance(payload["term"], str)
        or re.fullmatch(r"20[2-9][0-9]-[12]", payload["term"]) is None
        or type(payload["source_id"]) is not int
        or not 1 <= payload["source_id"] <= 2_147_483_647
    ):
        return _ufmg_session_error(context, origin, "teaching_plan_import_rejected", 400)
    try:
        result = _moodle_teaching_plan_import_service(
            context.req.headers, cast(str, user_id)
        ).import_plan(
            cast(str, user_id),
            course_id=payload["course_id"],
            term=payload["term"],
            source_id=payload["source_id"],
            now=int(time()),
        )
    except UFMGReauthenticationRequired:
        return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
    except MoodleUnavailable:
        return _ufmg_session_error(context, origin, "moodle_unavailable", 503)
    except InvalidMoodleResponse as error:
        return _ufmg_session_error(
            context,
            origin,
            "moodle_response_invalid",
            502,
            course_id=payload["course_id"],
            reason=error.reason,
            request_id=_REQUEST_ID.get(),
            source_id=payload["source_id"],
            term=payload["term"],
            **error.details,
        )
    except (InvalidAcademicDate, InvalidTeachingPlan, InvalidCourse, TypeError, ValueError):
        return _ufmg_session_error(context, origin, "teaching_plan_import_rejected", 400)
    except (FirestoreUnavailable, UFMGSessionStoreUnavailable):
        return _ufmg_session_error(context, origin, "teaching_plan_store_unavailable", 503)
    _log(
        context,
        "teaching_plan_import_succeeded",
        assessment_total=result["assessment_total"],
        course_id=result["course_id"],
        undated_assessment_total=result["undated_assessment_total"],
        criteria_total=result["criteria_total"],
        schedule_total=result["schedule_total"],
        dates_created=result["dates_created"],
        dates_updated=result["dates_updated"],
        dates_unchanged=result["dates_unchanged"],
        dates_removed=result["dates_removed"],
        plan_outcome=result["plan"],
        source_id=result["source_id"],
        term=result["term"],
        confidence=result["confidence"],
    )
    return _respond(context, result, origin=origin)


def _moodle_teaching_plan_import_batch(context: Any, origin: str | None) -> Any:
    """Import several teaching plans in one execution, reusing a single UFMG session."""
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/import/teaching-plans/post")
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if not isinstance(payload, Mapping) or set(payload) != {"plans"}:
        return _ufmg_session_error(context, origin, "teaching_plan_batch_rejected", 400)
    plans = payload["plans"]
    if (
        not isinstance(plans, list)
        or not 1 <= len(plans) <= 20
        or not all(isinstance(item, Mapping) for item in plans)
    ):
        return _ufmg_session_error(context, origin, "teaching_plan_batch_rejected", 400)
    seen: set[tuple[str, str, int]] = set()
    normalized: list[dict[str, object]] = []
    for item in plans:
        if (
            set(item) != {"course_id", "term", "source_id"}
            or not isinstance(item["course_id"], str)
            or not isinstance(item["term"], str)
            or re.fullmatch(r"20[2-9][0-9]-[12]", item["term"]) is None
            or type(item["source_id"]) is not int
            or not 1 <= item["source_id"] <= 2_147_483_647
        ):
            return _ufmg_session_error(context, origin, "teaching_plan_batch_rejected", 400)
        key = (item["course_id"], item["term"], item["source_id"])
        if key in seen:
            return _ufmg_session_error(context, origin, "teaching_plan_batch_rejected", 400)
        seen.add(key)
        normalized.append(
            {
                "course_id": item["course_id"],
                "term": item["term"],
                "source_id": item["source_id"],
            }
        )
    service = _moodle_teaching_plan_batch_service(context.req.headers, cast(str, user_id))
    now = int(time())
    _log(
        context,
        "teaching_plan_batch_started",
        total=len(normalized),
        request_id=_REQUEST_ID.get(),
    )
    results: list[dict[str, object]] = []
    imported = 0
    failed = 0
    for item in normalized:
        item_context = {
            "course_id": item["course_id"],
            "term": item["term"],
            "source_id": str(item["source_id"]),
        }
        try:
            result = service.import_plan(
                cast(str, user_id),
                course_id=cast(str, item["course_id"]),
                term=cast(str, item["term"]),
                source_id=cast(int, item["source_id"]),
                now=now,
            )
        except UFMGReauthenticationRequired:
            # One shared session: if it expired, the whole batch needs reauth.
            _log(
                context,
                "teaching_plan_batch_aborted",
                reason="reauthentication_required",
                **item_context,
            )
            return _ufmg_session_error(context, origin, "ufmg_reauthentication_required", 401)
        except MoodleUnavailable:
            failed += 1
            results.append({**item_context, "ok": False, "error": "moodle_unavailable"})
            _log(
                context,
                "teaching_plan_batch_item_failed",
                reason="moodle_unavailable",
                **item_context,
            )
            continue
        except (
            InvalidMoodleResponse,
            InvalidAcademicDate,
            InvalidTeachingPlan,
            InvalidCourse,
            TypeError,
            ValueError,
        ) as error:
            failed += 1
            reason = type(error).__name__
            results.append({**item_context, "ok": False, "error": "invalid_response"})
            _log(
                context,
                "teaching_plan_batch_item_failed",
                reason=str(reason)[:120],
                **item_context,
            )
            continue
        except (FirestoreUnavailable, UFMGSessionStoreUnavailable):
            return _ufmg_session_error(context, origin, "teaching_plan_store_unavailable", 503)
        imported += 1
        results.append({**result, "ok": True})
        _log(
            context,
            "teaching_plan_batch_item_succeeded",
            plan_outcome=result["plan"],
            dates_created=result["dates_created"],
            **item_context,
        )
    _log(
        context,
        "teaching_plan_batch_finished",
        total=len(normalized),
        imported=imported,
        failed=failed,
        request_id=_REQUEST_ID.get(),
    )
    return _respond(
        context,
        {"results": results, "imported": imported, "failed": failed},
        origin=origin,
    )


def _teaching_plan_reconciliation(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/ufmg/reconcile/teaching-plan/post")
    if rejected is not None:
        return rejected
    payload = context.req.body_json
    if (
        not isinstance(payload, Mapping)
        or set(payload) != {"course_id", "apply"}
        or not isinstance(payload["course_id"], str)
        or type(payload["apply"]) is not bool
    ):
        return _ufmg_session_error(context, origin, "teaching_plan_reconciliation_rejected", 400)
    try:
        result = _teaching_plan_reconciliation_repository(
            context.req.headers, cast(str, user_id)
        ).reconcile(payload["course_id"], apply=payload["apply"])
    except FirestoreNotFound:
        return _ufmg_session_error(
            context,
            origin,
            "teaching_plan_not_found",
            404,
            course_id=payload["course_id"],
            mode="apply" if payload["apply"] else "preview",
            stage="load_teaching_plan",
        )
    except (InvalidCourse, InvalidTeachingPlan, InvalidTeachingPlanReconciliation, TypeError):
        return _ufmg_session_error(
            context,
            origin,
            "teaching_plan_reconciliation_rejected",
            400,
            course_id=payload["course_id"],
            mode="apply" if payload["apply"] else "preview",
            stage="validate_reconciliation",
        )
    except FirestoreAccessDenied:
        return _ufmg_session_error(
            context,
            origin,
            "teaching_plan_reconciliation_access_denied",
            403,
            course_id=payload["course_id"],
            mode="apply" if payload["apply"] else "preview",
            stage="firestore_access",
        )
    except FirestoreUnavailable:
        return _ufmg_session_error(
            context,
            origin,
            "teaching_plan_reconciliation_store_unavailable",
            503,
            course_id=payload["course_id"],
            mode="apply" if payload["apply"] else "preview",
            stage="firestore_transport",
        )
    _log(
        context,
        "teaching_plan_reconciliation_succeeded",
        course_id=result["course_id"],
        mode=result["mode"],
        matched=result["matched"],
        missing=result["missing"],
        conflicting=result["conflicting"],
        assessments_linked=result["assessments_linked"],
        assessment_conflicts=result["assessment_conflicts"],
        outside_schedule=result["outside_schedule"],
        workload_validation=result["workload_validation"],
        applied=result["applied"],
        proposed_changes=cast(list[dict[str, object]], result["changes"])[:10],
        excluded_occurrences=cast(list[dict[str, object]], result["excluded"])[:10],
        conflict_occurrence_keys=[
            item["occurrence_key"] for item in cast(list[dict[str, object]], result["conflicts"])
        ],
    )
    return _respond(context, result, origin=origin)


def _attendance(context: Any, origin: str | None) -> Any:
    _, rejected = _authentication(context, origin, "/v1/attendance/evaluate")
    if rejected is not None:
        return rejected
    try:
        result = evaluate_attendance(context.req.body_json)
    except (InvalidAttendanceRequest, TypeError, ValueError):
        _error(context, "attendance_rejected")
        return _respond(context, {"error": "invalid_request"}, 400, origin)
    _log(context, "attendance_evaluated")
    return _respond(context, result, origin=origin)


def _overview(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/overview")
    if rejected is not None:
        return rejected
    if environ.get("ENABLE_OVERVIEW_READS", "").lower() != "true":
        return _overview_error(context, origin, "overview_reads_disabled", 503)
    try:
        items = _overview_repository(context.req.headers, cast(str, user_id)).load()
    except OverviewTooLarge:
        return _overview_error(context, origin, "overview_too_large", 409)
    except (InvalidCourse, InvalidSchedule, FirestoreRequestRejected, TypeError, ValueError):
        return _overview_error(context, origin, "overview_data_invalid", 500)
    except FirestoreAccessDenied:
        return _overview_error(context, origin, "overview_access_denied", 403)
    except FirestoreUnavailable:
        return _overview_error(context, origin, "overview_store_unavailable", 503)
    _log(
        context,
        "overview_load_succeeded",
        course_count=len(items),
        session_count=sum(len(item["sessions"]) for item in items),
    )
    return _respond(context, {"items": items}, origin=origin)


def _checkpoint_delivery(context: Any, origin: str | None, course_id: str, session_id: str) -> Any:
    started = perf_counter()
    user_id, rejected = _authentication(context, origin, "/v1/sessions/checkpoints/put")
    if rejected is not None:
        return rejected
    fields: dict[str, Any] = {"request_id": _REQUEST_ID.get()}
    repository: SessionMutationRepository | None = None
    stage = "validation"

    def fail(event: str, status: int) -> Any:
        _error(
            context,
            event,
            **fields,
            stage=getattr(repository, "checkpoint_stage", stage),
            stage_duration_ms=_elapsed_ms(getattr(repository, "checkpoint_stage_started", started)),
            duration_ms=_elapsed_ms(started),
        )
        return _respond(context, {"error": event}, status, origin)

    if environ.get("ENABLE_SESSION_WRITES", "").lower() != "true":
        return fail("session_writes_disabled", 503)
    try:
        validate_course_id(course_id)
        validate_course_id(session_id)
        body = validate_checkpoint_payload(context.req.body_json)
        fields = {
            **fields,
            "course_id": course_id,
            "session_id": session_id,
            "call_count": body["call_count"],
            "lesson_count": body["lesson_count"],
            "evidence": body,
            "first_operation_id": body["first"]["operation_id"] if body["first"] else None,
            "second_operation_id": body["second"]["operation_id"] if body["second"] else None,
        }
        stage = "conditional_apply"
        _log(context, "checkpoint_delivery_started", **fields)
        result = _session_repository(context.req.headers, cast(str, user_id)).apply_checkpoints(
            course_id,
            session_id,
            body,
        )
    except FirestoreConflict:
        return fail("checkpoint_conflict", 409)
    except FirestoreNotFound:
        return fail("session_not_found", 404)
    except FirestoreAccessDenied:
        return fail("session_access_denied", 403)
    except FirestoreUnavailable:
        return fail("session_store_unavailable", 503)
    except (InvalidSchedule, FirestoreRequestRejected):
        return fail("session_data_invalid", 500)
    except (InvalidSessionMutation, InvalidCourse, TypeError, ValueError) as error:
        fields["cause_type"] = type(error).__name__
        fields["validation_reason"] = str(error)[:160]
        return fail("checkpoint_rejected", 400)
    _log(
        context,
        "checkpoint_delivery_succeeded",
        **{**fields, **result},
        duration_ms=_elapsed_ms(started),
    )
    return _respond(context, result, origin=origin)


def _session_mutation(
    context: Any,
    origin: str | None,
    course_id: str,
    session_id: str,
    mutation: str,
) -> Any:
    if mutation == "checkpoints":
        return _checkpoint_delivery(context, origin, course_id, session_id)
    route = f"/v1/sessions/{mutation}/put"
    user_id, rejected = _authentication(context, origin, route)
    if rejected is not None:
        return rejected
    if environ.get("ENABLE_SESSION_WRITES", "").lower() != "true":
        return _session_error(context, origin, "session_writes_disabled", 503)
    try:
        repository = _session_repository(context.req.headers, cast(str, user_id))
        if mutation == "attendance":
            result = repository.save_attendance(
                course_id,
                session_id,
                context.req.body_json,
            )
            body = context.req.body_json
            _log(
                context,
                "attendance_save_succeeded",
                manual_correction=isinstance(body, Mapping) and "absences" in body,
            )
        else:
            result = repository.save_calendar_status(
                course_id,
                session_id,
                context.req.body_json,
            )
            _log(context, "calendar_status_save_succeeded")
    except InactiveAttendanceSession:
        return _session_error(context, origin, "attendance_inactive_session", 409)
    except (InvalidSessionMutation, InvalidCourse, TypeError, ValueError):
        return _session_error(context, origin, "session_mutation_rejected", 400)
    except (InvalidSchedule, FirestoreRequestRejected):
        return _session_error(context, origin, "session_data_invalid", 500)
    except FirestoreNotFound:
        return _session_error(context, origin, "session_not_found", 404)
    except FirestoreAccessDenied:
        return _session_error(context, origin, "session_access_denied", 403)
    except FirestoreUnavailable:
        return _session_error(context, origin, "session_store_unavailable", 503)
    return _respond(context, result, origin=origin)


def _authentication(
    context: Any,
    origin: str | None,
    route: str,
) -> tuple[str | None, Any | None]:
    now = int(time())
    try:
        user_id = _firebase_identity(context.req.headers)
    except InvalidIdentity:
        _error(context, "firebase_identity_rejected")
        return None, _respond(context, {"error": "unauthorized"}, 401, origin)

    try:
        app = _firebase_app(context.req.headers, now)
    except InvalidAppCheck as error:
        _error(context, "app_check_rejected", reason=error.reason)
        return None, _respond(context, {"error": "app_check_invalid"}, 401, origin)

    try:
        _security_store(context.req.headers).consume(
            token_digest=app.token_digest,
            user_id=user_id,
            route=route,
            expires_at=app.expires_at,
            now=now,
            # File metadata is a read, despite using POST for its structured IDs.
            # Keep App Check verification and the budget, without one-use tokens.
            enforce_replay=(
                context.req.method.upper() != "GET"
                and route != "/v1/ufmg/moodle/material-files/post"
            ),
        )
    except ReplayDetected:
        _error(context, "app_check_replayed")
        return None, _respond(context, {"error": "app_check_replayed"}, 409, origin)
    except RateLimitExceeded as error:
        _error(
            context,
            "rate_limit_exceeded",
            error_code="RATE_LIMITED",
            request_id=_REQUEST_ID.get(),
            retry_after=error.retry_after,
            route=route,
            status_code=429,
        )
        return None, _respond(
            context,
            {"error": "rate_limited", "error_code": "RATE_LIMITED"},
            429,
            origin,
            {"Retry-After": str(error.retry_after)},
        )
    except (SecurityStoreUnavailable, ValueError):
        _error(context, "security_guard_unavailable")
        return None, _respond(
            context,
            {"error": "security_guard_unavailable"},
            503,
            origin,
        )

    return user_id, None


def _courses_list(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/courses")
    if rejected is not None:
        return rejected
    try:
        courses = _course_repository(context.req.headers, cast(str, user_id)).list_courses()
    except (InvalidCourse, FirestoreRequestRejected):
        return _course_error(context, origin, "course_data_invalid", 500)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    _log(context, "course_list_succeeded", count=len(courses))
    return _respond(context, {"courses": courses}, origin=origin)


def _course_plan_sync_policy(context: Any, origin: str | None, method: str, course_id: str) -> Any:
    uid, rejected = _authentication(context, origin, f"/v1/courses/plan-sync/{method.lower()}")
    if rejected is not None:
        return rejected
    try:
        course = _course_repository(context.req.headers, cast(str, uid)).get_course(course_id)
        policy = CourseSyncPolicy(
            _firestore(context.req.headers, cast(str, uid)),
            telemetry=lambda e, f: _academic_sync_telemetry(context, e, f),
        )
        if method == "PUT":
            body = context.req.body_json
            if (
                not isinstance(body, dict)
                or set(body) != {"paused"}
                or type(body["paused"]) is not bool
            ):
                raise ValueError("invalid sync policy")
            policy.confirm_plan(
                course_id, now=int(time()), term=course["term"], paused=body["paused"]
            )
        return _respond(
            context,
            {"paused": policy.manual_paused(course_id, course["term"])},
            origin=origin,
        )
    except (ValueError, InvalidCourse, FirestoreNotFound) as error:
        _error(
            context,
            "course_sync_policy_rejected_details",
            course_id=course_id,
            method=method,
            reason=type(error).__name__,
        )
        return _course_error(context, origin, "course_sync_policy_rejected", 400)
    except (FirestoreUnavailable, FirestoreAccessDenied) as error:
        _error(
            context,
            "course_sync_policy_store_failed",
            course_id=course_id,
            method=method,
            reason=type(error).__name__,
        )
        return _course_error(context, origin, "course_sync_policy_unavailable", 503)


def _course_workspace(
    context: Any, origin: str | None, method: str, course_id: str, section: str, item_id: str | None
) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/courses/workspace/" + method.lower())
    if rejected is not None:
        return rejected
    started = perf_counter()
    fields: dict[str, object] = {
        "course_id": course_id,
        "section": section,
        "action": method.lower(),
        "stage": "course_lookup",
    }
    if item_id is not None:
        fields["item_id"] = item_id
    _academic_sync_telemetry(context, "course_workspace_started", fields)

    def fail(code: str, status: int, **details: object) -> Any:
        _academic_sync_telemetry(
            context,
            "course_workspace_failed",
            {**fields, "duration_ms": _elapsed_ms(started), "failure_code": code, **details},
        )
        return _respond(context, {"error": code}, status, origin)

    try:
        uid = cast(str, user_id)
        courses = _course_repository(context.req.headers, uid)
        course = courses.get_course(course_id)
        fields["course_code"] = course["code"]
        firestore = _firestore(context.req.headers, uid)
        body: dict[str, Any]
        fields["stage"] = section + "_" + method.lower()
        if section == "dates":
            repository = AcademicDateRepository(firestore)
            if method == "GET" and item_id is None:
                values = repository.list_dates(course_id)
                body = {
                    "dates": [
                        {**value, "course_id": course_id, "course_code": course["code"]}
                        for value in values
                    ]
                }
            elif method == "PUT" and item_id is not None:
                value = repository.save_date(course_id, item_id, context.req.body_json)
                body = {"date": {**value, "course_id": course_id, "course_code": course["code"]}}
            elif method == "DELETE" and item_id is not None:
                repository.delete_date(course_id, item_id)
                body = {"deleted": True}
            else:
                return _respond(context, {"error": "not_found"}, 404, origin)
        elif method != "GET":
            return _respond(context, {"error": "not_found"}, 404, origin)
        elif section == "plan" and item_id is None:
            try:
                body = {"plan": TeachingPlanRepository(firestore).load(course_id)}
            except TeachingPlanNotFound:
                body = {"plan": None}
        elif section == "activities":
            snapshot = ActivitySnapshotRepository(firestore).load(course_id)
            if item_id is None:
                body = snapshot
            else:
                entry = next(
                    (entry for entry in snapshot["activities"] if entry["source_id"] == item_id),
                    None,
                )
                if entry is None:
                    return fail("activity_not_in_snapshot", 404)
                body = {**entry, "synced_at": snapshot["synced_at"]}
                try:
                    service = _course_activity_service(context.req.headers, uid, courses=courses)
                    body.update(service.authorize_saved(uid, course_id, entry, now=int(time())))
                except Exception as error:
                    _academic_sync_telemetry(
                        context,
                        "activity_snapshot_authorization_failed",
                        {
                            **fields,
                            "reason": type(error).__name__,
                            "content_preserved": True,
                        },
                    )
        else:
            return _respond(context, {"error": "not_found"}, 404, origin)
    except ActivitySnapshotMissing:
        return fail("activity_snapshot_missing", 409)
    except InvalidActivitySnapshot:
        return fail("activity_snapshot_invalid", 500)
    except CourseMoodleNotLinked:
        return fail("course_moodle_not_linked", 409)
    except UFMGReauthenticationRequired:
        return fail("ufmg_reauthentication_required", 401)
    except InvalidMoodleResponse as error:
        return fail("moodle_response_invalid", 502, reason=error.reason, **error.details)
    except (MoodleUnavailable, UFMGSessionStoreUnavailable, MoodleTokenStoreUnavailable):
        return fail("moodle_unavailable", 503)
    except (InvalidAcademicDate, InvalidCourse, TypeError, ValueError):
        return fail("course_workspace_rejected", 400)
    except InvalidTeachingPlan:
        return fail("teaching_plan_data_invalid", 500)
    except FirestoreNotFound:
        return fail("course_not_found", 404)
    except FirestoreAccessDenied:
        return fail("course_access_denied", 403)
    except (FirestoreUnavailable, FirestoreRequestRejected):
        return fail("course_store_unavailable", 503)
    if "synced_at" in body:
        fields["snapshot_synced_at"] = body["synced_at"]
    _academic_sync_telemetry(
        context,
        "course_workspace_succeeded",
        {
            **fields,
            "duration_ms": _elapsed_ms(started),
            "item_count": len(cast(list[Any], body.get("dates", body.get("activities", [])))),
        },
    )
    return _respond(context, body, origin=origin)


def _academic_dates(context: Any, origin: str | None) -> Any:
    user_id, rejected = _authentication(context, origin, "/v1/moodle/dates")
    if rejected is not None:
        return rejected
    try:
        courses = _course_repository(context.req.headers, cast(str, user_id)).list_courses()
        repository = AcademicDateRepository(_firestore(context.req.headers, cast(str, user_id)))
        values = [
            {**item, "course_id": course["id"], "course_code": course["code"]}
            for course in courses
            for item in repository.list_dates(course["id"])
        ]
        if len(values) > 500:
            raise InvalidAcademicDate("too many academic dates")
        values.sort(key=lambda item: (item["due_at"], item["course_code"], item["id"]))
    except (InvalidAcademicDate, InvalidCourse, FirestoreRequestRejected, TypeError, ValueError):
        return _ufmg_session_error(context, origin, "academic_dates_invalid", 500)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    _log(context, "academic_date_list_succeeded", count=len(values), course_count=len(courses))
    return _respond(context, {"dates": values}, origin=origin)


def _course_mutation(context: Any, origin: str | None, method: str, course_id: str) -> Any:
    user_id, rejected = _authentication(context, origin, f"/v1/courses/{method.lower()}")
    if rejected is not None:
        return rejected
    try:
        valid_id = validate_course_id(course_id)
        repository = _course_repository(context.req.headers, cast(str, user_id))
        if method == "PUT":
            payload = {**context.req.body_json, "id": valid_id}
            course = repository.save_course(payload)
            _log(
                context,
                "course_save_succeeded",
                course_id=course["id"],
                course_code=course["code"],
                modality=course.get("modality", "in_person"),
                attendance_policy=course.get("attendance_policy", "required"),
                session_history_preserved=True,
            )
            return _respond(context, {"course": course}, origin=origin)
        repository.delete_course(valid_id)
    except DuplicateCourseCode:
        return _course_error(context, origin, "course_code_conflict", 409)
    except (InvalidCourse, FirestoreRequestRejected, TypeError, ValueError):
        return _course_error(context, origin, "course_rejected", 400)
    except FirestoreNotFound:
        return _course_error(context, origin, "course_not_found", 404)
    except FirestoreAccessDenied:
        return _course_error(context, origin, "course_access_denied", 403)
    except FirestoreUnavailable:
        return _course_error(context, origin, "course_store_unavailable", 503)
    _log(context, "course_delete_succeeded")
    return _respond(context, {"deleted": True}, origin=origin)


def _course_repository(headers: dict[str, str], user_id: str) -> CourseRepository:
    return CourseRepository(_firestore(headers, user_id))


def _schedule_repository(headers: dict[str, str], user_id: str) -> ScheduleRepository:
    return ScheduleRepository(_firestore(headers, user_id))


def _teaching_plan_reconciliation_repository(
    headers: dict[str, str], user_id: str
) -> TeachingPlanReconciliationRepository:
    return TeachingPlanReconciliationRepository(_firestore(headers, user_id))


def _session_repository(headers: dict[str, str], user_id: str) -> SessionMutationRepository:
    return SessionMutationRepository(_firestore(headers, user_id))


def _overview_repository(headers: dict[str, str], user_id: str) -> AcademicOverviewRepository:
    return AcademicOverviewRepository(_firestore(headers, user_id))


def _ufmg_session_service(
    headers: dict[str, str], user_id: str | None = None, telemetry: Any = None
) -> UFMGSessionService:
    lifetime = None if user_id is None else _credential_lifetime(headers, user_id, telemetry)
    verifier = (
        None
        if lifetime is None
        else UFMGSessionVerifier(UFMGEnrollmentClient(telemetry=telemetry), lifetime)
    )
    return UFMGSessionService(UFMGAuthenticator(), _ufmg_session_store(headers), verifier)


def _ufmg_course_import_service(headers: dict[str, str], user_id: str) -> UFMGCourseImportService:
    return UFMGCourseImportService(
        _tracked_sessions(headers, user_id, _ufmg_session_store(headers)),
        UFMGEnrollmentClient(),
        _course_repository(headers, user_id),
    )


def _ufmg_schedule_import_service(
    headers: dict[str, str], user_id: str
) -> UFMGScheduleImportService:
    return UFMGScheduleImportService(
        _tracked_sessions(headers, user_id, _ufmg_session_store(headers)),
        UFMGEnrollmentClient(),
        _course_repository(headers, user_id),
        _schedule_repository(headers, user_id),
        _pendency_repository(headers),
    )


def _class_offer_refresh(
    headers: dict[str, str], user_id: str, telemetry: Any = None
) -> OfferRefresh:
    return OfferRefresh(
        _tracked_sessions(headers, user_id, _ufmg_session_store(headers), telemetry),
        SigaOfferClient(telemetry=telemetry),
        OfferRepository(_firestore(headers, user_id)),
        telemetry=telemetry,
    )


def _ufmg_sync_service(headers: dict[str, str], user_id: str) -> UFMGSyncService:
    sessions = _tracked_sessions(headers, user_id, _ufmg_session_store(headers))
    enrollments = UFMGEnrollmentClient()
    courses = _course_repository(headers, user_id)
    schedules = _schedule_repository(headers, user_id)
    dates = _moodle_date_import_service(headers, user_id)
    return UFMGSyncService(
        sessions,
        enrollments,
        UFMGCourseImportService(sessions, enrollments, courses),
        UFMGScheduleImportService(
            sessions, enrollments, courses, schedules, _pendency_repository(headers)
        ),
        dates,
    )


def _moodle_auto_refresh_client(
    client: MoodleStructuredDatesClient,
    sessions: Any,
    tokens: Any,
    user_id: str,
    telemetry: Any = None,
) -> AutoRenewingMoodleClient:
    recovery = MoodleCredentialRecovery(
        user_id,
        sessions,
        tokens,
        client,
        telemetry=telemetry,
        lifetime=lifetime_recorder(sessions),
    )
    return AutoRenewingMoodleClient(client, recovery, telemetry=telemetry)


def _moodle_date_import_service(
    headers: dict[str, str], user_id: str, telemetry: Any = None
) -> MoodleDateImportService:
    sessions = _tracked_sessions(headers, user_id, _ufmg_session_store(headers), telemetry)
    tokens = RequestCachedMoodleTokenStore(_moodle_token_store(headers))
    client = MoodleStructuredDatesClient(
        telemetry=telemetry, calendar_workers=_moodle_calendar_workers()
    )
    return MoodleDateImportService(
        sessions,
        _moodle_auto_refresh_client(client, sessions, tokens, user_id, telemetry),
        _course_repository(headers, user_id),
        AcademicDateRepository(_firestore(headers, user_id)),
        calendar_state=MoodleCalendarState(_firestore(headers, user_id), telemetry=telemetry),
        tokens=tokens,
        persistence_workers=_moodle_date_persistence_workers(),
        telemetry=telemetry,
    )


def _activity_snapshot_max_workers() -> int:
    """Bounded Moodle activity snapshot pool size from the environment."""
    raw = environ.get("MOODLE_ACTIVITY_SNAPSHOT_CONCURRENCY", "").strip()
    try:
        value = int(raw)
    except ValueError:
        return DEFAULT_ACTIVITY_SNAPSHOT_CONCURRENCY
    return min(max(value, MIN_ACTIVITY_SNAPSHOT_CONCURRENCY), MAX_ACTIVITY_SNAPSHOT_CONCURRENCY)


def _moodle_calendar_workers() -> int:
    """Bound calendar AJAX batches without unbounded upstream fan-out."""
    raw = environ.get("MOODLE_CALENDAR_CONCURRENCY", "3").strip()
    try:
        value = int(raw)
    except ValueError:
        value = 3
    return min(max(value, 1), 4)


def _moodle_date_persistence_workers() -> int:
    """Bound independent Firestore date reconciliations per sync run."""
    raw = environ.get("MOODLE_DATE_PERSISTENCE_CONCURRENCY", "4").strip()
    try:
        value = int(raw)
    except ValueError:
        value = 4
    return min(max(value, 1), 8)


def _moodle_activity_update_workers() -> int:
    """Bound per-course change probes; one probe per Moodle course is enough."""
    raw = environ.get("MOODLE_ACTIVITY_UPDATE_CONCURRENCY", "4").strip()
    try:
        value = int(raw)
    except ValueError:
        value = 4
    return min(max(value, 1), 8)


def _course_activity_service(
    headers: dict[str, str],
    user_id: str,
    *,
    courses: Any = None,
    catalog: Any = None,
    sessions: Any = None,
    client: Any = None,
    tokens: Any = None,
    telemetry: Any = None,
    policy: CourseSyncPolicy | None = None,
    force: bool = False,
) -> CourseActivityService:
    courses = courses or _course_repository(headers, user_id)
    catalog = catalog or _moodle_material_catalog_repository(headers, user_id)
    sessions = sessions or _tracked_sessions(
        headers, user_id, _ufmg_session_store(headers), telemetry
    )
    tokens = tokens or RequestCachedMoodleTokenStore(_moodle_token_store(headers))
    if client is None:
        raw_client = MoodleStructuredDatesClient(
            telemetry=telemetry, calendar_workers=_moodle_calendar_workers()
        )
        client = _moodle_auto_refresh_client(raw_client, sessions, tokens, user_id, telemetry)
    return CourseActivityService(
        courses,
        catalog,
        sessions,
        client,
        tokens,
        telemetry=telemetry,
        policy=policy,
        force=force,
        max_workers=_activity_snapshot_max_workers(),
        update_workers=_moodle_activity_update_workers(),
    )


def _discovered_courses(content: Any) -> list[dict[str, object]] | None:
    """Extract the per-sync discovery result shared with the snapshot stage."""
    if not isinstance(content, dict):
        return None
    courses = content.get("courses")
    if not isinstance(courses, list) or any(not isinstance(course, dict) for course in courses):
        return None
    return courses


def _moodle_grade_sync(firestore: Any, client: Any, tokens: Any, telemetry: Any = None) -> Any:
    """Build the best-effort Moodle grade-total snapshot stage for one sync."""
    service = MoodleGradeSnapshotService(
        client, tokens, MoodleGradeSnapshotRepository(firestore), telemetry=telemetry
    )
    return lambda uid, now, content=None: service.sync(uid, now=now, content=content)


def _moodle_notice_sync(firestore: Any, client: Any, tokens: Any, telemetry: Any = None) -> Any:
    """Build the best-effort Moodle course-announcement snapshot stage for one sync."""
    service = MoodleNoticeSnapshotService(
        client, tokens, MoodleNoticeSnapshotRepository(firestore), telemetry=telemetry
    )
    return lambda uid, now, content=None: service.sync(uid, now=now, content=content)


def _moodle_inbox_sync(firestore: Any, client: Any, tokens: Any, telemetry: Any = None) -> Any:
    """Build the best-effort Moodle direct-message inbox stage for one sync."""
    service = MoodleInboxSnapshotService(
        client, tokens, MoodleInboxSnapshotRepository(firestore), telemetry=telemetry
    )
    return lambda uid, now, content=None: service.sync(uid, now=now, content=content)


def _moodle_sync_service(
    headers: dict[str, str], user_id: str, telemetry: Any = None, *, force: bool = False
) -> MoodleSyncService:
    sessions = _tracked_sessions(
        headers, user_id, RequestCachedUFMGSessionStore(_ufmg_session_store(headers)), telemetry
    )
    raw_client = MoodleStructuredDatesClient(
        telemetry=telemetry, calendar_workers=_moodle_calendar_workers()
    )
    moodle_tokens = RequestCachedMoodleTokenStore(_moodle_token_store(headers))
    client = _moodle_auto_refresh_client(raw_client, sessions, moodle_tokens, user_id, telemetry)
    # Build all Firestore-backed snapshot dependencies on the request thread.
    # ContextVars do not propagate into ThreadPoolExecutor workers, so creating
    # them inside snapshot_sync would silently drop request-level dependency
    # telemetry and under-count the critical path.
    firestore = _firestore(headers, user_id)
    courses = _course_repository(headers, user_id)
    activity_catalog = _moodle_material_catalog_repository(headers, user_id)
    activity_policy = CourseSyncPolicy(firestore, telemetry=telemetry)
    activity_snapshots = ActivitySnapshotRepository(firestore)
    activity_service = _course_activity_service(
        headers,
        user_id,
        courses=courses,
        catalog=activity_catalog,
        sessions=sessions,
        client=client,
        tokens=moodle_tokens,
        telemetry=telemetry,
        policy=activity_policy,
        force=force,
    )
    return MoodleSyncService(
        MoodleDateImportService(
            sessions,
            client,
            courses,
            AcademicDateRepository(firestore),
            calendar_state=MoodleCalendarState(firestore, telemetry=telemetry),
            tokens=moodle_tokens,
            persistence_workers=_moodle_date_persistence_workers(),
            telemetry=telemetry,
        ),
        MoodleContentDiscoveryService(
            sessions,
            client,
            courses,
            activity_catalog,
            tokens=moodle_tokens,
            telemetry=telemetry,
        ),
        MoodleMobileCapabilityService(
            sessions,
            client,
            moodle_tokens,
        ),
        snapshot_sync=lambda uid, now, content=None: activity_service.sync_snapshots(
            uid,
            now=now,
            snapshots=activity_snapshots,
            discovered=_discovered_courses(content),
        ),
        grade_sync=_moodle_grade_sync(firestore, client, moodle_tokens, telemetry),
        notice_sync=_moodle_notice_sync(firestore, client, moodle_tokens, telemetry),
        inbox_sync=_moodle_inbox_sync(firestore, client, moodle_tokens, telemetry),
        connection_count=lambda: raw_client.connection_count,
        telemetry=telemetry,
        parallel_stages=True,
    )


def _unified_academic_sync_service(
    headers: dict[str, str],
    user_id: str,
    telemetry: Any = None,
    *,
    force: bool = False,
) -> UnifiedAcademicSyncService:
    sessions = _tracked_sessions(
        headers, user_id, RequestCachedUFMGSessionStore(_ufmg_session_store(headers)), telemetry
    )
    enrollments = UFMGEnrollmentClient(telemetry=telemetry)
    raw_client = MoodleStructuredDatesClient(
        telemetry=telemetry, calendar_workers=_moodle_calendar_workers()
    )
    moodle_tokens = RequestCachedMoodleTokenStore(_moodle_token_store(headers))
    client = _moodle_auto_refresh_client(raw_client, sessions, moodle_tokens, user_id, telemetry)
    firestore = _firestore(headers, user_id)
    courses = CourseRepository(firestore)
    activity_catalog = MoodleMaterialCatalogRepository(firestore)
    activity_policy = CourseSyncPolicy(firestore, telemetry=telemetry)
    activity_snapshots = ActivitySnapshotRepository(firestore)
    activity_service = _course_activity_service(
        headers,
        user_id,
        courses=courses,
        catalog=activity_catalog,
        sessions=sessions,
        client=client,
        tokens=moodle_tokens,
        telemetry=telemetry,
        policy=activity_policy,
        force=force,
    )
    dates = AcademicDateRepository(firestore)
    siga = UFMGSyncService(
        sessions,
        enrollments,
        UFMGCourseImportService(sessions, enrollments, courses),
        UFMGScheduleImportService(
            sessions,
            enrollments,
            courses,
            ScheduleRepository(firestore),
            _pendency_repository(headers),
        ),
        MoodleDateImportService(
            sessions,
            client,
            courses,
            dates,
            calendar_state=MoodleCalendarState(firestore, telemetry=telemetry),
            tokens=moodle_tokens,
            persistence_workers=_moodle_date_persistence_workers(),
            telemetry=telemetry,
        ),
        telemetry=telemetry,
        study_plan=SigaStudyPlanSync(
            SigaStudyPlanClient(telemetry=telemetry),
            StudyPlanRepository(firestore),
            telemetry=telemetry,
        ),
        diario_grades=DiarioGradeSnapshotService(
            DiarioGradesClient(telemetry=telemetry),
            DiarioGradeSnapshotRepository(firestore),
            telemetry=telemetry,
        ),
    )
    on_demand_siga = OnDemandSigaSync(
        siga,
        SigaRefreshState(firestore),
        force=force,
        max_age_days=siga_max_age_days(environ.get("SIGA_REFRESH_MAX_AGE_DAYS", "")),
        telemetry=telemetry,
    )
    moodle = MoodleSyncService(
        MoodleDateImportService(
            sessions,
            client,
            courses,
            dates,
            calendar_state=MoodleCalendarState(firestore, telemetry=telemetry),
            tokens=moodle_tokens,
            persistence_workers=_moodle_date_persistence_workers(),
            telemetry=telemetry,
        ),
        MoodleContentDiscoveryService(
            sessions,
            client,
            courses,
            activity_catalog,
            tokens=moodle_tokens,
            telemetry=telemetry,
        ),
        MoodleMobileCapabilityService(
            sessions,
            client,
            moodle_tokens,
        ),
        snapshot_sync=lambda uid, now, content=None: activity_service.sync_snapshots(
            uid,
            now=now,
            snapshots=activity_snapshots,
            discovered=_discovered_courses(content),
        ),
        grade_sync=_moodle_grade_sync(firestore, client, moodle_tokens, telemetry),
        notice_sync=_moodle_notice_sync(firestore, client, moodle_tokens, telemetry),
        inbox_sync=_moodle_inbox_sync(firestore, client, moodle_tokens, telemetry),
        connection_count=lambda: raw_client.connection_count,
        telemetry=telemetry,
        parallel_stages=True,
    )
    plans = MoodleTeachingPlanImportService(
        sessions,
        client,
        courses,
        TeachingPlanRepository(firestore),
        dates,
        tokens=moodle_tokens,
        telemetry=telemetry,
    )
    return UnifiedAcademicSyncService(
        on_demand_siga,
        moodle,
        AdaptiveTeachingPlanImporter(
            plans,
            CourseSyncPolicy(firestore, telemetry=telemetry),
            force=force,
            created_at=lambda cid: courses.get_course(cid).get("created_at"),
        ),
        TeachingPlanReconciliationRepository(firestore, courses=courses, telemetry=telemetry),
        telemetry=telemetry,
        plan_workers=6,
        ufmg_session_optional=not force,
    )


def _official_calendar_service(
    headers: dict[str, str],
    user_id: str,
    telemetry: Any = None,
) -> OfficialCalendarService:
    firestore = _firestore(headers, user_id)
    return OfficialCalendarService(
        CourseRepository(firestore),
        OfficialCalendarSessionRepository(firestore),
        OfficialCalendarClient(telemetry=telemetry),
        telemetry=telemetry,
    )


def _moodle_content_discovery_service(
    headers: dict[str, str], user_id: str, telemetry: Any = None
) -> MoodleContentDiscoveryService:
    sessions = _tracked_sessions(headers, user_id, _ufmg_session_store(headers), telemetry)
    tokens = RequestCachedMoodleTokenStore(_moodle_token_store(headers))
    client = MoodleStructuredDatesClient(telemetry=telemetry)
    return MoodleContentDiscoveryService(
        sessions,
        _moodle_auto_refresh_client(client, sessions, tokens, user_id, telemetry),
        _course_repository(headers, user_id),
        _moodle_material_catalog_repository(headers, user_id),
        tokens=tokens,
        telemetry=telemetry,
    )


def _moodle_material_catalog_service(
    headers: dict[str, str], user_id: str
) -> MoodleMaterialCatalogService:
    return MoodleMaterialCatalogService(
        _course_repository(headers, user_id),
        _moodle_material_catalog_repository(headers, user_id),
    )


def _moodle_material_catalog_repository(
    headers: dict[str, str], user_id: str
) -> MoodleMaterialCatalogRepository:
    return MoodleMaterialCatalogRepository(_firestore(headers, user_id))


def _moodle_mobile_capability_service(
    headers: dict[str, str],
) -> MoodleMobileCapabilityService:
    return MoodleMobileCapabilityService(
        _ufmg_session_store(headers),
        MoodleStructuredDatesClient(),
        _moodle_token_store(headers),
    )


def _moodle_material_service(
    headers: dict[str, str], user_id: str, telemetry: Any = None
) -> MoodleMaterialService:
    sessions = _tracked_sessions(headers, user_id, _ufmg_session_store(headers), telemetry)
    tokens = RequestCachedMoodleTokenStore(_moodle_token_store(headers))
    client = MoodleStructuredDatesClient(telemetry=telemetry)
    return MoodleMaterialService(
        tokens,
        _moodle_auto_refresh_client(client, sessions, tokens, user_id, telemetry),
    )


def _moodle_diario_plan_service(headers: dict[str, str]) -> MoodleDiarioPlanService:
    return MoodleDiarioPlanService(
        _ufmg_session_store(headers),
        MoodleStructuredDatesClient(),
    )


def _moodle_teaching_plan_import_service(
    headers: dict[str, str], user_id: str
) -> MoodleTeachingPlanImportService:
    firestore = _firestore(headers, user_id)
    return MoodleTeachingPlanImportService(
        _tracked_sessions(headers, user_id, _ufmg_session_store(headers)),
        MoodleStructuredDatesClient(),
        _course_repository(headers, user_id),
        TeachingPlanRepository(firestore),
        AcademicDateRepository(firestore),
    )


def _moodle_teaching_plan_batch_service(
    headers: dict[str, str], user_id: str
) -> MoodleTeachingPlanImportService:
    """Batch import reuses one decrypted UFMG session for the whole request."""
    firestore = _firestore(headers, user_id)
    return MoodleTeachingPlanImportService(
        _tracked_sessions(
            headers, user_id, RequestCachedUFMGSessionStore(_ufmg_session_store(headers))
        ),
        MoodleStructuredDatesClient(),
        _course_repository(headers, user_id),
        TeachingPlanRepository(firestore),
        AcademicDateRepository(firestore),
    )


def _credential_lifetime(
    headers: dict[str, str], user_id: str, telemetry: Any = None
) -> CredentialLifetimeRecorder | None:
    """Build the best-effort lifetime recorder; evidence never blocks a request."""

    try:
        return CredentialLifetimeRecorder(_firestore(headers, user_id), telemetry=telemetry)
    except Exception:
        return None


def _tracked_sessions(
    headers: dict[str, str], user_id: str, store: Any, telemetry: Any = None
) -> Any:
    """Record UFMG session rejections and SIGA/SAML successes on sync paths."""

    lifetime = _credential_lifetime(headers, user_id, telemetry)
    return store if lifetime is None else LifetimeTrackingUFMGSessionStore(store, lifetime)


def _ufmg_session_store(headers: dict[str, str]) -> AppwriteUFMGSessionStore:
    endpoint = environ.get("APPWRITE_FUNCTION_API_ENDPOINT", "")
    project = environ.get("APPWRITE_FUNCTION_PROJECT_ID", "")
    database = environ.get("SECURITY_DATABASE_ID", "")
    table = environ.get("UFMG_SESSION_TABLE_ID", "")
    key = _header(headers, "x-appwrite-key")
    if not all((endpoint, project, database, table, key)):
        raise UFMGSessionStoreUnavailable("UFMG session store unavailable")
    secrets = UFMGSessionSecrets.from_environment(environ)
    client = Client().set_endpoint(endpoint).set_project(project).set_key(key)
    store = AppwriteUFMGSessionStore(
        TablesDB(client),
        database_id=database,
        table_id=table,
        cipher=UFMGSessionCipher(
            secrets.encryption_keys,
            active_version=secrets.active_version,
        ),
        index_key=secrets.index_key,
    )
    return store


def _moodle_token_store(headers: dict[str, str]) -> AppwriteMoodleTokenStore:
    endpoint = environ.get("APPWRITE_FUNCTION_API_ENDPOINT", "")
    project = environ.get("APPWRITE_FUNCTION_PROJECT_ID", "")
    database = environ.get("SECURITY_DATABASE_ID", "")
    table = environ.get("UFMG_SESSION_TABLE_ID", "")
    key = _header(headers, "x-appwrite-key")
    if not all((endpoint, project, database, table, key)):
        raise UFMGSessionStoreUnavailable("UFMG session store unavailable")
    secrets = UFMGSessionSecrets.from_environment(environ)
    client = Client().set_endpoint(endpoint).set_project(project).set_key(key)
    return AppwriteMoodleTokenStore(
        TablesDB(client),
        database_id=database,
        table_id=table,
        cipher=MoodleTokenCipher(
            secrets.encryption_keys,
            active_version=secrets.active_version,
        ),
        index_key=secrets.index_key,
    )


def _firestore(headers: dict[str, str], user_id: str) -> FirestoreRestClient:
    metrics = _REQUEST_METRICS.get()

    return FirestoreRestClient(
        project_id=environ.get("FIREBASE_PROJECT_ID", ""),
        user_id=user_id,
        id_token=firebase_bearer_token(headers),
        telemetry=metrics.record if metrics is not None else None,
    )


def _course_error(context: Any, origin: str | None, error: str, status: int) -> Any:
    _error(context, error)
    return _respond(context, {"error": error}, status, origin)


def _ufmg_session_error(
    context: Any,
    origin: str | None,
    error: str,
    status: int,
    **log_fields: Any,
) -> Any:
    _error(context, error, **log_fields)
    return _respond(context, {"error": error}, status, origin)


def _overview_error(context: Any, origin: str | None, error: str, status: int) -> Any:
    _error(context, error)
    return _respond(context, {"error": error}, status, origin)


def _schedule_error(
    context: Any,
    origin: str | None,
    error: str,
    status: int,
    **fields: Any,
) -> Any:
    _error(context, error, **fields)
    return _respond(context, {"error": error, **fields}, status, origin)


def _session_error(context: Any, origin: str | None, error: str, status: int) -> Any:
    _error(context, error)
    return _respond(context, {"error": error}, status, origin)


def _official_calendar_error(
    context: Any, origin: str | None, error: str, status: int, **fields: Any
) -> Any:
    _error(context, error, **fields)
    return _respond(context, {"error": error}, status, origin)


def _session_mutation_path(path: str) -> tuple[str, str, str] | None:
    segments = path.strip("/").split("/")
    if (
        len(segments) == 6
        and segments[:2] == ["v1", "courses"]
        and segments[3] == "sessions"
        and segments[5] in {"attendance", "calendar-status", "checkpoints"}
    ):
        mutation = segments[5].replace("-", "_")
        return segments[2], segments[4], mutation
    return None


def _is_public_api_path(path: str) -> bool:
    return (
        path
        in {
            "/v1/identity",
            "/v1/attendance/evaluate",
            "/v1/courses",
            "/v1/moodle/dates",
            "/v1/moodle/materials",
            "/v1/overview",
            "/v1/ufmg/session",
            "/v1/ufmg/import/courses",
            "/v1/ufmg/import/schedules",
            "/v1/ufmg/import/dates",
            "/v1/ufmg/discover/content",
            "/v1/ufmg/moodle/capabilities",
            "/v1/ufmg/moodle/token-diagnostics",
            "/v1/ufmg/moodle/material-files",
            "/v1/ufmg/moodle/diario-plan",
            "/v1/ufmg/import/teaching-plan",
            "/v1/ufmg/import/teaching-plans",
            "/v1/ufmg/reconcile/teaching-plan",
            "/v1/ufmg/sync/moodle",
            "/v1/ufmg/sync/all",
            "/v1/ufmg/sync/job",
            "/v1/ufmg/sync",
            "/v1/ufmg/sync/siga",
            "/v1/offers/refresh",
            "/v1/ufmg/mail",
            "/v1/calendar/official/preview",
            "/v1/calendar/official/apply",
            "/v1/schedule/pendencies",
            "/v1/registration/drafts",
        }
        or path.startswith("/v1/courses/")
        or re.fullmatch(r"/v1/schedule/pendencies/[^/]+/decision", path) is not None
        or re.fullmatch(r"/v1/registration/drafts/[^/]+", path) is not None
        or re.fullmatch(r"/v1/ufmg/mail/messages/[0-9A-F]{32}", path) is not None
    )


def _firebase_identity(headers: dict[str, str]) -> str:
    identity = verify_firebase_identity(headers, environ.get("FIREBASE_PROJECT_ID", ""))
    return identity.uid


def _firebase_app(headers: dict[str, str], now: int) -> FirebaseAppIdentity:
    return verify_firebase_app_check(
        headers,
        project_number=environ.get("FIREBASE_PROJECT_NUMBER", ""),
        allowed_app_ids={
            value.strip()
            for value in environ.get("FIREBASE_APP_IDS", "").split(",")
            if value.strip()
        },
        now=now,
    )


def _security_store(headers: dict[str, str]) -> AppwriteSecurityStore:
    values = {
        "endpoint": environ.get("APPWRITE_FUNCTION_API_ENDPOINT"),
        "project": environ.get("APPWRITE_FUNCTION_PROJECT_ID"),
        "database": environ.get("SECURITY_DATABASE_ID"),
        "table": environ.get("SECURITY_TABLE_ID"),
        "key": _header(headers, "x-appwrite-key"),
    }
    if any(not value for value in values.values()):
        raise SecurityStoreUnavailable("security store unavailable")
    try:
        rate_limit = int(environ.get("RATE_LIMIT_PER_MINUTE", "20"))
    except ValueError:
        raise SecurityStoreUnavailable("security store unavailable") from None

    client = (
        Client()
        .set_endpoint(values["endpoint"])
        .set_project(values["project"])
        .set_key(values["key"])
    )
    return AppwriteSecurityStore(
        TablesDB(client),
        database_id=cast(str, values["database"]),
        table_id=cast(str, values["table"]),
        rate_limit=rate_limit,
        window_seconds=60,
    )


def _allowed_origin(origin: str) -> str | None:
    if not origin:
        return None
    configured = {
        value.strip()
        for value in environ.get("ALLOWED_ORIGINS", "").split(",")
        if value.strip().startswith("https://")
        or value.strip().startswith("http://localhost")
        or value.strip().startswith("http://127.0.0.1")
    }
    return origin if origin in configured else None


def _payload_error(headers: dict[str, str], body: bytes) -> str | None:
    declared = _header(headers, "content-length")
    if declared:
        try:
            declared_size = int(declared)
        except ValueError:
            return "invalid_content_length"
        if declared_size < 0:
            return "invalid_content_length"
        if declared_size > MAX_REQUEST_BYTES:
            return "payload_too_large"
    if len(body) > MAX_REQUEST_BYTES:
        return "payload_too_large"
    return None


def _header(headers: dict[str, str], name: str) -> str:
    return next((value for key, value in headers.items() if key.lower() == name), "")


# Plan changes introduced by #315 (occurrences outside the weekly grade become
# makeup sessions). Every installed client validates ``changes[].action``
# against a closed set and rejects the whole sync result on an unknown value,
# so these stay server-side until a client advertises contract 4.
_MAKEUP_PLAN_ACTIONS = frozenset({"create_makeup", "classify_as_makeup"})


def _without_makeup_plan_changes(value: Any) -> Any:
    if isinstance(value, Mapping):
        output: dict[str, Any] = {}
        for key, item in value.items():
            if key == "changes" and isinstance(item, list):
                output[key] = [
                    _without_makeup_plan_changes(change)
                    for change in item
                    if not (
                        isinstance(change, Mapping) and change.get("action") in _MAKEUP_PLAN_ACTIONS
                    )
                ]
            else:
                output[key] = _without_makeup_plan_changes(item)
        return output
    if isinstance(value, list):
        return [_without_makeup_plan_changes(item) for item in value]
    return value


def _respond(
    context: Any,
    body: dict[str, Any],
    status: int = 200,
    origin: str | None = None,
    extra_headers: dict[str, str] | None = None,
) -> Any:
    _RESPONSE_STATUS.set(status)
    contract = _header(context.req.headers, "x-academic-contract")
    if contract != "3":
        # Older installed clients validate response keys exactly. Keep new
        # credential-age fields opt-in until the client advertises contract 3.
        lifetime_keys = {
            "age_seconds",
            "upstream_expiry_known",
            "credential_first_seen_at",
            "credential_age_seconds",
            "credential_expiry_known",
            "credential_expires_at",
        }

        def legacy_lifetime_shape(value: Any) -> Any:
            if isinstance(value, Mapping):
                return {
                    key: legacy_lifetime_shape(item)
                    for key, item in value.items()
                    if key not in lifetime_keys
                }
            if isinstance(value, list):
                return [legacy_lifetime_shape(item) for item in value]
            return value

        body = legacy_lifetime_shape(body)
    if contract == "2":
        # Installed APKs still use the strict v2 activity-summary shape.
        def v2_summary(value: dict[str, Any]) -> dict[str, Any]:
            output = dict(value)
            if isinstance(output.get("activities"), dict):
                output["activities"] = {
                    k: v for k, v in output["activities"].items() if k != "reused"
                }
            if isinstance(output.get("moodle"), dict):
                output["moodle"] = v2_summary(output["moodle"])
            return output

        body = v2_summary(body)
        if isinstance(body.get("result"), dict):
            body["result"] = v2_summary(body["result"])
    if contract not in {"2", "3"}:
        body = dict(body)
        if "dates" in body:
            body.pop("activities", None)
        if isinstance(body.get("moodle"), dict):
            body["moodle"] = {
                key: value for key, value in body["moodle"].items() if key != "activities"
            }
        summary_keys = {"total", "matched", "unmatched", "created", "updated", "unchanged"}

        def legacy_dates(value: Any) -> Any:
            return (
                {key: value[key] for key in summary_keys}
                if isinstance(value, Mapping) and summary_keys <= value.keys()
                else value
            )

        if summary_keys <= body.keys():
            body = legacy_dates(body)
        if "dates" in body:
            body["dates"] = legacy_dates(body["dates"])
        if isinstance(body.get("moodle"), Mapping) and "dates" in body["moodle"]:
            body["moodle"] = {**body["moodle"], "dates": legacy_dates(body["moodle"]["dates"])}
    if contract != "4":
        body = _without_makeup_plan_changes(body)
    headers = {
        "Cache-Control": "no-store",
        "Vary": "Origin",
        "X-Content-Type-Options": "nosniff",
        "X-Request-ID": _REQUEST_ID.get(),
    }
    if origin:
        headers["Access-Control-Allow-Origin"] = origin
        headers["Access-Control-Expose-Headers"] = "X-Request-ID"
    if extra_headers:
        headers.update(extra_headers)
    return context.res.json(body, status, headers)


def _elapsed_ms(started: float) -> float:
    return round((perf_counter() - started) * 1_000, 3)


def _validated_request_id(headers: dict[str, str]) -> str:
    candidate = _header(headers, "x-request-id")
    if _SAFE_REQUEST_ID.fullmatch(candidate):
        return candidate
    return f"request-{secrets.token_urlsafe(18)}"


def _route_name(path: str) -> str:
    if path in {
        "/v1/identity",
        "/v1/attendance/evaluate",
        "/v1/overview",
        "/v1/courses",
        "/v1/moodle/dates",
        "/v1/moodle/materials",
        "/v1/ufmg/session",
        "/v1/ufmg/import/courses",
        "/v1/ufmg/import/schedules",
        "/v1/ufmg/import/dates",
        "/v1/ufmg/discover/content",
        "/v1/ufmg/moodle/capabilities",
        "/v1/ufmg/moodle/material-files",
        "/v1/ufmg/moodle/diario-plan",
        "/v1/ufmg/import/teaching-plan",
        "/v1/ufmg/reconcile/teaching-plan",
        "/v1/ufmg/sync/moodle",
        "/v1/ufmg/sync/all",
        "/v1/ufmg/sync",
        "/v1/ufmg/sync/siga",
        "/v1/offers/refresh",
        "/v1/ufmg/mail",
        "/v1/calendar/official/preview",
        "/v1/calendar/official/apply",
        "/v1/schedule/pendencies",
        "/v1/registration/drafts",
    }:
        return path
    if re.fullmatch(r"/v1/ufmg/mail/messages/[0-9A-F]{32}", path):
        return "/v1/ufmg/mail/messages/:message_id"
    if re.fullmatch(r"/v1/schedule/pendencies/[^/]+/decision", path):
        return "/v1/schedule/pendencies/:pendency_id/decision"
    if re.fullmatch(r"/v1/registration/drafts/[^/]+", path):
        return "/v1/registration/drafts/:draft_id"
    if _session_mutation_path(path) is not None:
        mutation = path.rsplit("/", 1)[-1]
        return f"/v1/courses/:course_id/sessions/:session_id/{mutation}"
    if path.startswith("/v1/courses/") and path.endswith("/schedule"):
        return "/v1/courses/:course_id/schedule"
    if path.startswith("/v1/courses/"):
        return "/v1/courses/:course_id"
    return "unmatched"


def _telemetry_entity_id(fields: Mapping[str, Any]) -> str:
    """Resolve the report entity and keep separate requests distinct.

    Threaded callbacks may carry an explicit request id while the worker's
    ``ContextVar`` is empty.  Include that captured id in the deduplication
    identity so equal endpoint responses from two requests are not collapsed.
    """

    entity = ""
    for name in ("entity_id", "operation_id", "session_id", "course_id"):
        value = fields.get(name)
        if value:
            entity = str(value)
            break
    request_id = str(fields.get("request_id") or _REQUEST_ID.get() or "")
    if not entity:
        entity = "request"
    return f"{entity}:request:{request_id}" if request_id else entity


def _log(context: Any, event: str, **fields: Any) -> None:
    try:
        # Deduplicação ligada ao produtor real: ler repetidamente o mesmo
        # relatório dentro da mesma execução não cria novas escritas de log.
        category = str(fields.get("category", "general"))
        action = str(fields.get("action", event))
        entity_type = str(fields.get("entity_type", "log"))
        if not production_telemetry.record_report(
            category, action, entity_type, _telemetry_entity_id(fields), fields
        ):
            return
        context.log(json.dumps({"event": event, **fields}, separators=(",", ":"), sort_keys=True))
    except Exception:
        _fallback_delivery(context.error, "log")


def _error(context: Any, event: str, **fields: Any) -> None:
    try:
        # Erros nunca são descartados pela deduplicação; 429/RESOURCE_EXHAUSTED
        # preservam status, código e retry-after no diagnóstico.
        if event in ("rate_limit_exceeded", "resource_exhausted"):
            production_telemetry.record_rejection(
                str(fields.get("request_id") or _REQUEST_ID.get() or "unknown"),
                status_code=int(fields.get("status_code", 429)),
                error_code=str(fields.get("error_code", "RATE_LIMITED")),
                retry_after=fields.get("retry_after"),
                context=fields,
            )
        context.error(json.dumps({"event": event, **fields}, separators=(",", ":"), sort_keys=True))
    except Exception:
        _fallback_delivery(context.log, "error")


def _fallback_delivery(deliver: Any, sink: str) -> None:
    try:
        deliver(
            json.dumps(
                {"event": "observability_delivery_failed", "sink": sink},
                separators=(",", ":"),
                sort_keys=True,
            )
        )
    except Exception:
        return
