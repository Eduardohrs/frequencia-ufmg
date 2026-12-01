import json
from email.message import Message
from threading import Lock
from typing import Any
from urllib.parse import parse_qs

import pytest

from moodle_structured_dates import (
    ANNOUNCEMENT_PAGE_SIZE,
    InvalidMoodleResponse,
    MoodleStructuredDatesClient,
    MoodleUnavailable,
    _parse_forum_discussions,
    _parse_news_forums,
)
from moodle_token_store import MoodleAuthorizationRequired

ENDPOINT = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
ROOT = "https://virtual.ufmg.br/20262"
TOKEN = "T" * 32
READ_ONLY_FUNCTIONS = {"mod_forum_get_forums_by_courses", "mod_forum_get_forum_discussions"}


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
    """Answer by web-service function and (forum id, page), independent of thread order."""

    def __init__(self, forums: object, pages: dict[tuple[int, int], object]) -> None:
        self.forums = forums
        self.pages = pages
        self.calls: list[dict[str, list[str]]] = []
        self._lock = Lock()

    def open(self, request: Any, *, timeout: float) -> _Response:
        fields = parse_qs(request.data.decode())
        with self._lock:
            self.calls.append(fields)
        function = fields["wsfunction"][0]
        assert function in READ_ONLY_FUNCTIONS
        if function == "mod_forum_get_forums_by_courses":
            return _Response(json.dumps(self.forums).encode())
        assert fields["sortorder"] == ["1"]
        assert fields["perpage"] == [str(ANNOUNCEMENT_PAGE_SIZE)]
        answer = self.pages[(int(fields["forumid"][0]), int(fields["page"][0]))]
        if isinstance(answer, OSError):
            raise answer
        return _Response(json.dumps(answer).encode())


def _forum(forum_id: int, course: int, *, kind: str = "news", cmid: int | None = None) -> object:
    return {
        "id": forum_id,
        "cmid": cmid if cmid is not None else forum_id + 1000,
        "course": course,
        "type": kind,
        "name": "Avisos",
        "numdiscussions": 2,
    }


def _discussion(discussion: int, **overrides: object) -> dict[str, object]:
    item: dict[str, object] = {
        "id": discussion + 5000,
        "discussion": discussion,
        "name": "Nome",
        "subject": "Prova &amp; revis&atilde;o",
        "message": "<p>Ol&aacute;,   turma</p><p>Sala 2</p>",
        "messageformat": 1,
        "created": 1_789_000_000 + discussion,
        "modified": 1_789_000_000 + discussion,
        "timemodified": 1_789_000_000 + discussion,
        "userfullname": "Professora  Ana",
        "userid": 7,
        "groupid": -1,
        "attachment": "",
        "pinned": False,
        "locked": False,
        "numreplies": 0,
        "numunread": 1,
    }
    item.update(overrides)
    return item


def _page(*discussions: object) -> dict[str, object]:
    return {"discussions": list(discussions), "warnings": []}


def test_announcements_read_news_forums_only_page_and_never_mark_read() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    full_page = [_discussion(index) for index in range(100, 100 + ANNOUNCEMENT_PAGE_SIZE)]
    opener = _RoutingOpener(
        [
            _forum(11, 101),
            _forum(12, 101, kind="general"),
            _forum(21, 102, cmid=21),
            _forum(31, 103),
        ],
        {
            (11, 0): _page(_discussion(2, pinned=True), _discussion(3, attachment="1")),
            (21, 0): _page(*full_page),
            (21, 1): _page(_discussion(5), _discussion(100)),
            (31, 0): OSError("down"),
        },
    )
    client = MoodleStructuredDatesClient(
        opener=opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    )

    result = client.fetch_course_announcements(
        webservice_token=TOKEN, term="2026-2", course_ids=[101, 102, 103, 104]
    )

    assert result[103] is None
    assert result[104] == []
    assert result[101] == [
        {
            "discussion_id": 2,
            "post_id": 5002,
            "forum_id": 11,
            "cmid": 1011,
            "moodle_course_id": 101,
            "subject": "Prova & revisão",
            "author": "Professora Ana",
            "created": 1_789_000_002,
            "modified": 1_789_000_002,
            "pinned": True,
            "has_attachment": False,
            "text": "Olá, turma Sala 2",
            "url": f"{ROOT}/mod/forum/discuss.php?d=2",
        },
        {
            "discussion_id": 3,
            "post_id": 5003,
            "forum_id": 11,
            "cmid": 1011,
            "moodle_course_id": 101,
            "subject": "Prova & revisão",
            "author": "Professora Ana",
            "created": 1_789_000_003,
            "modified": 1_789_000_003,
            "pinned": False,
            "has_attachment": True,
            "text": "Olá, turma Sala 2",
            "url": f"{ROOT}/mod/forum/discuss.php?d=3",
        },
    ]
    # Forum instance id and course-module id stay separate, even when equal.
    course_102 = result[102]
    assert course_102 is not None and len(course_102) == ANNOUNCEMENT_PAGE_SIZE + 1
    assert {(item["forum_id"], item["cmid"]) for item in course_102} == {(21, 21)}
    # Deduplicated by discussion id, newest modified first.
    assert [item["discussion_id"] for item in course_102][:2] == [149, 148]
    assert course_102[-1]["discussion_id"] == 5
    forum_calls = [
        call for call in opener.calls if call["wsfunction"] == ["mod_forum_get_forums_by_courses"]
    ]
    assert len(forum_calls) == 1
    assert {key: value for key, value in forum_calls[0].items() if key.startswith("courseids")} == {
        "courseids[0]": ["101"],
        "courseids[1]": ["102"],
        "courseids[2]": ["103"],
        "courseids[3]": ["104"],
    }
    assert len(opener.calls) == 5
    read = next(fields for event, fields in events if event == "moodle_course_announcements_read")
    assert read["course_count"] == 4
    assert read["forum_count"] == 4
    assert read["news_forum_count"] == 3
    assert read["request_count"] == 5
    assert read["failed_count"] == 1
    assert read["failure_reasons"] == ["moodle_unavailable"]
    assert read["announcement_count"] == ANNOUNCEMENT_PAGE_SIZE + 3
    assert read["truncated_course_count"] == 0
    dumped = json.dumps(events)
    assert "Prova" not in dumped and "Ana" not in dumped and TOKEN not in dumped


