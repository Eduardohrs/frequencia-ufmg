"""Normalize HTML-formatted description strings returned inside Moodle APIs."""

from html.parser import HTMLParser


class _PlainTextParser(HTMLParser):
    """Strip markup from an API field without requesting an activity web page."""

    def __init__(self) -> None:
        super().__init__()
        self.parts: list[str] = []

    def handle_data(self, data: str) -> None:
        text = " ".join(data.split())
        if text:
            self.parts.append(text)


def plain_activity_text(value: object, *, limit: int = 20_000) -> str:
    """Return bounded plain text from a structured API description or empty value."""

    if not isinstance(value, str):
        return ""
    parser = _PlainTextParser()
    try:
        parser.feed(value)
    except (ValueError, AssertionError):
        return ""
    return " ".join(parser.parts)[:limit]
