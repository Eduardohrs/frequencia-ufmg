"""SIGA study plan reader: synthetic pages shaped like the live structure (55.5).

The markup mirrors only the element ids, classes, scripts and parameters proven
live; every value (codes, titles, grades, dates) is invented.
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
    parse_inconsistencies,
    parse_plan_detail,
    parse_plan_list,
    parse_semester_activities,
)
from ufmg_course_import import _HTTPSOnlyRedirectHandler

HOST = "https://sistemas.ufmg.br"


# --------------------------------------------------------------------------- pages


def plan_button(name: str, plan_id: str, label: str, created: str | None = "25/11/26 14:23") -> str:
    prefix = name.removesuffix("visualizarPlanoEstudos_")
    onclick = (
        "A4J.AJAX.Submit('_viewRoot','formCadastro',event,{'similarityGroupingId':'"
        + name
        + "','parameters':{'"
        + name
        + "':'"
        + name
        + "','ajaxSingle':'"
        + name
        + "','id':"
        + plan_id
        + "} } );return false;"
    )
    date = (
        f'<span id="{prefix}valorDataCriacao_visualizacao" style="display: block;">{created}</span>'
        if created is not None
        else ""
    )
    return (
        f'<input type="image" name="{name}" id="{name}" title="Visualizar plano de estudos" '
        f'onclick="{onclick}" />'
        f'<span>{label}</span><span class="texto-quant-itens">N-1</span>{date}'
    )


def list_page(
    *,
    current: str | None = "101",
    simulated: tuple[str, ...] = ("201",),
    disabled: tuple[str, ...] = ("301",),
    view_state: str = "j_id1",
    extra: str = "",
) -> str:
    buttons = ""
    if current is not None:
        buttons += plan_button("formCadastro:visualizarPlanoEstudos_", current, "Vigente")
    for index, plan_id in enumerate(simulated):
        buttons += plan_button(
            f"formCadastro:j_id98:{index}:visualizarPlanoEstudos_", plan_id, "Simulado"
        )
        buttons += (
            f'<input type="image" name="formCadastro:j_id98:{index}:remPeSimulado" '
            "onclick=\"if (!confirmarExclusao('x')) return false;\" />"
        )
    hidden = "".join(
        plan_button(f"formCadastro:j_id118:{i}:visualizarPlanoEstudos_", p, "Desativado")
        for i, p in enumerate(disabled)
    )
    return (
        '<html><body><form id="idFormMenu"><input type="hidden" name="javax.faces.ViewState" '
        'value="menu" /></form>'
        '<form id="formCadastro" action="/x"><input type="hidden" name="formCadastro" '
        'value="formCadastro" />'
        f"{buttons}"
        '<div id="formCadastro:divAbertoAjudaPlanosDesativados" style="display:none;">'
        f"{hidden}</div>{extra}"
        f'<input type="hidden" name="javax.faces.ViewState" id="javax.faces.ViewState" '
        f'value="{view_state}" /></form></body></html>'
    )


def activity_row(
    semester: int,
    row: int,
    *,
    code: str = "DCC001",
    title: str = "ALGORITMOS I",
    period: str = "1",
    prerequisites: tuple[str, ...] = ("DCC000 - INTRODUCAO",),
    workload: str = "60",
    grade: str = "-",
    attendance: str = "-",
    status: str = "Não cursada",
    drop: str = "",
) -> str:
    base = f"formCadastro:semes:{semester}:tabRes:{row}"
    spans = "".join(
        f'<span id="{base}:txtAtvAcadPreReq:{i}:valortxtAtvAcadPreReq" style="display:block;">'
        f"{value}</span>"
        for i, value in enumerate(prerequisites)
    )
    cells = {
        "colRadio": "",
        "ident": code,
        "ativAcad": title,
        "assunto": f'-<span id="{base}:j_id9" style="display: none;"></span>',
        "perCurRef": period,
        "atvAcadPreReq": spans or "-",
        "preReqAdic": "-",
        "grupoAtv": "Obrigatórias / Núcleo Específico",
        "cargHorMinEMax": workload,
        "nota": grade,
        "sitFreq": attendance,
        "sitAtv": status,
        "obs": "-",
        "cmdExcl": "",
    }
    return (
        '<tr class="dr-table-row">'
        + "".join(
            f'<td id="{base}:{column}" class="dr-table-cell">{value}</td>'
            for column, value in cells.items()
            if column != drop
        )
        + "</tr>"
    )


def semester_table(semester: int, rows: list[str], *, paginated: bool = False) -> str:
    table = f"formCadastro:semes:{semester}:tabRes"
    headers = "".join(
        f'<th id="{table}:{column}" class="dr-table-headercell">X</th>'
        for column in ("titColIdent", "titColAtiv", "titNota", "titColSitFreq", "titColSit")
    )
    scroller = (
        f'<div id="{table}:scrollerDaTabela" class="dr-dscr"><table><tr>'
        + ('<td class="dr-dscr-button rich-datascr-button">2</td>' if paginated else "")
        + "</tr></table></div>"
    )
    return (
        f'<span id="formCadastro:semes:{semester}:pQuantTab"><table id="{table}" class="dr-table">'
        f'<thead><tr class="dr-table-header">{headers}</tr></thead>'
        f'<tfoot><tr class="dr-table-footer"><td>{scroller}</td></tr></tfoot>'
        f"<tbody>{''.join(rows)}</tbody></table></span>"
    )


def panel(
    index: int,
    *,
    expanded: bool,
    header: str = "2026/2 - Carga hor&aacute;ria total (m&iacute;n., m&aacute;x.): 360 - "
    "Nota semestral global: -&#160;",
    body: str = "",
    parameters: str | None = None,
) -> str:
    name = f"formCadastro:semes:{index}:painSemes"
    params = parameters or (
        f"'ajaxSingle':'{name}','formCadastro:semes:{index}:j_id52{index}':"
        f"'formCadastro:semes:{index}:j_id52{index}'"
    )
    script = (
        f'<script type="text/javascript">//<![CDATA[\nSimpleTogglePanelManager.add(new '
        f'SimpleTogglePanel("{name}", \n\t\t"{str(expanded).lower()}",{{onexpand: '
        "function(event){A4J.AJAX.Submit('_viewRoot','formCadastro',event,{'similarityGroupingId':"
        f"'x','actionUrl':'/aluno\\x2Dgrad/x.seam','parameters':{{{params}}} }} )}},"
        "oncollapse: function(event){A4J.AJAX.Submit('_viewRoot','formCadastro',event,{"
        f"'parameters':{{'ajaxSingle':'{name}',"
        f"'formCadastro:semes:{index}:j_id99':'x'}} }} )}}}}));"
        "\n//]]></script>"
    )
    return (
        f'<div id="{name}" class="dr-stglpnl">{script}'
        f'<div id="{name}_header" class="dr-stglpnl-h"><div class="dr-stglpanel-marker">'
        f'<div id="formCadastro:semes:{index}:painSemes_switch_on"><img src="a.gif" /></div>'
        f"</div>{header}</div>"
        f'<div style="display: none;"></div><input type="hidden" id="{name}_input" />'
        f'<div id="{name}_body" class="dr-stglpnl-b"><span></span>{body}</div></div>'
        f'<input type="hidden" name="{name}" value="{str(expanded).lower()}" />'
    )


def semester_header(term: str, workload: str = "360", grade: str = "-") -> str:
    return (
        f"{term} - Carga hor&aacute;ria total (m&iacute;n., m&aacute;x.): {workload} - "
        f"Nota semestral global: {grade}&#160;"
    )


def detail_page(
    *,
    state: str = "VIGENTE",
    panels: str | None = None,
    label: str = "Inconsist&ecirc;ncias (1)",
    view_state: str = "j_id2",
    hidden: str = "",
) -> str:
    if panels is None:
        panels = panel(0, expanded=False, header=semester_header("2025/1", grade="80,50")) + panel(
            1,
            expanded=True,
            header=semester_header("2026/2", workload="360, 420"),
            body=semester_table(1, [activity_row(1, 0), activity_row(1, 1, code="DCC002")]),
        )
    return (
        '<html><body><form id="formCadastro" action="/aluno-grad/x.seam">'
        '<input type="hidden" name="formCadastro" value="formCadastro" />'
        '<table id="formCadastro:mensagemAlertaInconsistencias" class="msgAlerta"><tr><td>'
        "Este plano apresenta inconsistências</td></tr></table>"
        '<span id="formCadastro:painelEstadoPlano"><label>Estado do plano:</label>'
        f'<span id="formCadastro:planoDeEstudos_estado_visualizacao" style="display: block;">'
        f"{state}</span></span>"
        '<table><tr><td id="formCadastro:abaSem_lbl">Semestres letivos</td>'
        f'<td id="formCadastro:abaInc_lbl" class="dr-tbpnl-tb">{label}</td></tr></table>'
        '<input type="hidden" name="formCadastro:atividadePlanoSelecionada" value="" />'
        f'<span id="formCadastro:painelTodosSemestresLetivos">{panels}</span>{hidden}'
        '<input type="button" name="formCadastro:verificarConsistencia" value="Verificar" />'
        '<a id="formCadastro:tornarPlanoVigente" onclick="return false;">Tornar plano vigente</a>'
        f'<input type="hidden" name="javax.faces.ViewState" id="javax.faces.ViewState" '
        f'value="{view_state}" /></form></body></html>'
    )


def semester_partial(index: int, rows: list[str], *, view_state: str | None = "j_id3") -> str:
    state = (
        f'<span id="ajax-view-state"><input type="hidden" name="javax.faces.ViewState" '
        f'id="javax.faces.ViewState" value="{view_state}" /></span>'
        if view_state is not None
        else ""
    )
    return (
        '<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><head>'
        '<meta name="Ajax-Update-Ids" content="x" /></head><body>'
        + panel(index, expanded=True, body=semester_table(index, rows))
        + state
        + "</body></html>"
    )


def warning_row(
    row: int, *, term: str = "2026/2", text: str = "Pré-requisito", when: str = "01/12/2026 10:00"
) -> str:
    base = f"formCadastro:tabRes:{row}"
    return (
        '<tr class="dr-table-row">'
        f'<td id="{base}:colunaSemestreLetivo">'
        f'<span id="{base}:campoSemestreLetivo">{term}</span></td>'
        f'<td id="{base}:colunaDescricao"><span id="{base}:campoDescricao">{text}</span></td>'
        f'<td id="{base}:colunaDataDeteccao"><span id="{base}:campoDataDeteccao_visualizacao">'
        f"{when}</span></td></tr>"
    )


def warnings_partial(rows: list[str], *, paginated: bool = False) -> str:
    scroller = (
        '<div id="formCadastro:tabRes:scrollerDaTabela"><table><tr>'
        + ('<td class="dr-dscr-button">2</td>' if paginated else "")
        + "</tr></table></div>"
    )
    return (
        '<?xml version="1.0"?><html><body><span id="formCadastro:pQuantTab">'
        f'<table id="formCadastro:tabRes" class="dr-table"><tfoot><tr><td>{scroller}</td></tr>'
        f"</tfoot><tbody>{''.join(rows)}</tbody></table></span>"
        '<input type="hidden" value="j_id4" name="javax.faces.ViewState" /></body></html>'
    )


# ----------------------------------------------------------------------- transport


class FakeResponse:
    def __init__(
        self,
        body: str,
        *,
        url: str,
        charset: str | None = "ISO-8859-1",
        encoding: str | None = None,
        **headers: str,
    ) -> None:
        self._raw = body.encode(encoding or charset or "iso-8859-1")
        self._url = url
        self.headers = Message()
        if charset is not None:
            self.headers["Content-Type"] = f"text/html; charset={charset}"
        for key, value in headers.items():
            self.headers[key.replace("_", "-")] = value

    def __enter__(self) -> "FakeResponse":
        return self

    def __exit__(self, *_: object) -> None:
        return None

    def read(self, limit: int) -> bytes:
        return self._raw[:limit]

    def geturl(self) -> str:
        return self._url


Handler = Callable[[Request, dict[str, str]], FakeResponse]


class FakeOpener:
    """Routes the proven sequence; records every form so tests can audit it."""

    def __init__(
        self,
        *,
        lists: list[str] | None = None,
        details: dict[str, str] | None = None,
        partials: dict[str, str] | None = None,
        warnings: str = "",
        override: Handler | None = None,
    ) -> None:
        self.lists = lists or [list_page()]
        self.details = details or {"101": detail_page(), "201": detail_page(state="SIMULADO")}
        self.partials = partials or {"0": semester_partial(0, [activity_row(0, 0, grade="85,0")])}
        self.warnings = warnings or warnings_partial([warning_row(0)])
        self.override = override
        self.forms: list[dict[str, str]] = []
        self.paths: list[str] = []
        self.timeouts: list[float] = []
        self._cid_plan: dict[str, str] = {}
        self._list_calls = 0

    def open(self, request: Request, *, timeout: float) -> FakeResponse:
        self.timeouts.append(timeout)
        url = urlsplit(request.full_url)
        fields = dict(parse_qsl(request.data.decode())) if request.data else {}
        self.paths.append(f"{request.get_method()} {url.path}")
        if request.data:
            self.forms.append(fields)
        if self.override is not None:
            return self.override(request, fields)
        if request.get_method() == "GET" and url.path == LIST_PATH:
            page = self.lists[min(self._list_calls, len(self.lists) - 1)]
            self._list_calls += 1
            return FakeResponse(page, url=request.full_url)
        if request.get_method() == "POST" and url.path == LIST_PATH:
            cid = str(len(self._cid_plan) + 7)
            self._cid_plan[cid] = fields["id"]
            return FakeResponse(
                "<?xml version='1.0'?><html/>",
                url=request.full_url,
                charset="UTF-8",
                Ajax_Response="redirect",
                Location=f"{DETAIL_PATH}?cid={cid}",
            )
        if request.get_method() == "GET" and url.path == DETAIL_PATH:
            plan = self._cid_plan[url.query.removeprefix("cid=")]
            return FakeResponse(self.details[plan], url=request.full_url)
        if "formCadastro:abaInc" in fields:
            body = self.warnings
        else:
            body = self.partials[fields["ajaxSingle"].split(":")[2]]
        return FakeResponse(body, url=request.full_url, charset="UTF-8", Ajax_Response="true")


def client_for(opener: Any, **options: Any) -> SigaStudyPlanClient:
    jars: list[Any] = []

    def factory(jar: Any) -> Any:
        jars.append(jar)
        return opener

    # One plan at a time keeps the shared fake's request order deterministic;
    # the parallel path has its own test with one opener per session.
    options.setdefault("parallel_plans", 1)
    client = SigaStudyPlanClient(opener_factory=factory, **options)
    client.jars = jars  # type: ignore[attr-defined]
    return client


FORBIDDEN = (
    "remPeSimulado",
    "tornarPlanoVigente",
    "criarCopiaSimular",
    "botaoAlterar",
    "botaoSolicitarAprovacao",
    "mudarPercurso",
    "verificarConsistencia",
    "cmdAdSem",
)


# ------------------------------------------------------------------------- client


def test_reads_current_and_simulated_plans_without_sending_any_command() -> None:
    opener = FakeOpener()
    client = client_for(opener)

    plans = client.fetch("ltpa-secret")

    assert [plan["kind"] for plan in plans] == ["vigente", "simulado"]
    current = plans[0]
    assert current["createdAt"] == "25/11/26 14:23"
    assert current["warnings"] == [
        {"term": "2026-2", "description": "Pré-requisito", "detectedAt": "01/12/2026 10:00"}
    ]
    past, now = current["semesters"]
    assert past["term"] == "2025-1"
    assert past["globalGrade"] == "80,50"
    assert past["workload"] == {"min": 360, "max": None}
    assert past["activities"][0]["grade"] == "85,0"
    assert now["workload"] == {"min": 360, "max": 420}
    assert now["activities"][0] == {
        "code": "DCC001",
        "title": "ALGORITMOS I",
        "subject": None,
        "referencePeriod": 1,
        "prerequisites": ["DCC000 - INTRODUCAO"],
        "additionalPrerequisite": None,
        "group": "Obrigatórias / Núcleo Específico",
        "workload": {"min": 60, "max": None},
        "grade": None,
        "attendance": None,
        "status": "Não cursada",
        "notes": None,
    }
    # Disabled plans are never opened; only navigation forms are sent.
    assert all(form.get("id") != "301" for form in opener.forms)
    assert not any(key.endswith(f) for form in opener.forms for key in form for f in FORBIDDEN)
    assert opener.forms[0]["ajaxSingle"] == "formCadastro:visualizarPlanoEstudos_"
    assert opener.forms[0]["javax.faces.ViewState"] == "j_id1"
    # The ViewState returned by the first partial is reused by the next one.
    assert opener.forms[2]["javax.faces.ViewState"] == "j_id3"
    assert client.requests == 10 and client.response_bytes > 0
    assert set(opener.timeouts) == {20}
    # Each plan has its own SIGA session, built from the same LTPA only.
    assert len(client.jars) == 2  # type: ignore[attr-defined]
    for jar in client.jars:  # type: ignore[attr-defined]
        assert [(c.name, c.value, c.domain, c.secure) for c in jar] == [
            ("LtpaToken2", "ltpa-secret", ".ufmg.br", True)
        ]


def test_loads_plans_in_parallel_sessions_with_identical_results() -> None:
    listing = list_page(current="101", simulated=("201", "202"), disabled=())
    details = {
        "101": detail_page(),
        "201": detail_page(state="SIMULADO"),
        "202": detail_page(state="SIMULADO"),
    }
    sequential = client_for(FakeOpener(lists=[listing], details=details))
    expected = sequential.fetch("ltpa-secret")
    openers: list[FakeOpener] = []

    def factory(jar: Any) -> Any:
        openers.append(FakeOpener(lists=[listing], details=details))
        return openers[-1]

    parallel = SigaStudyPlanClient(opener_factory=factory)
    plans = parallel.fetch("ltpa-secret")

    assert plans == expected
    assert [plan["kind"] for plan in plans] == ["vigente", "simulado", "simulado"]
    # Three sessions: each opens the list, then only its own plan.
    assert len(openers) == 3
    assert [[form["id"] for form in o.forms if "id" in form] for o in openers] == [
        ["101"],
        ["201"],
        ["202"],
    ]
    # Same requests as one plan at a time: every later plan reopens the list.
    assert parallel.requests == sequential.requests
    assert parallel.response_bytes > 0


def test_a_failed_parallel_plan_fails_the_read_and_counts_every_request() -> None:
    listing = list_page(current="101", simulated=("201",), disabled=())
    openers: list[FakeOpener] = []

    def factory(jar: Any) -> Any:
        lists = [listing] if not openers else ["<html>login</html>"]
        openers.append(FakeOpener(lists=lists))
        return openers[-1]

    client = SigaStudyPlanClient(opener_factory=factory)
    with pytest.raises(InvalidStudyPlanPage):
        client.fetch("t")
    assert client.requests == sum(len(o.paths) for o in openers)


def test_a_redirected_second_session_list_is_rejected() -> None:
    listing = list_page(current="101", simulated=("201",), disabled=())
    calls: list[int] = []

    def factory(jar: Any) -> Any:
        calls.append(1)
        if len(calls) == 1:
            return FakeOpener(lists=[listing])

        def moved(request: Request, fields: dict[str, str]) -> FakeResponse:
            return FakeResponse("<html/>", url=HOST + "/aluno-grad/outra.seam")

        return FakeOpener(override=moved)

    with pytest.raises(InvalidStudyPlanPage) as raised:
        SigaStudyPlanClient(opener_factory=factory, parallel_plans=1).fetch("t")
    assert raised.value.reason == "unexpected_list_redirect"


def test_no_selectable_plan_makes_no_further_requests() -> None:
    opener = FakeOpener(lists=[list_page(current=None, simulated=(), disabled=())])
    client = client_for(opener)
    assert client.fetch("t") == []
    assert client.requests == 1


def test_reads_at_most_three_simulated_plans_and_no_current_plan() -> None:
    listing = list_page(current=None, simulated=("201", "202", "203", "204"), disabled=())
    opener = FakeOpener(
        lists=[listing],
        details={
            plan: detail_page(state="SIMULADO", label="Inconsist&ecirc;ncias (0)")
            for plan in ("201", "202", "203")
        },
    )

    plans = client_for(opener).fetch("t")

    assert [plan["kind"] for plan in plans] == ["simulado"] * 3
    assert all(plan["warnings"] == [] for plan in plans)
    assert not any("formCadastro:abaInc" in form for form in opener.forms)


def test_tab_without_count_reads_whatever_siga_lists() -> None:
    opener = FakeOpener(
        lists=[list_page(simulated=())],
        details={"101": detail_page(label="Inconsist&ecirc;ncias")},
        warnings=warnings_partial([warning_row(0), warning_row(1, when="1/2/26")]),
    )

    (plan,) = client_for(opener).fetch("t")

    assert len(plan["warnings"]) == 2


def test_no_plans_means_one_request() -> None:
    opener = FakeOpener(lists=[list_page(current=None, simulated=(), disabled=())])
    client = client_for(opener)
    assert client.fetch("t") == []
    assert client.requests == 1


@pytest.mark.parametrize(("timeout", "budget"), [(0.5, 40), (21, 40), (12, 4), (12, 91)])
def test_rejects_unbounded_limits(timeout: float, budget: float) -> None:
    with pytest.raises(ValueError, match="limits"):
        SigaStudyPlanClient(timeout_seconds=timeout, budget_seconds=budget)


def test_budget_stops_before_the_next_request() -> None:
    # deadline, then the first request (check, start, end); the next check is late.
    ticks = itertools.chain([0, 1, 1, 1], itertools.repeat(50))
    opener = FakeOpener(lists=[list_page(simulated=())])
    client = client_for(opener, clock=lambda: next(ticks))
    with pytest.raises(StudyPlanUnavailable) as error:
        client.fetch("t")
    assert error.value.reason == "deadline_exceeded"
    assert client.requests == 1


def _single(response: FakeResponse) -> FakeOpener:
    return FakeOpener(override=lambda request, fields: response)


@pytest.mark.parametrize(
    ("response", "error", "reason"),
    [
        (
            FakeResponse("x", url=f"{HOST}/aluno-grad/../idp/login.jsp"),
            StudyPlanUnavailable,
            "reauthentication_required",
        ),
        (
            FakeResponse("x", url="https://evil.example/aluno-grad"),
            InvalidStudyPlanPage,
            "unexpected_host",
        ),
        (
            FakeResponse("x", url=f"http://sistemas.ufmg.br{LIST_PATH}"),
            InvalidStudyPlanPage,
            "unexpected_host",
        ),
        (
            FakeResponse("x", url=f"{HOST}/aluno-grad/home.seam"),
            InvalidStudyPlanPage,
            "unexpected_list_redirect",
        ),
        (
            FakeResponse("x", url=f"{HOST}{LIST_PATH}", charset="bogus", encoding="utf-8"),
            InvalidStudyPlanPage,
            "undecodable_response",
        ),
        (
            FakeResponse("é", url=f"{HOST}{LIST_PATH}", charset="utf-8", encoding="latin-1"),
            InvalidStudyPlanPage,
            "undecodable_response",
        ),
    ],
)
def test_rejects_unexpected_responses(response: FakeResponse, error: type, reason: str) -> None:
    with pytest.raises(error) as raised:
        client_for(_single(response)).fetch("t")
    assert raised.value.reason == reason


def test_rejects_oversized_response(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_RESPONSE_BYTES", 10)
    with pytest.raises(InvalidStudyPlanPage) as raised:
        client_for(_single(FakeResponse("x" * 20, url=f"{HOST}{LIST_PATH}"))).fetch("t")
    assert raised.value.reason == "response_oversized"


def test_decodes_with_iso_8859_1_when_no_charset() -> None:
    page = list_page(current=None, simulated=(), disabled=())
    client = client_for(_single(FakeResponse(page, url=f"{HOST}{LIST_PATH}", charset=None)))
    assert client.fetch("t") == []


def _raise(error: Exception) -> Handler:
    def handler(request: Request, fields: dict[str, str]) -> FakeResponse:
        raise error

    return handler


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
        client_for(FakeOpener(override=_raise(error))).fetch("t")
    assert (raised.value.reason, raised.value.upstream_status) == (reason, status)


def _redirect(location: str | None, ajax: str = "redirect") -> FakeOpener:
    opener = FakeOpener(lists=[list_page(simulated=())])
    original = opener.open

    def override(request: Request, fields: dict[str, str]) -> FakeResponse:
        if request.get_method() == "POST" and urlsplit(request.full_url).path == LIST_PATH:
            headers = {"Ajax_Response": ajax}
            if location is not None:
                headers["Location"] = location
            return FakeResponse("<x/>", url=request.full_url, **headers)
        opener.override = None
        try:
            return original(request, timeout=1)
        finally:
            opener.override = override

    opener.override = override
    return opener


@pytest.mark.parametrize(
    ("location", "ajax"),
    [
        ("/aluno-grad/error.seam", "redirect"),
        (f"{DETAIL_PATH}?cid=7", "true"),
        (None, "redirect"),
        (f"{DETAIL_PATH}?cid=7&x=1", "redirect"),
        (f"https://evil.example{DETAIL_PATH}?cid=7", "redirect"),
    ],
)
def test_rejects_unexpected_plan_redirects(location: str | None, ajax: str) -> None:
    with pytest.raises(InvalidStudyPlanPage) as raised:
        client_for(_redirect(location, ajax)).fetch("t")
    assert raised.value.reason == "unexpected_plan_redirect"


def test_accepts_absolute_detail_redirect_on_siga() -> None:
    opener = _redirect(f"{HOST}{DETAIL_PATH}?cid=7")
    opener.details = {"7": detail_page(label="Inconsist&ecirc;ncias (0)")}
    opener._cid_plan = {"7": "7"}
    (plan,) = client_for(opener).fetch("t")
    assert plan["kind"] == "vigente"


def _with_detail_url(url_path: str) -> FakeOpener:
    opener = FakeOpener(lists=[list_page(simulated=())])
    original = opener.open

    def override(request: Request, fields: dict[str, str]) -> FakeResponse:
        opener.override = None
        try:
            response = original(request, timeout=1)
        finally:
            opener.override = override
        if request.get_method() == "GET" and DETAIL_PATH in request.full_url:
            response._url = HOST + url_path
        return response

    opener.override = override
    return opener


def test_rejects_detail_page_that_lands_elsewhere() -> None:
    with pytest.raises(InvalidStudyPlanPage) as raised:
        client_for(_with_detail_url("/aluno-grad/error.seam")).fetch("t")
    assert raised.value.reason == "unexpected_plan_redirect"


def test_rejects_state_that_does_not_match_the_list() -> None:
    opener = FakeOpener(
        lists=[list_page(simulated=())], details={"101": detail_page(state="SIMULADO")}
    )
    with pytest.raises(InvalidStudyPlanPage) as raised:
        client_for(opener).fetch("t")
    assert raised.value.reason == "unexpected_plan_state"


def test_rejects_partial_that_is_not_an_ajax_update() -> None:
    opener = FakeOpener(lists=[list_page(simulated=())])
    original = opener.open

    def override(request: Request, fields: dict[str, str]) -> FakeResponse:
        opener.override = None
        try:
            response = original(request, timeout=1)
        finally:
            opener.override = override
        if "ajaxSingle" in fields and "painSemes" in fields["ajaxSingle"]:
            response.headers.replace_header("Ajax-Response", "redirect")
        return response

    opener.override = override
    with pytest.raises(InvalidStudyPlanPage) as raised:
        client_for(opener).fetch("t")
    assert raised.value.reason == "unexpected_partial_response"


def test_keeps_view_state_when_partial_has_none() -> None:
    opener = FakeOpener(
        lists=[list_page(simulated=())],
        partials={"0": semester_partial(0, [activity_row(0, 0)], view_state=None)},
    )
    client_for(opener).fetch("t")
    assert opener.forms[-1]["javax.faces.ViewState"] == "j_id2"


# --------------------------------------------------------------------- read only


@pytest.mark.parametrize(
    "fields",
    [
        {"formCadastro:j_id98:0:remPeSimulado": "x"},
        {"formCadastro:tornarPlanoVigente": "x"},
        {"ajaxSingle": "formCadastro:j_id98:0:remPeSimulado"},
        {"ajaxSingle": "formCadastro:botaoAlterar"},
    ],
)
def test_never_sends_commands(fields: dict[str, str]) -> None:
    opener = FakeOpener()
    http = sp._Http(opener, timeout=1, deadline=10, clock=lambda: 0)
    with pytest.raises(InvalidStudyPlanPage) as raised:
        http.post(LIST_PATH, fields)
    assert raised.value.reason == "unexpected_form_field"
    assert opener.paths == []


def test_unexpected_hidden_field_blocks_the_partial() -> None:
    opener = FakeOpener(
        lists=[list_page(simulated=())],
        details={"101": detail_page(hidden='<input type="hidden" name="formCadastro:excluir" />')},
    )
    with pytest.raises(InvalidStudyPlanPage) as raised:
        client_for(opener).fetch("t")
    assert raised.value.reason == "unexpected_form_field"
    assert opener.paths[-1] == f"GET {DETAIL_PATH}"


# ------------------------------------------------------------------------ parsers


def test_list_ignores_other_inputs_and_disabled_plans() -> None:
    extra = (
        '<input type="image" name="formCadastro:j_id98:0:remPeSimulado" onclick="x" />'
        '<input type="hidden" name="formCadastro:visualizarPlanoEstudos_" />'
        '<input type="image" name="formCadastro:j_id7:0:visualizarPlanoEstudos_" />'
    )
    with pytest.raises(InvalidStudyPlanPage, match="invalid"):
        parse_plan_list(list_page(extra=extra))
    view_state, plans = parse_plan_list(list_page(simulated=("201",), extra=extra[:-62]))
    assert view_state == "j_id1"
    assert [(plan.kind, plan.plan_id) for plan in plans] == [
        ("vigente", "101"),
        ("simulado", "201"),
    ]


@pytest.mark.parametrize(
    ("page", "reason"),
    [
        (list_page().replace('value="j_id1"', 'value=""'), "missing_view_state"),
        (list_page().replace("'id':101", "'id':'abc'"), "unexpected_plan_button"),
        (
            list_page().replace(
                "'ajaxSingle':'formCadastro:visualizarPlanoEstudos_'",
                "'ajaxSingle':'formCadastro:x'",
            ),
            "unexpected_plan_button",
        ),
        (
            list_page().replace(
                "{'formCadastro:visualizarPlanoEstudos_':'formCadastro:visualizar",
                "{'formCadastro:visualizarPlanoEstudos_':'formCadastro:Visualizar",
            ),
            "unexpected_plan_button",
        ),
        (list_page().replace("'id':101", "'id':101,'extra':'1'"), "unexpected_plan_button"),
        (list_page().replace("25/11/26 14:23", "ontem", 1), "unexpected_plan_date"),
        (list_page() + list_page(), "multiple_current_plans"),
    ],
)
def test_list_rejects_unexpected_markup(page: str, reason: str) -> None:
    with pytest.raises(InvalidStudyPlanPage) as raised:
        parse_plan_list(page)
    assert raised.value.reason == reason


def test_list_accepts_plan_without_creation_date() -> None:
    page = list_page(simulated=(), disabled=()).replace(
        '<span id="formCadastro:valorDataCriacao_visualizacao" style="display: block;">'
        "25/11/26 14:23</span>",
        "",
    )
    _, (plan,) = parse_plan_list(page)
    assert plan.created_at is None


def test_onclick_without_parameters_is_rejected() -> None:
    page = list_page(simulated=(), disabled=()).replace("'parameters':", "'params':")
    with pytest.raises(InvalidStudyPlanPage, match="invalid"):
        parse_plan_list(page)


@pytest.mark.parametrize(
    ("page", "reason"),
    [
        (detail_page(state="DESATIVADO"), "unexpected_plan_state"),
        (
            detail_page().replace('id="formCadastro:planoDeEstudos_estado_visualizacao"', 'id="x"'),
            "unexpected_plan_state",
        ),
        (
            detail_page(view_state="").replace(
                '<input type="hidden" name="javax.faces.ViewState" '
                'id="javax.faces.ViewState" value="" />',
                "",
            ),
            "missing_view_state",
        ),
        (
            detail_page().replace(
                'name="formCadastro" value="formCadastro"', 'name="formCadastro"'
            ),
            "missing_view_state",
        ),
        (
            detail_page(panels=panel(0, expanded=False, parameters="'ajaxSingle':'x','y':'y'")),
            "unexpected_semester_panel",
        ),
        (
            detail_page(
                panels=panel(
                    0, expanded=False, parameters="'ajaxSingle':'formCadastro:semes:0:painSemes'"
                )
            ),
            "unexpected_semester_panel",
        ),
        (
            detail_page(
                panels=panel(
                    0,
                    expanded=False,
                    parameters="'ajaxSingle':"
                    "'formCadastro:semes:0:painSemes','formCadastro:semes:0:x':"
                    "'formCadastro:semes:0:x'",
                )
            ),
            "unexpected_semester_panel",
        ),
        (
            detail_page(
                panels=panel(
                    0,
                    expanded=False,
                    parameters="'ajaxSingle':"
                    "'formCadastro:semes:0:painSemes','formCadastro:semes:0:j_id1':"
                    "'other'",
                )
            ),
            "unexpected_semester_panel",
        ),
        (detail_page(panels=""), "unexpected_semester_panels"),
        (detail_page(panels=panel(1, expanded=False)), "unexpected_semester_panels"),
        (
            detail_page(
                panels=panel(0, expanded=False) + '<div id="formCadastro:semes:1:painSemes_header">'
                "</div>"
            ),
            "unexpected_semester_panels",
        ),
        (
            detail_page(panels=panel(0, expanded=False, header="2026/2 - Carga 360")),
            "unexpected_semester_header",
        ),
        (detail_page(label="Pendências (1)"), "unexpected_inconsistency_tab"),
    ],
)
def test_detail_rejects_unexpected_markup(page: str, reason: str) -> None:
    with pytest.raises(InvalidStudyPlanPage) as raised:
        parse_plan_detail(page)
    assert raised.value.reason == reason


def test_detail_rejects_too_many_semesters(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_SEMESTERS", 1)
    with pytest.raises(InvalidStudyPlanPage, match="invalid"):
        parse_plan_detail(detail_page())


def _semester(rows: list[str], *, index: int = 0, paginated: bool = False) -> sp._Page:
    return sp._Page(
        semester_partial(index, rows, view_state=None).replace(
            semester_table(index, rows), semester_table(index, rows, paginated=paginated)
        )
    )


@pytest.mark.parametrize(
    ("page", "reason"),
    [
        (sp._Page("<html></html>"), "missing_semester_table"),
        (sp._Page(semester_partial(0, []).replace("titNota", "titX")), "missing_semester_table"),
        (_semester([activity_row(0, 0)], paginated=True), "paginated_semester_table"),
        (_semester([activity_row(0, 1)]), "unexpected_semester_rows"),
        (_semester([activity_row(0, 0, drop="nota")]), "unexpected_semester_columns"),
        (_semester([activity_row(0, 0, code="dcc 001")]), "unexpected_activity"),
        (_semester([activity_row(0, 0, title="")]), "unexpected_activity"),
        (_semester([activity_row(0, 0, title="X" * 201)]), "unexpected_activity"),
        (_semester([activity_row(0, 0, workload="sessenta")]), "unexpected_activity"),
        (_semester([activity_row(0, 0, period="primeiro")]), "unexpected_activity"),
        (_semester([activity_row(0, 0, period="123")]), "unexpected_activity"),
        (_semester([activity_row(0, 0, grade="A+")]), "unexpected_activity"),
    ],
)
def test_semester_rejects_unexpected_markup(page: sp._Page, reason: str) -> None:
    with pytest.raises(InvalidStudyPlanPage) as raised:
        parse_semester_activities(page, 0)
    assert raised.value.reason == reason


def test_semester_rejects_too_many_rows(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_ROWS", 1)
    with pytest.raises(InvalidStudyPlanPage, match="invalid"):
        parse_semester_activities(_semester([activity_row(0, 0), activity_row(0, 1)]), 0)


def test_semester_reads_only_its_own_cells() -> None:
    other = activity_row(1, 5).replace("<td ", "<div ").replace("</td>", "</div>")
    stray = '<span id="formCadastro:semes:0:tabRes:9:ident">X</span>'
    page = _semester(
        [
            activity_row(
                0,
                0,
                prerequisites=("-", "ELE001 - CIRCUITOS"),
                workload="30, 60",
                grade="70",
                attendance="S",
                status="Aprovado",
            ),
        ]
    )
    extra = sp._Page(
        semester_partial(0, [activity_row(0, 0)]).replace(
            "</body>",
            other
            + stray
            + activity_row(1, 0).replace('<tr class="dr-table-row">', "<table><tr>")
            + "</table></body>",
        )
    )
    (row,) = parse_semester_activities(page, 0)
    assert row["prerequisites"] == ["ELE001 - CIRCUITOS"]
    assert row["workload"] == {"min": 30, "max": 60}
    assert (row["grade"], row["attendance"], row["status"]) == ("70", "S", "Aprovado")
    assert len(parse_semester_activities(extra, 0)) == 1


@pytest.mark.parametrize(
    ("page", "expected", "reason"),
    [
        (sp._Page("<html/>"), 1, "missing_inconsistency_table"),
        (
            sp._Page(warnings_partial([warning_row(0)], paginated=True)),
            1,
            "paginated_inconsistency_table",
        ),
        (sp._Page(warnings_partial([warning_row(0)])), 2, "unexpected_inconsistency_rows"),
        (sp._Page(warnings_partial([warning_row(1)])), None, "unexpected_inconsistency_rows"),
        (sp._Page(warnings_partial([warning_row(0, term="2026")])), 1, "unexpected_inconsistency"),
        (sp._Page(warnings_partial([warning_row(0, text="")])), 1, "unexpected_inconsistency"),
        (
            sp._Page(warnings_partial([warning_row(0, text="x" * 1001)])),
            1,
            "unexpected_inconsistency",
        ),
        (sp._Page(warnings_partial([warning_row(0, when="hoje")])), 1, "unexpected_inconsistency"),
        (
            sp._Page(warnings_partial([warning_row(0).replace("campoDescricao", "outro")])),
            1,
            "unexpected_inconsistency",
        ),
    ],
)
def test_inconsistencies_reject_unexpected_markup(
    page: sp._Page, expected: int | None, reason: str
) -> None:
    with pytest.raises(InvalidStudyPlanPage) as raised:
        parse_inconsistencies(page, expected)
    assert raised.value.reason == reason


def test_inconsistencies_are_bounded(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sp, "_MAX_WARNINGS", 1)
    page = sp._Page(warnings_partial([warning_row(0), warning_row(1)]))
    with pytest.raises(InvalidStudyPlanPage, match="invalid"):
        parse_inconsistencies(page, None)


def test_page_handles_self_closing_and_stray_end_tags() -> None:
    page = sp._Page('<div id="a"><span id="b"/>x</p></div><br/><i id="c">y</i>')
    assert page.text("a") == "x"
    assert page.text("b") == ""
    assert page.text("c") == "y"
    assert page.text("missing") is None


def test_view_state_attribute_order() -> None:
    assert (
        sp._new_view_state('<input value="v1" type="hidden" name="javax.faces.ViewState"/>') == "v1"
    )
    assert sp._new_view_state('<input name="javax.faces.ViewState" value="v2"/>') == "v2"
    assert sp._new_view_state("<html/>") is None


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

    def fetch(self, token: str) -> list[dict[str, object]]:
        assert token == "ltpa"
        if isinstance(self.result, Exception):
            raise self.result
        return self.result


ENROLLMENTS = [
    {"code": "DCC001", "name": "Algoritmos", "workload": 60, "term": "2026-2", "meetings": []},
    {"code": "DCC002", "name": "Estruturas", "workload": 60, "term": "2026-2", "meetings": []},
]


def test_capture_persists_plans_and_enrollment() -> None:
    plans = [{"kind": "vigente", "semesters": [{"activities": [{}, {}]}], "warnings": [{}]}]
    store = Store()
    events: list[tuple[str, dict[str, Any]]] = []
    ticks = iter([1.0, 1.5])
    capture = SigaStudyPlanSync(
        Client(plans),
        StudyPlanRepository(store),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        clock=lambda: next(ticks),
    )

    assert capture.capture("ltpa", iter(ENROLLMENTS), captured_at="2026-12-01T15:00:00Z")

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
    ) == (1, 1, 2, 1, 3)
    assert "ltpa" not in json.dumps(fields)


@pytest.mark.parametrize(
    ("error", "outcome", "reason", "status"),
    [
        (StudyPlanUnavailable("http_error", upstream_status=500), "failed", "http_error", 500),
        (InvalidStudyPlanPage("unexpected_activity"), "parse_error", "unexpected_activity", None),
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


def test_capture_handles_mixed_terms_and_odd_plan_shapes() -> None:
    store = Store()
    mixed = [*ENROLLMENTS, {**ENROLLMENTS[0], "term": "2027-1"}]
    capture = SigaStudyPlanSync(
        Client([{"semesters": None, "warnings": None}]), StudyPlanRepository(store)
    )
    assert capture.capture("ltpa", mixed, captured_at="x")
    snapshot = json.loads(store.calls[0][1]["planJson"]["stringValue"])
    assert snapshot["enrollment"]["term"] is None


def test_every_request_is_logged_with_path_and_timing_but_no_form_values() -> None:
    events: list[tuple[str, dict[str, Any]]] = []
    opener = FakeOpener()
    client = client_for(
        opener, telemetry=lambda event, fields: events.append((event, dict(fields)))
    )
    client.fetch("ltpa-secret")
    requests = [fields for event, fields in events if event == "siga_http_request_completed"]
    assert len(requests) == client.requests
    assert {r["path"] for r in requests} == {LIST_PATH, DETAIL_PATH}
    assert {r["outcome"] for r in requests} == {"succeeded"}
    assert all(r["consumer"] == "siga_study_plan" and r["duration_ms"] >= 0 for r in requests)
    assert "ltpa-secret" not in repr(events) and "ViewState" not in repr(events)


def test_a_failed_request_is_logged_with_its_reason() -> None:
    events: list[tuple[str, dict[str, Any]]] = []

    def broken(request: Request, fields: dict[str, str]) -> FakeResponse:
        raise URLError(TimeoutError("timed out"))

    client = client_for(
        FakeOpener(override=broken),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )
    with pytest.raises(StudyPlanUnavailable):
        client.fetch("t")
    (logged,) = [f for e, f in events if e == "siga_http_request_completed"]
    assert logged["outcome"] == "failed" and logged["reason"] == "timeout"
    assert logged["method"] == "GET" and logged["response_bytes"] == 0


class _FlakyClient:
    """Times out on the first read(s), then returns one plan."""

    def __init__(self, failures: list[str], clock_steps: list[float] | None = None) -> None:
        self.failures = list(failures)
        self.calls = 0
        self.requests = 0
        self.response_bytes = 0

    def fetch(self, token: str) -> list[dict[str, object]]:
        self.calls += 1
        self.requests = 3
        self.response_bytes = 10
        if self.failures:
            raise StudyPlanUnavailable(self.failures.pop(0))
        return [{"kind": "vigente", "createdAt": None, "semesters": [], "warnings": []}]


class _MemoryRepository:
    def __init__(self) -> None:
        self.saved: list[dict[str, object]] = []

    def save(self, value: dict[str, object], *, captured_at: str) -> None:
        self.saved.append(value)


def test_a_timed_out_read_is_retried_once_and_counted() -> None:
    events: list[tuple[str, dict[str, Any]]] = []
    client = _FlakyClient(["timeout"])
    repository = _MemoryRepository()
    sync = SigaStudyPlanSync(
        client,  # type: ignore[arg-type]
        repository,  # type: ignore[arg-type]
        telemetry=lambda event, fields: events.append((event, dict(fields))),
    )
    assert sync.capture("t", [], captured_at="2026-12-01T00:00:00Z") is True
    assert client.calls == 2 and len(repository.saved) == 1
    (done,) = [f for e, f in events if e == "siga_study_plan_completed"]
    assert done["outcome"] == "succeeded" and done["attempts"] == 2
    assert done["request_count"] == 6 and done["response_bytes"] == 20


@pytest.mark.parametrize(
    ("failures", "elapsed", "calls"),
    [
        (["timeout", "timeout"], 0.0, 2),  # a second timeout is final
        (["reauthentication_required"], 0.0, 1),  # a rejected session is never retried
        (["timeout"], 31.0, 1),  # no time left for another attempt
    ],
)
def test_retry_is_bounded(failures: list[str], elapsed: float, calls: int) -> None:
    ticks = itertools.chain([0.0], itertools.repeat(elapsed))
    client = _FlakyClient(failures)
    sync = SigaStudyPlanSync(
        client,  # type: ignore[arg-type]
        _MemoryRepository(),  # type: ignore[arg-type]
        clock=lambda: next(ticks),
    )
    assert sync.capture("t", [], captured_at="2026-12-01T00:00:00Z") is False
    assert client.calls == calls
