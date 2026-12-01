"""Read the student's SIGA study plans (plano de estudos), strictly read only.

Live evidence (session 55.5) proved this sequence with only the LTPA cookie:

1. ``GET`` the plan list (``telaConsultaAPlanosDeEstudos.seam``).
2. ``POST`` the RichFaces "Visualizar plano de estudos" image button with every
   ``onclick`` parameter (``<button>``, ``ajaxSingle``, ``id``); SIGA answers
   ``Ajax-Response: redirect`` to ``telaDetalhesDoPlanoDeEstudos.seam?cid=N``.
3. ``GET`` that detail page; only the current semester panel is rendered.
4. ``POST`` each collapsed semester panel's ``onexpand`` parameters and, when
   SIGA counts inconsistencies, the ``formCadastro:abaInc`` tab parameters.

The page also offers remove, copy, approve, edit and "make current" commands.
Every form this module sends goes through :func:`_assert_read_only`, which only
admits the navigation fields above; anything else raises before sending.
"""

import json
import re
from collections.abc import Callable, Iterable, Mapping
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from html.parser import HTMLParser
from http.cookiejar import Cookie, CookieJar
from time import monotonic, perf_counter
from typing import Any, Protocol
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPCookieProcessor, Request, build_opener

from sync_timing import Telemetry, _emit
from ufmg_course_import import _HTTPSOnlyRedirectHandler, _transport_reason

_HOST = "sistemas.ufmg.br"
_BASE = f"https://{_HOST}"
LIST_PATH = "/aluno-grad/planodeestudos/consultarplanosdeestudos/telaConsultaAPlanosDeEstudos.seam"
DETAIL_PATH = "/aluno-grad/planodeestudos/proporplanodeestudos/telaDetalhesDoPlanoDeEstudos.seam"
_MAX_RESPONSE_BYTES = 1_500_000
_MAX_SIMULATED_PLANS = 3
_MAX_SEMESTERS = 24
_MAX_ROWS = 80
_MAX_WARNINGS = 60
MAX_PLAN_JSON_CHARS = 500_000
_FORM = "formCadastro"
_VIEW_BUTTON = "visualizarPlanoEstudos_"
_READ_ONLY_KEYS = (
    re.compile(r"AJAXREQUEST|formCadastro|javax\.faces\.ViewState|ajaxSingle|id"),
    re.compile(r"formCadastro:(?:j_id\d+:\d+:)?visualizarPlanoEstudos_(?:\.x|\.y)?"),
    re.compile(r"formCadastro:atividadePlanoSelecionada"),
    re.compile(r"formCadastro:semes:\d+:(?:painSemes|j_id\d+)"),
    re.compile(r"formCadastro:abaInc"),
)
_READ_ONLY_TARGETS = re.compile(
    r"formCadastro:(?:(?:j_id\d+:\d+:)?visualizarPlanoEstudos_|semes:\d+:painSemes)"
)
_PANEL_SCRIPT = re.compile(
    r'SimpleTogglePanel\("formCadastro:semes:(\d+):painSemes",\s*"(true|false)",\s*'
    r"\{onexpand:\s*function\(event\)\{A4J\.AJAX\.Submit\([^{}]*\{[^{}]*'parameters':\{([^{}]*)\}"
)
_PARAMETERS = re.compile(r"'parameters':\{([^{}]*)\}")
_PARAMETER = re.compile(r"'([^']+)':(?:'([^']*)'|(\d+))")
_SEMESTER_HEADER = re.compile(
    r"(\d{4})/([12]) - Carga horária total \(mín\., máx\.\): (\d{1,5})(?:\s*,\s*(\d{1,5}))?"
    r" - Nota semestral global: (-|\d{1,3}(?:,\d{1,2})?)"
)
_CELL = re.compile(r"formCadastro:semes:(\d+):tabRes:(\d+):([A-Za-z]+)")
_PREREQUISITE = re.compile(
    r"formCadastro:semes:(\d+):tabRes:(\d+):txtAtvAcadPreReq:\d+:valortxtAtvAcadPreReq"
)
_WARNING = re.compile(
    r"formCadastro:tabRes:(\d+):(campoSemestreLetivo|campoDescricao|campoDataDeteccao_visualizacao)"
)
_CODE = re.compile(r"[A-Z0-9][A-Z0-9._/-]{0,31}")
_WORKLOAD = re.compile(r"(\d{1,4})(?:\s*,\s*(\d{1,4}))?")
_GRADE = re.compile(r"\d{1,3}(?:,\d{1,2})?")
_TERM = re.compile(r"(\d{4})/([12])")
_DATE_TIME = re.compile(r"\d{1,2}/\d{1,2}/\d{2,4}(?: \d{1,2}:\d{2}(?::\d{2})?)?")
_REQUIRED_COLUMNS = (
    "ident",
    "ativAcad",
    "assunto",
    "perCurRef",
    "atvAcadPreReq",
    "preReqAdic",
    "grupoAtv",
    "cargHorMinEMax",
    "nota",
    "sitFreq",
    "sitAtv",
    "obs",
)
_HEADER_COLUMNS = ("titColIdent", "titColAtiv", "titNota", "titColSitFreq", "titColSit")
_VOID = frozenset({"area", "base", "br", "col", "hr", "img", "input", "link", "meta", "param"})


