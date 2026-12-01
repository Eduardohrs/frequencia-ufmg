import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../observability/app_logger.dart';
import '../observability/audited_operation.dart';
import '../observability/operation_diagnostics.dart';
import 'course_diario_snapshot.dart';
import 'document_store.dart';
import 'firestore_schema.dart';

/// Moodle's course total for one Moodle course linked to the discipline.
///
/// [grade] is Moodle's displayed text ("8,50", "85,00 %", "A"); `null` means
/// Moodle has not published a grade, never zero.
final class MoodleGradeTotal {
  const MoodleGradeTotal({
    required this.moodleCourseId,
    required this.origin,
    required this.grade,
  });

  factory MoodleGradeTotal.fromJson(Map<String, Object?> value) {
    final id = value['moodleCourseId'];
    final origin = value['origin'];
    final grade = value['grade'];
    if (id is! int ||
        id < 1 ||
        !const {'canonical', 'metaturma'}.contains(origin) ||
        (grade != null && (grade is! String || grade.isEmpty))) {
      throw const FormatException('Invalid Moodle grade total');
    }
    return MoodleGradeTotal(
      moodleCourseId: id,
      origin: origin! as String,
      grade: grade as String?,
    );
  }

  final int moodleCourseId;
  final String origin;
  final String? grade;

  bool get isMetaturma => origin == 'metaturma';

  Map<String, Object?> toJson() => {
    'moodleCourseId': moodleCourseId,
    'origin': origin,
    'grade': grade,
  };
}

/// One visible Moodle grade item. Activities are linked by [cmid] only.
final class MoodleGradeItem {
  const MoodleGradeItem({
    required this.id,
    required this.type,
    this.module,
    this.cmid,
    this.name,
    this.grade,
    this.range,
    this.percentage,
    this.feedback,
    this.gradedAt,
  });

  factory MoodleGradeItem.fromJson(Map<String, Object?> value) {
    final id = value['id'];
    final type = value['type'];
    final cmid = value['cmid'];
    final gradedAt = value['graded_at'];
    String? text(String key) {
      final field = value[key];
      if (field == null) return null;
      if (field is! String || field.isEmpty) {
        throw const FormatException('Invalid Moodle grade item text');
      }
      return field;
    }

    if (id is! int ||
        id < 1 ||
        type is! String ||
        type.isEmpty ||
        (cmid != null && (cmid is! int || cmid < 1)) ||
        (gradedAt != null && (gradedAt is! int || gradedAt < 1))) {
      throw const FormatException('Invalid Moodle grade item');
    }
    return MoodleGradeItem(
      id: id,
      type: type,
      module: text('module'),
      cmid: cmid as int?,
      name: text('name'),
      grade: text('grade'),
      range: text('range'),
      percentage: text('percentage'),
      feedback: text('feedback'),
      gradedAt: gradedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (gradedAt as int) * 1000,
              isUtc: true,
            ),
    );
  }

  final int id;
  final String type;
  final String? module;
  final int? cmid;
  final String? name;
  final String? grade;
  final String? range;
  final String? percentage;
  final String? feedback;
  final DateTime? gradedAt;

  bool get isCourseTotal => type == 'course';

  /// Only activities the course workspace can open are linked.
  String? get activityId =>
      cmid != null && const {'assign', 'quiz'}.contains(module)
      ? '$cmid'
      : null;

  Map<String, Object?> toJson() => {
    'id': id,
    'type': type,
    'module': module,
    'cmid': cmid,
    'name': name,
    'grade': grade,
    'range': range,
    'percentage': percentage,
    'feedback': feedback,
    'graded_at': gradedAt == null
        ? null
        : gradedAt!.millisecondsSinceEpoch ~/ 1000,
  };
}

final class MoodleCourseGradeItems {
  const MoodleCourseGradeItems({
    required this.moodleCourseId,
    required this.origin,
    required this.items,
  });

  factory MoodleCourseGradeItems.fromJson(Map<String, Object?> value) {
    final id = value['moodle_course_id'];
    final origin = value['origin'];
    final items = value['items'];
    if (id is! int ||
        !const {'canonical', 'metaturma'}.contains(origin) ||
        items is! List) {
      throw const FormatException('Invalid Moodle grade items');
    }
    return MoodleCourseGradeItems(
      moodleCourseId: id,
      origin: origin! as String,
      items: [
        for (final item in items)
          MoodleGradeItem.fromJson(Map<String, Object?>.from(item as Map)),
      ],
    );
  }

  final int moodleCourseId;
  final String origin;
  final List<MoodleGradeItem> items;

