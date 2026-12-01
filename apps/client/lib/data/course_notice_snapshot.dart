import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../observability/app_logger.dart';
import '../observability/audited_operation.dart';
import '../observability/operation_diagnostics.dart';
import 'document_store.dart';
import 'firestore_schema.dart';

/// One announcement of a Moodle course linked to the discipline (a
/// discussion of that course's "Avisos" forum).
///
/// [forumId] is the forum instance id and [cmid] its course-module id; they
/// are different Moodle ids and are never interchanged. Per-user read state
/// is not stored.
final class MoodleNotice {
  const MoodleNotice({
    required this.discussionId,
    required this.postId,
    required this.forumId,
    required this.cmid,
    required this.moodleCourseId,
    required this.origin,
    required this.created,
    required this.modified,
    required this.url,
    this.subject,
    this.author,
    this.pinned = false,
    this.hasAttachment = false,
    this.text = '',
  });

  factory MoodleNotice.fromJson(Map<String, Object?> value) {
    int id(String key) {
      final field = value[key];
      if (field is! int || field < 1) {
        throw const FormatException('Invalid Moodle notice id');
      }
      return field;
    }

    DateTime epoch(String key) {
      final field = value[key];
      if (field is! int || field < 0) {
        throw const FormatException('Invalid Moodle notice time');
      }
      return DateTime.fromMillisecondsSinceEpoch(field * 1000, isUtc: true);
    }

    String? optionalText(String key) {
      final field = value[key];
      if (field == null) return null;
      if (field is! String || field.isEmpty) {
        throw const FormatException('Invalid Moodle notice text');
      }
      return field;
    }

    final origin = value['origin'];
    final pinned = value['pinned'];
    final attachment = value['has_attachment'];
    final text = value['text'];
    final url = value['url'];
    final uri = url is String ? Uri.tryParse(url) : null;
    if (!const {'canonical', 'metaturma'}.contains(origin) ||
        pinned is! bool ||
        attachment is! bool ||
        text is! String ||
        uri == null ||
        !_isMoodleDiscussion(uri)) {
      throw const FormatException('Invalid Moodle notice');
    }
    return MoodleNotice(
      discussionId: id('discussion_id'),
      postId: id('post_id'),
      forumId: id('forum_id'),
      cmid: id('cmid'),
      moodleCourseId: id('moodle_course_id'),
      origin: origin! as String,
      subject: optionalText('subject'),
      author: optionalText('author'),
      created: epoch('created'),
      modified: epoch('modified'),
      pinned: pinned,
      hasAttachment: attachment,
      text: text,
      url: uri,
    );
  }

  final int discussionId;
  final int postId;
  final int forumId;
  final int cmid;
  final int moodleCourseId;
  final String origin;
  final String? subject;
  final String? author;
  final DateTime created;
  final DateTime modified;
  final bool pinned;
  final bool hasAttachment;
  final String text;
  final Uri url;

  bool get isMetaturma => origin == 'metaturma';

  Map<String, Object?> toJson() => {
    'discussion_id': discussionId,
    'post_id': postId,
    'forum_id': forumId,
    'cmid': cmid,
    'moodle_course_id': moodleCourseId,
    'origin': origin,
    'subject': subject,
    'author': author,
    'created': created.millisecondsSinceEpoch ~/ 1000,
    'modified': modified.millisecondsSinceEpoch ~/ 1000,
    'pinned': pinned,
    'has_attachment': hasAttachment,
    'text': text,
    'url': url.toString(),
  };
}

/// Only Moodle UFMG discussion pages are opened from a saved notice.
bool _isMoodleDiscussion(Uri uri) =>
    uri.scheme == 'https' &&
    uri.host == 'virtual.ufmg.br' &&
    RegExp(r'^/20[2-9][0-9][12]/mod/forum/discuss\.php$').hasMatch(uri.path) &&
    RegExp(r'^d=[1-9][0-9]*$').hasMatch(uri.query);

/// Last saved Moodle announcements for one discipline (source "Moodle"),
/// pinned first and then newest first, as the backend stored them.
final class MoodleNoticeSnapshot {
  const MoodleNoticeSnapshot({
    required this.term,
    required this.capturedAt,
    required this.notices,
  });

  /// Decodes `users/{uid}/courses/{id}/noticeSnapshots/moodle`.
  factory MoodleNoticeSnapshot.fromFirestore(Map<String, Object?> data) {
    if (data['schemaVersion'] != 1) {
      throw const FormatException('Invalid notice snapshot schema version');
    }
    final encoded = data['noticesJson'];
    final capturedAt = data['capturedAt'];
    if (encoded is! String || capturedAt is! Timestamp) {
      throw const FormatException('Invalid notice snapshot');
    }
    final snapshot = MoodleNoticeSnapshot._decode(
      term: data['term'],
      capturedAt: capturedAt.toDate().toUtc(),
      notices: (jsonDecode(encoded) as Map)['notices'],
    );
    if (data['announcementCount'] != snapshot.notices.length) {
      throw const FormatException('Invalid notice snapshot count');
    }
    return snapshot;
  }

