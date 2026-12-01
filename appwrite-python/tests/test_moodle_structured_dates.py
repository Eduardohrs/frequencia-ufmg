import json
import time
from base64 import b64decode, b64encode
from concurrent.futures import ThreadPoolExecutor
from email.message import Message
from hashlib import md5
from threading import Lock
from types import MethodType
from typing import Any
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlsplit
from urllib.request import Request

import pytest

import moodle_structured_dates as module
from moodle_structured_dates import (
    DiarioPlanProbe,
    InvalidMoodleResponse,
    MoodleMobileAuthorization,
    MoodleStructuredDatesClient,
    MoodleUnavailable,
    _candidate_relevance,
    _candidate_url,
    _course_matches,
    _diario_transition_target,
    _DiarioFormParser,
    _event,
    _is_diario_launch_url,
    _is_diario_url,
    _is_metaturma,
    _is_moodle_module,
    _mobile_tokens,
    _module_attachments_present,
    _module_description_present,
    _parse_activity_module_bulk,
    _parse_activity_updates,
    _parse_assignment_submissions_bulk,
    _parse_calendar,
    _parse_course_activity_contents,
    _parse_course_contents_candidates,
    _parse_course_list,
    _parse_course_states,
    _parse_diario_url_targets,
    _parse_module_files,
    _parse_webservice_course_index,
    _require_ajax,
    _require_diario_document,
    _require_diario_pdf,
    _require_json_endpoint,
    _require_moodle_acs,
    _require_moodle_page,
    _SAMLFormParser,
    _validate_course_codes,
)
from moodle_token_store import MoodleAuthorizationRequired
from ufmg_session_store import UFMGReauthenticationRequired


class _Response:
    def __init__(
        self,
        body: bytes,
        url: str,
        *,
        content_type: str = "text/html; charset=utf-8",
    ) -> None:
        self._body = body
        self._url = url
        self.headers = Message()
        self.headers["Content-Type"] = content_type

    def __enter__(self) -> "_Response":
        return self

    def __exit__(self, *_args: object) -> None:
        return None

    def read(self, limit: int) -> bytes:
        assert limit in {1_048_577, 20 * 1_048_576 + 1}
        return self._body

    def geturl(self) -> str:
        return self._url


class _Opener:
    def __init__(self, responses: list[_Response | OSError]) -> None:
        self.responses = responses
        self.requests: list[tuple[Any, float]] = []

    def open(self, request: Any, *, timeout: float) -> _Response:
        self.requests.append((request, timeout))
        response = self.responses.pop(0)
        if isinstance(response, OSError):
            raise response
        return response


def test_mobile_read_function_probe_reports_only_counts_and_safe_errors() -> None:
    root = "https://virtual.ufmg.br/20262"
    endpoint = f"{root}/webservice/rest/server.php"
    responses = [
        _Response(
            json.dumps({"userid": 123, "username": "private-user"}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps(
                [
                    {"id": 1, "fullname": "Site"},
                    {"id": 3701, "fullname": "Private course"},
                ]
            ).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps(
                {"courses": [{"id": 3701, "fullname": "Private course"}], "nextoffset": 0}
            ).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"sections": [{"id": 1}]}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps([{"id": 1, "modules": [{"id": 80}, {"id": 81}]}]).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps(
                {
                    "instances": [
                        {
                            "id": 41,
                            "updates": [{"name": "configuration"}, {"name": "completion"}],
                        }
                    ]
                }
            ).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"urls": [{"id": 80, "name": "Private resource"}]}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"courses": [{"assignments": [{"id": 77}]}]}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"lastattempt": {}}).encode(), endpoint, content_type="application/json"
        ),
        _Response(
            json.dumps({"quizzes": [{"id": 91, "name": "Private quiz"}]}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"exception": "moodle_exception", "errorcode": "invalidrecord"}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"events": [{"name": "Private event"}], "firstid": 9, "lastid": 9}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"weeks": []}).encode(),
            endpoint,
            content_type="application/json",
        ),
    ]
    opener = _Opener(responses)
    result = MoodleStructuredDatesClient(opener=opener).probe_mobile_read_functions(
        webservice_token="T" * 32,
        term="2026-2",
        now=1_800_000_000,
    )

    assert result["site_info"]["ok"] is True
    assert result["enrolled_courses"]["course_count"] == 2
    assert result["sync_course_list"]["course_count"] == 1
    assert result["course_state"]["section_count"] == 1
    assert result["course_contents"]["section_count"] == 1
    assert result["course_contents"]["module_count"] == 2
    assert result["course_updates"]["changed_module_count"] == 1
    assert result["url_activities"]["url_count"] == 1
    assert result["assignments"]["assignment_count"] == 1
    assert result["assignment_submission"]["ok"] is True
    assert result["quizzes"]["quiz_count"] == 1
    assert result["calendar_action_events"]["reason"] == "invalidrecord"
    assert result["calendar_action_events_explicit_user"]["event_count"] == 1
    assert result["calendar_monthly_view"]["ok"] is True
    assert len(opener.requests) == 13
    serialized_result = json.dumps(result)
    assert "Private course" not in serialized_result
    assert "Private event" not in serialized_result
    assert "Private resource" not in serialized_result
    assert "Private quiz" not in serialized_result
    assert "private-user" not in serialized_result
    assert "T" * 32 not in serialized_result

    functions = [
        parse_qs(request.data.decode())["wsfunction"][0] for request, _timeout in opener.requests
    ]
    assert functions == [
        "core_webservice_get_site_info",
        "core_enrol_get_users_courses",
        "core_course_get_enrolled_courses_by_timeline_classification",
        "core_courseformat_get_state",
        "core_course_get_contents",
        "core_course_get_updates_since",
        "mod_url_get_urls_by_courses",
        "mod_assign_get_assignments",
        "mod_assign_get_submission_status",
        "mod_quiz_get_quizzes_by_courses",
        "core_calendar_get_calendar_action_events_by_timesort",
        "core_calendar_get_calendar_action_events_by_timesort",
        "core_calendar_get_calendar_monthly_view",
    ]


def test_mobile_discovery_matches_saml_candidate_shape() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    course_index = {
        "courses": [
            {"id": 3701, "shortname": "DCC203", "fullname": "DCC203 POO"},
            {"id": 3702, "shortname": "DCC203 METATURMA", "fullname": "DCC203 METATURMA"},
        ],
        "nextoffset": 2,
    }
    sections = [
        {
            "id": 1,
            "modules": [
                {
                    "id": 101,
                    "modname": "page",
                    "name": "Plano de ensino",
                    "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=101",
                    "uservisible": True,
                },
                {
                    "id": 102,
                    "modname": "assign",
                    "name": "Trabalho 1",
                    "url": "https://virtual.ufmg.br/20262/mod/assign/view.php?id=102",
                    "uservisible": True,
                },
                {"id": 103, "modname": "forum", "name": "Fórum oculto", "uservisible": False},
            ],
        }
    ]
    opener = _Opener(
        [
            _Response(json.dumps(course_index).encode(), endpoint, content_type="application/json"),
            _Response(json.dumps(sections).encode(), endpoint, content_type="application/json"),
            _Response(json.dumps(sections).encode(), endpoint, content_type="application/json"),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
        "T" * 32, term="2026-2", course_codes=["DCC203"]
    )

    assert result[0]["status"] == "found"
    assert result[0]["moodle_course_id"] == "3701"
    assert [item["source_id"] for item in result[0]["candidates"]] == ["101", "101"]
    assert [item["origin"] for item in result[0]["candidates"]] == ["canonical", "metaturma"]
    assert [item["source_id"] for item in result[0]["activity_candidates"]] == ["102", "102"]
    assert [item["origin"] for item in result[0]["activity_candidates"]] == [
        "canonical",
        "metaturma",
    ]
    assert len(opener.requests) == 3
    assert [parse_qs(request.data.decode())["wsfunction"][0] for request, _ in opener.requests] == [
        "core_course_get_enrolled_courses_by_timeline_classification",
        "core_course_get_contents",
        "core_course_get_contents",
    ]
    assert parse_qs(opener.requests[0][0].data.decode())["offset"] == ["0"]
    assert parse_qs(opener.requests[0][0].data.decode())["limit"] == ["100"]


def test_mobile_discovery_rejects_upstream_revoked_token() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    opener = _Opener(
        [
            _Response(
                b'{"exception":"moodle_exception","errorcode":"invalidtoken"}',
                endpoint,
                content_type="application/json",
            )
        ]
    )
    with pytest.raises(MoodleAuthorizationRequired):
        MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
            "T" * 32, term="2026-2", course_codes=["DCC203"]
        )


def test_mobile_calendar_parses_the_same_course_event_contract() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    month_view = {
        "weeks": [
            {
                "days": [
                    {"events": [_raw_event(910, "Trabalho 1", 1792710000)]},
                    {
                        "events": [
                            _raw_event(911, "Evento geral", 1792796400, module="")
                            | {"course": None}
                        ]
                    },
                ]
            }
        ]
    }
    opener = _Opener(
        [
            _Response(json.dumps(month_view).encode(), endpoint, content_type="application/json"),
        ]
    )

    events = MoodleStructuredDatesClient(opener=opener).fetch_with_webservice_token(
        "T" * 32, term="2026-2", months=[(2026, 10)]
    )

    assert len(events) == 1
    assert events[0]["source_id"] == "910"
    assert events[0]["kind"] == "assignment"
    assert parse_qs(opener.requests[0][0].data.decode())["wsfunction"] == [
        "core_calendar_get_calendar_monthly_view"
    ]


def test_mobile_discovery_candidate_parser_rejects_conflicts_and_bad_course_index() -> None:
    with pytest.raises(InvalidMoodleResponse, match="invalid Moodle response"):
        _parse_webservice_course_index({"courses": [], "nextoffset": "0"})
    with pytest.raises(InvalidMoodleResponse, match="invalid Moodle response"):
        _parse_course_contents_candidates(
            [
                {
                    "modules": [
                        {"id": 101, "modname": "page", "name": "A", "uservisible": True},
                        {"id": 101, "modname": "page", "name": "B", "uservisible": True},
                    ]
                }
            ],
            root="/20262",
        )


