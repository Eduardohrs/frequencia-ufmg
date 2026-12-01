import json
from email.message import Message
from typing import Any
from urllib.parse import parse_qs

import pytest

from moodle_structured_dates import (
    InvalidMoodleResponse,
    MoodleStructuredDatesClient,
    _parse_course_grades,
)
from moodle_token_renewal import AutoRenewingMoodleClient
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens

ENDPOINT = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
TOKEN = "T" * 32


class _Response:
    def __init__(self, body: bytes) -> None:
        self._body = body
        self.headers = Message()
        self.headers["Content-Type"] = "application/json"

    def __enter__(self) -> "_Response":
        return self

    def __exit__(self, *_args: object) -> None:
        return None

    def read(self, limit: int) -> bytes:
        return self._body

    def geturl(self) -> str:
        return ENDPOINT


class _Opener:
    def __init__(self, bodies: list[bytes]) -> None:
        self.bodies = bodies
        self.requests: list[Any] = []

    def open(self, request: Any, *, timeout: float) -> _Response:
        self.requests.append(request)
        return _Response(self.bodies.pop(0))


def _live_shaped_payload() -> bytes:
    # Same envelope recorded live from UFMG Moodle 4.1 (values are synthetic).
    grades: list[dict[str, object]] = [
        {"courseid": 101, "grade": "8,50", "rawgrade": None},
        {"courseid": 102, "grade": "-", "rawgrade": None},
        {"courseid": 103, "grade": "", "rawgrade": None},
        {"courseid": 104, "grade": "85,00 %", "rawgrade": None},
        {"courseid": 105, "grade": "A", "rawgrade": None},
        {"courseid": 106, "grade": " 7&#44;0\n", "rawgrade": None},
        {"courseid": 107, "grade": None, "rawgrade": None},
    ]
    grades.extend({"courseid": 200 + index, "grade": "-", "rawgrade": None} for index in range(4))
    return json.dumps({"grades": grades, "warnings": []}).encode()


def test_course_grades_keep_moodle_text_and_never_turn_missing_into_zero() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    opener = _Opener([_live_shaped_payload()])
    client = MoodleStructuredDatesClient(
        opener=opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    )

    grades = client.fetch_course_grades(webservice_token=TOKEN, term="2026-2")

    assert grades[101] == "8,50"
    assert grades[102] is None and grades[103] is None and grades[107] is None
    assert grades[104] == "85,00 %"
    assert grades[105] == "A"
    assert grades[106] == "7,0"
    assert len(grades) == 11
    fields = parse_qs(opener.requests[0].data.decode())
    assert fields["wsfunction"] == ["gradereport_overview_get_course_grades"]
    assert set(fields) == {"moodlewsrestformat", "wsfunction", "wstoken"}
    read = [fields for event, fields in events if event == "moodle_course_grades_read"]
    assert read == [
        {
            "term": "2026-2",
            "response_bytes": len(_live_shaped_payload()),
            "course_count": 11,
            "graded_count": 4,
            "warning_count": 0,
            "consumer": "course_grade_snapshot",
        }
    ]
    assert TOKEN not in json.dumps(events)


def test_course_grades_surface_moodle_permission_errors_and_token_rejection() -> None:
    denied = json.dumps(
        {"exception": "required_capability_exception", "errorcode": "nopermissions"}
    )
    client = MoodleStructuredDatesClient(opener=_Opener([denied.encode()]))
    with pytest.raises(InvalidMoodleResponse) as error:
        client.fetch_course_grades(webservice_token=TOKEN, term="2026-2")
    assert error.value.reason == "nopermissions"

    rejected = json.dumps({"exception": "moodle_exception", "errorcode": "invalidtoken"})
    client = MoodleStructuredDatesClient(opener=_Opener([rejected.encode()]))
    with pytest.raises(MoodleAuthorizationRequired):
        client.fetch_course_grades(webservice_token=TOKEN, term="2026-2")


@pytest.mark.parametrize(
    ("value", "reason"),
    [
        ([], "course_grades_shape"),
        ({"grades": [], "warnings": [], "extra": 1}, "course_grades_shape"),
        ({"warnings": []}, "course_grades_shape"),
        ({"grades": [], "warnings": {}}, "course_grades_shape"),
        ({"grades": [{}] * 501, "warnings": []}, "course_grades_limit"),
        ({"grades": [], "warnings": [{}] * 501}, "course_grades_limit"),
        ({"grades": ["x"]}, "course_grades_item_shape"),
        ({"grades": [{"courseid": True, "grade": "1"}]}, "course_grades_item_shape"),
        ({"grades": [{"courseid": 0, "grade": "1"}]}, "course_grades_item_shape"),
        ({"grades": [{"courseid": 2_147_483_648, "grade": "1"}]}, "course_grades_item_shape"),
        ({"grades": [{"courseid": 1, "grade": 8.5}]}, "course_grades_item_shape"),
        ({"grades": [{"courseid": 1, "grade": "<b>8</b>"}]}, "course_grades_value"),
        ({"grades": [{"courseid": 1, "grade": "9" * 65}]}, "course_grades_value"),
        ({"grades": [{"courseid": 1, "grade": "a\x00b"}]}, "course_grades_value"),
        (
            {"grades": [{"courseid": 1, "grade": "8"}, {"courseid": 1, "grade": "9"}]},
            "course_grades_conflict",
        ),
    ],
)
def test_course_grade_parser_rejects_unexpected_shapes(value: object, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_course_grades(value)
    assert error.value.reason == reason


def test_course_grade_parser_accepts_identical_duplicates_and_dashes() -> None:
    grades, warnings = _parse_course_grades(
        {
            "grades": [
                {"courseid": 1, "grade": "8"},
                {"courseid": 1, "grade": "8"},
                {"courseid": 2, "grade": "–"},
                {"courseid": 3, "grade": "—"},
            ]
        }
    )
    assert grades == {1: "8", 2: None, 3: None}
    assert warnings == 0


def test_auto_renewing_client_retries_grade_read_once_with_a_renewed_token() -> None:
    rejected = json.dumps({"exception": "moodle_exception", "errorcode": "invalidtoken"})
    opener = _Opener([rejected.encode(), _live_shaped_payload()])
    renewed = MoodleTokens(
        webservice_token="R" * 32,
        private_token="P" * 32,
        term="2026-2",
        first_seen_at=1,
        expires_at=None,
    )

    class _Recovery:
        def refresh(self, rejected_token: str, *, term: str, operation: str) -> MoodleTokens:
            assert rejected_token == TOKEN and operation == "fetch_course_grades"
            return renewed

    client = AutoRenewingMoodleClient(
        MoodleStructuredDatesClient(opener=opener),
        _Recovery(),  # type: ignore[arg-type]
    )

    grades = client.fetch_course_grades(webservice_token=TOKEN, term="2026-2")

    assert grades[101] == "8,50"
    assert parse_qs(opener.requests[1].data.decode())["wstoken"] == ["R" * 32]
