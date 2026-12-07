"""UFMG mail: synthetic responses shaped like the live Domino webmail (2026-12-07)."""

import json
from email.message import Message
from http.cookiejar import CookieJar
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.request import Request

import pytest
from test_main import FakeContext, FakeRequest

import main as function
import ufmg_mail as um
from ufmg_session_store import (
    UFMGReauthenticationRequired,
    UFMGSession,
    UFMGSessionStoreUnavailable,
)

UNID_A = "0123456789ABCDEF0123456789ABCDEF"
UNID_B = "FEDCBA9876543210FEDCBA9876543210"
MAIL = "/alunos/grad/x/y/fulano.nsf"
MEMBER = "https://pandorga.grude.ufmg.br/"
LANDING = (
    "<body>alunos\\grad\\x\\y\\fulano<p><b>Abrindo seu arquivo de correio, por favor "
    "aguarde .....</b><TITLE> Mail DB Load Page</TITLE>"
    f'<meta http-equiv="refresh" content="0; url=https://correio.grude.ufmg.br{MAIL}">'
).encode("iso-8859-1")


def entry(unid: str, date: str, *, unread: bool = False, subject: str = "Aviso") -> dict:
    value: dict[str, Any] = {
        "@position": "1",
        "@unid": unid,
        "@noteid": "8F6",
        "@siblings": "2",
        "entrydata": [
            {"@columnnumber": "0", "@name": "$86", "number": {"0": "0"}},
            {"@columnnumber": "2", "@name": "$93", "text": {"0": "  Secretaria   DCC "}},
            {"@columnnumber": "3", "@name": "$73", "text": {"0": subject}},
            {"@columnnumber": "4", "@name": "$70", "datetime": {"0": date}},
            "not a column",
        ],
    }
    if unread:
        value["@unread"] = "true"
    return value


def view(entries: list[Any], total: str = "123") -> bytes:
    return json.dumps(
        {
            "@timestamp": "20261207T230000,00Z",
            "@toplevelentries": total,
            "@startindex": "1",
            "viewentry": entries,
        },
        ensure_ascii=False,
    ).encode("iso-8859-1")


class Response:
    def __init__(self, body: bytes, url: str, charset: str | None) -> None:
        self.body = body
        self.url = url
        self.headers = Message()
        self.headers["Content-Type"] = (
            "text/html" if charset is None else f"text/html; charset={charset}"
        )

    def __enter__(self) -> "Response":
        return self

    def __exit__(self, *_args: object) -> None:
        return None

    def read(self, limit: int) -> bytes:
        return self.body[:limit]

    def geturl(self) -> str:
        return self.url


class Opener:
    """Answers in order: (body, final_url, charset) tuples or exceptions."""

    def __init__(self, *answers: Any) -> None:
        self.answers = list(answers)
        self.requests: list[tuple[Request, float]] = []

    def open(self, request: Request, *, timeout: float) -> Response:
        self.requests.append((request, timeout))
        answer = self.answers.pop(0)
        if isinstance(answer, BaseException):
            raise answer
        body, url, charset = answer if len(answer) == 3 else (*answer, None)
        return Response(body, url or request.full_url, charset)


def reader(*answers: Any, events: list[Any] | None = None) -> tuple[um.UfmgMailClient, Opener]:
    opener = Opener(*answers)
    telemetry = None if events is None else lambda name, fields: events.append((name, fields))
    jars: list[Any] = []

    def factory(jar: Any) -> Opener:
        jars.append(jar)
        return opener

    client = um.UfmgMailClient(factory, telemetry=telemetry)
    client.jars = jars  # type: ignore[attr-defined]
    return client, opener