@pytest.mark.parametrize(
    ("value", "reason"),
    [
        (None, "mobile_course_index_shape"),
        ({"courses": [None], "nextoffset": 0}, "mobile_course_index_item"),
        (
            {"courses": [{"id": 0, "shortname": "X", "fullname": "X"}], "nextoffset": 0},
            "mobile_course_index_course",
        ),
        (
            {
                "courses": [
                    {"id": 1, "shortname": "X", "fullname": "X"},
                    {"id": 1, "shortname": "Y", "fullname": "Y"},
                ],
                "nextoffset": 0,
            },
            "mobile_course_index_conflict",
        ),
    ],
)
def test_mobile_course_index_rejects_invalid_shapes(value: object, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_webservice_course_index(value)
    assert error.value.reason == reason


def test_mobile_course_index_rejects_full_page_without_advancing() -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_webservice_course_index(
            {"courses": [{"id": 1, "shortname": "X", "fullname": "X"}], "nextoffset": 0},
            limit=1,
        )
    assert error.value.reason == "mobile_course_index_truncated"


def test_mobile_discovery_paginates_full_course_index_and_accepts_final_positive_offset(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    monkeypatch.setattr(module, "MOBILE_COURSE_INDEX_PAGE_SIZE", 2)
    pages = [
        {
            "courses": [
                {"id": 1, "shortname": "AAA1", "fullname": "A"},
                {"id": 2, "shortname": "BBB2", "fullname": "B"},
            ],
            "nextoffset": 2,
        },
        {
            "courses": [
                {"id": 3, "shortname": "CCC3", "fullname": "C"},
                {"id": 1, "shortname": "AAA1", "fullname": "A"},
            ],
            "nextoffset": 4,
        },
    ]
    opener = _Opener(
        [
            _Response(json.dumps(page).encode(), endpoint, content_type="application/json")
            for page in pages
        ]
        + [
            _Response(
                b'{"courses":[],"nextoffset":4}', endpoint, content_type="application/json"
            ),
            _Response(b"[]", endpoint, content_type="application/json"),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
        "T" * 32, term="2026-2", course_codes=["CCC3"]
    )

    assert result == [
        {
            "course_code": "CCC3",
            "moodle_course_id": "3",
            "status": "empty",
            "candidates": [],
            "activity_candidates": [],
        }
    ]
    assert [parse_qs(request.data.decode())["offset"] for request, _ in opener.requests[:3]] == [
        ["0"],
        ["2"],
        ["4"],
    ]
    assert len(opener.requests) == 4


def test_mobile_discovery_rejects_conflicting_courses_across_index_pages(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    monkeypatch.setattr(module, "MOBILE_COURSE_INDEX_PAGE_SIZE", 2)
    opener = _Opener(
        [
            _Response(
                json.dumps(
                    {
                        "courses": [
                            {"id": 1, "shortname": "AAA1", "fullname": "A"},
                            {"id": 2, "shortname": "BBB2", "fullname": "B"},
                        ],
                        "nextoffset": 2,
                    }
                ).encode(),
                endpoint,
                content_type="application/json",
            ),
            _Response(
                b'{"courses":[{"id":1,"shortname":"AAA1","fullname":"Changed"}],"nextoffset":3}',
                endpoint,
                content_type="application/json",
            ),
        ]
    )

    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
            "T" * 32, term="2026-2", course_codes=["AAA1"]
        )

    assert error.value.reason == "mobile_course_index_conflict"
    assert len(opener.requests) == 2


def test_mobile_discovery_stops_at_the_course_index_page_limit(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    monkeypatch.setattr(module, "MOBILE_COURSE_INDEX_PAGE_SIZE", 1)
    monkeypatch.setattr(module, "MOBILE_COURSE_INDEX_MAX_PAGES", 1)
    opener = _Opener(
        [
            _Response(
                b'{"courses":[{"id":1,"shortname":"AAA1","fullname":"A"}],"nextoffset":1}',
                endpoint,
                content_type="application/json",
            )
        ]
    )

    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
            "T" * 32, term="2026-2", course_codes=["AAA1"]
        )

    assert error.value.reason == "mobile_course_index_page_limit"
    assert len(opener.requests) == 1


def test_mobile_course_index_accepts_final_page_with_positive_nextoffset() -> None:
    courses, next_offset = _parse_webservice_course_index(
        {
            "courses": [{"id": 3701, "shortname": "DCC203", "fullname": "POO"}],
            "nextoffset": 12,
        },
        offset=0,
        limit=100,
    )
    assert courses == [{"id": 3701, "shortname": "DCC203", "fullname": "POO"}]
    assert next_offset == 12


@pytest.mark.parametrize(
    ("sections", "reason"),
    [
        (None, "mobile_course_contents_sections"),
        ([None], "mobile_course_contents_section"),
        ([{"modules": None}], "mobile_course_contents_modules"),
        (
            [
                {
                    "modules": [
                        {"id": index + 1, "modname": "page", "name": "a", "uservisible": True}
                        for index in range(300)
                    ]
                }
            ]
            * 2,
            "mobile_course_contents_module_limit",
        ),
        (
            [{"modules": [{"id": 1, "modname": "page", "name": "", "uservisible": True}]}],
            "mobile_course_contents_candidate",
        ),
        (
            [
                {
                    "modules": [
                        {"id": 1, "modname": "assign", "name": "A", "uservisible": True},
                        {"id": 1, "modname": "assign", "name": "B", "uservisible": True},
                    ]
                }
            ],
            "mobile_course_contents_conflict",
        ),
    ],
)
def test_mobile_course_contents_rejects_invalid_shapes_and_conflicts(
    sections: object, reason: str
) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_course_contents_candidates(sections, root="/20262")
    assert error.value.reason == reason


def test_mobile_course_contents_skips_unrecognized_or_hidden_modules() -> None:
    assert _parse_course_contents_candidates(
        [
            {
                "modules": [
                    None,
                    {"id": 1, "modname": 7, "name": "not a module", "uservisible": True},
                    {"id": 2, "modname": "forum", "name": "unsupported", "uservisible": True},
                    {"id": 3, "modname": "page", "name": "hidden", "uservisible": False},
                ]
            }
        ],
        root="/20262",
    ) == {"materials": [], "activities": []}


@pytest.mark.parametrize(
    ("response", "reason"),
    [
        (
            _Response(
                b"not-json",
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
            "moodle_webservice_json",
        ),
        (
            _Response(
                b'{"exception":"moodle_exception","errorcode":"invalidtoken"}',
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
            "authorization",
        ),
        (
            _Response(
                b'{"exception":"moodle_exception"}',
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
            "moodle_webservice_error",
        ),
    ],
)
def test_webservice_json_classifies_invalid_json_and_moodle_errors(
    response: _Response, reason: str
) -> None:
    client = MoodleStructuredDatesClient(opener=_Opener([response]))
    if reason == "authorization":
        with pytest.raises(MoodleAuthorizationRequired):
            client._webservice_json("T" * 32, term="2026-2", function="test", args={})
    else:
        with pytest.raises(InvalidMoodleResponse) as error:
            client._webservice_json("T" * 32, term="2026-2", function="test", args={})
        assert error.value.reason == reason


def test_webservice_json_fallback_classifies_explicit_invalid_token(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    client = MoodleStructuredDatesClient(opener=_Opener([]))
    monkeypatch.setattr(
        client,
        "_open",
        lambda _request: (
            b'{"exception":"moodle_exception","errorcode":"invalidtoken"}',
            endpoint,
            "application/json",
        ),
    )

    with pytest.raises(MoodleAuthorizationRequired):
        client._webservice_json("T" * 32, term="2026-2", function="test", args={})


def test_mobile_calendar_rejects_invalid_shape_and_conflicting_duplicate_events() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    invalid = MoodleStructuredDatesClient(
        opener=_Opener([_Response(b"[]", endpoint, content_type="application/json")])
    )
    with pytest.raises(InvalidMoodleResponse, match="invalid Moodle response"):
        invalid.fetch_with_webservice_token("T" * 32, term="2026-2", months=[(2026, 10)])

    first = _raw_event(910, "A", 1792710000)
    second = _raw_event(910, "B", 1792710000)
    conflict = MoodleStructuredDatesClient(
        opener=_Opener(
            [
                _Response(
                    json.dumps({"weeks": [{"days": [{"events": [first]}]}]}).encode(),
                    endpoint,
                    content_type="application/json",
                ),
                _Response(
                    json.dumps({"weeks": [{"days": [{"events": [second]}]}]}).encode(),
                    endpoint,
                    content_type="application/json",
                ),
            ]
        )
    )
    with pytest.raises(InvalidMoodleResponse) as error:
        conflict.fetch_with_webservice_token(
            "T" * 32, term="2026-2", months=[(2026, 10), (2026, 11)]
        )
    assert error.value.reason == "calendar_event_conflict"


@pytest.mark.parametrize(
    ("course_index", "expected"),
    [
        ([{"id": 1, "shortname": "MAT001", "fullname": "Math"}], "unmatched"),
        (
            [
                {"id": 1, "shortname": "DCC203 A", "fullname": "DCC203 A"},
                {"id": 2, "shortname": "DCC203 B", "fullname": "DCC203 B"},
            ],
            "ambiguous",
        ),
    ],
)
def test_mobile_discovery_reports_unmatched_and_ambiguous_courses(
    course_index: list[dict[str, object]], expected: str
) -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    opener = _Opener(
        [
            _Response(
                json.dumps({"courses": course_index, "nextoffset": 0}).encode(),
                endpoint,
                content_type="application/json",
            )
        ]
    )
    result = MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
        "T" * 32, term="2026-2", course_codes=["DCC203"]
    )
    assert result[0]["status"] == expected
    assert len(opener.requests) == 1


def test_mobile_discovery_rejects_non_list_course_contents() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    opener = _Opener(
        [
            _Response(
                b'{"courses":[{"id":3701,"shortname":"DCC203","fullname":"POO"}],"nextoffset":0}',
                endpoint,
                content_type="application/json",
            ),
            _Response(b"{}", endpoint, content_type="application/json"),
        ]
    )
    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
            "T" * 32, term="2026-2", course_codes=["DCC203"]
        )
    assert error.value.reason == "course_contents_shape"


def test_mobile_discovery_rejects_candidate_catalog_over_limit() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    index = {
        "courses": [
            {"id": 3701, "shortname": "DCC203", "fullname": "POO"},
            {"id": 4953, "shortname": "MAT001", "fullname": "Math"},
        ],
        "nextoffset": 0,
    }

    def contents(start: int) -> list[dict[str, object]]:
        return [
            {
                "modules": [
                    {
                        "id": start + offset,
                        "modname": "page",
                        "name": f"Material {offset}",
                        "uservisible": True,
                    }
                    for offset in range(300)
                ]
            }
        ]

    opener = _Opener(
        [
            _Response(json.dumps(index).encode(), endpoint, content_type="application/json"),
            _Response(json.dumps(contents(1)).encode(), endpoint, content_type="application/json"),
            _Response(
                json.dumps(contents(1001)).encode(), endpoint, content_type="application/json"
            ),
        ]
    )
    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=opener).discover_with_webservice_token(
            "T" * 32,
            term="2026-2",
            course_codes=["DCC203", "MAT001"],
        )
    assert error.value.reason == "candidate_limit"


@pytest.mark.parametrize(
    ("first_response", "expected_reason"),
    [
        (b"not-json", "invalid_json"),
        (
            b'{"exception":"moodle_exception","errorcode":"invalidtoken","message":"private"}',
            "invalidtoken",
        ),
    ],
)
def test_mobile_read_function_probe_stops_on_unusable_site_info(
    first_response: bytes,
    expected_reason: str,
) -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    opener = _Opener([_Response(first_response, endpoint, content_type="application/json")])
    result = MoodleStructuredDatesClient(opener=opener).probe_mobile_read_functions(
        webservice_token="T" * 32,
        term="2026-2",
        now=1_800_000_000,
    )
    assert result["site_info"]["ok"] is False
    assert result["site_info"]["reason"] == expected_reason
    assert len(opener.requests) == 1
    assert "private" not in json.dumps(result)
    assert "T" * 32 not in json.dumps(result)


def test_assignment_status_batch_propagates_confirmed_invalid_token_for_recovery() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    response = _Response(
        b'{"exception":"moodle_exception","errorcode":"invalidtoken"}',
        endpoint,
        content_type="application/json",
    )

    with pytest.raises(MoodleAuthorizationRequired):
        MoodleStructuredDatesClient(opener=_Opener([response])).fetch_assignment_submissions_bulk(
            webservice_token="T" * 32,
            term="2026-2",
            assignment_ids=[123],
        )


def test_mobile_read_function_probe_classifies_transport_and_endpoint_failures() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    for response, expected_reason in [
        (OSError("hidden network details"), "upstream_unavailable"),
        (_Response(b"html", endpoint, content_type="text/html"), "site_info_content_type"),
    ]:
        result = MoodleStructuredDatesClient(
            opener=_Opener([response])
        ).probe_mobile_read_functions(
            webservice_token="T" * 32,
            term="2026-2",
            now=1_800_000_000,
        )
        assert result["site_info"]["ok"] is False
        assert result["site_info"]["reason"] == expected_reason
        assert "hidden network details" not in json.dumps(result)


def test_mobile_read_function_probe_handles_missing_userid_and_empty_course_catalog() -> None:
    endpoint = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    responses = [
        _Response(json.dumps({"userid": 0}).encode(), endpoint, content_type="application/json"),
    ]
    missing = MoodleStructuredDatesClient(opener=_Opener(responses)).probe_mobile_read_functions(
        webservice_token="T" * 32,
        term="2026-2",
        now=1_800_000_000,
    )
    assert missing["site_info"]["reason"] == "missing_user_id"

    empty_catalog_responses = [
        _Response(json.dumps({"userid": 123}).encode(), endpoint, content_type="application/json"),
        _Response(
            json.dumps({"exception": "moodle_exception"}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"courses": [], "nextoffset": 0}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"events": [], "firstid": 0, "lastid": 0}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"events": [], "firstid": 0, "lastid": 0}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(json.dumps({"weeks": []}).encode(), endpoint, content_type="application/json"),
    ]
    empty_catalog = MoodleStructuredDatesClient(
        opener=_Opener(empty_catalog_responses)
    ).probe_mobile_read_functions(
        webservice_token="T" * 32,
        term="2026-2",
        now=1_800_000_000,
    )
    assert empty_catalog["enrolled_courses"]["ok"] is False
    assert empty_catalog["course_updates"]["reason"] == "no_enrolled_course_to_probe"
    assert empty_catalog["calendar_action_events"]["ok"] is True
    assert empty_catalog["calendar_action_events"]["event_count"] == 0

    malformed_updates_responses = [
        _Response(json.dumps({"userid": 123}).encode(), endpoint, content_type="application/json"),
        _Response(json.dumps([{"id": 3701}]).encode(), endpoint, content_type="application/json"),
        _Response(
            json.dumps({"courses": None}).encode(), endpoint, content_type="application/json"
        ),
        _Response(
            json.dumps({"not": "sections"}).encode(), endpoint, content_type="application/json"
        ),
        _Response(
            json.dumps({"not": "a list"}).encode(), endpoint, content_type="application/json"
        ),
        _Response(
            json.dumps({"instances": None}).encode(), endpoint, content_type="application/json"
        ),
        _Response(json.dumps({"urls": None}).encode(), endpoint, content_type="application/json"),
        _Response(
            json.dumps({"courses": None}).encode(), endpoint, content_type="application/json"
        ),
        _Response(
            json.dumps({"quizzes": None}).encode(), endpoint, content_type="application/json"
        ),
        _Response(
            json.dumps({"events": None, "firstid": 0, "lastid": 0}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"events": None, "firstid": 0, "lastid": 0}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(json.dumps({"weeks": []}).encode(), endpoint, content_type="application/json"),
    ]
    malformed_updates = MoodleStructuredDatesClient(
        opener=_Opener(malformed_updates_responses)
    ).probe_mobile_read_functions(
        webservice_token="T" * 32,
        term="2026-2",
        now=1_800_000_000,
    )
    assert malformed_updates["course_updates"]["changed_module_count"] == 0
    assert malformed_updates["sync_course_list"]["reason"] == "unexpected_response_shape"
    assert "event_count" not in malformed_updates["calendar_action_events"]

    failed_updates_responses = [
        _Response(json.dumps({"userid": 123}).encode(), endpoint, content_type="application/json"),
        _Response(json.dumps([{"id": 3701}]).encode(), endpoint, content_type="application/json"),
        _Response(
            json.dumps({"exception": "moodle_exception", "errorcode": "invalidtoken"}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(json.dumps([]).encode(), endpoint, content_type="application/json"),
        _Response(json.dumps([]).encode(), endpoint, content_type="application/json"),
        _Response(
            json.dumps({"exception": "moodle_exception", "errorcode": "accessdenied"}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(json.dumps({"urls": []}).encode(), endpoint, content_type="application/json"),
        _Response(json.dumps({"courses": []}).encode(), endpoint, content_type="application/json"),
        _Response(json.dumps({"quizzes": []}).encode(), endpoint, content_type="application/json"),
        _Response(
            json.dumps({"events": [], "firstid": 0, "lastid": 0}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(
            json.dumps({"events": [], "firstid": 0, "lastid": 0}).encode(),
            endpoint,
            content_type="application/json",
        ),
        _Response(json.dumps({"weeks": []}).encode(), endpoint, content_type="application/json"),
    ]
    failed_updates = MoodleStructuredDatesClient(
        opener=_Opener(failed_updates_responses)
    ).probe_mobile_read_functions(
        webservice_token="T" * 32,
        term="2026-2",
        now=1_800_000_000,
    )
    assert failed_updates["course_updates"]["ok"] is False
    assert failed_updates["course_updates"]["reason"] == "accessdenied"


def _saml_page() -> bytes:
    return b"""
      <form method="post" action="https://virtual.ufmg.br/samlsso">
        <input type="hidden" name="RelayState" value="relay-safe">
        <input type="hidden" name="SAMLResponse" value="assertion-safe">
      </form>
    """


def _dashboard() -> bytes:
    return b'<script>M.cfg={"sesskey":"session-key-123"};</script>'


def _diario_pdf() -> bytes:
    return b"%PDF-1.7\nvalidated plan\n%%EOF"


def _diario_html() -> bytes:
    return b"""
      <html><body>
        <h1>Universidade Federal de Minas Gerais</h1>
        <p>Diario de Classe</p>
        <h2>Plano de Ensino</h2>
        <p>Periodo: 2026/2</p>
        <p>Atividade: ELE631</p>
        <h3>Cronograma</h3>
      </body></html>
    """


def _structured_diario_html() -> bytes:
    return """
      <h1>Universidade Federal de Minas Gerais</h1><h2>Plano de Ensino</h2>
      <table><tr><td>Período:</td><td>2026/2</td><td>Atividade:</td>
      <td>ELE631 CIRCUITOS ELÉTRICOS II</td><td>Turma:</td><td>T1</td></tr></table>
      <table><tr><th>Cód.</th><th>Tipo</th><th>Nome</th><th>Data/Hora</th>
      <th>Local</th><th>Valor</th><th>Peso</th></tr>
      <tr><td>AV1</td><td>PROVA</td><td>PRIMEIRA PROVA</td>
      <td>09/09/2026 20:50</td><td>Local</td><td>50,00</td><td>1,00</td></tr></table>
      <table><tr><th>Descrição</th><th>Valor Parcial</th></tr>
      <tr><td>Soma das avaliações</td><td>100,00</td></tr></table>
      <table><tr><th>Aula</th><th>Data</th><th>Dia</th><th>Num. Aulas</th>
      <th>Horário</th><th>Tipo</th><th>Assunto</th></tr>
      <tr><td>1</td><td>05/08/2026</td><td>Qua</td><td>2</td>
      <td>20:55 - 22:35</td><td>Teórica</td><td>Introdução</td></tr></table>
    """.encode("windows-1252")


def test_client_reuses_one_authenticated_moodle_connection_per_term() -> None:
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
        ]
    )
    client = MoodleStructuredDatesClient(opener=opener)

    first = client._connect("token-safe", "2026-2")
    second = client._connect("token-safe", "2026-2")

    assert second == first
    assert len(opener.requests) == 2
    assert client.connection_count == 1


def test_diario_report_fetch_is_atomic_across_parallel_plan_workers() -> None:
    client = MoodleStructuredDatesClient(opener=_Opener([]))
    state_lock = Lock()
    active = 0
    maximum_active = 0

    def fake_fetch(
        self: MoodleStructuredDatesClient,
        token: str,
        *,
        term: str,
        source_id: int,
        external_url: str | None = None,
    ):
        assert external_url is None
        nonlocal active, maximum_active
        with state_lock:
            active += 1
            maximum_active = max(maximum_active, active)
        time.sleep(0.01)
        with state_lock:
            active -= 1
        return "form", str(source_id).encode(), "html"

    client._fetch_diario_document_locked = MethodType(fake_fetch, client)
    with ThreadPoolExecutor(max_workers=4) as pool:
        replies = list(
            pool.map(
                lambda source_id: client._fetch_diario_document(
                    "token-safe", term="2026-2", source_id=source_id
                ),
                (1001, 1002, 1003, 1004),
            )
        )

    assert maximum_active == 1
    assert [body for _, body, _ in replies] == [b"1001", b"1002", b"1003", b"1004"]


@pytest.mark.parametrize(
    ("response", "expected_outcome", "expected_reason"),
    [
        (
            _Response(b"ok", "https://virtual.ufmg.br/20262/my/"),
            "succeeded",
            "",
        ),
        (OSError("socket reset"), "network_error", "OSError"),
    ],
)
def test_http_dependency_telemetry_captures_success_and_transport_failure(
    response: _Response | OSError, expected_outcome: str, expected_reason: str
) -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = MoodleStructuredDatesClient(
        opener=_Opener([response]),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )

    if expected_outcome == "succeeded":
        client._open(Request("https://virtual.ufmg.br/20262/my/"))
    else:
        with pytest.raises(MoodleUnavailable):
            client._open(Request("https://virtual.ufmg.br/20262/my/"))

    event, fields = events[-1]
    assert event == "moodle_http_request_completed"
    assert fields["outcome"] == expected_outcome
    assert fields["reason"] == expected_reason
    assert fields["host"] == "virtual.ufmg.br"
    assert fields["path"] == "/20262/my/"
    assert fields["operation"] == "moodle_http"
    assert fields["request_sequence"] == 1
    assert isinstance(fields["duration_ms"], float)


def test_http_dependency_telemetry_keeps_distinct_sequences_for_repeated_failures() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = MoodleStructuredDatesClient(
        opener=_Opener([OSError("first timeout"), OSError("second timeout")]),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )

    for _ in range(2):
        with pytest.raises(MoodleUnavailable):
            client._open(Request("https://virtual.ufmg.br/20262/mod/assign/view.php?id=20"))

    assert [fields["request_sequence"] for _, fields in events] == [1, 2]


def test_request_operation_names_allowlisted_moodle_endpoints_without_credentials() -> None:
    assert (
        module._request_operation(
            Request(
                "https://virtual.ufmg.br/20262/lib/ajax/service.php?info=core_calendar_get_calendar_monthly_view"
            )
        )
        == "moodle_ajax:core_calendar_get_calendar_monthly_view"
    )
    assert (
        module._request_operation(
            Request(
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                data=b"wsfunction=unexpected%20value&wstoken=secret",
                method="POST",
            )
        )
        == "moodle_webservice:unknown"
    )
    assert (
        module._request_operation(Request("https://virtual.ufmg.br/20262/mod/url/view.php?id=12"))
        == "moodle_diario_launch"
    )


def test_diario_probe_accepts_a_direct_pdf_redirect_without_exposing_parameters() -> None:
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                _diario_pdf(),
                "https://sistemas.ufmg.br/diario/JasperServlet?private=course",
                content_type="application/pdf",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).probe_diario_plan(
        "token-safe", term="2026-2", source_id=99
    )

    assert result == DiarioPlanProbe(delivery="redirect", content_length=len(_diario_pdf()))
    assert result.safe_result() == {
        "available": True,
        "delivery": "redirect",
        "format": "pdf",
        "content_length": len(_diario_pdf()),
    }
    assert "private" not in repr(result)


def test_diario_probe_submits_a_bounded_official_post_form() -> None:
    launch = b"""
      <form method="POST" action="https://sistemas.ufmg.br/diario/JasperServlet">
        <input type="hidden" name="course" value="safe-id">
      </form>
    """
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(launch, "https://virtual.ufmg.br/20262/mod/url/view.php?id=99"),
            _Response(
                _diario_pdf(),
                "https://sistemas.ufmg.br/diario/JasperServlet",
                content_type="application/pdf",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).probe_diario_plan(
        "token-safe", term="2026-2", source_id=99
    )

    assert result.delivery == "form"
    request = opener.requests[3][0]
    assert request.method == "POST"
    assert request.data == b"course=safe-id"
    assert request.headers["Origin"] == "https://virtual.ufmg.br"


@pytest.mark.parametrize(
    "markup",
    [
        '<a href="https://sistemas.ufmg.br/diario/JasperServlet?report=safe">Abrir</a>',
        '<iframe src="https://sistemas.ufmg.br/diario/JasperServlet?report=safe"></iframe>',
        '<embed src="https://sistemas.ufmg.br/diario/JasperServlet?report=safe">',
        '<object data="https://sistemas.ufmg.br/diario/JasperServlet?report=safe"></object>',
    ],
)
def test_diario_probe_follows_a_single_official_get_target(markup: str) -> None:
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                markup.encode(),
                "https://virtual.ufmg.br/20262/mod/url/view.php?id=99",
            ),
            _Response(
                _diario_pdf(),
                "https://sistemas.ufmg.br/diario/JasperServlet?report=safe",
                content_type="application/pdf",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).probe_diario_plan(
        "token-safe", term="2026-2", source_id=99
    )

    assert result.delivery == "link"
    request = opener.requests[3][0]
    assert request.get_method() == "GET"
    assert request.data is None


def test_diario_probe_follows_the_real_official_request_and_accepts_html() -> None:
    launch_url = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
        "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
    )
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                f'<a href="{launch_url}">Plano de Ensino</a>'.encode(),
                "https://virtual.ufmg.br/20262/mod/url/view.php?id=99",
            ),
            _Response(
                b"""<script>
                  const ignored='not-a-report';
                  window.location='/diario/JasperServlet';
                </script>""",
                launch_url,
                content_type="text/html; charset=utf-8",
            ),
            _Response(
                _diario_html(),
                "https://sistemas.ufmg.br/diario/JasperServlet",
                content_type="text/html; charset=utf-8",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).probe_diario_plan(
        "token-safe", term="2026-2", source_id=99
    )

    assert result == DiarioPlanProbe(
        delivery="link", content_length=len(_diario_html()), format="html"
    )
    launch_request = opener.requests[3][0]
    assert launch_request.full_url == launch_url
    assert launch_request.get_method() == "GET"
    assert launch_request.get_header("Accept") == "text/html,application/pdf"
    report_request = opener.requests[4][0]
    assert report_request.full_url == "https://sistemas.ufmg.br/diario/JasperServlet"
    assert report_request.get_method() == "GET"


def test_diario_probe_accepts_real_legacy_encoded_transition_and_report() -> None:
    launch_url = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
        "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
    )
    transition = """<script>
      const descrição='Plano de Ensino';
      window.location='/diario/JasperServlet';
    </script>""".encode("windows-1252")
    report = """
      <html><body>
        <h1>Universidade Federal de Minas Gerais</h1>
        <h2>Plano de Ensino</h2>
        <p>Período: 2026/2</p>
        <p>Atividade: ELE631</p>
        <h3>Avaliações</h3>
      </body></html>
    """.encode("windows-1252")
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                f'<a href="{launch_url}">Plano de Ensino</a>'.encode(),
                "https://virtual.ufmg.br/20262/mod/url/view.php?id=99",
            ),
            _Response(transition, launch_url, content_type="text/html; charset=windows-1252"),
            _Response(
                report,
                "https://sistemas.ufmg.br/diario/JasperServlet",
                content_type="text/html; charset=windows-1252",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).probe_diario_plan(
        "token-safe", term="2026-2", source_id=99
    )

    assert result == DiarioPlanProbe(delivery="link", content_length=len(report), format="html")


def test_fetch_diario_plan_returns_structured_bounded_facts() -> None:
    telemetry: list[tuple[str, dict[str, object]]] = []
    launch_url = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
        "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=T1"
    )
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                f'<a href="{launch_url}">Plano</a>'.encode(),
                "https://virtual.ufmg.br/20262/mod/url/view.php?id=99",
            ),
            _Response(
                b"<script>location='/diario/JasperServlet'</script>",
                launch_url,
            ),
            _Response(
                _structured_diario_html(),
                "https://sistemas.ufmg.br/diario/JasperServlet",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(
        opener=opener,
        telemetry=lambda event, fields: telemetry.append((event, dict(fields))),
    ).fetch_diario_plan(
        "token-safe",
        term="2026-2",
        source_id=99,
        course_id="course-a",
        course_code="ELE631",
    )

    assert result["course_code"] == "ELE631"
    assert result["confidence"] == "authoritative"
    assert len(result["assessments"]) == 1
    assert len(result["schedule"]) == 1
    requests = [fields for event, fields in telemetry if event == "moodle_http_request_completed"]
    assert len(requests) == 5
    assert all(fields["plan_course_id"] == "course-a" for fields in requests)
    assert all(fields["plan_course_code"] == "ELE631" for fields in requests)
    assert all(fields["plan_source_id"] == "99" for fields in requests)
    assert all(fields["plan_term"] == "2026-2" for fields in requests)


def test_fetch_diario_plan_uses_bulk_external_url_and_follows_diario_transition() -> None:
    external_url = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
        "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=T1"
    )
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                b"<script>location='/diario/JasperServlet'</script>",
                external_url,
            ),
            _Response(_structured_diario_html(), "https://sistemas.ufmg.br/diario/JasperServlet"),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).fetch_diario_plan(
        "token-safe",
        term="2026-2",
        source_id=99,
        course_id="course-a",
        course_code="ELE631",
        external_url=external_url,
    )

    assert result["course_code"] == "ELE631"
    requests = [request for request, _timeout in opener.requests]
    assert [request.full_url for request in requests[2:]] == [
        external_url,
        "https://sistemas.ufmg.br/diario/JasperServlet",
    ]


