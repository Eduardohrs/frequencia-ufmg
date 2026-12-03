"""Class offers: synthetic responses shaped like the live offer-map service."""

import itertools
import json
from email.message import Message
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.request import Request

import pytest
from offer_map_pdf import offer_pdf, row
from test_main import FakeContext, FakeRequest

import main as function
import siga_offers as so
from firestore_rest import (
    FirestoreAccessDenied,
    FirestoreConflict,
    FirestoreNotFound,
    FirestoreUnavailable,
)
from ufmg_session_store import (
    UFMGReauthenticationRequired,
    UFMGSession,
    UFMGSessionStoreUnavailable,
)

DECEMBER = 1_796_300_000  # 2026-12-03
HOUR = 3600
CATALOG = {
    "versaoRest": {"servico": "WsRelatorioMapaDeOfertaRestDTO"},
    "listaObj": [
        {
            "cursos": [
                {"codigo": "10008", "descricao": "ENGENHARIA  INVENTADA"},
                {"codigo": "02001", "descricao": "COMPUTAÇÃO INVENTADA"},
                {"codigo": "bad", "descricao": "IGNORADO"},
            ],
            "ofertantes": [{"codigo": "1008", "descricao": "DEPARTAMENTO INVENTADO"}],
            "semestresLetivosDeReferencia": [
                {"codigo": "2027/1", "descricao": "2027/1"},
                {"codigo": "2026/2", "descricao": "2026/2"},
                {"codigo": "verão", "descricao": "x"},
            ],
            "tiposDeRelatorio": [],
        }
    ],
}


def catalog_bytes(body: object = CATALOG) -> bytes:
    return json.dumps(body, ensure_ascii=False).encode("iso-8859-1")


class Response:
    def __init__(self, body: bytes, url: str) -> None:
        self.body = body
        self.url = url

    def __enter__(self) -> "Response":
        return self

    def __exit__(self, *_args: object) -> None:
        return None

    def read(self, limit: int) -> bytes:
        return self.body[:limit]

    def geturl(self) -> str:
        return self.url


class Opener:
    def __init__(self, answer: Any) -> None:
        self.answer = answer
        self.requests: list[tuple[Request, float]] = []

    def open(self, request: Request, *, timeout: float) -> Response:
        self.requests.append((request, timeout))
        if isinstance(self.answer, BaseException):
            raise self.answer
        body, url = self.answer if isinstance(self.answer, tuple) else (self.answer, None)
        return Response(body, url or request.full_url)


def client(answer: Any, events: list[Any] | None = None) -> tuple[so.SigaOfferClient, Opener]:
    opener = Opener(answer)
    telemetry = None if events is None else lambda name, fields: events.append((name, fields))
    return so.SigaOfferClient(lambda _jar: opener, telemetry=telemetry), opener


def test_client_reads_catalog_and_report_with_get_only() -> None:
    events: list[Any] = []
    reader, opener = client(catalog_bytes(), events)

    catalog = reader.catalog("token", timeout=5)

    assert catalog == {
        "terms": ["2026/2", "2027/1"],
        "courses": [
            {"code": "10008", "name": "ENGENHARIA INVENTADA"},
            {"code": "02001", "name": "COMPUTAÇÃO INVENTADA"},
        ],
        "departments": [{"code": "1008", "name": "DEPARTAMENTO INVENTADO"}],
    }
    assert opener.requests[0][0].get_method() == "GET"
    assert events[0][1]["outcome"] == "succeeded"

    reader, opener = client(offer_pdf([[row()]]))
    assert (
        len(reader.report("token", kind="department", code="1008", term="2027/1", timeout=9)) == 1
    )
    assert opener.requests[0][0].full_url.endswith("/2-1008-20271/pdf")
    assert opener.requests[0][1] == 9


def _http_error(code: int) -> HTTPError:
    return HTTPError("https://sistemas.ufmg.br/x", code, "x", Message(), None)


