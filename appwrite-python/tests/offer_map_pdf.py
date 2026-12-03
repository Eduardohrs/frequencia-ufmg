"""Build synthetic offer-map PDFs with the same table layout as the SIGA report.

Column borders and header labels copy what the live JasperReports PDF draws;
every activity, seat count and name is invented.
"""

COURSE_BORDERS = [48, 96, 220, 240, 379, 419, 454, 488, 522, 633, 800]
COURSE_HEADERS = [
    "Código",
    "Título",
    "CH",
    "Cursos demandantes",
    "Oft.",
    "Id.",
    "Tipo",
    "Nº de vagas",
    "Horário",
    "Professores (nome, nº de inscrição, encargo)",
]


def row(
    code: str = "ABC101",
    *,
    title: tuple[str, ...] = ("CÁLCULO", "IMAGINÁRIO I"),
    workload: str = "60",
    turma: str = "TA",
    kind: str = "Teó.",
    seats: str = "40",
    schedule: tuple[str, ...] = ("19:00 20:40 (Seg)", "20:55 22:35 (Qua)"),
    teachers: tuple[str, ...] = ("FULANA DE TAL", "SILVA,", "123456, 60"),
    department: str = "ABC",
) -> dict[str, tuple[str, ...]]:
    return {
        "Código": (code,),
        "Título": title,
        "CH": (workload,),
        "Cursos demandantes": ("CURSO INVENTADO",),
        "Oft.": (department,),
        "Id.": (turma,),
        "Tipo": (kind,),
        "Nº de vagas": (seats,),
        "Horário": schedule,
        "Professores (nome, nº de inscrição, encargo)": teachers,
    }


def offer_pdf(
    pages: list[list[dict[str, tuple[str, ...]]]],
    *,
    term: str = "20271",
    headers: list[str] = COURSE_HEADERS,
    borders: list[int] = COURSE_BORDERS,
    stray: tuple[float, float, str] | None = None,
) -> bytes:
    streams = []
    for index, rows in enumerate(pages):
        commands: list[str] = []
        _text(commands, 42, 560, "SEMESTRE:")
        _text(commands, 112, 560, term)
        for header, left in zip(headers, borders, strict=False):
            _text(commands, left + 2, 520, header)
        top = 505
        _line(commands, borders[0], top, borders[1], top)
        for cells in rows:
            height = 12 * max(len(lines) for lines in cells.values()) + 6
            bottom = top - height
            for position, header in enumerate(headers):
                for number, value in enumerate(cells.get(header, ())):
                    _text(commands, borders[position] + 3, top - 12 * (number + 1), value)
            # The live report draws adjacent borders a quarter point apart.
            _line(commands, borders[0], bottom, borders[1], bottom)
            _line(commands, borders[0], bottom + 0.25, borders[1], bottom + 0.25)
            top = bottom
        for x in borders:
            _line(commands, x, 505, x, top)
        if stray is not None and index == 0:
            _text(commands, *stray)
        streams.append("\n".join(commands))
    return build_pdf(streams)


def build_pdf(streams: list[str]) -> bytes:
    count = len(streams)
    kids = " ".join(f"{4 + 2 * index} 0 R" for index in range(count))
    objects = [
        "<< /Type /Catalog /Pages 2 0 R >>",
        f"<< /Type /Pages /Kids [{kids}] /Count {count} >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    ]
    encoded: list[bytes] = [item.encode("cp1252") for item in objects]
    for index, stream in enumerate(streams):
        data = stream.encode("cp1252")
        encoded.append(
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 842 595] "
            f"/Resources << /Font << /F1 3 0 R >> >> /Contents {5 + 2 * index} 0 R >>".encode()
        )
        encoded.append(b"<< /Length %d >>\nstream\n%s\nendstream" % (len(data), data))
    output = bytearray(b"%PDF-1.4\n")
    offsets = []
    for number, body in enumerate(encoded, start=1):
        offsets.append(len(output))
        output += b"%d 0 obj\n%s\nendobj\n" % (number, body)
    xref = len(output)
    output += b"xref\n0 %d\n0000000000 65535 f \n" % (len(encoded) + 1)
    output += b"".join(b"%010d 00000 n \n" % offset for offset in offsets)
    output += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF" % (
        len(encoded) + 1,
        xref,
    )
    return bytes(output)


def _text(commands: list[str], x: float, y: float, value: str) -> None:
    escaped = value.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
    commands.append(f"BT /F1 8 Tf 1 0 0 1 {x} {y} Tm ({escaped}) Tj ET")


def _line(commands: list[str], x1: float, y1: float, x2: float, y2: float) -> None:
    commands.append(f"{x1} {y1} m {x2} {y2} l S")
