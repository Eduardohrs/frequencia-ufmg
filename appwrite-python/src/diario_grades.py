"""Read the student's per-assessment grades from the Diário de Classe mobile API.

Diário de Classe mobile API, authorized by UFMG/DTI per Edu's in-thread
statement on 2026-12-01; the app reads the student's own grades with their own
SSO (LtpaToken2) session. Read-only (GET only).

Two GET requests on one LTPA session (both on host ``sistemas.ufmg.br``):

1. ``GET /academicopos-ws/jaxrs/diarioaluno/WsDiarioAluno`` -- the handshake
   that sets the ``JSESSIONID`` cookie and 303-redirects onward (followed).
2. ``GET /diario/jaxrs/diariomobile/{registro}/notaFrequencia`` -- the
   per-assessment grades for one student registration, returned as ISO-8859-1
   (UTF-8) encoded JSON.

The API is GET only and :class:`_Http` sends nothing else.  The response is
parsed defensively: a malformed course is skipped, while a malformed whole
response raises so the previous snapshot is kept.  Telemetry carries counts and
durations only -- never a grade, a name or the registration number (the logged
path is the literal ``{registro}`` template, not the real value).
"""

import json
import re
from collections.abc import Callable, Iterable
from datetime import datetime
from http.cookiejar import CookieJar
from time import monotonic
from typing import Any, Protocol
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import Request

from siga_study_plan import default_opener, ltpa_jar
from sync_timing import Telemetry, _emit
from ufmg_course_import import _transport_reason

_HOST = "sistemas.ufmg.br"
_BASE = f"https://{_HOST}"
HANDSHAKE_PATH = "/academicopos-ws/jaxrs/diarioaluno/WsDiarioAluno"
NOTA_PATH = "/diario/jaxrs/diariomobile/{registro}/notaFrequencia"
_MAX_RESPONSE_BYTES = 2_000_000
_MAX_COURSES = 60
_MAX_ASSESSMENTS = 40
_REGISTRO = re.compile(r"[0-9]{1,20}")
_CODE = re.compile(r"[A-Z0-9][A-Z0-9._/-]{0,31}")
# SIGA plan codes may carry a curriculum prefix ("DIG-ELE065"); the Diário uses
# the bare code, so both sides are normalized the same way before matching.
_PREFIX = re.compile(r"^[A-Z]{2,4}-(?=[A-Z]{2,4}[0-9])")
_PERIOD = re.compile(r"(20[2-9][0-9])([12])")
_HEADERS = {"User-Agent": "Mozilla/5.0 (FrequenciaUFMG diario reader)"}


class DiarioUnavailable(Exception):
    """The Diário could not be read (session, transport or HTTP failure)."""

    def __init__(self, reason: str, *, upstream_status: int | None = None) -> None:
        super().__init__("Diário de Classe unavailable")
        self.reason = reason
        self.upstream_status = upstream_status


class InvalidDiarioResponse(Exception):
    """The Diário answered outside the bounded JSON contract proven live."""

    def __init__(self, reason: str) -> None:
        super().__init__("invalid Diário de Classe response")
        self.reason = reason