def test_announcements_are_bounded_per_course() -> None:
    first = [_discussion(index) for index in range(1, 51)]
    second = [_discussion(index) for index in range(51, 101)]
    opener = _RoutingOpener(
        [_forum(11, 101), _forum(12, 101)],
        {
            (11, 0): _page(*first),
            (11, 1): _page(*second),
            (12, 0): _page(_discussion(500)),
        },
    )
    events: list[tuple[str, dict[str, object]]] = []
    result = MoodleStructuredDatesClient(
        opener=opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    ).fetch_course_announcements(webservice_token=TOKEN, term="2026-2", course_ids=[101])

    notices = result[101]
    assert notices is not None and len(notices) == 100
    assert notices[0]["discussion_id"] == 500 and notices[-1]["discussion_id"] == 2
    # The first forum stops after its page budget, without a third request.
    assert len(opener.calls) == 4
    read = next(fields for event, fields in events if event == "moodle_course_announcements_read")
    assert read["truncated_course_count"] == 1


def test_announcements_mark_a_full_last_page_as_truncated() -> None:
    first = [_discussion(index) for index in range(1, 51)]
    second = [_discussion(index) for index in range(51, 101)]
    opener = _RoutingOpener([_forum(11, 101)], {(11, 0): _page(*first), (11, 1): _page(*second)})
    events: list[tuple[str, dict[str, object]]] = []
    result = MoodleStructuredDatesClient(
        opener=opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    ).fetch_course_announcements(webservice_token=TOKEN, term="2026-2", course_ids=[101])

    assert len(result[101] or []) == 100
    read = next(fields for event, fields in events if event == "moodle_course_announcements_read")
    assert read["truncated_course_count"] == 1


def test_announcements_validate_course_ids_and_skip_empty_requests() -> None:
    client = MoodleStructuredDatesClient(opener=_RoutingOpener([], {}))
    assert (
        client.fetch_course_announcements(webservice_token=TOKEN, term="2026-2", course_ids=[])
        == {}
    )
    for invalid in ([0], [1, 1], [True], list(range(1, 52))):
        with pytest.raises(ValueError):
            client.fetch_course_announcements(
                webservice_token=TOKEN,
                term="2026-2",
                course_ids=invalid,  # type: ignore[arg-type]
            )


def test_announcements_propagate_a_rejected_token_for_renewal() -> None:
    opener = _RoutingOpener(
        [_forum(11, 1)],
        {(11, 0): {"exception": "moodle_exception", "errorcode": "invalidtoken"}},
    )
    with pytest.raises(MoodleAuthorizationRequired):
        MoodleStructuredDatesClient(opener=opener).fetch_course_announcements(
            webservice_token=TOKEN, term="2026-2", course_ids=[1]
        )


def test_announcements_propagate_a_failed_forum_list() -> None:
    opener = _RoutingOpener({"exception": "x", "errorcode": "nopermissions"}, {})
    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=opener).fetch_course_announcements(
            webservice_token=TOKEN, term="2026-2", course_ids=[1]
        )
    assert error.value.reason == "nopermissions"


