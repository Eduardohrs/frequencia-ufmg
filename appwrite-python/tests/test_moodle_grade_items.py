import json
from email.message import Message
from threading import Lock
from typing import Any
from urllib.parse import parse_qs

import pytest

from moodle_structured_dates import (
    InvalidMoodleResponse,
    MoodleStructuredDatesClient,
    MoodleUnavailable,
    _parse_user_grade_items,
)
from moodle_token_store import MoodleAuthorizationRequired

ENDPOINT = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
TOKEN = "T" * 32
USER = 4242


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


class _RoutingOpener:
    """Answer by web-service function and course id, independent of thread order."""

    def __init__(self, site_info: object, courses: dict[int, object]) -> None:
        self.site_info = site_info
        self.courses = courses
        self.calls: list[dict[str, list[str]]] = []
        self._lock = Lock()

    def open(self, request: Any, *, timeout: float) -> _Response:
        fields = parse_qs(request.data.decode())
        with self._lock:
            self.calls.append(fields)
        if fields["wsfunction"] == ["core_webservice_get_site_info"]:
            return _Response(json.dumps(self.site_info).encode())
        assert fields["wsfunction"] == ["gradereport_user_get_grade_items"]
        assert fields["userid"] == [str(USER)]
        answer = self.courses[int(fields["courseid"][0])]
        if isinstance(answer, OSError):
            raise answer
        return _Response(json.dumps(answer).encode())


def _item(**overrides: object) -> dict[str, object]:
    item: dict[str, object] = {
        "id": 11,
        "itemname": "Prova 1 &amp; revis&atilde;o",
        "itemtype": "mod",
        "itemmodule": "quiz",
        "iteminstance": 3,
        "itemnumber": 0,
        "idnumber": "",
        "categoryid": 1,
        "outcomeid": None,
        "scaleid": None,
        "locked": False,
        "cmid": 900,
        "graderaw": 8.0,
        "gradedatesubmitted": None,
        "gradedategraded": 1_789_000_000,
        "gradehiddenbydate": False,
        "gradeneedsupdate": False,
        "gradeishidden": False,
        "gradeislocked": False,
        "gradeisoverridden": False,
        "gradeformatted": "8,00",
        "grademin": 0,
        "grademax": 10,
        "rangeformatted": "0,00&ndash;10,00",
        "percentageformatted": "80,00 %",
        "feedback": "<p>Bom   trabalho</p>",
        "feedbackformat": 1,
    }
    item.update(overrides)
    return item


def _report(course_id: int, items: list[object], user_id: int = USER) -> dict[str, object]:
    return {
        "usergrades": [
            {
                "courseid": course_id,
                "courseidnumber": "",
                "gradeitems": items,
                "maxdepth": 2,
                "userfullname": "Estudante",
                "userid": user_id,
                "useridnumber": "",
            }
        ],
        "warnings": [],
    }


def test_grade_items_read_user_id_once_and_keep_visible_items_by_id() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    course_total = _item(
        id=99,
        itemname=None,
        itemtype="course",
        itemmodule=None,
        cmid=None,
        gradeformatted="-",
        percentageformatted="-",
        feedback="",
        gradedategraded=None,
    )
    opener = _RoutingOpener(
        {"userid": USER, "sitename": "Moodle"},
        {
            101: _report(101, [course_total, _item(), _item(id=12, gradeishidden=True)]),
            102: _report(102, [], user_id=1),
            103: OSError("down"),
        },
    )
    client = MoodleStructuredDatesClient(
        opener=opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    )

    result = client.fetch_user_grade_items(
        webservice_token=TOKEN, term="2026-2", course_ids=[101, 102, 103]
    )

    assert result[102] is None and result[103] is None
    assert result[101] == [
        {
            "id": 99,
            "type": "course",
            "module": None,
            "cmid": None,
            "name": None,
            "grade": None,
            "range": "0,00–10,00",
            "percentage": None,
            "feedback": None,
            "graded_at": None,
        },
        {
            "id": 11,
            "type": "mod",
            "module": "quiz",
            "cmid": 900,
            "name": "Prova 1 & revisão",
            "grade": "8,00",
            "range": "0,00–10,00",
            "percentage": "80,00 %",
            "feedback": "Bom trabalho",
            "graded_at": 1_789_000_000,
        },
    ]
    site_calls = [
        call for call in opener.calls if call["wsfunction"] == ["core_webservice_get_site_info"]
    ]
    assert len(site_calls) == 1 and len(opener.calls) == 4
    read = next(fields for event, fields in events if event == "moodle_grade_items_read")
    assert read["course_count"] == 3
    assert read["failed_count"] == 2
    assert read["failure_reasons"] == ["grade_items_owner", "moodle_unavailable"]
    assert read["item_count"] == 2
    assert "Prova" not in json.dumps(events) and TOKEN not in json.dumps(events)