class _Opener(Protocol):
    def open(self, request: Request, *, timeout: float) -> Any: ...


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

    def get(self, target: str, *, label: str) -> bytes:
        """GET ``target``; ``label`` is the registro-free path written to logs."""

        if self._clock() >= self._deadline:
            raise DiarioUnavailable("deadline_exceeded")
        self.requests += 1
        started = self._clock()
        outcome, reason, status, size = "failed", "", None, 0
        try:
            raw = self._exchange(Request(_BASE + target, headers=_HEADERS, method="GET"))
            size = len(raw)
            self.response_bytes += size
            if size > _MAX_RESPONSE_BYTES:
                raise InvalidDiarioResponse("response_oversized")
            outcome = "succeeded"
            return raw
        except DiarioUnavailable as error:
            reason, status = error.reason, error.upstream_status
            raise
        except InvalidDiarioResponse as error:
            outcome, reason = "parse_error", error.reason
            raise
        finally:
            # One line per request; the path is the template, never the registro.
            _emit(
                self._telemetry,
                "diario_http_request_completed",
                {
                    "host": _HOST,
                    "path": label,
                    "method": "GET",
                    "outcome": outcome,
                    "reason": reason,
                    "status_code": status,
                    "duration_ms": round((self._clock() - started) * 1_000, 3),
                    "response_bytes": size,
                    "consumer": "diario_grades",
                },
            )

    def _exchange(self, request: Request) -> bytes:
        try:
            with self._opener.open(request, timeout=self._timeout) as response:
                raw: bytes = response.read(_MAX_RESPONSE_BYTES + 1)
                final = urlsplit(response.geturl())
        except HTTPError as error:
            raise DiarioUnavailable("http_error", upstream_status=error.code) from None
        except OSError as error:
            raise DiarioUnavailable(_transport_reason(error)) from None
        if final.scheme != "https" or final.hostname != _HOST:
            raise InvalidDiarioResponse("unexpected_host")
        if "/idp/" in final.path:
            raise DiarioUnavailable("reauthentication_required")
        return raw


class DiarioGradesClient:
    """Read one student's per-assessment grades, never changing anything."""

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
            raise ValueError("invalid Diário limits")
        self._factory = opener_factory
        self._timeout = timeout_seconds
        self._budget = budget_seconds
        self._clock = clock
        self._telemetry = telemetry
        self.requests = 0
        self.response_bytes = 0

    def fetch(self, token: str, *, registros: Iterable[str]) -> list[dict[str, object]]:
        """Handshake once, then read ``notaFrequencia`` for each registration."""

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
            raise DiarioUnavailable("no_registro")
        # The handshake sets JSESSIONID (kept by the shared cookie jar) and the
        # body is irrelevant; a rejected session raises before any data read.
        http.get(HANDSHAKE_PATH, label=HANDSHAKE_PATH)
        merged: dict[tuple[str, str], dict[str, object]] = {}
        for registro in unique:
            payload = _decode(http.get(NOTA_PATH.format(registro=registro), label=NOTA_PATH))
            for course in _parse_courses(payload):
                merged.setdefault((str(course["code"]), str(course["term"])), course)
        return list(merged.values())


def _decode(raw: bytes) -> object:
    # The Diário/academicopos JAX-RS API serves UTF-8 (unlike the latin-1
    # siga-ws REST services), so accented names like "Avaliação" must be read
    # as UTF-8; latin-1 is a lenient fallback that never raises on byte values.
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        text = raw.decode("iso-8859-1")  # lenient fallback; maps every byte
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        raise InvalidDiarioResponse("undecodable_response") from None


def _parse_courses(payload: object) -> list[dict[str, object]]:
    if not isinstance(payload, dict):
        raise InvalidDiarioResponse("unexpected_payload")
    lista = payload.get("listaObj")
    if not isinstance(lista, list) or len(lista) > _MAX_COURSES:
        raise InvalidDiarioResponse("unexpected_course_list")
    courses: list[dict[str, object]] = []
    for raw in lista:
        course = _parse_course(raw)
        if course is not None:
            courses.append(course)
    return courses


def _parse_course(raw: object) -> dict[str, object] | None:
    if not isinstance(raw, dict):
        return None
    turma = raw.get("turmaTO")
    if not isinstance(turma, dict):
        return None
    code = _code(turma.get("codigoAtividade"))
    term = _term(turma.get("codigoPeriodo"))
    if code is None or term is None:
        return None
    assessments = _assessments(raw.get("colecaoNotaAvaliacao"))
    if assessments is None:
        return None
    return {
        "code": code,
        "term": term,
        "assessments": assessments,
        "final_situation": _situation(raw.get("situacaoFinalAtividade")),
        "total_faltas": _non_negative_int(raw.get("numeroTotalFaltas")),
        # Despite the field name "percentualFrequencia", UFMG returns the
        # fraction of course hours missed (numeroTotalFaltas / cargaHoraria),
        # a 0-1 absence ratio; UFMG fails a student at >= 0.25.
        "absence_fraction": _absence_fraction(raw.get("percentualFrequencia")),
        "grade_public": turma.get("indicadorNotaFinalPublica") == "S",
        "assessment_public": turma.get("indicadorAvaliacaoPublica") == "S",
    }


