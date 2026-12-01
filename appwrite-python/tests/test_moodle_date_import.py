from dataclasses import dataclass, replace
from typing import Any

import pytest

from moodle_date_import import MoodleDateImportService, _fetch_window, _matches, _term_months
from moodle_structured_dates import InvalidMoodleResponse, MoodleUnavailable
from moodle_token_store import (
    MoodleAuthorizationRequired,
    MoodleTokens,
    MoodleTokenStoreUnavailable,
)
from ufmg_session_store import UFMGReauthenticationRequired


@dataclass
class _Session:
    token: str = "private-token"


class _Sessions:
    def __init__(self, session: _Session | None | object = ...) -> None:
        self.session = _Session() if session is ... else session
        self.deleted = False

    def load(self, user_id: str, *, now: int) -> _Session | None:
        assert user_id == "user"
        assert now == 123
        return self.session

    def delete(self, user_id: str) -> None:
        assert user_id == "user"
        self.deleted = True


class _Courses:
    def list_courses(self) -> list[dict[str, Any]]:
        return [
            {
                "id": "dcc203",
                "code": "DCC203",
                "name": "Programação Orientada a Objetos",
                "term": "2026-2",
                "starts_on": "2026-07-01T00:00:00Z",
                "ends_on": "2026-12-31T00:00:00Z",
            },
            {
                "id": "la631",
                "code": "LA631",
                "name": "Língua Alemã I",
                "term": "2026-2",
                "starts_on": "2026-07-01T00:00:00Z",
                "ends_on": "2026-12-31T00:00:00Z",
            },
        ]


class _Client:
    def __init__(self, events: list[dict[str, str]] | Exception) -> None:
        self.events = events
        self.months: list[tuple[int, int]] = []
        self.terms: list[str] = []

    def fetch(
        self, token: str, *, term: str, months: list[tuple[int, int]]
    ) -> list[dict[str, str]]:
        assert token == "private-token"
        self.terms.append(term)
        self.months = months
        if isinstance(self.events, Exception):
            raise self.events
        return self.events


class _Tokens:
    def __init__(self, value: MoodleTokens | None, error: Exception | None = None) -> None:
        self.value = value
        self.error = error
        self.deleted = False

    def load(self, user_id: str, *, now: int) -> MoodleTokens | None:
        assert user_id == "user"
        assert now == 123
        if self.error is not None:
            raise self.error
        return self.value

    def delete(self, user_id: str) -> None:
        assert user_id == "user"
        self.deleted = True
        self.value = None

    def delete_if_webservice_token_matches(self, user_id: str, rejected_token: str) -> bool:
        assert user_id == "user"
        if self.value is None or self.value.webservice_token != rejected_token:
            return False
        self.deleted = True
        self.value = None
        return True


def _tokens() -> MoodleTokens:
    return MoodleTokens(
        webservice_token="W" * 32,
        private_token="P" * 32,
        term="2026-2",
        first_seen_at=1,
        expires_at=10_000,
    )


class _Dates:
    def __init__(self) -> None:
        self.imports: list[tuple[str, list[dict[str, object]]]] = []
        self.covered: list[object] = []

    def import_moodle_dates(
        self,
        course_id: str,
        events: list[dict[str, object]],
        *,
        complete: bool = False,
        covered_months=None,
    ) -> dict[str, int]:
        self.imports.append((course_id, events))
        self.covered.append(covered_months)
        return {"total": len(events), "created": len(events), "updated": 0, "unchanged": 0}


def _event(**changes: str) -> dict[str, str]:
    return {
        "source_id": "910",
        "title": "Trabalho prático",
        "due_at": "2026-10-22T23:00:00Z",
        "moodle_course_id": "3701",
        "course_shortname": "DCC203 - POO",
        "course_fullname": "Programação Orientada a Objetos",
        "kind": "assignment",
        **changes,
    }


