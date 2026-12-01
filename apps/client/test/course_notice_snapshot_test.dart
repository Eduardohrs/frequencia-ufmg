import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/course_notice_snapshot.dart';
import 'package:frequencia_ufmg/data/document_store.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

final captured = DateTime.utc(2026, 9, 21, 14, 13);

Map<String, Object?> notice({
  int discussion = 2,
  String origin = 'canonical',
  bool pinned = false,
  String? subject = 'Prova remarcada',
  String? author = 'Professora Ana',
}) => {
  'discussion_id': discussion,
  'post_id': discussion + 5000,
  'forum_id': 11,
  'cmid': 1011,
  'moodle_course_id': origin == 'canonical' ? 101 : 301,
  'origin': origin,
  'subject': subject,
  'author': author,
  'created': 1789000000,
  'modified': 1789000100,
  'pinned': pinned,
  'has_attachment': false,
  'text': 'Olá, turma',
  'url': 'https://virtual.ufmg.br/20262/mod/forum/discuss.php?d=$discussion',
};

Map<String, Object?> firestoreSnapshot({
  List<Map<String, Object?>>? notices,
  Object? count,
}) {
  final values =
      notices ??
      [
        notice(discussion: 5, pinned: true),
        notice(discussion: 3, origin: 'metaturma', subject: null, author: null),
      ];
  return {
    'schemaVersion': 1,
    'term': '2026-2',
    'noticesJson': jsonEncode({'notices': values}),
    'noticesHash': 'a' * 64,
    'capturedAt': Timestamp.fromDate(captured),
    'announcementCount': count ?? values.length,
  };
}