def test_diario_plan_rejects_external_link_outside_official_allowlist() -> None:
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
        ]
    )
    client = MoodleStructuredDatesClient(opener=opener)

    with pytest.raises(InvalidMoodleResponse, match="invalid Moodle response") as caught:
        client._fetch_diario_document(
            "token-safe",
            term="2026-2",
            source_id=701,
            external_url="https://attacker.example/collect",
        )

    assert caught.value.reason == "diario_external_url"


def test_diario_report_retries_one_transient_jasper_server_error(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    telemetry: list[tuple[str, dict[str, object]]] = []
    client = MoodleStructuredDatesClient(
        opener=_Opener([]),
        telemetry=lambda event, fields: telemetry.append((event, dict(fields))),
    )
    attempts: list[tuple[int, int]] = []

    def open_bounded(
        _request: Request, *, limit: int, attempt: int = 1, retry_count: int = 0
    ) -> tuple[bytes, str, str]:
        attempts.append((attempt, retry_count))
        if len(attempts) == 1:
            raise MoodleUnavailable("Moodle is unavailable", upstream_status=500)
        return b"report", "https://sistemas.ufmg.br/diario/JasperServlet", "text/html"

    monkeypatch.setattr(client, "_open_bounded", open_bounded)

    result = client._open_diario_report(
        Request("https://sistemas.ufmg.br/diario/JasperServlet"), limit=100
    )

    assert result[0] == b"report"
    assert attempts == [(1, 0), (2, 1)]
    assert telemetry == [
        (
            "moodle_diario_report_retry",
            {
                "path": "/diario/JasperServlet",
                "method": "GET",
                "failed_status": 500,
                "retry_count": 1,
                "reason": "transient_upstream_5xx",
            },
        )
    ]


def test_diario_report_does_not_retry_non_jasper_or_non_5xx(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    client = MoodleStructuredDatesClient(opener=_Opener([]))
    calls: list[int] = []

    def open_bounded(_request: Request, *, limit: int) -> tuple[bytes, str, str]:
        calls.append(limit)
        raise MoodleUnavailable("Moodle is unavailable", upstream_status=404)

    monkeypatch.setattr(client, "_open_bounded", open_bounded)

    with pytest.raises(MoodleUnavailable) as caught:
        client._open_diario_report(
            Request("https://sistemas.ufmg.br/diario/JasperServlet"), limit=100
        )

    assert caught.value.upstream_status == 404
    assert calls == [100]

    with pytest.raises(MoodleUnavailable) as caught:
        client._open_diario_report(
            Request("https://virtual.ufmg.br/20262/diario/JasperServlet"), limit=100
        )
    assert caught.value.upstream_status == 404
    assert calls == [100, 100]


@pytest.mark.parametrize(
    ("document", "expected_reason"),
    [
        (("form", b"%PDF", "pdf"), "diario_plan_pdf_unstructured"),
        (("link", b"<html>broken</html>", "html"), "diario_plan_structure"),
        (("link", _structured_diario_html(), "html"), "diario_plan_term"),
    ],
)
def test_fetch_diario_plan_rejects_unstructured_or_cross_term_documents(
    monkeypatch: pytest.MonkeyPatch,
    document: tuple[str, bytes, str],
    expected_reason: str,
) -> None:
    client = MoodleStructuredDatesClient(opener=_Opener([]))
    monkeypatch.setattr(client, "_fetch_diario_document", lambda *_args, **_kwargs: document)
    term = "2026-1" if expected_reason == "diario_plan_term" else "2026-2"

    with pytest.raises(InvalidMoodleResponse) as caught:
        client.fetch_diario_plan("token-safe", term=term, source_id=99)

    assert caught.value.reason == expected_reason
    if expected_reason == "diario_plan_structure":
        assert caught.value.details["parser_stage"] == "identity_labels"
        assert caught.value.details["sample_rows"] == []
    else:
        assert caught.value.details == {}


@pytest.mark.parametrize(
    "body,reason",
    [
        (b"\x81", "diario_transition_encoding"),
        (b"<html><body>sem destino</body></html>", "diario_transition_target"),
        (
            b"""<script>
              window.location='/diario/JasperServlet?first=1';
              const fallback='/diario/JasperServlet?second=1';
            </script>""",
            "diario_transition_targets",
        ),
    ],
)
def test_diario_transition_rejects_invalid_or_ambiguous_targets(body: bytes, reason: str) -> None:
    source_url = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
        "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
    )

    with pytest.raises(InvalidMoodleResponse) as caught:
        _diario_transition_target(body, source_url)

    assert caught.value.reason == reason


@pytest.mark.parametrize(
    "url",
    [
        (
            "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
            "solicitarRelatorioPlanoEnsino.do?"
            "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
        ),
        "https://sistemas.ufmg.br/diario/JasperServlet",
    ],
)
def test_diario_launch_url_accepts_only_the_two_observed_official_targets(url: str) -> None:
    assert _is_diario_launch_url(url)


@pytest.mark.parametrize(
    "url",
    [
        None,
        "x" * 8_193,
        (
            "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
            "solicitarRelatorioPlanoEnsino.do?plt=20262&oft=1000057&tac=DIG&aac=ELE631"
        ),
        (
            "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
            "solicitarRelatorioPlanoEnsino.do?"
            "plt=20262&plt=20261&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
        ),
        (
            "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
            "solicitarRelatorioPlanoEnsino.do?"
            "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO&next=https://attacker.example"
        ),
        (
            "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
            "solicitarRelatorioPlanoEnsino.do?plt"
        ),
        (
            "https://attacker.example/diario/planoAula/relatorio/solicitar/"
            "solicitarRelatorioPlanoEnsino.do?"
            "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
        ),
    ],
)
def test_diario_launch_url_rejects_incomplete_ambiguous_or_external_targets(
    url: object,
) -> None:
    assert not _is_diario_launch_url(url)


@pytest.mark.parametrize(
    "url,content_type,body,exception,reason",
    [
        (
            "https://sistemas.ufmg.br/idp/login.jsp",
            "text/html",
            b"login",
            UFMGReauthenticationRequired,
            None,
        ),
        (
            "https://attacker.example/x",
            "text/html",
            _diario_html(),
            InvalidMoodleResponse,
            "diario_response_url",
        ),
        (
            "https://sistemas.ufmg.br/diario/JasperServlet",
            "application/json",
            b"{}",
            InvalidMoodleResponse,
            "diario_response_type",
        ),
        (
            "https://sistemas.ufmg.br/diario/JasperServlet",
            "text/html",
            b"\x81",
            InvalidMoodleResponse,
            "diario_response_encoding",
        ),
        (
            "https://sistemas.ufmg.br/diario/JasperServlet",
            "text/html",
            b"<html><body>not a plan</body></html>",
            InvalidMoodleResponse,
            "diario_response_html",
        ),
    ],
)
def test_diario_document_gate_classifies_rejected_html(
    url: str,
    content_type: str,
    body: bytes,
    exception: type[Exception],
    reason: str | None,
) -> None:
    with pytest.raises(exception) as caught:
        _require_diario_document(url, content_type, body)
    if reason is not None:
        assert isinstance(caught.value, InvalidMoodleResponse)
        assert caught.value.reason == reason


def test_diario_probe_rejects_a_non_utf8_launch_page() -> None:
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(b"\xff", "https://virtual.ufmg.br/20262/mod/url/view.php?id=99"),
        ]
    )
    with pytest.raises(InvalidMoodleResponse) as caught:
        MoodleStructuredDatesClient(opener=opener).probe_diario_plan(
            "token-safe", term="2026-2", source_id=99
        )
    assert caught.value.reason == "diario_launch_encoding"


@pytest.mark.parametrize(
    "markup,reason",
    [
        ("<p>none</p>", "diario_launch_target"),
        (
            '<form method="post" action="https://sistemas.ufmg.br/diario/JasperServlet"></form>',
            "diario_launch_form",
        ),
        (
            """<form method="post" action="https://sistemas.ufmg.br/diario/JasperServlet">
            <input name="a" value="1"></form>
            <form method="post" action="https://sistemas.ufmg.br/diario/JasperServlet">""",
            "diario_launch_forms",
        ),
        (
            """<form method="post" action="https://sistemas.ufmg.br/diario/JasperServlet">
            <input name="bad name" value="1"></form>""",
            "diario_launch_field",
        ),
        (
            """<form method="post" action="https://sistemas.ufmg.br/diario/JasperServlet">
            <input name="a" value="1"><input name="a" value="2"></form>""",
            "diario_launch_field",
        ),
        (
            """<a href="https://sistemas.ufmg.br/diario/JasperServlet?a=1">one</a>
            <iframe src="https://sistemas.ufmg.br/diario/JasperServlet?a=2"></iframe>""",
            "diario_launch_targets",
        ),
    ],
)
def test_diario_form_parser_rejects_ambiguous_or_unbounded_forms(markup: str, reason: str) -> None:
    parser = _DiarioFormParser()
    with pytest.raises(InvalidMoodleResponse) as caught:
        parser.feed(markup)
        parser.result()
    assert caught.value.reason == reason


def test_diario_form_parser_ignores_untrusted_and_non_post_forms() -> None:
    parser = _DiarioFormParser()
    parser.feed(
        '<form method="get" action="https://sistemas.ufmg.br/diario/JasperServlet">'
        '<input name="ignored" value="1"></form>'
        '<a href="https://attacker.example/diario/JasperServlet">ignored</a>'
        '<form method="post" action="https://attacker.example/x"></form>'
    )
    with pytest.raises(InvalidMoodleResponse, match="invalid Moodle response"):
        parser.result()


@pytest.mark.parametrize(
    "url,content_type,body,exception,reason",
    [
        (
            "https://sistemas.ufmg.br/idp/login.jsp",
            "text/html",
            b"login",
            UFMGReauthenticationRequired,
            None,
        ),
        (
            "https://attacker.example/x",
            "application/pdf",
            b"%PDF-1.7%%EOF",
            InvalidMoodleResponse,
            "diario_response_url",
        ),
        (
            "https://sistemas.ufmg.br/diario/JasperServlet",
            "text/html",
            b"html",
            InvalidMoodleResponse,
            "diario_response_type",
        ),
        (
            "https://sistemas.ufmg.br/diario/JasperServlet",
            "application/pdf",
            b"not-pdf",
            InvalidMoodleResponse,
            "diario_response_pdf",
        ),
    ],
)
def test_diario_pdf_gate_classifies_every_rejected_response(
    url: str,
    content_type: str,
    body: bytes,
    exception: type[Exception],
    reason: str | None,
) -> None:
    with pytest.raises(exception) as caught:
        _require_diario_pdf(url, content_type, body)
    if reason is not None:
        assert isinstance(caught.value, InvalidMoodleResponse)
        assert caught.value.reason == reason


def test_diario_url_and_moodle_module_guards_reject_unsafe_shapes() -> None:
    assert _is_diario_url(None) is False
    assert _is_diario_url("x" * 8_193) is False
    assert _is_diario_url("https://user@sistemas.ufmg.br/diario/JasperServlet") is False
    assert _is_diario_url("https://sistemas.ufmg.br/diario/JasperServlet#x") is False
    assert _is_moodle_module(
        "https://virtual.ufmg.br/20262/mod/url/view.php?id=1",
        "/20262/mod/url/view.php",
    )
    assert not _is_moodle_module(
        "https://virtual.ufmg.br:444/20262/mod/url/view.php?id=1",
        "/20262/mod/url/view.php",
    )


def test_diario_url_catalog_maps_only_valid_course_module_targets_and_counts_warnings() -> None:
    valid = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
        "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
    )
    payload = json.dumps(
        {
            "urls": [
                {"coursemodule": 701, "externalurl": valid},
                {"coursemodule": 702, "externalurl": "https://example.org/"},
                {"coursemodule": 703, "externalurl": valid + "&extra=1"},
            ],
            "warnings": [{"warningcode": "ignored"}],
        }
    ).encode()

    targets, url_count, warning_count = _parse_diario_url_targets(payload)

    assert targets == {701: valid}
    assert url_count == 3
    assert warning_count == 1


def test_diario_url_catalog_makes_one_request_and_reuses_same_term_result() -> None:
    target = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
        "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
    )
    payload = json.dumps(
        {"urls": [{"coursemodule": 701, "externalurl": target}], "warnings": []}
    ).encode()
    opener = _Opener(
        [
            _Response(
                payload,
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            )
        ]
    )
    client = MoodleStructuredDatesClient(opener=opener)

    first = client.fetch_diario_url_targets(webservice_token="T" * 20, term="2026-2")
    second = client.fetch_diario_url_targets(webservice_token="T" * 20, term="2026-2")

    assert first == second == {701: target}
    assert len(opener.requests) == 1
    request = opener.requests[0][0]
    assert request.get_method() == "POST"
    assert b"wsfunction=mod_url_get_urls_by_courses" in request.data


def test_diario_url_catalog_failure_is_cached_and_reported_as_fallback() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    client = MoodleStructuredDatesClient(
        opener=_Opener([]),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )

    def unavailable(_request: Request) -> tuple[bytes, str, str]:
        raise MoodleUnavailable("offline")

    client._open = unavailable  # type: ignore[method-assign]

    assert client.fetch_diario_url_targets(webservice_token="T" * 20, term="2026-2") == {}
    assert client.fetch_diario_url_targets(webservice_token="T" * 20, term="2026-2") == {}
    assert any(event == "moodle_diario_url_catalog_unavailable" for event, _ in events)
    assert any(event == "moodle_diario_url_catalog_cache" for event, _ in events)