def test_import_matches_local_courses_and_reports_unmatched_events() -> None:
    sessions = _Sessions()
    client = _Client(
        [
            _event(),
            _event(source_id="911", course_shortname="Alemão LA631", kind="event"),
            _event(source_id="912", course_shortname="Curso sem código"),
        ]
    )
    dates = _Dates()
    service = MoodleDateImportService(sessions, client, _Courses(), dates)

    result = service.import_dates("user", now=123)

    assert client.months == [
        (2026, 7),
        (2026, 8),
        (2026, 9),
        (2026, 10),
        (2026, 11),
        (2026, 12),
    ]
    assert client.terms == ["2026-2"]
    assert [
        (course, [event["source_id"] for event in events]) for course, events in dates.imports
    ] == [
        ("dcc203", ["910"]),
        ("la631", ["911"]),
    ]
    assert {
        key: result[key]
        for key in ("total", "matched", "unmatched", "created", "updated", "unchanged")
    } == {
        "total": 3,
        "matched": 2,
        "unmatched": 1,
        "created": 2,
        "updated": 0,
        "unchanged": 0,
    }


def test_import_uses_saved_moodle_token_without_loading_ufmg_session() -> None:
    class Client(_Client):
        def fetch_with_webservice_token(
            self, token: str, *, term: str, months: list[tuple[int, int]]
        ) -> list[dict[str, str]]:
            assert token == "W" * 32
            assert term == "2026-2"
            self.months = months
            return [_event()]

    dates = _Dates()
    service = MoodleDateImportService(
        _Sessions(None),
        Client([]),
        _Courses(),
        dates,
        tokens=_Tokens(_tokens()),
    )
    result = service.import_dates("user", now=123)
    assert result["matched"] == 1
    assert [
        (course, [event["source_id"] for event in events]) for course, events in dates.imports
    ] == [("dcc203", ["910"]), ("la631", [])]


def test_import_removes_rejected_mobile_token_and_falls_back_to_ufmg_session() -> None:
    class Client(_Client):
        def fetch_with_webservice_token(
            self, token: str, *, term: str, months: list[tuple[int, int]]
        ) -> list[dict[str, str]]:
            raise MoodleAuthorizationRequired("Moodle authorization required")

    tokens = _Tokens(_tokens())
    dates = _Dates()
    result = MoodleDateImportService(
        _Sessions(), Client([_event()]), _Courses(), dates, tokens=tokens
    ).import_dates("user", now=123)
    assert result["matched"] == 1
    assert tokens.deleted is True


@pytest.mark.parametrize("failure", [InvalidMoodleResponse(), MoodleUnavailable()])
def test_import_falls_back_when_mobile_calendar_is_unavailable(failure: Exception) -> None:
    class Client(_Client):
        def fetch_with_webservice_token(self, token: str, *, term: str, months):
            raise failure

    result = MoodleDateImportService(
        _Sessions(), Client([_event()]), _Courses(), _Dates(), tokens=_Tokens(_tokens())
    ).import_dates("user", now=123)
    assert result["matched"] == 1


@pytest.mark.parametrize(
    "token_error", [MoodleAuthorizationRequired(), MoodleTokenStoreUnavailable()]
)
def test_import_falls_back_when_token_store_cannot_load(token_error: Exception) -> None:
    result = MoodleDateImportService(
        _Sessions(), _Client([_event()]), _Courses(), _Dates(), tokens=_Tokens(None, token_error)
    ).import_dates("user", now=123)
    assert result["matched"] == 1


def test_import_falls_back_when_saved_token_is_for_another_term() -> None:
    result = MoodleDateImportService(
        _Sessions(),
        _Client([_event()]),
        _Courses(),
        _Dates(),
        tokens=_Tokens(replace(_tokens(), term="2026-1")),
    ).import_dates("user", now=123)
    assert result["matched"] == 1


def test_import_falls_back_when_client_lacks_webservice_endpoint() -> None:
    result = MoodleDateImportService(
        _Sessions(), _Client([_event()]), _Courses(), _Dates(), tokens=_Tokens(_tokens())
    ).import_dates("user", now=123)
    assert result["matched"] == 1


def test_import_persists_independent_course_dates_with_bounded_workers() -> None:
    dates = _Dates()
    service = MoodleDateImportService(
        _Sessions(),
        _Client(
            [
                _event(),
                _event(source_id="911", course_shortname="Alemão LA631", kind="event"),
            ]
        ),
        _Courses(),
        dates,
        persistence_workers=2,
    )

    result = service.import_dates("user", now=123)

    assert result["matched"] == 2
    assert result["created"] == 2
    assert {course_id for course_id, _ in dates.imports} == {"dcc203", "la631"}


