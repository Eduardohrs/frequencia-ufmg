from moodle_activities import plain_activity_text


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
