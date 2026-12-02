"""SIGA study plan reader: synthetic JSON shaped like the live web-service contract.

The shape (keys, nesting, latin-1 encoding, two-GET sequence of
WsPlanosDeEstudos then WsPlanoDetalhes) mirrors what the parent verified live;
every value (codes, titles, grades, registros) is invented.
"""

import itertools
import json
from collections.abc import Callable
from email.message import Message
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qsl, urlsplit
from urllib.request import HTTPCookieProcessor, OpenerDirector, Request

import pytest

import siga_study_plan as sp
from siga_study_plan import (
    DETAIL_PATH,
    LIST_PATH,
    InvalidStudyPlanPage,
    SigaStudyPlanClient,
    SigaStudyPlanSync,
    StudyPlanRepository,
    StudyPlanUnavailable,
)
from ufmg_course_import import _HTTPSOnlyRedirectHandler

HOST = "https://sistemas.ufmg.br"
REGISTRO = "77"


# --------------------------------------------------------------------------- payloads


def activity(
    *,
    codigo: object = "DIG-DCC205",
    nome: object = "ALGORITMOS I",
    carga: object = 60,
    grupo: object = "Obrigatórias / Núcleo Específico",
    nota: object = "85,0",
    frequencia: object = "S",
    conceito: object = "A",
    situacao: object = "APROVADA",
) -> dict[str, object]:
    return {
        "codigo": codigo,
        "nome": nome,
        "cargaHoraria": carga,
        "grupoDeAtividades": grupo,
        "nota": nota,
        "frequencia": frequencia,
        "conceito": conceito,
        "situacao": situacao,
    }


def semester(
    *,
    semestre: object = "20262",
    rsg: object = "80,50",
    carga: object = 360,
    situacao: object = "Em curso",
    atividades: object | None = None,
) -> dict[str, object]:
    return {
        "semestre": semestre,
        "rsgOuNsg": rsg,
        "cargaHorariaTotal": carga,
        "situacao": situacao,
        "cabecalhoNSG": "ignored",
        "atividades": [activity()] if atividades is None else atividades,
    }


def inconsistencia(
    *,
    semestre: object = "20262",
    descricao: object = "Pré-requisito",
    data: object = "01/12/2026 10:00",
) -> dict[str, object]:
    return {"semestre": semestre, "dataDeDeteccao": data, "descricao": descricao}


def plan(
    *,
    plan_id: object = "101",
    estado: object = "Vigente",
    created: object = "25/11/2026 14:23",
    semestres: object | None = None,
    inconsistencias: object | None = None,
) -> dict[str, object]:
    return {
        "id": plan_id,
        "versao": 1,
        "percurso": "DIG",
        "estado": estado,
        "dataDeCriacao": created,
        "dataDaUltimaAlteracao": "26/11/2026 09:00",
        "cargaHorariaMinima": 3000,
        "semestres": [] if semestres is None else semestres,
        "inconsistencias": [] if inconsistencias is None else inconsistencias,
    }


def list_payload(*plans: object) -> dict[str, object]:
    return {"versaoRest": "1", "listaObj": list(plans)}


def detail_plan(**options: object) -> dict[str, object]:
    options.setdefault("semestres", [semester()])
    options.setdefault("inconsistencias", [inconsistencia()])
    return plan(**options)


def detail_payload(the_plan: object, *, wrapped: bool = True) -> object:
    return {"versaoRest": "1", "listaObj": [the_plan]} if wrapped else the_plan


# ----------------------------------------------------------------------- transport


class FakeResponse:
    def __init__(self, body: bytes, *, url: str) -> None:
        self._raw = body
        self._url = url
        self.headers = Message()

    def __enter__(self) -> "FakeResponse":
        return self

    def __exit__(self, *_: object) -> None:
        return None

    def read(self, limit: int) -> bytes:
        return self._raw[:limit]

    def geturl(self) -> str:
        return self._url


Handler = Callable[[Request], FakeResponse]


