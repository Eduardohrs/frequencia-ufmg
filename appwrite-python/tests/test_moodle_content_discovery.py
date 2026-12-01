from dataclasses import dataclass, replace
from typing import Any

import pytest

from moodle_content_discovery import MoodleContentDiscoveryService
from moodle_structured_dates import InvalidMoodleResponse, MoodleUnavailable
from moodle_token_store import (
    MoodleAuthorizationRequired,
    MoodleTokens,
    MoodleTokenStoreUnavailable,
)
from ufmg_session_store import UFMGReauthenticationRequired


@dataclass
class _Session:
    token: str = "private-token"


class _Sessions:
    def __init__(self, session: _Session | None | object = ...) -> None:
        self.session = _Session() if session is ... else session
        self.deleted = False

    def load(self, user_id: str, *, now: int) -> _Session | None:
        assert (user_id, now) == ("user", 123)
        return self.session

    def delete(self, user_id: str) -> None:
        assert user_id == "user"
        self.deleted = True


class _Courses:
    def list_courses(self) -> list[dict[str, Any]]:
        return [
            {"id": "course-a", "code": "DCC203", "term": "2026-2"},
            {"id": "course-b", "code": "MAT001", "term": "2026-2"},
        ]


class _Catalog:
    def __init__(self) -> None:
        self.courses: list[dict[str, object]] | None = None

    def reconcile(self, courses: list[dict[str, object]]) -> dict[str, int]:
        self.courses = courses
        return {"created": 1, "updated": 0, "unchanged": 0, "removed": 0, "writes": 1}


class _Client:
    def __init__(self, error: Exception | None = None) -> None:
        self.error = error

    def discover(
        self, token: str, *, term: str, course_codes: list[str]
    ) -> list[dict[str, object]]:
        assert token == "private-token"
        assert term == "2026-2"
        assert course_codes == ["DCC203", "MAT001"]
        if self.error:
            raise self.error
        return [
            {
                "course_code": "DCC203",
                "moodle_course_id": "3701",
                "status": "found",
                "candidates": [
                    {
                        "source_id": "101",
                        "kind": "page",
                        "title": "Plano de ensino",
                        "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=101",
                        "relevance": "teaching_plan",
                        "origin": "canonical",
                        "moodle_course_id": "3701",
                    }
                ],
            },
            {
                "course_code": "MAT001",
                "moodle_course_id": "4953",
                "status": "empty",
                "candidates": [],
            },
        ]


class _Tokens:
    def __init__(self, value: MoodleTokens | None, error: Exception | None = None) -> None:
        self.value = value
        self.error = error
        self.deleted = False

    def load(self, user_id: str, *, now: int) -> MoodleTokens | None:
        assert user_id == "user"
        assert now == 123
        if self.error is not None:
            raise self.error
        return self.value

    def delete(self, user_id: str) -> None:
        assert user_id == "user"
        self.deleted = True
        self.value = None

    def delete_if_webservice_token_matches(self, user_id: str, rejected_token: str) -> bool:
        assert user_id == "user"
        if self.value is None or self.value.webservice_token != rejected_token:
            return False
        self.deleted = True
        self.value = None
        return True


def _tokens() -> MoodleTokens:
    return MoodleTokens(
        webservice_token="W" * 32,
        private_token="P" * 32,
        term="2026-2",
        first_seen_at=1,
        expires_at=10_000,
    )


def test_discovery_links_candidates_to_local_courses_and_returns_counts() -> None:
    catalog = _Catalog()
    result = MoodleContentDiscoveryService(_Sessions(), _Client(), _Courses(), catalog).discover(
        "user", now=123
    )

    assert result == {
        "courses": [
            {
                "course_id": "course-a",
                "course_code": "DCC203",
                "term": "2026-2",
                "moodle_course_id": "3701",
                "status": "found",
                "candidates": [
                    {
                        "source_id": "101",
                        "kind": "page",
                        "title": "Plano de ensino",
                        "url": "https://virtual.ufmg.br/20262/mod/page/view.php?id=101",
                        "relevance": "teaching_plan",
                        "origin": "canonical",
                        "moodle_course_id": "3701",
                    }
                ],
            },
            {
                "course_id": "course-b",
                "course_code": "MAT001",
                "term": "2026-2",
                "moodle_course_id": "4953",
                "status": "empty",
                "candidates": [],
            },
        ],
        "course_total": 2,
        "candidate_total": 1,
        "metaturma_candidate_total": 0,
        "found": 1,
        "empty": 1,
        "unmatched": 0,
        "ambiguous": 0,
        "catalog": {
            "created": 1,
            "updated": 0,
            "unchanged": 0,
            "removed": 0,
            "writes": 1,
        },
    }
    assert catalog.courses == result["courses"]