def test_inbox_lists_newest_first_and_counts_unread_with_get_only() -> None:
    events: list[Any] = []
    client, opener = reader(
        (LANDING, MEMBER),
        (
            view(
                [
                    entry(UNID_B, "20261207T101500,00-03", unread=True, subject="Matrícula"),
                    entry(UNID_A, "20261130T080000,00+0530"),
                    entry("bad", "20261130T080000,00Z"),
                    {"@unid": UNID_A, "entrydata": "x", "@unread": "true"},
                    "not an entry",
                ]
            ),
            "https://pandorga.grude.ufmg.br/alunos/x",
            "ISO-8859-1",
        ),
        events=events,
    )

    inbox = client.inbox("token", timeout=7)

    assert inbox == {
        "messages": [
            {
                "id": UNID_B,
                "sender": "Secretaria DCC",
                "subject": "Matrícula",
                "received_at": "2026-12-07T13:15:00Z",
                "unread": True,
            },
            {
                "id": UNID_A,
                "sender": "Secretaria DCC",
                "subject": "Aviso",
                "received_at": "2026-11-30T02:30:00Z",
                "unread": False,
            },
            {"id": UNID_A, "sender": "", "subject": "", "received_at": None, "unread": True},
        ],
        "unread_count": 2,
        "unread_count_complete": True,
    }
    first, second = (request for request, _timeout in opener.requests)
    assert first.full_url == "https://correio.grude.ufmg.br/"
    assert second.full_url == (
        f"https://correio.grude.ufmg.br{MAIL}/($Inbox)?ReadViewEntries"
        "&OutputFormat=JSON&ResortDescending=4&Start=1&Count=500"
    )
    assert {request.get_method() for request, _ in opener.requests} == {"GET"}
    assert {timeout for _, timeout in opener.requests} == {7}
    jar = client.jars[0]  # type: ignore[attr-defined]
    assert [(c.name, c.domain) for c in jar] == [("LtpaToken2", ".ufmg.br")]
    assert [fields["request"] for _, fields in events] == ["entry", "view"]
    assert all(fields["outcome"] == "succeeded" for _, fields in events)


def test_inbox_keeps_the_newest_forty() -> None:
    entries = [entry(UNID_A, "20261207T101500,00Z", unread=True) for _ in range(45)]
    client, _ = reader((LANDING, MEMBER), (view(entries), MEMBER))

    inbox = client.inbox("token", timeout=5)

    assert len(inbox["messages"]) == 40
    assert inbox["unread_count"] == 45


def test_large_inboxes_are_counted_page_by_page() -> None:
    page = [entry(UNID_A, "20261207T101500,00Z")]
    unread_page = [entry(UNID_B, "20261101T101500,00Z", unread=True)]
    client, opener = reader(
        (LANDING, MEMBER), (view(page, "700"), MEMBER), (view(unread_page, "700"), MEMBER)
    )

    inbox = client.inbox("token", timeout=5)

    assert inbox["unread_count"] == 1
    assert inbox["unread_count_complete"] is True
    assert [message["id"] for message in inbox["messages"]] == [UNID_A, UNID_B]
    assert opener.requests[2][0].full_url.endswith("&Start=501&Count=500")

    pages = [(view(page, "2500"), MEMBER) for _ in range(um.MAX_PAGES)]
    client, opener = reader((LANDING, MEMBER), *pages)
    inbox = client.inbox("token", timeout=5)
    assert inbox["unread_count_complete"] is False
    assert len(opener.requests) == 1 + um.MAX_PAGES


def test_a_message_quoting_the_login_page_link_is_still_read() -> None:
    body = (
        b'<p>Entre em <a href="https://sistemas.ufmg.br/idp/login.jsp">MinhaUFMG</a>'
        b" names.nsf?Login</p>"
    )
    client, _ = reader((LANDING, MEMBER), (body, MEMBER))

    assert client.message_text("token", UNID_A, timeout=5).startswith("Entre em MinhaUFMG")


def test_an_empty_inbox_and_odd_dates() -> None:
    client, _ = reader((LANDING, MEMBER), (view([], total="0"), MEMBER))
    assert client.inbox("token", timeout=5) == {
        "messages": [],
        "unread_count": 0,
        "unread_count_complete": True,
    }

    for raw in ["20261307T101500,00Z", "garbage", ""]:
        assert um._date({"datetime": {"0": raw}}) is None
    assert um._date({"datetime": {"0": ["20261207T101500"]}}).isoformat() == (
        "2026-12-07T10:15:00+00:00"
    )
    assert um._first({"text": {"0": []}}, "text") == ""
    assert um._first("x", "text") == ""
    assert um._text({"textlist": {"0": ["Ana", "Bia"]}}) == "Ana"


@pytest.mark.parametrize(
    ("body", "reason"),
    [
        (b"not json", "view_unrecognized"),
        (b"[]", "view_unrecognized"),
        (json.dumps({"@toplevelentries": "x"}).encode(), "view_count_missing"),
        (json.dumps({"@toplevelentries": True}).encode(), "view_count_missing"),
        (json.dumps({"@toplevelentries": 3, "viewentry": {}}).encode(), "view_unrecognized"),
    ],
)
def test_unrecognized_views(body: bytes, reason: str) -> None:
    client, _ = reader((LANDING, MEMBER), (body, MEMBER))

    with pytest.raises(um.InvalidMail) as raised:
        client.inbox("token", timeout=5)

    assert raised.value.reason == reason


