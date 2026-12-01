import pytest

from moodle_activities import plain_activity_text
from moodle_structured_dates import InvalidMoodleResponse, MoodleStructuredDatesClient


def test_plain_activity_text_strips_api_description_markup_and_bounds_output():
    assert plain_activity_text("<p>Prazo <strong>amanhã</strong></p>") == "Prazo amanhã"
    assert plain_activity_text(None) == ""
    assert plain_activity_text("<p> </p>") == ""
    assert plain_activity_text("<p>instrução</p>", limit=5) == "instr"


def test_plain_activity_text_handles_parser_errors(monkeypatch):
    class BrokenParser:
        def __init__(self):
            self.parts = []

        def feed(self, value):
            raise AssertionError("malformed markup in structured API field")

    monkeypatch.setattr("moodle_activities._PlainTextParser", BrokenParser)
    assert plain_activity_text("<p>broken") == ""


def test_activity_index_validates_course_ids_and_shared_discovery_results():
    class Client(MoodleStructuredDatesClient):
        status = "found"
        candidates: object = []

        def discover(self, *args, **kwargs):
            assert kwargs["activities"] is True
            return [{"status": self.status, "candidates": self.candidates}]

    client = Client()
    for identifier in [True, 0, -1, 2_147_483_648]:
        with pytest.raises(InvalidMoodleResponse):
            client.list_activities("token", term="2026-2", course_id=identifier)
    assert client.list_activities("token", term="2026-2", course_id=1, course_code="ELE631") == []
    client.status = "ambiguous"
    with pytest.raises(InvalidMoodleResponse) as ambiguous:
        client.list_activities("token", term="2026-2", course_id=1, course_code="ELE631")
    assert ambiguous.value.reason == "course_activity_link_ambiguous"
    client.status = "found"
    client.candidates = None
    with pytest.raises(InvalidMoodleResponse) as malformed:
        client.list_activities("token", term="2026-2", course_id=1, course_code="ELE631")
    assert malformed.value.reason == "course_activity_index_shape"