class StudyPlanUnavailable(Exception):
    """SIGA could not be read (session, transport or HTTP failure)."""

    def __init__(self, reason: str, *, upstream_status: int | None = None) -> None:
        super().__init__("SIGA study plan unavailable")
        self.reason = reason
        self.upstream_status = upstream_status


class InvalidStudyPlanPage(Exception):
    """SIGA answered outside the page structure proven live."""

    def __init__(self, reason: str) -> None:
        super().__init__("invalid SIGA study plan page")
        self.reason = reason


class _Opener(Protocol):
    def open(self, request: Request, *, timeout: float) -> Any: ...


def default_opener(jar: CookieJar) -> _Opener:
    """HTTPS-only opener that keeps the server's session cookie for the sequence."""

    return build_opener(HTTPCookieProcessor(jar), _HTTPSOnlyRedirectHandler())


def ltpa_jar(token: str) -> CookieJar:
    jar = CookieJar()
    jar.set_cookie(
        Cookie(
            0,
            "LtpaToken2",
            token,
            None,
            False,
            ".ufmg.br",
            True,
            True,
            "/",
            True,
            True,
            None,
            True,
            None,
            None,
            {"HttpOnly": ""},
        )
    )
    return jar


def _assert_read_only(fields: Mapping[str, str]) -> None:
    """Refuse any form that is not plan navigation (never remove/edit/approve)."""

    for key in fields:
        if not any(pattern.fullmatch(key) for pattern in _READ_ONLY_KEYS):
            raise InvalidStudyPlanPage("unexpected_form_field")
    target = fields.get("ajaxSingle")
    if target is not None and _READ_ONLY_TARGETS.fullmatch(target) is None:
        raise InvalidStudyPlanPage("unexpected_form_field")


@dataclass(frozen=True)
class _Response:
    path: str
    query: str
    ajax: str | None
    location: str | None
    text: str
    size: int