def test_announcements_isolate_a_malformed_course() -> None:
    opener = _RoutingOpener(
        [_forum(11, 1), _forum(21, 2)],
        {(11, 0): _page("bad"), (21, 0): _page(_discussion(1))},
    )
    events: list[tuple[str, dict[str, object]]] = []
    result = MoodleStructuredDatesClient(
        opener=opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    ).fetch_course_announcements(webservice_token=TOKEN, term="2026-2", course_ids=[1, 2])
    assert result[1] is None and len(result[2] or []) == 1
    read = next(fields for event, fields in events if event == "moodle_course_announcements_read")
    assert read["failure_reasons"] == ["discussions_item_shape"]


def test_announcements_isolate_unavailable_courses() -> None:
    client = MoodleStructuredDatesClient(opener=_RoutingOpener([], {}))

    def unavailable(*_args: object, **kwargs: object) -> tuple[object, bytes]:
        if kwargs["function"] == "mod_forum_get_forums_by_courses":
            return [_forum(11, 1)], b"[]"
        raise MoodleUnavailable("down")

    client._webservice_json = unavailable  # type: ignore[method-assign]
    assert client.fetch_course_announcements(
        webservice_token=TOKEN, term="2026-2", course_ids=[1]
    ) == {1: None}


@pytest.mark.parametrize(
    ("value", "reason"),
    [
        ({}, "forums_shape"),
        ([_forum(index, 1) for index in range(1, 502)], "forums_limit"),
        (["x"], "forums_item_shape"),
        ([{"type": 3}], "forums_item_shape"),
        ([{"type": "News!"}], "forums_item_shape"),
        ([_forum(0, 1)], "forums_item_shape"),
        ([{**_forum(1, 1), "cmid": "2"}], "forums_item_shape"),
        ([{**_forum(1, 1), "course": True}], "forums_item_shape"),
        ([_forum(1, 1), _forum(1, 1)], "forums_item_shape"),
        ([_forum(1, 9)], "forums_course"),
    ],
)
def test_forum_parser_rejects_unexpected_shapes(value: object, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_news_forums(value, course_ids={1})
    assert error.value.reason == reason


def test_forum_parser_ignores_other_forum_types_without_reading_their_ids() -> None:
    forums, count = _parse_news_forums(
        [{"type": "general"}, {"type": "qanda", "id": "x"}, _forum(5, 1)], course_ids={1}
    )
    assert forums == {1: [(5, 1005)]} and count == 3


@pytest.mark.parametrize(
    ("value", "reason"),
    [
        ([], "discussions_shape"),
        ({"discussions": [], "extra": 1}, "discussions_shape"),
        ({"discussions": {}}, "discussions_shape"),
        ({"discussions": [], "warnings": {}}, "discussions_shape"),
        (_page(*[_discussion(index) for index in range(1, 52)]), "discussions_limit"),
        (_page("x"), "discussions_item_shape"),
        (_page(_discussion(0)), "discussions_item_shape"),
        (_page(_discussion(1, id=True)), "discussions_item_shape"),
        (_page(_discussion(1, created=-1)), "discussions_item_shape"),
        (_page(_discussion(1, modified=5_000_000_000)), "discussions_item_shape"),
        (_page(_discussion(1, modified="1")), "discussions_item_shape"),
        (_page(_discussion(1, subject=3)), "discussions_item_shape"),
        (_page(_discussion(1, name=3)), "discussions_item_shape"),
        (_page(_discussion(1, userfullname=3)), "discussions_item_shape"),
        (_page(_discussion(1, pinned="yes")), "discussions_item_shape"),
        (_page(_discussion(1, message=3)), "discussions_item_shape"),
        (_page(_discussion(1, attachment=[])), "discussions_item_shape"),
    ],
)
def test_discussion_parser_rejects_unexpected_shapes(value: object, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_forum_discussions(value, course_id=1, forum_id=2, cmid=3, root=ROOT)
    assert error.value.reason == reason


def test_discussion_parser_bounds_text_and_falls_back_to_the_name() -> None:
    (first, second, third) = _parse_forum_discussions(
        {
            "discussions": [
                _discussion(
                    1,
                    subject="",
                    name="N" * 400,
                    userfullname="A" * 400,
                    message="x " * 5_000,
                    attachment=1,
                    pinned=1,
                ),
                _discussion(2, subject=None, name=None, userfullname=None, attachment=None),
                _discussion(3, attachment="0", pinned=0),
            ]
        },
        course_id=1,
        forum_id=2,
        cmid=3,
        root=ROOT,
    )
    assert first["subject"] == "N" * 255 and first["author"] == "A" * 255
    assert len(str(first["text"])) == 4_000
    assert first["has_attachment"] is True and first["pinned"] is True
    assert second["subject"] is None and second["author"] is None
    assert second["has_attachment"] is False
    assert third["has_attachment"] is False and third["pinned"] is False
    assert (
        _parse_forum_discussions(
            {"discussions": [_discussion(4, attachment=0, message=None)]},
            course_id=1,
            forum_id=2,
            cmid=3,
            root=ROOT,
        )[0]["text"]
        == ""
    )