class FakeOpener:
    """Routes the two-GET sequence by path and query; records every request."""

    def __init__(
        self,
        *,
        lists: dict[str, object] | None = None,
        details: dict[str, object] | None = None,
        override: Handler | None = None,
    ) -> None:
        self.lists = lists if lists is not None else {REGISTRO: list_payload(plan())}
        self.details = details if details is not None else {"101": detail_payload(detail_plan())}
        self.override = override
        self.paths: list[str] = []
        self.queries: list[str] = []
        self.timeouts: list[float] = []

    def open(self, request: Request, *, timeout: float) -> FakeResponse:
        self.timeouts.append(timeout)
        url = urlsplit(request.full_url)
        self.paths.append(url.path)
        self.queries.append(url.query)
        if self.override is not None:
            return self.override(request)
        params = dict(parse_qsl(url.query))
        if url.path == LIST_PATH:
            value = self.lists[params["numeroRegistro"]]
        else:
            value = self.details[params["idPlano"]]
        body = (
            value
            if isinstance(value, bytes)
            else json.dumps(value, ensure_ascii=False).encode("iso-8859-1")
        )
        return FakeResponse(body, url=request.full_url)


def client_for(opener: Any, **options: Any) -> SigaStudyPlanClient:
    jars: list[Any] = []

    def factory(jar: Any) -> Any:
        jars.append(jar)
        return opener

    client = SigaStudyPlanClient(opener_factory=factory, **options)
    client.jars = jars  # type: ignore[attr-defined]
    return client


def fetch(opener: FakeOpener, *, registros: list[str] | None = None, **options: Any):
    client = client_for(opener, **options)
    plans = client.fetch("ltpa-secret", registros=registros or [REGISTRO])
    return client, plans


def _single(response: FakeResponse) -> FakeOpener:
    return FakeOpener(override=lambda request: response)


def _raise(error: Exception) -> Handler:
    def handler(request: Request) -> FakeResponse:
        raise error

    return handler


# ------------------------------------------------------------------------- client


def test_reads_the_plan_list_then_the_selected_detail() -> None:
    opener = FakeOpener()
    client, plans = fetch(opener)

    assert opener.paths == [LIST_PATH, DETAIL_PATH]
    # The numeroRegistro and idPlano ride in the query, never the logged path.
    assert opener.queries == ["numeroRegistro=77", "idPlano=101"]
    assert client.requests == 2 and client.response_bytes > 0
    assert set(opener.timeouts) == {20}
    assert plans == [
        {
            "createdAt": "25/11/2026 14:23",
            "semesters": [
                {
                    "term": "2026-2",
                    "workload": {"min": 360, "max": None},
                    "globalGrade": "80,50",
                    "situacao": "Em curso",
                    "activities": [
                        {
                            "code": "DCC205",
                            "title": "ALGORITMOS I",
                            "workload": {"min": 60, "max": None},
                            "group": "Obrigatórias / Núcleo Específico",
                            "grade": "85,0",
                            "attendance": "S",
                            "status": "APROVADA",
                            "conceito": "A",
                        }
                    ],
                }
            ],
            "warnings": [
                {
                    "term": "2026-2",
                    "description": "Pré-requisito",
                    "detectedAt": "01/12/2026 10:00",
                }
            ],
        }
    ]
    # One LTPA-only session, built from the token we hold.
    assert len(client.jars) == 1  # type: ignore[attr-defined]
    for jar in client.jars:  # type: ignore[attr-defined]
        assert [(c.name, c.value, c.domain, c.secure) for c in jar] == [
            ("LtpaToken2", "ltpa-secret", ".ufmg.br", True)
        ]


def test_reads_only_the_vigente_plan_and_ignores_the_others() -> None:
    plans_in_list = list_payload(
        plan(plan_id="201", estado="Simulado"),
        plan(plan_id="101", estado="Vigente"),
        plan(plan_id="301", estado="Desativado"),
    )
    opener = FakeOpener(lists={REGISTRO: plans_in_list})
    client, plans = fetch(opener)

    assert len(plans) == 1 and "kind" not in plans[0]
    # Only the Vigente plan's detail is fetched; simulado/desativado are skipped.
    assert [q for q in opener.queries if q.startswith("idPlano")] == ["idPlano=101"]
    assert client.requests == 2