class _Http:
    def __init__(
        self,
        opener: _Opener,
        *,
        timeout: float,
        deadline: float,
        clock: Callable[[], float],
        telemetry: Telemetry | None = None,
    ) -> None:
        self._opener = opener
        self._timeout = timeout
        self._deadline = deadline
        self._clock = clock
        self._telemetry = telemetry
        self.requests = 0
        self.response_bytes = 0

    def get(self, target: str) -> _Response:
        return self._send(Request(_BASE + target, headers=_HEADERS))

    def post(self, path: str, fields: Mapping[str, str]) -> _Response:
        _assert_read_only(fields)
        return self._send(
            Request(
                _BASE + path,
                data=urlencode(fields).encode(),
                headers={
                    **_HEADERS,
                    "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
                },
                method="POST",
            )
        )

    def _send(self, request: Request) -> _Response:
        if self._clock() >= self._deadline:
            raise StudyPlanUnavailable("deadline_exceeded")
        self.requests += 1
        started = self._clock()
        outcome, reason, status, size = "failed", "", None, 0
        try:
            response = self._exchange(request)
            outcome, size = "succeeded", response.size
            return response
        except StudyPlanUnavailable as error:
            reason, status = error.reason, error.upstream_status
            raise
        except InvalidStudyPlanPage as error:
            outcome, reason = "parse_error", error.reason
            raise
        finally:
            # One line per request (path only, never form values) so a slow
            # or failing step of the JSF navigation is visible in production.
            _emit(
                self._telemetry,
                "siga_http_request_completed",
                {
                    "host": _HOST,
                    "path": urlsplit(request.full_url).path,
                    "method": request.get_method(),
                    "outcome": outcome,
                    "reason": reason,
                    "status_code": status,
                    "duration_ms": round((self._clock() - started) * 1_000, 3),
                    "response_bytes": size,
                    "consumer": "siga_study_plan",
                },
            )

    def _exchange(self, request: Request) -> _Response:
        try:
            with self._opener.open(request, timeout=self._timeout) as response:
                raw = response.read(_MAX_RESPONSE_BYTES + 1)
                final = urlsplit(response.geturl())
                headers = response.headers
        except HTTPError as error:
            raise StudyPlanUnavailable("http_error", upstream_status=error.code) from None
        except OSError as error:
            raise StudyPlanUnavailable(_transport_reason(error)) from None
        self.response_bytes += len(raw)
        if len(raw) > _MAX_RESPONSE_BYTES:
            raise InvalidStudyPlanPage("response_oversized")
        if final.scheme != "https" or final.hostname != _HOST:
            raise InvalidStudyPlanPage("unexpected_host")
        if "/idp/" in final.path:
            raise StudyPlanUnavailable("reauthentication_required")
        charset = re.search(r"charset=([\w-]+)", str(headers.get("Content-Type") or ""))
        try:
            text = raw.decode(charset.group(1) if charset else "iso-8859-1")
        except (LookupError, UnicodeDecodeError):
            raise InvalidStudyPlanPage("undecodable_response") from None
        return _Response(
            path=final.path,
            query=final.query,
            ajax=headers.get("Ajax-Response"),
            location=headers.get("Location"),
            text=text,
            size=len(raw),
        )


_HEADERS = {"User-Agent": "Mozilla/5.0 (FrequenciaUFMG study plan reader)"}


@dataclass
class _Element:
    tag: str
    attrs: dict[str, str]
    ancestors: tuple[str, ...]
    text: str = ""


class _Page(HTMLParser):
    """Elements with ids (and their text) plus every input, with ancestor ids."""

    def __init__(self, source: str) -> None:
        super().__init__(convert_charrefs=True)
        self.by_id: dict[str, _Element] = {}
        self.inputs: list[_Element] = []
        self.paginated: set[str] = set()
        self._open: list[tuple[str, _Element | None]] = []
        self.feed(source)
        self.close()

    def _ids(self) -> tuple[str, ...]:
        return tuple(element.attrs["id"] for _, element in self._open if element is not None)

    def handle_starttag(self, tag: str, raw: list[tuple[str, str | None]]) -> None:
        attrs = {key: value or "" for key, value in raw}
        element = _Element(tag, attrs, self._ids())
        if "dr-dscr-button" in attrs.get("class", ""):
            self.paginated.update(i for i in element.ancestors if i.endswith("scrollerDaTabela"))
        if tag == "input":
            self.inputs.append(element)
        if attrs.get("id"):
            self.by_id.setdefault(attrs["id"], element)
        if tag not in _VOID:
            self._open.append((tag, element if attrs.get("id") else None))

    def handle_startendtag(self, tag: str, raw: list[tuple[str, str | None]]) -> None:
        self.handle_starttag(tag, raw)
        if tag not in _VOID:
            self._open.pop()

    def handle_endtag(self, tag: str) -> None:
        for index in range(len(self._open) - 1, -1, -1):
            if self._open[index][0] == tag:
                del self._open[index:]
                return

    def handle_data(self, data: str) -> None:
        for _, element in self._open:
            if element is not None:
                element.text += data

    def text(self, element_id: str) -> str | None:
        element = self.by_id.get(element_id)
        return None if element is None else " ".join(element.text.split())


