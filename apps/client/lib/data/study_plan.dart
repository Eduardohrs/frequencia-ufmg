import 'dart:convert';

/// Read-only copy of the SIGA study plans saved by the backend on the SIGA
/// refresh path (`users/{uid}/studyPlan/current`).
final class StudyPlanSnapshot {
  const StudyPlanSnapshot({
    required this.capturedAt,
    required this.enrollment,
    required this.plans,
  });

  /// Parses the Firestore document strictly; unknown versions are rejected.
  factory StudyPlanSnapshot.fromDocument(Map<String, Object?> document) {
    final capturedAt = document['capturedAt'];
    final raw = document['planJson'];
    if (document['schemaVersion'] != 1 ||
        capturedAt is! DateTime ||
        raw is! String) {
      throw const FormatException('invalid study plan document');
    }
    final json = jsonDecode(raw);
    if (json is! Map<String, Object?> ||
        json['schemaVersion'] != 1 ||
        json['source'] != 'siga') {
      throw const FormatException('invalid study plan snapshot');
    }
    return StudyPlanSnapshot(
      capturedAt: capturedAt,
      enrollment: StudyPlanEnrollment._parse(_map(json['enrollment'])),
      plans: [for (final plan in _list(json['plans'])) StudyPlan._parse(plan)],
    );
  }

  final DateTime capturedAt;
  final StudyPlanEnrollment enrollment;
  final List<StudyPlan> plans;
}

final class StudyPlanEnrollment {
  const StudyPlanEnrollment({required this.term, required this.courses});

  factory StudyPlanEnrollment._parse(Map<String, Object?> json) =>
      StudyPlanEnrollment(
        term: _optionalString(json['term']),
        courses: [
          for (final course in _list(json['courses']))
            StudyPlanEnrolledCourse(
              code: _string(course['code']),
              name: _string(course['name']),
              workload: _int(course['workload']),
            ),
        ],
      );

  /// `2026-2`, or null when SIGA listed more than one term.
  final String? term;
  final List<StudyPlanEnrolledCourse> courses;
}

final class StudyPlanEnrolledCourse {
  const StudyPlanEnrolledCourse({
    required this.code,
    required this.name,
    required this.workload,
  });

  final String code;
  final String name;
  final int workload;
}

enum StudyPlanKind { current, simulated }

final class StudyPlan {
  const StudyPlan({
    required this.kind,
    required this.createdAt,
    required this.semesters,
    required this.warnings,
  });

  factory StudyPlan._parse(Map<String, Object?> json) => StudyPlan(
    kind: switch (json['kind']) {
      'vigente' => StudyPlanKind.current,
      'simulado' => StudyPlanKind.simulated,
      _ => throw const FormatException('invalid study plan kind'),
    },
    createdAt: _optionalString(json['createdAt']),
    semesters: [
      for (final semester in _list(json['semesters']))
        StudyPlanSemester._parse(semester),
    ],
    warnings: [
      for (final warning in _list(json['warnings']))
        StudyPlanWarning(
          term: _string(warning['term']),
          description: _string(warning['description']),
          detectedAt: _string(warning['detectedAt']),
        ),
    ],
  );

  final StudyPlanKind kind;

  /// As SIGA shows it (for example `25/11/26 14:23`).
  final String? createdAt;
  final List<StudyPlanSemester> semesters;

  /// Inconsistencies reported by SIGA itself for this plan.
  final List<StudyPlanWarning> warnings;
}

final class StudyPlanSemester {
  const StudyPlanSemester({
    required this.term,
    required this.workload,
    required this.globalGrade,
    required this.activities,
  });

  factory StudyPlanSemester._parse(Map<String, Object?> json) =>
      StudyPlanSemester(
        term: _string(json['term']),
        workload: StudyPlanWorkload._parse(_map(json['workload'])),
        globalGrade: _optionalString(json['globalGrade']),
        activities: [
          for (final activity in _list(json['activities']))
            StudyPlanActivity._parse(activity),
        ],
      );

  final String term;
  final StudyPlanWorkload workload;
  final String? globalGrade;
  final List<StudyPlanActivity> activities;
}

final class StudyPlanWorkload {
  const StudyPlanWorkload({required this.min, this.max});

  factory StudyPlanWorkload._parse(Map<String, Object?> json) =>
      StudyPlanWorkload(
        min: _int(json['min']),
        max: json['max'] == null ? null : _int(json['max']),
      );

  final int min;
  final int? max;

  String get label => max == null || max == min ? '$min h' : '$min–$max h';
}

final class StudyPlanActivity {
  const StudyPlanActivity({
    required this.code,
    required this.title,
    required this.workload,
    this.subject,
    this.referencePeriod,
    this.prerequisites = const [],
    this.additionalPrerequisite,
    this.group,
    this.grade,
    this.attendance,
    this.status,
    this.notes,
  });

  factory StudyPlanActivity._parse(Map<String, Object?> json) =>
      StudyPlanActivity(
        code: _string(json['code']),
        title: _string(json['title']),
        workload: StudyPlanWorkload._parse(_map(json['workload'])),
        subject: _optionalString(json['subject']),
        referencePeriod: json['referencePeriod'] == null
            ? null
            : _int(json['referencePeriod']),
        prerequisites: [
          for (final item in _rawList(json['prerequisites'])) _string(item),
        ],
        additionalPrerequisite: _optionalString(json['additionalPrerequisite']),
        group: _optionalString(json['group']),
        grade: _optionalString(json['grade']),
        attendance: _optionalString(json['attendance']),
        status: _optionalString(json['status']),
        notes: _optionalString(json['notes']),
      );

