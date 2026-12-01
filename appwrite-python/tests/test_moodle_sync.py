from threading import Event

import pytest

from moodle_structured_dates import InvalidMoodleResponse, MoodleUnavailable
from moodle_sync import MoodleSyncService
from moodle_token_store import MoodleTokenStoreUnavailable
from ufmg_session_store import UFMGReauthenticationRequired, UFMGSessionStoreUnavailable


class _Stage:
    def __init__(self, result: object) -> None:
        self.result = result
        self.calls: list[tuple[str, int]] = []

    def _run(self, user_id: str, now: int) -> object:
        self.calls.append((user_id, now))
        if isinstance(self.result, Exception):
            raise self.result
        return self.result

    def import_dates(self, user_id: str, *, now: int) -> dict[str, int]:
        return self._run(user_id, now)  # type: ignore[return-value]

    def discover(self, user_id: str, *, now: int) -> dict[str, object]:
        return self._run(user_id, now)  # type: ignore[return-value]

    def probe(self, user_id: str, *, now: int) -> dict[str, bool | str]:
        return self._run(user_id, now)  # type: ignore[return-value]


def test_sync_returns_all_moodle_stages_from_one_operation() -> None:
    dates = _Stage({"created": 2})
    content = _Stage({"candidate_total": 8})
    capabilities = _Stage({"direct_download_supported": True})

    result = MoodleSyncService(dates, content, capabilities, connection_count=lambda: 1).sync(
        "user-1", now=42
    )

    assert result == {
        "dates": {"created": 2},
        "content": {"candidate_total": 8},
        "capabilities": {"direct_download_supported": True},
        "saml_connections": 1,
    }
    assert dates.calls == content.calls == capabilities.calls == [("user-1", 42)]


@pytest.mark.parametrize(
    "failure",
    [
        InvalidMoodleResponse(),
        MoodleTokenStoreUnavailable(),
        MoodleUnavailable(),
        UFMGSessionStoreUnavailable(),
        TypeError(),
        ValueError(),
    ],
)
def test_sync_keeps_dates_and_content_when_capability_probe_is_optional(
    failure: Exception,
) -> None:
    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage(failure),
    ).sync("user-1", now=42)

    assert result["capabilities"] is None


def test_sync_preserves_reauthentication_as_a_required_failure() -> None:
    service = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage(UFMGReauthenticationRequired()),
    )

    with pytest.raises(UFMGReauthenticationRequired):
        service.sync("user-1", now=42)


def test_sync_reports_each_moodle_stage_including_optional_failure() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    ticks = iter([0.0, 0.4, 0.4, 1.1, 1.1, 1.3])
    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage(MoodleUnavailable("maintenance")),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        monotonic=lambda: next(ticks),
    ).sync("user-1", now=42)

    assert result["capabilities"] is None
    assert [event for event, _ in events[:3]] == [
        "academic_sync_stage_completed",
        "academic_sync_stage_completed",
        "academic_sync_stage_failed",
    ]
    assert events[:3] == [
        ("academic_sync_stage_completed", {"stage": "moodle_date_import", "duration_ms": 400}),
        (
            "academic_sync_stage_completed",
            {"stage": "moodle_content_discovery", "duration_ms": 700},
        ),
        (
            "academic_sync_stage_failed",
            {
                "stage": "moodle_capability_probe",
                "duration_ms": 200,
                "exception_type": "MoodleUnavailable",
                "reason": "maintenance",
            },
        ),
    ]
    assert [event for event, _ in events[3:]] == [
        "academic_sync_lineage",
        "academic_sync_lineage",
    ]
    assert events[3][1]["source"] == "moodle_calendar"
    assert events[4][1]["source"] == "moodle_activity_snapshot"


@pytest.mark.parametrize("failure", [False, True])
def test_sync_saves_activity_snapshots_and_reports_failure_without_losing_other_stages(failure):
    logs = []
    seen_content = []

    def capture(user, now, content=None):
        assert (user, now) == ("owner", 42)
        seen_content.append(content)
        if failure:
            raise OSError("snapshot database unavailable")
        return {"updated": 1, "failed": 0, "failed_courses": []}

    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({}),
        snapshot_sync=capture,
        telemetry=lambda event, fields: logs.append((event, fields)),
    ).sync("owner", now=42)
    assert result["dates"] == {"created": 1}
    assert result["activities"]["failed"] == int(failure)
    # The snapshot stage receives the same discovery result from this run.
    assert seen_content == [{"candidate_total": 2}]
    assert any(
        fields["stage"] == "moodle_activity_snapshots" and "duration_ms" in fields
        for _, fields in logs
    )


