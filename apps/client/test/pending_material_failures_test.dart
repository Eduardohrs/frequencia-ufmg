import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/material_file_cache.dart';
import 'package:frequencia_ufmg/data/material_preparation_failure_cache.dart';
import 'package:frequencia_ufmg/data/material_scope_cache.dart';
import 'package:frequencia_ufmg/features/notifications/pending_material_failures.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

final _now = DateTime.utc(2026, 12, 1);

CourseRecord _course(String id, String code) => CourseRecord(
  id: id,
  code: code,
  name: code,
  workload: 60,
  term: '2026-2',
  createdAt: _now,
  updatedAt: _now,
);

MaterialPreparationFailureRecord _record(String id, String courseCode) {
  final parts = id.split('/');
  return MaterialPreparationFailureRecord(
    materialId: id,
    materialName: 'Material ${parts[2]}',
    term: parts[0],
    moodleCourseId: parts[1],
    sourceId: parts[2],
    courseCode: courseCode,
    code: 'unavailable',
    at: '2026-12-01T10:00:00.000Z',
  );
}

void main() {
  setUp(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });

  test('joins preparation and native failures to their discipline', () async {
    await MaterialPreparationFailureCache().recordAll('user-1', [
      _record('2026-2/3701/102', 'DCC203'),
      _record('2026-2/9000/300', 'mat001'),
      _record('2026-2/9100/400', 'ELE999'),
    ]);
    await MaterialScopeCache().write('user-1', 'poo', {'2026-2/3701/'});
    final queue = _Queue([
      const MaterialDownloadProgress(
        id: '2026-2/3701/105/Lista.pdf',
        name: 'Lista.pdf',
        state: MaterialDownloadState.failed,
        downloaded: 0,
        total: 0,
        failureCode: 'upstream_404',
      ),
      const MaterialDownloadProgress(
        id: '2026-2/3701/106/Andamento.pdf',
        name: 'Andamento.pdf',
        state: MaterialDownloadState.running,
        downloaded: 1,
        total: 2,
      ),
    ]);
    final logger = _Logger();
    final failures = await loadPendingMaterialFailures(
      userId: 'user-1',
      courses: [_course('poo', 'DCC203'), _course('calc', 'MAT001')],
      logger: logger,
      createCache: (_) => queue,
    );
    expect(
      [for (final f in failures) (f.id, f.name, f.code, f.courseId)],
      [
        ('2026-2/3701/102', 'Material 102', 'unavailable', 'poo'),
        // No saved scope yet: the course code and term identify it.
        ('2026-2/9000/300', 'Material 300', 'unavailable', 'calc'),
        ('2026-2/9100/400', 'Material 400', 'unavailable', null),
        ('2026-2/3701/105/Lista.pdf', 'Lista.pdf', 'upstream_404', 'poo'),
      ],
    );
    expect(queue.disposed, isTrue);
    expect(logger.contexts, isEmpty);
  });

  test('nothing failed means no scope reads and an empty list', () async {
    final failures = await loadPendingMaterialFailures(
      userId: 'user-1',
      courses: [_course('poo', 'DCC203')],
      logger: _Logger(),
      createCache: (_) => const DisabledMaterialFileCache(),
    );
    expect(failures, isEmpty);
  });

  test('each unreadable source is logged and skipped', () async {
    await MaterialPreparationFailureCache().recordAll('user-1', [
      _record('2026-2/3701/102', 'DCC203'),
    ]);
    final prefs = SharedPreferencesAsyncPlatform.instance!;
    await prefs.setString(
      'material_scope.v1.user-1.poo',
      'not json',
      const SharedPreferencesOptions(),
    );
    final logger = _Logger();
    final failures = await loadPendingMaterialFailures(
      userId: 'user-1',
      courses: [_course('poo', 'DCC203')],
      logger: logger,
      scopes: MaterialScopeCache(),
      createCache: (_) => _Queue(const [], fail: true),
    );
    expect(failures.single.courseId, 'poo');
    expect(logger.contexts, hasLength(2));

    await prefs.setString(
      'material_preparation_failures.v1.user-1',
      'not json',
      const SharedPreferencesOptions(),
    );
    final broken = _Logger();
    expect(
      await loadPendingMaterialFailures(
        userId: 'user-1',
        courses: const [],
        logger: broken,
        preparation: MaterialPreparationFailureCache(),
        createCache: (_) => const DisabledMaterialFileCache(),
      ),
      isEmpty,
    );
    expect(broken.contexts, hasLength(1));
  });

  test('uses the platform cache by default', () async {
    expect(
      await loadPendingMaterialFailures(
        userId: 'user-1',
        courses: const [],
        logger: _Logger(),
      ),
      isEmpty,
    );
  });
}

final class _Queue
    implements MaterialFileCache, BackgroundMaterialDownloadQueue {
  _Queue(this.items, {this.fail = false});
  final List<MaterialDownloadProgress> items;
  final bool fail;
  bool disposed = false;

  @override
  Future<List<MaterialDownloadProgress>> listDownloads() async {
    if (fail) throw StateError('channel');
    return items;
  }

  @override
  void dispose() => disposed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Logger implements AppLogger {
  final contexts = <String>[];

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {}

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async => contexts.add(context);
}