def _assessments(raw: object) -> list[dict[str, object]] | None:
    if not isinstance(raw, list):
        return []
    if len(raw) > _MAX_ASSESSMENTS:
        return None
    result: list[dict[str, object]] = []
    seen: set[str] = set()
    for item in raw:
        parsed = _assessment(item)
        if parsed is None:
            continue
        key, assessment = parsed
        if key in seen:
            continue
        seen.add(key)
        result.append(assessment)
    return result


def _assessment(item: object) -> tuple[str, dict[str, object]] | None:
    if not isinstance(item, dict):
        return None
    avaliacao = item.get("avaliacaoTO")
    if not isinstance(avaliacao, dict):
        return None
    codigo = item.get("codigoAvaliacao")
    if isinstance(codigo, bool) or not isinstance(codigo, int | str):
        return None
    name = _text(avaliacao.get("nome"), 200)
    if name is None:
        return None
    order = avaliacao.get("numeroOrdem")
    tipo = avaliacao.get("tipoAvaliacao")
    return str(codigo), {
        "order": order if not isinstance(order, bool) and isinstance(order, int) else None,
        "name": name,
        "date_iso": _date(avaliacao.get("dataHora")),
        "max_value": _number(avaliacao.get("valor")),
        "weight": _number(avaliacao.get("peso")),
        "type": _text(tipo.get("descricao"), 100) if isinstance(tipo, dict) else None,
        "grade": _grade(item.get("nota")),
        "public": _indicator(avaliacao.get("indicadorPublica")),
    }


def _situation(value: object) -> dict[str, object] | None:
    if not isinstance(value, dict):
        return None
    code = value.get("codigo")
    code_text = str(code) if not isinstance(code, bool) and isinstance(code, int | str) else None
    description = _text(value.get("descricao"), 100)
    if code_text is None and description is None:
        return None
    return {"code": code_text, "description": description}


def normalize_code(value: object) -> str | None:
    """Bare, upper-cased course code, or ``None`` when it is not a valid code."""

    if not isinstance(value, str):
        return None
    normalized = _PREFIX.sub("", value.strip().upper())
    return normalized if _CODE.fullmatch(normalized) else None


def _code(value: object) -> str | None:
    return normalize_code(value)


def _term(value: object) -> str | None:
    if isinstance(value, bool) or not isinstance(value, int | str):
        return None
    match = _PERIOD.fullmatch(str(value).strip())
    return f"{match.group(1)}-{match.group(2)}" if match else None


def _date(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text or len(text) > 40:
        return None
    for fmt in ("%d/%m/%Y %H:%M:%S", "%d/%m/%Y %H:%M", "%d/%m/%Y"):
        try:
            return datetime.strptime(text, fmt).isoformat()
        except ValueError:
            continue
    try:
        return datetime.fromisoformat(text).isoformat()
    except ValueError:
        return None


def _grade(value: object) -> float | None:
    if isinstance(value, bool) or not isinstance(value, int | float):
        return None
    return float(value) if -1_000 <= value <= 1_000 else None


def _number(value: object) -> float | None:
    if isinstance(value, bool) or not isinstance(value, int | float):
        return None
    return float(value) if 0 <= value <= 1_000_000 else None


def _absence_fraction(value: object) -> float | None:
    # The raw UFMG value is a 0-1 fraction of course hours missed; keep it raw.
    if isinstance(value, bool) or not isinstance(value, int | float):
        return None
    return float(value) if 0 <= value <= 1 else None


def _non_negative_int(value: object) -> int | None:
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    return value if 0 <= value <= 100_000 else None


def _text(value: object, limit: int) -> str | None:
    if not isinstance(value, str):
        return None
    stripped = " ".join(value.split())
    return stripped[:limit] if stripped else None


def _indicator(value: object) -> bool:
    if isinstance(value, bool):
        return value
    return value == "S"