def test_message_text_reads_only_the_body_field() -> None:
    body = (
        "<html><head><title>x</title><style>p{}</style></head><body>"
        "<p>Caro aluno,</p><div>Aula&nbsp;cancelada &amp; remarcada<br>sala "
        "3005</div><script>x()</script>\n\n\n<b>Atenciosamente</b></body></html>"
    ).encode("iso-8859-1")
    client, opener = reader((LANDING, MEMBER), (body, MEMBER, "bogus-charset"))

    text = client.message_text("token", UNID_A, timeout=5)

    assert text == "Caro aluno,\n\nAula cancelada & remarcada\nsala 3005\n\nAtenciosamente"
    assert opener.requests[1][0].full_url == (
        f"https://correio.grude.ufmg.br{MAIL}/0/{UNID_A}/Body?OpenField"
    )


def test_message_text_rejects_bad_ids_before_any_request() -> None:
    client, opener = reader()

    with pytest.raises(um.InvalidMail) as raised:
        client.message_text("token", "../names.nsf", timeout=5)

    assert raised.value.reason == "message_id_invalid"
    assert opener.requests == []


def test_message_text_is_capped() -> None:
    client, _ = reader((LANDING, MEMBER), (b"a" * 150_000, MEMBER))

    assert len(client.message_text("token", UNID_A, timeout=5)) == um.MAX_TEXT_CHARS


def _http_error(code: int) -> HTTPError:
    return HTTPError("https://correio.grude.ufmg.br/x", code, "x", Message(), None)


LOGIN_FORM = b'<form action="/names.nsf?Login" method="post"><input name="Password">'


@pytest.mark.parametrize(
    ("entry_answer", "error", "reason"),
    [
        (_http_error(500), um.MailUnavailable, "http_error"),
        (_http_error(404), um.MailUnavailable, "http_error"),
        (TimeoutError(), um.MailUnavailable, "timeout"),
        (URLError("down"), um.MailUnavailable, "transport_error"),
        (_http_error(401), UFMGReauthenticationRequired, None),
        ((b"x", "https://sistemas.ufmg.br/idp/login.jsp"), UFMGReauthenticationRequired, None),
        ((LOGIN_FORM, MEMBER), UFMGReauthenticationRequired, None),
        ((b"x", "https://example.com/"), um.InvalidMail, "unexpected_host"),
        ((b"x", "http://pandorga.grude.ufmg.br/"), um.InvalidMail, "unexpected_host"),
        ((b"x" * 1_500_001, MEMBER), um.InvalidMail, "response_oversized"),
        ((b"<p>no path here</p>", MEMBER), um.InvalidMail, "mail_file_not_found"),
    ],
)
def test_entry_failures(entry_answer: Any, error: type[Exception], reason: str | None) -> None:
    events: list[Any] = []
    client, _ = reader(entry_answer, events=events)

    with pytest.raises(error) as raised:
        client.inbox("token", timeout=5)

    if reason is not None:
        assert raised.value.reason == reason  # type: ignore[attr-defined]
    assert events[0][1]["outcome"] == ("succeeded" if reason == "mail_file_not_found" else "failed")


@pytest.mark.parametrize(
    ("answer", "error", "reason"),
    [
        (_http_error(404), um.InvalidMail, "not_found"),
        (_http_error(403), um.MailUnavailable, "http_error"),
        ((LOGIN_FORM, MEMBER), UFMGReauthenticationRequired, None),
    ],
)
def test_body_failures(answer: Any, error: type[Exception], reason: str | None) -> None:
    client, _ = reader((LANDING, MEMBER), answer)

    with pytest.raises(error) as raised:
        client.message_text("token", UNID_A, timeout=5)

    if reason is not None:
        assert raised.value.reason == reason  # type: ignore[attr-defined]


def test_telemetry_failures_never_break_reads() -> None:
    def broken(_name: str, _fields: object) -> None:
        raise RuntimeError("telemetry down")

    opener = Opener((LANDING, MEMBER), (view([]), MEMBER))
    client = um.UfmgMailClient(lambda _jar: opener, telemetry=broken)
    assert client.inbox("token", timeout=5)["messages"] == []


def test_html_to_text_ignores_a_stray_closing_tag() -> None:
    assert um.html_to_text("</style>c<p>Oi</p>") == "c\nOi"


class Sessions:
    def __init__(self, session: UFMGSession | None | Exception = None) -> None:
        self.session = session

    def load(self, _user: str, *, now: int) -> UFMGSession | None:
        if isinstance(self.session, Exception):
            raise self.session
        return self.session


SESSION = UFMGSession(token="token", created_at=1, expires_at=None)