  Map<String, Object?> toJson() => {
    'moodle_course_id': moodleCourseId,
    'origin': origin,
    'items': [for (final item in items) item.toJson()],
  };
}

/// Last saved Moodle grades for one discipline (source "Moodle").
final class MoodleGradeSnapshot {
  const MoodleGradeSnapshot({
    required this.term,
    required this.capturedAt,
    required this.totals,
    this.itemsCapturedAt,
    this.courses = const [],
  });

  /// Decodes `users/{uid}/courses/{id}/gradeSnapshots/moodle`.
  factory MoodleGradeSnapshot.fromFirestore(Map<String, Object?> data) {
    if (data['schemaVersion'] != 1) {
      throw const FormatException('Invalid grade snapshot schema version');
    }
    final itemsJson = data['itemsJson'];
    return MoodleGradeSnapshot._decode(
      term: data['term'],
      capturedAt: _timestamp(data['capturedAt']),
      totals: data['totals'],
      itemsCapturedAt: itemsJson == null
          ? null
          : _timestamp(data['itemsCapturedAt']),
      courses: itemsJson == null
          ? const []
          : (jsonDecode(itemsJson as String) as Map)['courses'],
    );
  }

  factory MoodleGradeSnapshot.fromJson(Map<String, Object?> value) {
    final itemsAt = value['itemsCapturedAt'];
    return MoodleGradeSnapshot._decode(
      term: value['term'],
      capturedAt: DateTime.parse(value['capturedAt'] as String).toUtc(),
      totals: value['totals'],
      itemsCapturedAt: itemsAt == null
          ? null
          : DateTime.parse(itemsAt as String).toUtc(),
      courses: value['courses'],
    );
  }

  factory MoodleGradeSnapshot._decode({
    required Object? term,
    required DateTime capturedAt,
    required Object? totals,
    required DateTime? itemsCapturedAt,
    required Object? courses,
  }) {
    if (term is! String ||
        !RegExp(r'^20[2-9][0-9]-[12]$').hasMatch(term) ||
        totals is! List ||
        totals.isEmpty ||
        courses is! List) {
      throw const FormatException('Invalid grade snapshot');
    }
    return MoodleGradeSnapshot(
      term: term,
      capturedAt: capturedAt,
      totals: [
        for (final total in totals)
          MoodleGradeTotal.fromJson(Map<String, Object?>.from(total as Map)),
      ],
      itemsCapturedAt: itemsCapturedAt,
      courses: [
        for (final course in courses)
          MoodleCourseGradeItems.fromJson(
            Map<String, Object?>.from(course as Map),
          ),
      ],
    );
  }

  final String term;
  final DateTime capturedAt;
  final List<MoodleGradeTotal> totals;
  final DateTime? itemsCapturedAt;
  final List<MoodleCourseGradeItems> courses;

  /// Visible items of one Moodle course, excluding its course total (shown
  /// from [totals], so the same value never appears twice).
  List<MoodleGradeItem> itemsFor(int moodleCourseId) => [
    for (final course in courses)
      if (course.moodleCourseId == moodleCourseId)
        for (final item in course.items)
          if (!item.isCourseTotal) item,
  ];

  Map<String, Object?> toJson() => {
    'term': term,
    'capturedAt': capturedAt.toUtc().toIso8601String(),
    'totals': [for (final total in totals) total.toJson()],
    'itemsCapturedAt': itemsCapturedAt?.toUtc().toIso8601String(),
    'courses': [for (final course in courses) course.toJson()],
  };
}

DateTime _timestamp(Object? value) {
  if (value is! Timestamp) {
    throw const FormatException('Invalid grade snapshot timestamp');
  }
  return value.toDate().toUtc();
}

abstract interface class CourseGradeRepository {
  /// Returns the saved Moodle grades, or `null` when none were saved yet.
  Future<MoodleGradeSnapshot?> readMoodleGrades(String courseId);

  /// Returns the saved Diário per-assessment grades, or `null` when none were
  /// saved yet. Independent of [readMoodleGrades]: one source never blocks the
  /// other.
  Future<DiarioGradeSnapshot?> readDiarioGrades(String courseId);
}

/// Account/course scoped copy for offline reading.
final class CourseGradeSnapshotCache {
  CourseGradeSnapshotCache({SharedPreferencesAsync? preferences})
    : _preferences = preferences ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _preferences;

  String _key(String user, String course) =>
      'course_grade_snapshot.v1.${Uri.encodeComponent(user)}.${Uri.encodeComponent(course)}';