@dataclass(frozen=True)
class PlanReference:
    kind: str
    button: str
    plan_id: str
    created_at: str | None


def parse_plan_list(source: str) -> tuple[str, list[PlanReference]]:
    """Return the form ViewState and the visible plans (current and simulated)."""

    page = _Page(source)
    view_state = _view_state(page)
    plans: list[PlanReference] = []
    for element in page.inputs:
        name = element.attrs.get("name", "")
        if element.attrs.get("type") != "image" or not name.endswith(":" + _VIEW_BUTTON):
            continue
        if _FORM + ":divAbertoAjudaPlanosDesativados" in element.ancestors:
            continue
        parameters = _onclick_parameters(element.attrs.get("onclick", ""))
        plan_id = parameters.get("id", "")
        if (
            set(parameters) != {name, "ajaxSingle", "id"}
            or parameters[name] != name
            or parameters["ajaxSingle"] != name
            or not plan_id.isdigit()
        ):
            raise InvalidStudyPlanPage("unexpected_plan_button")
        created = page.text(name.removesuffix(_VIEW_BUTTON) + "valorDataCriacao_visualizacao")
        if created is not None and _DATE_TIME.fullmatch(created) is None:
            raise InvalidStudyPlanPage("unexpected_plan_date")
        kind = "vigente" if name == f"{_FORM}:{_VIEW_BUTTON}" else "simulado"
        plans.append(PlanReference(kind, name, plan_id, created or None))
    if sum(plan.kind == "vigente" for plan in plans) > 1:
        raise InvalidStudyPlanPage("multiple_current_plans")
    return view_state, plans


def _view_state(page: _Page) -> str:
    for element in page.inputs:
        if (
            element.attrs.get("name") == "javax.faces.ViewState"
            and _FORM in element.ancestors
            and element.attrs.get("value")
        ):
            return element.attrs["value"]
    raise InvalidStudyPlanPage("missing_view_state")


def _onclick_parameters(onclick: str) -> dict[str, str]:
    match = _PARAMETERS.search(onclick)
    if match is None:
        return {}
    return {key: quoted or number for key, quoted, number in _PARAMETER.findall(match.group(1))}


@dataclass(frozen=True)
class _Panel:
    index: int
    expanded: bool
    parameters: dict[str, str]
    header: dict[str, object]


@dataclass(frozen=True)
class _Detail:
    state: str
    fields: dict[str, str]
    panels: list[_Panel]
    inconsistencies: int | None
    page: _Page


def parse_plan_detail(source: str) -> _Detail:
    page = _Page(source)
    state = page.text(f"{_FORM}:planoDeEstudos_estado_visualizacao")
    if state not in {"VIGENTE", "SIMULADO"}:
        raise InvalidStudyPlanPage("unexpected_plan_state")
    fields = {
        element.attrs["name"]: element.attrs.get("value", "")
        for element in page.inputs
        if element.attrs.get("type") == "hidden"
        and element.attrs.get("name")
        and _FORM in element.ancestors
    }
    if "javax.faces.ViewState" not in fields or fields.get(_FORM) != _FORM:
        raise InvalidStudyPlanPage("missing_view_state")
    panels: list[_Panel] = []
    for index, expanded, raw in _PANEL_SCRIPT.findall(source):
        parameters = {key: quoted or number for key, quoted, number in _PARAMETER.findall(raw)}
        panel = f"{_FORM}:semes:{index}:painSemes"
        extra = set(parameters) - {"ajaxSingle"}
        if (
            parameters.get("ajaxSingle") != panel
            or len(extra) != 1
            or re.fullmatch(rf"{_FORM}:semes:{index}:j_id\d+", next(iter(extra))) is None
            or parameters[next(iter(extra))] != next(iter(extra))
        ):
            raise InvalidStudyPlanPage("unexpected_semester_panel")
        header = page.text(f"{panel}_header")
        panels.append(
            _Panel(int(index), expanded == "true", parameters, _semester_header(header or ""))
        )
    headers = [
        key for key in page.by_id if re.fullmatch(rf"{_FORM}:semes:\d+:painSemes_header", key)
    ]
    if not panels or len(panels) != len(headers) or len(panels) > _MAX_SEMESTERS:
        raise InvalidStudyPlanPage("unexpected_semester_panels")
    if [panel.index for panel in panels] != list(range(len(panels))):
        raise InvalidStudyPlanPage("unexpected_semester_panels")
    label = re.fullmatch(
        r"Inconsistências(?: \((\d{1,3})\))?", page.text(f"{_FORM}:abaInc_lbl") or ""
    )
    if label is None:
        raise InvalidStudyPlanPage("unexpected_inconsistency_tab")
    count = int(label.group(1)) if label.group(1) is not None else None
    return _Detail(state, fields, panels, count, page)