  final String code;
  final String title;
  final StudyPlanWorkload workload;
  final String? subject;
  final int? referencePeriod;
  final List<String> prerequisites;
  final String? additionalPrerequisite;
  final String? group;
  final String? grade;
  final String? attendance;
  final String? status;
  final String? notes;
}

final class StudyPlanWarning {
  const StudyPlanWarning({
    required this.term,
    required this.description,
    required this.detectedAt,
  });

  final String term;
  final String description;
  final String detectedAt;
}

/// SIGA's official result for one course in one term.
final class SigaCourseResult {
  const SigaCourseResult({
    required this.capturedAt,
    this.grade,
    this.attendance,
    this.status,
  });

  final DateTime capturedAt;

  /// As SIGA shows it (comma decimals, for example `85,0`).
  final String? grade;
  final String? attendance;
  final String? status;

  /// `APROVADA` -> `Aprovada`; null when SIGA has no status.
  String? get statusLabel => switch (status?.trim()) {
    null || '' => null,
    final value => value[0].toUpperCase() + value.substring(1).toLowerCase(),
  };

  /// SIGA's attendance situation; `S`/`I` are spelled out.
  String? get attendanceLabel => switch (attendance?.trim().toUpperCase()) {
    null || '' => null,
    // Live SIGA plans spell it out in capitals ("SUFICIENTE").
    'S' || 'SUFICIENTE' => 'Frequência suficiente',
    'I' || 'INSUFICIENTE' => 'Frequência insuficiente',
    _ => 'Frequência ${attendance!.trim().toLowerCase()}',
  };
}

/// Statuses that describe a course still running or not taken yet.
const _openStatuses = {'EM CURSO', 'A CURSAR', 'NÃO CURSADA'};

/// SIGA plan activities carry a curriculum prefix ("DIG-ELE065", "PGG-ENG219")
/// while disciplines use the bare code ("ELE065"); compare without it.
String _normalizedCode(String code) => code
    .replaceAll(RegExp(r'\s'), '')
    .toUpperCase()
    .replaceFirst(RegExp(r'^[A-Z]{2,4}-(?=[A-Z]{2,4}\d)'), '');

extension SigaCourseResults on StudyPlanSnapshot {
  /// The activity with [code] in the term [term] of the current ("vigente")
  /// plan, only when SIGA already has a grade or a final status for it.
  SigaCourseResult? resultFor({required String code, required String term}) {
    final wanted = _normalizedCode(code);
    for (final plan in plans) {
      if (plan.kind != StudyPlanKind.current) continue;
      for (final semester in plan.semesters) {
        if (semester.term != term) continue;
        for (final activity in semester.activities) {
          if (_normalizedCode(activity.code) != wanted) continue;
          final status = activity.status?.trim().toUpperCase();
          final finalStatus =
              status != null &&
              status.isNotEmpty &&
              !_openStatuses.contains(status);
          if (activity.grade == null && !finalStatus) return null;
          return SigaCourseResult(
            capturedAt: capturedAt,
            grade: activity.grade,
            attendance: activity.attendance,
            status: finalStatus ? activity.status : null,
          );
        }
      }
    }
    return null;
  }
}

/// The raw Firestore document and whether it came from the local cache.
final class StudyPlanDocument {
  const StudyPlanDocument(this.data, {required this.fromCache});

  final Map<String, Object?> data;
  final bool fromCache;
}

abstract interface class StudyPlanDocumentReader {
  /// Returns null when the document does not exist.
  Future<StudyPlanDocument?> read({required bool cacheOnly});
}

final class StudyPlanLoad {
  const StudyPlanLoad({required this.snapshot, required this.fromCache});

  /// Null when SIGA was never read for this account.
  final StudyPlanSnapshot? snapshot;
  final bool fromCache;
}

/// Server first, then the device cache, so the plan stays visible offline.
final class StudyPlanSource {
  const StudyPlanSource(this._reader);

  final StudyPlanDocumentReader _reader;

  Future<StudyPlanLoad> load() async {
    StudyPlanDocument? document;
    try {
      document = await _reader.read(cacheOnly: false);
    } on Object {
      document = await _reader.read(cacheOnly: true);
    }
    return StudyPlanLoad(
      snapshot: document == null
          ? null
          : StudyPlanSnapshot.fromDocument(document.data),
      fromCache: document?.fromCache ?? false,
    );
  }
}

Map<String, Object?> _map(Object? value) => value is Map<String, Object?>
    ? value
    : throw const FormatException('invalid study plan object');

List<Object?> _rawList(Object? value) => value is List<Object?>
    ? value
    : throw const FormatException('invalid study plan list');

List<Map<String, Object?>> _list(Object? value) => [
  for (final item in _rawList(value)) _map(item),
];

String _string(Object? value) => value is String && value.isNotEmpty
    ? value
    : throw const FormatException('invalid study plan text');

String? _optionalString(Object? value) => value == null ? null : _string(value);

int _int(Object? value) => value is int && value >= 0
    ? value
    : throw const FormatException('invalid study plan number');
