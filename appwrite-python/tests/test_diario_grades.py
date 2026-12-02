"""Diário de Classe grade reader: synthetic JSON shaped like the live contract.

The shape (keys, nesting, UTF-8 encoding, two-GET sequence) mirrors what was
proven live; every value (codes, names, grades, registros) is invented.
"""

import json
from collections.abc import Callable
from email.message import Message
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import Request

import pytest

import diario_grades as dg
from diario_grades import (
    HANDSHAKE_PATH,
    NOTA_PATH,
    DiarioGradesClient,
    DiarioUnavailable,
    InvalidDiarioResponse,
    normalize_code,
)

HOST = "https://sistemas.ufmg.br"
REGISTRO = "2021043210"


def assessment(
    *,
    codigo: object = 10,
    order: object = 1,
    name: object = "Prova 1",
    nota: object = 85.0,
    pub: object = "S",
    valor: object = 100.0,
    peso: object = 2.0,
    date: object = "20/11/2026 14:00:00",
    tipo: object = "Prova escrita",
) -> dict[str, object]:
    return {
        "avaliacaoTO": {
            "codigo": codigo,
            "numeroOrdem": order,
            "nome": name,
            "dataHora": date,
            "local": "Sala 2001",
            "valor": valor,
            "peso": peso,
            "descricao": "Conteúdo da unidade",
            "indicadorPublica": pub,
            "tipoAvaliacao": {"codigo": 1, "descricao": tipo},
        },
        "codigoAvaliacao": codigo,
        "alunoSuspensoNoPeriodoAvaliacao": False,
        "registroAluno": "x",
        "nota": nota,
        "atualizacao": "x",
    }


def course(
    *,
    code: object = "ELE065",
    period: object = "20262",
    assessments: object | None = None,
    situation: object = None,
    faltas: object = 4,
    freq: object = 0.25,
    nota_pub: object = "S",
    av_pub: object = "S",
) -> dict[str, object]:
    return {
        "colecaoNotaAvaliacao": [assessment()] if assessments is None else assessments,
        "turmaTO": {
            "nomeAtividade": "Circuitos",
            "codigoAtividade": code,
            "codigoPeriodo": period,
            "indicadorNotaFinalPublica": nota_pub,
            "indicadorAvaliacaoPublica": av_pub,
        },
        "situacaoFinalAtividade": {"codigo": 1, "descricao": "APROVADO"}
        if situation is None
        else situation,
        "numeroTotalFaltas": faltas,
        "nomeAtividade": "Circuitos",
        "percentualFrequencia": freq,
    }


def payload(*courses: object) -> dict[str, object]:
    return {"listaObj": list(courses) or [course()]}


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
    def __init__(
        self,
        *,
        payloads: list[object] | None = None,
        override: Handler | None = None,
    ) -> None:
        self.payloads = payloads if payloads is not None else [payload()]
        self.override = override
        self.paths: list[str] = []
        self.timeouts: list[float] = []
        self._nota_calls = 0

    def open(self, request: Request, *, timeout: float) -> FakeResponse:
        self.timeouts.append(timeout)
        url = urlsplit(request.full_url)
        self.paths.append(url.path)
        if self.override is not None:
            return self.override(request)
        if url.path == HANDSHAKE_PATH:
            return FakeResponse(b'{"ok":1}', url=request.full_url)
        value = self.payloads[min(self._nota_calls, len(self.payloads) - 1)]
        self._nota_calls += 1
        body = (
            value
            if isinstance(value, bytes)
            else json.dumps(value, ensure_ascii=False).encode("utf-8")
        )
        return FakeResponse(body, url=request.full_url)


def client_for(opener: Any, **options: Any) -> DiarioGradesClient:
    def factory(jar: Any) -> Any:
        return opener

    return DiarioGradesClient(opener_factory=factory, **options)


def fetch(opener: FakeOpener, *, registros: list[str] | None = None, **options: Any):
    client = client_for(opener, **options)
    courses = client.fetch("token", registros=registros or [REGISTRO])
    return client, courses


