import '../../data/academic_records.dart';
import '../../data/material_file_cache.dart';
import '../../data/material_file_cache_factory.dart';
import '../../data/material_preparation_failure_cache.dart';
import '../../data/material_scope_cache.dart';
import '../../observability/app_logger.dart';
import '../../observability/audited_operation.dart';
import '../../observability/operation_diagnostics.dart';

/// A file that failed to prepare or transfer, as saved on this device.
final class PendingMaterialFailure {
  const PendingMaterialFailure({
    required this.id,
    required this.name,
    required this.code,
    this.courseId,
  });

  /// `term/moodleCourseId/sourceId[/fileName]`, never a URL.
  final String id;
  final String name;

  /// Failure code classified by `failureReasonForCode`.
  final String code;

  /// Local discipline owning the file, when known.
  final String? courseId;
}

/// Reads failed files for Avisos from device-only state (preparation failures
/// and the native download queue). Never calls the network, so the list is
/// the same offline; a source that cannot be read is logged and skipped.
Future<List<PendingMaterialFailure>> loadPendingMaterialFailures({
  required String userId,
  required List<CourseRecord> courses,
  required AppLogger logger,
  MaterialPreparationFailureCache? preparation,
  MaterialScopeCache? scopes,
  MaterialFileCache Function(String userId) createCache =
      createMaterialFileCache,
}) async {
  final operation = newCorrelationId('pending_material_failures');
  void failed(Object error, StackTrace stack, String stage) =>
      recordOperationalFailure(
        logger,
        error,
        stack,
        'pending_material_failures_read',
        {'operation_id': operation, 'stage': stage},
        failureCode: 'pending_material_failures_read_failed',
      );

  final items =
      <
        ({
          String id,
          String name,
          String code,
          String? courseCode,
          String? term,
        })
      >[];
  try {
    for (final record
        in await (preparation ?? MaterialPreparationFailureCache()).read(
          userId,
        )) {
      items.add((
        id: record.materialId,
        name: record.materialName,
        code: record.code,
        courseCode: record.courseCode,
        term: record.term,
      ));
    }
  } catch (error, stack) {
    failed(error, stack, 'preparation_cache_read');
  }
  final cache = createCache(userId);
  try {
    if (cache case final BackgroundMaterialDownloadQueue queue) {
      for (final download in await queue.listDownloads()) {
        if (download.state != MaterialDownloadState.failed) continue;
        items.add((
          id: download.id,
          name: download.name,
          code: download.failureCode,
          courseCode: null,
          term: null,
        ));
      }
    }
  } catch (error, stack) {
    failed(error, stack, 'native_queue_read');
  } finally {
    cache.dispose();
  }
  if (items.isEmpty) return const [];

  final scopeCache = scopes ?? MaterialScopeCache();
  final prefixes = <String, Set<String>>{};
  for (final course in courses) {
    try {
      prefixes[course.id] = await scopeCache.read(userId, course.id);
    } catch (error, stack) {
      failed(error, stack, 'scope_cache_read');
    }
  }
  String? courseFor(String id, String? courseCode, String? term) {
    for (final entry in prefixes.entries) {
      if (entry.value.any(id.startsWith)) return entry.key;
    }
    for (final course in courses) {
      if (courseCode != null &&
          course.code.toUpperCase() == courseCode.toUpperCase() &&
          course.term == term) {
        return course.id;
      }
    }
    return null;
  }

  return [
    for (final item in items)
      PendingMaterialFailure(
        id: item.id,
        name: item.name,
        code: item.code,
        courseId: courseFor(item.id, item.courseCode, item.term),
      ),
  ];
}