def test_import_rejects_invalid_persistence_worker_count() -> None:
    with pytest.raises(ValueError, match="date persistence concurrency"):
        MoodleDateImportService(
            _Sessions(), _Client([]), _Courses(), _Dates(), persistence_workers=0
        )


def test_import_does_not_guess_when_two_codes_match() -> None:
    dates = _Dates()
    service = MoodleDateImportService(
        _Sessions(),
        _Client([_event(course_shortname="DCC203 com LA631")]),
        _Courses(),
        dates,
    )

    result = service.import_dates("user", now=123)

    assert not any(events for _, events in dates.imports)
    assert result["unmatched"] == 1


def test_import_requires_a_saved_session_and_deletes_rejected_session() -> None:
    with pytest.raises(UFMGReauthenticationRequired):
        MoodleDateImportService(_Sessions(None), _Client([]), _Courses(), _Dates()).import_dates(
            "user", now=123
        )

    sessions = _Sessions()
    service = MoodleDateImportService(
        sessions,
        _Client(UFMGReauthenticationRequired()),
        _Courses(),
        _Dates(),
    )
    with pytest.raises(UFMGReauthenticationRequired):
        service.import_dates("user", now=123)
    assert sessions.deleted is True


def test_import_uses_term_fallback_and_rejects_an_unbounded_range() -> None:
    class Courses:
        def list_courses(self) -> list[dict[str, Any]]:
            return [
                {
                    "id": "x",
                    "code": "ABC1",
                    "name": "X",
                    "term": "2026-2",
                    "starts_on": None,
                    "ends_on": None,
                }
            ]

    client = _Client([])
    service = MoodleDateImportService(_Sessions(), client, Courses(), _Dates())
    service.import_dates("user", now=123)
    assert client.months == [(2026, month) for month in range(7, 13)]

    class TooMany:
        def list_courses(self) -> list[dict[str, Any]]:
            return [
                {
                    "id": str(year),
                    "code": f"ABC{year}",
                    "name": "X",
                    "term": f"{year}-1",
                    "starts_on": None,
                    "ends_on": None,
                }
                for year in (2024, 2025, 2026)
            ]

    with pytest.raises(ValueError):
        MoodleDateImportService(_Sessions(), _Client([]), TooMany(), _Dates()).import_dates(
            "user", now=123
        )


def test_matcher_rejects_missing_course_code() -> None:
    assert _matches(_event(), {"code": None}) is False


def test_import_rejects_a_course_with_an_invalid_term() -> None:
    class Courses:
        def list_courses(self) -> list[dict[str, Any]]:
            return [{"id": "x", "code": "ABC1", "term": "invalid"}]

    with pytest.raises(ValueError):
        MoodleDateImportService(_Sessions(), _Client([]), Courses(), _Dates()).import_dates(
            "user", now=123
        )


def test_term_calendar_covers_all_six_months_without_the_lesson_range() -> None:
    assert _term_months("2026-1") == [(2026, month) for month in range(1, 7)]
    assert _term_months("2026-2") == [(2026, month) for month in range(7, 13)]


def test_same_code_in_another_term_does_not_make_the_event_ambiguous() -> None:
    class Courses:
        def list_courses(self) -> list[dict[str, Any]]:
            return [
                dict(_Courses().list_courses()[0], id="past", term="2026-1"),
                _Courses().list_courses()[0],
            ]

    class Client(_Client):
        def fetch(
            self, token: str, *, term: str, months: list[tuple[int, int]]
        ) -> list[dict[str, str]]:
            return [_event()] if term == "2026-2" else []

    dates = _Dates()
    result = MoodleDateImportService(_Sessions(), Client([]), Courses(), dates).import_dates(
        "user", now=123
    )
    assert result["matched"] == 1
    assert [(course, len(events)) for course, events in dates.imports if events] == [("dcc203", 1)]


def test_persistence_failure_in_one_course_does_not_abort_the_other() -> None:
    class Dates(_Dates):
        def import_moodle_dates(
            self,
            course_id: str,
            events: list[dict[str, object]],
            *,
            complete: bool = False,
            covered_months=None,
        ) -> dict[str, int]:
            if course_id == "dcc203":
                raise OSError("synthetic persistence outage")
            return super().import_moodle_dates(course_id, events)

    dates = Dates()
    result = MoodleDateImportService(
        _Sessions(),
        _Client([_event(), _event(source_id="911", course_shortname="LA631")]),
        _Courses(),
        dates,
    ).import_dates("user", now=123)
    assert dates.imports[0][0] == "la631"
    assert result["created"] == 1


