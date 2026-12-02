"""Read the student's SIGA study plans (plano de estudos), strictly read only.

SIGA study-plan JSON web services (WsPlanosDeEstudos, WsPlanoDetalhes),
authorized by UFMG/DTI per Edu's in-thread statement 2026-12-01; read-only,
student's own data via the LtpaToken2 session we hold.

Two GET requests on one LTPA session (host ``sistemas.ufmg.br``):

1. ``GET /siga-ws/seam/resource/rest/WsPlanosDeEstudos?numeroRegistro={registro}``
   -- the plan list (``id``, ``estado``, ``dataDeCriacao``); the ``semestres``
   and ``inconsistencias`` arrays are empty here.
2. ``GET /siga-ws/seam/resource/rest/WsPlanoDetalhes?idPlano={id}`` -- the same
   plan object, now filled with ``semestres`` and ``inconsistencias``.

Only the current ("Vigente") plan is read.  The ``idPlano`` parameter is
ignored by SIGA (every id returns the current plan, verified live 2026-12-01),
so the simulated plan is unreachable over JSON; by Edu's decision we read the
Vigente plan alone and skip the others entirely.

Both services answer ISO-8859-1 (latin-1) JSON, like ``WsMatriculas``.  The API
is GET only and :class:`_Http` sends nothing else -- that is the read-only
enforcement (there is no command surface to refuse).  The response is parsed
defensively: a malformed plan is skipped, every list is bounded, and a
malformed whole response raises so the previous snapshot is kept.  Telemetry
carries counts and durations only -- never a grade, a name or the registration
number (the logged path is the service path, never the ``numeroRegistro`` or
``idPlano`` query).
"""

import json
import re
from collections.abc import Callable, Iterable, Mapping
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
LIST_PATH = "/siga-ws/seam/resource/rest/WsPlanosDeEstudos"
DETAIL_PATH = "/siga-ws/seam/resource/rest/WsPlanoDetalhes"
_MAX_RESPONSE_BYTES = 2_000_000
_MAX_PLANS = 30
_MAX_SEMESTERS = 24
_MAX_ACTIVITIES = 80
_MAX_WARNINGS = 60
MAX_PLAN_JSON_CHARS = 500_000
_REGISTRO = re.compile(r"[0-9]{1,20}")
# SIGA plan codes may carry a curriculum prefix ("DIG-DCC205"); disciplines use
# the bare code ("DCC205"), so the prefix is stripped to the stored format.
_PREFIX = re.compile(r"^[A-Z]{2,4}-(?=[A-Z]{2,4}[0-9])")
_CODE = re.compile(r"[A-Z0-9][A-Z0-9._/-]{0,31}")
_TERM = re.compile(r"([0-9]{4})-?([12])")
_ZERO = re.compile(r"0+(?:[.,]0+)?")
_HEADERS = {"User-Agent": "Mozilla/5.0 (FrequenciaUFMG study plan reader)"}


class StudyPlanUnavailable(Exception):
    """SIGA could not be read (session, transport or HTTP failure)."""

    def __init__(self, reason: str, *, upstream_status: int | None = None) -> None:
        super().__init__("SIGA study plan unavailable")
        self.reason = reason
        self.upstream_status = upstream_status


class InvalidStudyPlanPage(Exception):
    """SIGA answered outside the bounded JSON contract."""

    def __init__(self, reason: str) -> None:
        super().__init__("invalid SIGA study plan response")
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


