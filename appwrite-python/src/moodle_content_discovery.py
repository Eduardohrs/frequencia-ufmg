"""Discover Moodle resources and link them to local disciplines without persisting content."""

import re
from collections import defaultdict
from functools import partial
from typing import Any, Protocol, cast

from academic_sync_lineage import MOODLE_MATERIAL_CATALOG
from moodle_structured_dates import InvalidMoodleResponse, MoodleUnavailable
from moodle_token_store import (
    MoodleAuthorizationRequired,
    MoodleTokens,
    MoodleTokenStoreUnavailable,
    credential_lifetime_fields,
)
from sync_timing import Telemetry, _emit, timed_stage
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession


class _Sessions(Protocol):
    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...

    def delete(self, user_id: str) -> None: ...


class _Client(Protocol):
    def discover(
        self, token: str, *, term: str, course_codes: list[str]
    ) -> list[dict[str, object]]: ...

    def discover_with_activities(
        self, token: str, *, term: str, course_codes: list[str]
    ) -> list[dict[str, object]]: ...

    def discover_with_webservice_token(
        self, token: str, *, term: str, course_codes: list[str]
    ) -> list[dict[str, object]]: ...


class _Tokens(Protocol):
    def load(self, user_id: str, *, now: int) -> MoodleTokens | None: ...

    def delete(self, user_id: str) -> None: ...

    def delete_if_webservice_token_matches(self, user_id: str, rejected_token: str) -> bool: ...


class _Courses(Protocol):
    def list_courses(self) -> list[dict[str, Any]]: ...


class _Catalog(Protocol):
    def reconcile(self, courses: list[dict[str, object]]) -> dict[str, int]: ...