def _semester_header(text: str) -> dict[str, object]:
    match = _SEMESTER_HEADER.fullmatch(text)
    if match is None:
        raise InvalidStudyPlanPage("unexpected_semester_header")
    year, half, minimum, maximum, grade = match.groups()
    return {
        "term": f"{year}-{half}",
        "workload": {"min": int(minimum), "max": int(maximum) if maximum else None},
        "globalGrade": None if grade == "-" else grade,
    }


def parse_semester_activities(page: _Page, index: int) -> list[dict[str, object]]:
    """Strictly read one semester table (``formCadastro:semes:N:tabRes``)."""

    table = f"{_FORM}:semes:{index}:tabRes"
    if table not in page.by_id or any(f"{table}:{c}" not in page.by_id for c in _HEADER_COLUMNS):
        raise InvalidStudyPlanPage("missing_semester_table")
    if f"{table}:scrollerDaTabela" in page.paginated:
        raise InvalidStudyPlanPage("paginated_semester_table")
    rows: dict[int, dict[str, str]] = {}
    prerequisites: dict[int, list[str]] = {}
    for key, element in page.by_id.items():
        cell = _CELL.fullmatch(key)
        if cell is not None and int(cell.group(1)) == index and element.tag == "td":
            rows.setdefault(int(cell.group(2)), {})[cell.group(3)] = " ".join(element.text.split())
            continue
        prerequisite = _PREREQUISITE.fullmatch(key)
        if prerequisite is not None and int(prerequisite.group(1)) == index:
            value = " ".join(element.text.split())
            if value and value != "-":
                prerequisites.setdefault(int(prerequisite.group(2)), []).append(value[:200])
    if list(rows) != list(range(len(rows))) or len(rows) > _MAX_ROWS:
        raise InvalidStudyPlanPage("unexpected_semester_rows")
    return [_activity(rows[row], prerequisites.get(row, [])) for row in range(len(rows))]


def _activity(cells: Mapping[str, str], prerequisites: list[str]) -> dict[str, object]:
    if any(column not in cells for column in _REQUIRED_COLUMNS):
        raise InvalidStudyPlanPage("unexpected_semester_columns")
    code = cells["ident"]
    title = cells["ativAcad"]
    workload = _WORKLOAD.fullmatch(cells["cargHorMinEMax"])
    period = _optional(cells["perCurRef"])
    grade = _optional(cells["nota"])
    if (
        _CODE.fullmatch(code) is None
        or not title
        or len(title) > 200
        or workload is None
        or period is not None
        and not (period.isdigit() and len(period) <= 2)
        or grade is not None
        and _GRADE.fullmatch(grade) is None
    ):
        raise InvalidStudyPlanPage("unexpected_activity")
    return {
        "code": code,
        "title": title,
        "subject": _bounded(cells["assunto"], 200),
        "referencePeriod": int(period) if period is not None else None,
        "prerequisites": prerequisites,
        "additionalPrerequisite": _bounded(cells["preReqAdic"], 200),
        "group": _bounded(cells["grupoAtv"], 200),
        "workload": {
            "min": int(workload.group(1)),
            "max": int(workload.group(2)) if workload.group(2) else None,
        },
        "grade": grade,
        "attendance": _bounded(cells["sitFreq"], 40),
        "status": _bounded(cells["sitAtv"], 80),
        "notes": _bounded(cells["obs"], 300),
    }


