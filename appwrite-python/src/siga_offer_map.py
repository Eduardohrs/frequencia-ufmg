"""Parse SIGA offer-map PDFs (JasperReports tables) into class offers.

Every table cell is drawn with its own borders, so rows are delimited by the
horizontal lines under the activity-code column and columns by the vertical
lines. Column meaning comes from the header labels, because the report "by
course" and the report "by department" use different column positions.

Professor registration numbers are dropped: only names are kept.
"""

import re
from collections.abc import Sequence
from io import BytesIO
from typing import Any

from pypdf import PdfReader

MAX_PAGES = 80
_CODE = re.compile(r"[A-Z]{2,4}\d{2,4}[A-Z]?")
_MEETING = re.compile(r"(\d{2}:\d{2})\s+(\d{2}:\d{2})\s*\((Seg|Ter|Qua|Qui|Sex|S[aá]b|Dom)\)")
_TEACHER = re.compile(r"\s*([^,\d][^,]*?),\s*\d{4,},\s*\d+")
_DAYS = {
    "Seg": "mon",
    "Ter": "tue",
    "Qua": "wed",
    "Qui": "thu",
    "Sex": "fri",
    "Sab": "sat",
    "Sáb": "sat",
    "Dom": "sun",
}
_REQUIRED = ("code", "title", "workload", "turma", "seats", "schedule")


class InvalidOfferMap(Exception):
    """The PDF is not the offer-map table this parser knows."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


Fragment = tuple[float, float, str]
Segment = tuple[float, float, float, float]


def parse_offer_map(data: bytes, *, term_code: str) -> list[dict[str, Any]]:
    """Return the offers of one report; an unpublished (blank) report is empty."""

    if not data.startswith(b"%PDF"):
        raise InvalidOfferMap("not_a_pdf")
    try:
        reader = PdfReader(BytesIO(data))
        if len(reader.pages) > MAX_PAGES:
            raise InvalidOfferMap("too_many_pages")
        pages = [_read_page(page) for page in reader.pages]
    except InvalidOfferMap:
        raise
    except Exception:
        raise InvalidOfferMap("unreadable_pdf") from None
    texts = [text for fragments, _ in pages for _, _, text in fragments]
    if not texts:
        return []
    if term_code not in texts:
        raise InvalidOfferMap("unexpected_term")
    offers: list[dict[str, Any]] = []
    for fragments, segments in pages:
        offers.extend(_page_offers(fragments, segments))
    return offers


def _read_page(page: Any) -> tuple[list[Fragment], list[Segment]]:
    fragments: list[Fragment] = []
    segments: list[Segment] = []
    start: list[float] = []

    def operator(name: bytes, args: Sequence[Any], _cm: Any, _tm: Any) -> None:
        if name == b"m":
            start[:] = [float(args[0]), float(args[1])]
        elif name == b"l" and start:
            segments.append((start[0], start[1], float(args[0]), float(args[1])))

    def text(value: str, _cm: Any, tm: Any, _font: Any, _size: Any) -> None:
        if value.strip():
            fragments.append((float(tm[4]), float(tm[5]), " ".join(value.split())))

    page.extract_text(visitor_operand_before=operator, visitor_text=text)
    return fragments, segments


def _page_offers(fragments: list[Fragment], segments: list[Segment]) -> list[dict[str, Any]]:
    codes = [item for item in fragments if _CODE.fullmatch(item[2])]
    if not codes:
        return []
    borders = _merge([x1 for x1, y1, x2, y2 in segments if abs(x1 - x2) < 0.5], 2.0)
    columns = _columns(fragments, borders)
    left, right = columns["code"]
    rows = _merge(
        [
            y1
            for x1, y1, x2, y2 in segments
            if abs(y1 - y2) < 0.5 and min(x1, x2) <= left + 2 and max(x1, x2) >= right - 2
        ],
        1.0,
    )
    offers = []
    for top, bottom in zip(rows[::-1], rows[-2::-1], strict=False):
        cells = [item for item in fragments if bottom < item[1] < top]
        code = _cell(cells, columns["code"])
        if _CODE.fullmatch(code):
            offers.append(_offer(code, cells, columns))
    # A code outside every bordered row would otherwise disappear silently.
    in_code_column = sum(1 for x, _, _ in codes if left - 2 <= x < right - 1)
    if len(offers) != in_code_column:
        raise InvalidOfferMap("rows_unmatched")
    return offers


def _merge(values: list[float], tolerance: float) -> list[float]:
    merged: list[float] = []
    for value in sorted(values):
        if not merged or value - merged[-1] > tolerance:
            merged.append(value)
    return merged


def _columns(fragments: list[Fragment], borders: list[float]) -> dict[str, tuple[float, float]]:
    columns: dict[str, tuple[float, float]] = {}
    intervals = list(zip(borders, borders[1:], strict=False))
    for x, _, text in fragments:
        name = _header_name(text)
        if name is None or name in columns:
            continue
        for left, right in intervals:
            if left - 2 <= x < right - 1:
                columns[name] = (left, right)
                break
    if any(name not in columns for name in _REQUIRED):
        raise InvalidOfferMap("header_not_found")
    return columns


def _header_name(text: str) -> str | None:
    exact = {
        "Código": "code",
        "Título": "title",
        "CH": "workload",
        "Oft.": "department",
        "Id.": "turma",
        "Tipo": "type",
        "Horário": "schedule",
    }
    if text in exact:
        return exact[text]
    if text.endswith("vagas"):
        return "seats"
    if text.startswith("Professores"):
        return "teachers"
    return None


def _cell(cells: list[Fragment], column: tuple[float, float] | None) -> str:
    if column is None:
        return ""
    left, right = column
    inside = [item for item in cells if left - 2 <= item[0] < right - 1]
    return " ".join(text for _, _, text in sorted(inside, key=lambda item: (-item[1], item[0])))


def _offer(
    code: str, cells: list[Fragment], columns: dict[str, tuple[float, float]]
) -> dict[str, Any]:
    schedule = _cell(cells, columns["schedule"])
    meetings = sorted(
        (
            {"day": _DAYS[day], "start": start, "end": end}
            for start, end, day in _MEETING.findall(schedule)
        ),
        key=lambda item: (list(_DAYS.values()).index(item["day"]), item["start"]),
    )
    if not meetings and schedule.strip(" -"):
        raise InvalidOfferMap("schedule_unrecognized")
    workload = _cell(cells, columns["workload"])
    seats = _cell(cells, columns["seats"])
    teachers = _TEACHER.findall(_cell(cells, columns.get("teachers")))
    return {
        "code": code,
        "title": _cell(cells, columns["title"])[:160],
        "workload": int(workload) if workload.isdigit() else None,
        "turma": _cell(cells, columns["turma"])[:20],
        "type": _cell(cells, columns.get("type"))[:20],
        "seats": int(seats) if seats.isdigit() else None,
        "meetings": meetings,
        "teachers": [name.strip()[:120] for name in teachers[:8]],
        "department": _cell(cells, columns.get("department"))[:20],
    }