class _Http:
    """One GET-only LTPA session, bounded by a request budget and a byte cap."""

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

    def get_json(self, path: str, query: Mapping[str, str]) -> object:
        """GET ``path?query`` and decode latin-1 JSON; ``query`` stays out of logs."""

        if self._clock() >= self._deadline:
            raise StudyPlanUnavailable("deadline_exceeded")
        self.requests += 1
        started = self._clock()
        outcome, reason, status, size = "failed", "", None, 0
        try:
            raw = self._exchange(path, query)
            size = len(raw)
            self.response_bytes += size
            if size > _MAX_RESPONSE_BYTES:
                raise InvalidStudyPlanPage("response_oversized")
            payload = _decode(raw)
            outcome = "succeeded"
            return payload
        except StudyPlanUnavailable as error:
            reason, status = error.reason, error.upstream_status
            raise
        except InvalidStudyPlanPage as error:
            outcome, reason = "parse_error", error.reason
            raise
        finally:
            # One line per request; the path is the service path, never the
            # numeroRegistro/idPlano query value.
            _emit(
                self._telemetry,
                "siga_http_request_completed",
                {
                    "host": _HOST,
                    "path": path,
                    "method": "GET",
                    "outcome": outcome,
                    "reason": reason,
                    "status_code": status,
                    "duration_ms": round((self._clock() - started) * 1_000, 3),
                    "response_bytes": size,
                    "consumer": "siga_study_plan",
                },
            )

    def _exchange(self, path: str, query: Mapping[str, str]) -> bytes:
        request = Request(f"{_BASE}{path}?{urlencode(query)}", headers=_HEADERS, method="GET")
        try:
            with self._opener.open(request, timeout=self._timeout) as response:
                raw: bytes = response.read(_MAX_RESPONSE_BYTES + 1)
                final = urlsplit(response.geturl())
        except HTTPError as error:
            raise StudyPlanUnavailable("http_error", upstream_status=error.code) from None
        except OSError as error:
            raise StudyPlanUnavailable(_transport_reason(error)) from None
        if final.scheme != "https" or final.hostname != _HOST:
            raise InvalidStudyPlanPage("unexpected_host")
        if "/idp/" in final.path:
            raise StudyPlanUnavailable("reauthentication_required")
        return raw


def _decode(raw: bytes) -> object:
    try:
        return json.loads(raw.decode("iso-8859-1"))
    except json.JSONDecodeError:
        raise InvalidStudyPlanPage("undecodable_response") from None


class _PlanRef:
    __slots__ = ("kind", "plan_id", "created_at")

    def __init__(self, kind: str, plan_id: str, created_at: str | None) -> None:
        self.kind = kind
        self.plan_id = plan_id
        self.created_at = created_at


class SigaStudyPlanClient:
    """Read the current ("Vigente") study plan only, never changing it."""

    def __init__(
        self,
        *,
        opener_factory: Callable[[CookieJar], _Opener] = default_opener,
        timeout_seconds: float = 20,
        budget_seconds: float = 40,
        clock: Callable[[], float] = monotonic,
        telemetry: Telemetry | None = None,
    ) -> None:
        if not 1 <= timeout_seconds <= 20 or not 5 <= budget_seconds <= 90:
            raise ValueError("invalid SIGA study plan limits")
        self._factory = opener_factory
        self._timeout = timeout_seconds
        self._budget = budget_seconds
        self._clock = clock
        self._telemetry = telemetry
        self.requests = 0
        self.response_bytes = 0

    def fetch(self, token: str, *, registros: Iterable[str]) -> list[dict[str, object]]:
        """List plans for each registration, then read the current one in full."""

        http = _Http(
            self._factory(ltpa_jar(token)),
            timeout=self._timeout,
            deadline=self._clock() + self._budget,
            clock=self._clock,
            telemetry=self._telemetry,
        )
        try:
            return self._fetch(http, registros)
        finally:
            self.requests = http.requests
            self.response_bytes = http.response_bytes

    def _fetch(self, http: _Http, registros: Iterable[str]) -> list[dict[str, object]]:
        unique: list[str] = []
        for registro in registros:
            if (
                isinstance(registro, str)
                and _REGISTRO.fullmatch(registro)
                and registro not in unique
            ):
                unique.append(registro)
        if not unique:
            raise StudyPlanUnavailable("no_registro")
        references: list[_PlanRef] = []
        seen: set[str] = set()
        for registro in unique:
            payload = http.get_json(LIST_PATH, {"numeroRegistro": registro})
            for reference in _parse_plan_list(payload):
                if reference.plan_id not in seen:
                    seen.add(reference.plan_id)
                    references.append(reference)
        plans: list[dict[str, object]] = []
        for reference in _select(references):
            payload = http.get_json(DETAIL_PATH, {"idPlano": reference.plan_id})
            plan = _parse_plan_detail(payload, reference)
            if plan is not None:
                plans.append(plan)
        return plans