def parse_inconsistencies(page: _Page, expected: int | None) -> list[dict[str, object]]:
    """Read SIGA's own inconsistency table (``formCadastro:tabRes``)."""

    if f"{_FORM}:tabRes" not in page.by_id:
        raise InvalidStudyPlanPage("missing_inconsistency_table")
    if f"{_FORM}:tabRes:scrollerDaTabela" in page.paginated:
        raise InvalidStudyPlanPage("paginated_inconsistency_table")
    rows: dict[int, dict[str, str]] = {}
    for key in page.by_id:
        match = _WARNING.fullmatch(key)
        if match is not None:
            rows.setdefault(int(match.group(1)), {})[match.group(2)] = page.text(key) or ""
    count = len(rows)
    if (
        expected is not None
        and count != expected
        or list(rows) != list(range(count))
        or count > _MAX_WARNINGS
    ):
        raise InvalidStudyPlanPage("unexpected_inconsistency_rows")
    warnings: list[dict[str, object]] = []
    for row in range(count):
        cells = rows[row]
        term = _TERM.fullmatch(cells.get("campoSemestreLetivo", ""))
        description = cells.get("campoDescricao", "")
        detected = cells.get("campoDataDeteccao_visualizacao", "")
        if (
            term is None
            or not description
            or len(description) > 1000
            or _DATE_TIME.fullmatch(detected) is None
        ):
            raise InvalidStudyPlanPage("unexpected_inconsistency")
        warnings.append(
            {
                "term": f"{term.group(1)}-{term.group(2)}",
                "description": description,
                "detectedAt": detected,
            }
        )
    return warnings


def _optional(value: str) -> str | None:
    return None if value in {"", "-"} else value


def _bounded(value: str, limit: int) -> str | None:
    optional = _optional(value)
    return None if optional is None else optional[:limit]


def _new_view_state(source: str) -> str | None:
    match = re.search(
        r'<input[^>]*name="javax\.faces\.ViewState"[^>]*value="([^"]+)"', source
    ) or re.search(r'<input[^>]*value="([^"]+)"[^>]*name="javax\.faces\.ViewState"', source)
    return match.group(1) if match else None


