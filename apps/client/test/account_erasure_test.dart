import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/account_erasure.dart';
import 'package:frequencia_ufmg/data/document_store.dart';

final class _Store implements DocumentStore {
  _Store(this.collections);

  final Map<String, List<String>> collections;
  final batches = <List<String>>[];
  final events = <String>[];

  @override
  Future<List<StoredDocument>> list(String collectionPath) async => [
    for (final id in collections[collectionPath] ?? const <String>[])
      StoredDocument(id: id, data: const {}),
  ];

  @override
  Future<void> deleteAll(Iterable<String> documentPaths) async {
    final batch = documentPaths.toList();
    batches.add(batch);
    events.add('delete:${batch.length}');
  }

  @override
  Future<void> set(String documentPath, Map<String, Object?> data) =>
      throw UnimplementedError();

  @override
  Future<void> update(String documentPath, Map<String, Object?> data) =>
      throw UnimplementedError();
}

final class _Backend implements BackendAccountGateway {
  _Backend(this.events);
  final List<String> events;

  @override
  Future<void> deleteAccountData() async => events.add('backend');
}

void main() {
  test(
    'erases backend data, every course tree, user docs and logs last',
    () async {
      final store = _Store({
        'users/u1/courses': ['c1', 'c2'],
        'users/u1/courses/c1/sessions': ['s1', 's2'],
        'users/u1/courses/c1/syncState': ['plan'],
        'users/u1/courses/c2/meetings': ['m1'],
        'users/u1/moodleInbox': ['current'],
        'users/u1/credentialLifetimeEvents': ['e1'],
        'users/u1/logs': [for (var i = 0; i < 401; i++) 'log$i'],
      });
      final cleaned = <String>[];
      await AccountErasure(
        userId: 'u1',
        store: store,
        backend: _Backend(store.events),
        localCleanup: [() async => cleaned.add('vault')],
      ).erase();

      expect(store.events.first, 'backend');
      final deleted = store.batches.expand((batch) => batch).toList();
      expect(
        deleted,
        containsAll([
          'users/u1/courses/c1/sessions/s1',
          'users/u1/courses/c1/sessions/s2',
          'users/u1/courses/c1/syncState/plan',
          'users/u1/courses/c2/meetings/m1',
          'users/u1/courses/c1',
          'users/u1/courses/c2',
          'users/u1/moodleInbox/current',
          'users/u1/credentialLifetimeEvents/e1',
          'users/u1/syncJobs/current',
          'users/u1/credentialState/moodle_token',
          'users/u1/logs/log400',
        ]),
      );
      expect(
        deleted.indexOf('users/u1/courses/c1/sessions/s1'),
        lessThan(deleted.indexOf('users/u1/courses/c1')),
      );
      expect(store.batches.every((batch) => batch.length <= 400), isTrue);
      expect(store.batches.reversed.take(2).map((b) => b.length), [1, 400]);
      expect(store.batches.every((batch) => batch.isNotEmpty), isTrue);
      expect(cleaned, ['vault']);
    },
  );

  test('runs every local cleanup and rethrows the first failure', () async {
    final ran = <String>[];
    final erasure = AccountErasure(
      userId: 'u1',
      store: _Store({}),
      localCleanup: [
        () async {
          ran.add('a');
          throw StateError('a failed');
        },
        () async => ran.add('b'),
        () async => throw StateError('c failed'),
      ],
    );

    await expectLater(
      erasure.erase(),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'a failed'),
      ),
    );
    expect(ran, ['a', 'b']);
  });
}