def ticks(values: list[float]) -> Callable[[], float]:
    iterator = iter(values)
    return lambda: next(iterator)


# --------------------------------------------------------------------------- happy


def test_accented_assessment_names_decode_as_utf8() -> None:
    # The Diario JAX-RS API serves UTF-8; "Avaliação" must not become
    # mojibake (UTF-8 bytes wrongly read as latin-1).
    opener = FakeOpener(payloads=[payload(course(assessments=[assessment(name="Avaliação")]))])
    courses = client_for(opener).fetch("t", registros=["2025019259"])
    assert courses[0]["assessments"][0]["name"] == "Avaliação"


def test_falls_back_to_latin1_when_not_utf8() -> None:
    # A latin-1-encoded accented name is invalid UTF-8, so decoding falls back.
    raw = json.dumps(
        payload(course(assessments=[assessment(name="Prova é")])), ensure_ascii=False
    ).encode("iso-8859-1")
    opener = FakeOpener(payloads=[raw])
    courses = client_for(opener).fetch("t", registros=["2025019259"])
    assert courses[0]["assessments"][0]["name"] == "Prova é"


def test_reads_the_handshake_then_the_assessments() -> None:
    opener = FakeOpener()
    client, courses = fetch(opener)

    assert opener.paths == [HANDSHAKE_PATH, NOTA_PATH.format(registro=REGISTRO)]
    assert client.requests == 2
    assert client.response_bytes > 0
    assert courses == [
        {
            "code": "ELE065",
            "term": "2026-2",
            "assessments": [
                {
                    "order": 1,
                    "name": "Prova 1",
                    "date_iso": "2026-11-20T14:00:00",
                    "max_value": 100.0,
                    "weight": 2.0,
                    "type": "Prova escrita",
                    "grade": 85.0,
                    "public": True,
                }
            ],
            "final_situation": {"code": "1", "description": "APROVADO"},
            "total_faltas": 4,
            "absence_fraction": 0.25,
            "grade_public": True,
            "assessment_public": True,
        }
    ]


def test_strips_a_curriculum_prefix_and_keeps_an_ungraded_assessment() -> None:
    _, courses = fetch(
        FakeOpener(
            payloads=[
                payload(
                    course(
                        code="DIG-ELE065",
                        assessments=[assessment(nota=None, pub="N")],
                        nota_pub="N",
                        av_pub="N",
                    )
                )
            ]
        )
    )

    assert courses[0]["code"] == "ELE065"
    assert courses[0]["assessments"][0]["grade"] is None
    assert courses[0]["assessments"][0]["public"] is False
    assert courses[0]["grade_public"] is False
    assert courses[0]["assessment_public"] is False


def test_validates_and_deduplicates_the_registrations() -> None:
    opener = FakeOpener()
    _, courses = fetch(opener, registros=[REGISTRO, REGISTRO, "bad!", ""])

    # Handshake once, then one notaFrequencia for the single valid registration.
    assert opener.paths.count(HANDSHAKE_PATH) == 1
    assert opener.paths.count(NOTA_PATH.format(registro=REGISTRO)) == 1
    assert len(courses) == 1


def test_merges_courses_across_registrations_keeping_the_first() -> None:
    opener = FakeOpener(
        payloads=[
            payload(course(code="ELE065", faltas=1)),
            payload(course(code="ELE065", faltas=9), course(code="MAT001")),
        ]
    )
    _, courses = fetch(opener, registros=[REGISTRO, "2021043211"])

    by_code = {c["code"]: c for c in courses}
    assert set(by_code) == {"ELE065", "MAT001"}
    assert by_code["ELE065"]["total_faltas"] == 1  # first registration wins


def test_no_valid_registration_is_unavailable_without_any_request() -> None:
    opener = FakeOpener()
    with pytest.raises(DiarioUnavailable) as error:
        fetch(opener, registros=["", "nope"])
    assert error.value.reason == "no_registro"
    assert opener.paths == []