def test_diario_url_catalog_drops_duplicate_conflicting_module_links() -> None:
    prefix = (
        "https://sistemas.ufmg.br/diario/planoAula/relatorio/solicitar/"
        "solicitarRelatorioPlanoEnsino.do?"
    )
    first = prefix + "plt=20262&oft=1000057&tac=DIG&aac=ELE631&trm=TAPO"
    second = prefix + "plt=20262&oft=1000058&tac=DIG&aac=MAT002&trm=TAPO"
    payload = json.dumps(
        {
            "urls": [
                {"coursemodule": 701, "externalurl": first},
                {"coursemodule": 701, "externalurl": second},
            ]
        }
    ).encode()

    targets, url_count, warning_count = _parse_diario_url_targets(payload)

    assert targets == {}
    assert url_count == 2
    assert warning_count == 0


@pytest.mark.parametrize(
    "payload,reason",
    [
        (b"not-json", "diario_url_json"),
        (b"[]", "diario_url_response_shape"),
        (b'{"urls":{}}', "diario_url_list_shape"),
        (b'{"urls":[],"warnings":{}}', "diario_url_warnings_shape"),
        (b'{"urls":[null]}', "diario_url_item_shape"),
    ],
)
def test_diario_url_catalog_rejects_malformed_response_shapes(payload: bytes, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_diario_url_targets(payload)
    assert caught.value.reason == reason


def test_diario_url_catalog_rejects_empty_or_oversized_payloads() -> None:
    for payload in (b"", b"x" * (module.MAX_RESPONSE_BYTES + 1)):
        with pytest.raises(InvalidMoodleResponse) as caught:
            _parse_diario_url_targets(payload)
        assert caught.value.reason == "diario_url_response_size"


def test_diario_url_catalog_skips_invalid_course_module_ids() -> None:
    payload = json.dumps(
        {"urls": [{"coursemodule": True, "externalurl": "https://example.org"}]}
    ).encode()
    assert _parse_diario_url_targets(payload) == ({}, 1, 0)


@pytest.mark.parametrize("source_id", [0, True, 2_147_483_648])
def test_diario_probe_rejects_invalid_source_ids(source_id: object) -> None:
    with pytest.raises(ValueError, match="invalid Diario source"):
        MoodleStructuredDatesClient(opener=_Opener([])).probe_diario_plan(
            "token-safe",
            term="2026-2",
            source_id=source_id,  # type: ignore[arg-type]
        )


def _calendar_response() -> bytes:
    data = {
        "weeks": [
            {
                "days": [
                    {
                        "events": [
                            {
                                "id": 910,
                                "name": "Trabalho pr\u00e1tico 1",
                                "timestart": 1792710000,
                                "course": {
                                    "id": 3701,
                                    "shortname": "DCC203 - POO",
                                    "fullname": "Programa\u00e7\u00e3o Orientada a Objetos",
                                },
                                "modulename": "assign",
                            },
                            {
                                "id": 911,
                                "name": "Question\u00e1rio 2",
                                "timestart": 1793314800,
                                "course": {
                                    "id": 3701,
                                    "shortname": "DCC203 - POO",
                                    "fullname": "Programa\u00e7\u00e3o Orientada a Objetos",
                                },
                                "modulename": "quiz",
                            },
                        ]
                    }
                ]
            }
        ]
    }
    return json.dumps([{"error": False, "data": data}]).encode()


def _mobile_callback(root: str, passport: str, *, private_token: str = "aaaaaaaaaaaaaaaa") -> str:
    site_id = md5(f"https://virtual.ufmg.br{root}{passport}".encode()).hexdigest()
    payload = f"{site_id}:::bbbbbbbbbbbbbbbb:::{private_token}".encode()
    return f"moodlemobile://token={b64encode(payload).decode()}"


def test_mobile_capability_probe_returns_only_non_secret_capabilities(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    passport = "a" * 32
    callback = _mobile_callback("/20262", passport)
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(b"", callback),
            _Response(
                json.dumps(
                    {
                        "downloadfiles": 1,
                        "userprivateaccesskey": "cccccccccccccccc",
                    }
                ).encode(),
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
        ]
    )
    monkeypatch.setattr(module, "token_hex", lambda _length: passport)

    authorization = MoodleStructuredDatesClient(opener=opener).authorize_mobile_download(
        "token-safe",
        term="2026-2",
    )

    assert authorization == MoodleMobileAuthorization(
        webservice_token="bbbbbbbbbbbbbbbb",
        private_token="aaaaaaaaaaaaaaaa",
        direct_download_supported=True,
        download_files=True,
        private_file_access=True,
    )
    assert authorization.safe_capabilities() == {
        "direct_download_supported": True,
        "download_files": True,
        "private_file_access": True,
        "webservice_token_issued": True,
    }
    assert "bbbbbbbbbbbbbbbb" not in repr(authorization.safe_capabilities())
    launch_request = opener.requests[2][0]
    assert launch_request.full_url.startswith(
        "https://virtual.ufmg.br/20262/admin/tool/mobile/launch.php?"
    )
    site_info_request = opener.requests[3][0]
    assert site_info_request.full_url == (
        "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    )
    assert b"core_webservice_get_site_info" in site_info_request.data
    assert b"moodlewssettingfileurl=1" in site_info_request.data


@pytest.mark.parametrize(
    ("callback", "reason"),
    [
        ("https://attacker.example/token=value", "mobile_callback_origin"),
        ("moodlemobile://token=not-base64!", "mobile_callback_encoding"),
        (
            "moodlemobile://token=" + b64encode(b"wrong:::bbbbbbbbbbbbbbbb").decode(),
            "mobile_callback_site",
        ),
    ],
)
def test_mobile_capability_probe_rejects_untrusted_callbacks(
    monkeypatch: pytest.MonkeyPatch,
    callback: str,
    reason: str,
) -> None:
    monkeypatch.setattr(module, "token_hex", lambda _length: "a" * 32)
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(b"", callback),
        ]
    )

    with pytest.raises(InvalidMoodleResponse) as captured:
        MoodleStructuredDatesClient(opener=opener).authorize_mobile_download(
            "token-safe",
            term="2026-2",
        )

    assert captured.value.reason == reason


def test_mobile_capability_probe_accepts_redirect_and_reports_missing_private_access(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    passport = "b" * 32
    callback = _mobile_callback("/20262", passport, private_token="")
    callback = (
        "moodlemobile://token="
        + b64encode(
            b64decode(callback.removeprefix("moodlemobile://token=")).rsplit(b":::", 1)[0]
        ).decode()
    )
    headers = Message()
    headers["Location"] = callback
    redirect = HTTPError("https://virtual.ufmg.br/20262/launch", 303, "redirect", headers, None)
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            redirect,
            _Response(
                b'{"downloadfiles":0,"userprivateaccesskey":""}',
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
        ]
    )
    monkeypatch.setattr(module, "token_hex", lambda _length: passport)

    result = MoodleStructuredDatesClient(opener=opener).authorize_mobile_download(
        "token-safe",
        term="2026-2",
    )

    assert result.direct_download_supported is False
    assert result.download_files is False
    assert result.private_file_access is False


@pytest.mark.parametrize(
    ("response", "reason"),
    [
        (OSError("offline"), None),
        (HTTPError("https://virtual.ufmg.br", 500, "failure", Message(), None), None),
        (
            _Response(
                b"not json",
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
            "site_info_json",
        ),
        (
            _Response(
                b'{"exception":"denied"}',
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
            "site_info_rejected",
        ),
        (
            _Response(
                b"[]",
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            ),
            "site_info_rejected",
        ),
    ],
)
def test_mobile_capability_probe_maps_launch_and_site_info_failures(
    monkeypatch: pytest.MonkeyPatch,
    response: _Response | OSError,
    reason: str | None,
) -> None:
    passport = "c" * 32
    callback = _mobile_callback("/20262", passport)
    responses: list[_Response | OSError] = [
        _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
        _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
    ]
    if isinstance(response, HTTPError) or reason is None:
        responses.append(response)
    else:
        responses.extend([_Response(b"", callback), response])
    monkeypatch.setattr(module, "token_hex", lambda _length: passport)

    expected = MoodleUnavailable if reason is None else InvalidMoodleResponse
    with pytest.raises(expected) as captured:
        MoodleStructuredDatesClient(opener=_Opener(responses)).authorize_mobile_download(
            "token-safe",
            term="2026-2",
        )

    if reason is not None:
        assert captured.value.reason == reason


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        (b"too:::many:::token1234567890:::parts", "mobile_callback_shape"),
        (b"SITE:::short", "mobile_callback_site"),
    ],
)
def test_mobile_token_payload_rejects_invalid_shape_or_site(payload: bytes, reason: str) -> None:
    callback = "moodlemobile://token=" + b64encode(payload).decode()
    with pytest.raises(InvalidMoodleResponse) as captured:
        _mobile_tokens(callback, "/20262", "passport")
    assert captured.value.reason == reason


def test_mobile_token_payload_rejects_invalid_tokens() -> None:
    passport = "passport"
    site_id = md5(f"https://virtual.ufmg.br/20262{passport}".encode()).hexdigest()
    with pytest.raises(InvalidMoodleResponse) as webservice_error:
        _mobile_tokens(
            "moodlemobile://token=" + b64encode(f"{site_id}:::short".encode()).decode(),
            "/20262",
            passport,
        )
    assert webservice_error.value.reason == "mobile_webservice_token"

    with pytest.raises(InvalidMoodleResponse) as private_error:
        _mobile_tokens(
            "moodlemobile://token="
            + b64encode(f"{site_id}:::bbbbbbbbbbbbbbbb:::short".encode()).decode(),
            "/20262",
            passport,
        )
    assert private_error.value.reason == "mobile_private_token"


def test_lists_module_files_with_private_file_urls_without_exposing_ws_token() -> None:
    response = [
        {
            "id": 44,
            "modules": [
                {
                    "id": 701,
                    "modname": "resource",
                    "contents": [
                        {
                            "type": "file",
                            "filename": "Plano de ensino.pdf",
                            "fileurl": (
                                "https://virtual.ufmg.br/20262/webservice/pluginfile.php/"
                                "700/mod_resource/content/1/plano.pdf?forcedownload=1&token=unsafe"
                            ),
                            "filesize": 12345,
                            "mimetype": "application/pdf",
                        }
                    ],
                }
            ],
        }
    ]
    opener = _Opener(
        [
            _Response(
                json.dumps(response).encode(),
                "https://virtual.ufmg.br/20262/webservice/rest/server.php",
                content_type="application/json",
            )
        ]
    )

    files = MoodleStructuredDatesClient(opener=opener).list_module_files(
        webservice_token="bbbbbbbbbbbbbbbb",
        private_token="aaaaaaaaaaaaaaaa",
        term="2026-2",
        course_id=3701,
        source_id=701,
    )

    assert files == [
        {
            "name": "Plano de ensino.pdf",
            "url": (
                "https://virtual.ufmg.br/20262/tokenpluginfile.php/"
                "aaaaaaaaaaaaaaaa/700/mod_resource/content/1/plano.pdf?forcedownload=1"
            ),
            "size": 12345,
            "mime_type": "application/pdf",
        }
    ]
    request = opener.requests[0][0]
    assert request.full_url == "https://virtual.ufmg.br/20262/webservice/rest/server.php"
    assert b"core_course_get_contents" in request.data
    assert b"courseid=3701" in request.data
    assert b"options%5B0%5D%5Bname%5D=cmid" in request.data
    assert b"options%5B0%5D%5Bvalue%5D=701" in request.data
    assert b"bbbbbbbbbbbbbbbb" in request.data
    assert "bbbbbbbbbbbbbbbb" not in repr(files)


