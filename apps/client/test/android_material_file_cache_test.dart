import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/android_material_file_cache.dart';
import 'package:frequencia_ufmg/data/failure_reason.dart';
import 'package:frequencia_ufmg/data/material_batch_report.dart';
import 'package:frequencia_ufmg/data/material_file_cache.dart';

void main() {
  test(
    'protects preparation before its first request and releases it on failure',
    () async {
      final calls = <String>[];
      final arguments = <Object?>[];
      final cache = AndroidMaterialFileCache(
        delegate: _Cache(),
        namespace: '0123456789abcdef01234567',
        invokeMethod: <T>(method, [args]) async {
          calls.add(method);
          arguments.add(args);
          return null;
        },
      );
      final failure = StateError('upstream unavailable');
      await expectLater(
        cache.prepareInBackground<void>(() async {
          expect(calls, ['beginPreparation']);
          throw failure;
        }, materialCount: 12),
        throwsA(same(failure)),
      );
      expect(calls, ['beginPreparation', 'endPreparation']);
      expect(
        (arguments.first as Map)['session_id'],
        (arguments.last as Map)['session_id'],
      );
      expect((arguments.first as Map)['material_count'], 12);
    },
  );

  test(
    'does not prepare anything if Android refuses the execution scope',
    () async {
      final cache = AndroidMaterialFileCache(
        delegate: _Cache(),
        namespace: '0123456789abcdef01234567',
        invokeMethod: <T>(method, [args]) async =>
            throw StateError('start denied'),
      );
      var prepared = false;
      await expectLater(
        cache.prepareInBackground(() async {
          prepared = true;
        }, materialCount: 1),
        throwsStateError,
      );
      expect(prepared, isFalse);
    },
  );

  test(
    'returns the preparation result after releasing the Android scope',
    () async {
      final calls = <String>[];
      final cache = AndroidMaterialFileCache(
        delegate: _Cache(),
        namespace: '0123456789abcdef01234567',
        invokeMethod: <T>(method, [args]) async {
          calls.add(method);
          return null;
        },
      );
      expect(
        await cache.prepareInBackground(() async => 22, materialCount: 12),
        22,
      );
      expect(calls, ['beginPreparation', 'endPreparation']);
    },
  );
  test(
    'uses the production platform channel when no test invoker is given',
    () {
      final delegate = _Cache();
      final cache = AndroidMaterialFileCache(
        delegate: delegate,
        namespace: '0123456789abcdef01234567',
      );

      expect(cache.isAvailable, isTrue);
      cache.dispose();
    },
  );

  test(
    'enqueues only the fields required by the native Android worker',
    () async {
      final delegate = _Cache();
      final calls = <(String, Object?)>[];
      final cache = AndroidMaterialFileCache(
        delegate: delegate,
        namespace: '0123456789abcdef01234567',
        invokeMethod: <T>(method, [arguments]) async {
          calls.add((method, arguments));
          return null;
        },
      );

      await cache.enqueue(_download());

      expect(calls, hasLength(1));
      expect(calls.single.$1, 'enqueue');
      expect(calls.single.$2, {
        'id': '2026-2/3701/102/Plano.pdf',
        'name': 'Plano.pdf',
        'source':
            'https://virtual.ufmg.br/20262/tokenpluginfile.php/'
            'aaaaaaaaaaaaaaaa/700/mod_resource/content/1/plano.pdf'
            '?forcedownload=1',
        'expected_size': 11,
        'mime_type': 'application/pdf',
        'namespace': '0123456789abcdef01234567',
      });
      expect(delegate.saved, isEmpty);
    },
  );

  test('reports a batch with counts and ids only, never file names', () async {
    final calls = <(String, Object?)>[];
    final cache = AndroidMaterialFileCache(
      delegate: _Cache(),
      namespace: '0123456789abcdef01234567',
      invokeMethod: <T>(method, [arguments]) async {
        calls.add((method, arguments));
        return null;
      },
    );

    await cache.reportBatch(
      const MaterialBatchReport(
        batchId: 'batch-1',
        label: 'POO',
        courseId: 'local-poo',
        failedCount: 2,
        failureReason: FailureReason.network,
        fileIds: ['2026-2/3701/102/Plano.pdf'],
      ),
    );
    await cache.reportBatch(
      const MaterialBatchReport(
        batchId: 'batch-2',
        label: '2 disciplinas',
        failedCount: 0,
        failureReason: null,
        fileIds: [],
      ),
    );

    expect(calls.map((call) => call.$1), ['reportBatch', 'reportBatch']);
    expect(calls.first.$2, {
      'namespace': '0123456789abcdef01234567',
      'batch_id': 'batch-1',
      'label': 'POO',
      'course_id': 'local-poo',
      'failed_count': 2,
      'failure_reason': 'network',
      'file_ids': ['2026-2/3701/102/Plano.pdf'],
    });
    expect((calls.last.$2 as Map)['course_id'], '');
    expect((calls.last.$2 as Map)['failure_reason'], '');
  });

  test(
    'cancels or dismisses native work before changing the local cache',
    () async {
      final delegate = _Cache();
      final calls = <(String, Object?)>[];
      final cache = AndroidMaterialFileCache(
        delegate: delegate,
        namespace: '0123456789abcdef01234567',
        invokeMethod: <T>(method, [arguments]) async {
          calls.add((method, arguments));
          return null;
        },
      );

      await cache.remove('file-id');
      await cache.dismissDownload('failed-id');
      await cache.clear();

      expect(calls.map((call) => call.$1), ['cancel', 'dismiss', 'cancelAll']);
      expect(calls[0].$2, {
        'id': 'file-id',
        'namespace': '0123456789abcdef01234567',
      });
      expect(calls[1].$2, {
        'id': 'failed-id',
        'namespace': '0123456789abcdef01234567',
      });
      expect(calls[2].$2, {'namespace': '0123456789abcdef01234567'});
      expect(delegate.removed, ['file-id']);
      expect(delegate.clearCalls, 1);
    },
  );

  test('maps native queue progress without exposing download URLs', () async {
    final cache = AndroidMaterialFileCache(
      delegate: _Cache(),
      namespace: '0123456789abcdef01234567',
      invokeMethod: <T>(method, [arguments]) async {
        expect(method, 'listQueue');
        expect(arguments, {'namespace': '0123456789abcdef01234567'});
        return <Map<String, Object>>[
              {
                'id': 'file-id',
                'name': 'Plano.pdf',
                'state': 'running',
                'downloaded': 25,
                'total': 100,
              },
              {
                'id': 'done',
                'name': 'Done.pdf',
                'state': 'succeeded',
                'downloaded': 0,
                'total': 0,
              },
              {
                'id': 'failed',
                'name': 'Failed.pdf',
                'state': 'failed',
                'downloaded': 0,
                'total': 0,
                'failureCode': 'timeout',
                'stage': 'body_read',
                'attempt': 2,
                'elapsedMs': 2500,
                'httpStatus': 200,
                'workId': 'native-work-id',
              },
              {
                'id': 'cancelled',
                'name': 'Cancelled.pdf',
                'state': 'cancelled',
                'downloaded': 0,
                'total': 0,
              },
              {
                'id': 'queued',
                'name': 'Queued.pdf',
                'state': 'unknown',
                'downloaded': 0,
                'total': 0,
              },
            ]
            as T;
      },
    );

    final progress = await cache.listDownloads();

    expect(progress.first.id, 'file-id');
    expect(progress.first.state, MaterialDownloadState.running);
    expect(progress.first.fraction, 0.25);
    expect(progress[1].state, MaterialDownloadState.succeeded);
    expect(progress[1].fraction, 1);
    expect(progress[2].state, MaterialDownloadState.failed);
    expect(progress[2].failureCode, 'timeout');
    expect(progress[2].stage, 'body_read');
    expect(progress[2].attempt, 2);
    expect(progress[2].elapsedMs, 2500);
    expect(progress[2].httpStatus, 200);
    expect(progress[2].failureKey, 'native-work-id');
    expect(progress[3].state, MaterialDownloadState.cancelled);
    expect(progress[4].state, MaterialDownloadState.enqueued);
    expect(progress[4].fraction, isNull);
  });

  test('delegates completed-cache operations and disposal', () async {
    final delegate = _Cache()
      ..files.add(
        const CachedMaterialFile(
          id: 'id',
          name: 'Plano.pdf',
          size: 11,
          mimeType: 'application/pdf',
        ),
      );
    final cache = AndroidMaterialFileCache(
      delegate: delegate,
      namespace: '0123456789abcdef01234567',
      invokeMethod: <T>(method, [arguments]) async => null,
    );

    expect(cache.isAvailable, isTrue);
    expect(await cache.list(), delegate.files);
    await cache.open('id');
    expect(delegate.opened, ['id']);
    expect(await cache.save(_download()), delegate.files.last);
    cache.dispose();
    expect(delegate.disposed, isTrue);
  });

  test('rejects invalid namespaces before crossing the platform boundary', () {
    expect(
      () => AndroidMaterialFileCache(
        delegate: _Cache(),
        namespace: '../unsafe',
        invokeMethod: <T>(method, [arguments]) async => null,
      ),
      throwsArgumentError,
    );
  });
}