# ----------------------------------------------------------------- response bounds


def test_rejects_a_non_object_or_missing_list_so_the_snapshot_is_kept() -> None:
    for body in ([1, 2, 3], {"listaObj": "x"}, {"listaObj": [{}] * 61}):
        with pytest.raises(InvalidDiarioResponse) as error:
            fetch(FakeOpener(payloads=[body]))
        assert error.value.reason in {"unexpected_payload", "unexpected_course_list"}


def test_skips_malformed_courses_but_keeps_the_valid_ones() -> None:
    _, courses = fetch(
        FakeOpener(
            payloads=[
                payload(
                    "not-a-dict",
                    {"turmaTO": "x"},
                    course(code="!!"),  # invalid code -> skipped
                    course(period="19991"),  # invalid term string -> skipped
                    course(period=None),  # non-string term -> skipped
                    course(assessments=[assessment()] * 41),  # too many -> skipped
                    course(code="ELE065"),  # valid
                )
            ]
        )
    )

    assert [c["code"] for c in courses] == ["ELE065"]


def test_assessment_edge_cases_are_parsed_or_skipped() -> None:
    assessments = [
        "not-a-dict",  # skipped
        {"avaliacaoTO": "x", "codigoAvaliacao": 1},  # avaliacaoTO not a dict -> skipped
        assessment(codigo=True),  # bool codigo -> skipped
        {"avaliacaoTO": {"nome": "x"}},  # no codigoAvaliacao -> skipped
        assessment(codigo=2, name=""),  # empty name -> skipped
        assessment(codigo=3, order="2", valor="x", peso=None, date=12345, tipo=None),  # kept 0
        assessment(codigo=3, name="Duplicate"),  # duplicate codigo -> skipped
        assessment(codigo=4, nota=True),  # bool grade -> None (kept 1)
        assessment(codigo=5, nota=99999),  # out of range -> None (kept 2)
        assessment(codigo=6, pub=True, date="2026-11-20"),  # ISO date, bool public (kept 3)
        assessment(codigo=7, date="31/31/2026"),  # unparseable date -> None (kept 4)
        assessment(codigo=8, date="x" * 41),  # oversized date -> None (kept 5)
    ]
    _, courses = fetch(FakeOpener(payloads=[payload(course(assessments=assessments))]))
    parsed = courses[0]["assessments"]

    assert len(parsed) == 6
    assert parsed[0]["order"] is None
    assert parsed[0]["max_value"] is None
    assert parsed[0]["weight"] is None
    assert parsed[0]["type"] is None
    assert parsed[0]["date_iso"] is None  # dataHora was not a string
    assert parsed[0]["grade"] == 85.0 and parsed[0]["public"] is True
    assert parsed[1]["grade"] is None  # bool grade
    assert parsed[2]["grade"] is None  # out of range
    assert parsed[3]["date_iso"] == "2026-11-20T00:00:00" and parsed[3]["public"] is True
    assert parsed[4]["date_iso"] is None  # unparseable
    assert parsed[5]["date_iso"] is None  # oversized


def test_course_level_values_are_bounded() -> None:
    _, courses = fetch(
        FakeOpener(
            payloads=[
                payload(
                    course(
                        situation={"codigo": True, "descricao": ""},  # -> None
                        faltas=-1,
                        freq=1.5,  # an absence fraction must be 0..1
                    )
                )
            ]
        )
    )

    assert courses[0]["final_situation"] is None
    assert courses[0]["total_faltas"] is None
    assert courses[0]["absence_fraction"] is None


def test_situation_keeps_a_numeric_code_when_description_is_missing() -> None:
    _, courses = fetch(
        FakeOpener(payloads=[payload(course(situation={"codigo": 7, "descricao": None}))])
    )
    assert courses[0]["final_situation"] == {"code": "7", "description": None}


