"""Read bounded, structured Moodle data through SSO or a saved Moodle token."""

import html
import json
import re
import unicodedata
from base64 import b64decode
from collections import defaultdict
from collections.abc import Iterable, Mapping
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import UTC, datetime
from functools import partial
from hashlib import md5, sha256
from html.parser import HTMLParser
from http.cookiejar import Cookie, CookieJar
from secrets import token_hex
from threading import Lock, current_thread, local
from time import perf_counter
from typing import Any, Final, Protocol, cast
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlencode, urljoin, urlsplit
from urllib.request import HTTPCookieProcessor, Request, build_opener

from diario_teaching_plan import TeachingPlanParseError, parse_teaching_plan_html
from moodle_activities import plain_activity_text
from moodle_token_store import MoodleAuthorizationRequired
from sync_timing import Telemetry, _emit, timed_stage
from ufmg_session_store import UFMGReauthenticationRequired

MAX_RESPONSE_BYTES = 1_048_576
CALENDAR_BATCH_MONTHS = 2
MAX_EVENTS = 500
MAX_MONTHS = 12
MAX_COURSES = 50
MAX_CANDIDATES = 500
MOBILE_COURSE_INDEX_PAGE_SIZE = 100
MOBILE_COURSE_INDEX_MAX_OFFSET = 10_000
MOBILE_COURSE_INDEX_MAX_PAGES = MOBILE_COURSE_INDEX_MAX_OFFSET // MOBILE_COURSE_INDEX_PAGE_SIZE + 1
MAX_DIARIO_BYTES = 20 * 1_048_576
MOODLE_ORIGIN = "https://virtual.ufmg.br"
# Per-sync in-memory memo bounds.  One client instance serves one authenticated
# sync request, and every key includes the session-token digest and term, so a
# cached entry can never leak across users, sessions or terms.
MAX_DISCOVERY_CACHE_ENTRIES = 4_096
_SESSKEY = re.compile(rb'"sesskey"\s*:\s*"([A-Za-z0-9_-]{8,128})"')
_MOBILE_TOKEN = re.compile(r"[A-Za-z0-9]{16,256}")
_REDIRECT_CODES = {301, 302, 303, 307, 308}


class InvalidMoodleResponse(Exception):
    """Moodle or the identity provider returned an unsafe/unexpected shape."""

    def __init__(
        self, reason: str = "unknown", *, details: dict[str, object] | None = None
    ) -> None:
        self.reason = reason if re.fullmatch(r"[a-z_]{1,64}", reason) else "unknown"
        self.details = details or {}
        super().__init__("invalid Moodle response")


class MoodleUnavailable(Exception):
    """The structured Moodle source could not be reached."""

    def __init__(
        self,
        message: str = "Moodle is unavailable",
        *,
        upstream_status: int | None = None,
        timed_out: bool = False,
    ) -> None:
        self.upstream_status = upstream_status
        self.timed_out = timed_out
        super().__init__(message)


@dataclass(frozen=True)
class MoodleMobileAuthorization:
    """Sensitive mobile credentials plus their non-secret capability summary."""

    webservice_token: str
    private_token: str | None
    direct_download_supported: bool
    download_files: bool
    private_file_access: bool

    def safe_capabilities(self) -> dict[str, bool]:
        return {
            "direct_download_supported": self.direct_download_supported,
            "download_files": self.download_files,
            "private_file_access": self.private_file_access,
            "webservice_token_issued": True,
        }


@dataclass(frozen=True)
class DiarioPlanProbe:
    """Non-sensitive facts proving that a Moodle plan resolves to a UFMG PDF."""

    delivery: str
    content_length: int
    format: str = "pdf"

    def safe_result(self) -> dict[str, object]:
        return {
            "available": True,
            "delivery": self.delivery,
            "format": self.format,
            "content_length": self.content_length,
        }


class _Response(Protocol):
    headers: Any

    def read(self, limit: int) -> bytes: ...

    def geturl(self) -> str: ...

    def __enter__(self) -> "_Response": ...

    def __exit__(self, *args: object) -> None: ...


class _Opener(Protocol):
    def open(self, request: Request, *, timeout: float) -> _Response: ...