def test_grade_items_need_a_valid_user_id_and_valid_course_ids() -> None:
    client = MoodleStructuredDatesClient(opener=_RoutingOpener({"userid": "x"}, {}))
    with pytest.raises(InvalidMoodleResponse) as error:
        client.fetch_user_grade_items(webservice_token=TOKEN, term="2026-2", course_ids=[1])
    assert error.value.reason == "site_info_userid"
    client = MoodleStructuredDatesClient(opener=_RoutingOpener([], {}))
    with pytest.raises(InvalidMoodleResponse):
        client.fetch_user_grade_items(webservice_token=TOKEN, term="2026-2", course_ids=[1])
    assert client.fetch_user_grade_items(webservice_token=TOKEN, term="2026-2", course_ids=[]) == {}
    for invalid in ([0], [1, 1], [True], list(range(1, 52))):
        with pytest.raises(ValueError):
            client.fetch_user_grade_items(
                webservice_token=TOKEN,
                term="2026-2",
                course_ids=invalid,  # type: ignore[arg-type]
            )


def test_grade_items_propagate_a_rejected_token_for_renewal() -> None:
    opener = _RoutingOpener(
        {"userid": USER},
        {1: {"exception": "moodle_exception", "errorcode": "invalidtoken"}},
    )
    with pytest.raises(MoodleAuthorizationRequired):
        MoodleStructuredDatesClient(opener=opener).fetch_user_grade_items(
            webservice_token=TOKEN, term="2026-2", course_ids=[1]
        )


def test_grade_items_isolate_unavailable_courses() -> None:
    client = MoodleStructuredDatesClient(opener=_RoutingOpener({"userid": USER}, {}))

    def unavailable(*_args: object, **kwargs: object) -> tuple[object, bytes]:
        if kwargs["function"] == "core_webservice_get_site_info":
            return {"userid": USER}, b"{}"
        raise MoodleUnavailable("down")

    client._webservice_json = unavailable  # type: ignore[method-assign]
    assert client.fetch_user_grade_items(webservice_token=TOKEN, term="2026-2", course_ids=[1]) == {
        1: None
    }


@pytest.mark.parametrize(
    ("value", "reason"),
    [
        ([], "grade_items_shape"),
        ({"usergrades": [], "warnings": []}, "grade_items_shape"),
        ({"usergrades": [], "extra": 1}, "grade_items_shape"),
        ({"usergrades": ["x"]}, "grade_items_shape"),
        ({"usergrades": [{"courseid": 2, "userid": USER, "gradeitems": []}]}, "grade_items_owner"),
        ({"usergrades": [{"courseid": 1, "userid": USER, "gradeitems": {}}]}, "grade_items_shape"),
        (_report(1, ["x"]), "grade_items_item_shape"),
        (_report(1, [_item(gradeishidden="no")]), "grade_items_item_shape"),
        (_report(1, [_item(id=0)]), "grade_items_item_shape"),
        (_report(1, [_item(), _item()]), "grade_items_item_shape"),
        (_report(1, [_item(itemtype="Mod")]), "grade_items_item_shape"),
        (_report(1, [_item(itemmodule=3)]), "grade_items_item_shape"),
        (_report(1, [_item(itemmodule="Quiz!")]), "grade_items_item_shape"),
        (_report(1, [_item(cmid=0)]), "grade_items_item_shape"),
        (_report(1, [_item(gradedategraded=-1)]), "grade_items_item_shape"),
        (_report(1, [_item(gradeformatted=8)]), "grade_items_item_shape"),
        (_report(1, [_item(gradeformatted="9" * 65)]), "grade_items_value"),
        (_report(1, [_item(id=index) for index in range(1, 152)]), "grade_items_limit"),
    ],
)
def test_grade_item_parser_rejects_unexpected_shapes(value: object, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_user_grade_items(value, course_id=1, user_id=USER)
    assert error.value.reason == reason


def test_grade_item_parser_bounds_text_and_drops_cmid_outside_activities() -> None:
    items = _parse_user_grade_items(
        _report(
            1,
            [
                _item(
                    itemtype="manual",
                    itemmodule="",
                    cmid=5,
                    itemname="N" * 400,
                    feedback="F" * 2_000,
                    gradeishidden=0,
                )
            ],
        ),
        course_id=1,
        user_id=USER,
    )
    assert items[0]["cmid"] is None and items[0]["module"] is None
    assert len(str(items[0]["name"])) == 255
    assert len(str(items[0]["feedback"])) == 1_000
