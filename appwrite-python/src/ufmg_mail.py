"""Read-only UFMG inbox through the Domino webmail, with the MinhaUFMG session.

Live contract, read with a student session on 2026-12-07 (read-only, nothing
opened in the mail client, nothing marked as read):

1. ``GET https://correio.grude.ufmg.br/`` with the ``LtpaToken2`` cookie of
   the MinhaUFMG session (domain ``.ufmg.br``) redirects to the cluster member
   that holds the user's mail file, whose root page sends the browser on with
   ``<meta http-equiv="refresh" content="0; url=https://correio...<path>.nsf">``.
   This is the same sign-in the E-mail button of MinhaUFMG relies on: no
   other password is involved. The cookie jar keeps the member's own session
   cookie across the cluster redirects.
2. ``GET <mail>/($Inbox)?ReadViewEntries&OutputFormat=JSON&ResortDescending=4``
   (pages of ``Start``/``Count``) lists the inbox newest first (column 4 is
   the date; unsorted, position 1 is the oldest). Every value is wrapped as
   ``{"0": value}``; per entry
   ``@unid``, ``@unread: "true"`` only when unread, and columns ``$70``
   datetime ``YYYYMMDDTHHMMSS,cc-03``, ``$93`` sender, ``$73`` subject.
   ``UnreadCountInfo`` adds nothing on this server, so the unread count comes
   from the entries. A view read changes no unread mark.
3. ``GET <mail>/0/<UNID>/Body?OpenField`` returns only the message body as
   latin-1 HTML. It runs no form, so the message stays unread; iNotes marks a
   message as read only with a separate ``iNotes/Proxy/?EditDocument`` POST,
   which this module never sends. Only GET requests are ever sent.

Without a valid token the mail hosts answer with the Domino login form or
the MinhaUFMG ``/idp/`` page. Nothing read here is stored or logged.
"""

import codecs
import json
import re
from collections.abc import Callable
from datetime import UTC, datetime, timedelta, timezone
from html.parser import HTMLParser
from http.cookiejar import CookieJar
from time import perf_counter
from typing import Any, Protocol
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlsplit
from urllib.request import (
    HTTPCookieProcessor,
    HTTPRedirectHandler,
    OpenerDirector,
    Request,
    build_opener,
)

from siga_study_plan import ltpa_jar
from sync_timing import Telemetry, _emit
from ufmg_session_store import UFMGReauthenticationRequired

_MAIL_HOST = "correio.grude.ufmg.br"
ENTRY_URL = f"https://{_MAIL_HOST}/"
_MAIL_DOMAIN = ".grude.ufmg.br"
_HEADERS = {"User-Agent": "Mozilla/5.0 (FrequenciaUFMG read-only mail reader)"}
_MAX_RESPONSE_BYTES = 1_500_000
MAX_MESSAGES = 40
# Entries per view page, and pages read to count unread messages.
PAGE_SIZE = 500
MAX_PAGES = 4
MAX_TEXT_CHARS = 100_000
_UNID = re.compile(r"[0-9A-F]{32}")
# The member root names the mail file in a meta refresh: url=https://host/a/b/user.nsf
_MAIL_PATH = re.compile(
    r"url=https://[^/\"'\s]+(/(?:[A-Za-z0-9_.\-]+/){0,8}[A-Za-z0-9_.\-]+\.nsf)",
    re.IGNORECASE,
)
# The Domino login page posts to names.nsf?Login; message text never carries
# that form, so a link in a message is not mistaken for an expired session.
_LOGIN_FORM = re.compile(rb"<form[^>]*action=[\"']?[^\"'>]*names\.nsf\?login", re.IGNORECASE)
_DATE_COLUMN, _SENDER_COLUMN, _SUBJECT_COLUMN = "$70", "$93", "$73"
_DOMINO_DATE = re.compile(
    r"(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})(?:,\d+)?(Z|[+-]\d{2}(?:\d{2})?)?"
)


class MailUnavailable(Exception):
    """The mail server could not be read (transport or HTTP failure)."""

    def __init__(self, reason: str, *, upstream_status: int | None = None) -> None:
        super().__init__(reason)
        self.reason = reason
        self.upstream_status = upstream_status