final class _Cache implements MaterialFileCache {
  final files = <CachedMaterialFile>[];
  final saved = <MaterialDownload>[];
  final opened = <String>[];
  final removed = <String>[];
  int clearCalls = 0;
  bool disposed = false;

  @override
  bool get isAvailable => true;

  @override
  Future<void> clear() async {
    clearCalls++;
    files.clear();
  }

  @override
  void dispose() => disposed = true;

  @override
  Future<List<CachedMaterialFile>> list() async => List.of(files);

  @override
  Future<void> open(String id) async => opened.add(id);

  @override
  Future<void> remove(String id) async {
    removed.add(id);
    files.removeWhere((file) => file.id == id);
  }

  @override
  Future<CachedMaterialFile> save(MaterialDownload download) async {
    saved.add(download);
    final file = CachedMaterialFile(
      id: download.id,
      name: download.name,
      size: download.expectedSize,
      mimeType: download.mimeType,
    );
    files.add(file);
    return file;
  }
}

MaterialDownload _download() => MaterialDownload(
  id: '2026-2/3701/102/Plano.pdf',
  name: 'Plano.pdf',
  source: Uri.parse(
    'https://virtual.ufmg.br/20262/tokenpluginfile.php/'
    'aaaaaaaaaaaaaaaa/700/mod_resource/content/1/plano.pdf'
    '?forcedownload=1',
  ),
  expectedSize: 11,
  mimeType: 'application/pdf',
);