def test_course_contents_bulk_parser_returns_token_free_activity_snapshot_details() -> None:
    payload = [
        {
            "modules": [
                {
                    "id": 701,
                    "name": "Enviar protótipo",
                    "modname": "assign",
                    "description": "<p>Leia <strong>o enunciado</strong>.</p>",
                    "dates": [
                        {"label": "Vencimento", "timestamp": 1_795_000_000},
                        {"label": "Aberto", "timestamp": 1_794_000_000},
                    ],
                    "contents": [
                        {
                            "type": "file",
                            "filename": "enunciado.pdf",
                            "fileurl": (
                                "https://virtual.ufmg.br/20262/webservice/pluginfile.php/"
                                "700/mod_assign/intro/0/enunciado.pdf?token=ignored"
                            ),
                        },
                        {"type": "folder", "filename": "ignored"},
                    ],
                },
                {
                    "id": 702,
                    "name": "Prova 1",
                    "modname": "quiz",
                    "description": "<div>Questões</div>",
                    "dates": [],
                    "contents": [],
                },
                {"id": 703, "name": "Fórum", "modname": "forum"},
                {"id": 704, "name": "Oculta", "modname": "assign", "uservisible": False},
            ]
        }
    ]

    parsed = _parse_course_activity_contents(json.dumps(payload).encode(), root="/20262")

    assert set(parsed) == {"701", "702"}
    assert parsed["701"]["description"] == "Leia o enunciado ."
    assert parsed["701"]["has_due_date"] is True
    assert parsed["701"]["submission_state"] == "unknown"
    assert parsed["701"]["attachments"] == [
        {
            "name": "enunciado.pdf",
            "url": (
                "https://virtual.ufmg.br/20262/pluginfile.php/700/mod_assign/intro/0/enunciado.pdf"
            ),
        }
    ]
    assert "token=" not in repr(parsed)


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        (b"not-json", "course_contents_shape"),
        (json.dumps([None]).encode(), "course_section_shape"),
        (json.dumps([{"modules": None}]).encode(), "course_contents_modules"),
        (
            json.dumps([{"modules": [{"modname": "assign", "id": 1, "name": ""}]}]).encode(),
            "course_activity_fields",
        ),
        (
            json.dumps(
                [
                    {
                        "modules": [
                            {
                                "id": 701,
                                "name": "A",
                                "modname": "assign",
                                "dates": [{"label": "Vencimento", "timestamp": "bad"}],
                                "contents": [],
                            }
                        ]
                    }
                ]
            ).encode(),
            "course_activity_date_fields",
        ),
        (
            json.dumps(
                [
                    {
                        "modules": [
                            {
                                "id": 701,
                                "name": "A",
                                "modname": "assign",
                                "dates": [],
                                "contents": [
                                    {
                                        "type": "file",
                                        "filename": "a.pdf",
                                        "fileurl": "https://attacker.example/a.pdf",
                                    }
                                ],
                            }
                        ]
                    }
                ]
            ).encode(),
            "module_file_url",
        ),
    ],
)
def test_course_contents_bulk_parser_rejects_malformed_shapes(payload: bytes, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_course_activity_contents(payload, root="/20262")
    assert caught.value.reason == reason


def test_course_contents_bulk_parser_rejects_conflicts_and_nested_limits() -> None:
    for payload in [{}, [{}] * 101]:
        with pytest.raises(InvalidMoodleResponse) as caught:
            _parse_course_activity_contents(json.dumps(payload).encode(), root="/20262")
        assert caught.value.reason == "course_contents_shape"

    duplicate = {
        "modules": [
            {
                "id": 701,
                "name": "A",
                "modname": "assign",
                "description": "one",
                "dates": [],
                "contents": [],
            },
            {
                "id": 701,
                "name": "B",
                "modname": "assign",
                "description": "two",
                "dates": [],
                "contents": [],
            },
        ]
    }
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_course_activity_contents(json.dumps([duplicate]).encode(), root="/20262")
    assert caught.value.reason == "course_activity_conflict"

    invalid_dates = [
        {"modules": [{"id": 701, "name": "A", "modname": "assign", "dates": None}]},
        {
            "modules": [
                {
                    "id": 701,
                    "name": "A",
                    "modname": "assign",
                    "dates": [{"label": "Due", "timestamp": -1}],
                }
            ]
        },
    ]
    for section in invalid_dates:
        with pytest.raises(InvalidMoodleResponse):
            _parse_course_activity_contents(json.dumps([section]).encode(), root="/20262")

    non_mapping_date = {"modules": [{"id": 701, "name": "A", "modname": "assign", "dates": [None]}]}
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_course_activity_contents(json.dumps([non_mapping_date]).encode(), root="/20262")
    assert caught.value.reason == "course_activity_date"

    missing_contents = {
        "modules": [
            {
                "id": 701,
                "name": "A",
                "modname": "assign",
                "dates": [],
                "contents": None,
            }
        ]
    }
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_course_activity_contents(json.dumps([missing_contents]).encode(), root="/20262")
    assert caught.value.reason == "course_activity_contents"

    invalid_attachment = {
        "modules": [
            {
                "id": 701,
                "name": "A",
                "modname": "assign",
                "dates": [],
                "contents": [{"type": "file", "filename": ""}],
            }
        ]
    }
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_course_activity_contents(json.dumps([invalid_attachment]).encode(), root="/20262")
    assert caught.value.reason == "course_activity_attachment_name"

    duplicate_files = {
        "modules": [
            {
                "id": 701,
                "name": "A",
                "modname": "assign",
                "dates": [],
                "contents": [
                    {
                        "type": "file",
                        "filename": "A.pdf",
                        "fileurl": "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_assign/content/1/a.pdf",
                    },
                    {
                        "type": "file",
                        "filename": "B.pdf",
                        "fileurl": "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_assign/content/1/a.pdf",
                    },
                ],
            }
        ]
    }
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_course_activity_contents(json.dumps([duplicate_files]).encode(), root="/20262")
    assert caught.value.reason == "course_activity_attachment_conflict"


def test_canonical_file_url_strips_tokenpluginfile_token_and_rejects_bad_paths() -> None:
    tokenized = (
        "https://virtual.ufmg.br/20262/tokenpluginfile.php/"
        "aaaaaaaaaaaaaaaa/1/mod_assign/content/1/a.pdf"
    )
    assert module._canonical_file_url(tokenized, "/20262").endswith(
        "/20262/pluginfile.php/1/mod_assign/content/1/a.pdf"
    )
    short_quiz_intro = "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_quiz/intro/logo.png"
    assert module._canonical_file_url(short_quiz_intro, "/20262").endswith(
        "/20262/pluginfile.php/1/mod_quiz/intro/logo.png"
    )
    assert module._private_file_url(short_quiz_intro, "/20262", "a" * 16).endswith(
        "/tokenpluginfile.php/" + "a" * 16 + "/1/mod_quiz/intro/logo.png?forcedownload=1"
    )
    for url in [
        None,
        "https://virtual.ufmg.br/20262/not-pluginfile/1/mod_assign/content/1/a.pdf",
        "https://virtual.ufmg.br/20262/tokenpluginfile.php/short/1/mod_assign/content/1/a.pdf",
        "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_assign/content/../a.pdf",
        "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_assign/intro/a.pdf",
    ]:
        with pytest.raises(ValueError, match="module_file_url"):
            module._canonical_file_url(url, "/20262")


def test_activity_updates_parser_returns_changed_course_module_ids() -> None:
    payload = [
        {
            "error": False,
            "data": {
                "instances": [
                    {"id": 701, "updates": [{"name": "content", "timeupdated": 1}]},
                    {"id": 702, "updates": []},
                ]
            },
        }
    ]
    assert _parse_activity_updates(json.dumps(payload).encode()) == {701}


def test_activity_updates_parser_accepts_moodle_inner_json_and_rejects_nested_shapes() -> None:
    inner = json.dumps({"instances": [{"id": 701, "updates": []}]})
    assert _parse_activity_updates(json.dumps([{"error": False, "data": inner}]).encode()) == set()
    malformed = [
        {"error": False, "data": "not-json"},
        {"error": False, "data": []},
        {"error": False, "data": {"instances": {}}},
        {"error": False, "data": {"instances": [None]}},
        {"error": False, "data": {"instances": [{"id": 701, "updates": {}}]}},
    ]
    for item in malformed:
        with pytest.raises(InvalidMoodleResponse):
            _parse_activity_updates(json.dumps([item]).encode())
    oversized = "x" * (module.MAX_RESPONSE_BYTES + 1)
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_activity_updates(json.dumps([{"error": False, "data": oversized}]).encode())
    assert caught.value.reason == "activity_updates_data"


def test_activity_updates_since_validates_course_and_timestamp() -> None:
    client = MoodleStructuredDatesClient(opener=_Opener([]))
    for course_id in [True, 0, -1, 2_147_483_648]:
        with pytest.raises(InvalidMoodleResponse, match="invalid Moodle response") as caught:
            client.activity_updates_since("token", term="2026-2", course_id=course_id, since=1)
        assert caught.value.reason == "activity_updates_course_id"
    with pytest.raises(InvalidMoodleResponse) as caught:
        client.activity_updates_since("token", term="2026-2", course_id=1, since=-1)
    assert caught.value.reason == "activity_updates_since"


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        (b"not-json", "activity_updates_shape"),
        (json.dumps([]).encode(), "activity_updates_call_count"),
        (json.dumps([{"error": True}]).encode(), "activity_updates_upstream_error"),
        (json.dumps([{"error": False, "data": {}}]).encode(), "activity_updates_instances"),
        (
            json.dumps(
                [{"error": False, "data": {"instances": [{"id": 0, "updates": []}]}}]
            ).encode(),
            "activity_updates_instance_id",
        ),
    ],
)
def test_activity_updates_parser_rejects_malformed_shapes(payload: bytes, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_activity_updates(payload)
    assert caught.value.reason == reason


def test_activity_updates_since_and_bulk_client_use_official_endpoints() -> None:
    response = [
        {
            "id": 1,
            "name": "Section",
            "modules": [
                {
                    "id": 701,
                    "name": "A",
                    "modname": "assign",
                    "description": "A",
                    "dates": [],
                    "contents": [],
                }
            ],
        }
    ]

    class Client(MoodleStructuredDatesClient):
        def _connect(self, token, term):
            return "/20262", "ajax", "sesskey-safe"

        def _ajax(self, root, path, key, calls):
            assert calls[0]["methodname"] == "core_course_get_updates_since"
            assert calls[0]["args"] == {"courseid": 3701, "since": 123, "filter": []}
            return json.dumps(
                [{"error": False, "data": {"instances": [{"id": 701, "updates": [{}]}]}}]
            ).encode()

        def _open(self, request):
            assert request.full_url == "https://virtual.ufmg.br/20262/webservice/rest/server.php"
            assert b"wsfunction=core_course_get_contents" in request.data
            assert b"courseid=3701" in request.data
            return json.dumps(response).encode(), request.full_url, "application/json"

    client = Client()
    assert client.activity_updates_since("session", term="2026-2", course_id=3701, since=123) == {
        701
    }
    bulk = client.fetch_course_activity_bulk(
        webservice_token="b" * 16,
        private_token="a" * 16,
        term="2026-2",
        course_id=3701,
    )
    assert set(bulk) == {"701"}
    assert bulk["701"]["attachments"] == []


def test_activity_module_bulk_uses_the_official_assignment_service() -> None:
    payload = {
        "courses": [
            {
                "id": 3701,
                "assignments": [
                    {
                        "id": 9001,
                        "cmid": 701,
                        "name": "Lista 1",
                        "intro": "<p>Requisitos da lista</p>",
                        "activity": "<p>Resolver exercícios</p>",
                        "duedate": 1_798_000_000,
                        "introattachments": [
                            {
                                "filename": "lista.pdf",
                                "fileurl": (
                                    "https://virtual.ufmg.br/20262/pluginfile.php/"
                                    "1/mod_assign/introattachment/0/lista.pdf"
                                ),
                            }
                        ],
                        "activityattachments": [],
                    }
                ],
            }
        ],
        "warnings": [
            {
                "warningcode": "1",
                "item": "module",
                "itemid": 81003,
                "warningstring": "omitted from module response",
            }
        ],
    }

    class Client(MoodleStructuredDatesClient):
        def _open(self, request):
            assert request.full_url == "https://virtual.ufmg.br/20262/webservice/rest/server.php"
            assert b"wsfunction=mod_assign_get_assignments" in request.data
            assert b"courseids%5B0%5D=3701" in request.data
            return json.dumps(payload).encode(), request.full_url, "application/json"

    logs = []
    client = Client(telemetry=lambda event, fields: logs.append((event, dict(fields))))
    details = client.fetch_course_activity_module_bulk(
        webservice_token="b" * 16,
        private_token="a" * 16,
        term="2026-2",
        course_id=3701,
        kind="assign",
    )
    assert details["701"]["description"] == "Requisitos da lista\n\nResolver exercícios"
    assert details["701"]["_bulk_description_present"] is True
    assert details["701"]["_bulk_attachments_present"] is True
    assert details["701"]["_bulk_assignment_id"] == 9001
    assert details["701"]["attachments"][0]["name"] == "lista.pdf"
    response = next(fields for event, fields in logs if event == "moodle_activity_module_response")
    assert response["endpoint"] == "mod_assign_get_assignments"
    assert response["returned_count"] == 1
    assert response["warning_count"] == 1
    assert response["warnings"] == [{"warning_code": "1", "item": "module", "item_id": 81003}]


@pytest.mark.parametrize(
    ("payload", "expected"),
    [
        (b"not json", []),
        (b"[]", []),
        (b'{"warnings":{}}', []),
        (
            b'{"warnings":[null,{"warningcode":"","item":"bad item","itemid":0},'
            b'{"warningcode":12,"item":"module","itemid":1,"warningstring":"omit"}]}',
            [{"warning_code": "12", "item": "module", "item_id": 1}],
        ),
    ],
)
def test_activity_module_warning_summary_keeps_only_allowlisted_fields(payload, expected):
    assert module._activity_module_warning_summary(payload) == expected


def test_assignment_submission_bulk_uses_student_status_requests_and_normalizes_states() -> None:
    payloads = {
        9001: {"lastattempt": {"submission": {"status": "submitted"}}},
        9002: {"lastattempt": {"submission": {"status": "draft"}}},
        9003: {},
        9004: {"lastattempt": {"submission": {"status": "reviewed"}}},
    }

    class Client(MoodleStructuredDatesClient):
        def _open(self, request):
            assert request.full_url == "https://virtual.ufmg.br/20262/webservice/rest/server.php"
            assert b"wsfunction=mod_assign_get_submission_status" in request.data
            assignment_id = int(parse_qs(request.data.decode())["assignid"][0])
            return (
                json.dumps(payloads[assignment_id]).encode(),
                request.full_url,
                "application/json",
            )

    result = Client().fetch_assignment_submissions_bulk(
        webservice_token="b" * 16,
        term="2026-2",
        assignment_ids=[9004, 9001, 9002, 9003],
    )
    assert result["9001"]["submission_state"] == "submitted"
    assert result["9002"]["submission_state"] == "draft"
    assert result["9003"]["submission_state"] == "not_submitted"
    assert result["9004"]["submission_state"] == "unknown"
    assert result["_bulk_failed_assignment_ids"] == []


def test_legacy_assignment_submission_parser_normalizes_all_statuses() -> None:
    result = module._parse_assignment_submissions_bulk(
        json.dumps(
            {
                "assignments": [
                    {"assignmentid": 1, "submissions": []},
                    {"assignmentid": 2, "submissions": [{"status": "new"}]},
                    {"assignmentid": 3, "submissions": [{"status": "draft"}]},
                    {"assignmentid": 4, "submissions": [{"status": "submitted"}]},
                    {"assignmentid": 5, "submissions": [{"status": "reviewed"}]},
                ]
            }
        ).encode()
    )
    assert result["1"]["submission_state"] == "not_submitted"
    assert result["2"]["submission_state"] == "not_submitted"
    assert result["3"]["submission_state"] == "draft"
    assert result["4"]["submission_state"] == "submitted"
    assert result["5"]["submission_state"] == "unknown"


def test_assignment_submission_bulk_validates_token_and_ids() -> None:
    client = MoodleStructuredDatesClient(opener=_Opener([]))
    with pytest.raises(ValueError, match="invalid Moodle webservice token"):
        client.fetch_assignment_submissions_bulk(
            webservice_token="short", term="2026-2", assignment_ids=[1]
        )
    with pytest.raises(InvalidMoodleResponse) as caught:
        client.fetch_assignment_submissions_bulk(
            webservice_token="b" * 16, term="2026-2", assignment_ids=[]
        )
    assert caught.value.reason == "assignment_submission_ids"
    with pytest.raises(InvalidMoodleResponse) as caught:
        client.fetch_assignment_submissions_bulk(
            webservice_token="b" * 16, term="2026-2", assignment_ids=[0]
        )
    assert caught.value.reason == "assignment_submission_id"


def test_assignment_submission_bulk_keeps_partial_results_when_student_status_fails() -> None:
    class Client(MoodleStructuredDatesClient):
        def _open(self, request):
            assignment_id = int(parse_qs(request.data.decode())["assignid"][0])
            if assignment_id == 9001:
                raise InvalidMoodleResponse("student_status_forbidden")
            if assignment_id == 9002:
                raise RuntimeError("temporary Moodle failure")
            return (
                b'{"lastattempt":{"submission":{"status":"submitted"}}}',
                request.full_url,
                "application/json",
            )

    result = Client().fetch_assignment_submissions_bulk(
        webservice_token="b" * 16,
        term="2026-2",
        assignment_ids=[9001, 9002, 9003],
    )
    assert result["9003"]["submission_state"] == "submitted"
    assert result["_bulk_failed_assignment_ids"] == [9001, 9002]


@pytest.mark.parametrize(
    "payload",
    [
        {},
        {"lastattempt": {}},
        {"lastattempt": {"submission": {"status": ""}}},
        {"lastattempt": {"submission": {"status": "new"}}},
        {"lastattempt": {"submission": {"status": "draft"}}},
        {"lastattempt": {"submission": {"status": "submitted"}}},
        {"lastattempt": {"teamsubmission": {"status": "submitted"}}},
        {"lastattempt": {"submission": {"status": "reviewed"}}},
    ],
)
def test_assignment_submission_status_parser_accepts_student_contract(
    payload: dict[str, object],
) -> None:
    result = module._parse_assignment_submission_status(json.dumps(payload).encode())
    assert result["_bulk_submission_complete"] is True


def test_assignment_submission_status_parser_keeps_reopened_attempt_pending() -> None:
    result = module._parse_assignment_submission_status(
        b'{"lastattempt":{"submission":{"status":"reopened"}}}'
    )
    assert result["submission_state"] == "not_submitted"
    assert result["submission_text"] == "Envio reaberto"


@pytest.mark.parametrize(
    "payload",
    [
        b'{"exception":"forbidden"}',
        b'{"lastattempt":[]}',
        b'{"lastattempt":{"submission":[]}}',
        b'{"lastattempt":{"submission":{"status":1}}}',
        b"not-json",
    ],
)
def test_assignment_submission_status_parser_rejects_unsafe_shapes(payload: bytes) -> None:
    with pytest.raises(InvalidMoodleResponse):
        module._parse_assignment_submission_status(payload)


def test_assignment_submission_parser_rejects_conflicting_duplicate() -> None:
    payload = {
        "assignments": [
            {"assignmentid": 1, "submissions": [{"status": "draft"}]},
            {"assignmentid": 1, "submissions": [{"status": "submitted"}]},
        ]
    }
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_assignment_submissions_bulk(json.dumps(payload).encode())
    assert caught.value.reason == "assignment_submission_conflict"


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        (b"not-json", "assignment_submission_shape"),
        (json.dumps({"exception": "forbidden"}).encode(), "assignment_submission_upstream_error"),
        (json.dumps({"assignments": "bad"}).encode(), "assignment_submission_assignments"),
        (json.dumps({"assignments": [None]}).encode(), "assignment_submission_assignment"),
        (
            json.dumps({"assignments": [{"assignmentid": 0}]}).encode(),
            "assignment_submission_id",
        ),
        (
            json.dumps({"assignments": [{"assignmentid": 1, "submissions": "bad"}]}).encode(),
            "assignment_submission_items",
        ),
        (
            json.dumps({"assignments": [{"assignmentid": 1, "submissions": [None]}]}).encode(),
            "assignment_submission_item",
        ),
        (
            json.dumps(
                {"assignments": [{"assignmentid": 1, "submissions": [{"status": 1}]}]}
            ).encode(),
            "assignment_submission_status",
        ),
    ],
)
def test_assignment_submission_bulk_parser_rejects_unsafe_shapes(
    payload: bytes, reason: str
) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_assignment_submissions_bulk(payload)
    assert caught.value.reason == reason


def test_activity_module_bulk_rejects_unsupported_kind_before_network() -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        MoodleStructuredDatesClient().fetch_course_activity_module_bulk(
            webservice_token="b" * 16,
            private_token="a" * 16,
            term="2026-2",
            course_id=3701,
            kind="page",
        )

    assert caught.value.reason == "activity_module_kind"


@pytest.mark.parametrize(
    ("kind", "payload", "reason"),
    [
        ("assign", {"courses": [{"assignments": [{"cmid": "701"}]}]}, "activity_module_id"),
        ("quiz", {"quizzes": [{"id": 701}]}, "activity_module_id"),
        ("assign", {"courses": [{"assignments": "bad"}]}, "activity_module_items"),
        ("assign", {"exception": "forbidden"}, "activity_module_upstream_error"),
    ],
)
def test_activity_module_bulk_rejects_unsafe_shapes(
    kind: str, payload: object, reason: str
) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_activity_module_bulk(json.dumps(payload).encode(), root="/20262", kind=kind)
    assert caught.value.reason == reason


def test_activity_module_bulk_covers_quiz_dates_and_introfiles() -> None:
    payload = {
        "quizzes": [
            {
                "coursemodule": 702,
                "name": "Prova 1",
                "intro": "<p>Questões</p>",
                "introfiles": [
                    {
                        "filename": "questoes.pdf",
                        "fileurl": (
                            "https://virtual.ufmg.br/20262/webservice/pluginfile.php/"
                            "702/mod_quiz/intro/questoes.pdf"
                        ),
                    }
                ],
                "timeopen": 1_798_000_000,
                "timeclose": 1_798_100_000,
            }
        ],
        "warnings": [],
    }

    result = _parse_activity_module_bulk(json.dumps(payload).encode(), root="/20262", kind="quiz")

    assert result["702"]["description"] == "Questões"
    assert result["702"]["has_due_date"] is True
    assert result["702"]["_bulk_attachments_present"] is True
    assert result["702"]["attachments"] == [
        {
            "name": "questoes.pdf",
            "url": ("https://virtual.ufmg.br/20262/pluginfile.php/702/mod_quiz/intro/questoes.pdf"),
        }
    ]


@pytest.mark.parametrize(
    ("kind", "payload", "expected_key"),
    [
        (
            "assign",
            {
                "courses": [
                    {
                        "id": 3701,
                        "assignments": [
                            {
                                "id": 9001,
                                "cmid": 701,
                                "name": "Lista",
                                "intro": "A",
                                "introfiles": [],
                            }
                        ],
                    },
                    {
                        "id": 4953,
                        "assignments": [
                            {
                                "id": 9002,
                                "cmid": 702,
                                "name": "Exercício",
                                "intro": "B",
                                "introfiles": [],
                            }
                        ],
                    },
                ]
            },
            "4953:702",
        ),
        (
            "quiz",
            {
                "quizzes": [
                    {
                        "course": 3701,
                        "coursemodule": 701,
                        "name": "Prova",
                        "intro": "A",
                        "introfiles": [],
                    },
                    {
                        "course": 4953,
                        "coursemodule": 702,
                        "name": "Questionário",
                        "intro": "B",
                        "introfiles": [],
                    },
                ]
            },
            "4953:702",
        ),
    ],
)
def test_activity_module_bulk_maps_each_item_to_its_course(kind, payload, expected_key):
    result = _parse_activity_module_bulk(
        json.dumps(payload).encode(),
        root="/20262",
        kind=kind,
        course_ids={3701, 4953},
    )

    assert set(result) == {"3701:701", expected_key}
    assert result[expected_key]["_bulk_course_id"] == 4953