def test_no_vigente_plan_reads_no_detail_and_returns_nothing() -> None:
    plans_in_list = list_payload(
        plan(plan_id="201", estado="Simulado"),
        plan(plan_id="301", estado="Desativado"),
    )
    opener = FakeOpener(lists={REGISTRO: plans_in_list})
    client, plans = fetch(opener)

    assert plans == []
    assert not any(q.startswith("idPlano") for q in opener.queries)
    assert client.requests == 1


def test_finds_the_vigente_plan_across_several_registros() -> None:
    lists = {
        "77": list_payload(plan(plan_id="201", estado="Simulado")),
        "88": list_payload(
            plan(plan_id="201", estado="Simulado"),  # duplicate id, dropped
            plan(plan_id="101", estado="Vigente"),
        ),
    }
    opener = FakeOpener(lists=lists)
    _, plans = fetch(opener, registros=["77", "88", "77"])  # repeated registro ignored

    assert len(plans) == 1
    assert [q for q in opener.queries if q.startswith("numeroRegistro")] == [
        "numeroRegistro=77",
        "numeroRegistro=88",
    ]
    assert [q for q in opener.queries if q.startswith("idPlano")] == ["idPlano=101"]


def test_skips_a_detail_that_no_longer_reads_as_vigente() -> None:
    opener = FakeOpener(
        details={"101": detail_payload(detail_plan(plan_id="101", estado="Simulado"))}
    )
    _, plans = fetch(opener)
    assert plans == []


def test_reads_a_bare_detail_object_without_the_listaobj_envelope() -> None:
    opener = FakeOpener(
        details={"101": detail_payload(detail_plan(inconsistencias=[]), wrapped=False)}
    )
    _, plans = fetch(opener)
    assert plans[0]["createdAt"] == "25/11/2026 14:23"


@pytest.mark.parametrize(
    ("registros", "reason"),
    [
        ([], "no_registro"),
        (["abc"], "no_registro"),
        ([123], "no_registro"),
    ],
)
def test_no_usable_registro_raises(registros: list[object], reason: str) -> None:
    with pytest.raises(StudyPlanUnavailable) as raised:
        client_for(FakeOpener()).fetch("t", registros=registros)  # type: ignore[arg-type]
    assert raised.value.reason == reason


@pytest.mark.parametrize(("timeout", "budget"), [(0.5, 40), (21, 40), (12, 4), (12, 91)])
def test_rejects_unbounded_limits(timeout: float, budget: float) -> None:
    with pytest.raises(ValueError, match="limits"):
        SigaStudyPlanClient(timeout_seconds=timeout, budget_seconds=budget)


def test_budget_stops_before_the_next_request() -> None:
    ticks = itertools.chain([0, 1, 1, 1], itertools.repeat(50))
    client = client_for(FakeOpener(), clock=lambda: next(ticks))
    with pytest.raises(StudyPlanUnavailable) as error:
        client.fetch("t", registros=[REGISTRO])
    assert error.value.reason == "deadline_exceeded"
    assert client.requests == 1


@pytest.mark.parametrize(
    ("response", "error", "reason"),
    [
        (
            FakeResponse(b"{}", url=f"{HOST}/aluno-grad/../idp/login.jsp"),
            StudyPlanUnavailable,
            "reauthentication_required",
        ),
        (
            FakeResponse(b"{}", url="https://evil.example/siga-ws"),
            InvalidStudyPlanPage,
            "unexpected_host",
        ),
        (
            FakeResponse(b"{}", url=f"http://sistemas.ufmg.br{LIST_PATH}"),
            InvalidStudyPlanPage,
            "unexpected_host",
        ),
        (
            FakeResponse(b"not json", url=f"{HOST}{LIST_PATH}"),
            InvalidStudyPlanPage,
            "undecodable_response",
        ),
    ],
)
def test_rejects_unexpected_responses(response: FakeResponse, error: type, reason: str) -> None:
    with pytest.raises(error) as raised:
        client_for(_single(response)).fetch("t", registros=[REGISTRO])
    assert raised.value.reason == reason


