"""Class offers from the SIGA offer-map service, with change detection.

Live contract, read with a student session on 2026-12-03 (read-only):

1. ``GET /siga-ws/seam/resource/rest/WsRelatorioMapaDeOfertaRestDTO`` returns
   latin-1 JSON ``{listaObj: [{cursos, ofertantes,
   semestresLetivosDeReferencia, tiposDeRelatorio}]}``; every entry is
   ``{descricao, codigo}`` and semesters are ``2027/1``.
2. ``GET .../{tipo}-{codigo}-{20271}/pdf`` returns the offer map: tipo 3 by
   course, tipo 2 by department. A report with nothing published is a blank
   one-page PDF. Large maps took up to ~20 s to generate.

Without a valid LtpaToken2 both redirect to ``/idp/``. The app chooses which
reports to follow (``users/{uid}/classOffers/preferences``); this module keeps
one snapshot of them in ``users/{uid}/classOffers/current`` together with the
recent changes, which the app filters according to the user's alert settings.
Only GET requests are ever sent: nothing is enrolled or requested.
"""

import hashlib
import json
import re
from collections.abc import Callable, Mapping
from datetime import UTC, datetime, timedelta
from http.cookiejar import CookieJar
from time import perf_counter
from typing import Any, Protocol
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import Request

from firestore_rest import FirestoreNotFound
from siga_offer_map import InvalidOfferMap, parse_offer_map
from siga_study_plan import default_opener, ltpa_jar
from sync_timing import Telemetry, _emit
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSession

_HOST = "sistemas.ufmg.br"
SERVICE_PATH = "/siga-ws/seam/resource/rest/WsRelatorioMapaDeOfertaRestDTO"
_HEADERS = {"User-Agent": "Mozilla/5.0 (FrequenciaUFMG class offer reader)"}
_MAX_RESPONSE_BYTES = 2_000_000
_REPORT_TYPES = {"department": "2", "course": "3"}
_REPORT_CODE = re.compile(r"\d{4,5}")
_TERM = re.compile(r"(20\d{2})/([12])")
MAX_FOLLOWS = 8
MAX_CHANGES = 200
MAX_SNAPSHOT_CHARS = 700_000
# The function is called synchronously and cut off at 30 s.
BUDGET_SECONDS = 22.0
_MIN_FETCH_SECONDS = 4.0
INTERVAL = timedelta(hours=11)
ENROLLMENT_INTERVAL = timedelta(hours=3)
FORCED_INTERVAL = timedelta(minutes=2)
_ENROLLMENT_MONTHS = {1, 2, 7, 8}
_COLLECTION = "classOffers"
_SNAPSHOT = "current"
_PREFERENCES = "preferences"


class OffersUnavailable(Exception):
    """SIGA could not be read (transport or HTTP failure)."""

    def __init__(self, reason: str, *, upstream_status: int | None = None) -> None:
        super().__init__(reason)
        self.reason = reason
        self.upstream_status = upstream_status