def test_activity_module_bulk_batch_rejects_items_outside_requested_courses():
    payload = {
        "quizzes": [
            {
                "course": 9999,
                "coursemodule": 702,
                "name": "Questionário",
                "intro": "",
                "introfiles": [],
            }
        ]
    }

    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_activity_module_bulk(
            json.dumps(payload).encode(), root="/20262", kind="quiz", course_ids={3701}
        )

    assert caught.value.reason == "activity_module_course"


@pytest.mark.parametrize(
    ("course_ids", "kind", "reason"),
    [
        ([], "assign", "activity_module_course_ids"),
        ([0], "assign", "activity_module_course_id"),
        ([1], "unsupported", "activity_module_kind"),
    ],
)
def test_activity_module_bulk_batch_validates_request(course_ids, kind, reason):
    with pytest.raises(InvalidMoodleResponse) as caught:
        MoodleStructuredDatesClient().fetch_activity_modules_bulk(
            webservice_token="b" * 16,
            private_token="a" * 16,
            term="2026-2",
            course_ids=course_ids,
            kind=kind,
        )

    assert caught.value.reason == reason


def test_activity_module_bulk_batch_sends_all_course_ids_in_one_request():
    payload = {
        "quizzes": [
            {
                "course": 3701,
                "coursemodule": 701,
                "name": "Prova",
                "intro": "",
                "introfiles": [],
            },
            {
                "course": 4953,
                "coursemodule": 702,
                "name": "Questionário",
                "intro": "",
                "introfiles": [],
            },
        ],
        "warnings": [],
    }

    class Client(MoodleStructuredDatesClient):
        def _open(self, request):
            params = parse_qs(request.data.decode())
            assert params["courseids[0]"] == ["3701"]
            assert params["courseids[1]"] == ["4953"]
            return json.dumps(payload).encode(), request.full_url, "application/json"

    result = Client().fetch_activity_modules_bulk(
        webservice_token="b" * 16,
        private_token="a" * 16,
        term="2026-2",
        course_ids=[4953, 3701, 4953],
        kind="quiz",
    )

    assert set(result) == {"3701:701", "4953:702"}


def test_assignment_bulk_accepts_ufmg_student_payload_without_optional_activity_fields() -> None:
    payload = {
        "courses": [
            {
                "id": 3701,
                "assignments": [
                    {
                        "id": 9001,
                        "cmid": 701,
                        "name": "Lista 1",
                        "intro": "Enunciado da lista",
                        "introattachments": [
                            {
                                "filename": "lista.pdf",
                                "fileurl": (
                                    "https://virtual.ufmg.br/20262/webservice/pluginfile.php/"
                                    "320072/mod_assign/introattachment/0/lista.pdf"
                                ),
                            }
                        ],
                        "introfiles": [],
                        "submissionattachments": 1,
                        "duedate": 1_798_000_000,
                    }
                ],
            }
        ],
        "warnings": [],
    }

    result = _parse_activity_module_bulk(
        json.dumps(payload).encode(), root="/20262", kind="assign"
    )["701"]

    assert result["description"] == "Enunciado da lista"
    assert result["_bulk_description_present"] is True
    assert result["_bulk_attachments_present"] is True
    assert result["attachments"][0]["name"] == "lista.pdf"


def test_activity_module_bulk_uses_quiz_introfiles_without_html_fallback() -> None:
    payload = {
        "quizzes": [
            {
                "coursemodule": 704,
                "name": "Questionário",
                "intro": "",
                "introfiles": [
                    {
                        "filename": "roteiro.png",
                        "fileurl": (
                            "https://virtual.ufmg.br/20262/pluginfile.php/"
                            "1/mod_quiz/intro/roteiro.png"
                        ),
                    }
                ],
            },
            {
                "coursemodule": 705,
                "name": "Questionário sem anexo",
                "intro": "",
                "introfiles": [],
            },
        ],
        "warnings": [],
    }

    result = _parse_activity_module_bulk(json.dumps(payload).encode(), root="/20262", kind="quiz")

    assert result["704"]["_bulk_attachments_present"] is True
    assert result["704"]["attachments"] == [
        {
            "name": "roteiro.png",
            "url": ("https://virtual.ufmg.br/20262/pluginfile.php/1/mod_quiz/intro/roteiro.png"),
        }
    ]
    assert result["705"]["_bulk_attachments_present"] is True
    assert result["705"]["attachments"] == []


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        ({"courses": None}, "activity_module_courses"),
        ({"courses": [None]}, "activity_module_course"),
        ({"courses": [{"assignments": [None]}]}, "activity_module_item"),
        ({"courses": [{"assignments": [{"cmid": 1}]}]}, "activity_module_title"),
        (
            {"courses": [{"assignments": [{"cmid": 1, "name": "A", "id": "bad"}]}]},
            "activity_module_assignment_id",
        ),
        (
            {
                "courses": [
                    {
                        "assignments": [
                            {"cmid": 1, "name": "A", "activity": "one"},
                            {"cmid": 1, "name": "B", "activity": "two"},
                        ]
                    }
                ]
            },
            "activity_module_conflict",
        ),
        (
            {
                "courses": [
                    {
                        "assignments": [
                            {
                                "cmid": 1,
                                "name": "A",
                                "introattachments": "bad",
                                "activityattachments": [],
                            }
                        ]
                    }
                ]
            },
            "activity_module_attachments",
        ),
        (
            {
                "courses": [
                    {
                        "assignments": [
                            {
                                "cmid": 1,
                                "name": "A",
                                "introattachments": [None],
                                "activityattachments": [],
                            }
                        ]
                    }
                ]
            },
            "activity_module_attachment",
        ),
        (
            {
                "courses": [
                    {
                        "assignments": [
                            {
                                "cmid": 1,
                                "name": "A",
                                "introattachments": [
                                    {
                                        "filename": " bad.pdf",
                                        "fileurl": "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_assign/introattachment/0/a.pdf",
                                    }
                                ],
                                "activityattachments": [],
                            }
                        ]
                    }
                ]
            },
            "activity_module_attachment_name",
        ),
        (
            {
                "courses": [
                    {
                        "assignments": [
                            {
                                "cmid": 1,
                                "name": "A",
                                "introattachments": [
                                    {
                                        "filename": "a.pdf",
                                        "fileurl": "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_assign/introattachment/0/a.pdf",
                                    },
                                    {
                                        "filename": "b.pdf",
                                        "fileurl": "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_assign/introattachment/0/a.pdf",
                                    },
                                ],
                                "activityattachments": [],
                            }
                        ]
                    }
                ]
            },
            "activity_module_attachment_conflict",
        ),
        (
            {"courses": [{"assignments": [{"cmid": 1, "name": "A", "duedate": "tomorrow"}]}]},
            "activity_module_date",
        ),
    ],
)
def test_activity_module_bulk_rejects_additional_shapes(payload: object, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_activity_module_bulk(json.dumps(payload).encode(), root="/20262", kind="assign")
    assert caught.value.reason == reason


def test_activity_module_bulk_treats_non_file_contents_as_an_empty_file_list() -> None:
    payload = {
        "courses": [
            {
                "assignments": [
                    {
                        "cmid": 703,
                        "name": "A",
                        "introattachments": [{"type": "label"}],
                    }
                ]
            }
        ]
    }
    result = _parse_activity_module_bulk(json.dumps(payload).encode(), root="/20262", kind="assign")
    assert result["703"]["attachments"] == []
    assert result["703"]["_bulk_attachments_present"] is True


def test_module_field_presence_only_rejects_present_malformed_values() -> None:
    assert _module_description_present({}, kind="assign")
    assert _module_description_present({"intro": None, "activity": "<p>x</p>"}, kind="assign")
    assert not _module_description_present({"intro": 7}, kind="quiz")
    assert _module_attachments_present({"introattachments": []}, kind="assign")
    assert not _module_attachments_present({"introfiles": {}}, kind="assign")
    assert not _module_attachments_present({"contents": [{}] * 101}, kind="quiz")


def test_activity_module_bulk_accepts_omitted_optional_empty_fields() -> None:
    payload = {
        "courses": [
            {"assignments": [{"cmid": 704, "name": "Sem descrição nem arquivos"}]}
        ]
    }

    result = _parse_activity_module_bulk(json.dumps(payload).encode(), root="/20262", kind="assign")

    assert result["704"]["description"] == ""
    assert result["704"]["attachments"] == []
    assert result["704"]["_bulk_description_present"] is True
    assert result["704"]["_bulk_attachments_present"] is True


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        ({"exception": "invalidtoken"}, "module_files_rejected"),
        ([], "module_not_found"),
        (
            [{"modules": [{"id": 701, "modname": "assign", "contents": []}]}],
            "module_kind",
        ),
        (
            [
                {
                    "modules": [
                        {
                            "id": 701,
                            "modname": "resource",
                            "contents": [
                                {
                                    "type": "file",
                                    "filename": "unsafe.pdf",
                                    "fileurl": "https://attacker.example/file.pdf",
                                    "filesize": 1,
                                    "mimetype": "application/pdf",
                                }
                            ],
                        }
                    ]
                }
            ],
            "module_file_url",
        ),
    ],
)
def test_module_files_reject_untrusted_or_unsupported_responses(
    payload: object,
    reason: str,
) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_module_files(
            json.dumps(payload).encode(),
            root="/20262",
            source_id=701,
            private_token="aaaaaaaaaaaaaaaa",
        )
    assert caught.value.reason == reason


def test_module_files_classifies_only_explicit_invalid_token_as_reauthentication() -> None:
    with pytest.raises(MoodleAuthorizationRequired):
        _parse_module_files(
            json.dumps(
                {"exception": "moodle_exception", "errorcode": "invalidtoken"}
            ).encode(),
            root="/20262",
            source_id=701,
            private_token="a" * 24,
        )


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        (b"not-json", "module_files_json"),
        (json.dumps({}).encode(), "module_files_shape"),
        (json.dumps([None]).encode(), "module_section_shape"),
        (json.dumps([{"modules": None}]).encode(), "module_list_shape"),
        (
            json.dumps(
                [
                    {
                        "modules": [
                            {"id": 701, "modname": "resource", "contents": []},
                            {"id": 701, "modname": "resource", "contents": []},
                        ]
                    }
                ]
            ).encode(),
            "module_conflict",
        ),
        (
            json.dumps(
                [{"modules": [{"id": 701, "modname": "resource", "contents": None}]}]
            ).encode(),
            "module_contents_shape",
        ),
        (
            json.dumps(
                [{"modules": [{"id": 701, "modname": "resource", "contents": [None]}]}]
            ).encode(),
            "module_file_shape",
        ),
        (
            json.dumps(
                [
                    {
                        "modules": [
                            {
                                "id": 701,
                                "modname": "resource",
                                "contents": [
                                    {
                                        "filename": " bad.pdf",
                                        "fileurl": (
                                            "https://virtual.ufmg.br/20262/pluginfile.php/"
                                            "1/mod_resource/content/1/bad.pdf"
                                        ),
                                    }
                                ],
                            }
                        ]
                    }
                ]
            ).encode(),
            "module_file_fields",
        ),
        (
            json.dumps(
                [
                    {
                        "modules": [
                            {
                                "id": 701,
                                "modname": "resource",
                                "contents": [
                                    {
                                        "filename": "A.pdf",
                                        "fileurl": (
                                            "https://virtual.ufmg.br/20262/pluginfile.php/"
                                            "1/mod_resource/content/1/same.pdf"
                                        ),
                                    },
                                    {
                                        "filename": "B.pdf",
                                        "fileurl": (
                                            "https://virtual.ufmg.br/20262/pluginfile.php/"
                                            "1/mod_resource/content/1/same.pdf"
                                        ),
                                    },
                                ],
                            }
                        ]
                    }
                ]
            ).encode(),
            "module_file_conflict",
        ),
    ],
)
def test_module_files_reject_malformed_shapes(payload: bytes, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_module_files(
            payload,
            root="/20262",
            source_id=701,
            private_token="aaaaaaaaaaaaaaaa",
        )
    assert caught.value.reason == reason


def test_module_files_ignore_directories_and_accept_plain_pluginfile_urls() -> None:
    payload = json.dumps(
        [
            {
                "modules": [
                    {
                        "id": 701,
                        "modname": "folder",
                        "contents": [
                            {"type": "directory"},
                            {
                                "type": "file",
                                "filename": "Notas.txt",
                                "fileurl": (
                                    "https://virtual.ufmg.br/20262/pluginfile.php/"
                                    "1/mod_folder/content/1/notas.txt"
                                ),
                            },
                        ],
                    }
                ]
            }
        ]
    ).encode()
    files = _parse_module_files(
        payload,
        root="/20262",
        source_id=701,
        private_token="aaaaaaaaaaaaaaaa",
    )
    assert files[0]["size"] == 0
    assert files[0]["mime_type"] == "application/octet-stream"


@pytest.mark.parametrize(
    "url",
    [
        None,
        "https://virtual.ufmg.br/20262/pluginfile.php/a/b",
        "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_resource/content/../bad.pdf",
        "https://virtual.ufmg.br/20262/pluginfile.php/1/mod_resource/content/1/bad\\name.pdf",
    ],
)
def test_private_file_url_rejects_unsafe_paths(url: object) -> None:
    payload = [
        {
            "modules": [
                {
                    "id": 701,
                    "modname": "resource",
                    "contents": [{"filename": "File.pdf", "fileurl": url}],
                }
            ]
        }
    ]
    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_module_files(
            json.dumps(payload).encode(),
            root="/20262",
            source_id=701,
            private_token="aaaaaaaaaaaaaaaa",
        )
    assert caught.value.reason == "module_file_url"


@pytest.mark.parametrize(
    ("webservice_token", "private_token", "course_id", "source_id"),
    [
        ("short", "aaaaaaaaaaaaaaaa", 1, 1),
        ("bbbbbbbbbbbbbbbb", "short", 1, 1),
        ("bbbbbbbbbbbbbbbb", "aaaaaaaaaaaaaaaa", 0, 1),
        ("bbbbbbbbbbbbbbbb", "aaaaaaaaaaaaaaaa", 1, 0),
    ],
)
def test_module_file_request_rejects_invalid_identifiers(
    webservice_token: str,
    private_token: str,
    course_id: int,
    source_id: int,
) -> None:
    with pytest.raises(ValueError):
        MoodleStructuredDatesClient(opener=_Opener([])).list_module_files(
            webservice_token=webservice_token,
            private_token=private_token,
            term="2026-2",
            course_id=course_id,
            source_id=source_id,
        )


@pytest.mark.parametrize(
    ("url", "content_type", "reason"),
    [
        (
            "https://attacker.example/20262/webservice/rest/server.php",
            "application/json",
            "site_info_redirect",
        ),
        (
            "https://virtual.ufmg.br/20262/webservice/rest/server.php",
            "text/html",
            "site_info_content_type",
        ),
    ],
)
def test_site_info_endpoint_is_strictly_allowlisted(
    url: str,
    content_type: str,
    reason: str,
) -> None:
    with pytest.raises(InvalidMoodleResponse) as captured:
        _require_json_endpoint(url, content_type, "/20262/webservice/rest/server.php")
    assert captured.value.reason == reason


def _course_list_response() -> bytes:
    return json.dumps(
        [
            {
                "error": False,
                "data": {
                    "courses": [
                        {
                            "id": 3701,
                            "shortname": "DCC203 - POO",
                            "fullname": "Programação Orientada a Objetos",
                        },
                        {
                            "id": 4953,
                            "shortname": "MAT001",
                            "fullname": "Cálculo",
                        },
                        {
                            "id": 9999,
                            "shortname": "OUTRA",
                            "fullname": "Outra disciplina",
                        },
                    ],
                    "nextoffset": 3,
                },
            }
        ]
    ).encode()


def _course_state_response() -> bytes:
    dcc203 = {
        "course": {},
        "section": [],
        "cm": [
            {
                "id": 101,
                "name": "Plano de ensino",
                "module": "page",
                "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=101",
                "uservisible": True,
            },
            {
                "id": 102,
                "name": "Cronograma da disciplina.pdf",
                "module": "resource",
                "url": "https://virtual.ufmg.br/20262/mod/resource/view.php?id=102",
                "uservisible": True,
            },
            {
                "id": 103,
                "name": "Orientações gerais",
                "module": "label",
                "uservisible": True,
            },
            {
                "id": 104,
                "name": "Trabalho 1",
                "module": "assign",
                "url": "https://virtual.ufmg.br/20262/mod/assign/view.php?id=104",
                "uservisible": True,
            },
        ],
    }
    empty = {"course": {}, "section": [], "cm": []}
    return json.dumps(
        [
            {"error": False, "data": json.dumps(dcc203)},
            {"error": False, "data": json.dumps(empty)},
        ]
    ).encode()


def test_client_discovers_pages_files_text_and_empty_courses() -> None:
    opener = _Opener(
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                _course_list_response(),
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
            _Response(
                _course_state_response(),
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).discover(
        "private-ltpa-token",
        term="2026-2",
        course_codes=["DCC203", "ELE028", "MAT001"],
    )

    assert result == [
        {
            "course_code": "DCC203",
            "moodle_course_id": "3701",
            "status": "found",
            "candidates": [
                {
                    "source_id": "101",
                    "kind": "page",
                    "title": "Plano de ensino",
                    "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=101",
                    "relevance": "teaching_plan",
                    "origin": "canonical",
                    "moodle_course_id": "3701",
                },
                {
                    "source_id": "102",
                    "kind": "file",
                    "title": "Cronograma da disciplina.pdf",
                    "url": "https://virtual.ufmg.br/20262/mod/resource/view.php?id=102",
                    "relevance": "schedule",
                    "origin": "canonical",
                    "moodle_course_id": "3701",
                },
                {
                    "source_id": "103",
                    "kind": "text",
                    "title": "Orientações gerais",
                    "url": None,
                    "relevance": "other",
                    "origin": "canonical",
                    "moodle_course_id": "3701",
                },
            ],
        },
        {
            "course_code": "ELE028",
            "moodle_course_id": None,
            "status": "unmatched",
            "candidates": [],
        },
        {
            "course_code": "MAT001",
            "moodle_course_id": "4953",
            "status": "empty",
            "candidates": [],
        },
    ]
    assert len(opener.requests) == 4
    course_call = json.loads(opener.requests[2][0].data)[0]
    assert course_call["methodname"] == (
        "core_course_get_enrolled_courses_by_timeline_classification"
    )
    assert course_call["args"] == {
        "classification": "all",
        "limit": 100,
        "offset": 0,
        "sort": "fullname ASC",
    }
    state_calls = json.loads(opener.requests[3][0].data)
    assert [call["args"] for call in state_calls] == [
        {"courseid": 3701},
        {"courseid": 4953},
    ]


def test_discovery_skips_course_state_call_when_nothing_matches() -> None:
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                _course_list_response(),
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
        ]
    )
    assert (
        MoodleStructuredDatesClient(opener=opener).discover(
            "token", term="2026-2", course_codes=["ELE028"]
        )[0]["status"]
        == "unmatched"
    )
    assert len(opener.requests) == 3