def test_parallel_sync_runs_independent_stages_and_emits_dependency_graph() -> None:
    logs: list[tuple[str, dict[str, object]]] = []
    seen_content: list[dict[str, object] | None] = []

    def capture(user: str, now: int, content: dict[str, object] | None = None) -> dict[str, object]:
        assert (user, now) == ("owner", 42)
        seen_content.append(content)
        return {"updated": 2, "failed": 0, "failed_courses": []}

    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        snapshot_sync=capture,
        telemetry=lambda event, fields: logs.append((event, dict(fields))),
        parallel_stages=True,
    ).sync("owner", now=42)

    assert result["activities"] == {"updated": 2, "failed": 0, "failed_courses": []}
    assert seen_content == [{"candidate_total": 2}]
    graph = [fields for event, fields in logs if event == "sync_span_graph"]
    assert graph and graph[0]["root"] == "moodle"
    assert any(
        node["name"] == "moodle_activity_snapshots"
        and node["depends_on"] == ["moodle_content_discovery"]
        for node in graph[0]["nodes"]
    )
    assert any(
        node["name"] == "moodle_capability_probe"
        and node["depends_on"] == ["moodle_date_import", "moodle_content_discovery"]
        for node in graph[0]["nodes"]
    )

    no_snapshot = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({}),
        parallel_stages=True,
    ).sync("owner", now=42)
    assert "activities" not in no_snapshot


def test_parallel_capability_probe_waits_for_token_reads_to_finish() -> None:
    dates_finished = Event()
    content_finished = Event()

    class Dates:
        def import_dates(self, _user: str, *, now: int) -> dict[str, int]:
            assert now == 42
            dates_finished.set()
            return {"created": 0}

    class Content:
        def discover(self, _user: str, *, now: int) -> dict[str, object]:
            assert now == 42
            content_finished.set()
            return {"courses": []}

    class Capabilities:
        def probe(self, _user: str, *, now: int) -> dict[str, bool | str]:
            assert now == 42
            assert dates_finished.is_set()
            assert content_finished.is_set()
            return {"direct_download_supported": True}

    result = MoodleSyncService(
        Dates(), Content(), Capabilities(), parallel_stages=True
    ).sync("owner", now=42)

    assert result["capabilities"] == {"direct_download_supported": True}


@pytest.mark.parametrize("parallel_stages", [False, True])
def test_sync_notifies_plan_importer_when_content_is_discovered(parallel_stages: bool) -> None:
    discovered: list[dict[str, object]] = []
    content = {"courses": []}

    result = MoodleSyncService(
        _Stage({"created": 0}),
        _Stage(content),
        _Stage({"direct_download_supported": True}),
        parallel_stages=parallel_stages,
    ).sync("user-1", now=42, on_content_discovered=discovered.append)

    assert result["content"] is content
    assert discovered == [content]


@pytest.mark.parametrize("parallel_stages", [False, True])
def test_sync_reads_grades_once_after_discovery_without_changing_the_result(
    parallel_stages: bool,
) -> None:
    calls: list[tuple[str, int, object]] = []
    events: list[tuple[str, dict[str, object]]] = []

    def grade_sync(user_id: str, now: int, content: object = None) -> dict[str, int]:
        calls.append((user_id, now, content))
        return {"updated": 1}

    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        grade_sync=grade_sync,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        parallel_stages=parallel_stages,
    ).sync("user-1", now=42)

    assert calls == [("user-1", 42, {"candidate_total": 2})]
    # Installed clients validate exact keys: grades never enter the response.
    assert set(result) == {"dates", "content", "capabilities", "saml_connections"}
    assert any(
        event == "academic_sync_stage_completed" and fields["stage"] == "moodle_grade_snapshot"
        for event, fields in events
    )
    graphs = [fields for event, fields in events if event == "sync_span_graph"]
    if parallel_stages:
        assert {
            "name": "moodle_grade_snapshot",
            "depends_on": ["moodle_content_discovery"],
            "parallel_group": "after_content_discovery",
        } in graphs[0]["nodes"]  # type: ignore[operator]
    else:
        assert graphs == []


@pytest.mark.parametrize("parallel_stages", [False, True])
def test_grade_failure_never_fails_the_moodle_sync(parallel_stages: bool) -> None:
    events: list[tuple[str, dict[str, object]]] = []

    def grade_sync(user_id: str, now: int, content: object = None) -> dict[str, int]:
        raise InvalidMoodleResponse("nopermissions")

    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        grade_sync=grade_sync,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        parallel_stages=parallel_stages,
    ).sync("user-1", now=42)

    assert result["dates"] == {"created": 1}
    failed = [
        fields
        for event, fields in events
        if event == "academic_sync_stage_failed" and fields["stage"] == "moodle_grade_snapshot"
    ]
    assert failed[0]["reason"] == "nopermissions"