def test_failed_term_never_clears_its_courses_and_other_term_continues() -> None:
    from moodle_structured_dates import MoodleUnavailable

    class Courses:
        def list_courses(self):
            return [
                dict(_Courses().list_courses()[0], id="past", term="2026-1"),
                _Courses().list_courses()[0],
            ]

    class Client(_Client):
        def fetch(self, token, *, term, months):
            if term == "2026-1":
                raise MoodleUnavailable("temporary outage")
            return [_event()]

    dates = _Dates()
    logs = []
    result = MoodleDateImportService(
        _Sessions(),
        Client([]),
        Courses(),
        dates,
        telemetry=lambda event, fields: logs.append((event, fields)),
    ).import_dates("user", now=123)
    assert [course for course, _ in dates.imports] == ["dcc203"]
    assert result["created"] == 1
    assert result["failed_courses"][0]["stage"] == "calendar_fetch"
    failed = next(fields for event, fields in logs if event == "academic_sync_stage_failed")
    assert failed["term"] == "2026-1"
    assert failed["stage"] == "moodle_term_calendar"


def test_persisted_failures_report_exact_course_and_logging_failure_is_not_fatal() -> None:
    class Dates(_Dates):
        def import_moodle_dates(self, course_id, events, *, complete=False, covered_months=None):
            if course_id == "dcc203":
                raise OSError("store failed")
            return {"created": 0, "updated": 0, "unchanged": 0, "removed": 1}

    logs = []

    def telemetry(event, fields):
        logs.append((event, fields))
        raise RuntimeError("logger offline")

    result = MoodleDateImportService(
        _Sessions(), _Client([_event()]), _Courses(), Dates(), telemetry=telemetry
    ).import_dates("user", now=123)
    assert result["failed"] == 1
    assert result["removed"] == 1
    assert result["failed_courses"][0]["course_code"] == "DCC203"
    assert any(
        event == "academic_sync_stage_failed" and fields["course_id"] == "dcc203"
        for event, fields in logs
    )


def test_global_event_limit_is_checked_before_any_persistence() -> None:
    from moodle_structured_dates import InvalidMoodleResponse

    dates = _Dates()
    with pytest.raises(InvalidMoodleResponse) as rejected:
        MoodleDateImportService(
            _Sessions(), _Client([_event(source_id=str(i)) for i in range(501)]), _Courses(), dates
        ).import_dates("user", now=123)
    assert rejected.value.reason == "calendar_event_limit"
    assert not dates.imports


def test_complete_calendar_covers_the_semester_even_when_lessons_end_earlier() -> None:
    class Courses:
        def list_courses(self):
            return [
                {
                    "id": "x",
                    "code": "DCC203",
                    "term": "2026-2",
                    "starts_on": "2026-10-01T00:00:00Z",
                    "ends_on": "2026-10-31T00:00:00Z",
                }
            ]

    class Dates(_Dates):
        def import_moodle_dates(self, course_id, events, *, complete=False, covered_months=None):
            assert complete is True
            assert covered_months == [(2026, month) for month in range(7, 13)]
            return super().import_moodle_dates(course_id, events)

    client = _Client([])
    MoodleDateImportService(_Sessions(), client, Courses(), Dates()).import_dates("user", now=123)
    assert client.months == [(2026, month) for month in range(7, 13)]


class _CalendarState:
    def __init__(self, state: dict | None = None) -> None:
        self.state = state if state is not None else {}
        self.loads: list[str] = []
        self.saved: list[tuple[str, int, list[tuple[int, int]]]] = []

    def load(self, term: str) -> dict[str, Any]:
        self.loads.append(term)
        return self.state

    def save(self, term: str, *, fetched_at: int, months: list[tuple[int, int]]) -> None:
        self.saved.append((term, fetched_at, list(months)))


def _ts(year: int, month: int, day: int = 15) -> int:
    from datetime import UTC, datetime

    return int(datetime(year, month, day, 12, tzinfo=UTC).timestamp())


def test_fetch_window_returns_the_full_term_without_a_checkpoint() -> None:
    assert _fetch_window("2026-2", None) == [(2026, month) for month in range(7, 13)]
    assert _fetch_window("2026-1", None) == [(2026, month) for month in range(1, 7)]