@pytest.mark.parametrize(
    ("answer", "error", "reason"),
    [
        (_http_error(500), so.OffersUnavailable, "http_error"),
        (TimeoutError(), so.OffersUnavailable, "timeout"),
        (URLError("down"), so.OffersUnavailable, "transport_error"),
        (_http_error(401), UFMGReauthenticationRequired, None),
        ((b"login", "https://sistemas.ufmg.br/idp/login.jsp"), UFMGReauthenticationRequired, None),
        ((b"x", "https://example.com/x"), so.InvalidOffers, "unexpected_host"),
        (b"x" * 2_000_001, so.InvalidOffers, "response_oversized"),
        (b"not json", so.InvalidOffers, "catalog_unrecognized"),
        (
            catalog_bytes(
                {"listaObj": [{"cursos": [], "ofertantes": [], "semestresLetivosDeReferencia": []}]}
            ),
            so.InvalidOffers,
            "catalog_empty",
        ),
    ],
    ids=[
        "http",
        "timeout",
        "transport",
        "rejected",
        "login",
        "host",
        "oversized",
        "not-json",
        "empty",
    ],
)
def test_client_failures_are_typed(answer: Any, error: type[Exception], reason: str | None) -> None:
    reader, _ = client(answer)

    with pytest.raises(error) as caught:
        reader.catalog("token", timeout=5)

    if reason is not None:
        assert getattr(caught.value, "reason", None) == reason


def test_client_rejects_a_report_that_is_not_the_offer_map() -> None:
    reader, _ = client(b"<html>erro</html>")

    with pytest.raises(so.InvalidOffers) as caught:
        reader.report("token", kind="course", code="10008", term="2027/1", timeout=5)

    assert caught.value.reason == "not_a_pdf"


class Store:
    """In-memory user documents with Firestore's replace preconditions."""

    def __init__(self, follows: object = None) -> None:
        self.documents: dict[tuple[str, ...], dict[str, Any]] = {}
        self.version = 0
        if follows is not None:
            self.follow(follows)

    def follow(self, follows: object) -> None:
        self.documents[("classOffers", "preferences")] = {
            "fields": {"preferencesJson": {"stringValue": json.dumps({"follows": follows})}}
        }

    def get_user_document(self, *segments: str) -> dict[str, Any]:
        try:
            return self.documents[segments]
        except KeyError:
            raise FirestoreNotFound("missing") from None

    def patch_user_document(
        self,
        *segments: str,
        fields: Any,
        expected_update_time: str | None = None,
        create_only: bool = False,
    ) -> dict[str, Any]:
        current = self.documents.get(segments)
        assert create_only == (current is None)
        assert expected_update_time == (None if current is None else current["updateTime"])
        self.version += 1
        self.documents[segments] = {"fields": fields, "updateTime": str(self.version)}
        return self.documents[segments]

    def snapshot(self) -> dict[str, Any]:
        fields = self.documents[("classOffers", "current")]["fields"]
        return json.loads(fields["snapshotJson"]["stringValue"])


SESSION = UFMGSession("token", 1, None)


class Sessions:
    def __init__(self, session: UFMGSession | None = SESSION) -> None:
        self.session = session
        self.loads = 0

    def load(self, _user_id: str, *, now: int) -> UFMGSession | None:
        self.loads += 1
        return self.session


def offer(code: str = "ABC101", turma: str = "TA", seats: int = 40, start: str = "19:00") -> Any:
    return {
        "code": code,
        "title": "ATIVIDADE",
        "turma": turma,
        "type": "Teó.",
        "seats": seats,
        "meetings": [{"day": "mon", "start": start, "end": "22:35"}],
    }


class Client:
    def __init__(self) -> None:
        self.offers: dict[str, Any] = {}
        self.terms = ["2027/1"]
        self.catalog_calls = 0
        self.report_calls: list[str] = []

    def catalog(self, _token: str, *, timeout: float) -> dict[str, Any]:
        self.catalog_calls += 1
        return {
            "terms": list(self.terms),
            "courses": [{"code": "10008", "name": "ENGENHARIA"}],
            "departments": [],
        }

    def report(
        self, _token: str, *, kind: str, code: str, term: str, timeout: float
    ) -> list[dict[str, Any]]:
        self.report_calls.append(f"{kind}:{code}")
        answer = self.offers.get(f"{kind}:{code}", [])
        if isinstance(answer, Exception):
            raise answer
        return list(answer)


