"""Persist Moodle course announcements per discipline as a best-effort snapshot.

The announcements of every Moodle course linked to a local discipline (the
canonical course and each metaturma, each labeled with its origin) are the
discussions of that course's ``news`` forum.  They are stored as one bounded
JSON string in ``courses/{courseId}/noticeSnapshots/moodle``, pinned first and
then newest first.  Per-user read state is never stored and no Moodle view is
logged.  A failed read or write keeps the previous snapshot of that course
only; other courses still refresh.
"""

import json
import re
from collections.abc import Mapping
from datetime import UTC, datetime
from hashlib import sha256
from typing import Any, Protocol

from course_repository import validate_course_id
from moodle_grade_snapshot import moodle_course_links
from moodle_structured_dates import announcement_order
from moodle_token_store import MoodleAuthorizationRequired, MoodleTokens
from sync_timing import Telemetry, _emit

NOTICE_SOURCE = "moodle"
MAX_NOTICES_JSON_BYTES = 300_000
_TERM = re.compile(r"20[2-9][0-9]-[12]")
_NOTICE_KEYS = frozenset(
    {
        "discussion_id",
        "post_id",
        "forum_id",
        "cmid",
        "moodle_course_id",
        "origin",
        "subject",
        "author",
        "created",
        "modified",
        "pinned",
        "has_attachment",
        "text",
        "url",
    }
)
_JSON_PREFIX = '{"notices":['
_JSON_SUFFIX = "]}"

Notice = dict[str, object]
Snapshot = tuple[str, str, list[Notice]]


class InvalidNoticeSnapshot(Exception):
    """A notice snapshot would violate the stored contract."""


class _Firestore(Protocol):
    def patch_user_document(
        self,
        *segments: str,
        fields: Mapping[str, Any],
        update_mask: tuple[str, ...] | None = None,
    ) -> dict[str, Any]: ...


class _Client(Protocol):
    def fetch_course_announcements(
        self, *, webservice_token: str, term: str, course_ids: list[int]
    ) -> dict[int, list[dict[str, object]] | None]: ...


class _Tokens(Protocol):
    def load(self, user_id: str, *, now: int) -> MoodleTokens | None: ...


class MoodleNoticeSnapshotRepository:
    """Write ``courses/{courseId}/noticeSnapshots/moodle`` for the verified user."""

    def __init__(self, firestore: _Firestore) -> None:
        self._firestore = firestore

    def save_batch(self, snapshots: list[Snapshot], *, captured_at: int) -> dict[str, str]:
        """Persist each course independently; return failures by course id."""

        updates = [build_update(*snapshot, captured_at=captured_at) for snapshot in snapshots]
        if len({path[1] for path, _ in updates}) != len(updates):
            raise InvalidNoticeSnapshot("duplicate notice snapshot course")
        failures: dict[str, str] = {}
        for path, fields in updates:
            try:
                self._firestore.patch_user_document(*path, fields=fields)
            except Exception as error:
                failures[path[1]] = type(error).__name__
        return failures


def build_update(
    course_id: str, term: str, notices: list[Notice], *, captured_at: int
) -> tuple[tuple[str, ...], dict[str, Any]]:
    """Return the Firestore path and typed fields for one course snapshot."""

    identifier = validate_course_id(course_id)
    if not isinstance(term, str) or _TERM.fullmatch(term) is None:
        raise InvalidNoticeSnapshot("invalid notice snapshot term")
    encoded = encode_notices(notices)
    return ("courses", identifier, "noticeSnapshots", NOTICE_SOURCE), {
        "schemaVersion": {"integerValue": "1"},
        "term": {"stringValue": term},
        "noticesJson": {"stringValue": encoded},
        "noticesHash": {"stringValue": sha256(encoded.encode()).hexdigest()},
        "capturedAt": {
            "timestampValue": datetime.fromtimestamp(captured_at, UTC).strftime(
                "%Y-%m-%dT%H:%M:%SZ"
            )
        },
        "announcementCount": {"integerValue": str(len(notices))},
    }


def encode_notices(notices: list[Notice]) -> str:
    """Encode validated, ordered notices compactly with sorted keys."""

    for notice in notices:
        if set(notice) != _NOTICE_KEYS or notice["origin"] not in {"canonical", "metaturma"}:
            raise InvalidNoticeSnapshot("invalid notice snapshot item")
    keys = [(notice["moodle_course_id"], notice["discussion_id"]) for notice in notices]
    if len(set(keys)) != len(keys) or notices != sorted(notices, key=announcement_order):
        raise InvalidNoticeSnapshot("invalid notice snapshot order")
    encoded = _encode(notices)
    if len(encoded.encode()) > MAX_NOTICES_JSON_BYTES:
        raise InvalidNoticeSnapshot("notice snapshot too large")
    return encoded