def test_discovery_uses_saved_moodle_token_without_loading_ufmg_session() -> None:
    class Client(_Client):
        def discover_with_webservice_token(
            self, token: str, *, term: str, course_codes: list[str]
        ) -> list[dict[str, object]]:
            assert token == "W" * 32
            assert term == "2026-2"
            return self.discover("private-token", term=term, course_codes=course_codes)

    catalog = _Catalog()
    result = MoodleContentDiscoveryService(
        _Sessions(None), Client(), _Courses(), catalog, tokens=_Tokens(_tokens())
    ).discover("user", now=123)
    assert result["found"] == 1
    assert catalog.courses == result["courses"]


def test_discovery_deletes_rejected_mobile_token_and_falls_back_to_ufmg_session() -> None:
    class Client(_Client):
        def discover_with_webservice_token(
            self, token: str, *, term: str, course_codes: list[str]
        ) -> list[dict[str, object]]:
            raise MoodleAuthorizationRequired("Moodle authorization required")

    tokens = _Tokens(_tokens())
    result = MoodleContentDiscoveryService(
        _Sessions(), Client(), _Courses(), _Catalog(), tokens=tokens
    ).discover("user", now=123)
    assert result["found"] == 1
    assert tokens.deleted is True


@pytest.mark.parametrize("failure", [InvalidMoodleResponse(), MoodleUnavailable()])
def test_discovery_falls_back_when_mobile_endpoint_is_unavailable(failure: Exception) -> None:
    class Client(_Client):
        def discover_with_webservice_token(
            self, token: str, *, term: str, course_codes: list[str]
        ) -> list[dict[str, object]]:
            raise failure

    result = MoodleContentDiscoveryService(
        _Sessions(), Client(), _Courses(), _Catalog(), tokens=_Tokens(_tokens())
    ).discover("user", now=123)
    assert result["found"] == 1


@pytest.mark.parametrize(
    "token_error", [MoodleAuthorizationRequired(), MoodleTokenStoreUnavailable()]
)
def test_discovery_falls_back_when_token_store_cannot_load(token_error: Exception) -> None:
    result = MoodleContentDiscoveryService(
        _Sessions(), _Client(), _Courses(), _Catalog(), tokens=_Tokens(None, token_error)
    ).discover("user", now=123)
    assert result["found"] == 1


def test_discovery_falls_back_when_saved_token_is_for_another_term() -> None:
    result = MoodleContentDiscoveryService(
        _Sessions(),
        _Client(),
        _Courses(),
        _Catalog(),
        tokens=_Tokens(replace(_tokens(), term="2026-1")),
    ).discover("user", now=123)
    assert result["found"] == 1


def test_discovery_falls_back_when_client_lacks_webservice_endpoint() -> None:
    result = MoodleContentDiscoveryService(
        _Sessions(), _Client(), _Courses(), _Catalog(), tokens=_Tokens(_tokens())
    ).discover("user", now=123)
    assert result["found"] == 1


def test_discovery_reuses_loaded_session_across_terms() -> None:
    class Courses:
        def list_courses(self) -> list[dict[str, str]]:
            return [
                {"id": "a", "code": "DCC203", "term": "2026-2"},
                {"id": "b", "code": "MAT001", "term": "2027-1"},
            ]

    class Sessions(_Sessions):
        def __init__(self) -> None:
            super().__init__()
            self.loads = 0

        def load(self, user_id: str, *, now: int) -> _Session:
            self.loads += 1
            return super().load(user_id, now=now)

    class Client(_Client):
        def discover(self, token: str, *, term: str, course_codes: list[str]):
            code = course_codes[0]
            return [
                {
                    "course_code": code,
                    "moodle_course_id": "3701" if code == "DCC203" else "4953",
                    "status": "empty",
                    "candidates": [],
                }
            ]

    sessions = Sessions()
    result = MoodleContentDiscoveryService(sessions, Client(), Courses(), _Catalog()).discover(
        "user", now=123
    )
    assert result["course_total"] == 2
    assert sessions.loads == 1