def test_discovery_enforces_the_global_candidate_limit(monkeypatch: pytest.MonkeyPatch) -> None:
    courses = json.dumps(
        [
            {
                "error": False,
                "data": {
                    "courses": [
                        {"id": 1, "shortname": "AAA1", "fullname": "A"},
                        {"id": 2, "shortname": "BBB2", "fullname": "B"},
                    ],
                    "nextoffset": 2,
                },
            }
        ]
    ).encode()
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                courses,
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
            _Response(
                b"[]",
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
        ]
    )
    candidate = {"source_id": "1", "kind": "text", "title": "X", "url": None, "relevance": "other"}
    monkeypatch.setattr(
        module,
        "_parse_course_states_full",
        lambda *_, **_kwargs: [
            {"materials": [candidate] * 500, "activities": []},
            {"materials": [candidate], "activities": []},
        ],
    )
    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=opener).discover(
            "token", term="2026-2", course_codes=["AAA1", "BBB2"]
        )
    assert error.value.reason == "candidate_limit"


@pytest.mark.parametrize(
    "codes",
    [[], ["A"] * 51, ["DCC203", "DCC203"], [""], [" dcc203"], ["x" * 33], ["A B"]],
)
def test_discovery_rejects_invalid_course_code_sets(codes: list[str]) -> None:
    with pytest.raises(ValueError):
        _validate_course_codes("token", codes)


@pytest.mark.parametrize(
    "payload",
    [
        b"not-json",
        json.dumps({}).encode(),
        json.dumps([]).encode(),
        json.dumps([None]).encode(),
        json.dumps([{"error": True}]).encode(),
        json.dumps([{"error": False, "data": None}]).encode(),
        json.dumps([{"error": False, "data": {"courses": None, "nextoffset": 0}}]).encode(),
        json.dumps([{"error": False, "data": {"courses": [], "nextoffset": -1}}]).encode(),
        json.dumps([{"error": False, "data": {"courses": [None], "nextoffset": 1}}]).encode(),
        json.dumps(
            [
                {
                    "error": False,
                    "data": {
                        "courses": [{"id": 0, "shortname": "X", "fullname": "Y"}],
                        "nextoffset": 1,
                    },
                }
            ]
        ).encode(),
        json.dumps(
            [
                {
                    "error": False,
                    "data": {
                        "courses": [
                            {"id": 1, "shortname": "X", "fullname": "Y"},
                            {"id": 1, "shortname": "Z", "fullname": "Y"},
                        ],
                        "nextoffset": 2,
                    },
                }
            ]
        ).encode(),
    ],
)
def test_course_list_parser_rejects_malformed_or_conflicting_data(payload: bytes) -> None:
    with pytest.raises(InvalidMoodleResponse):
        _parse_course_list(payload)


def test_course_list_parser_deduplicates_and_matcher_uses_code_boundaries() -> None:
    course = {"id": 1, "shortname": "POO DCC203", "fullname": "Objetos"}
    payload = json.dumps(
        [{"error": False, "data": {"courses": [course, course], "nextoffset": 2}}]
    ).encode()
    assert _parse_course_list(payload) == [course]
    assert _course_matches("DCC203", course)
    assert not _course_matches("DCC20", course)


@pytest.mark.parametrize(
    ("course", "expected"),
    [
        (
            {"shortname": "MAT001   metaturma", "fullname": "Cálculo III"},
            True,
        ),
        (
            {"shortname": "MAT001", "fullname": "  Cálculo   METATURMA  "},
            True,
        ),
        (
            {"shortname": "MAT001", "fullname": "Laboratório de metaturmas"},
            False,
        ),
        (
            {"shortname": "MAT001", "fullname": "Curso comum"},
            False,
        ),
    ],
)
def test_metaturma_requires_an_isolated_word_after_space_normalization(
    course: dict[str, object], expected: bool
) -> None:
    assert _is_metaturma(course) is expected


def test_discovery_uses_single_canonical_course_and_keeps_metaturma_materials() -> None:
    courses = json.dumps(
        [
            {
                "error": False,
                "data": {
                    "courses": [
                        {
                            "id": 10,
                            "shortname": "MAT001",
                            "fullname": "Cálculo III",
                        },
                        {
                            "id": 11,
                            "shortname": "MAT001 metaturma A",
                            "fullname": "Cálculo III   METATURMA",
                        },
                        {
                            "id": 12,
                            "shortname": "MAT001 - METATURMA B",
                            "fullname": "Cálculo III",
                        },
                    ],
                    "nextoffset": 3,
                },
            }
        ]
    ).encode()
    states = json.dumps(
        [
            {
                "error": False,
                "data": json.dumps(
                    {
                        "course": {},
                        "section": [],
                        "cm": [
                            {
                                "id": 100,
                                "name": "Plano de ensino",
                                "module": "page",
                                "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=100",
                                "uservisible": True,
                            }
                        ],
                    }
                ),
            },
            {
                "error": False,
                "data": json.dumps(
                    {
                        "course": {},
                        "section": [],
                        "cm": [
                            {
                                "id": 101,
                                "name": "Lista da metaturma A",
                                "module": "resource",
                                "url": "https://virtual.ufmg.br/20262/mod/resource/view.php?id=101",
                                "uservisible": True,
                            }
                        ],
                    }
                ),
            },
            {
                "error": False,
                "data": json.dumps({"course": {}, "section": [], "cm": []}),
            },
        ]
    ).encode()
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                courses,
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
            _Response(
                states,
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).discover(
        "token", term="2026-2", course_codes=["MAT001"]
    )

    assert result[0]["status"] == "found"
    assert [candidate["origin"] for candidate in result[0]["candidates"]] == [
        "canonical",
        "metaturma",
    ]
    assert [candidate["moodle_course_id"] for candidate in result[0]["candidates"]] == [
        "10",
        "11",
    ]
    state_calls = json.loads(opener.requests[3][0].data)
    assert [call["args"]["courseid"] for call in state_calls] == [10, 11, 12]


def test_discovery_keeps_multiple_non_metaturma_matches_ambiguous() -> None:
    courses = json.dumps(
        [
            {
                "error": False,
                "data": {
                    "courses": [
                        {"id": 1, "shortname": "MAT001 A", "fullname": "Cálculo A"},
                        {"id": 2, "shortname": "MAT001 B", "fullname": "Cálculo B"},
                        {
                            "id": 3,
                            "shortname": "MAT001 METATURMA",
                            "fullname": "Cálculo conjunto",
                        },
                    ],
                    "nextoffset": 3,
                },
            }
        ]
    ).encode()
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                courses,
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
        ]
    )

    result = MoodleStructuredDatesClient(opener=opener).discover(
        "token", term="2026-2", course_codes=["MAT001"]
    )

    assert result == [
        {
            "course_code": "MAT001",
            "moodle_course_id": None,
            "status": "ambiguous",
            "candidates": [],
        }
    ]
    assert len(opener.requests) == 3


@pytest.mark.parametrize(
    "payload,expected_calls",
    [
        (b"bad", 1),
        (json.dumps({}).encode(), 1),
        (json.dumps([]).encode(), 1),
        (json.dumps([None]).encode(), 1),
        (json.dumps([{"error": True}]).encode(), 1),
        (json.dumps([{"error": False, "data": None}]).encode(), 1),
        (json.dumps([{"error": False, "data": "bad"}]).encode(), 1),
        (json.dumps([{"error": False, "data": "[]"}]).encode(), 1),
        (json.dumps([{"error": False, "data": json.dumps({"cm": None})}]).encode(), 1),
        (json.dumps([{"error": False, "data": json.dumps({"cm": [None]})}]).encode(), 1),
        (
            json.dumps(
                [
                    {
                        "error": False,
                        "data": json.dumps(
                            {
                                "cm": [
                                    {
                                        "id": 0,
                                        "name": "X",
                                        "module": "page",
                                        "url": "x",
                                        "uservisible": True,
                                    }
                                ]
                            }
                        ),
                    }
                ]
            ).encode(),
            1,
        ),
    ],
)
def test_course_state_parser_rejects_malformed_data(payload: bytes, expected_calls: int) -> None:
    with pytest.raises(InvalidMoodleResponse):
        _parse_course_states(payload, "/20262", expected_calls)


@pytest.mark.parametrize(
    "overrides,reason",
    [
        ({"id": None}, "course_module_id_type"),
        ({"id": "01"}, "course_module_id_format"),
        ({"id": 0}, "course_module_id_range"),
        ({"id": 2_147_483_648}, "course_module_id_range"),
        ({"name": None}, "course_module_title_type"),
        ({"name": "   "}, "course_module_title_empty"),
        ({"name": "x" * 1_025}, "course_module_title_length"),
    ],
)
def test_course_state_parser_reports_safe_module_field_reason(
    overrides: dict[str, object], reason: str
) -> None:
    module = {
        "id": 1,
        "name": "Plano",
        "module": "page",
        "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=1",
        "uservisible": True,
        **overrides,
    }
    payload = json.dumps([{"error": False, "data": json.dumps({"cm": [module]})}]).encode()

    with pytest.raises(InvalidMoodleResponse) as caught:
        _parse_course_states(payload, "/20262", 1)

    assert caught.value.reason == reason


def test_course_state_parser_canonicalizes_numeric_string_module_ids() -> None:
    module = {
        "id": "123",
        "name": "Plano",
        "module": "page",
        "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=123",
        "uservisible": True,
    }
    payload = json.dumps([{"error": False, "data": json.dumps({"cm": [module]})}]).encode()

    result = _parse_course_states(payload, "/20262", 1)[0]

    assert result[0]["source_id"] == "123"


def test_course_state_parser_supports_all_candidate_modules_and_visibility() -> None:
    modules = [
        {
            "id": 1,
            "name": "Ementa",
            "module": "book",
            "url": "https://virtual.ufmg.br/20262/mod/book/view.php?id=1",
            "uservisible": True,
        },
        {
            "id": 2,
            "name": "Arquivos",
            "module": "folder",
            "url": "https://virtual.ufmg.br/20262/mod/folder/view.php?id=2",
            "uservisible": True,
        },
        {
            "id": 3,
            "name": "Oculto",
            "module": "page",
            "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=3",
            "uservisible": False,
        },
        {
            "id": 4,
            "name": "Fórum",
            "module": "forum",
            "url": "https://virtual.ufmg.br/20262/mod/forum/view.php?id=4",
            "uservisible": True,
        },
        {
            "id": 5,
            "name": "Plano de ensino",
            "module": "url",
            "url": "https://virtual.ufmg.br/20262/mod/url/view.php?id=5",
            "uservisible": True,
        },
    ]
    payload = json.dumps([{"error": False, "data": json.dumps({"cm": modules})}]).encode()
    result = _parse_course_states(payload, "/20262", 1)[0]
    assert [item["kind"] for item in result] == ["page", "file", "link"]
    assert result[0]["relevance"] == "teaching_plan"
    assert result[2]["relevance"] == "teaching_plan"


def test_course_state_parser_normalizes_long_module_titles() -> None:
    title = "X" * 255
    module = {
        "id": 1,
        "name": f"  {title}  ",
        "module": "page",
        "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=1",
        "uservisible": True,
    }
    payload = json.dumps([{"error": False, "data": json.dumps({"cm": [module]})}]).encode()

    result = _parse_course_states(payload, "/20262", 1)[0]

    assert result[0]["title"] == title


def test_course_state_parser_rejects_conflicting_ids_and_unsafe_urls() -> None:
    first = {
        "id": 1,
        "name": "Plano",
        "module": "page",
        "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=1",
        "uservisible": True,
    }
    conflict = {**first, "name": "Outro"}
    for modules in ([first, conflict], [{**first, "url": "https://attacker.example/x?id=1"}]):
        payload = json.dumps([{"error": False, "data": json.dumps({"cm": modules})}]).encode()
        with pytest.raises(InvalidMoodleResponse):
            _parse_course_states(payload, "/20262", 1)


@pytest.mark.parametrize(
    "value",
    [
        7,
        "x" * 2049,
        "http://virtual.ufmg.br/20262/mod/page/view.php?id=1",
        "https://virtual.ufmg.br/20262/mod/page/view.php?id=2",
        "https://virtual.ufmg.br/20262/mod/page/view.php?id=1#x",
    ],
)
def test_candidate_url_rejects_every_unsafe_shape(value: object) -> None:
    with pytest.raises(ValueError):
        _candidate_url(value, "/20262", "page", 1)


@pytest.mark.parametrize(
    "value,reason",
    [
        (7, "course_module_url_type"),
        ("x" * 2_049, "course_module_url_length"),
        ("http://virtual.ufmg.br/20262/mod/page/view.php?id=1", "course_module_url_scheme"),
        (
            "https://user@virtual.ufmg.br/20262/mod/page/view.php?id=1",
            "course_module_url_authority",
        ),
        ("https://virtual.ufmg.br/20262/mod/book/view.php?id=1", "course_module_url_path_page"),
        (
            "https://virtual.ufmg.br/20262/mod/page/view.php?id=1#x",
            "course_module_url_fragment",
        ),
        (
            "https://virtual.ufmg.br/20262/mod/page/view.php?id",
            "course_module_url_query_format",
        ),
        (
            "https://virtual.ufmg.br/20262/mod/page/view.php?id=1&extra=1",
            "course_module_url_query_keys",
        ),
        (
            "https://virtual.ufmg.br/20262/mod/page/view.php?id=2",
            "course_module_url_query_id",
        ),
    ],
)
def test_candidate_url_reports_only_a_safe_rejection_reason(value: object, reason: str) -> None:
    with pytest.raises(ValueError) as caught:
        _candidate_url(value, "/20262", "page", 1)

    assert str(caught.value) == reason


@pytest.mark.parametrize("module", ["page", "book", "resource", "folder", "url"])
def test_candidate_url_builds_a_bounded_canonical_url_when_moodle_omits_it(
    module: str,
) -> None:
    assert _candidate_url(None, "/20262", module, 123) == (
        f"https://virtual.ufmg.br/20262/mod/{module}/view.php?id=123"
    )


def test_candidate_relevance_handles_accents_and_other_titles() -> None:
    assert _candidate_relevance("Calendário") == "schedule"
    assert _candidate_relevance("Avisos") == "other"


def test_client_completes_saml_and_returns_sanitized_structured_events() -> None:
    opener = _Opener(
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                _calendar_response(),
                "https://virtual.ufmg.br/20262/lib/ajax/service.php?sesskey=session-key-123&info=core_calendar_get_calendar_monthly_view",
                content_type="application/json",
            ),
        ]
    )
    client = MoodleStructuredDatesClient(opener=opener, timeout_seconds=8)

    events = client.fetch("private-ltpa-token", term="2026-2", months=[(2026, 10)])

    assert events == [
        {
            "source_id": "910",
            "title": "Trabalho pr\u00e1tico 1",
            "due_at": "2026-10-22T23:00:00Z",
            "moodle_course_id": "3701",
            "course_shortname": "DCC203 - POO",
            "course_fullname": "Programa\u00e7\u00e3o Orientada a Objetos",
            "kind": "assignment",
        },
        {
            "source_id": "911",
            "title": "Question\u00e1rio 2",
            "due_at": "2026-10-29T23:00:00Z",
            "moodle_course_id": "3701",
            "course_shortname": "DCC203 - POO",
            "course_fullname": "Programa\u00e7\u00e3o Orientada a Objetos",
            "kind": "quiz",
        },
    ]
    assert len(opener.requests) == 3
    first, timeout = opener.requests[0]
    assert first.full_url == "https://virtual.ufmg.br/20262/auth/shibboleth/index.php"
    assert first.get_header("Cookie") is None
    assert timeout == 8
    saml_post, _ = opener.requests[1]
    assert saml_post.get_method() == "POST"
    assert parse_qs(saml_post.data.decode()) == {
        "RelayState": ["relay-safe"],
        "SAMLResponse": ["assertion-safe"],
    }
    ajax, _ = opener.requests[2]
    assert ajax.get_method() == "POST"
    body = json.loads(ajax.data)
    assert body[0]["methodname"] == "core_calendar_get_calendar_monthly_view"
    assert body[0]["args"] == {
        "year": 2026,
        "month": 10,
        "courseid": 1,
        "categoryid": 0,
        "includenavigation": False,
        "mini": False,
        "day": 1,
    }
    emitted = repr(events) + repr([(r.full_url, r.headers) for r, _ in opener.requests])
    assert "private-ltpa-token" not in emitted
    assert "assertion-safe" not in repr(events)