class InvalidMail(Exception):
    """The mail server answered with something this reader does not understand."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


class _Opener(Protocol):
    def open(self, request: Request, *, timeout: float) -> Any: ...


class _MailRedirectHandler(HTTPRedirectHandler):
    """Follows HTTPS redirects inside the mail cluster (correio -> member) and to
    the MinhaUFMG login, which the reader reports as an expired session."""

    def redirect_request(
        self,
        request: Request,
        file_pointer: Any,
        code: int,
        message: str,
        headers: Any,
        new_url: str,
    ) -> Request | None:
        target = urlsplit(new_url)
        host = target.hostname or ""
        if target.scheme != "https" or not (
            host.endswith(_MAIL_DOMAIN) or host == "sistemas.ufmg.br"
        ):
            raise URLError("untrusted UFMG mail redirect")
        return super().redirect_request(request, file_pointer, code, message, headers, new_url)


def mail_opener(jar: CookieJar) -> OpenerDirector:
    """HTTPS-only opener that keeps the cluster member's session cookie."""

    return build_opener(HTTPCookieProcessor(jar), _MailRedirectHandler())


class UfmgMailClient:
    """GET-only reader of the user's Domino mail file."""

    def __init__(
        self,
        opener_factory: Callable[[CookieJar], _Opener] = mail_opener,
        *,
        telemetry: Telemetry | None = None,
        clock: Callable[[], float] = perf_counter,
    ) -> None:
        self._opener_factory = opener_factory
        self._telemetry = telemetry
        self._clock = clock

    def inbox(self, token: str, *, timeout: float) -> dict[str, Any]:
        """The newest messages (headers only) and the inbox's unread count."""

        opener = self._opener_factory(ltpa_jar(token))
        base = self._mail_file(opener, timeout=timeout)
        messages: list[dict[str, Any]] = []
        start, total = 1, 0
        for _page in range(MAX_PAGES):
            view = self._view(
                opener, base, f"ResortDescending=4&Start={start}&Count={PAGE_SIZE}", timeout
            )
            total = _count(view)
            parsed = [_message(entry) for entry in _entries(view)]
            messages.extend(message for message in parsed if message is not None)
            start += PAGE_SIZE
            if start > total:
                break
        return {
            "messages": messages[:MAX_MESSAGES],
            "unread_count": sum(1 for message in messages if message["unread"]),
            # False when the inbox is larger than the pages read.
            "unread_count_complete": start > total,
        }

    def message_text(self, token: str, unid: str, *, timeout: float) -> str:
        """Plain text of one message body; the message stays unread."""

        if not _UNID.fullmatch(unid):
            raise InvalidMail("message_id_invalid")
        opener = self._opener_factory(ltpa_jar(token))
        base = self._mail_file(opener, timeout=timeout)
        raw, charset = self._get(opener, f"{base}/0/{unid}/Body?OpenField", timeout=timeout)
        return html_to_text(raw.decode(charset, errors="replace"))[:MAX_TEXT_CHARS]

    def _mail_file(self, opener: _Opener, *, timeout: float) -> str:
        raw, charset = self._get(opener, ENTRY_URL, timeout=timeout, entry=True)
        page = raw.decode(charset, errors="replace")
        match = _MAIL_PATH.search(page)
        if match is None:
            raise InvalidMail("mail_file_not_found")
        return f"https://{_MAIL_HOST}{quote(match.group(1), safe='/._-')}"

    def _view(self, opener: _Opener, base: str, query: str, timeout: float) -> dict[str, Any]:
        raw, charset = self._get(
            opener,
            f"{base}/($Inbox)?ReadViewEntries&OutputFormat=JSON&{query}",
            timeout=timeout,
        )
        try:
            value = json.loads(raw.decode(charset, errors="replace"), strict=False)
        except ValueError:
            raise InvalidMail("view_unrecognized") from None
        if not isinstance(value, dict):
            raise InvalidMail("view_unrecognized")
        return value

    def _get(
        self, opener: _Opener, url: str, *, timeout: float, entry: bool = False
    ) -> tuple[bytes, str]:
        started = self._clock()
        outcome, reason, status, size = "failed", "", None, 0
        kind = "entry" if entry else ("body" if "?OpenField" in url else "view")
        try:
            request = Request(url, headers=_HEADERS, method="GET")
            try:
                with opener.open(request, timeout=timeout) as response:
                    raw: bytes = response.read(_MAX_RESPONSE_BYTES + 1)
                    final = urlsplit(response.geturl())
                    charset = response.headers.get_content_charset() or "iso-8859-1"
            except HTTPError as error:
                status = error.code
                if error.code in (401, 403) and entry:
                    raise UFMGReauthenticationRequired("UFMG session rejected") from None
                if error.code == 404 and not entry:
                    raise InvalidMail("not_found") from None
                raise MailUnavailable("http_error", upstream_status=error.code) from None
            except TimeoutError:
                raise MailUnavailable("timeout") from None
            except OSError:
                raise MailUnavailable("transport_error") from None
            size = len(raw)
            host = final.hostname or ""
            if "/idp/" in final.path:
                raise UFMGReauthenticationRequired("UFMG session rejected")
            if final.scheme != "https" or not host.endswith(_MAIL_DOMAIN):
                raise InvalidMail("unexpected_host")
            if size > _MAX_RESPONSE_BYTES:
                raise InvalidMail("response_oversized")
            if _looks_like_login(raw):
                raise UFMGReauthenticationRequired("UFMG mail session rejected")
            outcome = "succeeded"
            return raw, _codec(charset)
        except (MailUnavailable, InvalidMail) as error:
            reason = error.reason
            raise
        except UFMGReauthenticationRequired:
            reason = "reauthentication_required"
            raise
        finally:
            _emit(
                self._telemetry,
                "ufmg_mail_request_completed",
                {
                    "request": kind,
                    "method": "GET",
                    "outcome": outcome,
                    "reason": reason,
                    "status_code": status,
                    "duration_ms": round((self._clock() - started) * 1_000, 3),
                    "response_bytes": size,
                },
            )


