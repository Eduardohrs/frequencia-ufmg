import json
from email.message import Message
from typing import Any
from urllib.parse import parse_qs

import pytest

from moodle_structured_dates import (
    INBOX_PAGE_SIZE,
    MAX_INBOX_CONVERSATIONS,
    MAX_INBOX_MESSAGE_TEXT,
    InvalidMoodleResponse,
    MoodleStructuredDatesClient,
    _parse_message_conversations,
    conversation_order,
)
from moodle_token_store import MoodleAuthorizationRequired

ENDPOINT = "https://virtual.ufmg.br/20262/webservice/rest/server.php"
ROOT = "https://virtual.ufmg.br/20262"
TOKEN = "T" * 32
ME = 77
READ_ONLY_FUNCTIONS = {"core_webservice_get_site_info", "core_message_get_conversations"}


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
    """Answer site info and conversation pages by ``limitfrom``."""

    def __init__(self, pages: dict[int, object], site: object | None = None) -> None:
        self.pages = pages
        self.site = site if site is not None else {"userid": ME, "sitename": "Moodle"}
        self.calls: list[dict[str, list[str]]] = []

    def open(self, request: Any, *, timeout: float) -> _Response:
        fields = parse_qs(request.data.decode())
        self.calls.append(fields)
        function = fields["wsfunction"][0]
        # Never mark as read, send, mute or delete anything.
        assert function in READ_ONLY_FUNCTIONS
        if function == "core_webservice_get_site_info":
            return _Response(json.dumps(self.site).encode())
        assert fields["userid"] == [str(ME)]
        assert fields["limitnum"] == [str(INBOX_PAGE_SIZE)]
        assert set(fields) == {"moodlewsrestformat", "wsfunction", "wstoken", "userid"} | {
            "limitfrom",
            "limitnum",
        }
        return _Response(json.dumps(self.pages[int(fields["limitfrom"][0])]).encode())


def _member(fullname: object = "Professora  Ana &amp; Cia", **extra: object) -> dict[str, object]:
    return {
        "id": 9,
        "fullname": fullname,
        "profileurl": "https://virtual.ufmg.br/20262/user/profile.php?id=9",
        "profileimageurl": "https://virtual.ufmg.br/pic.png",
        "profileimageurlsmall": "https://virtual.ufmg.br/pic-small.png",
        "isonline": None,
        "showonlinestatus": True,
        "isblocked": False,
        "iscontact": True,
        "isdeleted": False,
        "canmessageevenifblocked": False,
        "canmessage": True,
        "requirescontact": False,
        "contactrequests": [],
        **extra,
    }


def _message(
    message_id: int, *, sent: int, sender: int = 9, text: object = None
) -> dict[str, object]:
    return {
        "id": message_id,
        "useridfrom": sender,
        "text": "<p>Ol&aacute;,   tudo bem?</p>" if text is None else text,
        "timecreated": sent,
    }


def _conversation(conversation_id: int, **overrides: object) -> dict[str, object]:
    item: dict[str, object] = {
        "id": conversation_id,
        "name": "",
        "subname": None,
        "imageurl": None,
        "type": 1,
        "membercount": 2,
        "ismuted": False,
        "isfavourite": False,
        "isread": True,
        "unreadcount": None,
        "members": [_member()],
        "messages": [_message(conversation_id + 1000, sent=1_789_000_000 + conversation_id)],
        "candeletemessagesforallusers": False,
    }
    item.update(overrides)
    return item


def _page(*conversations: object) -> dict[str, object]:
    return {"conversations": list(conversations)}