class MoodleStructuredDatesClient:
    """Complete SAML without exposing cookies and read Moodle's calendar API."""

    # Moodle's authenticated ``core_course_get_contents`` export is the
    # authoritative course-wide activity payload we can read in one request.
    # It includes the activity description, dates and module files.  It does
    # not include the current student's submission state; that field is read
    # through ``mod_assign_get_submission_status``.  Activity snapshots use
    # structured web services only and never crawl activity HTML pages.
    bulk_activity_details_complete = True

    def __init__(
        self,
        *,
        opener: _Opener | None = None,
        timeout_seconds: float = 12,
        telemetry: Telemetry | None = None,
        calendar_workers: int = 1,
    ) -> None:
        if timeout_seconds <= 0 or timeout_seconds > 30:
            raise ValueError("invalid Moodle timeout")
        if not 1 <= calendar_workers <= 4:
            raise ValueError("invalid calendar concurrency")
        self._timeout = timeout_seconds
        self._telemetry = telemetry
        self._calendar_workers = calendar_workers
        self._jar: CookieJar | None
        if opener is None:
            jar = CookieJar()
            jar.set_cookie(_ltpa_cookie_placeholder())
            self._jar = jar
            self._opener: _Opener = build_opener(HTTPCookieProcessor(jar))
        else:
            self._jar = None
            self._opener = opener
        self._connection_token_digest: bytes | None = None
        self._connections: dict[str, tuple[str, str, str]] = {}
        self._connection_count = 0
        self._connection_lock = Lock()
        # UFMG's Jasper servlet selects reports through SSO session state.
        # Keep the launch/request/retrieve sequence atomic across plan workers.
        self._diario_report_lock = Lock()
        self._request_sequence = 0
        self._request_lock = Lock()
        self._request_context = local()
        # Per-sync memo tables keyed by (token digest, term[, course id]).  They
        # let the material catalog and the activity index share one enrolled
        # course list and one course-state batch inside a single sync run.
        self._discovery_lock = Lock()
        self._enrolled_cache: dict[tuple[bytes, str], list[dict[str, object]]] = {}
        self._state_cache: dict[tuple[bytes, str, int], dict[str, list[dict[str, object]]]] = {}
        self._diario_url_lock = Lock()
        self._diario_url_cache: dict[tuple[bytes, str], dict[int, str]] = {}

    @property
    def connection_count(self) -> int:
        """Return the number of successful SAML exchanges made by this client."""

        return self._connection_count

    def fetch(
        self,
        token: str,
        *,
        term: str,
        months: list[tuple[int, int]],
    ) -> list[dict[str, str]]:
        _validate_inputs(token, months)
        root, ajax_path, sesskey = self._connect(token, term)
        # One ajax call per small batch keeps each response below
        # MAX_RESPONSE_BYTES instead of failing the whole term at once.
        events: dict[str, dict[str, str]] = {}
        chunks = [
            months[start : start + CALENDAR_BATCH_MONTHS]
            for start in range(0, len(months), CALENDAR_BATCH_MONTHS)
        ]

        def fetch_chunk(chunk: list[tuple[int, int]]) -> list[dict[str, str]]:
            calls = [
                {
                    "index": index,
                    "methodname": "core_calendar_get_calendar_monthly_view",
                    "args": {
                        "year": year,
                        "month": month,
                        "courseid": 1,
                        "categoryid": 0,
                        "includenavigation": False,
                        "mini": False,
                        "day": 1,
                    },
                }
                for index, (year, month) in enumerate(chunk)
            ]
            payload = self._ajax(root, ajax_path, sesskey, calls)
            return timed_stage(
                "moodle_calendar_batch_parse",
                partial(_parse_calendar, payload, len(calls)),
                telemetry=self._telemetry,
                fields={
                    "term": term,
                    "month_start": list(chunk[0]),
                    "month_count": len(chunk),
                    "response_bytes": len(payload),
                    "consumer": "academic_dates_and_agenda",
                },
            )

        if self._calendar_workers == 1 or len(chunks) <= 1:
            parsed_batches = [fetch_chunk(chunk) for chunk in chunks]
        else:
            worker_count = min(self._calendar_workers, len(chunks))
            with ThreadPoolExecutor(
                max_workers=worker_count, thread_name_prefix="moodle-calendar"
            ) as pool:
                futures = [pool.submit(fetch_chunk, chunk) for chunk in chunks]
                # Preserve deterministic conflict handling and event ordering
                # even though the HTTP batches complete independently.
                parsed_batches = [future.result() for future in futures]

        for parsed in parsed_batches:
            for event in parsed:
                previous = events.get(event["source_id"])
                if previous is not None and previous != event:
                    raise InvalidMoodleResponse("calendar_event_conflict")
                events[event["source_id"]] = event
        return sorted(events.values(), key=lambda item: (item["due_at"], item["source_id"]))

    def fetch_with_webservice_token(
        self,
        webservice_token: str,
        *,
        term: str,
        months: list[tuple[int, int]],
    ) -> list[dict[str, str]]:
        """Read the same calendar window through the saved Moodle token."""
        _validate_mobile_service_token(webservice_token)
        _validate_calendar_months(months)
        results: dict[str, dict[str, str]] = {}

        def fetch_month(year: int, month: int) -> list[dict[str, str]]:
            value, payload = self._webservice_json(
                webservice_token,
                term=term,
                function="core_calendar_get_calendar_monthly_view",
                args={
                    "year": year,
                    "month": month,
                    "courseid": 1,
                    "categoryid": 0,
                    "includenavigation": 0,
                    "mini": 0,
                    "day": 1,
                },
            )
            if not isinstance(value, dict):
                raise InvalidMoodleResponse("calendar_mobile_shape")
            wrapped = json.dumps([{"error": False, "data": value}], separators=(",", ":")).encode()
            return timed_stage(
                "moodle_mobile_calendar_parse",
                lambda: _parse_calendar(wrapped, 1),
                telemetry=self._telemetry,
                fields={
                    "term": term,
                    "month": [year, month],
                    "response_bytes": len(payload),
                    "consumer": "academic_dates_and_agenda",
                },
            )

        worker_count = min(self._calendar_workers, len(months))
        with ThreadPoolExecutor(
            max_workers=worker_count, thread_name_prefix="moodle-mobile-calendar"
        ) as pool:
            futures = [pool.submit(fetch_month, year, month) for year, month in months]
            for parsed in [future.result() for future in futures]:
                for event in parsed:
                    previous = results.get(event["source_id"])
                    if previous is not None and previous != event:
                        raise InvalidMoodleResponse("calendar_event_conflict")
                    results[event["source_id"]] = event
        _emit(
            self._telemetry,
            "moodle_mobile_calendar_completed",
            {
                "term": term,
                "month_count": len(months),
                "event_count": len(results),
                "consumer": "academic_dates_and_agenda",
            },
        )
        return sorted(results.values(), key=lambda item: (item["due_at"], item["source_id"]))

    def discover(
        self,
        token: str,
        *,
        term: str,
        course_codes: list[str],
        activities: bool = False,
        include_activities: bool = False,
    ) -> list[dict[str, object]]:
        """Discover bounded visible course resources without downloading content.

        ``include_activities`` lets the full academic sync reuse the activity
        index that was already parsed for the material catalog.  The default
        remains unchanged for callers that only need material candidates.
        """

        codes = _validate_course_codes(token, course_codes)
        root, ajax_path, sesskey = self._connect(token, term)
        digest = _token_digest(token)
        courses, enrolled_hit = self._enrolled_courses(
            digest, term, root, ajax_path, sesskey, requested=len(codes)
        )
        matched: list[tuple[str, dict[str, object], str]] = []
        results: dict[str, dict[str, object]] = {}
        for code in codes:
            matches = [course for course in courses if _course_matches(code, course)]
            canonical = [course for course in matches if not _is_metaturma(course)]
            if len(canonical) == 1:
                results[code] = {
                    "course_code": code,
                    "moodle_course_id": str(canonical[0]["id"]),
                    "status": "empty",
                    "candidates": [],
                    "activity_candidates": [],
                }
                matched.append((code, canonical[0], "canonical"))
                matched.extend(
                    (code, course, "metaturma") for course in matches if _is_metaturma(course)
                )
            else:
                results[code] = {
                    "course_code": code,
                    "moodle_course_id": None,
                    "status": "ambiguous" if matches else "unmatched",
                    "candidates": [],
                }

        if matched:
            course_ids = [int(str(course["id"])) for _, course, _ in matched]
            states, hits, misses = self._course_states(
                digest, term, root, ajax_path, sesskey, course_ids
            )
            _emit(
                self._telemetry,
                "moodle_discovery_cache",
                {
                    "term": term,
                    "consumer": "activity_index" if activities else "material_catalog",
                    "enrolled_hit": enrolled_hit,
                    "state_hits": hits,
                    "state_misses": misses,
                    "course_count": len(codes),
                },
            )
            total = 0
            activity_totals: dict[str, int] = defaultdict(int)
            grouped: dict[str, list[dict[str, object]]] = defaultdict(list)
            grouped_activities: dict[str, list[dict[str, object]]] = defaultdict(list)
            for (code, course, origin), state in zip(matched, states, strict=True):
                candidates = state["activities" if activities else "materials"]
                total += len(candidates)
                if total > MAX_CANDIDATES:
                    raise InvalidMoodleResponse("candidate_limit")
                grouped[code].extend(
                    candidate | {"origin": origin, "moodle_course_id": str(course["id"])}
                    for candidate in candidates
                )
                if include_activities and not activities:
                    activity_candidates = state["activities"]
                    activity_totals[code] += len(activity_candidates)
                    if activity_totals[code] > MAX_CANDIDATES:
                        raise InvalidMoodleResponse("activity_candidate_limit")
                    grouped_activities[code].extend(
                        candidate | {"origin": origin, "moodle_course_id": str(course["id"])}
                        for candidate in activity_candidates
                    )
            for code, candidates in grouped.items():
                result: dict[str, object] = {
                    "course_code": code,
                    "moodle_course_id": results[code]["moodle_course_id"],
                    "status": "found" if candidates else "empty",
                    "candidates": candidates,
                }
                if include_activities and not activities:
                    result["activity_candidates"] = grouped_activities.get(code, [])
                results[code] = result
        return [results[code] for code in codes]

    def discover_with_activities(
        self, token: str, *, term: str, course_codes: list[str]
    ) -> list[dict[str, object]]:
        """Discover material and activity indexes in the same state response."""

        return self.discover(
            token,
            term=term,
            course_codes=course_codes,
            include_activities=True,
        )

    def discover_with_webservice_token(
        self,
        webservice_token: str,
        *,
        term: str,
        course_codes: list[str],
    ) -> list[dict[str, object]]:
        """Discover the same material/activity indexes without a UFMG SSO session."""
        _validate_mobile_service_token(webservice_token)
        codes = _validate_course_codes(webservice_token, course_codes)
        courses_by_id: dict[int, dict[str, object]] = {}
        offset = 0
        page_count = 0
        response_bytes = 0
        while True:
            if page_count >= MOBILE_COURSE_INDEX_MAX_PAGES:
                raise InvalidMoodleResponse("mobile_course_index_page_limit")
            enrolled, payload = self._webservice_json(
                webservice_token,
                term=term,
                function="core_course_get_enrolled_courses_by_timeline_classification",
                args={
                    "classification": "all",
                    "limit": MOBILE_COURSE_INDEX_PAGE_SIZE,
                    "offset": offset,
                    "sort": "fullname ASC",
                },
            )
            page_courses, next_offset = _parse_webservice_course_index(
                enrolled,
                offset=offset,
                limit=MOBILE_COURSE_INDEX_PAGE_SIZE,
            )
            page_count += 1
            response_bytes += len(payload)
            for course in page_courses:
                course_id = cast(int, course["id"])
                previous = courses_by_id.get(course_id)
                if previous is not None and previous != course:
                    raise InvalidMoodleResponse("mobile_course_index_conflict")
                courses_by_id[course_id] = course
            # Moodle's nextoffset is offset + processed courses, even on its
            # final nonempty page. A short page proves Moodle exhausted the
            # course list; a full page must advance and is fetched again.
            if len(page_courses) < MOBILE_COURSE_INDEX_PAGE_SIZE:
                break
            offset = next_offset
        courses = [courses_by_id[course_id] for course_id in sorted(courses_by_id)]
        _emit(
            self._telemetry,
            "moodle_mobile_course_index",
            {
                "term": term,
                "response_bytes": response_bytes,
                "page_count": page_count,
                "enrolled_count": len(courses),
                "requested_course_count": len(codes),
                "consumer": "course_linking_and_material_catalog",
            },
        )
        matched: list[tuple[str, dict[str, object], str]] = []
        results: dict[str, dict[str, object]] = {}
        for code in codes:
            matches = [course for course in courses if _course_matches(code, course)]
            canonical = [course for course in matches if not _is_metaturma(course)]
            if len(canonical) == 1:
                results[code] = {
                    "course_code": code,
                    "moodle_course_id": str(canonical[0]["id"]),
                    "status": "empty",
                    "candidates": [],
                }
                matched.append((code, canonical[0], "canonical"))
                matched.extend(
                    (code, course, "metaturma") for course in matches if _is_metaturma(course)
                )
            else:
                results[code] = {
                    "course_code": code,
                    "moodle_course_id": None,
                    "status": "ambiguous" if matches else "unmatched",
                    "candidates": [],
                }

        unique_courses = {int(str(course["id"])): course for _, course, _ in matched}
        states: dict[int, dict[str, list[dict[str, object]]]] = {}

        def fetch_state(course_id: int) -> tuple[int, dict[str, list[dict[str, object]]], int]:
            value, body = self._webservice_json(
                webservice_token,
                term=term,
                function="core_course_get_contents",
                args={"courseid": course_id},
            )
            if not isinstance(value, list):
                raise InvalidMoodleResponse("course_contents_shape")
            state = timed_stage(
                "moodle_mobile_course_contents_parse",
                lambda: _parse_course_contents_candidates(value, root=_moodle_root(term)),
                telemetry=self._telemetry,
                fields={
                    "term": term,
                    "moodle_course_id": course_id,
                    "response_bytes": len(body),
                    "consumer": "material_catalog_and_activity_index",
                },
            )
            return course_id, state, len(body)

        response_bytes = 0
        if unique_courses:
            worker_count = min(6, len(unique_courses))
            with ThreadPoolExecutor(
                max_workers=worker_count, thread_name_prefix="moodle-mobile-contents"
            ) as pool:
                futures = [
                    pool.submit(fetch_state, course_id) for course_id in sorted(unique_courses)
                ]
                for course_id, state, size in [future.result() for future in futures]:
                    states[course_id] = state
                    response_bytes += size

        candidate_total = 0
        for code, course, origin in matched:
            results[code].setdefault("activity_candidates", [])
            state = states[int(str(course["id"]))]
            for view in ("materials", "activities"):
                for candidate in state[view]:
                    entry = candidate | {"origin": origin, "moodle_course_id": str(course["id"])}
                    target = "candidates" if view == "materials" else "activity_candidates"
                    existing = cast(list[dict[str, object]], results[code].setdefault(target, []))
                    existing.append(entry)
                    if view == "materials":
                        candidate_total += 1
                        if candidate_total > MAX_CANDIDATES:
                            raise InvalidMoodleResponse("candidate_limit")
            results[code]["status"] = "found" if results[code]["candidates"] else "empty"

        _emit(
            self._telemetry,
            "moodle_mobile_course_contents_completed",
            {
                "term": term,
                "course_count": len(unique_courses),
                "response_bytes": response_bytes,
                "material_candidate_count": candidate_total,
                "activity_candidate_count": sum(
                    len(cast(list[object], value.get("activity_candidates", [])))
                    for value in results.values()
                ),
                "consumer": "material_catalog_and_activity_index",
            },
        )
        return [results[code] for code in codes]

    def _webservice_json(
        self,
        webservice_token: str,
        *,
        term: str,
        function: str,
        args: dict[str, object],
    ) -> tuple[object, bytes]:
        _validate_mobile_service_token(webservice_token)
        path = f"{_moodle_root(term)}/webservice/rest/server.php"
        parameters: dict[str, object] = {
            "moodlewsrestformat": "json",
            "wsfunction": function,
            "wstoken": webservice_token,
        }
        parameters.update(args)
        payload, final_url, content_type = self._open(
            Request(
                f"{MOODLE_ORIGIN}{path}",
                data=urlencode(parameters, doseq=True).encode(),
                headers={
                    "Content-Type": "application/x-www-form-urlencoded",
                    "Accept": "application/json",
                },
                method="POST",
            )
        )
        _require_json_endpoint(final_url, content_type, path)
        try:
            value = json.loads(payload)
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise InvalidMoodleResponse("moodle_webservice_json") from None
        if isinstance(value, dict) and "exception" in value:
            errorcode = value.get("errorcode")
            if isinstance(errorcode, str) and errorcode in {"invalidtoken", "invalidtoken2"}:
                raise MoodleAuthorizationRequired("Moodle authorization required")
            reason = errorcode if isinstance(errorcode, str) else "moodle_webservice_error"
            raise InvalidMoodleResponse(reason)
        return value, payload

    def _enrolled_courses(
        self,
        digest: bytes,
        term: str,
        root: str,
        ajax_path: str,
        sesskey: str,
        *,
        requested: int,
    ) -> tuple[list[dict[str, object]], bool]:
        """Return the term's enrolled course list, memoized for this sync run."""
        key = (digest, term)
        with self._discovery_lock:
            cached = self._enrolled_cache.get(key)
        if cached is not None:
            return cached, True
        course_call = [
            {
                "index": 0,
                "methodname": "core_course_get_enrolled_courses_by_timeline_classification",
                "args": {
                    "classification": "all",
                    "limit": 100,
                    "offset": 0,
                    "sort": "fullname ASC",
                },
            }
        ]
        course_payload = self._ajax(root, ajax_path, sesskey, course_call)
        courses = timed_stage(
            "moodle_course_list_parse",
            lambda: _parse_course_list(course_payload),
            telemetry=self._telemetry,
            fields={
                "term": term,
                "course_count": requested,
                "response_bytes": len(course_payload),
                "consumer": "course_linking_and_material_catalog",
            },
        )
        with self._discovery_lock:
            if len(self._enrolled_cache) < MAX_DISCOVERY_CACHE_ENTRIES:
                self._enrolled_cache[key] = courses
        return courses, False

    def _course_states(
        self,
        digest: bytes,
        term: str,
        root: str,
        ajax_path: str,
        sesskey: str,
        course_ids: list[int],
    ) -> tuple[list[dict[str, list[dict[str, object]]]], int, int]:
        """Return per-course states (both material and activity views).

        Only uncached course ids are requested, in one batched AJAX call, so
        the material catalog and the activity index share a single
        ``core_courseformat_get_state`` batch per Moodle course per sync run.
        """
        states: list[dict[str, list[dict[str, object]]] | None] = [None] * len(course_ids)
        hits = 0
        missing: list[tuple[int, int]] = []
        with self._discovery_lock:
            for position, course_id in enumerate(course_ids):
                cached = self._state_cache.get((digest, term, course_id))
                if cached is not None:
                    states[position] = cached
                    hits += 1
                else:
                    missing.append((position, course_id))
        if missing:
            state_calls = [
                {
                    "index": index,
                    "methodname": "core_courseformat_get_state",
                    "args": {"courseid": course_id},
                }
                for index, (_, course_id) in enumerate(missing)
            ]
            state_payload = self._ajax(root, ajax_path, sesskey, state_calls)
            parsed = timed_stage(
                "moodle_course_state_parse",
                lambda: _parse_course_states_full(state_payload, root, len(missing)),
                telemetry=self._telemetry,
                fields={
                    "term": term,
                    "course_count": len(missing),
                    "response_bytes": len(state_payload),
                    "include_activities": True,
                    "consumer": "material_catalog_and_activity_index",
                    "cache_hits": hits,
                },
            )
            with self._discovery_lock:
                for (position, course_id), state in zip(missing, parsed, strict=True):
                    states[position] = state
                    if len(self._state_cache) < MAX_DISCOVERY_CACHE_ENTRIES:
                        self._state_cache[(digest, term, course_id)] = state
        return cast(list[dict[str, list[dict[str, object]]]], states), hits, len(missing)

    def _clear_discovery_caches(self) -> None:
        """Drop per-sync memos when the session token changes."""
        with self._discovery_lock:
            self._enrolled_cache.clear()
            self._state_cache.clear()

    def list_activities(
        self, token: str, *, term: str, course_id: int, course_code: str | None = None
    ) -> list[dict[str, object]]:
        if type(course_id) is not int or not 1 <= course_id <= 2_147_483_647:
            raise InvalidMoodleResponse("activity_course_id")
        if course_code is not None:
            discovered = self.discover(
                token, term=term, course_codes=[course_code], activities=True
            )[0]
            if discovered["status"] not in {"found", "empty"}:
                raise InvalidMoodleResponse("course_activity_link_" + str(discovered["status"]))
            candidates = discovered["candidates"]
            if not isinstance(candidates, list):
                raise InvalidMoodleResponse("course_activity_index_shape")
            return candidates
        root, ajax_path, sesskey = self._connect(token, term)
        digest = _token_digest(token)
        states, hits, misses = self._course_states(
            digest, term, root, ajax_path, sesskey, [course_id]
        )
        _emit(
            self._telemetry,
            "moodle_discovery_cache",
            {
                "term": term,
                "consumer": "activity_snapshot_index",
                "enrolled_hit": False,
                "state_hits": hits,
                "state_misses": misses,
                "course_count": 1,
            },
        )
        return states[0]["activities"]

    def activity_updates_since(
        self,
        token: str,
        *,
        term: str,
        course_id: int,
        since: int,
    ) -> set[int]:
        """Return course-module ids changed in Moodle since the last snapshot.

        Moodle exposes this through the same authenticated AJAX service used for
        the course index.  It is deliberately a change detector: it does not
        return activity bodies, so callers still choose one bulk read only when
        a module actually changed.
        """

        if type(course_id) is not int or not 1 <= course_id <= 2_147_483_647:
            raise InvalidMoodleResponse("activity_updates_course_id")
        if type(since) is not int or since < 0:
            raise InvalidMoodleResponse("activity_updates_since")
        root, ajax_path, sesskey = self._connect(token, term)
        calls = [
            {
                "index": 0,
                "methodname": "core_course_get_updates_since",
                "args": {"courseid": course_id, "since": since, "filter": []},
            }
        ]
        payload = self._ajax(root, ajax_path, sesskey, calls)
        return timed_stage(
            "moodle_activity_updates_parse",
            lambda: _parse_activity_updates(payload),
            telemetry=self._telemetry,
            fields={
                "term": term,
                "moodle_course_id": course_id,
                "response_bytes": len(payload),
                "consumer": "activity_snapshot_change_detection",
            },
        )

    def activity_updates_since_with_webservice_token(
        self,
        *,
        webservice_token: str,
        term: str,
        course_id: int,
        since: int,
    ) -> set[int]:
        """Same change detector through the mobile web service, without the LTPA.

        Live UFMG evidence (2026-12-01): ``core_course_get_updates_since`` is
        allowed for the ``moodle_mobile_app`` token and returns the same
        ``instances`` list the AJAX service returns, so syncs no longer need a
        Shibboleth/SAML Moodle web session for change detection.
        """

        if type(course_id) is not int or not 1 <= course_id <= 2_147_483_647:
            raise InvalidMoodleResponse("activity_updates_course_id")
        if type(since) is not int or since < 0:
            raise InvalidMoodleResponse("activity_updates_since")
        value, payload = self._webservice_json(
            webservice_token,
            term=term,
            function="core_course_get_updates_since",
            args={"courseid": course_id, "since": since},
        )
        return timed_stage(
            "moodle_activity_updates_parse",
            lambda: _parse_activity_update_data(value),
            telemetry=self._telemetry,
            fields={
                "term": term,
                "moodle_course_id": course_id,
                "response_bytes": len(payload),
                "consumer": "activity_snapshot_change_detection",
                "credential": "moodle_webservice_token",
            },
        )

    def fetch_course_activity_bulk(
        self,
        *,
        webservice_token: str,
        private_token: str,
        term: str,
        course_id: int,
    ) -> dict[str, dict[str, object]]:
        """Read all visible assignment/quiz details in one Moodle request.

        ``core_course_get_contents`` returns visible modules, descriptions,
        activity dates and module files. The normalized result is reused by
        the app's activity snapshot without fetching individual activity pages.
        """

        _validate_mobile_tokens(webservice_token, private_token, course_id)
        root = _moodle_root(term)
        path = f"{root}/webservice/rest/server.php"
        payload, final_url, content_type = self._open(
            Request(
                f"{MOODLE_ORIGIN}{path}",
                data=urlencode(
                    {
                        "moodlewsrestformat": "json",
                        "moodlewssettingfileurl": "1",
                        "moodlewssettingfilter": "1",
                        "wsfunction": "core_course_get_contents",
                        "wstoken": webservice_token,
                        "courseid": str(course_id),
                    }
                ).encode(),
                headers={
                    "Content-Type": "application/x-www-form-urlencoded",
                    "Accept": "application/json",
                },
                method="POST",
            )
        )
        _require_json_endpoint(final_url, content_type, path)
        return timed_stage(
            "moodle_activity_bulk_parse",
            lambda: _parse_course_activity_contents(payload, root=root),
            telemetry=self._telemetry,
            fields={
                "term": term,
                "moodle_course_id": course_id,
                "response_bytes": len(payload),
                "consumer": "activity_snapshot_details",
            },
        )

    def probe_mobile_read_functions(
        self,
        *,
        webservice_token: str,
        term: str,
        now: int,
    ) -> dict[str, object]:
        """Check which read APIs the saved Moodle mobile service actually allows.

        The probe deliberately returns counts and stable error codes only. It
        never returns course names, event titles, user details, or credentials.
        """

        _validate_token(webservice_token)
        root = _moodle_root(term)
        path = f"{root}/webservice/rest/server.php"

        def call(function: str, args: dict[str, object]) -> tuple[object | None, dict[str, object]]:
            started = perf_counter()
            form: dict[str, object] = {
                "moodlewsrestformat": "json",
                "wsfunction": function,
                "wstoken": webservice_token,
            }
            form.update(args)
            try:
                body, final_url, content_type = self._open(
                    Request(
                        f"{MOODLE_ORIGIN}{path}",
                        data=urlencode(form, doseq=True).encode(),
                        headers={
                            "Content-Type": "application/x-www-form-urlencoded",
                            "Accept": "application/json",
                        },
                        method="POST",
                    )
                )
                _require_json_endpoint(final_url, content_type, path)
            except MoodleUnavailable as error:
                return None, {
                    "function": function,
                    "ok": False,
                    "reason": "timeout" if error.timed_out else "upstream_unavailable",
                    "upstream_status": error.upstream_status,
                    "duration_ms": round((perf_counter() - started) * 1000),
                }
            except MoodleAuthorizationRequired:
                return None, {
                    "function": function,
                    "ok": False,
                    "reason": "invalidtoken",
                    "duration_ms": round((perf_counter() - started) * 1000),
                }
            except InvalidMoodleResponse as error:
                return None, {
                    "function": function,
                    "ok": False,
                    "reason": error.reason,
                    "duration_ms": round((perf_counter() - started) * 1000),
                }
            duration_ms = round((perf_counter() - started) * 1000)
            try:
                value = json.loads(body)
            except (UnicodeDecodeError, json.JSONDecodeError):
                return None, {
                    "function": function,
                    "ok": False,
                    "reason": "invalid_json",
                    "duration_ms": duration_ms,
                    "response_bytes": len(body),
                }
            if isinstance(value, dict) and "exception" in value:
                errorcode = value.get("errorcode")
                return None, {
                    "function": function,
                    "ok": False,
                    "reason": errorcode if isinstance(errorcode, str) else "moodle_exception",
                    "duration_ms": duration_ms,
                    "response_bytes": len(body),
                }
            return value, {
                "function": function,
                "ok": True,
                "duration_ms": duration_ms,
                "response_bytes": len(body),
            }

        site_info, site_result = call("core_webservice_get_site_info", {})
        results: dict[str, object] = {"site_info": site_result}
        if not isinstance(site_info, dict) or not site_result["ok"]:
            return results
        user_id = site_info.get("userid")
        if type(user_id) is not int or user_id < 1:
            results["site_info"] = {**site_result, "ok": False, "reason": "missing_user_id"}
            return results

        courses, courses_result = call(
            "core_enrol_get_users_courses",
            {"userid": user_id, "returnusercount": 0},
        )
        if isinstance(courses, list):
            courses_result["course_count"] = len(courses)
        results["enrolled_courses"] = courses_result

        sync_course_response, sync_courses_result = call(
            "core_course_get_enrolled_courses_by_timeline_classification",
            {
                "classification": "all",
                "limit": 100,
                "offset": 0,
                "sort": "fullname ASC",
            },
        )
        sync_courses = (
            sync_course_response.get("courses") if isinstance(sync_course_response, dict) else None
        )
        if isinstance(sync_courses, list):
            sync_courses_result["course_count"] = len(sync_courses)
        elif sync_courses_result["ok"]:
            sync_courses_result["ok"] = False
            sync_courses_result["reason"] = "unexpected_response_shape"
        results["sync_course_list"] = sync_courses_result

        candidate_courses = sync_courses if isinstance(sync_courses, list) else courses

        sample_course_id = (
            next(
                (
                    course.get("id")
                    for course in candidate_courses or []
                    if isinstance(course, dict)
                    and type(course.get("id")) is int
                    and course["id"] > 1
                ),
                None,
            )
            if isinstance(candidate_courses, list)
            else None
        )
        if sample_course_id is not None:
            course_state, course_state_result = call(
                "core_courseformat_get_state",
                {"courseid": sample_course_id},
            )
            if isinstance(course_state, dict):
                state_sections = course_state.get("sections")
                if isinstance(state_sections, list):
                    course_state_result["section_count"] = len(state_sections)
            results["course_state"] = course_state_result

            contents, contents_result = call(
                "core_course_get_contents",
                {"courseid": sample_course_id},
            )
            if isinstance(contents, list):
                contents_result["section_count"] = len(contents)
                contents_result["module_count"] = sum(
                    len(section["modules"])
                    for section in contents
                    if isinstance(section, dict) and isinstance(section.get("modules"), list)
                )
            results["course_contents"] = contents_result

            updates, updates_result = call(
                "core_course_get_updates_since",
                {"courseid": sample_course_id, "since": 0},
            )
            if isinstance(updates, dict):
                instances = updates.get("instances")
                updates_result["changed_module_count"] = (
                    len(
                        {
                            item.get("id")
                            for item in instances
                            if isinstance(item, dict)
                            and type(item.get("id")) is int
                            and item["id"] > 0
                            and isinstance(item.get("updates"), list)
                            and item["updates"]
                        }
                    )
                    if isinstance(instances, list)
                    else 0
                )
            results["course_updates"] = updates_result

            course_ids = {"courseids[0]": sample_course_id}
            urls, urls_result = call("mod_url_get_urls_by_courses", course_ids)
            if isinstance(urls, dict) and isinstance(urls.get("urls"), list):
                urls_result["url_count"] = len(urls["urls"])
            results["url_activities"] = urls_result

            assignments, assignments_result = call("mod_assign_get_assignments", course_ids)
            assignment_courses = (
                assignments.get("courses") if isinstance(assignments, dict) else None
            )
            assignment_items = (
                [
                    assignment
                    for course in assignment_courses
                    if isinstance(course, dict) and isinstance(course.get("assignments"), list)
                    for assignment in course["assignments"]
                    if isinstance(assignment, dict)
                ]
                if isinstance(assignment_courses, list)
                else []
            )
            assignments_result["assignment_count"] = len(assignment_items)
            results["assignments"] = assignments_result

            assignment_id = next(
                (
                    assignment.get("id")
                    for assignment in assignment_items
                    if type(assignment.get("id")) is int and assignment["id"] > 0
                ),
                None,
            )
            if assignment_id is not None:
                _, submission_result = call(
                    "mod_assign_get_submission_status",
                    {"assignid": assignment_id},
                )
                results["assignment_submission"] = submission_result
            else:
                results["assignment_submission"] = {
                    "function": "mod_assign_get_submission_status",
                    "ok": False,
                    "reason": "no_assignment_in_sample_course",
                }

            quizzes, quizzes_result = call("mod_quiz_get_quizzes_by_courses", course_ids)
            if isinstance(quizzes, dict) and isinstance(quizzes.get("quizzes"), list):
                quizzes_result["quiz_count"] = len(quizzes["quizzes"])
            results["quizzes"] = quizzes_result
        else:
            results["course_state"] = {
                "function": "core_courseformat_get_state",
                "ok": False,
                "reason": "no_enrolled_course_to_probe",
            }
            results["course_contents"] = {
                "function": "core_course_get_contents",
                "ok": False,
                "reason": "no_enrolled_course_to_probe",
            }
            results["course_updates"] = {
                "function": "core_course_get_updates_since",
                "ok": False,
                "reason": "no_enrolled_course_to_probe",
            }
            results["url_activities"] = {
                "function": "mod_url_get_urls_by_courses",
                "ok": False,
                "reason": "no_enrolled_course_to_probe",
            }
            results["assignments"] = {
                "function": "mod_assign_get_assignments",
                "ok": False,
                "reason": "no_enrolled_course_to_probe",
            }
            results["assignment_submission"] = {
                "function": "mod_assign_get_submission_status",
                "ok": False,
                "reason": "no_enrolled_course_to_probe",
            }
            results["quizzes"] = {
                "function": "mod_quiz_get_quizzes_by_courses",
                "ok": False,
                "reason": "no_enrolled_course_to_probe",
            }

        events, events_result = call(
            "core_calendar_get_calendar_action_events_by_timesort",
            {
                "timesortfrom": now - 30 * 24 * 60 * 60,
                "timesortto": now + 90 * 24 * 60 * 60,
                "limitnum": 50,
                "limittononsuspendedevents": 1,
            },
        )
        if isinstance(events, dict) and isinstance(events.get("events"), list):
            events_result["event_count"] = len(events["events"])
        results["calendar_action_events"] = events_result

        events_for_user, events_for_user_result = call(
            "core_calendar_get_calendar_action_events_by_timesort",
            {
                "timesortfrom": now - 30 * 24 * 60 * 60,
                "timesortto": now + 90 * 24 * 60 * 60,
                "limitnum": 50,
                "limittononsuspendedevents": 1,
                "userid": user_id,
            },
        )
        if isinstance(events_for_user, dict) and isinstance(events_for_user.get("events"), list):
            events_for_user_result["event_count"] = len(events_for_user["events"])
        results["calendar_action_events_explicit_user"] = events_for_user_result

        current = datetime.fromtimestamp(now, UTC)
        _, monthly_result = call(
            "core_calendar_get_calendar_monthly_view",
            {
                "year": current.year,
                "month": current.month,
                "courseid": 1,
                "categoryid": 0,
                "includenavigation": 0,
                "mini": 0,
                "day": 1,
            },
        )
        results["calendar_monthly_view"] = monthly_result
        return results

    def fetch_diario_url_targets(self, *, webservice_token: str, term: str) -> dict[int, str]:
        """Get visible Diário report links in one Moodle request, memoized per sync."""

        _validate_mobile_service_token(webservice_token)
        key = (_token_digest(webservice_token), term)
        with self._diario_url_lock:
            cached = self._diario_url_cache.get(key)
            if cached is not None:
                _emit(
                    self._telemetry,
                    "moodle_diario_url_catalog_cache",
                    {"term": term, "outcome": "hit", "candidate_count": len(cached)},
                )
                return dict(cached)
            root = _moodle_root(term)
            path = f"{root}/webservice/rest/server.php"
            try:
                payload, final_url, content_type = self._open(
                    Request(
                        f"{MOODLE_ORIGIN}{path}",
                        data=urlencode(
                            {
                                "moodlewsrestformat": "json",
                                "wsfunction": "mod_url_get_urls_by_courses",
                                "wstoken": webservice_token,
                            }
                        ).encode(),
                        headers={
                            "Content-Type": "application/x-www-form-urlencoded",
                            "Accept": "application/json",
                        },
                        method="POST",
                    )
                )
                _require_json_endpoint(final_url, content_type, path)
                result, url_count, warning_count = timed_stage(
                    "moodle_diario_url_catalog_parse",
                    lambda: _parse_diario_url_targets(payload),
                    telemetry=self._telemetry,
                    fields={
                        "term": term,
                        "response_bytes": len(payload),
                        "consumer": "teaching_plan_import",
                    },
                )
                _emit(
                    self._telemetry,
                    "moodle_diario_url_catalog_completed",
                    {
                        "term": term,
                        "url_count": url_count,
                        "warning_count": warning_count,
                        "candidate_count": len(result),
                        "consumer": "teaching_plan_import",
                    },
                )
            except (InvalidMoodleResponse, MoodleUnavailable) as error:
                # The existing authenticated Moodle page flow remains a valid fallback.
                result = {}
                _emit(
                    self._telemetry,
                    "moodle_diario_url_catalog_unavailable",
                    {
                        "term": term,
                        "reason": error.reason
                        if isinstance(error, InvalidMoodleResponse)
                        else type(error).__name__,
                        "consumer": "teaching_plan_import_fallback",
                    },
                )
            self._diario_url_cache[key] = result
            return dict(result)

    def fetch_course_grades(self, *, webservice_token: str, term: str) -> dict[int, str | None]:
        """Read the student's per-course grade totals in one Moodle request.

        ``gradereport_overview_get_course_grades`` returns Moodle's formatted
        total for every enrolled course of this term.  The value is kept as
        Moodle displays it; an empty or ``-`` total means "not graded" and is
        returned as ``None`` (never as zero).
        """

        value, payload = self._webservice_json(
            webservice_token,
            term=term,
            function="gradereport_overview_get_course_grades",
            args={},
        )
        grades, warning_count = _parse_course_grades(value)
        _emit(
            self._telemetry,
            "moodle_course_grades_read",
            {
                "term": term,
                "response_bytes": len(payload),
                "course_count": len(grades),
                "graded_count": sum(grade is not None for grade in grades.values()),
                "warning_count": warning_count,
                "consumer": "course_grade_snapshot",
            },
        )
        return grades

    def fetch_user_grade_items(
        self, *, webservice_token: str, term: str, course_ids: list[int]
    ) -> dict[int, list[dict[str, object]] | None]:
        """Read visible per-item grades, one bounded request per Moodle course.

        ``gradereport_user_get_grade_items`` requires the student's own Moodle
        user id, read once from ``core_webservice_get_site_info``.  A failed or
        malformed course yields ``None`` so the caller keeps that course's
        previous snapshot; a rejected token still propagates for renewal.
        """

        if (
            len(course_ids) > MAX_COURSES
            or len(set(course_ids)) != len(course_ids)
            or any(
                type(value) is not int or not 1 <= value <= 2_147_483_647 for value in course_ids
            )
        ):
            raise ValueError("invalid Moodle grade course ids")
        if not course_ids:
            return {}
        site_info, _ = self._webservice_json(
            webservice_token, term=term, function="core_webservice_get_site_info", args={}
        )
        user_id = site_info.get("userid") if isinstance(site_info, dict) else None
        if type(user_id) is not int or not 1 <= user_id <= 2_147_483_647:
            raise InvalidMoodleResponse("site_info_userid")

        def fetch_one(course_id: int) -> tuple[int, list[dict[str, object]] | None, str, int]:
            try:
                value, payload = self._webservice_json(
                    webservice_token,
                    term=term,
                    function="gradereport_user_get_grade_items",
                    args={"courseid": course_id, "userid": user_id},
                )
                items = _parse_user_grade_items(value, course_id=course_id, user_id=user_id)
            except InvalidMoodleResponse as error:
                return course_id, None, error.reason, 0
            except MoodleUnavailable:
                return course_id, None, "moodle_unavailable", 0
            return course_id, items, "ok", len(payload)

        with ThreadPoolExecutor(
            max_workers=min(4, len(course_ids)), thread_name_prefix="moodle-grade-items"
        ) as pool:
            outcomes = list(pool.map(fetch_one, course_ids))
        _emit(
            self._telemetry,
            "moodle_grade_items_read",
            {
                "term": term,
                "course_count": len(course_ids),
                "failed_count": sum(items is None for _, items, _, _ in outcomes),
                "failure_reasons": sorted({reason for _, _, reason, _ in outcomes} - {"ok"}),
                "item_count": sum(len(items or []) for _, items, _, _ in outcomes),
                "response_bytes": sum(size for _, _, _, size in outcomes),
                "consumer": "course_grade_snapshot",
            },
        )
        return {course_id: items for course_id, items, _, _ in outcomes}

    def fetch_course_announcements(
        self, *, webservice_token: str, term: str, course_ids: list[int]
    ) -> dict[int, list[dict[str, object]] | None]:
        """Read each Moodle course's announcements (its ``news`` forum discussions).

        One ``mod_forum_get_forums_by_courses`` request lists the forums of
        every course; each ``news`` forum is then paged with
        ``mod_forum_get_forum_discussions`` (newest modified first, bounded per
        course, at most four courses at a time).  Only read functions are
        called: nothing is marked as read and no view is logged.  A course
        without a news forum yields ``[]``; a failed or malformed discussion
        read yields ``None`` so the caller keeps that course's previous
        snapshot; a rejected token still propagates for renewal.
        """

        if (
            len(course_ids) > MAX_COURSES
            or len(set(course_ids)) != len(course_ids)
            or any(
                type(value) is not int or not 1 <= value <= 2_147_483_647 for value in course_ids
            )
        ):
            raise ValueError("invalid Moodle announcement course ids")
        if not course_ids:
            return {}
        forum_value, forum_payload = self._webservice_json(
            webservice_token,
            term=term,
            function="mod_forum_get_forums_by_courses",
            args={f"courseids[{index}]": str(value) for index, value in enumerate(course_ids)},
        )
        forums, forum_count = _parse_news_forums(forum_value, course_ids=set(course_ids))
        root = f"{MOODLE_ORIGIN}{_moodle_root(term)}"

        def fetch_one(
            course_id: int,
        ) -> tuple[int, list[dict[str, object]] | None, str, int, int, bool]:
            found: dict[int, dict[str, object]] = {}
            size = 0
            requests = 0
            truncated = False
            try:
                for forum_id, cmid in forums.get(course_id, []):
                    for page in range(MAX_ANNOUNCEMENTS_PER_COURSE // ANNOUNCEMENT_PAGE_SIZE):
                        requests += 1
                        value, payload = self._webservice_json(
                            webservice_token,
                            term=term,
                            function="mod_forum_get_forum_discussions",
                            args={
                                "forumid": forum_id,
                                "sortorder": 1,
                                "page": page,
                                "perpage": ANNOUNCEMENT_PAGE_SIZE,
                            },
                        )
                        size += len(payload)
                        discussions = _parse_forum_discussions(
                            value, course_id=course_id, forum_id=forum_id, cmid=cmid, root=root
                        )
                        for discussion in discussions:
                            found.setdefault(cast(int, discussion["discussion_id"]), discussion)
                        if len(discussions) < ANNOUNCEMENT_PAGE_SIZE:
                            break
                    else:
                        # Every page was full: older announcements stay in Moodle.
                        truncated = True
            except InvalidMoodleResponse as error:
                return course_id, None, error.reason, size, requests, False
            except MoodleUnavailable:
                return course_id, None, "moodle_unavailable", size, requests, False
            ordered = sorted(found.values(), key=announcement_order)
            truncated = truncated or len(ordered) > MAX_ANNOUNCEMENTS_PER_COURSE
            return (
                course_id,
                ordered[:MAX_ANNOUNCEMENTS_PER_COURSE],
                "ok",
                size,
                requests,
                truncated,
            )

        with ThreadPoolExecutor(
            max_workers=min(4, len(course_ids)), thread_name_prefix="moodle-announcements"
        ) as pool:
            outcomes = list(pool.map(fetch_one, course_ids))
        _emit(
            self._telemetry,
            "moodle_course_announcements_read",
            {
                "term": term,
                "course_count": len(course_ids),
                "forum_count": forum_count,
                "news_forum_count": sum(len(value) for value in forums.values()),
                "request_count": 1 + sum(outcome[4] for outcome in outcomes),
                "failed_count": sum(outcome[1] is None for outcome in outcomes),
                "failure_reasons": sorted({outcome[2] for outcome in outcomes} - {"ok"}),
                "announcement_count": sum(len(outcome[1] or []) for outcome in outcomes),
                "truncated_course_count": sum(outcome[5] for outcome in outcomes),
                "response_bytes": len(forum_payload) + sum(outcome[3] for outcome in outcomes),
                "consumer": "course_notice_snapshot",
            },
        )
        return {outcome[0]: outcome[1] for outcome in outcomes}

    def fetch_message_conversations(
        self, *, webservice_token: str, term: str
    ) -> list[dict[str, object]]:
        """Read the student's Moodle direct-message conversations (read only).

        One ``core_webservice_get_site_info`` request gives the user's own
        Moodle id; ``core_message_get_conversations`` is then paged
        (``INBOX_PAGE_SIZE`` at a time, at most ``MAX_INBOX_CONVERSATIONS``).
        Only the latest message of each conversation is kept, as bounded
        plain text.  Self conversations, profile images, member ids and
        contact state are dropped.  Nothing is marked as read, sent, muted or
        deleted.  A failed or malformed read raises so the caller keeps the
        previous inbox; a rejected token still propagates for renewal.
        """

        started = perf_counter()
        site_info, site_payload = self._webservice_json(
            webservice_token, term=term, function="core_webservice_get_site_info", args={}
        )
        user_id = site_info.get("userid") if isinstance(site_info, dict) else None
        if not _moodle_int(user_id):
            raise InvalidMoodleResponse("site_info_userid")
        root = f"{MOODLE_ORIGIN}{_moodle_root(term)}"
        found: dict[int, dict[str, object]] = {}
        size = len(site_payload)
        requests = 1
        truncated = False
        for page in range(-(-MAX_INBOX_CONVERSATIONS // INBOX_PAGE_SIZE)):
            requests += 1
            value, payload = self._webservice_json(
                webservice_token,
                term=term,
                function="core_message_get_conversations",
                args={
                    "userid": user_id,
                    "limitfrom": page * INBOX_PAGE_SIZE,
                    "limitnum": INBOX_PAGE_SIZE,
                },
            )
            size += len(payload)
            raw, conversations = _parse_message_conversations(
                value, user_id=cast(int, user_id), root=root
            )
            for conversation in conversations:
                found.setdefault(cast(int, conversation["conversation_id"]), conversation)
            if raw < INBOX_PAGE_SIZE:
                break
        else:
            # Every page was full: older conversations stay in Moodle only.
            truncated = True
        ordered = sorted(found.values(), key=conversation_order)
        truncated = truncated or len(ordered) > MAX_INBOX_CONVERSATIONS
        kept = ordered[:MAX_INBOX_CONVERSATIONS]
        _emit(
            self._telemetry,
            "moodle_message_conversations_read",
            {
                "term": term,
                "request_count": requests,
                "conversation_count": len(kept),
                "group_conversation_count": sum(item["type"] == "group" for item in kept),
                "unread_total": sum(cast(int, item["unread_count"]) for item in kept),
                "truncated": truncated,
                "response_bytes": size,
                "duration_ms": round((perf_counter() - started) * 1000),
                "consumer": "moodle_inbox_snapshot",
            },
        )
        return kept

    def fetch_course_activity_module_bulk(
        self,
        *,
        webservice_token: str,
        private_token: str,
        term: str,
        course_id: int,
        kind: str,
    ) -> dict[str, dict[str, object]]:
        """Read one activity type through Moodle's official mobile bulk API.

        ``core_course_get_contents`` is a useful index, but UFMG's response
        omits the description/attachment fields for some modules.  Moodle's
        type-specific mobile functions expose those fields in one course
        response. If the endpoint is unavailable or malformed, the course
        snapshot fails and the previously stored snapshot is preserved.
        """

        _validate_mobile_tokens(webservice_token, private_token, course_id)
        response = self.fetch_activity_modules_bulk(
            webservice_token=webservice_token,
            private_token=private_token,
            term=term,
            course_ids=[course_id],
            kind=kind,
        )
        prefix = f"{course_id}:"
        return {
            key[len(prefix) :]: value for key, value in response.items() if key.startswith(prefix)
        }

    def fetch_activity_modules_bulk(
        self,
        *,
        webservice_token: str,
        private_token: str,
        term: str,
        course_ids: list[int],
        kind: str,
    ) -> dict[str, dict[str, object]]:
        """Fetch one module type for several courses and retain each owner id."""

        if not course_ids or len(course_ids) > 100:
            raise InvalidMoodleResponse("activity_module_course_ids")
        if any(type(value) is not int or not 1 <= value <= 2_147_483_647 for value in course_ids):
            raise InvalidMoodleResponse("activity_module_course_id")
        course_ids = sorted(set(course_ids))
        _validate_mobile_tokens(webservice_token, private_token, course_ids[0])
        if kind not in {"assign", "quiz"}:
            raise InvalidMoodleResponse("activity_module_kind")
        root = _moodle_root(term)
        path = f"{root}/webservice/rest/server.php"
        function = {
            "assign": "mod_assign_get_assignments",
            "quiz": "mod_quiz_get_quizzes_by_courses",
        }[kind]
        parameters: dict[str, str] = {
            "moodlewsrestformat": "json",
            "moodlewssettingfileurl": "1",
            "moodlewssettingfilter": "1",
            "wsfunction": function,
            "wstoken": webservice_token,
        }
        parameters.update(
            {f"courseids[{index}]": str(value) for index, value in enumerate(course_ids)}
        )
        payload, final_url, content_type = self._open(
            Request(
                f"{MOODLE_ORIGIN}{path}",
                data=urlencode(parameters).encode(),
                headers={
                    "Content-Type": "application/x-www-form-urlencoded",
                    "Accept": "application/json",
                },
                method="POST",
            )
        )
        _require_json_endpoint(final_url, content_type, path)
        activities = _parse_activity_module_bulk(
            payload, root=root, kind=kind, course_ids=set(course_ids)
        )
        warnings = _activity_module_warning_summary(payload)
        _emit(
            self._telemetry,
            "moodle_activity_module_response",
            {
                "term": term,
                "moodle_course_ids": course_ids,
                "course_count": len(course_ids),
                "kind": kind,
                "endpoint": function,
                "response_bytes": len(payload),
                "returned_count": len(activities),
                "warning_count": len(warnings),
                "warnings": warnings,
            },
        )
        return activities

    def fetch_assignment_submissions_bulk(
        self,
        *,
        webservice_token: str,
        term: str,
        assignment_ids: list[int],
    ) -> dict[str, object]:
        """Read current-student assignment states through Moodle's student API.

        ``mod_assign_get_submissions`` is a bulk endpoint, but it is a grader
        endpoint in Moodle and therefore returns a permission error for a
        normal student account.  ``mod_assign_get_submission_status`` is the
        official student-facing endpoint.  Moodle accepts one assignment id
        per call, so we issue those bounded calls concurrently and keep the
        result shape compatible with the former bulk helper. Failed individual
        calls are exposed in an internal metadata key and remain visible as
        unavailable submission state; no HTML request is attempted.
        """

        _validate_mobile_service_token(webservice_token)
        if not assignment_ids or len(assignment_ids) > 500:
            raise InvalidMoodleResponse("assignment_submission_ids")
        if any(
            type(value) is not int or not 1 <= value <= 2_147_483_647 for value in assignment_ids
        ):
            raise InvalidMoodleResponse("assignment_submission_id")
        root = _moodle_root(term)
        path = f"{root}/webservice/rest/server.php"
        unique_ids = sorted(set(assignment_ids))

        def fetch_one(assignment_id: int) -> tuple[str, dict[str, str | bool]]:
            parameters: dict[str, str] = {
                "moodlewsrestformat": "json",
                "moodlewssettingfileurl": "1",
                "moodlewssettingfilter": "1",
                "wsfunction": "mod_assign_get_submission_status",
                "wstoken": webservice_token,
                "assignid": str(assignment_id),
            }
            payload, final_url, content_type = self._open(
                Request(
                    f"{MOODLE_ORIGIN}{path}",
                    data=urlencode(parameters).encode(),
                    headers={
                        "Content-Type": "application/x-www-form-urlencoded",
                        "Accept": "application/json",
                    },
                    method="POST",
                )
            )
            _require_json_endpoint(final_url, content_type, path)
            detail = timed_stage(
                "moodle_assignment_submission_status_parse",
                lambda: _parse_assignment_submission_status(payload),
                telemetry=self._telemetry,
                fields={
                    "term": term,
                    "assignment_id": assignment_id,
                    "response_bytes": len(payload),
                    "consumer": "activity_snapshot_submission_state",
                },
            )
            return str(assignment_id), detail

        statuses: dict[str, object] = {}
        failed_ids: list[int] = []
        worker_count = min(8, len(unique_ids))
        with ThreadPoolExecutor(
            max_workers=worker_count, thread_name_prefix="moodle-submission-status"
        ) as pool:
            futures = [pool.submit(fetch_one, assignment_id) for assignment_id in unique_ids]
            for assignment_id, future in zip(unique_ids, futures, strict=True):
                try:
                    key, detail = future.result()
                except MoodleAuthorizationRequired:
                    # A confirmed token rejection invalidates the whole read
                    # batch; let the request-scoped client refresh and retry it.
                    raise
                except Exception as error:
                    failed_ids.append(assignment_id)
                    _emit(
                        self._telemetry,
                        "moodle_assignment_submission_status_unavailable",
                        {
                            "term": term,
                            "assignment_id": assignment_id,
                            "reason": type(error).__name__,
                            "upstream_class": (
                                "moodle_response"
                                if isinstance(error, InvalidMoodleResponse)
                                else type(error).__name__.lower()
                            ),
                            "consumer": "activity_snapshot_submission_state",
                        },
                    )
                else:
                    statuses[key] = detail
        statuses["_bulk_failed_assignment_ids"] = failed_ids
        _emit(
            self._telemetry,
            "moodle_assignment_submission_status_bulk_completed",
            {
                "term": term,
                "assignment_count": len(unique_ids),
                "completed_count": len(unique_ids) - len(failed_ids),
                "failed_count": len(failed_ids),
                "consumer": "activity_snapshot_submission_state",
            },
        )
        return statuses

    def authorize_mobile_download(
        self,
        token: str,
        *,
        term: str,
    ) -> MoodleMobileAuthorization:
        """Obtain narrow file credentials for encrypted server-side persistence."""

        root, _, _ = self._connect(token, term)
        passport = token_hex(16)
        callback = self._mobile_launch(root, passport)
        webservice_token, callback_private_token = _mobile_tokens(callback, root, passport)
        info = self._site_info(root, webservice_token)
        download_files = info.get("downloadfiles") == 1
        site_private_token = info.get("userprivateaccesskey")
        valid_site_private_token = (
            site_private_token
            if isinstance(site_private_token, str) and _MOBILE_TOKEN.fullmatch(site_private_token)
            else None
        )
        private_token = callback_private_token or valid_site_private_token
        private_file_access = private_token is not None
        return MoodleMobileAuthorization(
            webservice_token=webservice_token,
            private_token=private_token,
            direct_download_supported=download_files and private_file_access,
            download_files=download_files,
            private_file_access=private_file_access,
        )

    def list_module_files(
        self,
        *,
        webservice_token: str,
        private_token: str,
        term: str,
        course_id: int,
        source_id: int,
    ) -> list[dict[str, object]]:
        """Resolve one enrolled file module to private-token download URLs."""

        _validate_mobile_file_request(
            webservice_token,
            private_token,
            course_id,
            source_id,
        )
        root = _moodle_root(term)
        path = f"{root}/webservice/rest/server.php"
        payload, final_url, content_type = self._open(
            Request(
                f"{MOODLE_ORIGIN}{path}",
                data=urlencode(
                    {
                        "moodlewsrestformat": "json",
                        "moodlewssettingfileurl": "1",
                        "moodlewssettingfilter": "1",
                        "wsfunction": "core_course_get_contents",
                        "wstoken": webservice_token,
                        "courseid": str(course_id),
                        "options[0][name]": "cmid",
                        "options[0][value]": str(source_id),
                    }
                ).encode(),
                headers={
                    "Content-Type": "application/x-www-form-urlencoded",
                    "Accept": "application/json",
                },
                method="POST",
            )
        )
        _require_json_endpoint(final_url, content_type, path)
        return timed_stage(
            "moodle_activity_module_bulk_parse",
            lambda: _parse_module_files(
                payload,
                root=root,
                source_id=source_id,
                private_token=private_token,
            ),
            telemetry=self._telemetry,
            fields={
                "term": term,
                "moodle_course_id": course_id,
                "kind": "module",
                "response_bytes": len(payload),
                "consumer": "activity_snapshot_attachments",
            },
        )

    def probe_diario_plan(
        self,
        token: str,
        *,
        term: str,
        source_id: int,
    ) -> DiarioPlanProbe:
        """Validate one Moodle plan link without retaining or returning its document."""

        delivery, body, document_format = self._fetch_diario_document(
            token, term=term, source_id=source_id
        )
        return DiarioPlanProbe(
            delivery=delivery,
            content_length=len(body),
            format=document_format,
        )

    def fetch_diario_plan(
        self,
        token: str,
        *,
        term: str,
        source_id: int,
        course_id: str | None = None,
        course_code: str | None = None,
        external_url: str | None = None,
    ) -> dict[str, object]:
        """Fetch and structure one official HTML teaching plan in memory."""

        previous_context = getattr(self._request_context, "fields", {})
        self._request_context.fields = {
            "plan_term": term,
            "plan_source_id": str(source_id),
            **({"plan_course_id": course_id} if course_id is not None else {}),
            **({"plan_course_code": course_code} if course_code is not None else {}),
            **({"plan_link_source": "mod_url_get_urls_by_courses"} if external_url else {}),
        }
        try:
            _, body, document_format = self._fetch_diario_document(
                token, term=term, source_id=source_id, external_url=external_url
            )
            if document_format != "html":
                raise InvalidMoodleResponse("diario_plan_pdf_unstructured")
            try:
                result = timed_stage(
                    "teaching_plan_parse",
                    lambda: parse_teaching_plan_html(
                        _decode_diario_html(body, reason="diario_response_encoding")
                    ),
                    telemetry=self._telemetry,
                    fields={
                        "term": term,
                        "source_id": source_id,
                        "course_id": course_id or "",
                        "course_code": course_code or "",
                        "response_bytes": len(body),
                        "consumer": "teaching_plan_and_assessment_dates",
                        "worker_thread": current_thread().name,
                    },
                )
            except TeachingPlanParseError as error:
                raise InvalidMoodleResponse(
                    "diario_plan_structure", details=error.diagnostics
                ) from None
            if result["term"] != term:
                raise InvalidMoodleResponse("diario_plan_term")
            return result
        finally:
            self._request_context.fields = previous_context

    def _fetch_diario_document(
        self, token: str, *, term: str, source_id: int, external_url: str | None = None
    ) -> tuple[str, bytes, str]:
        with self._diario_report_lock:
            return self._fetch_diario_document_locked(
                token, term=term, source_id=source_id, external_url=external_url
            )

    def _fetch_diario_document_locked(
        self, token: str, *, term: str, source_id: int, external_url: str | None = None
    ) -> tuple[str, bytes, str]:
        if type(source_id) is not int or not 1 <= source_id <= 2_147_483_647:
            raise ValueError("invalid Diario source")
        root, _, _ = self._connect(token, term)
        launch_path = f"{root}/mod/url/view.php"
        if external_url is not None and not _is_diario_request_url(external_url):
            raise InvalidMoodleResponse("diario_external_url")
        if external_url is None:
            body, final_url, content_type = self._open_bounded(
                Request(
                    f"{MOODLE_ORIGIN}{launch_path}?{urlencode({'id': source_id})}",
                    headers={"Accept": "text/html,application/pdf"},
                ),
                limit=MAX_DIARIO_BYTES,
            )
            delivery = "redirect"
        else:
            body, final_url, content_type = self._open_bounded(
                Request(external_url, headers={"Accept": "text/html,application/pdf"}),
                limit=MAX_DIARIO_BYTES,
            )
            delivery = "bulk_link"
        if _is_moodle_module(final_url, launch_path):
            form = _DiarioFormParser()
            try:
                form.feed(body.decode("utf-8"))
            except UnicodeDecodeError:
                raise InvalidMoodleResponse("diario_launch_encoding") from None
            action, fields = form.result()
            if fields is None:
                request = Request(
                    action,
                    headers={
                        "Accept": "text/html,application/pdf",
                        "Referer": f"{MOODLE_ORIGIN}{launch_path}",
                    },
                )
                delivery = "link"
            else:
                request = Request(
                    action,
                    data=urlencode(fields).encode(),
                    headers={
                        "Content-Type": "application/x-www-form-urlencoded",
                        "Accept": "text/html,application/pdf",
                        "Origin": MOODLE_ORIGIN,
                        "Referer": f"{MOODLE_ORIGIN}{launch_path}",
                    },
                    method="POST",
                )
                delivery = "form"
            body, final_url, content_type = self._open_bounded(
                request,
                limit=MAX_DIARIO_BYTES,
            )
        # Both the normal Moodle module view and the direct URL from Moodle's
        # bulk catalog can land on the same UFMG report launcher. Follow its
        # SSO transition once, without fetching view.php first when we already
        # have the external URL.
        if _is_diario_request_url(final_url) and content_type == "text/html":
            transition_target = _diario_transition_target(body, final_url)
            body, final_url, content_type = self._open_diario_report(
                Request(
                    transition_target,
                    headers={
                        "Accept": "text/html,application/pdf",
                        "Referer": final_url,
                    },
                ),
                limit=MAX_DIARIO_BYTES,
            )
        document_format = _require_diario_document(final_url, content_type, body)
        return delivery, body, document_format

    def _open_diario_report(self, request: Request, *, limit: int) -> tuple[bytes, str, str]:
        """Retry a transient 5xx once for the idempotent Jasper GET only."""

        parsed = urlsplit(request.full_url)
        is_report_get = (
            request.get_method() == "GET"
            and parsed.scheme == "https"
            and parsed.hostname == "sistemas.ufmg.br"
            and parsed.path == "/diario/JasperServlet"
            and parsed.port is None
            and parsed.username is None
            and parsed.password is None
        )
        if not is_report_get:
            return self._open_bounded(request, limit=limit)
        try:
            return self._open_bounded(request, limit=limit)
        except MoodleUnavailable as error:
            if error.upstream_status is None or not 500 <= error.upstream_status <= 599:
                raise
            _emit(
                self._telemetry,
                "moodle_diario_report_retry",
                {
                    "path": parsed.path,
                    "method": "GET",
                    "failed_status": error.upstream_status,
                    "retry_count": 1,
                    "reason": "transient_upstream_5xx",
                },
            )
            return self._open_bounded(
                request,
                limit=limit,
                attempt=2,
                retry_count=1,
            )

    def _mobile_launch(self, root: str, passport: str) -> str:
        launch_url = f"{MOODLE_ORIGIN}{root}/admin/tool/mobile/launch.php?" + urlencode(
            {
                "service": "moodle_mobile_app",
                "passport": passport,
                "urlscheme": "moodlemobile",
            }
        )
        request = Request(launch_url, headers={"Accept": "text/html"})
        try:
            with self._opener.open(request, timeout=self._timeout) as response:
                response.read(MAX_RESPONSE_BYTES + 1)
                callback = response.geturl()
        except HTTPError as error:
            callback = error.headers.get("Location", "") if error.code in _REDIRECT_CODES else ""
            if not callback:
                raise MoodleUnavailable("Moodle is unavailable") from None
        except OSError:
            raise MoodleUnavailable("Moodle is unavailable") from None
        return callback

    def _site_info(self, root: str, webservice_token: str) -> dict[str, object]:
        path = f"{root}/webservice/rest/server.php"
        payload, final_url, content_type = self._open(
            Request(
                f"{MOODLE_ORIGIN}{path}",
                data=urlencode(
                    {
                        "moodlewsrestformat": "json",
                        "moodlewssettingfileurl": "1",
                        "moodlewssettingfilter": "1",
                        "wsfunction": "core_webservice_get_site_info",
                        "wstoken": webservice_token,
                    }
                ).encode(),
                headers={
                    "Content-Type": "application/x-www-form-urlencoded",
                    "Accept": "application/json",
                },
                method="POST",
            )
        )
        _require_json_endpoint(final_url, content_type, path)
        try:
            info = json.loads(payload)
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise InvalidMoodleResponse("site_info_json") from None
        if not isinstance(info, dict) or "exception" in info:
            raise InvalidMoodleResponse("site_info_rejected")
        return info

    def _connect(self, token: str, term: str) -> tuple[str, str, str]:
        _validate_token(token)
        token_digest = _token_digest(token)
        # Double-checked locking: concurrent callers share ONE SAML connection per
        # token/term, so the cookie jar and connection cache stay consistent.
        if token_digest == self._connection_token_digest:
            cached = self._connections.get(term)
            if cached is not None:
                _emit(
                    self._telemetry,
                    "moodle_session_connection_reused",
                    {
                        "term": term,
                        "outcome": "reused",
                        "connection_count": self._connection_count,
                        "worker_thread": current_thread().name,
                        **getattr(self._request_context, "fields", {}),
                    },
                )
                return cached
        with self._connection_lock:
            if token_digest != self._connection_token_digest:
                self._connections.clear()
                # A new session token invalidates every per-sync memo: keys are
                # derived from the token digest, so they cannot be reused.
                self._clear_discovery_caches()
                self._connection_token_digest = token_digest
            cached = self._connections.get(term)
            if cached is not None:
                _emit(
                    self._telemetry,
                    "moodle_session_connection_reused",
                    {
                        "term": term,
                        "outcome": "reused",
                        "connection_count": self._connection_count,
                        "worker_thread": current_thread().name,
                        **getattr(self._request_context, "fields", {}),
                    },
                )
                return cached
            root = _moodle_root(term)
            sso_url = f"{MOODLE_ORIGIN}{root}/auth/shibboleth/index.php"
            ajax_path = f"{root}/lib/ajax/service.php"
            if self._jar is not None:
                self._jar.clear(".sistemas.ufmg.br", "/", "LtpaToken2")
                self._jar.set_cookie(_ltpa_cookie(token))

            saml_page, saml_url, _ = self._open(Request(sso_url, headers={"Accept": "text/html"}))
            _require_identity_provider(saml_url)
            form = _SAMLFormParser()
            try:
                form.feed(saml_page.decode("utf-8"))
            except UnicodeDecodeError:
                raise InvalidMoodleResponse("sso_encoding") from None
            action, relay_state, assertion = form.result()
            _require_moodle_acs(action, root)

            dashboard, dashboard_url, _ = self._open(
                Request(
                    action,
                    data=urlencode({"RelayState": relay_state, "SAMLResponse": assertion}).encode(),
                    headers={
                        "Content-Type": "application/x-www-form-urlencoded",
                        "Accept": "text/html",
                    },
                    method="POST",
                )
            )
            _require_moodle_page(dashboard_url, root)
            match = _SESSKEY.search(dashboard)
            if match is None:
                raise UFMGReauthenticationRequired("UFMG reauthentication required")
            connection = (root, ajax_path, match.group(1).decode())
            self._connections[term] = connection
            self._connection_count += 1
            _emit(
                self._telemetry,
                "moodle_session_connection_created",
                {
                    "term": term,
                    "outcome": "created",
                    "connection_count": self._connection_count,
                    "worker_thread": current_thread().name,
                    **getattr(self._request_context, "fields", {}),
                },
            )
            return connection

    def _ajax(
        self,
        root: str,
        ajax_path: str,
        sesskey: str,
        calls: list[dict[str, object]],
    ) -> bytes:
        ajax_url = f"{MOODLE_ORIGIN}{ajax_path}?" + urlencode(
            {
                "sesskey": sesskey,
                "info": ",".join(str(call["methodname"]) for call in calls),
            }
        )
        payload, final_url, content_type = self._open(
            Request(
                ajax_url,
                data=json.dumps(calls, separators=(",", ":")).encode(),
                headers={"Content-Type": "application/json", "Accept": "application/json"},
                method="POST",
            )
        )
        _require_ajax(final_url, content_type, ajax_path)
        _emit(
            self._telemetry,
            "moodle_ajax_batch_completed",
            {
                "term_path": root,
                "call_count": len(calls),
                "method_names": sorted({str(call.get("methodname", "unknown")) for call in calls}),
                "request_bytes": len(json.dumps(calls, separators=(",", ":")).encode()),
                "response_bytes": len(payload),
                "consumer": "moodle_sync",
            },
        )
        return payload

    def _open(self, request: Request) -> tuple[bytes, str, str]:
        return self._open_bounded(request, limit=MAX_RESPONSE_BYTES)

    def _next_request_sequence(self) -> int:
        """Return a unique call number for this client, including threaded calls."""

        with self._request_lock:
            self._request_sequence += 1
            return self._request_sequence

    def _open_bounded(
        self,
        request: Request,
        *,
        limit: int,
        attempt: int = 1,
        retry_count: int = 0,
    ) -> tuple[bytes, str, str]:
        started = perf_counter()
        status: int | None = None
        response_body = b""
        outcome = "failed"
        reason: str | None = None
        response_content_type: str | None = None
        request_url = request.full_url
        request_sequence = self._next_request_sequence()
        try:
            try:
                with self._opener.open(request, timeout=self._timeout) as response:
                    status = getattr(response, "status", None) or getattr(response, "code", None)
                    body = response.read(limit + 1)
                    response_body = body
                    url = response.geturl()
                    content_type = response.headers.get_content_type()
                    response_content_type = content_type
            except HTTPError as error:
                # HTTPError is an OSError subclass: classify it before the generic branch.
                status = error.code
                reason = "http_error"
                outcome = "upstream_error"
                raise MoodleUnavailable(
                    "Moodle is unavailable", upstream_status=error.code
                ) from None
            except TimeoutError:
                reason = "timeout"
                outcome = "timeout"
                raise MoodleUnavailable("Moodle is unavailable", timed_out=True) from None
            except OSError as error:
                timed_out = isinstance(error, URLError) and isinstance(error.reason, TimeoutError)
                reason = "timeout" if timed_out else type(error).__name__
                outcome = "timeout" if timed_out else "network_error"
                raise MoodleUnavailable("Moodle is unavailable", timed_out=timed_out) from None
            if len(body) > limit:
                reason = "response_oversized"
                outcome = "response_oversized"
                raise InvalidMoodleResponse("response_oversized")
            if _is_moodle_webservice_request(request) and _has_invalid_webservice_token(body):
                reason = "confirmed_invalid_token"
                outcome = "authorization_rejected"
                raise MoodleAuthorizationRequired("Moodle authorization required")
            outcome = "succeeded"
            return body, url, content_type
        finally:
            parsed = urlsplit(request_url)
            _emit(
                self._telemetry,
                "moodle_http_request_completed",
                {
                    "operation": _request_operation(request),
                    "host": parsed.hostname or "unknown",
                    "path": parsed.path or "/",
                    "method": request.get_method() or "GET",
                    "status_code": status,
                    "status_class": f"{status // 100}xx" if status is not None else "network",
                    "outcome": outcome,
                    "reason": reason or "",
                    "duration_ms": round((perf_counter() - started) * 1_000, 3),
                    "timeout_seconds": self._timeout,
                    "request_bytes": _request_size(request.data),
                    "response_bytes": len(response_body),
                    "response_content_type": response_content_type or "",
                    "request_sequence": request_sequence,
                    "worker_thread": current_thread().name,
                    **getattr(self._request_context, "fields", {}),
                    "retry_count": retry_count,
                    "attempt": attempt,
                },
            )


def _request_size(data: object) -> int:
    return len(data) if isinstance(data, (bytes, bytearray)) else 0


def _is_moodle_webservice_request(request: Request) -> bool:
    parsed = urlsplit(request.full_url)
    is_rest_endpoint = parsed.path.endswith("/webservice/rest/server.php")
    if parsed.hostname != "virtual.ufmg.br" or not is_rest_endpoint:
        return False
    body = request.data if isinstance(request.data, (bytes, bytearray)) else b""
    fields = parse_qs(body.decode("ascii", errors="ignore"))
    return bool(fields.get("wstoken") and fields.get("wsfunction"))


def _has_invalid_webservice_token(payload: bytes) -> bool:
    try:
        response = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return False
    return (
        isinstance(response, dict)
        and "exception" in response
        and response.get("errorcode") in {"invalidtoken", "invalidtoken2"}
    )


def _request_operation(request: Request) -> str:
    """Identify an allowlisted Moodle operation without logging credentials."""

    parsed = urlsplit(request.full_url)
    if parsed.path.endswith("/lib/ajax/service.php"):
        query_values = parse_qs(parsed.query).get("info", [])
        methods = re.findall(r"[a-z][a-z0-9_]{2,80}", ",".join(query_values))
        return "moodle_ajax:" + ",".join(sorted(set(methods))) if methods else "moodle_ajax:unknown"
    if parsed.path.endswith("/webservice/rest/server.php"):
        request_data = request.data
        raw_data = request_data if isinstance(request_data, (bytes, bytearray)) else b""
        body_values = parse_qs(raw_data.decode("ascii", errors="ignore"))
        function = body_values.get("wsfunction", ["unknown"])[0]
        if not re.fullmatch(r"[a-z][a-z0-9_]{2,100}", function):
            function = "unknown"
        return f"moodle_webservice:{function}"
    if parsed.path.endswith("/mod/url/view.php"):
        return "moodle_diario_launch"
    if re.search(r"/mod/(assign|quiz)/view\.php$", parsed.path):
        return "moodle_activity_page"
    if parsed.hostname == "sistemas.ufmg.br" and parsed.path == "/diario/JasperServlet":
        return "ufmg_diario_jasper"
    return "moodle_http"


class _SAMLFormParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.action: str | None = None
        self.values: dict[str, str] = {}
        self._in_form = False

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        values = dict(attrs)
        method = values.get("method")
        if tag == "form" and isinstance(method, str) and method.lower() == "post":
            self._in_form = True
            self.action = values.get("action")
        elif tag == "input" and self._in_form:
            name = values.get("name")
            value = values.get("value")
            if name in {"RelayState", "SAMLResponse"} and value is not None:
                self.values[name] = value

    def handle_endtag(self, tag: str) -> None:
        if tag == "form":
            self._in_form = False

    def result(self) -> tuple[str, str, str]:
        action = self.action
        relay_state = self.values.get("RelayState")
        assertion = self.values.get("SAMLResponse")
        if (
            not action
            or not relay_state
            or len(relay_state) > 8_192
            or not assertion
            or len(assertion) > 512_000
        ):
            raise InvalidMoodleResponse("sso_form")
        return action, relay_state, assertion


class _DiarioFormParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self._active = False
        self._action: str | None = None
        self._fields: dict[str, str] = {}
        self._get_targets: set[str] = set()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        values = dict(attrs)
        if tag == "form":
            action = values.get("action")
            method = values.get("method", "get")
            if _is_diario_url(action) and isinstance(method, str) and method.lower() == "post":
                if self._action is not None:
                    raise InvalidMoodleResponse("diario_launch_forms")
                self._active = True
                self._action = action
        elif tag in {"a", "iframe", "embed", "object"}:
            attribute = "data" if tag == "object" else "href" if tag == "a" else "src"
            target = values.get(attribute)
            if isinstance(target, str) and _is_diario_launch_url(target):
                self._get_targets.add(target)
                if len(self._get_targets) > 1:
                    raise InvalidMoodleResponse("diario_launch_targets")
        elif tag == "input" and self._active:
            name = values.get("name")
            value = values.get("value", "")
            if (
                not isinstance(name, str)
                or re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", name) is None
                or not isinstance(value, str)
                or len(value) > 4_096
                or name in self._fields
            ):
                raise InvalidMoodleResponse("diario_launch_field")
            self._fields[name] = value

    def handle_endtag(self, tag: str) -> None:
        if tag == "form":
            self._active = False

    def result(self) -> tuple[str, dict[str, str] | None]:
        if self._action is not None:
            if not self._fields or len(self._fields) > 32:
                raise InvalidMoodleResponse("diario_launch_form")
            return self._action, self._fields
        if len(self._get_targets) == 1:
            return next(iter(self._get_targets)), None
        raise InvalidMoodleResponse("diario_launch_target")


def _parse_calendar(payload: bytes, expected_calls: int) -> list[dict[str, str]]:
    try:
        decoded = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise InvalidMoodleResponse("calendar_json") from None
    if not isinstance(decoded, list):
        raise InvalidMoodleResponse("calendar_batch_type")
    if len(decoded) != expected_calls:
        raise InvalidMoodleResponse("calendar_call_count")
    events: dict[str, dict[str, str]] = {}
    try:
        for item in decoded:
            if not isinstance(item, dict):
                raise ValueError("calendar_call_shape")
            if item.get("error") is not False:
                raise ValueError("calendar_upstream_error")
            data = item.get("data")
            if not isinstance(data, dict):
                raise ValueError("calendar_call_data")
            for raw in _calendar_events(data):
                # Moodle legitimately omits `course` for site-wide and personal
                # calendar events. They cannot be matched to a local discipline
                # without guessing, so keep parsing the scoped course events.
                if raw.get("course") is None:
                    continue
                event = _event(raw)
                previous = events.get(event["source_id"])
                if previous is not None and previous != event:
                    raise ValueError("calendar_event_conflict")
                events[event["source_id"]] = event
                if len(events) > MAX_EVENTS:
                    raise ValueError("calendar_event_limit")
    except (KeyError, TypeError, ValueError) as error:
        reason = str(error) if error.args else "calendar_shape"
        raise InvalidMoodleResponse(reason) from None
    return sorted(events.values(), key=lambda item: (item["due_at"], item["source_id"]))


def _calendar_events(data: dict[str, Any]) -> Iterable[dict[str, Any]]:
    weeks = data.get("weeks")
    if not isinstance(weeks, list) or len(weeks) > 6:
        raise ValueError("calendar_weeks")
    for week in weeks:
        if not isinstance(week, dict):
            raise ValueError("calendar_week")
        days = week.get("days")
        if not isinstance(days, list) or len(days) > 7:
            raise ValueError("calendar_days")
        for day in days:
            if not isinstance(day, dict):
                raise ValueError("calendar_day")
            events = day.get("events", [])
            if not isinstance(events, list) or len(events) > 100:
                raise ValueError("calendar_events")
            for event in events:
                if not isinstance(event, dict):
                    raise ValueError("calendar_event_shape")
                yield event


def _plain_name(value: object) -> object:
    """Moodle web services return names HTML-escaped ("Interferência &amp; Difração")."""

    return html.unescape(value) if isinstance(value, str) else value


def _event(raw: dict[str, Any]) -> dict[str, str]:
    event_id = raw.get("id")
    title = _plain_name(raw.get("name"))
    timestamp = raw.get("timestart")
    course = raw.get("course")
    module = raw.get("modulename")
    if (
        type(event_id) is not int
        or event_id < 1
        or not isinstance(title, str)
        or title.strip() != title
        or not title
        or len(title) > 120
        or type(timestamp) is not int
        or timestamp < 946_684_800
        or timestamp > 4_102_444_800
        or not isinstance(course, dict)
    ):
        raise ValueError("calendar_event_fields")
    course_id = course.get("id")
    shortname = course.get("shortname")
    fullname = course.get("fullname")
    if (
        type(course_id) is not int
        or course_id < 1
        or not isinstance(shortname, str)
        or not _valid_text(shortname, 160)
        or not isinstance(fullname, str)
        or not _valid_text(fullname, 240)
    ):
        raise ValueError("calendar_course_fields")
    return {
        "source_id": str(event_id),
        "title": title,
        "due_at": datetime.fromtimestamp(timestamp, UTC).isoformat().replace("+00:00", "Z"),
        "moodle_course_id": str(course_id),
        "course_shortname": shortname,
        "course_fullname": fullname,
        "kind": {"assign": "assignment", "quiz": "quiz"}.get(
            module if isinstance(module, str) else "", "event"
        ),
    }


def _valid_text(value: object, limit: int) -> bool:
    return isinstance(value, str) and bool(value) and value.strip() == value and len(value) <= limit


def _validate_token(token: str) -> None:
    if not token or len(token) > 4_096 or any(character.isspace() for character in token):
        raise ValueError("invalid UFMG session")


def _validate_inputs(token: str, months: list[tuple[int, int]]) -> None:
    _validate_token(token)
    _validate_calendar_months(months)


def _validate_calendar_months(months: list[tuple[int, int]]) -> None:
    if (
        not months
        or len(months) > MAX_MONTHS
        or len(set(months)) != len(months)
        or any(
            type(year) is not int
            or type(month) is not int
            or year < 2020
            or year > 2100
            or month < 1
            or month > 12
            for year, month in months
        )
    ):
        raise ValueError("invalid Moodle month range")


def _validate_course_codes(token: str, course_codes: list[str]) -> list[str]:
    _validate_token(token)
    if (
        not course_codes
        or len(course_codes) > MAX_COURSES
        or len(set(course_codes)) != len(course_codes)
        or any(
            not isinstance(code, str)
            or not code
            or code != code.strip().upper()
            or len(code) > 32
            or re.fullmatch(r"[A-Z0-9][A-Z0-9._-]*", code) is None
            for code in course_codes
        )
    ):
        raise ValueError("invalid Moodle course codes")
    return sorted(course_codes)


def _parse_course_list(payload: bytes) -> list[dict[str, object]]:
    try:
        decoded = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise InvalidMoodleResponse("course_list_json") from None
    if not isinstance(decoded, list):
        raise InvalidMoodleResponse("course_list_batch_type")
    if len(decoded) != 1:
        raise InvalidMoodleResponse("course_list_call_count")
    try:
        item = decoded[0]
        if not isinstance(item, dict):
            raise ValueError("course_list_call_shape")
        if item.get("error") is not False:
            raise ValueError("course_list_upstream_error")
        data = item.get("data")
        if not isinstance(data, dict):
            raise ValueError("course_list_data")
        raw_courses = data.get("courses")
        next_offset = data.get("nextoffset")
        if (
            not isinstance(raw_courses, list)
            or len(raw_courses) > 100
            or type(next_offset) is not int
            or next_offset < 0
            or next_offset > 10_000
        ):
            raise ValueError("course_list_fields")
        courses: dict[int, dict[str, object]] = {}
        for raw in raw_courses:
            if not isinstance(raw, dict):
                raise ValueError("course_shape")
            course_id = raw.get("id")
            shortname = raw.get("shortname")
            fullname = raw.get("fullname")
            if (
                type(course_id) is not int
                or course_id < 1
                or not _valid_text(shortname, 160)
                or not _valid_text(fullname, 240)
            ):
                raise ValueError("course_fields")
            course = {"id": course_id, "shortname": shortname, "fullname": fullname}
            previous = courses.get(course_id)
            if previous is not None and previous != course:
                raise ValueError("course_conflict")
            courses[course_id] = course
    except (KeyError, TypeError, ValueError) as error:
        reason = str(error) if error.args else "course_list_shape"
        raise InvalidMoodleResponse(reason) from None
    return [courses[course_id] for course_id in sorted(courses)]


def _parse_webservice_course_index(
    value: object, *, offset: int = 0, limit: int = MOBILE_COURSE_INDEX_PAGE_SIZE
) -> tuple[list[dict[str, object]], int]:
    """Normalize one Moodle token course-index page and return its next offset."""
    if not isinstance(value, dict):
        raise InvalidMoodleResponse("mobile_course_index_shape")
    raw_courses = value.get("courses")
    next_offset = value.get("nextoffset")
    if (
        not isinstance(raw_courses, list)
        or not 1 <= limit <= MOBILE_COURSE_INDEX_PAGE_SIZE
        or len(raw_courses) > limit
        or type(next_offset) is not int
        or not 0 <= offset <= MOBILE_COURSE_INDEX_MAX_OFFSET
        or not offset <= next_offset <= MOBILE_COURSE_INDEX_MAX_OFFSET
    ):
        raise InvalidMoodleResponse("mobile_course_index_fields")
    if len(raw_courses) == limit and next_offset <= offset:
        raise InvalidMoodleResponse("mobile_course_index_truncated")
    courses: dict[int, dict[str, object]] = {}
    for raw in raw_courses:
        if not isinstance(raw, dict):
            raise InvalidMoodleResponse("mobile_course_index_item")
        course_id = raw.get("id")
        shortname = raw.get("shortname")
        fullname = raw.get("fullname")
        if (
            type(course_id) is not int
            or course_id < 1
            or not _valid_text(shortname, 160)
            or not _valid_text(fullname, 240)
        ):
            raise InvalidMoodleResponse("mobile_course_index_course")
        course = {"id": course_id, "shortname": shortname, "fullname": fullname}
        previous = courses.get(course_id)
        if previous is not None and previous != course:
            raise InvalidMoodleResponse("mobile_course_index_conflict")
        courses[course_id] = course
    return [courses[course_id] for course_id in sorted(courses)], next_offset


def _course_matches(code: str, course: dict[str, object]) -> bool:
    pattern = re.compile(rf"(?<![A-Z0-9]){re.escape(code)}(?![A-Z0-9])", re.IGNORECASE)
    return any(
        pattern.search(str(course[field])) is not None for field in ("shortname", "fullname")
    )


def _is_metaturma(course: dict[str, object]) -> bool:
    pattern = re.compile(r"(?<![A-Z0-9])METATURMA(?![A-Z0-9])", re.IGNORECASE)
    return any(
        pattern.search(" ".join(str(course[field]).split())) is not None
        for field in ("shortname", "fullname")
    )


_MATERIAL_MODULE_KINDS: Final = {
    "page": "page",
    "book": "page",
    "resource": "file",
    "folder": "file",
    "label": "text",
    "url": "link",
}
_ACTIVITY_MODULE_KINDS: Final = {"assign": "assign", "quiz": "quiz"}


def _parse_course_states(
    payload: bytes,
    root: str,
    expected_calls: int,
    *,
    activities: bool = False,
) -> list[list[dict[str, object]]]:
    """Return one candidate list per course for the requested view only."""
    full = _parse_course_states_full(payload, root, expected_calls)
    return [state["activities" if activities else "materials"] for state in full]


def _parse_course_states_full(
    payload: bytes,
    root: str,
    expected_calls: int,
) -> list[dict[str, list[dict[str, object]]]]:
    """Parse one course-state batch into both material and activity views.

    One ``core_courseformat_get_state`` response is parsed once and cached per
    course, so the material catalog consumer and the activity index consumer
    share the same Moodle request inside a single sync run.
    """
    try:
        decoded = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise InvalidMoodleResponse("course_state_json") from None
    if not isinstance(decoded, list):
        raise InvalidMoodleResponse("course_state_batch_type")
    if len(decoded) != expected_calls:
        raise InvalidMoodleResponse("course_state_call_count")
    states: list[dict[str, list[dict[str, object]]]] = []
    try:
        for item in decoded:
            if not isinstance(item, dict):
                raise ValueError("course_state_call_shape")
            if item.get("error") is not False:
                raise ValueError("course_state_upstream_error")
            raw_data = item.get("data")
            if not isinstance(raw_data, str) or len(raw_data) > MAX_RESPONSE_BYTES:
                raise ValueError("course_state_data")
            try:
                data = json.loads(raw_data)
            except json.JSONDecodeError:
                raise ValueError("course_state_inner_json") from None
            if not isinstance(data, dict):
                raise ValueError("course_state_inner_shape")
            raw_modules = data.get("cm")
            if not isinstance(raw_modules, list) or len(raw_modules) > 500:
                raise ValueError("course_modules")
            materials: dict[str, dict[str, object]] = {}
            activity_modules: dict[str, dict[str, object]] = {}
            for raw in raw_modules:
                if not isinstance(raw, dict):
                    raise ValueError("course_module_shape")
                if raw.get("uservisible") is not True:
                    continue
                module = str(raw.get("module"))
                material_kind = _MATERIAL_MODULE_KINDS.get(module)
                activity_kind = _ACTIVITY_MODULE_KINDS.get(module)
                if material_kind is None and activity_kind is None:
                    continue
                raw_source_id = raw.get("id")
                raw_title = raw.get("name")
                if type(raw_source_id) is int:
                    source_id = raw_source_id
                elif isinstance(raw_source_id, str):
                    if re.fullmatch(r"[1-9][0-9]{0,9}", raw_source_id) is None:
                        raise ValueError("course_module_id_format")
                    source_id = int(raw_source_id)
                else:
                    raise ValueError("course_module_id_type")
                if source_id < 1 or source_id > 2_147_483_647:
                    raise ValueError("course_module_id_range")
                if not isinstance(raw_title, str):
                    raise ValueError("course_module_title_type")
                title = html.unescape(raw_title).strip()
                if not title:
                    raise ValueError("course_module_title_empty")
                if len(title) > 1_024:
                    raise ValueError("course_module_title_length")
                base: dict[str, object] = {
                    "source_id": str(source_id),
                    "title": title,
                    "url": None
                    if module == "label"
                    else _candidate_url(raw.get("url"), root, str(module), source_id),
                    "relevance": _candidate_relevance(title),
                }
                if material_kind is not None:
                    candidate = base | {"kind": material_kind}
                    previous = materials.get(str(source_id))
                    if previous is not None and previous != candidate:
                        raise ValueError("course_module_conflict")
                    materials[str(source_id)] = candidate
                if activity_kind is not None:
                    candidate = base | {"kind": activity_kind}
                    previous = activity_modules.get(str(source_id))
                    if previous is not None and previous != candidate:
                        raise ValueError("course_module_conflict")
                    activity_modules[str(source_id)] = candidate

            def sort_key(candidate: dict[str, object]) -> tuple[int, str]:
                return int(str(candidate["source_id"])), str(candidate["title"])

            states.append(
                {
                    "materials": sorted(materials.values(), key=sort_key),
                    "activities": sorted(activity_modules.values(), key=sort_key),
                }
            )
    except (KeyError, TypeError, ValueError) as error:
        reason = str(error) if error.args else "course_state_shape"
        raise InvalidMoodleResponse(reason) from None
    return states


def _parse_activity_updates(payload: bytes) -> set[int]:
    """Parse one ``core_course_get_updates_since`` AJAX response."""

    try:
        decoded = json.loads(payload)
        if not isinstance(decoded, list) or len(decoded) != 1:
            raise ValueError("activity_updates_call_count")
        item = decoded[0]
        if not isinstance(item, dict) or item.get("error") is not False:
            raise ValueError("activity_updates_upstream_error")
        raw_data = item.get("data")
        if isinstance(raw_data, str):
            if len(raw_data) > MAX_RESPONSE_BYTES:
                raise ValueError("activity_updates_data")
            try:
                raw_data = json.loads(raw_data)
            except json.JSONDecodeError:
                raise ValueError("activity_updates_inner_json") from None
        return _changed_instances(raw_data)
    except (UnicodeDecodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        raise _activity_updates_error(error) from None


def _parse_activity_update_data(raw_data: object) -> set[int]:
    """Parse ``core_course_get_updates_since`` from the REST web service."""

    try:
        return _changed_instances(raw_data)
    except (KeyError, TypeError, ValueError) as error:
        raise _activity_updates_error(error) from None


def _activity_updates_error(error: Exception) -> InvalidMoodleResponse:
    reason = (
        str(error)
        if error.args and re.fullmatch(r"[a-z_]{1,64}", str(error))
        else "activity_updates_shape"
    )
    return InvalidMoodleResponse(reason)


def _changed_instances(raw_data: object) -> set[int]:
    """Return changed course-module ids from one updates-since payload."""

    if not isinstance(raw_data, dict):
        raise ValueError("activity_updates_data")
    if "instances" not in raw_data:
        raise ValueError("activity_updates_instances")
    raw_instances = raw_data["instances"]
    if not isinstance(raw_instances, list) or len(raw_instances) > 500:
        raise ValueError("activity_updates_instances")
    changed: set[int] = set()
    for raw_instance in raw_instances:
        if not isinstance(raw_instance, dict):
            raise ValueError("activity_updates_instance")
        raw_id = raw_instance.get("id")
        if type(raw_id) is not int or not 1 <= raw_id <= 2_147_483_647:
            raise ValueError("activity_updates_instance_id")
        updates = raw_instance.get("updates", [])
        if not isinstance(updates, list) or len(updates) > 100:
            raise ValueError("activity_updates_list")
        if updates:
            changed.add(raw_id)
    return changed


def _parse_course_activity_contents(payload: bytes, *, root: str) -> dict[str, dict[str, object]]:
    """Extract assignment/quiz details from Moodle's course-wide contents."""

    try:
        decoded = json.loads(payload)
        if not isinstance(decoded, list) or len(decoded) > 100:
            raise ValueError("course_contents_shape")
        activities: dict[str, dict[str, object]] = {}
        for section in decoded:
            if not isinstance(section, dict):
                raise ValueError("course_section_shape")
            modules = section.get("modules", [])
            if not isinstance(modules, list) or len(modules) > 500:
                raise ValueError("course_contents_modules")
            for module in modules:
                if not isinstance(module, dict) or module.get("uservisible") is False:
                    continue
                kind = module.get("modname")
                if kind not in {"assign", "quiz"}:
                    continue
                source_id = module.get("id")
                title = module.get("name")
                if (
                    type(source_id) is not int
                    or not 1 <= source_id <= 2_147_483_647
                    or not isinstance(title, str)
                    or not title.strip()
                    or len(title) > 1_024
                ):
                    raise ValueError("course_activity_fields")
                dates = _course_activity_dates(module.get("dates", []))
                attachments = _course_activity_attachments(module.get("contents", []), root=root)
                candidate: dict[str, object] = {
                    "description": plain_activity_text(module.get("description")),
                    # Moodle's course-wide export may omit fields that the
                    # module endpoint may expose more completely. Keep the
                    # provenance flags internal so the caller can detect an
                    # incomplete structured response without persisting them.
                    "_bulk_description_present": "description" in module,
                    "_bulk_attachments_present": "contents" in module,
                    "dates_text": dates["text"],
                    "has_due_date": dates["has_due_date"],
                    "submission_state": "unknown",
                    "submission_text": "",
                    # The course-wide service has no student-specific
                    # submission status.  The snapshot stage enriches this
                    # with Moodle's student-facing status endpoint.
                    "_bulk_submission_complete": False,
                    "attachments": attachments,
                }
                identifier = str(source_id)
                previous = activities.get(identifier)
                if previous is not None and previous != candidate:
                    raise ValueError("course_activity_conflict")
                activities[identifier] = candidate
        return activities
    except (UnicodeDecodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        reason = (
            str(error)
            if error.args and re.fullmatch(r"[a-z_]{1,64}", str(error))
            else "course_contents_shape"
        )
        raise InvalidMoodleResponse(reason) from None


def _parse_course_contents_candidates(
    sections: object, *, root: str
) -> dict[str, list[dict[str, object]]]:
    """Build discovery candidates from token-based course contents."""
    if not isinstance(sections, list) or len(sections) > 100:
        raise InvalidMoodleResponse("mobile_course_contents_sections")
    materials: dict[str, dict[str, object]] = {}
    activities: dict[str, dict[str, object]] = {}
    module_count = 0
    try:
        for section in sections:
            if not isinstance(section, dict):
                raise ValueError("mobile_course_contents_section")
            raw_modules = section.get("modules", [])
            if not isinstance(raw_modules, list) or len(raw_modules) > 500:
                raise ValueError("mobile_course_contents_modules")
            module_count += len(raw_modules)
            if module_count > 500:
                raise ValueError("mobile_course_contents_module_limit")
            for module in raw_modules:
                if not isinstance(module, dict) or module.get("uservisible") is not True:
                    continue
                module_name = module.get("modname")
                if not isinstance(module_name, str):
                    continue
                material_kind = _MATERIAL_MODULE_KINDS.get(module_name)
                activity_kind = _ACTIVITY_MODULE_KINDS.get(module_name)
                if material_kind is None and activity_kind is None:
                    continue
                source_id = module.get("id")
                title = module.get("name")
                if (
                    type(source_id) is not int
                    or not 1 <= source_id <= 2_147_483_647
                    or not isinstance(title, str)
                    or not title.strip()
                    or len(title) > 1_024
                ):
                    raise ValueError("mobile_course_contents_candidate")
                key = str(source_id)
                title = html.unescape(title)
                candidate: dict[str, object] = {
                    "source_id": key,
                    "title": title.strip(),
                    "url": None
                    if module_name == "label"
                    else _candidate_url(module.get("url"), root, module_name, source_id),
                    "relevance": _candidate_relevance(title.strip()),
                }
                if material_kind is not None:
                    material = candidate | {"kind": material_kind}
                    previous = materials.get(key)
                    if previous is not None and previous != material:
                        raise ValueError("mobile_course_contents_conflict")
                    materials[key] = material
                if activity_kind is not None:
                    activity = candidate | {"kind": activity_kind}
                    previous = activities.get(key)
                    if previous is not None and previous != activity:
                        raise ValueError("mobile_course_contents_conflict")
                    activities[key] = activity

        def sort_key(candidate: dict[str, object]) -> tuple[int, str]:
            return int(str(candidate["source_id"])), str(candidate["title"])

        return {
            "materials": sorted(materials.values(), key=sort_key),
            "activities": sorted(activities.values(), key=sort_key),
        }
    except (KeyError, TypeError, ValueError) as error:
        reason = (
            str(error)
            if error.args and re.fullmatch(r"[a-z_]{1,64}", str(error))
            else "mobile_course_contents_shape"
        )
        raise InvalidMoodleResponse(reason) from None


def _parse_assignment_submission_status(payload: bytes) -> dict[str, str | bool]:
    """Normalize one student-facing ``mod_assign_get_submission_status`` reply."""

    try:
        decoded = json.loads(payload)
        if not isinstance(decoded, dict) or "exception" in decoded:
            raise ValueError("assignment_submission_status_upstream_error")
        last_attempt = decoded.get("lastattempt")
        if last_attempt is None:
            state, text = "not_submitted", "Nenhum envio"
        else:
            if not isinstance(last_attempt, dict):
                raise ValueError("assignment_submission_status_last_attempt")
            # Individual assignments use ``submission``; team assignments
            # expose the same status under ``teamsubmission`` instead.
            submission = last_attempt.get("submission")
            if submission is None and "teamsubmission" in last_attempt:
                submission = last_attempt["teamsubmission"]
            if submission is None:
                state, text = "not_submitted", "Nenhum envio"
            else:
                if not isinstance(submission, dict):
                    raise ValueError("assignment_submission_status_submission")
                raw_status = submission.get("status", "")
                if not isinstance(raw_status, str) or len(raw_status) > 200:
                    raise ValueError("assignment_submission_status_value")
                text = raw_status.strip()
                normalized = text.lower()
                if not normalized or normalized == "new":
                    state, text = "not_submitted", "Nenhum envio"
                elif normalized == "draft":
                    state = "draft"
                elif normalized == "reopened":
                    # Moodle reopened attempts still require a new submission.
                    state, text = "not_submitted", "Envio reaberto"
                elif normalized in {"submitted", "graded", "returned"}:
                    state = "submitted"
                else:
                    state = "unknown"
        return {
            "submission_state": state,
            "submission_text": text[:200],
            "_bulk_submission_complete": True,
        }
    except (UnicodeDecodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        reason = (
            str(error)
            if error.args and re.fullmatch(r"[a-z_]{1,64}", str(error))
            else "assignment_submission_status_shape"
        )
        raise InvalidMoodleResponse(reason) from None


def _parse_assignment_submissions_bulk(payload: bytes) -> dict[str, dict[str, str | bool]]:
    """Normalize ``mod_assign_get_submissions`` for the current student."""

    try:
        decoded = json.loads(payload)
        if not isinstance(decoded, dict) or "exception" in decoded:
            raise ValueError("assignment_submission_upstream_error")
        raw_assignments = decoded.get("assignments")
        if not isinstance(raw_assignments, list) or len(raw_assignments) > 500:
            raise ValueError("assignment_submission_assignments")
        result: dict[str, dict[str, str | bool]] = {}
        for raw_assignment in raw_assignments:
            if not isinstance(raw_assignment, dict):
                raise ValueError("assignment_submission_assignment")
            assignment_id = raw_assignment.get("assignmentid", raw_assignment.get("id"))
            if type(assignment_id) is not int or not 1 <= assignment_id <= 2_147_483_647:
                raise ValueError("assignment_submission_id")
            submissions = raw_assignment.get("submissions", [])
            if not isinstance(submissions, list) or len(submissions) > 100:
                raise ValueError("assignment_submission_items")
            status = ""
            if submissions:
                current = submissions[0]
                if not isinstance(current, dict):
                    raise ValueError("assignment_submission_item")
                raw_status = current.get("status", "")
                if not isinstance(raw_status, str) or len(raw_status) > 200:
                    raise ValueError("assignment_submission_status")
                status = raw_status.strip()
            normalized = status.lower()
            if not submissions or normalized in {"new", "not_submitted"}:
                state, text = "not_submitted", "Nenhum envio"
            elif normalized == "draft":
                state, text = "draft", status
            elif normalized in {"submitted", "graded", "reopened", "returned"}:
                state, text = "submitted", status
            else:
                state, text = "unknown", status
            item: dict[str, str | bool] = {
                "submission_state": state,
                "submission_text": text[:200],
                "_bulk_submission_complete": True,
            }
            previous = result.get(str(assignment_id))
            if previous is not None and previous != item:
                raise ValueError("assignment_submission_conflict")
            result[str(assignment_id)] = item
        return result
    except (UnicodeDecodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        reason = (
            str(error)
            if error.args and re.fullmatch(r"[a-z_]{1,64}", str(error))
            else "assignment_submission_shape"
        )
        raise InvalidMoodleResponse(reason) from None


def _parse_activity_module_bulk(
    payload: bytes, *, root: str, kind: str, course_ids: set[int] | None = None
) -> dict[str, dict[str, object]]:
    """Normalize Moodle's assignment/quiz bulk response to snapshot details."""

    try:
        decoded = json.loads(payload)
        if not isinstance(decoded, dict) or "exception" in decoded:
            raise ValueError("activity_module_upstream_error")
        if kind == "assign":
            raw_courses = decoded.get("courses")
            item_key = "assignments"
        else:
            raw_courses = [{"quizzes": decoded.get("quizzes")}]
            item_key = "quizzes"
        if not isinstance(raw_courses, list) or len(raw_courses) > 100:
            raise ValueError("activity_module_courses")
        activities: dict[str, dict[str, object]] = {}
        for course in raw_courses:
            if not isinstance(course, dict):
                raise ValueError("activity_module_course")
            raw_items = course.get(item_key, [])
            if not isinstance(raw_items, list) or len(raw_items) > 500:
                raise ValueError("activity_module_items")
            for raw in raw_items:
                if not isinstance(raw, dict):
                    raise ValueError("activity_module_item")
                source_id = raw.get("cmid" if kind == "assign" else "coursemodule")
                if type(source_id) is not int or not 1 <= source_id <= 2_147_483_647:
                    raise ValueError("activity_module_id")
                if course_ids is None:
                    owner_id = None
                elif kind == "assign":
                    owner_id = course.get("id")
                else:
                    owner_id = raw.get("course")
                if course_ids is not None and (
                    type(owner_id) is not int or owner_id not in course_ids
                ):
                    raise ValueError("activity_module_course")
                title = raw.get("name")
                if not isinstance(title, str) or not title.strip() or len(title) > 1_024:
                    raise ValueError("activity_module_title")
                assignment_id = raw.get("id") if kind == "assign" else None
                if assignment_id is not None and (
                    type(assignment_id) is not int or not 1 <= assignment_id <= 2_147_483_647
                ):
                    raise ValueError("activity_module_assignment_id")
                attachments = _module_activity_attachments(raw, root=root)
                dates = _module_activity_dates(raw, kind=kind)
                candidate: dict[str, object] = {
                    "description": _module_activity_description(raw, kind=kind),
                    "_bulk_description_present": _module_description_present(raw, kind=kind),
                    "_bulk_attachments_present": _module_attachments_present(raw, kind=kind),
                    "dates_text": dates["text"],
                    "has_due_date": dates["has_due_date"],
                    "submission_state": "unknown",
                    "submission_text": "",
                    "_bulk_submission_complete": False,
                    "attachments": attachments,
                }
                if assignment_id is not None:
                    candidate["_bulk_assignment_id"] = assignment_id
                if owner_id is not None:
                    candidate["_bulk_course_id"] = owner_id
                identifier = f"{owner_id}:{source_id}" if owner_id is not None else str(source_id)
                previous = activities.get(identifier)
                if previous is not None and previous != candidate:
                    raise ValueError("activity_module_conflict")
                activities[identifier] = candidate
        return activities
    except (UnicodeDecodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        reason = (
            str(error)
            if error.args and re.fullmatch(r"[a-z_]{1,64}", str(error))
            else "activity_module_shape"
        )
        raise InvalidMoodleResponse(reason) from None


def _activity_module_warning_summary(payload: bytes) -> list[dict[str, object]]:
    """Keep warning identity from Moodle without copying arbitrary messages."""

    try:
        decoded = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return []
    if not isinstance(decoded, dict):
        return []
    raw_warnings = decoded.get("warnings")
    if not isinstance(raw_warnings, list):
        return []
    warnings: list[dict[str, object]] = []
    for raw in raw_warnings[:100]:
        if not isinstance(raw, dict):
            continue
        warning: dict[str, object] = {}
        code = raw.get("warningcode")
        item = raw.get("item")
        item_id = raw.get("itemid")
        if isinstance(code, (str, int)) and str(code).strip():
            warning["warning_code"] = str(code)[:64]
        if isinstance(item, str) and re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", item):
            warning["item"] = item
        if type(item_id) is int and 1 <= item_id <= 2_147_483_647:
            warning["item_id"] = item_id
        if warning:
            warnings.append(warning)
    return warnings


def _module_activity_description(raw: dict[str, object], *, kind: str) -> str:
    """Keep both the assignment statement and its submission instructions."""

    keys = ("intro", "activity") if kind == "assign" else ("intro",)
    parts = [plain_activity_text(raw.get(key)) for key in keys]
    return "\n\n".join(part for part in parts if part)[:20_000]


def _module_description_present(raw: dict[str, object], *, kind: str) -> bool:
    # A successful module endpoint response is authoritative. Moodle omits
    # optional text fields (UFMG omits the assignment ``activity`` field) when
    # they are empty; omission is an empty value, not a reason to fetch the
    # activity's HTML page. Only a present non-text value is incomplete.
    keys = ("intro", "activity") if kind == "assign" else ("intro",)
    return all(key not in raw or raw[key] is None or isinstance(raw[key], str) for key in keys)


def _module_attachments_present(raw: dict[str, object], *, kind: str) -> bool:
    # The normalizer merges every attachment collection Moodle returned.
    # If the endpoint omits these optional arrays, the activity has no files
    # in this snapshot; HTML scraping is not used as a second source.
    keys = (
        ("introattachments", "activityattachments", "introfiles")
        if kind == "assign"
        else ("introattachments", "introfiles", "contents")
    )
    for key in keys:
        value = raw.get(key)
        if key in raw and (not isinstance(value, list) or len(value) > 100):
            return False
    return True


def _module_activity_attachments(raw: dict[str, object], *, root: str) -> list[dict[str, str]]:
    values: list[object] = []
    for key in ("introattachments", "activityattachments", "introfiles", "contents"):
        value = raw.get(key)
        if value is None:
            continue
        if not isinstance(value, list) or len(value) > 100:
            raise ValueError("activity_module_attachments")
        values.extend(value)
    attachments: dict[str, dict[str, str]] = {}
    for value in values:
        if not isinstance(value, dict):
            raise ValueError("activity_module_attachment")
        if value.get("type", "file") != "file":
            continue
        name = value.get("filename")
        if not isinstance(name, str) or not name or name.strip() != name or len(name) > 255:
            raise ValueError("activity_module_attachment_name")
        url = _canonical_file_url(value.get("fileurl"), root)
        item = {"name": name, "url": url}
        previous = attachments.get(url)
        if previous is not None and previous != item:
            raise ValueError("activity_module_attachment_conflict")
        attachments[url] = item
    return sorted(attachments.values(), key=lambda item: (item["name"], item["url"]))


def _module_activity_dates(raw: dict[str, object], *, kind: str) -> dict[str, object]:
    fields = (
        (
            ("allowsubmissionsfromdate", "Disponível a partir de"),
            ("duedate", "Vencimento"),
            ("cutoffdate", "Prazo final"),
            ("gradingduedate", "Correção até"),
        )
        if kind == "assign"
        else (("timeopen", "Disponível a partir de"), ("timeclose", "Encerramento"))
    )
    parts: list[str] = []
    has_due_date = False
    for key, label in fields:
        value = raw.get(key, 0)
        if type(value) is not int or value < 0 or value > 4_102_444_800:
            raise ValueError("activity_module_date")
        if value == 0:
            continue
        has_due_date |= key in {"duedate", "cutoffdate", "timeclose"}
        parts.append(f"{label}: {datetime.fromtimestamp(value, UTC).isoformat()}")
    return {"text": " ".join(parts)[:2_000], "has_due_date": has_due_date}


def _course_activity_dates(value: object) -> dict[str, object]:
    if not isinstance(value, list) or len(value) > 20:
        raise ValueError("course_activity_dates")
    parts: list[str] = []
    has_due_date = False
    for item in value:
        if not isinstance(item, dict):
            raise ValueError("course_activity_date")
        label = item.get("label")
        timestamp = item.get("timestamp")
        if not isinstance(label, str) or len(label) > 200 or type(timestamp) is not int:
            raise ValueError("course_activity_date_fields")
        if timestamp < 0 or timestamp > 4_102_444_800:
            raise ValueError("course_activity_date_range")
        normalized = "".join(
            char
            for char in unicodedata.normalize("NFKD", label).lower()
            if not unicodedata.combining(char)
        )
        has_due_date |= normalized.startswith(("vencimento", "due date", "due"))
        parts.append(f"{label}: {datetime.fromtimestamp(timestamp, UTC).isoformat()}")
    return {"text": " ".join(parts)[:2_000], "has_due_date": has_due_date}


def _course_activity_attachments(value: object, *, root: str) -> list[dict[str, str]]:
    if not isinstance(value, list) or len(value) > 100:
        raise ValueError("course_activity_contents")
    attachments: dict[str, dict[str, str]] = {}
    for item in value:
        if not isinstance(item, dict) or item.get("type", "file") != "file":
            continue
        name = item.get("filename")
        if not isinstance(name, str) or not name or name.strip() != name or len(name) > 255:
            raise ValueError("course_activity_attachment_name")
        # Snapshots must never persist a private token.  The token is added only
        # by authorize_saved immediately before a user opens a downloaded file.
        url = _canonical_file_url(item.get("fileurl"), root)
        attachment = {"name": name, "url": url}
        previous = attachments.get(url)
        if previous is not None and previous != attachment:
            raise ValueError("course_activity_attachment_conflict")
        attachments[url] = attachment
    return sorted(attachments.values(), key=lambda item: (item["name"], item["url"]))


def _parse_module_files(
    payload: bytes,
    *,
    root: str,
    source_id: int,
    private_token: str,
) -> list[dict[str, object]]:
    try:
        decoded = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise InvalidMoodleResponse("module_files_json") from None
    if isinstance(decoded, dict) and "exception" in decoded:
        if decoded.get("errorcode") in {"invalidtoken", "invalidtoken2"}:
            raise MoodleAuthorizationRequired("Moodle authorization required")
        raise InvalidMoodleResponse("module_files_rejected")
    if not isinstance(decoded, list) or len(decoded) > 100:
        raise InvalidMoodleResponse("module_files_shape")
    matching: list[dict[str, object]] = []
    try:
        for section in decoded:
            if not isinstance(section, dict):
                raise ValueError("module_section_shape")
            modules = section.get("modules", [])
            if not isinstance(modules, list) or len(modules) > 500:
                raise ValueError("module_list_shape")
            matching.extend(
                module
                for module in modules
                if isinstance(module, dict) and module.get("id") == source_id
            )
        if len(matching) != 1:
            raise ValueError("module_not_found" if not matching else "module_conflict")
        module = matching[0]
        if module.get("modname") not in {"resource", "folder"}:
            raise ValueError("module_kind")
        contents = module.get("contents", [])
        if not isinstance(contents, list) or len(contents) > 100:
            raise ValueError("module_contents_shape")
        files: dict[str, dict[str, object]] = {}
        for raw in contents:
            if not isinstance(raw, dict):
                raise ValueError("module_file_shape")
            if raw.get("type", "file") != "file":
                continue
            name = raw.get("filename")
            size = raw.get("filesize", 0)
            mime_type = raw.get("mimetype", "application/octet-stream")
            if (
                not isinstance(name, str)
                or not name
                or name.strip() != name
                or len(name) > 255
                or type(size) is not int
                or size < 0
                or size > 10_000_000_000
                or not isinstance(mime_type, str)
                or not re.fullmatch(r"[a-z0-9.+-]+/[a-z0-9.+-]+", mime_type)
            ):
                raise ValueError("module_file_fields")
            url = _private_file_url(raw.get("fileurl"), root, private_token)
            item = {"name": name, "url": url, "size": size, "mime_type": mime_type}
            previous = files.get(url)
            if previous is not None and previous != item:
                raise ValueError("module_file_conflict")
            files[url] = item
        return sorted(files.values(), key=lambda item: (str(item["name"]), str(item["url"])))
    except (TypeError, ValueError) as error:
        reason = str(error) if error.args else "module_files_shape"
        raise InvalidMoodleResponse(reason) from None


def _private_file_url(value: object, root: str, private_token: str) -> str:
    if not isinstance(value, str) or len(value) > 4_096:
        raise ValueError("module_file_url")
    parsed = urlsplit(value)
    prefixes = (
        f"{root}/webservice/pluginfile.php/",
        f"{root}/pluginfile.php/",
    )
    prefix = next((candidate for candidate in prefixes if parsed.path.startswith(candidate)), None)
    if (
        parsed.scheme != "https"
        or parsed.hostname != "virtual.ufmg.br"
        or parsed.port is not None
        or parsed.username is not None
        or parsed.password is not None
        or parsed.fragment
        or prefix is None
    ):
        raise ValueError("module_file_url")
    suffix = parsed.path.removeprefix(prefix)
    segments = suffix.split("/")
    short_quiz_intro_file = (
        len(segments) == 4 and segments[0].isdigit() and segments[1:3] == ["mod_quiz", "intro"]
    )
    if (
        (len(segments) < 5 and not short_quiz_intro_file)
        or any(not segment or segment in {".", ".."} for segment in segments)
        or any("\\" in segment for segment in segments)
    ):
        raise ValueError("module_file_url")
    return f"{MOODLE_ORIGIN}{root}/tokenpluginfile.php/{private_token}/{suffix}?forcedownload=1"


def _canonical_file_url(value: object, root: str) -> str:
    """Return a token-free canonical pluginfile URL for snapshot storage."""

    if not isinstance(value, str) or len(value) > 4_096:
        raise ValueError("module_file_url")
    parsed = urlsplit(value)
    prefixes = (
        f"{root}/webservice/pluginfile.php/",
        f"{root}/pluginfile.php/",
        f"{root}/tokenpluginfile.php/",
    )
    if (
        parsed.scheme != "https"
        or parsed.hostname != "virtual.ufmg.br"
        or parsed.port is not None
        or parsed.username is not None
        or parsed.password is not None
        or parsed.fragment
    ):
        raise ValueError("module_file_url")
    prefix = next((candidate for candidate in prefixes if parsed.path.startswith(candidate)), None)
    if prefix is None:
        raise ValueError("module_file_url")
    suffix = parsed.path.removeprefix(prefix)
    segments = suffix.split("/")
    # tokenpluginfile paths contain the private token between the endpoint and
    # the actual file path; remove it before persisting the canonical URL.
    if prefix.endswith("tokenpluginfile.php/"):
        if len(segments) < 2 or not segments[0] or _MOBILE_TOKEN.fullmatch(segments[0]) is None:
            raise ValueError("module_file_url")
        suffix = "/".join(segments[1:])
        segments = suffix.split("/")
    short_quiz_intro_file = (
        len(segments) == 4 and segments[0].isdigit() and segments[1:3] == ["mod_quiz", "intro"]
    )
    if (
        (len(segments) < 5 and not short_quiz_intro_file)
        or any(not segment or segment in {".", ".."} for segment in segments)
        or any("\\" in segment for segment in segments)
    ):
        raise ValueError("module_file_url")
    return f"{MOODLE_ORIGIN}{root}/pluginfile.php/{suffix}"


def _validate_mobile_tokens(webservice_token: str, private_token: str, course_id: int) -> None:
    if (
        _MOBILE_TOKEN.fullmatch(webservice_token) is None
        or _MOBILE_TOKEN.fullmatch(private_token) is None
        or type(course_id) is not int
        or not 1 <= course_id <= 2_147_483_647
    ):
        raise ValueError("invalid Moodle file request")


def _validate_mobile_service_token(webservice_token: str) -> None:
    if _MOBILE_TOKEN.fullmatch(webservice_token) is None:
        raise ValueError("invalid Moodle webservice token")


def _validate_mobile_file_request(
    webservice_token: str,
    private_token: str,
    course_id: int,
    source_id: int,
) -> None:
    _validate_mobile_tokens(webservice_token, private_token, course_id)
    if type(source_id) is not int or not 1 <= source_id <= 2_147_483_647:
        raise ValueError("invalid Moodle file request")


def _candidate_url(value: object, root: str, module: str, source_id: int) -> str:
    if value is None:
        return f"{MOODLE_ORIGIN}{root}/mod/{module}/view.php?id={source_id}"
    if not isinstance(value, str):
        raise ValueError("course_module_url_type")
    if len(value) > 2_048:
        raise ValueError("course_module_url_length")
    parsed = urlsplit(value)
    if parsed.scheme != "https":
        raise ValueError("course_module_url_scheme")
    if parsed.netloc != "virtual.ufmg.br":
        raise ValueError("course_module_url_authority")
    if parsed.path != f"{root}/mod/{module}/view.php":
        raise ValueError(f"course_module_url_path_{module}")
    if parsed.fragment:
        raise ValueError("course_module_url_fragment")
    try:
        query = parse_qs(parsed.query, strict_parsing=True)
    except ValueError:
        raise ValueError("course_module_url_query_format") from None
    if set(query) != {"id"}:
        raise ValueError("course_module_url_query_keys")
    if query["id"] != [str(source_id)]:
        raise ValueError("course_module_url_query_id")
    return value


def _candidate_relevance(title: str) -> str:
    normalized = "".join(
        character
        for character in unicodedata.normalize("NFKD", title).lower()
        if not unicodedata.combining(character)
    )
    if "plano de ensino" in normalized or "ementa" in normalized:
        return "teaching_plan"
    if "cronograma" in normalized or "calendario" in normalized:
        return "schedule"
    return "other"


def _require_identity_provider(url: str) -> None:
    parsed = urlsplit(url)
    if parsed.hostname == "sistemas.ufmg.br" and parsed.path == "/idp/login.jsp":
        raise UFMGReauthenticationRequired("UFMG reauthentication required")
    if (
        parsed.scheme != "https"
        or parsed.hostname != "sistemas.ufmg.br"
        or not parsed.path.startswith("/idp/")
    ):
        raise UFMGReauthenticationRequired("UFMG reauthentication required")


def _require_moodle_acs(url: str, root: str) -> None:
    parsed = urlsplit(url)
    allowed_paths = {
        "/samlsso",
        "/Shibboleth.sso/SAML2/POST",
        f"{root}/Shibboleth.sso/SAML2/POST",
    }
    if parsed.scheme == "https" and parsed.hostname == "virtual.ufmg.br":
        if parsed.path in allowed_paths:
            return
        if parsed.path.rstrip("/") in allowed_paths:
            raise InvalidMoodleResponse("sso_redirect_trailing_slash")
        if re.fullmatch(r"/20[2-9][0-9][12]/Shibboleth[.]sso/SAML2/POST", parsed.path):
            raise InvalidMoodleResponse("sso_redirect_term_mismatch")
        raise InvalidMoodleResponse("sso_redirect_path")
    if not parsed.scheme and not parsed.netloc:
        reason = (
            "sso_redirect_relative_known"
            if parsed.path in allowed_paths
            else "sso_redirect_relative_other"
        )
        raise InvalidMoodleResponse(reason)
    if parsed.scheme != "https":
        raise InvalidMoodleResponse("sso_redirect_scheme")
    raise InvalidMoodleResponse("sso_redirect_host")


def _require_moodle_page(url: str, root: str) -> None:
    parsed = urlsplit(url)
    if (
        parsed.scheme != "https"
        or parsed.hostname != "virtual.ufmg.br"
        or not parsed.path.startswith(f"{root}/")
    ):
        raise UFMGReauthenticationRequired("UFMG reauthentication required")


def _is_moodle_module(url: str, path: str) -> bool:
    parsed = urlsplit(url)
    return (
        parsed.scheme == "https"
        and parsed.hostname == "virtual.ufmg.br"
        and parsed.port is None
        and parsed.username is None
        and parsed.password is None
        and parsed.path == path
        and not parsed.fragment
    )


def _is_diario_url(value: object) -> bool:
    if not isinstance(value, str) or not value or len(value) > 8_192:
        return False
    parsed = urlsplit(value)
    return (
        parsed.scheme == "https"
        and parsed.hostname == "sistemas.ufmg.br"
        and parsed.port is None
        and parsed.username is None
        and parsed.password is None
        and parsed.path == "/diario/JasperServlet"
        and not parsed.fragment
    )


def _is_diario_launch_url(value: object) -> bool:
    if _is_diario_url(value):
        return True
    return _is_diario_request_url(value)


def _parse_diario_url_targets(payload: bytes) -> tuple[dict[int, str], int, int]:
    """Return Moodle URL-module links that point to official Diário plans."""

    if not payload or len(payload) > MAX_RESPONSE_BYTES:
        raise InvalidMoodleResponse("diario_url_response_size")
    try:
        decoded = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise InvalidMoodleResponse("diario_url_json") from None
    if not isinstance(decoded, dict) or "exception" in decoded or "error" in decoded:
        raise InvalidMoodleResponse("diario_url_response_shape")
    urls = decoded.get("urls")
    warnings = decoded.get("warnings", [])
    if not isinstance(urls, list) or len(urls) > MAX_CANDIDATES:
        raise InvalidMoodleResponse("diario_url_list_shape")
    if not isinstance(warnings, list) or len(warnings) > MAX_CANDIDATES:
        raise InvalidMoodleResponse("diario_url_warnings_shape")

    targets: dict[int, str] = {}
    conflicts: set[int] = set()
    for item in urls:
        if not isinstance(item, dict):
            raise InvalidMoodleResponse("diario_url_item_shape")
        module_id = item.get("coursemodule")
        external_url = item.get("externalurl")
        if type(module_id) is not int or not 1 <= module_id <= 2_147_483_647:
            continue
        if not isinstance(external_url, str) or not _is_diario_request_url(external_url):
            continue
        previous = targets.get(module_id)
        if previous is not None and previous != external_url:
            conflicts.add(module_id)
        else:
            targets[module_id] = external_url
    for module_id in conflicts:
        targets.pop(module_id, None)
    return targets, len(urls), len(warnings)


_GRADE_TEXT = re.compile(r"[^<>\x00-\x1f\x7f]{1,64}")


def _parse_course_grades(value: object) -> tuple[dict[int, str | None], int]:
    """Validate ``gradereport_overview_get_course_grades`` strictly."""

    if not isinstance(value, dict) or set(value) - {"grades", "warnings"}:
        raise InvalidMoodleResponse("course_grades_shape")
    grades = value.get("grades")
    warnings = value.get("warnings", [])
    if not isinstance(grades, list) or not isinstance(warnings, list):
        raise InvalidMoodleResponse("course_grades_shape")
    if len(grades) > MAX_CANDIDATES or len(warnings) > MAX_CANDIDATES:
        raise InvalidMoodleResponse("course_grades_limit")
    result: dict[int, str | None] = {}
    for item in grades:
        if not isinstance(item, dict):
            raise InvalidMoodleResponse("course_grades_item_shape")
        course_id = item.get("courseid")
        grade = item.get("grade")
        if type(course_id) is not int or not 1 <= course_id <= 2_147_483_647:
            raise InvalidMoodleResponse("course_grades_item_shape")
        if grade is not None and not isinstance(grade, str):
            raise InvalidMoodleResponse("course_grades_item_shape")
        normalized = _course_grade_text(grade)
        if course_id in result and result[course_id] != normalized:
            raise InvalidMoodleResponse("course_grades_conflict")
        result[course_id] = normalized
    return result, len(warnings)


def _course_grade_text(grade: str | None, *, reason: str = "course_grades_value") -> str | None:
    """Keep Moodle's displayed total; ``-``/empty means no published grade."""

    if grade is None:
        return None
    text = " ".join(html.unescape(grade).split())
    if text in {"", "-", "\u2013", "\u2014"}:
        return None
    if _GRADE_TEXT.fullmatch(text) is None:
        raise InvalidMoodleResponse(reason)
    return text


MAX_GRADE_ITEMS_PER_COURSE = 150
MAX_GRADE_ITEM_NAME = 255
MAX_GRADE_FEEDBACK = 1_000
_GRADE_ITEM_TYPE = re.compile(r"[a-z]{1,20}")
_GRADE_ITEM_MODULE = re.compile(r"[a-z][a-z0-9_]{0,39}")


def _parse_user_grade_items(
    value: object, *, course_id: int, user_id: int
) -> list[dict[str, object]]:
    """Keep only visible grade items, as displayed by Moodle, with bounded text."""

    if not isinstance(value, dict) or set(value) - {"usergrades", "warnings"}:
        raise InvalidMoodleResponse("grade_items_shape")
    user_grades = value.get("usergrades")
    if not isinstance(user_grades, list) or len(user_grades) != 1:
        raise InvalidMoodleResponse("grade_items_shape")
    report = user_grades[0]
    if not isinstance(report, dict):
        raise InvalidMoodleResponse("grade_items_shape")
    if report.get("courseid") != course_id or report.get("userid") != user_id:
        raise InvalidMoodleResponse("grade_items_owner")
    raw_items = report.get("gradeitems")
    if not isinstance(raw_items, list):
        raise InvalidMoodleResponse("grade_items_shape")
    items: list[dict[str, object]] = []
    seen: set[int] = set()
    for raw in raw_items:
        if not isinstance(raw, dict):
            raise InvalidMoodleResponse("grade_items_item_shape")
        hidden = raw.get("gradeishidden", False)
        if type(hidden) not in {bool, int}:
            raise InvalidMoodleResponse("grade_items_item_shape")
        if hidden:
            continue
        item_id = raw.get("id")
        item_type = raw.get("itemtype")
        module = raw.get("itemmodule")
        cmid = raw.get("cmid")
        graded_at = raw.get("gradedategraded")
        if (
            type(item_id) is not int
            or not 1 <= item_id <= 2_147_483_647
            or item_id in seen
            or not isinstance(item_type, str)
            or _GRADE_ITEM_TYPE.fullmatch(item_type) is None
            or (module is not None and not isinstance(module, str))
            or (cmid is not None and (type(cmid) is not int or not 1 <= cmid <= 2_147_483_647))
            or (graded_at is not None and (type(graded_at) is not int or graded_at < 0))
        ):
            raise InvalidMoodleResponse("grade_items_item_shape")
        if isinstance(module, str) and module and _GRADE_ITEM_MODULE.fullmatch(module) is None:
            raise InvalidMoodleResponse("grade_items_item_shape")
        seen.add(item_id)
        name = " ".join(plain_activity_text(raw.get("itemname")).split())
        feedback = " ".join(plain_activity_text(raw.get("feedback")).split())
        items.append(
            {
                "id": item_id,
                "type": item_type,
                "module": module or None,
                "cmid": cmid if item_type == "mod" else None,
                "name": name[:MAX_GRADE_ITEM_NAME] or None,
                "grade": _grade_item_text(raw.get("gradeformatted")),
                "range": _grade_item_text(raw.get("rangeformatted")),
                "percentage": _grade_item_text(raw.get("percentageformatted")),
                "feedback": feedback[:MAX_GRADE_FEEDBACK] or None,
                "graded_at": graded_at or None,
            }
        )
        if len(items) > MAX_GRADE_ITEMS_PER_COURSE:
            raise InvalidMoodleResponse("grade_items_limit")
    return items


def _grade_item_text(value: object) -> str | None:
    if value is not None and not isinstance(value, str):
        raise InvalidMoodleResponse("grade_items_item_shape")
    return _course_grade_text(value, reason="grade_items_value")


MAX_ANNOUNCEMENTS_PER_COURSE = 100
ANNOUNCEMENT_PAGE_SIZE = 50
MAX_ANNOUNCEMENT_SUBJECT = 255
MAX_ANNOUNCEMENT_AUTHOR = 255
MAX_ANNOUNCEMENT_TEXT = 4_000
_MAX_EPOCH = 4_102_444_800  # 2100-01-01T00:00:00Z
_FORUM_TYPE = re.compile(r"[a-z_]{1,40}")


def _moodle_int(value: object) -> bool:
    return type(value) is int and 1 <= value <= 2_147_483_647


def _parse_news_forums(
    value: object, *, course_ids: set[int]
) -> tuple[dict[int, list[tuple[int, int]]], int]:
    """Keep each requested course's ``news`` forums as (instance id, cmid) pairs."""

    if not isinstance(value, list):
        raise InvalidMoodleResponse("forums_shape")
    if len(value) > MAX_CANDIDATES:
        raise InvalidMoodleResponse("forums_limit")
    forums: dict[int, list[tuple[int, int]]] = {}
    seen: set[int] = set()
    for forum in value:
        if not isinstance(forum, dict):
            raise InvalidMoodleResponse("forums_item_shape")
        forum_type = forum.get("type")
        if not isinstance(forum_type, str) or _FORUM_TYPE.fullmatch(forum_type) is None:
            raise InvalidMoodleResponse("forums_item_shape")
        if forum_type != "news":
            continue
        forum_id = forum.get("id")
        cmid = forum.get("cmid")
        course_id = forum.get("course")
        if (
            not _moodle_int(forum_id)
            or not _moodle_int(cmid)
            or not _moodle_int(course_id)
            or forum_id in seen
        ):
            raise InvalidMoodleResponse("forums_item_shape")
        if course_id not in course_ids:
            raise InvalidMoodleResponse("forums_course")
        seen.add(cast(int, forum_id))
        forums.setdefault(cast(int, course_id), []).append((cast(int, forum_id), cast(int, cmid)))
    return forums, len(value)


def _parse_forum_discussions(
    value: object, *, course_id: int, forum_id: int, cmid: int, root: str
) -> list[dict[str, object]]:
    """Validate one ``mod_forum_get_forum_discussions`` page into bounded announcements.

    Per-user state such as ``numunread`` is deliberately not kept.
    """

    if not isinstance(value, dict) or set(value) - {"discussions", "warnings"}:
        raise InvalidMoodleResponse("discussions_shape")
    discussions = value.get("discussions")
    if not isinstance(discussions, list) or not isinstance(value.get("warnings", []), list):
        raise InvalidMoodleResponse("discussions_shape")
    if len(discussions) > ANNOUNCEMENT_PAGE_SIZE:
        raise InvalidMoodleResponse("discussions_limit")
    announcements: list[dict[str, object]] = []
    for raw in discussions:
        if not isinstance(raw, dict):
            raise InvalidMoodleResponse("discussions_item_shape")
        discussion_id = raw.get("discussion")
        post_id = raw.get("id")
        created = raw.get("created")
        modified = raw.get("modified")
        subject = raw.get("subject")
        name = raw.get("name")
        author = raw.get("userfullname")
        pinned = raw.get("pinned", False)
        if (
            not _moodle_int(discussion_id)
            or not _moodle_int(post_id)
            or any(
                type(stamp) is not int or not 0 <= stamp <= _MAX_EPOCH
                for stamp in (created, modified)
            )
            or (subject is not None and not isinstance(subject, str))
            or (name is not None and not isinstance(name, str))
            or (author is not None and not isinstance(author, str))
            or type(pinned) not in {bool, int}
            or (raw.get("message") is not None and not isinstance(raw.get("message"), str))
        ):
            raise InvalidMoodleResponse("discussions_item_shape")
        title = _announcement_line(subject) or _announcement_line(name)
        text = " ".join(plain_activity_text(raw.get("message")).split())
        announcements.append(
            {
                "discussion_id": discussion_id,
                "post_id": post_id,
                "forum_id": forum_id,
                "cmid": cmid,
                "moodle_course_id": course_id,
                "subject": title[:MAX_ANNOUNCEMENT_SUBJECT] or None,
                "author": _announcement_line(author)[:MAX_ANNOUNCEMENT_AUTHOR] or None,
                "created": created,
                "modified": modified,
                "pinned": bool(pinned),
                "has_attachment": _has_attachment(raw.get("attachment")),
                "text": text[:MAX_ANNOUNCEMENT_TEXT],
                "url": f"{root}/mod/forum/discuss.php?d={discussion_id}",
            }
        )
    return announcements


def _announcement_line(value: str | None) -> str:
    return " ".join(html.unescape(value or "").split())


def _has_attachment(value: object) -> bool:
    if value is None or type(value) is bool:
        return bool(value)
    if type(value) is int:
        return value != 0
    if isinstance(value, str):
        return value not in {"", "0"}
    raise InvalidMoodleResponse("discussions_item_shape")


def announcement_order(announcement: Mapping[str, object]) -> tuple[bool, int, int]:
    """Pinned first, then the most recently modified, then the newest discussion."""

    return (
        not announcement["pinned"],
        -cast(int, announcement["modified"]),
        -cast(int, announcement["discussion_id"]),
    )


MAX_INBOX_CONVERSATIONS = 200
INBOX_PAGE_SIZE = 51
MAX_INBOX_NAME = 255
MAX_INBOX_MESSAGE_TEXT = 500
MAX_INBOX_UNREAD = 10_000
_CONVERSATION_TYPES: Final = {1: "individual", 2: "group", 3: "self"}


def _parse_message_conversations(
    value: object, *, user_id: int, root: str
) -> tuple[int, list[dict[str, object]]]:
    """Validate one ``core_message_get_conversations`` page.

    Returns the number of conversations Moodle sent (for paging) and the kept
    ones.  Self conversations are skipped; profile images, member ids and
    contact state are never kept.
    """

    if not isinstance(value, dict) or set(value) - {"conversations", "warnings"}:
        raise InvalidMoodleResponse("conversations_shape")
    conversations = value.get("conversations")
    if not isinstance(conversations, list) or not isinstance(value.get("warnings", []), list):
        raise InvalidMoodleResponse("conversations_shape")
    if len(conversations) > INBOX_PAGE_SIZE:
        raise InvalidMoodleResponse("conversations_limit")
    kept: list[dict[str, object]] = []
    for raw in conversations:
        if not isinstance(raw, dict):
            raise InvalidMoodleResponse("conversations_item_shape")
        conversation_id = raw.get("id")
        kind = raw.get("type")
        name = raw.get("name")
        unread = raw.get("unreadcount")
        favourite = raw.get("isfavourite", False)
        muted = raw.get("ismuted", False)
        members = raw.get("members", [])
        messages = raw.get("messages", [])
        if (
            not _moodle_int(conversation_id)
            or type(kind) is not int
            or kind not in _CONVERSATION_TYPES
            or (name is not None and not isinstance(name, str))
            or (
                unread is not None
                and (type(unread) is not int or not 0 <= unread <= MAX_INBOX_UNREAD)
            )
            or not _moodle_flag(favourite)
            or not _moodle_flag(muted)
            or not isinstance(members, list)
            or not isinstance(messages, list)
            or any(not isinstance(member, dict) for member in members)
        ):
            raise InvalidMoodleResponse("conversations_item_shape")
        conversation_type = _CONVERSATION_TYPES[kind]
        if conversation_type == "self":
            continue
        if conversation_type == "individual":
            fullname = members[0].get("fullname") if members else None
            if fullname is not None and not isinstance(fullname, str):
                raise InvalidMoodleResponse("conversations_item_shape")
            title = _announcement_line(fullname)
        else:
            title = _announcement_line(name)
        kept.append(
            {
                "conversation_id": conversation_id,
                "type": conversation_type,
                "name": title[:MAX_INBOX_NAME] or None,
                "unread_count": unread or 0,
                "favourite": bool(favourite),
                "muted": bool(muted),
                "last_message": _last_message(messages, user_id=user_id),
                "url": f"{root}/message/index.php?convid={conversation_id}",
            }
        )
    return len(conversations), kept


def _moodle_flag(value: object) -> bool:
    return type(value) is bool or (type(value) is int and value in {0, 1})


def _last_message(messages: list[object], *, user_id: int) -> dict[str, object] | None:
    """The newest message of a conversation as bounded plain text, if any."""

    if not messages:
        return None
    latest = messages[0]
    if not isinstance(latest, dict):
        raise InvalidMoodleResponse("conversations_message_shape")
    message_id = latest.get("id")
    sent = latest.get("timecreated")
    sender = latest.get("useridfrom")
    text = latest.get("text")
    if (
        not _moodle_int(message_id)
        or type(sent) is not int
        or not 0 <= sent <= _MAX_EPOCH
        or type(sender) is not int
        or (text is not None and not isinstance(text, str))
    ):
        raise InvalidMoodleResponse("conversations_message_shape")
    return {
        "message_id": message_id,
        "text": " ".join(plain_activity_text(text).split())[:MAX_INBOX_MESSAGE_TEXT],
        "time": sent,
        "from_me": sender == user_id,
    }


def conversation_order(conversation: Mapping[str, object]) -> tuple[int, int]:
    """Newest last message first; conversations without messages last."""

    last = conversation["last_message"]
    sent = cast(int, last["time"]) if isinstance(last, dict) else -1
    return (-sent, -cast(int, conversation["conversation_id"]))


def _is_diario_request_url(value: object) -> bool:
    if not isinstance(value, str) or not value or len(value) > 8_192:
        return False
    parsed = urlsplit(value)
    if (
        parsed.scheme != "https"
        or parsed.hostname != "sistemas.ufmg.br"
        or parsed.port is not None
        or parsed.username is not None
        or parsed.password is not None
        or parsed.path != ("/diario/planoAula/relatorio/solicitar/solicitarRelatorioPlanoEnsino.do")
        or parsed.fragment
    ):
        return False
    try:
        query = parse_qs(parsed.query, keep_blank_values=True, strict_parsing=True)
    except ValueError:
        return False
    patterns = {
        "plt": r"[0-9]{5}",
        "oft": r"[0-9]{1,12}",
        "tac": r"[A-Za-z0-9_-]{1,16}",
        "aac": r"[A-Za-z0-9_.-]{1,32}",
        "trm": r"[A-Za-z0-9_.-]{1,32}",
    }
    return query.keys() == patterns.keys() and all(
        len(query[name]) == 1 and re.fullmatch(pattern, query[name][0]) is not None
        for name, pattern in patterns.items()
    )


def _diario_transition_target(body: bytes, source_url: str) -> str:
    markup = _decode_diario_html(body, reason="diario_transition_encoding")
    targets: set[str] = set()
    for raw in re.findall(r"""["']([^"']{1,8192})["']""", markup):
        candidate = urljoin(source_url, raw)
        if _is_diario_url(candidate):
            targets.add(candidate)
    if len(targets) != 1:
        reason = "diario_transition_targets" if targets else "diario_transition_target"
        raise InvalidMoodleResponse(reason)
    return next(iter(targets))


def _decode_diario_html(body: bytes, *, reason: str) -> str:
    """Decode HTML emitted by the legacy Diário application."""

    for encoding in ("utf-8", "windows-1252"):
        try:
            return body.decode(encoding)
        except UnicodeDecodeError:
            continue
    raise InvalidMoodleResponse(reason)


class _DiarioReportParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self._parts: list[str] = []

    def handle_data(self, data: str) -> None:
        self._parts.append(data)

    def is_plan(self) -> bool:
        raw_text = " ".join(" ".join(self._parts).split()).casefold()
        text = "".join(
            character
            for character in unicodedata.normalize("NFKD", raw_text)
            if not unicodedata.combining(character)
        )
        required = (
            "universidade federal de minas gerais",
            "plano de ensino",
            "periodo:",
            "atividade:",
        )
        return all(marker in text for marker in required) and (
            "cronograma" in text or "avaliacoes" in text
        )


def _require_diario_document(url: str, content_type: str, body: bytes) -> str:
    if content_type == "application/pdf":
        _require_diario_pdf(url, content_type, body)
        return "pdf"
    parsed = urlsplit(url)
    if parsed.hostname == "sistemas.ufmg.br" and parsed.path == "/idp/login.jsp":
        raise UFMGReauthenticationRequired("UFMG reauthentication required")
    if not _is_diario_url(url):
        raise InvalidMoodleResponse("diario_response_url")
    if content_type != "text/html":
        raise InvalidMoodleResponse("diario_response_type")
    parser = _DiarioReportParser()
    parser.feed(_decode_diario_html(body, reason="diario_response_encoding"))
    if not parser.is_plan():
        raise InvalidMoodleResponse("diario_response_html")
    return "html"


def _require_diario_pdf(url: str, content_type: str, body: bytes) -> None:
    parsed = urlsplit(url)
    if parsed.hostname == "sistemas.ufmg.br" and parsed.path == "/idp/login.jsp":
        raise UFMGReauthenticationRequired("UFMG reauthentication required")
    if not _is_diario_url(url):
        raise InvalidMoodleResponse("diario_response_url")
    if content_type != "application/pdf":
        raise InvalidMoodleResponse("diario_response_type")
    if len(body) < 9 or not body.startswith(b"%PDF-") or b"%%EOF" not in body[-1_024:]:
        raise InvalidMoodleResponse("diario_response_pdf")


def _require_ajax(url: str, content_type: str, ajax_path: str) -> None:
    parsed = urlsplit(url)
    if parsed.scheme != "https" or parsed.hostname != "virtual.ufmg.br" or parsed.path != ajax_path:
        raise UFMGReauthenticationRequired("UFMG reauthentication required")
    if content_type != "application/json":
        raise InvalidMoodleResponse("ajax_content_type")


def _mobile_tokens(callback: str, root: str, passport: str) -> tuple[str, str | None]:
    prefix = "moodlemobile://token="
    if not callback.startswith(prefix):
        raise InvalidMoodleResponse("mobile_callback_origin")
    try:
        decoded = b64decode(callback.removeprefix(prefix), validate=True).decode("utf-8")
    except (UnicodeDecodeError, ValueError):
        raise InvalidMoodleResponse("mobile_callback_encoding") from None
    parts = decoded.split(":::")
    if len(parts) not in {2, 3}:
        raise InvalidMoodleResponse("mobile_callback_shape")
    expected_site = md5(f"{MOODLE_ORIGIN}{root}{passport}".encode()).hexdigest()
    if parts[0] != expected_site:
        raise InvalidMoodleResponse("mobile_callback_site")
    if _MOBILE_TOKEN.fullmatch(parts[1]) is None:
        raise InvalidMoodleResponse("mobile_webservice_token")
    private_token = parts[2] if len(parts) == 3 else None
    if private_token is not None and _MOBILE_TOKEN.fullmatch(private_token) is None:
        raise InvalidMoodleResponse("mobile_private_token")
    return parts[1], private_token


def _require_json_endpoint(url: str, content_type: str, path: str) -> None:
    parsed = urlsplit(url)
    if parsed.scheme != "https" or parsed.hostname != "virtual.ufmg.br" or parsed.path != path:
        raise InvalidMoodleResponse("site_info_redirect")
    if content_type != "application/json":
        raise InvalidMoodleResponse("site_info_content_type")


def _moodle_root(term: str) -> str:
    if re.fullmatch(r"20[2-9][0-9]-[12]", term) is None:
        raise ValueError("invalid Moodle term")
    return f"/{term.replace('-', '')}"


def _token_digest(token: str) -> bytes:
    """Session-scoped cache key component; never logged or persisted."""
    return sha256(token.encode()).digest()


def _ltpa_cookie(token: str) -> Cookie:
    return Cookie(
        version=0,
        name="LtpaToken2",
        value=token,
        port=None,
        port_specified=False,
        domain=".sistemas.ufmg.br",
        domain_specified=True,
        domain_initial_dot=True,
        path="/",
        path_specified=True,
        secure=True,
        expires=None,
        discard=True,
        comment=None,
        comment_url=None,
        rest={"HttpOnly": "true"},
        rfc2109=False,
    )


def _ltpa_cookie_placeholder() -> Cookie:
    return _ltpa_cookie("placeholder")