class InvalidOffers(Exception):
    """SIGA answered with something this reader does not understand."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


class _Opener(Protocol):
    def open(self, request: Request, *, timeout: float) -> Any: ...


class SigaOfferClient:
    """GET-only reader of the offer-map service."""

    def __init__(
        self,
        opener_factory: Callable[[CookieJar], _Opener] = default_opener,
        *,
        telemetry: Telemetry | None = None,
        clock: Callable[[], float] = perf_counter,
    ) -> None:
        self._opener_factory = opener_factory
        self._telemetry = telemetry
        self._clock = clock

    def catalog(self, token: str, *, timeout: float) -> dict[str, Any]:
        raw = self._get(token, SERVICE_PATH, timeout=timeout)
        try:
            body = json.loads(raw.decode("iso-8859-1"))["listaObj"][0]
            terms = sorted(
                {
                    item["codigo"]
                    for item in body["semestresLetivosDeReferencia"]
                    if _TERM.fullmatch(item["codigo"])
                }
            )
            catalog = {
                "terms": terms,
                "courses": _entries(body["cursos"]),
                "departments": _entries(body["ofertantes"]),
            }
        except (ValueError, KeyError, IndexError, TypeError):
            raise InvalidOffers("catalog_unrecognized") from None
        if not terms or not catalog["courses"]:
            raise InvalidOffers("catalog_empty")
        return catalog

    def report(
        self, token: str, *, kind: str, code: str, term: str, timeout: float
    ) -> list[dict[str, Any]]:
        term_code = term.replace("/", "")
        path = f"{SERVICE_PATH}/{_REPORT_TYPES[kind]}-{code}-{term_code}/pdf"
        raw = self._get(token, path, timeout=timeout)
        try:
            return parse_offer_map(raw, term_code=term_code)
        except InvalidOfferMap as error:
            raise InvalidOffers(error.reason) from None

    def _get(self, token: str, path: str, *, timeout: float) -> bytes:
        started = self._clock()
        outcome, reason, status, size = "failed", "", None, 0
        try:
            opener = self._opener_factory(ltpa_jar(token))
            request = Request(f"https://{_HOST}{path}", headers=_HEADERS, method="GET")
            try:
                with opener.open(request, timeout=timeout) as response:
                    raw: bytes = response.read(_MAX_RESPONSE_BYTES + 1)
                    final = urlsplit(response.geturl())
            except HTTPError as error:
                status = error.code
                if error.code in (401, 403):
                    raise UFMGReauthenticationRequired("UFMG session rejected") from None
                raise OffersUnavailable("http_error", upstream_status=error.code) from None
            except TimeoutError:
                raise OffersUnavailable("timeout") from None
            except OSError:
                raise OffersUnavailable("transport_error") from None
            size = len(raw)
            if final.scheme != "https" or final.hostname != _HOST:
                raise InvalidOffers("unexpected_host")
            if "/idp/" in final.path:
                raise UFMGReauthenticationRequired("UFMG session rejected")
            if size > _MAX_RESPONSE_BYTES:
                raise InvalidOffers("response_oversized")
            outcome = "succeeded"
            return raw
        except (OffersUnavailable, InvalidOffers) as error:
            reason = error.reason
            raise
        except UFMGReauthenticationRequired:
            reason = "reauthentication_required"
            raise
        finally:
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
                    "consumer": "siga_offers",
                },
            )


def _entries(value: list[Any]) -> list[dict[str, str]]:
    entries = []
    for item in value[:600]:
        code = item["codigo"]
        name = " ".join(str(item["descricao"]).split())[:120]
        if isinstance(code, str) and _REPORT_CODE.fullmatch(code) and name:
            entries.append({"code": code, "name": name})
    return entries


class _Store(Protocol):
    def get_user_document(self, *segments: str) -> dict[str, Any]: ...

    def patch_user_document(
        self,
        *segments: str,
        fields: Mapping[str, Any],
        expected_update_time: str | None = None,
        create_only: bool = False,
    ) -> dict[str, Any]: ...


class OfferRepository:
    """The follow list (written by the app) and the snapshot (written here)."""

    def __init__(self, store: _Store) -> None:
        self._store = store

    def follows(self) -> list[dict[str, str]]:
        try:
            document = self._store.get_user_document(_COLLECTION, _PREFERENCES)
            raw = json.loads(document["fields"]["preferencesJson"]["stringValue"])
            entries = raw["follows"]
        except (FirestoreNotFound, KeyError, TypeError, ValueError):
            return []
        if not isinstance(entries, list):
            return []
        follows: dict[str, dict[str, str]] = {}
        for entry in entries:
            if not isinstance(entry, Mapping):
                continue
            kind, code = entry.get("kind"), entry.get("code")
            if kind in _REPORT_TYPES and isinstance(code, str) and _REPORT_CODE.fullmatch(code):
                follows.setdefault(f"{kind}:{code}", {"kind": str(kind), "code": code})
        return [{"key": key, **value} for key, value in follows.items()][:MAX_FOLLOWS]

    def read(self) -> tuple[dict[str, Any] | None, str | None]:
        """Return the stored snapshot and its update time (for safe replacement)."""

        try:
            document = self._store.get_user_document(_COLLECTION, _SNAPSHOT)
        except FirestoreNotFound:
            return None, None
        update_time = document.get("updateTime")
        try:
            snapshot = json.loads(document["fields"]["snapshotJson"]["stringValue"])
        except (KeyError, TypeError, ValueError):
            snapshot = None
        if not isinstance(snapshot, dict) or snapshot.get("schemaVersion") != 1:
            snapshot = None
        return snapshot, update_time

    def save(
        self, snapshot: Mapping[str, Any], *, captured_at: str, update_time: str | None
    ) -> None:
        payload = _dump(snapshot)
        if len(payload) > MAX_SNAPSHOT_CHARS:
            raise InvalidOffers("snapshot_oversized")
        self._store.patch_user_document(
            _COLLECTION,
            _SNAPSHOT,
            fields={
                "schemaVersion": {"integerValue": "1"},
                "capturedAt": {"timestampValue": captured_at},
                "snapshotJson": {"stringValue": payload},
            },
            expected_update_time=update_time,
            create_only=update_time is None,
        )


def _dump(value: object) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


class _Client(Protocol):
    def catalog(self, token: str, *, timeout: float) -> dict[str, Any]: ...

    def report(
        self, token: str, *, kind: str, code: str, term: str, timeout: float
    ) -> list[dict[str, Any]]: ...


class _Sessions(Protocol):
    def load(self, user_id: str, *, now: int) -> UFMGSession | None: ...


class OfferRefresh:
    """Read the stale followed reports, record what changed, keep the rest."""

    def __init__(
        self,
        sessions: _Sessions,
        client: _Client,
        repository: OfferRepository,
        *,
        telemetry: Telemetry | None = None,
        clock: Callable[[], float] = perf_counter,
    ) -> None:
        self._sessions = sessions
        self._client = client
        self._repository = repository
        self._telemetry = telemetry
        self._clock = clock

    def run(self, user_id: str, *, now: int, force: bool = False) -> dict[str, object]:
        """Refresh within the time budget; ``pending`` reports need another call."""

        started = self._clock()
        moment = datetime.fromtimestamp(now, UTC)
        follows = self._repository.follows()
        snapshot, update_time = self._repository.read()
        previous = snapshot or {}
        stored = {item["key"]: item for item in previous.get("reports", [])}
        interval = _interval(moment, force)
        catalog = previous.get("catalog")
        catalog_stale = catalog is None or _stale(previous.get("catalogAt"), moment, interval)
        term = None if catalog is None else catalog["terms"][-1]
        due = [
            item
            for item in follows
            if catalog_stale
            or item["key"] not in stored
            or stored[item["key"]].get("term") != term
            or _stale(stored[item["key"]].get("checkedAt"), moment, interval)
        ]
        unfollowed = set(stored) - {item["key"] for item in follows}
        if not catalog_stale and not due and not unfollowed:
            return _result("fresh", 0, 0, 0)

        token: str | None = None
        catalog_at = previous.get("catalogAt")
        if catalog_stale or due:
            session = self._sessions.load(user_id, now=now)
            if session is None:
                raise UFMGReauthenticationRequired("no UFMG session")
            token = session.token
        if catalog_stale:
            assert token is not None
            catalog = self._client.catalog(token, timeout=self._remaining(started))
            catalog_at = _iso(moment)
        assert catalog is not None
        term = str(catalog["terms"][-1])
        # A catalog refresh makes every report a candidate; only read stale ones.
        due = [
            item
            for item in follows
            if item["key"] not in stored
            or stored[item["key"]].get("term") != term
            or _stale(stored[item["key"]].get("checkedAt"), moment, interval)
        ]
        due.sort(key=lambda item: str(stored.get(item["key"], {}).get("attemptedAt", "")))

        reports = {item["key"]: stored[item["key"]] for item in follows if item["key"] in stored}
        changes: list[dict[str, Any]] = []
        pending = failed = 0
        rejected: UFMGReauthenticationRequired | None = None
        for index, item in enumerate(due):
            remaining = self._remaining(started)
            if index and remaining < _MIN_FETCH_SECONDS:
                pending += 1
                continue
            assert token is not None
            old = stored.get(item["key"])
            try:
                offers = self._client.report(
                    token,
                    kind=item["kind"],
                    code=item["code"],
                    term=term,
                    timeout=max(remaining, _MIN_FETCH_SECONDS),
                )
                if not offers and old and old.get("term") == term and old.get("offers"):
                    # A published map does not go back to blank; keep the last one.
                    raise InvalidOffers("report_became_blank")
            except UFMGReauthenticationRequired as error:
                # What was already read is saved before asking for a new login;
                # the remaining reports keep their last reading.
                rejected = error
                break
            except (OffersUnavailable, InvalidOffers) as error:
                failed += 1
                # Remembering the attempt moves a failing report to the back of
                # the queue, so it cannot starve the others.
                reports[item["key"]] = {
                    **(old or {**item, "name": _name(catalog, item)}),
                    "attemptedAt": _iso(moment),
                    "error": error.reason,
                }
                continue
            # Following a report for the first time is silent. Afterwards a new
            # term starts from nothing, so its first publication is announced.
            if old is not None and "offers" in old:
                before = old["offers"] if old.get("term") == term else []
                changes.extend(_changes(before, offers, item["key"], term, _iso(moment)))
            reports[item["key"]] = {
                "key": item["key"],
                "kind": item["kind"],
                "code": item["code"],
                "name": _name(catalog, item),
                "term": term,
                "checkedAt": _iso(moment),
                "attemptedAt": _iso(moment),
                "offers": offers,
            }

        history = _merge_changes(
            changes, previous.get("changes", []), term, {item["key"] for item in follows}
        )
        self._repository.save(
            {
                "schemaVersion": 1,
                "term": term,
                "catalogAt": catalog_at,
                "catalog": catalog,
                "reports": [reports[item["key"]] for item in follows if item["key"] in reports],
                "changes": history,
            },
            captured_at=_iso(moment),
            update_time=update_time,
        )
        if rejected is not None:
            raise rejected
        status = "refreshed" if follows else "no_follows"
        _emit(
            self._telemetry,
            "class_offers_refresh_completed",
            {
                "status": status,
                "followed": len(follows),
                "failed": failed,
                "pending": pending,
                "new_changes": len(changes),
                "duration_ms": round((self._clock() - started) * 1_000, 3),
            },
        )
        return _result(status, len(changes), pending, failed)

    def _remaining(self, started: float) -> float:
        return max(BUDGET_SECONDS - (self._clock() - started), 1.0)


def _result(status: str, new_changes: int, pending: int, failed: int) -> dict[str, object]:
    return {"status": status, "newChanges": new_changes, "pending": pending, "failed": failed}


def _interval(moment: datetime, force: bool) -> timedelta:
    if force:
        return FORCED_INTERVAL
    return ENROLLMENT_INTERVAL if moment.month in _ENROLLMENT_MONTHS else INTERVAL


def _stale(value: object, moment: datetime, interval: timedelta) -> bool:
    if not isinstance(value, str):
        return True
    return moment - datetime.fromisoformat(value) >= interval


def _iso(moment: datetime) -> str:
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def _name(catalog: Mapping[str, Any], item: Mapping[str, str]) -> str:
    entries = catalog["courses" if item["kind"] == "course" else "departments"]
    return next((e["name"] for e in entries if e["code"] == item["code"]), item["code"])


def _offer_key(offer: Mapping[str, Any]) -> tuple[str, str, str]:
    return str(offer["code"]), str(offer["turma"]), str(offer["type"])


def _changes(
    before: list[dict[str, Any]],
    after: list[dict[str, Any]],
    report: str,
    term: str,
    at: str,
) -> list[dict[str, Any]]:
    known = {_offer_key(offer): offer for offer in before}
    changes = []
    for offer in after:
        old = known.get(_offer_key(offer))
        if old is None:
            kinds = ["new"]
        else:
            kinds = [
                kind
                for kind, field in (("schedule", "meetings"), ("seats", "seats"))
                if old.get(field) != offer.get(field)
            ]
        for kind in kinds:
            # The department report has no type column, so the identity omits
            # it: the same change seen in both maps is one change.
            identity = _dump(
                [term, offer["code"], offer["turma"], kind, offer["meetings"], offer["seats"]]
            )
            changes.append(
                {
                    "id": hashlib.sha256(identity.encode()).hexdigest()[:20],
                    "at": at,
                    "term": term,
                    "report": report,
                    "kind": kind,
                    "code": offer["code"],
                    "title": offer["title"],
                    "turma": offer["turma"],
                    "meetings": offer["meetings"],
                    "seats": offer["seats"],
                }
            )
    return changes


def _merge_changes(
    new: list[dict[str, Any]], old: list[dict[str, Any]], term: str, followed: set[str]
) -> list[dict[str, Any]]:
    """Newest first; one entry per change even when two followed maps list it."""

    merged: dict[str, dict[str, Any]] = {}
    for change in [*new, *old]:
        if change.get("term") == term and change.get("report") in followed:
            merged.setdefault(change["id"], change)
    return sorted(merged.values(), key=lambda item: str(item["at"]), reverse=True)[:MAX_CHANGES]
