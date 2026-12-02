from datetime import UTC, datetime
from typing import Any

import pytest

from course_repository import CourseRepository, DuplicateCourseCode, validate_course_id
from course_service import InvalidCourse, course_to_firestore


def _course(course_id: str = "course-1", code: str = "DCC203") -> dict[str, object]:
    return {
        "id": course_id,
        "code": code,
        "name": "POO",
        "workload": 1,
        "term": "2026-2",
        "starts_on": None,
        "ends_on": None,
        "created_at": "2026-10-04T12:00:00Z",
        "updated_at": "2026-10-04T12:00:00Z",
    }


def _document(course: dict[str, object]) -> dict[str, object]:
    return {
        "name": f"projects/p/databases/(default)/documents/users/u/courses/{course['id']}",
        "fields": course_to_firestore(course),
    }


class FakeFirestore:
    def __init__(self, courses: list[dict[str, object]] | None = None) -> None:
        self.courses = courses or []
        self.deleted: list[tuple[str, ...]] = []
        self.deleted_batches: list[list[tuple[str, ...]]] = []
        self.course_list_calls = 0
        self.children = {
            "meetings": [{"name": "root/meeting-1"}],
            "sessions": [{"name": "root/session-1"}],
            "academicDates": [{"name": "root/date-1"}],
            "materialCatalog": [{"name": "root/current"}],
            "teachingPlans": [{"name": "root/current"}],
            "activitySnapshots": [{"name": "root/current"}],
            "gradeSnapshots": [{"name": "root/diario"}, {"name": "root/moodle"}],
            "noticeSnapshots": [{"name": "root/moodle"}],
            "syncState": [
                {"name": "root/plan"},
                {"name": "root/activities"},
                {"name": "root/planPreference"},
            ],
        }

    def list_user_documents(self, *segments: str) -> list[dict[str, Any]]:
        if segments == ("courses",):
            self.course_list_calls += 1
            return self.courses
        return self.children[segments[-1]]

    def get_user_document(self, *segments: str) -> dict[str, Any]:
        identifier = segments[-1]
        return next(
            document
            for document in self.courses
            if str(document["name"]).endswith(f"/{identifier}")
        )

    def patch_user_document(self, *segments: str, fields: dict[str, Any]) -> dict[str, Any]:
        return {"name": f"root/{segments[-1]}", "fields": fields}

    def delete_user_document(self, *segments: str) -> None:
        self.deleted.append(segments)

    def delete_user_documents(self, paths: list[tuple[str, ...]]) -> None:
        self.deleted_batches.append(paths)


def test_repository_lists_sorted_courses_and_saves_updates() -> None:
    store = FakeFirestore([_document(_course("two", "MAT001")), _document(_course())])
    repository = CourseRepository(store)  # type: ignore[arg-type]

    assert [course["code"] for course in repository.list_courses()] == ["DCC203", "MAT001"]
    assert repository.save_course(_course())["id"] == "course-1"
    assert repository.get_course("course-1")["workload"] == 1


def test_repository_reuses_one_course_snapshot_until_a_write() -> None:
    store = FakeFirestore([_document(_course())])
    repository = CourseRepository(store)  # type: ignore[arg-type]

    assert repository.list_courses() == repository.list_courses()
    assert store.course_list_calls == 1
    assert repository.get_course("course-1")["code"] == "DCC203"
    store.courses.append(_document(_course("course-2", "MAT001")))
    assert repository.get_course("course-2")["code"] == "MAT001"

    repository.save_course(_course())
    repository.list_courses()

    assert store.course_list_calls == 2


def test_repository_rejects_duplicate_code_for_a_different_course() -> None:
    repository = CourseRepository(FakeFirestore([_document(_course())]))  # type: ignore[arg-type]

    with pytest.raises(DuplicateCourseCode):
        repository.save_course(_course("course-2"))


def test_repository_allows_only_current_or_next_term_for_new_courses() -> None:
    repository = CourseRepository(FakeFirestore(), now=lambda: datetime(2026, 10, 5, tzinfo=UTC))  # type: ignore[arg-type]

    with pytest.raises(InvalidCourse):
        repository.save_course({**_course(), "term": "2026-1"})

    assert repository.save_course({**_course(), "term": "2027-1"})["term"] == "2027-1"


def test_repository_keeps_old_existing_courses_editable() -> None:
    old = {**_course(), "term": "2026-1"}
    repository = CourseRepository(
        FakeFirestore([_document(old)]), now=lambda: datetime(2026, 10, 5, tzinfo=UTC)
    )  # type: ignore[arg-type]

    assert repository.save_course(old)["term"] == "2026-1"


def test_repository_cascades_children_before_course_delete() -> None:
    store = FakeFirestore()
    repository = CourseRepository(store)  # type: ignore[arg-type]

    repository.delete_course("course-1")

    assert store.deleted_batches == [
        [
            ("courses", "course-1", "meetings", "meeting-1"),
            ("courses", "course-1", "sessions", "session-1"),
            ("courses", "course-1", "academicDates", "date-1"),
            ("courses", "course-1", "materialCatalog", "current"),
            ("courses", "course-1", "teachingPlans", "current"),
            ("courses", "course-1", "activitySnapshots", "current"),
            ("courses", "course-1", "gradeSnapshots", "diario"),
            ("courses", "course-1", "gradeSnapshots", "moodle"),
            ("courses", "course-1", "noticeSnapshots", "moodle"),
            ("courses", "course-1", "syncState", "plan"),
            ("courses", "course-1", "syncState", "activities"),
            ("courses", "course-1", "syncState", "planPreference"),
            ("courses", "course-1"),
        ]
    ]


@pytest.mark.parametrize("value", [None, "", " x", "x/y", "x\\y", "x" * 129])
def test_course_id_validation_rejects_unsafe_values(value: object) -> None:
    with pytest.raises(InvalidCourse):
        validate_course_id(value)


@pytest.mark.parametrize(
    "document",
    [{}, {"name": 3, "fields": {}}, {"name": "root/id"}, {"name": "root/"}],
)
def test_repository_rejects_malformed_firestore_documents(document: dict[str, object]) -> None:
    repository = CourseRepository(FakeFirestore([document]))  # type: ignore[arg-type]

    with pytest.raises(InvalidCourse):
        repository.list_courses()


def test_old_client_preserves_nickname_but_null_removes_it() -> None:
    store = FakeFirestore([_document({**_course(), "nickname": "Minha POO"})])
    repo = CourseRepository(store)  # type: ignore[arg-type]
    assert repo.save_course(_course())["nickname"] == "Minha POO"
    assert "nickname" not in repo.save_course({**_course(), "nickname": None})