def _codec(charset: str) -> str:
    try:
        return codecs.lookup(charset).name
    except LookupError:
        return "iso-8859-1"


def _looks_like_login(raw: bytes) -> bool:
    return _LOGIN_FORM.search(raw[:20_000]) is not None


def _count(view: dict[str, Any]) -> int:
    total = _int(view.get("@toplevelentries"))
    if total is None or total < 0:
        raise InvalidMail("view_count_missing")
    return total


def _int(value: object) -> int | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, str) and value.isdigit():
        return int(value)
    return None


def _entries(view: dict[str, Any]) -> list[dict[str, Any]]:
    entries = view.get("viewentry", [])
    if not isinstance(entries, list):
        raise InvalidMail("view_unrecognized")
    return [entry for entry in entries[:PAGE_SIZE] if isinstance(entry, dict)]


def _message(entry: dict[str, Any]) -> dict[str, Any] | None:
    unid = entry.get("@unid")
    if not isinstance(unid, str) or not _UNID.fullmatch(unid):
        return None
    columns: dict[str, Any] = {}
    data = entry.get("entrydata", [])
    for column in data if isinstance(data, list) else []:
        if isinstance(column, dict) and isinstance(column.get("@name"), str):
            columns[column["@name"]] = column
    received = _date(columns.get(_DATE_COLUMN))
    return {
        "id": unid,
        "sender": _text(columns.get(_SENDER_COLUMN))[:200],
        "subject": _text(columns.get(_SUBJECT_COLUMN))[:500],
        "received_at": received.isoformat().replace("+00:00", "Z") if received else None,
        "unread": str(entry.get("@unread", "")).lower() == "true",
    }


def _first(column: object, kind: str) -> str:
    """The first value of a column served as ``{kind: {"0": value}}``."""

    if not isinstance(column, dict):
        return ""
    wrapped = column.get(kind)
    value = wrapped.get("0") if isinstance(wrapped, dict) else None
    if isinstance(value, list):
        value = value[0] if value else None
    return value if isinstance(value, str) else ""


def _text(column: object) -> str:
    return " ".join((_first(column, "text") or _first(column, "textlist")).split())


def _date(column: object) -> datetime | None:
    match = _DOMINO_DATE.fullmatch(_first(column, "datetime"))
    if match is None:
        return None
    year, month, day, hour, minute, second, zone = match.groups()
    offset = timedelta()
    if zone and zone != "Z":
        sign = -1 if zone[0] == "-" else 1
        offset = sign * timedelta(hours=int(zone[1:3]), minutes=int(zone[3:5] or 0))
    try:
        local = datetime(
            int(year),
            int(month),
            int(day),
            int(hour),
            int(minute),
            int(second),
            tzinfo=timezone(offset),
        )
    except ValueError:
        return None
    return local.astimezone(UTC)


class _TextExtractor(HTMLParser):
    _BREAKS = {"br", "p", "div", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "table"}
    _HIDDEN = {"script", "style", "head", "title"}

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.parts: list[str] = []
        self._hidden = 0

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag in self._HIDDEN:
            self._hidden += 1
        elif tag in self._BREAKS:
            self.parts.append("\n")

    def handle_endtag(self, tag: str) -> None:
        if tag in self._HIDDEN:
            self._hidden = max(0, self._hidden - 1)
        elif tag in self._BREAKS:
            self.parts.append("\n")

    def handle_data(self, data: str) -> None:
        if not self._hidden:
            self.parts.append(data)


def html_to_text(html: str) -> str:
    """Readable text of an HTML body: line breaks kept, markup removed."""

    parser = _TextExtractor()
    parser.feed(html)
    parser.close()
    lines = [
        " ".join(line.replace("\xa0", " ").split()) for line in "".join(parser.parts).split("\n")
    ]
    text = "\n".join(lines)
    return re.sub(r"\n{3,}", "\n\n", text).strip()