  Future<MoodleGradeSnapshot?> read(String user, String course) async {
    final value = await _preferences.getString(_key(user, course));
    if (value == null) return null;
    return MoodleGradeSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(value) as Map),
    );
  }

  Future<void> write(
    String user,
    String course,
    MoodleGradeSnapshot? snapshot,
  ) => snapshot == null
      ? _preferences.remove(_key(user, course))
      : _preferences.setString(_key(user, course), jsonEncode(snapshot));
}

final class FirestoreCourseGradeRepository implements CourseGradeRepository {
  FirestoreCourseGradeRepository({
    required this.userId,
    required this.store,
    required this.logger,
    CourseGradeSnapshotCache? cache,
    CourseDiarioSnapshotCache? diarioCache,
  }) : _cache = cache ?? CourseGradeSnapshotCache(),
       _diarioCache = diarioCache ?? CourseDiarioSnapshotCache();

  final String userId;
  final DocumentStore store;
  final AppLogger logger;
  final CourseGradeSnapshotCache _cache;
  final CourseDiarioSnapshotCache _diarioCache;

  @override
  Future<DiarioGradeSnapshot?> readDiarioGrades(String courseId) async {
    final watch = Stopwatch()..start();
    final fields = <String, Object>{
      'operation_id': newCorrelationId('course_grades'),
      'course_id': courseId,
      'source': 'diario',
      'stage': 'store_read',
    };
    try {
      final documents = await store.list(
        '${FirestoreSchema.courseDocument(userId, courseId)}/gradeSnapshots',
      );
      fields['stage'] = 'grade_snapshot_decode';
      final document = documents.where((item) => item.id == 'diario');
      final snapshot = document.isEmpty
          ? null
          : DiarioGradeSnapshot.fromFirestore(document.first.data);
      fields['stage'] = 'cache_write';
      try {
        await _diarioCache.write(userId, courseId, snapshot);
      } catch (error, stack) {
        recordOperationalFailure(
          logger,
          error,
          stack,
          'course_grades_cache_write',
          fields,
          failureCode: 'course_grades_cache_write_failed',
        );
      }
      emitOperationalEvent(logger, 'course_grades_read_succeeded', {
        ...fields,
        'stage': 'grade_snapshot_read',
        'duration_ms': watch.elapsedMilliseconds,
        'assessment_count': snapshot?.assessments.length ?? 0,
        'graded_count': snapshot?.graded.length ?? 0,
      });
      return snapshot;
    } catch (error, stack) {
      final cached = await _diarioCache
          .read(userId, courseId)
          .catchError((Object _) => null);
      recordOperationalFailure(logger, error, stack, 'course_grades_read', {
        ...fields,
        'duration_ms': watch.elapsedMilliseconds,
        'retained_previous': cached != null,
      }, failureCode: 'course_grades_read_failed');
      if (cached == null) rethrow;
      return cached;
    }
  }

  @override
  Future<MoodleGradeSnapshot?> readMoodleGrades(String courseId) async {
    final watch = Stopwatch()..start();
    final fields = <String, Object>{
      'operation_id': newCorrelationId('course_grades'),
      'course_id': courseId,
      'source': 'moodle',
      'stage': 'store_read',
    };
    try {
      final documents = await store.list(
        '${FirestoreSchema.courseDocument(userId, courseId)}/gradeSnapshots',
      );
      fields['stage'] = 'grade_snapshot_decode';
      final document = documents.where((item) => item.id == 'moodle');
      final snapshot = document.isEmpty
          ? null
          : MoodleGradeSnapshot.fromFirestore(document.first.data);
      fields['stage'] = 'cache_write';
      try {
        await _cache.write(userId, courseId, snapshot);
      } catch (error, stack) {
        recordOperationalFailure(
          logger,
          error,
          stack,
          'course_grades_cache_write',
          fields,
          failureCode: 'course_grades_cache_write_failed',
        );
      }
      emitOperationalEvent(logger, 'course_grades_read_succeeded', {
        ...fields,
        'stage': 'grade_snapshot_read',
        'duration_ms': watch.elapsedMilliseconds,
        'total_count': snapshot?.totals.length ?? 0,
        'item_count':
            snapshot?.courses.fold<int>(
              0,
              (total, course) => total + course.items.length,
            ) ??
            0,
      });
      return snapshot;
    } catch (error, stack) {
      final cached = await _cache
          .read(userId, courseId)
          .catchError((Object _) => null);
      recordOperationalFailure(logger, error, stack, 'course_grades_read', {
        ...fields,
        'duration_ms': watch.elapsedMilliseconds,
        'retained_previous': cached != null,
      }, failureCode: 'course_grades_read_failed');
      if (cached == null) rethrow;
      return cached;
    }
  }
}