class MoodleContentDiscoveryService:
    def __init__(
        self,
        sessions: _Sessions,
        client: _Client,
        courses: _Courses,
        catalog: _Catalog,
        *,
        tokens: _Tokens | None = None,
        telemetry: Telemetry | None = None,
    ) -> None:
        self._sessions = sessions
        self._client = client
        self._courses = courses
        self._catalog = catalog
        self._tokens = tokens
        self._telemetry = telemetry

    def discover(self, user_id: str, *, now: int) -> dict[str, object]:
        local_courses = self._courses.list_courses()
        by_term: dict[str, list[dict[str, Any]]] = defaultdict(list)
        by_code: dict[str, dict[str, Any]] = {}
        for course in local_courses:
            course_id = course.get("id")
            code = course.get("code")
            term = course.get("term")
            if (
                not isinstance(course_id, str)
                or not course_id
                or not isinstance(code, str)
                or re.fullmatch(r"[A-Z0-9][A-Z0-9._-]{0,31}", code) is None
                or code in by_code
                or not isinstance(term, str)
                or re.fullmatch(r"20[2-9][0-9]-[12]", term) is None
            ):
                raise ValueError("invalid local course")
            by_code[code] = course
            by_term[term].append(course)
        if not by_term or len(by_term) > 2:
            raise ValueError("invalid local course terms")

        mobile_tokens: MoodleTokens | None = None
        if self._tokens is not None:
            try:
                mobile_tokens = self._tokens.load(user_id, now=now)
            except MoodleAuthorizationRequired:
                mobile_tokens = None
            except MoodleTokenStoreUnavailable:
                _emit(
                    self._telemetry,
                    "moodle_mobile_discovery_unavailable",
                    {"stage": "token_load", "reason": "token_store_unavailable"},
                )

        session: UFMGSession | None = None
        session_checked = False

        def load_session() -> UFMGSession:
            nonlocal session, session_checked
            if not session_checked:
                session = self._sessions.load(user_id, now=now)
                session_checked = True
            if session is None:
                raise UFMGReauthenticationRequired("UFMG reauthentication required")
            return session

        discovered: list[dict[str, object]] = []
        for term in sorted(by_term):
            codes = sorted(str(course["code"]) for course in by_term[term])
            discovered_for_term: list[dict[str, object]] | None = None
            if mobile_tokens is not None and mobile_tokens.term == term:
                token_discover = getattr(self._client, "discover_with_webservice_token", None)
                if callable(token_discover):
                    try:
                        discovered_for_term = timed_stage(
                            "moodle_mobile_content_discovery_term",
                            partial(
                                token_discover,
                                mobile_tokens.webservice_token,
                                term=term,
                                course_codes=codes,
                            ),
                            telemetry=self._telemetry,
                            fields={
                                "term": term,
                                "course_count": len(codes),
                                "auth_mode": "saved_moodle_webservice_token",
                                "consumer": "material_catalog_and_teaching_plan_selection",
                            },
                        )
                    except MoodleAuthorizationRequired:
                        cast(_Tokens, self._tokens).delete_if_webservice_token_matches(
                            user_id, mobile_tokens.webservice_token
                        )
                        _emit(
                            self._telemetry,
                            "moodle_mobile_discovery_unavailable",
                            {
                                "term": term,
                                "stage": "course_discovery",
                                "reason": "token_rejected",
                                **credential_lifetime_fields(mobile_tokens, now),
                            },
                        )
                        mobile_tokens = None
                    except (InvalidMoodleResponse, MoodleUnavailable) as error:
                        _emit(
                            self._telemetry,
                            "moodle_mobile_discovery_unavailable",
                            {
                                "term": term,
                                "stage": "course_discovery",
                                "reason": error.reason
                                if isinstance(error, InvalidMoodleResponse)
                                else "moodle_unavailable",
                            },
                        )
                    else:
                        _emit(
                            self._telemetry,
                            "moodle_mobile_discovery_succeeded",
                            {"term": term, "course_count": len(codes)},
                        )

            if discovered_for_term is None:
                discover_with_activities = getattr(self._client, "discover_with_activities", None)
                discover = (
                    discover_with_activities
                    if callable(discover_with_activities)
                    else self._client.discover
                )
                try:
                    active_session = load_session()
                    discovered_for_term = timed_stage(
                        "moodle_content_discovery_term",
                        partial(discover, active_session.token, term=term, course_codes=codes),
                        telemetry=self._telemetry,
                        fields={
                            "term": term,
                            "course_count": len(codes),
                            "auth_mode": "ufmg_sso_session",
                            "consumer": "material_catalog_and_teaching_plan_selection",
                        },
                    )
                except UFMGReauthenticationRequired:
                    self._sessions.delete(user_id)
                    raise

            for result in discovered_for_term:
                code = result.get("course_code")
                matched_course = by_code.get(code) if isinstance(code, str) else None
                if matched_course is None:
                    raise ValueError("unknown discovered course")
                discovered_entry: dict[str, object] = {
                    "course_id": matched_course["id"],
                    "course_code": code,
                    "term": matched_course["term"],
                    "moodle_course_id": result["moodle_course_id"],
                    "status": result["status"],
                    "candidates": result["candidates"],
                }
                activity_candidates = result.get("activity_candidates")
                if activity_candidates is not None:
                    if (
                        not isinstance(activity_candidates, list)
                        or len(activity_candidates) > 500
                        or any(not isinstance(item, dict) for item in activity_candidates)
                    ):
                        raise ValueError("invalid discovered activity candidates")
                    discovered_entry["activity_candidates"] = activity_candidates
                discovered.append(discovered_entry)

        courses = sorted(discovered, key=lambda item: str(item["course_code"]))
        counts = {status: 0 for status in ("found", "empty", "unmatched", "ambiguous")}
        candidate_total = 0
        metaturma_candidate_total = 0
        for course in courses:
            status = course["status"]
            candidates = course["candidates"]
            moodle_course_id = course["moodle_course_id"]
            has_moodle_course = (
                isinstance(moodle_course_id, str)
                and re.fullmatch(r"[1-9][0-9]{0,9}", moodle_course_id) is not None
                and int(moodle_course_id) <= 2_147_483_647
            )
            if (
                status not in counts
                or not isinstance(candidates, list)
                or (status in {"found", "empty"}) != has_moodle_course
                or (status in {"unmatched", "ambiguous"} and moodle_course_id is not None)
            ):
                raise ValueError("invalid discovery result")
            counts[str(status)] += 1
            candidate_total += len(candidates)
            metaturma_candidate_total += sum(
                isinstance(candidate, dict) and candidate.get("origin") == "metaturma"
                for candidate in candidates
            )
        if len(courses) != len(local_courses) or candidate_total > 500:
            raise ValueError("invalid discovery result")
        # Keep the activity index in memory for the snapshot consumer, but do
        # not pass it into the material-catalog persistence contract.  The
        # catalog intentionally stores only Moodle modules that are material
        # candidates; activity details are persisted separately as snapshots.
        catalog_courses = [
            {
                key: course[key]
                for key in (
                    "course_id",
                    "course_code",
                    "term",
                    "moodle_course_id",
                    "status",
                    "candidates",
                )
            }
            for course in courses
        ]
        catalog_result = timed_stage(
            "moodle_material_catalog_reconcile",
            lambda: self._catalog.reconcile(catalog_courses),
            telemetry=self._telemetry,
            fields={
                "course_count": len(courses),
                "candidate_count": candidate_total,
                "consumer": "material_catalog",
            },
        )
        _emit(
            self._telemetry,
            "academic_sync_lineage",
            {
                **MOODLE_MATERIAL_CATALOG,
                "source": "moodle_course_state",
                "dataset": "resource_candidates",
                "consumer": "material_catalog_and_teaching_plan_selection",
                "course_count": len(courses),
                "candidate_count": candidate_total,
                "metaturma_candidate_count": metaturma_candidate_total,
                **counts,
            },
        )
        return {
            "courses": courses,
            "course_total": len(courses),
            "candidate_total": candidate_total,
            "metaturma_candidate_total": metaturma_candidate_total,
            **counts,
            "catalog": catalog_result,
        }