COURSE = {"kind": "course", "code": "10008"}
OTHER = {"kind": "course", "code": "02001"}


def refresher(
    store: Store, reader: Client, sessions: Sessions | None = None, **options: Any
) -> so.OfferRefresh:
    return so.OfferRefresh(sessions or Sessions(), reader, so.OfferRepository(store), **options)


def test_follow_list_ignores_malformed_entries_and_is_bounded() -> None:
    assert so.OfferRepository(Store()).follows() == []
    assert so.OfferRepository(Store("nope")).follows() == []
    many = [{"kind": "department", "code": f"{1000 + n}"} for n in range(12)]
    entries = [
        "x",
        {"kind": "other", "code": "1000"},
        {"kind": "course", "code": 5},
        COURSE,
        COURSE,
    ]

    follows = so.OfferRepository(Store(entries + many)).follows()

    assert follows[0] == {"key": "course:10008", "kind": "course", "code": "10008"}
    assert len(follows) == so.MAX_FOLLOWS


def test_unreadable_snapshot_is_replaced_and_oversize_is_refused(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    store = Store()
    store.documents[("classOffers", "current")] = {"fields": {}, "updateTime": "9"}
    repository = so.OfferRepository(store)
    assert repository.read() == (None, "9")
    store.documents[("classOffers", "current")] = {
        "fields": {"snapshotJson": {"stringValue": "[]"}},
        "updateTime": "9",
    }
    assert repository.read() == (None, "9")
    monkeypatch.setattr(so, "MAX_SNAPSHOT_CHARS", 3)

    with pytest.raises(so.InvalidOffers):
        repository.save({"schemaVersion": 1}, captured_at="x", update_time="9")


def test_first_capture_is_silent_then_new_and_changed_offers_are_recorded() -> None:
    store, reader = Store([COURSE]), Client()
    reader.offers["course:10008"] = [offer(), offer("XYZ200")]
    events: list[Any] = []
    refresh = refresher(store, reader, telemetry=lambda name, fields: events.append(name))

    first = refresh.run("user", now=DECEMBER)

    assert first == {"status": "refreshed", "newChanges": 0, "pending": 0, "failed": 0}
    assert store.snapshot()["reports"][0]["name"] == "ENGENHARIA"
    assert events == ["class_offers_refresh_completed"]

    reader.offers["course:10008"] = [
        offer(seats=50, start="20:55"),
        offer("XYZ200"),
        offer("NEW300"),
    ]
    second = refresh.run("user", now=DECEMBER + 12 * HOUR)

    assert second["newChanges"] == 3
    changes = store.snapshot()["changes"]
    assert sorted((c["code"], c["kind"]) for c in changes) == [
        ("ABC101", "schedule"),
        ("ABC101", "seats"),
        ("NEW300", "new"),
    ]
    assert len({c["id"] for c in changes}) == 3


def test_fresh_snapshot_skips_ufmg_and_force_still_waits_two_minutes() -> None:
    store, reader, sessions = Store([COURSE]), Client(), Sessions()
    refresh = refresher(store, reader, sessions)
    refresh.run("user", now=DECEMBER)

    assert refresh.run("user", now=DECEMBER + HOUR)["status"] == "fresh"
    assert refresh.run("user", now=DECEMBER + 60, force=True)["status"] == "fresh"
    assert (sessions.loads, reader.catalog_calls) == (1, 1)
    assert refresh.run("user", now=DECEMBER + 180, force=True)["status"] == "refreshed"
    assert reader.catalog_calls == 2


def test_a_snapshot_without_a_catalog_time_is_read_again() -> None:
    store, reader = Store([COURSE]), Client()
    refresh = refresher(store, reader)
    refresh.run("user", now=DECEMBER)
    snapshot = store.snapshot()
    del snapshot["catalogAt"]
    fields = store.documents[("classOffers", "current")]["fields"]
    fields["snapshotJson"]["stringValue"] = json.dumps(snapshot)

    refresh.run("user", now=DECEMBER + 60)

    assert reader.catalog_calls == 2


def test_enrollment_months_read_more_often() -> None:
    january = 1_800_450_000  # 2027-01-20
    store, reader = Store([COURSE]), Client()
    refresh = refresher(store, reader)
    refresh.run("user", now=january)

    assert refresh.run("user", now=january + 4 * HOUR)["status"] == "refreshed"


def test_following_later_unfollowing_and_new_term() -> None:
    store, reader, sessions = Store([]), Client(), Sessions()
    refresh = refresher(store, reader, sessions)
    assert refresh.run("user", now=DECEMBER)["status"] == "no_follows"
    assert store.snapshot()["catalog"]["terms"] == ["2027/1"]

    # A newly followed report is read with the stored catalog and stays silent.
    store.follow([COURSE, OTHER])
    reader.offers["course:10008"] = [offer()]
    assert refresh.run("user", now=DECEMBER + 60)["newChanges"] == 0
    assert reader.catalog_calls == 1

    # Removing a follow needs no UFMG session.
    store.follow([COURSE])
    loads = sessions.loads
    assert refresh.run("user", now=DECEMBER + 120)["status"] == "refreshed"
    assert sessions.loads == loads
    assert [r["key"] for r in store.snapshot()["reports"]] == ["course:10008"]

    reader.offers["course:10008"] = [offer(), offer("XYZ200")]
    assert refresh.run("user", now=DECEMBER + 600, force=True)["newChanges"] == 1

    # The first publication of the next term is announced; old changes go away.
    reader.terms = ["2027/1", "2027/2"]
    assert refresh.run("user", now=DECEMBER + 12 * HOUR)["newChanges"] == 2
    assert {c["term"] for c in store.snapshot()["changes"]} == {"2027/2"}


def test_failed_or_blanked_reports_keep_the_last_offers() -> None:
    store, reader = Store([COURSE, OTHER]), Client()
    reader.offers["course:10008"] = [offer()]
    reader.offers["course:02001"] = so.OffersUnavailable("timeout")
    refresh = refresher(store, reader)

    assert refresh.run("user", now=DECEMBER)["failed"] == 1
    stub = store.snapshot()["reports"][1]
    assert (stub["error"], "offers" in stub) == ("timeout", False)

    reader.offers["course:10008"] = []
    reader.offers["course:02001"] = [offer("NEW300")]
    result = refresh.run("user", now=DECEMBER + 12 * HOUR)

    kept, recovered = store.snapshot()["reports"]
    assert result == {"status": "refreshed", "newChanges": 0, "pending": 0, "failed": 1}
    assert (kept["error"], len(kept["offers"])) == ("report_became_blank", 1)
    assert (recovered["offers"][0]["code"], "error" in recovered) == ("NEW300", False)


def test_a_rejected_session_keeps_what_was_already_read() -> None:
    store, reader = Store([COURSE, OTHER]), Client()
    reader.offers["course:10008"] = [offer()]
    reader.offers["course:02001"] = UFMGReauthenticationRequired("expired")

    with pytest.raises(UFMGReauthenticationRequired):
        refresher(store, reader).run("user", now=DECEMBER)

    assert [r["key"] for r in store.snapshot()["reports"]] == ["course:10008"]


def test_one_change_listed_by_a_course_and_a_department_map_is_recorded_once() -> None:
    department = {"kind": "department", "code": "1008"}
    store, reader = Store([COURSE, department]), Client()
    refresh = refresher(store, reader)
    refresh.run("user", now=DECEMBER)
    reader.offers["course:10008"] = [offer()]
    reader.offers["department:1008"] = [{**offer(), "type": ""}]

    refresh.run("user", now=DECEMBER + 12 * HOUR)

    assert len(store.snapshot()["changes"]) == 1


def test_time_budget_leaves_later_reports_pending() -> None:
    ticks = itertools.count(0, 20)
    store, reader = Store([COURSE, OTHER]), Client()
    refresh = refresher(store, reader, clock=lambda: float(next(ticks)))

    result = refresh.run("user", now=DECEMBER)

    assert result["pending"] == 1
    assert reader.report_calls == ["course:10008"]
    assert len(store.snapshot()["reports"]) == 1


def test_missing_session_saves_nothing() -> None:
    store = Store([COURSE])

    with pytest.raises(UFMGReauthenticationRequired):
        refresher(store, Client(), Sessions(None)).run("user", now=DECEMBER)

    assert ("classOffers", "current") not in store.documents


class Refresh:
    def __init__(self, failure: Exception | None = None) -> None:
        self.failure = failure
        self.forced: list[bool] = []

    def run(self, _user: str, *, now: int, force: bool) -> dict[str, object]:
        if self.failure is not None:
            raise self.failure
        self.forced.append(force)
        return {"status": "fresh", "newChanges": 0, "pending": 0, "failed": 0}


def _call(monkeypatch: pytest.MonkeyPatch, refresh: Refresh, body: object) -> dict[str, Any]:
    monkeypatch.setattr(function, "_authentication", lambda *_args: ("user", None))
    monkeypatch.setattr(function, "_class_offer_refresh", lambda *_args: refresh)
    context = FakeContext(FakeRequest("POST", "/v1/offers/refresh"))
    context.req.body_json = body
    return function.main(context)


def test_route_forwards_force(monkeypatch: pytest.MonkeyPatch) -> None:
    refresh = Refresh()

    assert _call(monkeypatch, refresh, {})["status"] == 200
    assert _call(monkeypatch, refresh, {"force": True})["body"]["status"] == "fresh"
    assert refresh.forced == [False, True]


@pytest.mark.parametrize("body", [[], {"other": 1}, {"force": "yes"}])
def test_route_rejects_unknown_bodies(monkeypatch: pytest.MonkeyPatch, body: object) -> None:
    assert _call(monkeypatch, Refresh(), body)["status"] == 400


@pytest.mark.parametrize(
    ("failure", "status", "error"),
    [
        (UFMGReauthenticationRequired("x"), 401, "ufmg_reauthentication_required"),
        (so.OffersUnavailable("timeout"), 503, "class_offers_unavailable"),
        (so.InvalidOffers("x"), 502, "class_offers_invalid"),
        (UFMGSessionStoreUnavailable("x"), 503, "ufmg_session_store_unavailable"),
        (FirestoreConflict("x"), 409, "class_offers_conflict"),
        (FirestoreAccessDenied("x"), 403, "course_access_denied"),
        (FirestoreUnavailable("x"), 503, "course_store_unavailable"),
    ],
)
def test_route_maps_failures(
    monkeypatch: pytest.MonkeyPatch, failure: Exception, status: int, error: str
) -> None:
    result = _call(monkeypatch, Refresh(failure), {})

    assert (result["status"], result["body"]["error"]) == (status, error)


def test_route_requires_authentication_and_builds_the_real_service(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(function, "_authentication", lambda *_args: (None, {"status": 401}))
    context = FakeContext(FakeRequest("POST", "/v1/offers/refresh"))
    assert function.main(context) == {"status": 401}

    monkeypatch.setattr(function, "_ufmg_session_store", lambda *_args: Sessions())
    monkeypatch.setattr(function, "_tracked_sessions", lambda _h, _u, store, _t=None: store)
    monkeypatch.setattr(function, "_firestore", lambda *_args: Store())
    assert isinstance(function._class_offer_refresh({}, "user"), so.OfferRefresh)
    assert function._route_name("/v1/offers/refresh") == "/v1/offers/refresh"
    assert function._is_public_api_path("/v1/offers/refresh")