def _select(references: list[_PlanRef]) -> list[_PlanRef]:
    """Only the current ("Vigente") plan; the simulated plan is unreachable."""

    for reference in references:
        if reference.kind == "vigente":
            return [reference]
    return []


def _parse_plan_list(payload: object) -> list[_PlanRef]:
    if not isinstance(payload, dict):
        raise InvalidStudyPlanPage("unexpected_payload")
    lista = payload.get("listaObj")
    if not isinstance(lista, list) or len(lista) > _MAX_PLANS:
        raise InvalidStudyPlanPage("unexpected_plan_list")
    references: list[_PlanRef] = []
    for raw in lista:
        reference = _plan_reference(raw)
        if reference is not None:
            references.append(reference)
    return references


def _plan_reference(raw: object) -> _PlanRef | None:
    if not isinstance(raw, dict):
        return None
    kind = _kind(raw.get("estado"))
    plan_id = _plan_id(raw.get("id"))
    if kind is None or plan_id is None:
        return None
    return _PlanRef(kind, plan_id, _text(raw.get("dataDeCriacao"), 40))


def _parse_plan_detail(payload: object, reference: _PlanRef) -> dict[str, object] | None:
    obj = _detail_object(payload)
    # The detail must still read as the current plan (idPlano is ignored by
    # SIGA, so this guards against the list and detail disagreeing).
    if _kind(obj.get("estado")) != "vigente":
        return None
    return {
        "createdAt": reference.created_at,
        "semesters": _semesters(obj.get("semestres")),
        "warnings": _warnings(obj.get("inconsistencias")),
    }


def _detail_object(payload: object) -> dict[str, object]:
    if not isinstance(payload, dict):
        raise InvalidStudyPlanPage("unexpected_payload")
    lista = payload.get("listaObj")
    if isinstance(lista, list):
        if not lista or not isinstance(lista[0], dict):
            raise InvalidStudyPlanPage("unexpected_plan_detail")
        return lista[0]
    return payload


def _semesters(value: object) -> list[dict[str, object]]:
    if not isinstance(value, list):
        return []
    semesters: list[dict[str, object]] = []
    for raw in value[:_MAX_SEMESTERS]:
        semester = _semester(raw)
        if semester is not None:
            semesters.append(semester)
    return semesters


def _semester(raw: object) -> dict[str, object] | None:
    if not isinstance(raw, dict):
        return None
    term = _term(raw.get("semestre"))
    if term is None:
        return None
    return {
        "term": term,
        "workload": _workload(raw.get("cargaHorariaTotal")),
        "globalGrade": _decimal(raw.get("rsgOuNsg")),
        "situacao": _text(raw.get("situacao"), 80),
        "activities": _activities(raw.get("atividades")),
    }


def _activities(value: object) -> list[dict[str, object]]:
    if not isinstance(value, list):
        return []
    activities: list[dict[str, object]] = []
    for raw in value[:_MAX_ACTIVITIES]:
        activity = _activity(raw)
        if activity is not None:
            activities.append(activity)
    return activities


def _activity(raw: object) -> dict[str, object] | None:
    if not isinstance(raw, dict):
        return None
    code = _code(raw.get("codigo"))
    title = _text(raw.get("nome"), 200)
    if code is None or title is None:
        return None
    return {
        "code": code,
        "title": title,
        "workload": _workload(raw.get("cargaHoraria")),
        "group": _text(raw.get("grupoDeAtividades"), 200),
        "grade": _grade(raw.get("nota")),
        "attendance": _text(raw.get("frequencia"), 40),
        "status": _text(raw.get("situacao"), 80),
        "conceito": _text(raw.get("conceito"), 40),
    }