def test_rejects_oversized_response(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_RESPONSE_BYTES", 10)
    big = FakeResponse(b"x" * 20, url=f"{HOST}{LIST_PATH}")
    with pytest.raises(InvalidStudyPlanPage) as raised:
        client_for(_single(big)).fetch("t", registros=[REGISTRO])
    assert raised.value.reason == "response_oversized"


@pytest.mark.parametrize(
    ("error", "reason", "status"),
    [
        (HTTPError(f"{HOST}{LIST_PATH}", 503, "down", Message(), None), "http_error", 503),
        (URLError(TimeoutError()), "timeout", None),
        (OSError("reset"), "network", None),
    ],
)
def test_transport_failures_are_unavailable(
    error: Exception, reason: str, status: int | None
) -> None:
    with pytest.raises(StudyPlanUnavailable) as raised:
        client_for(FakeOpener(override=_raise(error))).fetch("t", registros=[REGISTRO])
    assert (raised.value.reason, raised.value.upstream_status) == (reason, status)


# ------------------------------------------------------------------------- parsers


@pytest.mark.parametrize(
    ("payload", "reason"),
    [
        (b'"text"', "unexpected_payload"),
        (b'{"listaObj": {}}', "unexpected_plan_list"),
    ],
)
def test_plan_list_rejects_unexpected_markup(payload: bytes, reason: str) -> None:
    opener = FakeOpener(lists={REGISTRO: payload})
    with pytest.raises(InvalidStudyPlanPage) as raised:
        fetch(opener)
    assert raised.value.reason == reason


def test_plan_list_is_bounded(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_PLANS", 1)
    opener = FakeOpener(lists={REGISTRO: list_payload(plan(plan_id="101"), plan(plan_id="201"))})
    with pytest.raises(InvalidStudyPlanPage, match="invalid"):
        fetch(opener)


def test_plan_list_skips_malformed_entries() -> None:
    opener = FakeOpener(
        lists={
            REGISTRO: list_payload(
                "not a dict",
                plan(plan_id="xyz"),  # non-numeric id, skipped
                {"estado": "Vigente"},  # missing id, skipped
                plan(plan_id="101", estado="Vigente"),
            )
        }
    )
    _, plans = fetch(opener)
    # Only the well-formed Vigente plan survives and is read in full.
    assert len(plans) == 1 and plans[0]["createdAt"] == "25/11/2026 14:23"


def test_detail_rejects_a_non_object_payload() -> None:
    opener = FakeOpener(details={"101": b'"text"'})
    with pytest.raises(InvalidStudyPlanPage) as raised:
        fetch(opener)
    assert raised.value.reason == "unexpected_payload"


@pytest.mark.parametrize("lista", [[], ["not a dict"]])
def test_detail_rejects_a_bad_listaobj_envelope(lista: list[object]) -> None:
    opener = FakeOpener(details={"101": {"versaoRest": "1", "listaObj": lista}})
    with pytest.raises(InvalidStudyPlanPage) as raised:
        fetch(opener)
    assert raised.value.reason == "unexpected_plan_detail"


def test_semesters_are_bounded_and_skip_malformed_entries(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_SEMESTERS", 3)
    opener = FakeOpener(
        details={
            "101": detail_payload(
                detail_plan(
                    inconsistencias=[],
                    semestres=[
                        semester(semestre="20251"),
                        "not a dict",  # skipped
                        semester(semestre="bogus"),  # unnormalizable term, skipped
                        semester(semestre="20252"),  # dropped by the bound
                    ],
                )
            )
        }
    )
    _, plans = fetch(opener)
    assert [s["term"] for s in plans[0]["semesters"]] == ["2025-1"]


def test_semestres_not_a_list_becomes_empty() -> None:
    opener = FakeOpener(
        details={"101": detail_payload(detail_plan(semestres="x", inconsistencias=[]))}
    )
    _, plans = fetch(opener)
    assert plans[0]["semesters"] == []


def test_activities_are_bounded_and_skip_malformed_entries(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_ACTIVITIES", 5)
    opener = FakeOpener(
        details={
            "101": detail_payload(
                detail_plan(
                    inconsistencias=[],
                    semestres=[
                        semester(
                            atividades=[
                                activity(codigo="ELE065", nome="CIRCUITOS"),
                                "not a dict",  # skipped
                                activity(codigo=5),  # non-string code, skipped
                                activity(codigo="dcc 001"),  # invalid code, skipped
                                activity(codigo="DCC205", nome="  "),  # blank title, skipped
                                activity(codigo="MAT001"),  # dropped by the bound
                            ]
                        )
                    ],
                )
            )
        }
    )
    _, plans = fetch(opener)
    assert [a["code"] for a in plans[0]["semesters"][0]["activities"]] == ["ELE065"]


def test_atividades_not_a_list_becomes_empty() -> None:
    opener = FakeOpener(
        details={
            "101": detail_payload(
                detail_plan(inconsistencias=[], semestres=[semester(atividades="x")])
            )
        }
    )
    _, plans = fetch(opener)
    assert plans[0]["semesters"][0]["activities"] == []


def test_warnings_are_bounded_and_skip_malformed_entries(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_WARNINGS", 5)
    opener = FakeOpener(
        details={
            "101": detail_payload(
                detail_plan(
                    inconsistencias=[
                        inconsistencia(),
                        "not a dict",  # skipped
                        inconsistencia(semestre="bogus"),  # bad term, skipped
                        inconsistencia(descricao="  "),  # blank description, skipped
                        inconsistencia(data=5),  # non-string date, skipped
                        inconsistencia(descricao="Choque"),  # dropped by the bound
                    ]
                )
            )
        }
    )
    _, plans = fetch(opener)
    assert plans[0]["warnings"] == [
        {"term": "2026-2", "description": "Pré-requisito", "detectedAt": "01/12/2026 10:00"}
    ]


def test_inconsistencias_not_a_list_becomes_empty() -> None:
    opener = FakeOpener(details={"101": detail_payload(detail_plan(inconsistencias="x"))})
    _, plans = fetch(opener)
    assert plans[0]["warnings"] == []


# --------------------------------------------------------------- pure field helpers


@pytest.mark.parametrize(
    ("value", "expected"),
    [("Vigente", "vigente"), (" simulado ", "simulado"), ("Desativado", None), (5, None)],
)
def test_kind(value: object, expected: str | None) -> None:
    assert sp._kind(value) == expected


@pytest.mark.parametrize(
    ("value", "expected"),
    [(True, None), (101, "101"), (-1, None), (" 77 ", "77"), ("abc", None), ("1" * 13, None)],
)
def test_plan_id(value: object, expected: str | None) -> None:
    assert sp._plan_id(value) == expected


@pytest.mark.parametrize(
    ("value", "expected"),
    [
        ("20262", "2026-2"),
        ("2026-2", "2026-2"),
        ("2026/1", "2026-1"),
        ("2026-3", None),
        ("later", None),
        (True, None),
        (3.5, None),
    ],
)
def test_term(value: object, expected: str | None) -> None:
    assert sp._term(value) == expected


@pytest.mark.parametrize(
    ("value", "expected"),
    [(True, 0), (360, 360), (200_000, 0), ("60", 60), ("200001", 0), ("x", 0), (None, 0)],
)
def test_non_negative_int(value: object, expected: int) -> None:
    assert sp._non_negative_int(value) == expected


@pytest.mark.parametrize(
    ("value", "expected"),
    [
        (True, None),
        (85, "85"),
        (7.5, "7,5"),
        (" 80,50 ", "80,50"),
        ("-", None),
        ("", None),
        ([], None),
    ],
)
def test_decimal(value: object, expected: str | None) -> None:
    assert sp._decimal(value) == expected


@pytest.mark.parametrize(
    ("value", "expected"),
    [("85,0", "85,0"), ("0", None), ("0,0", None), (0, None), (0.0, None), (None, None)],
)
def test_grade_drops_zero_and_blanks(value: object, expected: str | None) -> None:
    assert sp._grade(value) == expected


@pytest.mark.parametrize(
    ("value", "expected"),
    [(5, None), ("  ", None), ("  keep  me ", "keep me")],
)
def test_text(value: object, expected: str | None) -> None:
    assert sp._text(value, 40) == expected


def test_default_opener_keeps_cookies_and_only_follows_siga() -> None:
    jar = sp.ltpa_jar("t")
    opener = sp.default_opener(jar)
    assert isinstance(opener, OpenerDirector)
    handlers = {type(handler) for handler in opener.handlers}  # type: ignore[attr-defined]
    assert {HTTPCookieProcessor, _HTTPSOnlyRedirectHandler} <= handlers


# ---------------------------------------------------------------- capture + store


class Store:
    def __init__(self) -> None:
        self.calls: list[tuple[tuple[str, ...], dict[str, Any]]] = []

    def patch_user_document(self, *segments: str, fields: Any) -> dict[str, Any]:
        self.calls.append((segments, dict(fields)))
        return {}


def test_repository_writes_one_bounded_document() -> None:
    store = Store()
    StudyPlanRepository(store).save({"plans": [], "x": "ç"}, captured_at="2026-12-01T15:00:00Z")
    ((segments, fields),) = store.calls
    assert segments == ("studyPlan", "current")
    assert fields == {
        "schemaVersion": {"integerValue": "1"},
        "capturedAt": {"timestampValue": "2026-12-01T15:00:00Z"},
        "planJson": {"stringValue": '{"plans":[],"x":"ç"}'},
    }


def test_repository_refuses_oversized_snapshot(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "MAX_PLAN_JSON_CHARS", 5)
    store = Store()
    with pytest.raises(InvalidStudyPlanPage, match="invalid"):
        StudyPlanRepository(store).save({"plans": []}, captured_at="x")
    assert store.calls == []


class Client:
    def __init__(self, result: Any) -> None:
        self.result = result
        self.requests = 3
        self.response_bytes = 42
        self.registros: list[str] | None = None

    def fetch(self, token: str, *, registros: Any) -> list[dict[str, object]]:
        assert token == "ltpa"
        self.registros = list(registros)
        if isinstance(self.result, Exception):
            raise self.result
        return self.result


ENROLLMENTS = [
    {
        "code": "DCC001",
        "name": "Algoritmos",
        "workload": 60,
        "term": "2026-2",
        "numero_do_registro": "77",
    },
    {
        "code": "DCC002",
        "name": "Estruturas",
        "workload": 60,
        "term": "2026-2",
        "numero_do_registro": "77",
    },
]


def test_capture_persists_plans_and_enrollment() -> None:
    plans = [{"createdAt": None, "semesters": [{"activities": [{}, {}]}], "warnings": [{}]}]
    store = Store()
    events: list[tuple[str, dict[str, Any]]] = []
    ticks = iter([1.0, 1.5])
    client = Client(plans)
    capture = SigaStudyPlanSync(
        client,
        StudyPlanRepository(store),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        clock=lambda: next(ticks),
    )

    assert capture.capture("ltpa", iter(ENROLLMENTS), captured_at="2026-12-01T15:00:00Z")

    assert client.registros == ["77"]  # deduplicated from the two enrollments
    snapshot = json.loads(store.calls[0][1]["planJson"]["stringValue"])
    assert snapshot == {
        "schemaVersion": 1,
        "source": "siga",
        "capturedAt": "2026-12-01T15:00:00Z",
        "enrollment": {
            "term": "2026-2",
            "courses": [
                {"code": "DCC001", "name": "Algoritmos", "workload": 60},
                {"code": "DCC002", "name": "Estruturas", "workload": 60},
            ],
        },
        "plans": plans,
    }
    ((event, fields),) = events
    assert event == "siga_study_plan_completed"
    assert fields["outcome"] == "succeeded"
    assert fields["duration_ms"] == 500.0
    assert (
        fields["plan_count"],
        fields["semester_count"],
        fields["activity_count"],
        fields["warning_count"],
        fields["request_count"],
        fields["response_bytes"],
    ) == (1, 1, 2, 1, 3, 42)
    assert "ltpa" not in json.dumps(fields)


def test_capture_skips_when_no_registration_is_available() -> None:
    store = Store()
    events: list[tuple[str, dict[str, Any]]] = []
    client = Client([{"kind": "vigente"}])
    capture = SigaStudyPlanSync(
        client,
        StudyPlanRepository(store),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )
    enrollments = [{"code": "X", "name": "Y", "workload": 1, "term": "2026-2"}]

    assert capture.capture("ltpa", enrollments, captured_at="x") is False

    assert store.calls == []
    assert client.registros is None  # the client is never called
    fields = events[0][1]
    assert (fields["outcome"], fields["reason"]) == ("skipped", "no_registro")
    assert fields["request_count"] == 0 and fields["response_bytes"] == 0


def test_capture_skips_and_keeps_the_snapshot_when_there_is_no_vigente_plan() -> None:
    store = Store()
    events: list[tuple[str, dict[str, Any]]] = []
    client = Client([])  # the list had no Vigente plan
    capture = SigaStudyPlanSync(
        client,
        StudyPlanRepository(store),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )

    assert capture.capture("ltpa", ENROLLMENTS, captured_at="x") is False

    assert store.calls == []  # the previous snapshot is left untouched
    assert client.registros == ["77"]  # the client was called, found nothing
    fields = events[0][1]
    assert (fields["outcome"], fields["reason"]) == ("skipped", "no_vigente_plan")
    assert fields["plan_count"] == 0 and fields["request_count"] == 3


@pytest.mark.parametrize(
    ("error", "outcome", "reason", "status"),
    [
        (StudyPlanUnavailable("http_error", upstream_status=500), "failed", "http_error", 500),
        (InvalidStudyPlanPage("response_oversized"), "parse_error", "response_oversized", None),
        (RuntimeError("boom"), "failed", "RuntimeError", None),
    ],
)
def test_capture_never_raises_and_keeps_previous_snapshot(
    error: Exception, outcome: str, reason: str, status: int | None
) -> None:
    store = Store()
    events: list[tuple[str, dict[str, Any]]] = []
    capture = SigaStudyPlanSync(
        Client(error),
        StudyPlanRepository(store),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )
    assert capture.capture("ltpa", ENROLLMENTS, captured_at="x") is False
    assert store.calls == []
    fields = events[0][1]
    assert (fields["outcome"], fields["reason"], fields["status_code"]) == (outcome, reason, status)
    assert fields["plan_count"] == 0
    assert fields["request_count"] == 3


def test_capture_handles_mixed_terms_and_odd_plan_shapes() -> None:
    store = Store()
    mixed = [*ENROLLMENTS, {**ENROLLMENTS[0], "term": "2027-1"}]
    capture = SigaStudyPlanSync(
        Client([{"semesters": None, "warnings": None}]), StudyPlanRepository(store)
    )
    assert capture.capture("ltpa", mixed, captured_at="x")
    snapshot = json.loads(store.calls[0][1]["planJson"]["stringValue"])
    assert snapshot["enrollment"]["term"] is None


def test_every_request_is_logged_with_path_and_timing_but_no_secret_values() -> None:
    events: list[tuple[str, dict[str, Any]]] = []
    client = client_for(
        FakeOpener(), telemetry=lambda event, fields: events.append((event, dict(fields)))
    )
    client.fetch("ltpa-secret", registros=[REGISTRO])
    requests = [fields for event, fields in events if event == "siga_http_request_completed"]
    assert len(requests) == client.requests
    assert {r["path"] for r in requests} == {LIST_PATH, DETAIL_PATH}
    assert {r["outcome"] for r in requests} == {"succeeded"}
    assert all(r["consumer"] == "siga_study_plan" and r["duration_ms"] >= 0 for r in requests)
    # Secret values must never be logged. Inspect only the string-valued fields so
    # the check cannot collide with numeric telemetry (a duration_ms of 0.077 would
    # otherwise make "77" appear to leak).
    logged = repr(
        [
            (event, {key: value for key, value in fields.items() if isinstance(value, str)})
            for event, fields in events
        ]
    )
    assert "ltpa-secret" not in logged and REGISTRO not in logged


def test_a_failed_request_is_logged_with_its_reason() -> None:
    events: list[tuple[str, dict[str, Any]]] = []
    client = client_for(
        FakeOpener(override=_raise(URLError(TimeoutError("timed out")))),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )
    with pytest.raises(StudyPlanUnavailable):
        client.fetch("t", registros=[REGISTRO])
    (logged,) = [f for e, f in events if e == "siga_http_request_completed"]
    assert logged["outcome"] == "failed" and logged["reason"] == "timeout"
    assert logged["method"] == "GET" and logged["response_bytes"] == 0
