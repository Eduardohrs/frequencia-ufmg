import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/account_erasure.dart';
import 'package:frequencia_ufmg/data/document_store.dart';
import 'package:frequencia_ufmg/data/material_file_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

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
  _Backend(this.events, {this.error});
  final List<String> events;
  final Object? error;

  @override
  Future<void> deleteAccountData() async {
    if (error case final failure?) throw failure;
    events.add('backend');
  }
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

  test('stops device work only after the server accepts', () async {
    final store = _Store({
      'users/u1/courses': ['c1'],
    });
    await AccountErasure(
      userId: 'u1',
      store: store,
      backend: _Backend(store.events),
    ).erase(afterBackendAccepted: () async => store.events.add('device'));
    expect(store.events.take(2), ['backend', 'device']);
    expect(store.batches, isNotEmpty);

    final refused = _Store({
      'users/u1/courses': ['c1'],
    });
    var stopped = false;
    await expectLater(
      AccountErasure(
        userId: 'u1',
        store: refused,
        backend: _Backend(
          refused.events,
          error: const PythonBackendException(PythonBackendError.syncRunning),
        ),
      ).erase(afterBackendAccepted: () async => stopped = true),
      throwsA(isA<PythonBackendException>()),
    );
    expect(stopped, isFalse);
    expect(refused.batches, isEmpty);
  });

  test('local cleanup keeps other accounts on the device', () async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    final preferences = SharedPreferencesAsync();
    for (final key in [
      'course_draft.v1.dWlkLWE.c2Vzc2lvbi0x',
      'academic_schedule.v1.dWlkLWE.Y291cnNl',
      'course_visuals.v1.uid-a',
      'material_scope.v1.uid-a.course-1',
      'course_draft.v1.uid-b.session-1',
      'course_visuals.v1.uid-ab',
      'attendance.campus.v1',
    ]) {
      await preferences.setString(key, 'x');
    }

    await clearAccountPreferences(preferences, 'uid-a');
    expect(await preferences.getKeys(), {
      'course_draft.v1.uid-b.session-1',
      'course_visuals.v1.uid-ab',
      'attendance.campus.v1',
    });
    // Nothing of that account left: a second run is a no-op.
    await clearAccountPreferences(preferences, 'uid-a');
    expect(await preferences.getKeys(), hasLength(3));
  });

  test('material cleanup always releases the cache', () async {
    final cache = _Materials();
    await clearAccountMaterials(cache);
    expect((cache.cleared, cache.disposed), (true, true));

    final failing = _Materials(fail: true);
    await expectLater(clearAccountMaterials(failing), throwsStateError);
    expect(failing.disposed, isTrue);
  });
}

final class _Materials implements MaterialFileCache {
  _Materials({this.fail = false});

  final bool fail;
  bool cleared = false;
  bool disposed = false;

  @override
  bool get isAvailable => true;

  @override
  Future<void> clear() async {
    if (fail) throw StateError('disk');
    cleared = true;
  }

  @override
  void dispose() => disposed = true;

  @override
  Future<List<CachedMaterialFile>> list() => throw UnimplementedError();

  @override
  Future<CachedMaterialFile> save(MaterialDownload download) =>
      throw UnimplementedError();

  @override
  Future<void> open(String id) => throw UnimplementedError();

  @override
  Future<void> remove(String id) => throw UnimplementedError();
}