  factory MoodleNoticeSnapshot.fromJson(Map<String, Object?> value) =>
      MoodleNoticeSnapshot._decode(
        term: value['term'],
        capturedAt: DateTime.parse(value['capturedAt'] as String).toUtc(),
        notices: value['notices'],
      );

  factory MoodleNoticeSnapshot._decode({
    required Object? term,
    required DateTime capturedAt,
    required Object? notices,
  }) {
    if (term is! String ||
        !RegExp(r'^20[2-9][0-9]-[12]$').hasMatch(term) ||
        notices is! List) {
      throw const FormatException('Invalid notice snapshot');
    }
    return MoodleNoticeSnapshot(
      term: term,
      capturedAt: capturedAt,
      notices: [
        for (final notice in notices)
          MoodleNotice.fromJson(Map<String, Object?>.from(notice as Map)),
      ],
    );
  }

  final String term;
  final DateTime capturedAt;
  final List<MoodleNotice> notices;

  Map<String, Object?> toJson() => {
    'term': term,
    'capturedAt': capturedAt.toUtc().toIso8601String(),
    'notices': [for (final notice in notices) notice.toJson()],
  };
}

abstract interface class CourseNoticeRepository {
  /// Returns the saved Moodle announcements, or `null` when none were saved.
  Future<MoodleNoticeSnapshot?> readMoodleNotices(String courseId);
}

/// Account/course scoped copy for offline reading.
final class CourseNoticeSnapshotCache {
  CourseNoticeSnapshotCache({SharedPreferencesAsync? preferences})
    : _preferences = preferences ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _preferences;

  String _key(String user, String course) =>
      'course_notice_snapshot.v1.${Uri.encodeComponent(user)}.${Uri.encodeComponent(course)}';

  Future<MoodleNoticeSnapshot?> read(String user, String course) async {
    final value = await _preferences.getString(_key(user, course));
    if (value == null) return null;
    return MoodleNoticeSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(value) as Map),
    );
  }

  Future<void> write(
    String user,
    String course,
    MoodleNoticeSnapshot? snapshot,
  ) => snapshot == null
      ? _preferences.remove(_key(user, course))
      : _preferences.setString(_key(user, course), jsonEncode(snapshot));
}

final class FirestoreCourseNoticeRepository implements CourseNoticeRepository {
  FirestoreCourseNoticeRepository({
    required this.userId,
    required this.store,
    required this.logger,
    CourseNoticeSnapshotCache? cache,
  }) : _cache = cache ?? CourseNoticeSnapshotCache();

  final String userId;
  final DocumentStore store;
  final AppLogger logger;
  final CourseNoticeSnapshotCache _cache;

  @override
  Future<MoodleNoticeSnapshot?> readMoodleNotices(String courseId) async {
    final watch = Stopwatch()..start();
    final fields = <String, Object>{
      'operation_id': newCorrelationId('course_notices'),
      'course_id': courseId,
      'source': 'moodle',
      'stage': 'store_read',
    };
    try {
      final documents = await store.list(
        '${FirestoreSchema.courseDocument(userId, courseId)}/noticeSnapshots',
      );
      fields['stage'] = 'notice_snapshot_decode';
      final document = documents.where((item) => item.id == 'moodle');
      final snapshot = document.isEmpty
          ? null
          : MoodleNoticeSnapshot.fromFirestore(document.first.data);
      fields['stage'] = 'cache_write';
      try {
        await _cache.write(userId, courseId, snapshot);
      } catch (error, stack) {
        recordOperationalFailure(
          logger,
          error,
          stack,
          'course_notices_cache_write',
          fields,
          failureCode: 'course_notices_cache_write_failed',
        );
      }
      emitOperationalEvent(logger, 'course_notices_read_succeeded', {
        ...fields,
        'stage': 'notice_snapshot_read',
        'duration_ms': watch.elapsedMilliseconds,
        'notice_count': snapshot?.notices.length ?? 0,
        'pinned_count':
            snapshot?.notices.where((notice) => notice.pinned).length ?? 0,
      });
      return snapshot;
    } catch (error, stack) {
      final cached = await _cache
          .read(userId, courseId)
          .catchError((Object _) => null);
      recordOperationalFailure(logger, error, stack, 'course_notices_read', {
        ...fields,
        'duration_ms': watch.elapsedMilliseconds,
        'retained_previous': cached != null,
      }, failureCode: 'course_notices_read_failed');
      if (cached == null) rethrow;
      return cached;
    }
  }
}