def test_conversations_keep_only_the_inbox_contract_and_never_write() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    opener = _Opener(
        {
            0: _page(
                _conversation(1, unreadcount=2, isfavourite=True),
                _conversation(
                    2,
                    type=2,
                    name="Grupo  de estudos",
                    members=[_member(), _member("Outro")],
                    messages=[_message(5, sent=1_789_100_000, sender=ME)],
                    ismuted=1,
                ),
                _conversation(3, type=3, members=[_member("Eu")]),
                _conversation(4, messages=[], members=[]),
                _conversation(6, messages=[_message(7, sent=1_789_000_000, text="x" * 900)]),
            )
        }
    )
    client = MoodleStructuredDatesClient(
        opener=opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    )

    result = client.fetch_message_conversations(webservice_token=TOKEN, term="2026-2")

    assert [item["conversation_id"] for item in result] == [2, 1, 6, 4]
    assert result[0] == {
        "conversation_id": 2,
        "type": "group",
        "name": "Grupo de estudos",
        "unread_count": 0,
        "favourite": False,
        "muted": True,
        "last_message": {
            "message_id": 5,
            "text": "Olá, tudo bem?",
            "time": 1_789_100_000,
            "from_me": True,
        },
        "url": f"{ROOT}/message/index.php?convid=2",
    }
    assert result[1] == {
        "conversation_id": 1,
        "type": "individual",
        "name": "Professora Ana & Cia",
        "unread_count": 2,
        "favourite": True,
        "muted": False,
        "last_message": {
            "message_id": 1001,
            "text": "Olá, tudo bem?",
            "time": 1_789_000_001,
            "from_me": False,
        },
        "url": f"{ROOT}/message/index.php?convid=1",
    }
    last = result[2]["last_message"]
    assert isinstance(last, dict) and len(last["text"]) == MAX_INBOX_MESSAGE_TEXT
    assert result[3]["name"] is None and result[3]["last_message"] is None
    dumped = json.dumps(result)
    assert "pic" not in dumped and "profile" not in dumped and '"id"' not in dumped
    assert [call["wsfunction"] for call in opener.calls] == [
        ["core_webservice_get_site_info"],
        ["core_message_get_conversations"],
    ]
    read = next(fields for event, fields in events if event == "moodle_message_conversations_read")
    assert read["request_count"] == 2
    assert read["conversation_count"] == 4
    assert read["group_conversation_count"] == 1
    assert read["unread_total"] == 2
    assert read["truncated"] is False
    assert isinstance(read["duration_ms"], int)
    events_dump = json.dumps(events)
    assert "Ana" not in events_dump and "tudo" not in events_dump and TOKEN not in events_dump


def test_conversations_page_until_a_short_page_and_stay_bounded() -> None:
    def full(start: int) -> object:
        return _page(*[_conversation(start + index + 1) for index in range(INBOX_PAGE_SIZE)])

    opener = _Opener({0: full(0), 51: full(0), 102: _page(_conversation(500))})
    result = MoodleStructuredDatesClient(opener=opener).fetch_message_conversations(
        webservice_token=TOKEN, term="2026-2"
    )
    # Duplicates across pages are kept once.
    assert len(result) == INBOX_PAGE_SIZE + 1
    assert len(opener.calls) == 4

    events: list[tuple[str, dict[str, object]]] = []
    bounded = _Opener({offset: full(offset) for offset in range(0, 204, INBOX_PAGE_SIZE)})
    result = MoodleStructuredDatesClient(
        opener=bounded, telemetry=lambda event, fields: events.append((event, dict(fields)))
    ).fetch_message_conversations(webservice_token=TOKEN, term="2026-2")
    assert len(result) == MAX_INBOX_CONVERSATIONS
    assert result[0]["conversation_id"] == 204
    assert len(bounded.calls) == 5
    read = next(fields for event, fields in events if event == "moodle_message_conversations_read")
    assert read["truncated"] is True


def test_conversations_require_the_users_moodle_id() -> None:
    for site in ({"userid": 0}, {"userid": True}, ["x"]):
        with pytest.raises(InvalidMoodleResponse) as error:
            MoodleStructuredDatesClient(opener=_Opener({}, site=site)).fetch_message_conversations(
                webservice_token=TOKEN, term="2026-2"
            )
        assert error.value.reason == "site_info_userid"


def test_conversations_propagate_failures_and_rejected_tokens() -> None:
    rejected = _Opener({0: {"exception": "moodle_exception", "errorcode": "invalidtoken"}})
    with pytest.raises(MoodleAuthorizationRequired):
        MoodleStructuredDatesClient(opener=rejected).fetch_message_conversations(
            webservice_token=TOKEN, term="2026-2"
        )
    failed = _Opener({0: {"exception": "x", "errorcode": "nopermissions"}})
    with pytest.raises(InvalidMoodleResponse) as error:
        MoodleStructuredDatesClient(opener=failed).fetch_message_conversations(
            webservice_token=TOKEN, term="2026-2"
        )
    assert error.value.reason == "nopermissions"


