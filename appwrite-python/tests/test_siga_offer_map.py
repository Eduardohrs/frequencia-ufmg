import pytest
from offer_map_pdf import COURSE_BORDERS, COURSE_HEADERS, build_pdf, offer_pdf, row

import siga_offer_map
from siga_offer_map import InvalidOfferMap, parse_offer_map


def _reason(data: bytes, term: str = "20271") -> str:
    with pytest.raises(InvalidOfferMap) as caught:
        parse_offer_map(data, term_code=term)
    return caught.value.reason


def test_parses_rows_across_pages_and_drops_registration_numbers() -> None:
    data = offer_pdf(
        [
            [row(), row("XYZ200", turma="TB", schedule=("- -",), teachers=("-",), seats="-")],
            [
                row(
                    "ABC101",
                    turma="TC",
                    workload="",
                    schedule=("07:30 09:10 (Sáb)",),
                    teachers=("UM NOME, 111111, 30 OUTRO NOME, 222222, 30",),
                )
            ],
        ]
    )

    first, second, third = parse_offer_map(data, term_code="20271")

    assert first == {
        "code": "ABC101",
        "title": "CÁLCULO IMAGINÁRIO I",
        "workload": 60,
        "turma": "TA",
        "type": "Teó.",
        "seats": 40,
        "meetings": [
            {"day": "mon", "start": "19:00", "end": "20:40"},
            {"day": "wed", "start": "20:55", "end": "22:35"},
        ],
        "teachers": ["FULANA DE TAL SILVA"],
        "department": "ABC",
    }
    assert (second["code"], second["seats"], second["meetings"], second["teachers"]) == (
        "XYZ200",
        None,
        [],
        [],
    )
    assert third["workload"] is None
    assert third["meetings"] == [{"day": "sat", "start": "07:30", "end": "09:10"}]
    assert third["teachers"] == ["UM NOME", "OUTRO NOME"]


def test_department_layout_without_type_column_is_read_from_its_headers() -> None:
    headers = [
        "Código",
        "Título",
        "CH",
        "Cursos demandantes",
        "Oft.",
        "Id.",
        "Nº de vagas",
        "Horário",
        "Sit.",
    ]
    borders = [20, 68, 192, 212, 351, 391, 426, 460, 571, 640]

    # A header label drawn outside the table borders never defines a column, and a
    # bordered row without an activity code is not an offer.
    [offer] = parse_offer_map(
        offer_pdf([[row(), row("")]], headers=headers, borders=borders, stray=(810, 520, "Tipo")),
        term_code="20271",
    )

    assert (offer["turma"], offer["seats"], offer["type"], offer["teachers"]) == (
        "TA",
        40,
        "",
        [],
    )


def test_blank_report_and_page_without_activities_are_empty() -> None:
    assert parse_offer_map(build_pdf([""]), term_code="20271") == []
    assert parse_offer_map(offer_pdf([[]]), term_code="20271") == []


@pytest.mark.parametrize(
    ("data", "reason"),
    [
        (b"<html>login</html>", "not_a_pdf"),
        (b"%PDF-1.4 truncated", "unreadable_pdf"),
        (offer_pdf([[row()]], term="20262"), "unexpected_term"),
        (offer_pdf([[row()]], headers=COURSE_HEADERS[:3]), "header_not_found"),
        (offer_pdf([[row()]], stray=(COURSE_BORDERS[0] + 3, 100, "ZZZ999")), "rows_unmatched"),
        (offer_pdf([[row(schedule=("a combinar",))]]), "schedule_unrecognized"),
    ],
)
def test_unknown_layouts_fail_instead_of_losing_offers(data: bytes, reason: str) -> None:
    assert _reason(data) == reason


def test_page_count_is_bounded(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(siga_offer_map, "MAX_PAGES", 1)

    assert _reason(offer_pdf([[row()], [row()]])) == "too_many_pages"