def test_situation_and_assessments_default_when_fields_are_absent() -> None:
    bare = {
        "turmaTO": {"codigoAtividade": "ELE065", "codigoPeriodo": "20262"},
        "colecaoNotaAvaliacao": "not-a-list",
    }
    _, courses = fetch(FakeOpener(payloads=[payload(bare)]))
    assert courses[0]["assessments"] == []
    assert courses[0]["final_situation"] is None
    assert courses[0]["grade_public"] is False


# ----------------------------------------------------------------------- transport


def test_http_error_is_unavailable_with_the_upstream_status() -> None:
    def override(_request: Request) -> FakeResponse:
        raise HTTPError(f"{HOST}{HANDSHAKE_PATH}", 503, "down", Message(), None)

    with pytest.raises(DiarioUnavailable) as error:
        fetch(FakeOpener(override=override))
    assert error.value.reason == "http_error"
    assert error.value.upstream_status == 503


def test_transport_failures_map_to_bounded_reasons() -> None:
    import socket
    import ssl

    for cause, reason in (
        (TimeoutError(), "timeout"),
        (ssl.SSLError(), "tls"),
        (socket.gaierror(), "network"),
    ):

        def override(_request: Request, _cause: BaseException = cause) -> FakeResponse:
            raise URLError(_cause)

        with pytest.raises(DiarioUnavailable) as error:
            fetch(FakeOpener(override=override))
        assert error.value.reason == reason


def test_an_unexpected_host_or_login_redirect_is_rejected() -> None:
    def to_idp(_request: Request) -> FakeResponse:
        return FakeResponse(b"{}", url=f"{HOST}/idp/login")

    with pytest.raises(DiarioUnavailable) as reauth:
        fetch(FakeOpener(override=to_idp))
    assert reauth.value.reason == "reauthentication_required"

    def elsewhere(_request: Request) -> FakeResponse:
        return FakeResponse(b"{}", url="https://evil.example.com/x")

    with pytest.raises(InvalidDiarioResponse) as host:
        fetch(FakeOpener(override=elsewhere))
    assert host.value.reason == "unexpected_host"


def test_oversized_and_undecodable_bodies_are_parse_errors() -> None:
    def huge(_request: Request) -> FakeResponse:
        return FakeResponse(b"x" * 2_000_002, url=f"{HOST}{HANDSHAKE_PATH}")

    with pytest.raises(InvalidDiarioResponse) as oversized:
        fetch(FakeOpener(override=huge))
    assert oversized.value.reason == "response_oversized"

    with pytest.raises(InvalidDiarioResponse) as broken:
        fetch(FakeOpener(payloads=[b"not json"]))
    assert broken.value.reason == "undecodable_response"


def test_the_request_budget_stops_the_sequence() -> None:
    opener = FakeOpener()
    with pytest.raises(DiarioUnavailable) as error:
        fetch(opener, budget_seconds=5, clock=ticks([0.0, 5.0]))
    assert error.value.reason == "deadline_exceeded"


def test_rejects_limits_outside_the_safe_range() -> None:
    for options in (
        {"timeout_seconds": 0},
        {"timeout_seconds": 21},
        {"budget_seconds": 4},
        {"budget_seconds": 91},
    ):
        with pytest.raises(ValueError):
            DiarioGradesClient(**options)


def test_telemetry_logs_the_registro_free_path_only() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    fetch(FakeOpener(), telemetry=lambda event, fields: events.append((event, dict(fields))))

    paths = [fields["path"] for name, fields in events if name == "diario_http_request_completed"]
    assert HANDSHAKE_PATH in paths
    assert NOTA_PATH in paths  # the literal template, not the registration number
    assert all(REGISTRO not in str(fields) for _, fields in events)


def test_normalize_code_rejects_non_strings_and_bad_codes() -> None:
    assert normalize_code(123) is None
    assert normalize_code("  pgg-eng219 ") == "ENG219"
    assert normalize_code("!!") is None


def test_default_factory_builds_an_https_opener() -> None:
    # The module exposes a real opener factory used in production wiring.
    client = DiarioGradesClient()
    assert client.requests == 0
    assert dg.default_opener is not None