def test_discovery_keeps_shared_activity_index_out_of_material_catalog() -> None:
    class Client(_Client):
        def discover_with_activities(
            self, token: str, *, term: str, course_codes: list[str]
        ) -> list[dict[str, object]]:
            values = self.discover(token, term=term, course_codes=course_codes)
            values[0]["activity_candidates"] = [
                {
                    "source_id": "104",
                    "kind": "assign",
                    "title": "Trabalho 1",
                    "url": "https://virtual.ufmg.br/20262/mod/assign/view.php?id=104",
                    "relevance": "other",
                    "origin": "canonical",
                    "moodle_course_id": "3701",
                }
            ]
            return values

    catalog = _Catalog()
    result = MoodleContentDiscoveryService(_Sessions(), Client(), _Courses(), catalog).discover(
        "user", now=123
    )

    first = result["courses"][0]
    assert isinstance(first, dict)
    assert first["activity_candidates"][0]["source_id"] == "104"
    assert catalog.courses is not None
    assert "activity_candidates" not in catalog.courses[0]


def test_discovery_rejects_invalid_shared_activity_index() -> None:
    class Client(_Client):
        def discover_with_activities(
            self, token: str, *, term: str, course_codes: list[str]
        ) -> list[dict[str, object]]:
            values = self.discover(token, term=term, course_codes=course_codes)
            values[0]["activity_candidates"] = "not-a-list"
            return values

    with pytest.raises(ValueError, match="invalid discovered activity candidates"):
        MoodleContentDiscoveryService(_Sessions(), Client(), _Courses(), _Catalog()).discover(
            "user", now=123
        )


def test_discovery_requires_session_and_removes_rejected_session() -> None:
    with pytest.raises(UFMGReauthenticationRequired):
        MoodleContentDiscoveryService(_Sessions(None), _Client(), _Courses(), _Catalog()).discover(
            "user", now=123
        )
    sessions = _Sessions()
    with pytest.raises(UFMGReauthenticationRequired):
        MoodleContentDiscoveryService(
            sessions, _Client(UFMGReauthenticationRequired()), _Courses(), _Catalog()
        ).discover("user", now=123)
    assert sessions.deleted is True


@pytest.mark.parametrize(
    "courses",
    [
        [],
        [{"id": "", "code": "DCC203", "term": "2026-2"}],
        [
            {"id": "a", "code": "DCC203", "term": "2026-2"},
            {"id": "b", "code": "DCC203", "term": "2026-2"},
        ],
        [{"id": str(term), "code": f"DCC20{term}", "term": f"202{term}-1"} for term in (4, 5, 6)],
    ],
)
def test_discovery_rejects_invalid_local_course_sets(courses: list[dict[str, str]]) -> None:
    class Courses:
        def list_courses(self) -> list[dict[str, str]]:
            return courses

    with pytest.raises(ValueError):
        MoodleContentDiscoveryService(_Sessions(), _Client(), Courses(), _Catalog()).discover(
            "user", now=123
        )


@pytest.mark.parametrize(
    "result",
    [
        [
            {
                "course_code": "OTHER",
                "moodle_course_id": "1",
                "status": "empty",
                "candidates": [],
            }
        ],
        [
            {
                "course_code": "DCC203",
                "moodle_course_id": "3701",
                "status": "bad",
                "candidates": [],
            },
            {
                "course_code": "MAT001",
                "moodle_course_id": "4953",
                "status": "empty",
                "candidates": [],
            },
        ],
        [
            {
                "course_code": "DCC203",
                "moodle_course_id": "3701",
                "status": "empty",
                "candidates": [],
            }
        ],
    ],
)
def test_discovery_rejects_invalid_client_results(result: list[dict[str, object]]) -> None:
    class Client:
        def discover(self, *_args: object, **_kwargs: object) -> list[dict[str, object]]:
            return result

    with pytest.raises(ValueError):
        MoodleContentDiscoveryService(_Sessions(), Client(), _Courses(), _Catalog()).discover(
            "user", now=123
        )