def _warnings(value: object) -> list[dict[str, object]]:
    if not isinstance(value, list):
        return []
    warnings: list[dict[str, object]] = []
    for raw in value[:_MAX_WARNINGS]:
        warning = _warning(raw)
        if warning is not None:
            warnings.append(warning)
    return warnings


def _warning(raw: object) -> dict[str, object] | None:
    if not isinstance(raw, dict):
        return None
    term = _term(raw.get("semestre"))
    description = _text(raw.get("descricao"), 1000)
    detected = _text(raw.get("dataDeDeteccao"), 40)
    if term is None or description is None or detected is None:
        return None
    return {"term": term, "description": description, "detectedAt": detected}


def _code(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    normalized = _PREFIX.sub("", value.strip().upper())
    return normalized if _CODE.fullmatch(normalized) else None


def _kind(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    normalized = value.strip().lower()
    return normalized if normalized in {"vigente", "simulado"} else None


def _plan_id(value: object) -> str | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int) and value >= 0:
        return str(value)
    if isinstance(value, str) and value.strip().isdigit() and len(value.strip()) <= 12:
        return value.strip()
    return None


def _term(value: object) -> str | None:
    # SIGA may write the semester as "20262", "2026-2" or "2026/1"; normalize
    # all of them to the "YYYY-S" the rest of the snapshot uses.
    if isinstance(value, bool) or not isinstance(value, int | str):
        return None
    match = _TERM.fullmatch(str(value).strip().replace("/", "-"))
    return f"{match.group(1)}-{match.group(2)}" if match else None


def _workload(value: object) -> dict[str, object]:
    return {"min": _non_negative_int(value), "max": None}


def _non_negative_int(value: object) -> int:
    if isinstance(value, bool):
        return 0
    if isinstance(value, int) and 0 <= value <= 100_000:
        return value
    if isinstance(value, str) and value.strip().isdigit():
        number = int(value.strip())
        return number if number <= 100_000 else 0
    return 0


def _decimal(value: object) -> str | None:
    """SIGA shows grades as comma decimals; keep strings as given, format numbers."""

    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        return str(value).replace(".", ",")[:40]
    if isinstance(value, str):
        stripped = value.strip()
        return stripped[:40] if stripped and stripped != "-" else None
    return None


def _grade(value: object) -> str | None:
    text = _decimal(value)
    return None if text is None or _ZERO.fullmatch(text.replace(",", ".")) else text


def _text(value: object, limit: int) -> str | None:
    if not isinstance(value, str):
        return None
    stripped = " ".join(value.split())
    return stripped[:limit] if stripped else None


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

    def fetch(self, token: str, *, registros: Iterable[str]) -> list[dict[str, object]]: ...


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
        called = False
        try:
            enrolled = list(enrollments)
            registros = _registros(enrolled)
            if not registros:
                outcome, reason = "skipped", "no_registro"
                return False
            called = True
            plans = self._client.fetch(token, registros=registros)
            if not plans:
                # No current plan (or none SIGA would hand us): keep the last
                # snapshot rather than overwriting it with an empty one.
                outcome, reason = "skipped", "no_vigente_plan"
                return False
            self._repository.save(
                {
                    "schemaVersion": 1,
                    "source": "siga",
                    "capturedAt": captured_at,
                    "enrollment": _enrollment(enrolled),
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
                    "request_count": self._client.requests if called else 0,
                    "response_bytes": self._client.response_bytes if called else 0,
                    "plan_count": len(plans),
                    "semester_count": len(semesters),
                    "activity_count": sum(len(_list(s.get("activities"))) for s in semesters),
                    "warning_count": sum(len(_list(p.get("warnings"))) for p in plans),
                },
            )


def _registros(enrollments: list[Mapping[str, object]]) -> list[str]:
    registros: list[str] = []
    for enrollment in enrollments:
        value = enrollment.get("numero_do_registro")
        if isinstance(value, str) and _REGISTRO.fullmatch(value) and value not in registros:
            registros.append(value)
    return registros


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