def test_client_declares_each_method_in_a_multi_month_ajax_batch() -> None:
    empty_month = {"weeks": []}
    opener = _Opener(
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                json.dumps(
                    [
                        {"error": False, "data": empty_month},
                        {"error": False, "data": empty_month},
                    ]
                ).encode(),
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
        ]
    )

    assert (
        MoodleStructuredDatesClient(opener=opener).fetch(
            "private-ltpa-token", term="2026-2", months=[(2026, 10), (2026, 11)]
        )
        == []
    )

    ajax_url = opener.requests[2][0].full_url
    assert parse_qs(urlsplit(ajax_url).query)["info"] == [
        "core_calendar_get_calendar_monthly_view,core_calendar_get_calendar_monthly_view"
    ]


def test_client_can_fetch_calendar_batches_in_parallel() -> None:
    empty_batch = json.dumps(
        [
            {"error": False, "data": {"weeks": []}},
            {"error": False, "data": {"weeks": []}},
        ]
    ).encode()
    opener = _Opener(
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                empty_batch,
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
            _Response(
                empty_batch,
                "https://virtual.ufmg.br/20262/lib/ajax/service.php",
                content_type="application/json",
            ),
        ]
    )

    assert (
        MoodleStructuredDatesClient(opener=opener, calendar_workers=2).fetch(
            "private-ltpa-token",
            term="2026-2",
            months=[(2026, 1), (2026, 2), (2026, 3), (2026, 4)],
        )
        == []
    )
    assert len(opener.requests) == 4
    with pytest.raises(ValueError, match="invalid calendar concurrency"):
        MoodleStructuredDatesClient(opener=_Opener([]), calendar_workers=0)


@pytest.mark.parametrize(
    "responses,exception",
    [
        ([OSError()], MoodleUnavailable),
        (
            [_Response(b"login", "https://sistemas.ufmg.br/idp/login.jsp")],
            UFMGReauthenticationRequired,
        ),
        (
            [_Response(b"<html></html>", "https://attacker.example/idp/")],
            UFMGReauthenticationRequired,
        ),
        (
            [
                _Response(
                    (
                        b'<form action="https://attacker.example/steal">'
                        b'<input name="SAMLResponse" value="x">'
                        b'<input name="RelayState" value="y"></form>'
                    ),
                    "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
                )
            ],
            InvalidMoodleResponse,
        ),
    ],
)
def test_client_fails_closed_for_network_login_and_untrusted_redirects(
    responses: list[_Response | OSError], exception: type[Exception]
) -> None:
    with pytest.raises(exception):
        MoodleStructuredDatesClient(opener=_Opener(responses)).fetch(
            "private-token", term="2026-2", months=[(2026, 10)]
        )


@pytest.mark.parametrize(
    "months",
    [[], [(2026, 0)], [(2026, 13)], [(2025, 1)] * 13],
)
def test_client_rejects_unbounded_month_ranges(months: list[tuple[int, int]]) -> None:
    with pytest.raises(ValueError):
        MoodleStructuredDatesClient(opener=_Opener([])).fetch(
            "private-token", term="2026-2", months=months
        )


@pytest.mark.parametrize(
    "payload",
    [
        b"not-json",
        b"{}",
        b"[]",
        b"[null]",
        json.dumps([{"error": True, "exception": {"message": "private"}}]).encode(),
        json.dumps([{"error": False, "data": {"weeks": "bad"}}]).encode(),
        b"x" * 1_048_577,
    ],
    ids=[
        "invalid-json",
        "invalid-batch",
        "empty",
        "invalid-call",
        "upstream-error",
        "invalid-weeks",
        "oversized",
    ],
)
def test_client_rejects_malformed_calendar_without_exposing_upstream_details(
    payload: bytes,
) -> None:
    opener = _Opener(
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                payload,
                "https://virtual.ufmg.br/20262/lib/ajax/service.php?sesskey=session-key-123&info=core_calendar_get_calendar_monthly_view",
                content_type="application/json",
            ),
        ]
    )

    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=opener).fetch(
            "private-token", term="2026-2", months=[(2026, 10)]
        )

    assert "private" not in str(error.value)


def test_invalid_moodle_reason_is_bounded_for_safe_logging() -> None:
    assert InvalidMoodleResponse("calendar_json").reason == "calendar_json"
    assert InvalidMoodleResponse("private upstream detail: secret").reason == "unknown"


def test_default_cookie_jar_scopes_the_private_token_and_can_use_injected_io() -> None:
    client = MoodleStructuredDatesClient()
    opener = _Opener(
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _Response(
                _calendar_response(),
                "https://virtual.ufmg.br/20262/lib/ajax/service.php?safe=1",
                content_type="application/json",
            ),
        ]
    )
    client._opener = opener

    assert len(client.fetch("private-token", term="2026-2", months=[(2026, 10)])) == 2
    assert client._jar is not None
    cookies = list(client._jar)
    assert [(cookie.name, cookie.domain, cookie.secure) for cookie in cookies] == [
        ("LtpaToken2", ".sistemas.ufmg.br", True)
    ]


def test_client_rejects_invalid_utf8_missing_session_and_invalid_final_page() -> None:
    cases = [
        [
            _Response(
                b"\xff",
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            )
        ],
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(b"no sesskey", "https://virtual.ufmg.br/20262/my/"),
        ],
        [
            _Response(
                _saml_page(),
                "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO",
            ),
            _Response(_dashboard(), "https://attacker.example/20262/my/"),
        ],
    ]
    expected = [InvalidMoodleResponse, UFMGReauthenticationRequired, UFMGReauthenticationRequired]
    for responses, exception in zip(cases, expected, strict=True):
        with pytest.raises(exception):
            MoodleStructuredDatesClient(opener=_Opener(responses)).fetch(
                "private-token", term="2026-2", months=[(2026, 10)]
            )


def test_saml_parser_ignores_irrelevant_tags_and_rejects_incomplete_forms() -> None:
    parser = _SAMLFormParser()
    parser.feed(
        '<input name="RelayState" value="outside"><form method="get"></form>'
        '<form method="post"><input name="ignored"><span></span></form>'
    )
    parser.handle_endtag("div")
    with pytest.raises(InvalidMoodleResponse):
        parser.result()


@pytest.mark.parametrize(
    "payload",
    [
        [{"error": False, "data": {"weeks": [None]}}],
        [{"error": False, "data": None}],
        [{"error": False, "data": {"weeks": [{"days": None}]}}],
        [{"error": False, "data": {"weeks": [{"days": [None]}]}}],
        [
            {
                "error": False,
                "data": {"weeks": [{"days": [{"events": [None]}]}]},
            }
        ],
        [{"error": False, "data": {"weeks": [None] * 7}}],
        [
            {
                "error": False,
                "data": {"weeks": [{"days": [None] * 8}]},
            }
        ],
        [
            {
                "error": False,
                "data": {"weeks": [{"days": [{"events": [None] * 101}]}]},
            }
        ],
    ],
)
def test_calendar_parser_rejects_each_nested_boundary(payload: object) -> None:
    with pytest.raises(InvalidMoodleResponse):
        _parse_calendar(json.dumps(payload).encode(), 1)


def test_calendar_parser_deduplicates_identical_events_and_rejects_conflicts() -> None:
    response = json.loads(_calendar_response())[0]
    event = response["data"]["weeks"][0]["days"][0]["events"][0]
    response["data"]["weeks"][0]["days"][0]["events"].append(dict(event))
    assert len(_parse_calendar(json.dumps([response]).encode(), 1)) == 2
    response["data"]["weeks"][0]["days"][0]["events"][-1]["name"] = "Conflito"
    with pytest.raises(InvalidMoodleResponse):
        _parse_calendar(json.dumps([response]).encode(), 1)


def test_calendar_parser_ignores_events_without_a_course() -> None:
    response = json.loads(_calendar_response())[0]
    response["data"]["weeks"][0]["days"][0]["events"].insert(
        0,
        {
            "id": 909,
            "name": "Evento geral da universidade",
            "timestart": 1792105200,
            "eventtype": "site",
        },
    )

    events = _parse_calendar(json.dumps([response]).encode(), 1)

    assert [event["source_id"] for event in events] == ["910", "911"]


def test_calendar_parser_rejects_more_than_the_global_event_limit() -> None:
    template = json.loads(_calendar_response())[0]["data"]["weeks"][0]["days"][0]["events"][0]
    events = [{**template, "id": index + 1} for index in range(501)]
    days = [{"events": events[index : index + 100]} for index in range(0, 501, 100)]
    payload = [{"error": False, "data": {"weeks": [{"days": days}]}}]
    with pytest.raises(InvalidMoodleResponse):
        _parse_calendar(json.dumps(payload).encode(), 1)


@pytest.mark.parametrize(
    "changes",
    [
        {"id": 0},
        {"name": ""},
        {"name": " x"},
        {"name": "x" * 121},
        {"timestart": 0},
        {"course": None},
        {"course": {"id": 0, "shortname": "X", "fullname": "Y"}},
        {"course": {"id": 1, "shortname": "", "fullname": "Y"}},
        {"course": {"id": 1, "shortname": "X", "fullname": "Y "}},
    ],
)
def test_event_parser_rejects_invalid_values(changes: dict[str, object]) -> None:
    raw = json.loads(_calendar_response())[0]["data"]["weeks"][0]["days"][0]["events"][0]
    raw.update(changes)
    with pytest.raises(ValueError):
        _event(raw)


def test_event_parser_classifies_unknown_or_missing_modules_as_events() -> None:
    raw = json.loads(_calendar_response())[0]["data"]["weeks"][0]["days"][0]["events"][0]
    raw["modulename"] = None
    assert _event(raw)["kind"] == "event"


@pytest.mark.parametrize("token", ["", "has space", "x" * 4097])
def test_client_rejects_invalid_tokens(token: str) -> None:
    with pytest.raises(ValueError):
        MoodleStructuredDatesClient(opener=_Opener([])).fetch(
            token, term="2026-2", months=[(2026, 10)]
        )


def test_client_rejects_an_invalid_moodle_term() -> None:
    with pytest.raises(ValueError):
        MoodleStructuredDatesClient(opener=_Opener([])).fetch(
            "private-token", term="2026-3", months=[(2026, 10)]
        )


def test_client_rejects_invalid_timeout_and_ajax_boundaries() -> None:
    with pytest.raises(ValueError):
        MoodleStructuredDatesClient(timeout_seconds=31)
    with pytest.raises(UFMGReauthenticationRequired):
        _require_moodle_page("http://virtual.ufmg.br/20262/my/", "/20262")
    with pytest.raises(InvalidMoodleResponse):
        _require_moodle_acs("https://attacker.example/steal", "/20262")
    with pytest.raises(UFMGReauthenticationRequired):
        _require_ajax(
            "https://attacker.example/20262/lib/ajax/service.php",
            "application/json",
            "/20262/lib/ajax/service.php",
        )
    with pytest.raises(InvalidMoodleResponse):
        _require_ajax(
            "https://virtual.ufmg.br/20262/lib/ajax/service.php",
            "text/html",
            "/20262/lib/ajax/service.php",
        )


def test_moodle_acs_accepts_the_default_root_level_shibboleth_handler() -> None:
    _require_moodle_acs(
        "https://virtual.ufmg.br/Shibboleth.sso/SAML2/POST",
        "/20262",
    )


def test_moodle_acs_accepts_the_ufmg_saml_consumer() -> None:
    _require_moodle_acs("https://virtual.ufmg.br/samlsso", "/20262")


@pytest.mark.parametrize(
    ("url", "reason"),
    [
        (
            "http://virtual.ufmg.br/Shibboleth.sso/SAML2/POST",
            "sso_redirect_scheme",
        ),
        (
            "https://attacker.example/Shibboleth.sso/SAML2/POST",
            "sso_redirect_host",
        ),
        (
            "https://virtual.ufmg.br/Shibboleth.sso/SAML2/POST/",
            "sso_redirect_trailing_slash",
        ),
        (
            "https://virtual.ufmg.br/20261/Shibboleth.sso/SAML2/POST",
            "sso_redirect_term_mismatch",
        ),
        (
            "/20262/Shibboleth.sso/SAML2/POST",
            "sso_redirect_relative_known",
        ),
        (
            "https://virtual.ufmg.br/Shibboleth.sso/SAML2/POST/extra",
            "sso_redirect_path",
        ),
        (
            "https://virtual.ufmg.br/other/Shibboleth.sso/SAML2/POST",
            "sso_redirect_path",
        ),
    ],
)
def test_moodle_acs_rejects_every_other_origin_or_path(url: str, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _require_moodle_acs(url, "/20262")
    assert error.value.reason == reason


def _raw_event(event_id: int, name: str, timestart: int, module: str = "assign") -> dict:
    return {
        "id": event_id,
        "name": name,
        "timestart": timestart,
        "course": {
            "id": 3701,
            "shortname": "DCC203 - POO",
            "fullname": "Programação Orientada a Objetos",
        },
        "modulename": module,
    }


def _calendar_call(events: list[dict]) -> dict:
    return {"error": False, "data": {"weeks": [{"days": [{"events": events}]}] if events else []}}


def _ajax_response(calls: list[dict]) -> _Response:
    return _Response(
        json.dumps(calls).encode(),
        "https://virtual.ufmg.br/20262/lib/ajax/service.php",
        content_type="application/json",
    )


def test_client_splits_a_five_month_fetch_into_three_bounded_ajax_batches() -> None:
    ev910 = _raw_event(910, "Trabalho 1", 1792710000)
    ev911 = _raw_event(911, "Quiz 2", 1793314800, module="quiz")
    ev912 = _raw_event(912, "Prova 1", 1794000000, module="quiz")
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _ajax_response([_calendar_call([ev910]), _calendar_call([ev911])]),
            _ajax_response([_calendar_call([ev910]), _calendar_call([ev912])]),
            _ajax_response([_calendar_call([])]),
        ]
    )
    client = MoodleStructuredDatesClient(opener=opener)

    events = client.fetch(
        "private-ltpa-token", term="2026-2", months=[(2026, m) for m in range(7, 12)]
    )

    assert [event["source_id"] for event in events] == ["910", "911", "912"]
    ajax_requests = opener.requests[2:]
    assert len(ajax_requests) == 3
    bodies = [json.loads(request.data) for request, _ in ajax_requests]
    assert [len(body) for body in bodies] == [2, 2, 1]
    assert [call["args"]["month"] for call in bodies[0]] == [7, 8]
    assert [call["args"]["month"] for call in bodies[1]] == [9, 10]
    assert [call["args"]["month"] for call in bodies[2]] == [11]
    assert all(
        call["methodname"] == "core_calendar_get_calendar_monthly_view"
        for body in bodies
        for call in body
    )


def test_client_rejects_conflicting_duplicate_events_across_batches() -> None:
    opener = _Opener(
        [
            _Response(_saml_page(), "https://sistemas.ufmg.br/idp/profile/SAML2/Redirect/SSO"),
            _Response(_dashboard(), "https://virtual.ufmg.br/20262/my/"),
            _ajax_response(
                [_calendar_call([_raw_event(910, "Nome A", 1792710000)]), _calendar_call([])]
            ),
            _ajax_response([_calendar_call([_raw_event(910, "Nome B", 1792710000)])]),
        ]
    )
    client = MoodleStructuredDatesClient(opener=opener)

    with pytest.raises(InvalidMoodleResponse) as caught:
        client.fetch(
            "private-ltpa-token", term="2026-2", months=[(2026, 10), (2026, 11), (2026, 12)]
        )

    assert caught.value.reason == "calendar_event_conflict"


def test_activity_updates_since_with_webservice_token_uses_rest_without_the_ltpa() -> None:
    class Client(MoodleStructuredDatesClient):
        def _connect(self, token, term):  # pragma: no cover - must not be reached
            raise AssertionError("no Shibboleth/SAML Moodle session for change detection")

        def _open(self, request):
            assert request.full_url == "https://virtual.ufmg.br/20262/webservice/rest/server.php"
            assert b"wsfunction=core_course_get_updates_since" in request.data
            assert b"courseid=3701" in request.data and b"since=123" in request.data
            body = {
                "instances": [
                    {"contextlevel": "module", "id": 701, "updates": [{"name": "configuration"}]},
                    {"contextlevel": "module", "id": 702, "updates": []},
                ],
                "warnings": [],
            }
            return json.dumps(body).encode(), request.full_url, "application/json"

    client = Client()
    assert client.activity_updates_since_with_webservice_token(
        webservice_token="b" * 16, term="2026-2", course_id=3701, since=123
    ) == {701}
    for course_id, since, reason in [
        (0, 1, "activity_updates_course_id"),
        (1, -1, "activity_updates_since"),
    ]:
        with pytest.raises(InvalidMoodleResponse) as caught:
            client.activity_updates_since_with_webservice_token(
                webservice_token="b" * 16, term="2026-2", course_id=course_id, since=since
            )
        assert caught.value.reason == reason


@pytest.mark.parametrize(
    ("body", "reason"),
    [
        ({"warnings": []}, "activity_updates_instances"),
        ([], "activity_updates_data"),
        ({"instances": [{"id": "x"}]}, "activity_updates_instance_id"),
        ({"instances": [{"id": 1, "updates": None}]}, "activity_updates_list"),
    ],
)
def test_rest_activity_updates_reject_malformed_payloads(body, reason) -> None:
    class Client(MoodleStructuredDatesClient):
        def _open(self, request):
            return json.dumps(body).encode(), request.full_url, "application/json"

    with pytest.raises(InvalidMoodleResponse) as caught:
        Client().activity_updates_since_with_webservice_token(
            webservice_token="b" * 16, term="2026-2", course_id=1, since=1
        )
    assert caught.value.reason == reason


def test_event_parser_decodes_html_entities_in_moodle_names() -> None:
    raw = json.loads(_calendar_response())[0]["data"]["weeks"][0]["days"][0]["events"][0]
    raw["name"] = "Término de Avaliação - Interferência &amp; Difração"
    assert _event(raw)["title"] == "Término de Avaliação - Interferência & Difração"