void main() {
  setUp(
    () => SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty(),
  );

  test('decodes labeled notices with separate forum and module ids', () {
    final snapshot = MoodleNoticeSnapshot.fromFirestore(firestoreSnapshot());

    expect(snapshot.term, '2026-2');
    expect(snapshot.capturedAt, captured);
    final pinned = snapshot.notices.first;
    expect(pinned.pinned, isTrue);
    expect(pinned.forumId, 11);
    expect(pinned.cmid, 1011);
    expect(pinned.postId, 5005);
    expect(pinned.subject, 'Prova remarcada');
    expect(pinned.author, 'Professora Ana');
    expect(pinned.created, DateTime.utc(2026, 9, 10, 0, 26, 40));
    expect(pinned.modified, DateTime.utc(2026, 9, 10, 0, 28, 20));
    expect(pinned.hasAttachment, isFalse);
    expect(pinned.isMetaturma, isFalse);
    expect(
      pinned.url,
      Uri.parse('https://virtual.ufmg.br/20262/mod/forum/discuss.php?d=5'),
    );
    final metaturma = snapshot.notices.last;
    expect(metaturma.isMetaturma, isTrue);
    expect(metaturma.subject, isNull);
    expect(metaturma.author, isNull);

    final roundTrip = MoodleNoticeSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(jsonEncode(snapshot)) as Map),
    );
    expect(jsonEncode(roundTrip), jsonEncode(snapshot));
    expect(
      MoodleNoticeSnapshot.fromFirestore(
        firestoreSnapshot(notices: []),
      ).notices,
      isEmpty,
    );
  });

  test('rejects stored values outside the contract', () {
    final invalid = <Map<String, Object?>>[
      {...firestoreSnapshot(), 'schemaVersion': 2},
      {...firestoreSnapshot(), 'term': '2026-3'},
      {...firestoreSnapshot(), 'capturedAt': '2026-09-21'},
      {...firestoreSnapshot(), 'noticesJson': 3},
      {...firestoreSnapshot(), 'noticesJson': '{"notices":{}}'},
      firestoreSnapshot(count: 3),
      for (final value in <Map<String, Object?>>[
        {...notice(), 'discussion_id': 0},
        {...notice(), 'forum_id': '11'},
        {...notice(), 'created': -1},
        {...notice(), 'modified': '1'},
        {...notice(), 'origin': 'diario'},
        {...notice(), 'pinned': 1},
        {...notice(), 'has_attachment': null},
        {...notice(), 'text': null},
        {...notice(), 'subject': ''},
        {...notice(), 'author': 3},
        {...notice(), 'url': 3},
        {
          ...notice(),
          'url': 'http://virtual.ufmg.br/20262/mod/forum/discuss.php?d=2',
        },
        {
          ...notice(),
          'url': 'https://evil.example/20262/mod/forum/discuss.php?d=2',
        },
        {
          ...notice(),
          'url': 'https://virtual.ufmg.br/20262/mod/forum/view.php?d=2',
        },
        {
          ...notice(),
          'url': 'https://virtual.ufmg.br/20262/mod/forum/discuss.php?d=0',
        },
      ])
        firestoreSnapshot(notices: [value]),
    ];
    for (final data in invalid) {
      expect(
        () => MoodleNoticeSnapshot.fromFirestore(data),
        throwsFormatException,
        reason: '$data',
      );
    }
  });

  group('repository', () {
    late _Store store;
    late _Logger logger;
    late FirestoreCourseNoticeRepository repository;

    setUp(() {
      store = _Store();
      logger = _Logger();
      repository = FirestoreCourseNoticeRepository(
        userId: 'owner',
        store: store,
        logger: logger,
      );
    });

    test(
      'reads the Moodle source document and caches it per account',
      () async {
        store.documents = [
          StoredDocument(id: 'diario', data: const {'schemaVersion': 9}),
          StoredDocument(id: 'moodle', data: firestoreSnapshot()),
        ];

        final snapshot = await repository.readMoodleNotices('poo');

        expect(store.listed, ['users/owner/courses/poo/noticeSnapshots']);
        expect(snapshot!.notices, hasLength(2));
        expect(logger.events, ['course_notices_read_succeeded']);
        expect(logger.parameters.single['notice_count'], 2);
        expect(logger.parameters.single['pinned_count'], 1);
        expect(
          logger.parameters.single.values.whereType<String>().any(
            (value) => value.contains('Prova') || value.contains('Ana'),
          ),
          isFalse,
        );
        final cached = await CourseNoticeSnapshotCache().read('owner', 'poo');
        expect(cached!.notices.first.discussionId, 5);
        expect(await CourseNoticeSnapshotCache().read('other', 'poo'), isNull);
      },
    );

    test('offline reading falls back to the saved copy', () async {
      store.documents = [
        StoredDocument(id: 'moodle', data: firestoreSnapshot()),
      ];
      await repository.readMoodleNotices('poo');
      store.error = StateError('offline');

      final snapshot = await repository.readMoodleNotices('poo');

      expect(snapshot!.capturedAt, captured);
      expect(logger.errors, ['course_notices_read']);
    });

    test('without a saved copy the failure propagates', () async {
      store.error = StateError('offline');
      await expectLater(repository.readMoodleNotices('poo'), throwsStateError);
      store.error = null;
      store.documents = [
        StoredDocument(id: 'moodle', data: const {'schemaVersion': 2}),
      ];
      await expectLater(
        repository.readMoodleNotices('poo'),
        throwsFormatException,
      );
    });

    test('a removed snapshot clears the saved copy', () async {
      store.documents = [
        StoredDocument(id: 'moodle', data: firestoreSnapshot()),
      ];
      await repository.readMoodleNotices('poo');
      store.documents = [];

      expect(await repository.readMoodleNotices('poo'), isNull);
      expect(logger.parameters.last['notice_count'], 0);
      expect(logger.parameters.last['pinned_count'], 0);
      expect(await CourseNoticeSnapshotCache().read('owner', 'poo'), isNull);
    });

    test('a cache write failure does not hide the remote notices', () async {
      store.documents = [
        StoredDocument(id: 'moodle', data: firestoreSnapshot()),
      ];
      final failing = FirestoreCourseNoticeRepository(
        userId: 'owner',
        store: store,
        logger: logger,
        cache: CourseNoticeSnapshotCache(preferences: _FailingPreferences()),
      );

      expect((await failing.readMoodleNotices('poo'))!.notices, hasLength(2));
      expect(logger.errors, ['course_notices_cache_write']);
      store.error = StateError('offline');
      await expectLater(failing.readMoodleNotices('poo'), throwsStateError);
    });
  });
}

final class _Store implements DocumentStore {
  List<StoredDocument> documents = [];
  Object? error;
  final listed = <String>[];

  @override
  Future<List<StoredDocument>> list(String collectionPath) async {
    listed.add(collectionPath);
    if (error case final failure?) throw failure;
    return documents;
  }

  @override
  Future<void> set(String documentPath, Map<String, Object?> data) =>
      throw UnimplementedError();

  @override
  Future<void> update(String documentPath, Map<String, Object?> data) =>
      throw UnimplementedError();

  @override
  Future<void> deleteAll(Iterable<String> documentPaths) =>
      throw UnimplementedError();
}

final class _Logger implements AppLogger {
  final events = <String>[];
  final parameters = <Map<String, Object>>[];
  final errors = <String>[];

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {
    events.add(name);
    this.parameters.add(parameters ?? const {});
  }

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async => errors.add(context);
}

final class _FailingPreferences implements SharedPreferencesAsync {
  @override
  Future<String?> getString(String key) async =>
      throw StateError('storage unavailable');

  @override
  Future<void> setString(String key, String value) async =>
      throw StateError('storage unavailable');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