def _encode(notices: list[Notice]) -> str:
    return json.dumps(
        {"notices": notices}, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )


def fit_notices(notices: list[Notice]) -> tuple[list[Notice], int]:
    """Keep the leading (pinned, newest) notices that fit the stored size bound."""

    size = len((_JSON_PREFIX + _JSON_SUFFIX).encode())
    kept: list[Notice] = []
    for notice in notices:
        item = len(
            json.dumps(notice, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
        ) + (1 if kept else 0)
        if size + item > MAX_NOTICES_JSON_BYTES:
            break
        size += item
        kept.append(notice)
    return kept, len(notices) - len(kept)


class _Repository(Protocol):
    def save_batch(self, snapshots: list[Snapshot], *, captured_at: int) -> dict[str, str]: ...


class MoodleNoticeSnapshotService:
    """Read Moodle announcements once per sync and save them per linked discipline."""

    def __init__(
        self,
        client: _Client,
        tokens: _Tokens,
        repository: _Repository,
        *,
        telemetry: Telemetry | None = None,
    ) -> None:
        self._client = client
        self._tokens = tokens
        self._repository = repository
        self._telemetry = telemetry

    def sync(self, user_id: str, *, now: int, content: dict[str, object] | None) -> dict[str, int]:
        summary = {
            "updated": 0,
            "kept_previous": 0,
            "failed": 0,
            "trimmed_notices": 0,
        }
        courses = content.get("courses") if isinstance(content, dict) else None
        if not isinstance(courses, list) or any(not isinstance(item, dict) for item in courses):
            self._skipped("discovery_unavailable")
            return summary
        try:
            tokens = self._tokens.load(user_id, now=now)
        except MoodleAuthorizationRequired:
            tokens = None
        if tokens is None:
            self._skipped("moodle_token_unavailable")
            return summary
        linked = moodle_course_links(courses, term=tokens.term)
        if not linked:
            self._skipped("no_linked_courses")
            return summary
        reads = self._client.fetch_course_announcements(
            webservice_token=tokens.webservice_token,
            term=tokens.term,
            course_ids=sorted(
                {moodle_course_id for links in linked.values() for moodle_course_id, _ in links}
            ),
        )
        snapshots: list[Snapshot] = []
        for course_id, links in linked.items():
            notices = _course_notices(links, reads)
            if notices is None:
                # A Moodle course of this discipline could not be read.
                summary["kept_previous"] += 1
                continue
            kept, trimmed = fit_notices(notices)
            summary["trimmed_notices"] += trimmed
            snapshots.append((course_id, tokens.term, kept))
        failures = self._repository.save_batch(snapshots, captured_at=now)
        summary["failed"] = len(failures)
        summary["updated"] = len(snapshots) - len(failures)
        saved = [notice for _, _, notices in snapshots for notice in notices]
        _emit(
            self._telemetry,
            "moodle_notice_snapshot_completed",
            {
                "term": tokens.term,
                "linked_course_count": len(linked),
                "moodle_course_count": len(reads),
                "notice_count": len(saved),
                "pinned_notice_count": sum(bool(notice["pinned"]) for notice in saved),
                "metaturma_notice_count": sum(notice["origin"] == "metaturma" for notice in saved),
                "empty_course_count": sum(not notices for _, _, notices in snapshots),
                **summary,
                "failure_types": sorted(set(failures.values())),
                "consumer": "course_hub_notices",
            },
        )
        return summary

    def _skipped(self, reason: str) -> None:
        _emit(
            self._telemetry,
            "moodle_notice_snapshot_skipped",
            {"reason": reason, "preserved_existing_data": True},
        )


def _course_notices(
    links: list[tuple[int, str]], reads: dict[int, list[dict[str, object]] | None]
) -> list[Notice] | None:
    """Merge one discipline's labeled announcements, or ``None`` to keep the previous."""

    notices: list[Notice] = []
    for moodle_course_id, origin in links:
        read = reads.get(moodle_course_id)
        if read is None:
            return None
        notices.extend({**announcement, "origin": origin} for announcement in read)
    return sorted(notices, key=announcement_order)