class SigaStudyPlanClient:
    """Read the current plan and up to three simulated plans, never changing them."""

    def __init__(
        self,
        *,
        opener_factory: Callable[[CookieJar], _Opener] = default_opener,
        timeout_seconds: float = 20,
        budget_seconds: float = 40,
        parallel_plans: int = 4,
        clock: Callable[[], float] = monotonic,
        telemetry: Telemetry | None = None,
    ) -> None:
        if (
            not 1 <= timeout_seconds <= 20
            or not 5 <= budget_seconds <= 90
            or not 1 <= parallel_plans <= 1 + _MAX_SIMULATED_PLANS
        ):
            raise ValueError("invalid SIGA study plan limits")
        self._parallel = parallel_plans
        self._telemetry = telemetry
        self._factory = opener_factory
        self._timeout = timeout_seconds
        self._budget = budget_seconds
        self._clock = clock
        self.requests = 0
        self.response_bytes = 0

    def fetch(self, token: str) -> list[dict[str, object]]:
        deadline = self._clock() + self._budget
        sessions: list[_Http] = []

        def session() -> _Http:
            # Every plan gets its own SIGA session (fresh cookie jar from the
            # same LTPA): SIGA serializes the JSF requests of one session, so
            # separate sessions let the plans load side by side.
            http = _Http(
                self._factory(ltpa_jar(token)),
                timeout=self._timeout,
                deadline=deadline,
                clock=self._clock,
                telemetry=self._telemetry,
            )
            sessions.append(http)
            return http

        try:
            return self._fetch(session)
        finally:
            self.requests = sum(http.requests for http in sessions)
            self.response_bytes = sum(http.response_bytes for http in sessions)

    def _fetch(self, session: Callable[[], _Http]) -> list[dict[str, object]]:
        first = session()
        listing = first.get(LIST_PATH)
        if listing.path != LIST_PATH:
            raise InvalidStudyPlanPage("unexpected_list_redirect")
        view_state, references = parse_plan_list(listing.text)
        selected = [plan for plan in references if plan.kind == "vigente"] + [
            plan for plan in references if plan.kind == "simulado"
        ][:_MAX_SIMULATED_PLANS]
        if not selected:
            return []
        # Open sessions on this thread so request accounting stays exact.
        https = [first] + [session() for _ in selected[1:]]

        def load(position: int) -> dict[str, object]:
            http = https[position]
            state = view_state
            if position:
                listing = http.get(LIST_PATH)
                if listing.path != LIST_PATH:
                    raise InvalidStudyPlanPage("unexpected_list_redirect")
                state, _ = parse_plan_list(listing.text)
            return self._plan(http, state, selected[position])

        if self._parallel == 1:
            return [load(position) for position in range(len(selected))]
        with ThreadPoolExecutor(
            max_workers=min(self._parallel, len(selected)), thread_name_prefix="siga-study-plan"
        ) as pool:
            return list(pool.map(load, range(len(selected))))

    def _plan(self, http: _Http, view_state: str, reference: PlanReference) -> dict[str, object]:
        button = reference.button
        opened = http.post(
            LIST_PATH,
            {
                "AJAXREQUEST": "_viewRoot",
                _FORM: _FORM,
                "javax.faces.ViewState": view_state,
                f"{button}.x": "5",
                f"{button}.y": "5",
                button: button,
                "ajaxSingle": button,
                "id": reference.plan_id,
            },
        )
        target = urlsplit(opened.location or "")
        if (
            opened.ajax != "redirect"
            or target.path != DETAIL_PATH
            or re.fullmatch(r"cid=\d{1,12}", target.query) is None
            or target.hostname not in {None, _HOST}
        ):
            raise InvalidStudyPlanPage("unexpected_plan_redirect")
        detail_response = http.get(f"{DETAIL_PATH}?{target.query}")
        if detail_response.path != DETAIL_PATH:
            raise InvalidStudyPlanPage("unexpected_plan_redirect")
        detail = parse_plan_detail(detail_response.text)
        if detail.state.lower() != reference.kind:
            raise InvalidStudyPlanPage("unexpected_plan_state")
        fields = dict(detail.fields)
        semesters: list[dict[str, object]] = []
        for panel in detail.panels:
            page = detail.page
            if not panel.expanded:
                partial = self._ajax(http, fields, panel.parameters)
                page = _Page(partial)
            semesters.append(
                {**panel.header, "activities": parse_semester_activities(page, panel.index)}
            )
        warnings: list[dict[str, object]] = []
        if detail.inconsistencies != 0:
            partial = self._ajax(http, fields, {f"{_FORM}:abaInc": f"{_FORM}:abaInc"})
            warnings = parse_inconsistencies(_Page(partial), detail.inconsistencies)
        return {
            "kind": reference.kind,
            "createdAt": reference.created_at,
            "semesters": semesters,
            "warnings": warnings,
        }

    @staticmethod
    def _ajax(http: _Http, fields: dict[str, str], parameters: Mapping[str, str]) -> str:
        response = http.post(DETAIL_PATH, {**fields, "AJAXREQUEST": "_viewRoot", **parameters})
        if response.path != DETAIL_PATH or response.ajax != "true":
            raise InvalidStudyPlanPage("unexpected_partial_response")
        view_state = _new_view_state(response.text)
        if view_state is not None:
            fields["javax.faces.ViewState"] = view_state
        return response.text


class _Store(Protocol):
    def patch_user_document(self, *segments: str, fields: Mapping[str, Any]) -> dict[str, Any]: ...