def test_parallel_span_graph_omits_grade_node_without_grade_stage() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        parallel_stages=True,
    ).sync("user-1", now=42)

    graph = next(fields for event, fields in events if event == "sync_span_graph")
    assert "moodle_grade_snapshot" not in [node["name"] for node in graph["nodes"]]  # type: ignore[attr-defined]


@pytest.mark.parametrize("parallel_stages", [False, True])
def test_sync_reads_notices_once_after_discovery_and_survives_their_failure(
    parallel_stages: bool,
) -> None:
    calls: list[tuple[str, int, object]] = []
    events: list[tuple[str, dict[str, object]]] = []

    def notice_sync(user_id: str, now: int, content: object = None) -> dict[str, int]:
        calls.append((user_id, now, content))
        raise MoodleUnavailable("down")

    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        grade_sync=lambda user_id, now, content=None: {"updated": 1},
        notice_sync=notice_sync,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        parallel_stages=parallel_stages,
    ).sync("user-1", now=42)

    assert calls == [("user-1", 42, {"candidate_total": 2})]
    # Notices never enter the response, whose keys installed clients validate.
    assert set(result) == {"dates", "content", "capabilities", "saml_connections"}
    assert any(
        event == "academic_sync_stage_failed" and fields["stage"] == "moodle_notice_snapshot"
        for event, fields in events
    )
    assert any(
        event == "academic_sync_stage_completed" and fields["stage"] == "moodle_grade_snapshot"
        for event, fields in events
    )
    graphs = [fields for event, fields in events if event == "sync_span_graph"]
    if parallel_stages:
        assert {
            "name": "moodle_notice_snapshot",
            "depends_on": ["moodle_content_discovery"],
            "parallel_group": "after_content_discovery",
        } in graphs[0]["nodes"]  # type: ignore[operator]
    else:
        assert graphs == []


def test_parallel_span_graph_omits_notice_node_without_notice_stage() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        parallel_stages=True,
    ).sync("user-1", now=42)

    graph = next(fields for event, fields in events if event == "sync_span_graph")
    assert "moodle_notice_snapshot" not in [node["name"] for node in graph["nodes"]]  # type: ignore[attr-defined]


@pytest.mark.parametrize("parallel_stages", [False, True])
def test_sync_reads_the_inbox_once_and_survives_its_failure(parallel_stages: bool) -> None:
    calls: list[tuple[str, int, object]] = []
    events: list[tuple[str, dict[str, object]]] = []

    def inbox_sync(user_id: str, now: int, content: object = None) -> dict[str, int]:
        calls.append((user_id, now, content))
        raise MoodleUnavailable("down")

    result = MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        notice_sync=lambda user_id, now, content=None: {"updated": 1},
        inbox_sync=inbox_sync,
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        parallel_stages=parallel_stages,
    ).sync("user-1", now=42)

    assert calls == [("user-1", 42, {"candidate_total": 2})]
    # The inbox never enters the response, whose keys installed clients validate.
    assert set(result) == {"dates", "content", "capabilities", "saml_connections"}
    assert any(
        event == "academic_sync_stage_failed" and fields["stage"] == "moodle_inbox_snapshot"
        for event, fields in events
    )
    graphs = [fields for event, fields in events if event == "sync_span_graph"]
    if parallel_stages:
        assert {
            "name": "moodle_inbox_snapshot",
            "depends_on": ["moodle_capability_probe"],
            "parallel_group": "after_content_discovery",
        } in graphs[0]["nodes"]  # type: ignore[operator]
    else:
        assert graphs == []


def test_parallel_span_graph_omits_inbox_node_without_inbox_stage() -> None:
    events: list[tuple[str, dict[str, object]]] = []
    MoodleSyncService(
        _Stage({"created": 1}),
        _Stage({"candidate_total": 2}),
        _Stage({"direct_download_supported": True}),
        telemetry=lambda event, fields: events.append((event, dict(fields))),
        parallel_stages=True,
    ).sync("user-1", now=42)

    graph = next(fields for event, fields in events if event == "sync_span_graph")
    assert "moodle_inbox_snapshot" not in [node["name"] for node in graph["nodes"]]  # type: ignore[attr-defined]
