import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/document_store.dart';
import 'package:frequencia_ufmg/data/moodle_inbox_snapshot.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'helpers/moodle_inbox_fixture.dart';

void main() {
  setUp(
    () => SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty(),
  );

  test('decodes conversations with their latest message', () {
    final snapshot = MoodleInboxSnapshot.fromFirestore(inboxDocument());

    expect(snapshot.term, '2026-2');
    expect(snapshot.capturedAt, inboxCapturedAt);
    expect(snapshot.unreadCount, 3);
    final first = snapshot.conversations.first;
    expect(first.conversationId, 3);
    expect(first.isGroup, isFalse);
    expect(first.name, 'Professora Ana');
    expect(first.unreadCount, 2);
    expect(first.favourite, isTrue);
    expect(first.muted, isFalse);
    expect(first.lastMessage!.messageId, 1003);
    expect(first.lastMessage!.text, 'Olá, tudo bem?');
    expect(
      first.lastMessage!.time,
      DateTime.fromMillisecondsSinceEpoch(1789000003 * 1000, isUtc: true),
    );
    expect(first.lastMessage!.fromMe, isFalse);
    expect(
      first.url,
      Uri.parse('https://virtual.ufmg.br/20262/message/index.php?convid=3'),
    );
    final group = snapshot.conversations.last;
    expect(group.isGroup, isTrue);
    expect(group.lastMessage!.fromMe, isTrue);

    final roundTrip = MoodleInboxSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(jsonEncode(snapshot)) as Map),
    );
    expect(jsonEncode(roundTrip), jsonEncode(snapshot));
    final empty = MoodleInboxSnapshot.fromFirestore(
      inboxDocument(
        conversations: [inboxConversation(name: null, withMessage: false)],
      ),
    );
    expect(empty.conversations.single.name, isNull);
    expect(empty.conversations.single.lastMessage, isNull);
    expect(
      MoodleInboxSnapshot.fromFirestore(
        inboxDocument(conversations: []),
      ).conversations,
      isEmpty,
    );
  });

  test('rejects stored values outside the contract', () {
    Map<String, Object?> withMessage(Map<String, Object?> message) => {
      ...inboxConversation(),
      'last_message': {
        ...(inboxConversation()['last_message']! as Map<String, Object?>),
        ...message,
      },
    };
    final invalid = <Map<String, Object?>>[
      {...inboxDocument(), 'schemaVersion': 2},
      {...inboxDocument(), 'term': '2026-3'},
      {...inboxDocument(), 'capturedAt': '2026-09-21'},
      {...inboxDocument(), 'conversationsJson': 3},
      {...inboxDocument(), 'conversationsJson': '{"conversations":{}}'},
      inboxDocument(count: 3),
      inboxDocument(unread: 4),
      for (final value in <Map<String, Object?>>[
        {...inboxConversation(), 'conversation_id': 0},
        {...inboxConversation(), 'conversation_id': '1'},
        {...inboxConversation(), 'type': 'self'},
        {...inboxConversation(), 'name': ''},
        {...inboxConversation(), 'name': 3},
        {...inboxConversation(), 'unread_count': -1},
        {...inboxConversation(), 'unread_count': null},
        {...inboxConversation(), 'favourite': 1},
        {...inboxConversation(), 'muted': null},
        {...inboxConversation(), 'last_message': 'x'},
        {...inboxConversation(), 'url': 3},
        {
          ...inboxConversation(),
          'url': 'http://virtual.ufmg.br/20262/message/index.php?convid=1',
        },
        {
          ...inboxConversation(),
          'url': 'https://evil.example/20262/message/index.php?convid=1',
        },
        {
          ...inboxConversation(),
          'url': 'https://virtual.ufmg.br/20262/message/edit.php?convid=1',
        },
        {
          ...inboxConversation(),
          'url': 'https://virtual.ufmg.br/20262/message/index.php?convid=2',
        },
        withMessage({'message_id': 0}),
        withMessage({'text': null}),
        withMessage({'time': -1}),
        withMessage({'time': '1'}),
        withMessage({'from_me': 1}),
      ])
        inboxDocument(conversations: [value], count: 1, unread: 0),
    ];
    for (final data in invalid) {
      expect(
        () => MoodleInboxSnapshot.fromFirestore(data),
        throwsFormatException,
        reason: '$data',
      );
    }
  });

  group('repository', () {
    late _Store store;
    late _Logger logger;
    late FirestoreMoodleInboxRepository repository;

    setUp(() {
      store = _Store();
      logger = _Logger();
      repository = FirestoreMoodleInboxRepository(
        userId: 'owner',
        store: store,
        logger: logger,
      );
    });

    test('reads the current document and caches it per account', () async {
      store.documents = [
        StoredDocument(id: 'other', data: const {'schemaVersion': 9}),
        StoredDocument(id: 'current', data: inboxDocument()),
      ];

      final snapshot = await repository.readInbox();

      expect(store.listed, ['users/owner/moodleInbox']);
      expect(snapshot!.conversations, hasLength(2));
      expect(logger.events, ['moodle_inbox_read_succeeded']);
      expect(logger.parameters.single['conversation_count'], 2);
      expect(logger.parameters.single['unread_count'], 3);
      // Names and message text never reach telemetry.
      expect(
        logger.parameters.single.values.whereType<String>().any(
          (value) =>
              value.contains('Ana') ||
              value.contains('tudo') ||
              value.contains('Grupo'),
        ),
        isFalse,
      );
      final cached = await MoodleInboxSnapshotCache().read('owner');
      expect(cached!.conversations.first.conversationId, 3);
      expect(await MoodleInboxSnapshotCache().read('other'), isNull);
    });

    test('offline reading falls back to the saved copy', () async {
      store.documents = [StoredDocument(id: 'current', data: inboxDocument())];
      await repository.readInbox();
      store.error = StateError('offline');

      final snapshot = await repository.readInbox();

      expect(snapshot!.capturedAt, inboxCapturedAt);
      expect(logger.errors, ['moodle_inbox_read']);
    });

    test('without a saved copy the failure propagates', () async {
      store.error = StateError('offline');
      await expectLater(repository.readInbox(), throwsStateError);
      store.error = null;
      store.documents = [
        StoredDocument(id: 'current', data: const {'schemaVersion': 2}),
      ];
      await expectLater(repository.readInbox(), throwsFormatException);
    });

    test('a removed snapshot clears the saved copy', () async {
      store.documents = [StoredDocument(id: 'current', data: inboxDocument())];
      await repository.readInbox();
      store.documents = [];

      expect(await repository.readInbox(), isNull);
      expect(logger.parameters.last['conversation_count'], 0);
      expect(logger.parameters.last['unread_count'], 0);
      expect(await MoodleInboxSnapshotCache().read('owner'), isNull);
    });

    test('a cache write failure does not hide the remote inbox', () async {
      store.documents = [StoredDocument(id: 'current', data: inboxDocument())];
      final failing = FirestoreMoodleInboxRepository(
        userId: 'owner',
        store: store,
        logger: logger,
        cache: MoodleInboxSnapshotCache(preferences: _FailingPreferences()),
      );

      expect((await failing.readInbox())!.conversations, hasLength(2));
      expect(logger.errors, ['moodle_inbox_cache_write']);
      store.error = StateError('offline');
      await expectLater(failing.readInbox(), throwsStateError);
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