@pytest.mark.parametrize(
    ("value", "reason"),
    [
        ([], "conversations_shape"),
        ({"conversations": [], "extra": 1}, "conversations_shape"),
        ({"conversations": {}}, "conversations_shape"),
        ({"conversations": [], "warnings": {}}, "conversations_shape"),
        (
            {"conversations": [_conversation(1)] * (INBOX_PAGE_SIZE + 1)},
            "conversations_limit",
        ),
        (_page("bad"), "conversations_item_shape"),
        (_page(_conversation(0)), "conversations_item_shape"),
        (_page(_conversation(1, type=4)), "conversations_item_shape"),
        (_page(_conversation(1, type="1")), "conversations_item_shape"),
        (_page(_conversation(1, name=3)), "conversations_item_shape"),
        (_page(_conversation(1, unreadcount=-1)), "conversations_item_shape"),
        (_page(_conversation(1, unreadcount=True)), "conversations_item_shape"),
        (_page(_conversation(1, unreadcount=10_001)), "conversations_item_shape"),
        (_page(_conversation(1, isfavourite=2)), "conversations_item_shape"),
        (_page(_conversation(1, ismuted="no")), "conversations_item_shape"),
        (_page(_conversation(1, members={})), "conversations_item_shape"),
        (_page(_conversation(1, members=["x"])), "conversations_item_shape"),
        (_page(_conversation(1, messages={})), "conversations_item_shape"),
        (_page(_conversation(1, members=[_member(5)])), "conversations_item_shape"),
        (_page(_conversation(1, messages=["x"])), "conversations_message_shape"),
        (
            _page(_conversation(1, messages=[_message(0, sent=1)])),
            "conversations_message_shape",
        ),
        (
            _page(_conversation(1, messages=[_message(1, sent=-1)])),
            "conversations_message_shape",
        ),
        (
            _page(_conversation(1, messages=[{**_message(1, sent=1), "useridfrom": "9"}])),
            "conversations_message_shape",
        ),
        (
            _page(_conversation(1, messages=[_message(1, sent=1, text=5)])),
            "conversations_message_shape",
        ),
    ],
)
def test_conversations_reject_malformed_pages(value: object, reason: str) -> None:
    with pytest.raises(InvalidMoodleResponse) as error:
        _parse_message_conversations(value, user_id=ME, root=ROOT)
    assert error.value.reason == reason


def test_conversations_accept_moodle_defaults() -> None:
    raw = {
        "id": 8,
        "type": 2,
        "name": None,
        "unreadcount": 3,
    }
    count, kept = _parse_message_conversations(
        {"conversations": [raw], "warnings": []}, user_id=ME, root=ROOT
    )
    assert count == 1
    assert kept == [
        {
            "conversation_id": 8,
            "type": "group",
            "name": None,
            "unread_count": 3,
            "favourite": False,
            "muted": False,
            "last_message": None,
            "url": f"{ROOT}/message/index.php?convid=8",
        }
    ]
    _, (with_null_text,) = _parse_message_conversations(
        _page(_conversation(9, messages=[{**_message(1, sent=1), "text": None}])),
        user_id=ME,
        root=ROOT,
    )
    assert with_null_text["last_message"] == {
        "message_id": 1,
        "text": "",
        "time": 1,
        "from_me": False,
    }


def test_conversation_order_is_newest_message_first_then_id() -> None:
    def item(conversation_id: int, sent: int | None) -> dict[str, object]:
        return {
            "conversation_id": conversation_id,
            "last_message": None if sent is None else {"time": sent},
        }

    items = [item(1, None), item(2, 5), item(3, 5), item(4, 9), item(5, None)]
    assert [value["conversation_id"] for value in sorted(items, key=conversation_order)] == [
        4,
        3,
        2,
        5,
        1,
    ]