class FakeClient:
    def __init__(self, failure: Exception | None = None) -> None:
        self.failure = failure
        self.calls: list[tuple[str, ...]] = []

    def inbox(self, token: str, *, timeout: float) -> dict[str, Any]:
        self.calls.append(("inbox", token))
        if self.failure is not None:
            raise self.failure
        return {"messages": [], "unread_count": 0}

    def message_text(self, token: str, unid: str, *, timeout: float) -> str:
        self.calls.append(("message", token, unid))
        if self.failure is not None:
            raise self.failure
        return "Olá"


def _call(
    monkeypatch: pytest.MonkeyPatch,
    path: str,
    *,
    sessions: Sessions | None = None,
    client: FakeClient | None = None,
) -> dict[str, Any]:
    routes: list[str] = []

    def authenticate(_context: Any, _origin: Any, route: str) -> tuple[str, None]:
        routes.append(route)
        return "user", None

    monkeypatch.setattr(function, "_authentication", authenticate)
    monkeypatch.setattr(
        function, "_ufmg_session_store", lambda *_args: sessions or Sessions(SESSION)
    )
    monkeypatch.setattr(function, "_ufmg_mail_client", lambda _t: client or FakeClient())
    result = function.main(FakeContext(FakeRequest("GET", path)))
    result["routes"] = routes
    return result


def test_routes_read_the_inbox_and_one_message(monkeypatch: pytest.MonkeyPatch) -> None:
    client = FakeClient()

    inbox = _call(monkeypatch, "/v1/ufmg/mail", client=client)
    message = _call(monkeypatch, f"/v1/ufmg/mail/messages/{UNID_A}", client=client)

    assert (inbox["status"], inbox["body"]) == (200, {"messages": [], "unread_count": 0})
    assert (message["status"], message["body"]) == (200, {"text": "Olá"})
    assert client.calls == [("inbox", "token"), ("message", "token", UNID_A)]
    assert inbox["routes"] == ["/v1/ufmg/mail"]
    assert message["routes"] == ["/v1/ufmg/mail/messages"]


@pytest.mark.parametrize(
    ("sessions", "failure", "status", "error"),
    [
        (Sessions(None), None, 401, "ufmg_reauthentication_required"),
        (Sessions(UFMGSessionStoreUnavailable("x")), None, 503, "ufmg_session_store_unavailable"),
        (None, UFMGReauthenticationRequired("x"), 401, "ufmg_reauthentication_required"),
        (None, um.MailUnavailable("timeout"), 503, "ufmg_mail_unavailable"),
        (None, um.InvalidMail("x"), 502, "ufmg_mail_invalid"),
    ],
)
def test_routes_map_failures(
    monkeypatch: pytest.MonkeyPatch,
    sessions: Sessions | None,
    failure: Exception | None,
    status: int,
    error: str,
) -> None:
    for path in ("/v1/ufmg/mail", f"/v1/ufmg/mail/messages/{UNID_B}"):
        result = _call(monkeypatch, path, sessions=sessions, client=FakeClient(failure))
        assert (result["status"], result["body"]["error"]) == (status, error)


def test_routes_require_authentication_and_build_the_real_client(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(function, "_authentication", lambda *_args: (None, {"status": 401}))
    assert function.main(FakeContext(FakeRequest("GET", "/v1/ufmg/mail"))) == {"status": 401}
    assert isinstance(function._ufmg_mail_client(None), um.UfmgMailClient)
    assert function._route_name("/v1/ufmg/mail") == "/v1/ufmg/mail"
    assert (
        function._route_name(f"/v1/ufmg/mail/messages/{UNID_A}")
        == "/v1/ufmg/mail/messages/:message_id"
    )
    assert function._is_public_api_path("/v1/ufmg/mail")
    assert function._is_public_api_path(f"/v1/ufmg/mail/messages/{UNID_A}")
    assert not function._is_public_api_path("/v1/ufmg/mail/messages/lowercase")


@pytest.mark.parametrize(
    ("target", "allowed"),
    [
        ("https://pandorga.grude.ufmg.br/", True),
        ("https://sistemas.ufmg.br/idp/login.jsp", True),
        ("http://pandorga.grude.ufmg.br/", False),
        ("https://grude.ufmg.br.evil.example/", False),
        ("https://example.com/", False),
    ],
)
def test_the_real_opener_follows_redirects_only_inside_ufmg(target: str, allowed: bool) -> None:
    opener = um.mail_opener(CookieJar())
    handler = next(h for h in opener.handlers if isinstance(h, um._MailRedirectHandler))
    request = Request("https://correio.grude.ufmg.br/")
    if allowed:
        followed = handler.redirect_request(request, None, 302, "Found", Message(), target)
        assert followed is not None and followed.full_url == target
    else:
        with pytest.raises(URLError):
            handler.redirect_request(request, None, 302, "Found", Message(), target)
    assert um.UfmgMailClient()._opener_factory is um.mail_opener