class StudyPlanRepository:
    """``users/{uid}/studyPlan/current``: one bounded JSON snapshot per user."""

    def __init__(self, store: _Store) -> None:
        self._store = store

    def save(self, snapshot: Mapping[str, object], *, captured_at: str) -> None:
        payload = json.dumps(snapshot, ensure_ascii=False, separators=(",", ":"))
        if len(payload) > MAX_PLAN_JSON_CHARS:
            raise InvalidStudyPlanPage("snapshot_oversized")
        self._store.patch_user_document(
            "studyPlan",
            "current",
            fields={
                "schemaVersion": {"integerValue": "1"},
                "capturedAt": {"timestampValue": captured_at},
                "planJson": {"stringValue": payload},
            },
        )


class _Repository(Protocol):
    def save(self, snapshot: Mapping[str, object], *, captured_at: str) -> None: ...


class _Client(Protocol):
    requests: int
    response_bytes: int

    def fetch(self, token: str) -> list[dict[str, object]]: ...


_MAX_ATTEMPTS = 2
_RETRY_WITHIN_SECONDS = 30


class SigaStudyPlanSync:
    """Best-effort capture on the SIGA refresh path; never raises."""

    def __init__(
        self,
        client: _Client,
        repository: _Repository,
        *,
        telemetry: Telemetry | None = None,
        clock: Callable[[], float] = perf_counter,
    ) -> None:
        self._client = client
        self._repository = repository
        self._telemetry = telemetry
        self._clock = clock

    def capture(
        self, token: str, enrollments: Iterable[Mapping[str, object]], *, captured_at: str
    ) -> bool:
        started = self._clock()
        outcome = "failed"
        reason = ""
        status: int | None = None
        plans: list[dict[str, object]] = []
        attempts = 0
        requests = 0
        response_bytes = 0
        try:
            while True:
                attempts += 1
                try:
                    plans = self._client.fetch(token)
                    break
                except StudyPlanUnavailable as error:
                    # SIGA shares its host with the Diário reports generated in
                    # the same sync; one stalled request is retried once while
                    # there is time left, never a rejected session.
                    if (
                        error.reason != "timeout"
                        or attempts >= _MAX_ATTEMPTS
                        or self._clock() - started > _RETRY_WITHIN_SECONDS
                    ):
                        raise
                finally:
                    requests += self._client.requests
                    response_bytes += self._client.response_bytes
            self._repository.save(
                {
                    "schemaVersion": 1,
                    "source": "siga",
                    "capturedAt": captured_at,
                    "enrollment": _enrollment(enrollments),
                    "plans": plans,
                },
                captured_at=captured_at,
            )
            outcome = "succeeded"
            return True
        except StudyPlanUnavailable as error:
            reason = error.reason
            status = error.upstream_status
            return False
        except InvalidStudyPlanPage as error:
            outcome = "parse_error"
            reason = error.reason
            return False
        except Exception as error:  # noqa: BLE001 - the sync must never fail here
            reason = type(error).__name__
            return False
        finally:
            semesters = [s for p in plans for s in _list(p.get("semesters"))]
            _emit(
                self._telemetry,
                "siga_study_plan_completed",
                {
                    "host": _HOST,
                    "paths": [LIST_PATH, DETAIL_PATH],
                    "outcome": outcome,
                    "reason": reason,
                    "status_code": status,
                    "duration_ms": round((self._clock() - started) * 1_000, 3),
                    "request_count": requests,
                    "response_bytes": response_bytes,
                    "attempts": attempts,
                    "plan_count": len(plans),
                    "semester_count": len(semesters),
                    "activity_count": sum(len(_list(s.get("activities"))) for s in semesters),
                    "warning_count": sum(len(_list(p.get("warnings"))) for p in plans),
                },
            )


def _list(value: object) -> list[Any]:
    return value if isinstance(value, list) else []


def _enrollment(values: Iterable[Mapping[str, object]]) -> dict[str, object]:
    enrollments = list(values)
    courses = [
        {"code": item["code"], "name": item["name"], "workload": item["workload"]}
        for item in enrollments
    ]
    terms = {str(item["term"]) for item in enrollments}
    return {"term": next(iter(terms)) if len(terms) == 1 else None, "courses": courses}
