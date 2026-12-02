import '../backend/python_backend_transport.dart';
import 'document_store.dart';
import 'firestore_schema.dart';

/// Removes every document the app stores under `users/{uid}` plus the
/// server-only data, in an order that can be retried after a failure.
final class AccountErasure {
  const AccountErasure({
    required this.userId,
    required this.store,
    this.backend,
    this.localCleanup = const [],
  });

  final String userId;
  final DocumentStore store;
  final BackendAccountGateway? backend;

  /// Device-side cleanups (caches, saved UFMG password). Each runs even if an
  /// earlier one fails; the first failure is rethrown at the end.
  final List<Future<void> Function()> localCleanup;

  static const courseChildren = [
    'meetings',
    'sessions',
    'academicDates',
    'materialCatalog',
    'teachingPlans',
    'activitySnapshots',
    'gradeSnapshots',
    'noticeSnapshots',
    'syncState',
  ];

  /// Collections the owner may list, deleted document by document.
  static const listedCollections = [
    'moodleCalendarState',
    'credentialLifetimeEvents',
    'moodleInbox',
  ];

  /// Single documents whose collections the rules do not let clients list.
  static const fixedDocuments = [
    'syncJobs/current',
    'syncProgress/current',
    'sigaState/current',
    'studyPlan/current',
    'credentialState/ufmg_session',
    'credentialState/moodle_token',
  ];

  /// Firestore batches hold at most 500 writes.
  static const batchSize = 400;

  Future<void> _delete(List<String> paths) async {
    for (var start = 0; start < paths.length; start += batchSize) {
      final end = start + batchSize < paths.length
          ? start + batchSize
          : paths.length;
      await store.deleteAll(paths.sublist(start, end));
    }
  }

  Future<void> erase() async {
    await backend?.deleteAccountData();
    final user = FirestoreSchema.userDocument(userId);
    final courses = await store.list(FirestoreSchema.coursesCollection(userId));
    for (final course in courses) {
      final coursePath = FirestoreSchema.courseDocument(userId, course.id);
      for (final child in courseChildren) {
        final documents = await store.list('$coursePath/$child');
        await _delete([
          for (final document in documents) '$coursePath/$child/${document.id}',
        ]);
      }
    }
    await _delete([
      for (final course in courses)
        FirestoreSchema.courseDocument(userId, course.id),
    ]);
    for (final collection in listedCollections) {
      final documents = await store.list('$user/$collection');
      await _delete([
        for (final document in documents) '$user/$collection/${document.id}',
      ]);
    }
    await _delete([for (final path in fixedDocuments) '$user/$path']);
    // Logs last: the steps above may still write diagnostics.
    final logs = await store.list('$user/logs');
    await _delete([for (final log in logs) '$user/logs/${log.id}']);
    Object? failure;
    StackTrace? failureStack;
    for (final cleanup in localCleanup) {
      try {
        await cleanup();
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }
}