def test_fetch_window_ignores_non_positive_checkpoints() -> None:
    assert _fetch_window("2026-2", 0) == [(2026, month) for month in range(7, 13)]
    assert _fetch_window("2026-2", -10) == [(2026, month) for month in range(7, 13)]


def test_fetch_window_shrinks_to_recent_months_with_one_month_overlap() -> None:
    window = _fetch_window("2026-2", _ts(2026, 11, 17))
    assert window == [(2026, 10), (2026, 11), (2026, 12)]


def test_fetch_window_before_the_term_returns_the_full_term() -> None:
    assert _fetch_window("2026-2", _ts(2026, 1, 10)) == [(2026, month) for month in range(7, 13)]


def test_fetch_window_crosses_the_year_boundary() -> None:
    assert _fetch_window("2026-2", _ts(2027, 1, 10)) == [(2026, 12)]
    assert _fetch_window("2026-2", _ts(2027, 3, 1)) == []


def test_import_uses_the_incremental_window_and_persists_the_checkpoint() -> None:
    state = _CalendarState({"last_fetched_at": _ts(2026, 11, 17), "months": [[2026, 10]]})
    client = _Client([_event()])
    dates = _Dates()
    service = MoodleDateImportService(_Sessions(), client, _Courses(), dates, calendar_state=state)

    result = service.import_dates("user", now=123)

    expected_window = [(2026, 10), (2026, 11), (2026, 12)]
    assert client.months == expected_window
    assert state.loads == ["2026-2"]
    assert state.saved == [("2026-2", 123, expected_window)]
    assert dates.covered == [expected_window, expected_window]
    assert result["matched"] == 1


def test_import_without_checkpoint_fetches_the_full_term_and_saves_it() -> None:
    state = _CalendarState()
    client = _Client([_event()])
    dates = _Dates()
    service = MoodleDateImportService(_Sessions(), client, _Courses(), dates, calendar_state=state)

    service.import_dates("user", now=123)

    full = [(2026, month) for month in range(7, 13)]
    assert client.months == full
    assert state.saved == [("2026-2", 123, full)]
    assert dates.covered == [full, full]


def test_import_treats_an_invalid_checkpoint_as_a_full_refetch() -> None:
    for bad in (0, -5, "1763424000", None):
        state = _CalendarState({"last_fetched_at": bad, "months": []})
        client = _Client([])
        service = MoodleDateImportService(
            _Sessions(), client, _Courses(), _Dates(), calendar_state=state
        )
        service.import_dates("user", now=123)
        assert client.months == [(2026, month) for month in range(7, 13)]


def test_import_skips_the_fetch_when_the_window_is_empty_but_keeps_the_term() -> None:
    state = _CalendarState({"last_fetched_at": _ts(2027, 3, 1), "months": [[2026, 12]]})
    client = _Client([_event()])
    dates = _Dates()
    service = MoodleDateImportService(_Sessions(), client, _Courses(), dates, calendar_state=state)

    result = service.import_dates("user", now=123)

    assert client.terms == []
    assert state.saved == []
    assert dates.covered == [[], []]
    assert result["total"] == 0


def test_import_emits_calendar_kind_histogram_with_deduped_source_ids() -> None:
    logs: list[tuple[str, dict[str, object]]] = []
    client = _Client(
        [
            _event(),
            _event(source_id="911", course_shortname="Alemão LA631", kind="event"),
            _event(source_id="912", kind="quiz", course_shortname="Curso sem código"),
            _event(source_id="912", kind="quiz", course_shortname="Curso sem código"),
        ]
    )
    service = MoodleDateImportService(
        _Sessions(), client, _Courses(), _Dates(), telemetry=lambda e, f: logs.append((e, dict(f)))
    )

    result = service.import_dates("user", now=123)

    kinds = next(fields for event, fields in logs if event == "moodle_calendar_event_kinds")
    assert kinds["kinds"] == {"assignment": 1, "quiz": 2, "event": 1}
    assert kinds["total"] == 4
    assert kinds["matched"] == 2
    assert kinds["unmatched"] == 2
    assert kinds["unique_source_ids"] == 3
    assert kinds["term_count"] == 1
    assert kinds["consumer"] == "academic_dates_and_agenda"
    assert result["unmatched"] == 2
