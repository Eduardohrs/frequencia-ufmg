import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Diário de Classe mobile API, authorized by UFMG/DTI per Edu's in-thread
// statement on 2026-12-01; the app reads the student's own grades with their
// own SSO (LtpaToken2) session. Read-only (GET only). This file reads the
// backend-written snapshot from Firestore; it never contacts UFMG itself.

/// One Diário assessment ("avaliação") of a discipline.
///
/// [grade] is the student's score as the Diário published it; `null` means it
/// has not been graded yet, never zero. [maxValue] is the assessment's value
/// ("valor") and [weight] its weight ("peso").
final class DiarioAssessment {
  const DiarioAssessment({
    required this.name,
    required this.grade,
    required this.isPublic,
    this.order,
    this.dateIso,
    this.maxValue,
    this.weight,
    this.type,
  });

  factory DiarioAssessment.fromJson(Map<String, Object?> value) {
    final order = value['order'];
    final name = value['name'];
    final grade = value['grade'];
    final maxValue = value['max_value'];
    final weight = value['weight'];
    final isPublic = value['public'];
    if ((order != null && order is! int) ||
        name is! String ||
        name.isEmpty ||
        (grade != null && grade is! num) ||
        (maxValue != null && maxValue is! num) ||
        (weight != null && weight is! num) ||
        isPublic is! bool) {
      throw const FormatException('Invalid Diário assessment');
    }
    return DiarioAssessment(
      name: name,
      grade: (grade as num?)?.toDouble(),
      isPublic: isPublic,
      order: order as int?,
      dateIso: _optionalString(value['date_iso']),
      maxValue: (maxValue as num?)?.toDouble(),
      weight: (weight as num?)?.toDouble(),
      type: _optionalString(value['type']),
    );
  }

  final int? order;
  final String name;
  final String? dateIso;
  final double? maxValue;
  final double? weight;
  final String? type;
  final double? grade;
  final bool isPublic;

  bool get hasGrade => grade != null;

  /// The assessment date as a naive local (São Paulo) instant, or `null`.
  DateTime? get date => dateIso == null ? null : DateTime.tryParse(dateIso!);

  Map<String, Object?> toJson() => {
    'order': order,
    'name': name,
    'date_iso': dateIso,
    'max_value': maxValue,
    'weight': weight,
    'type': type,
    'grade': grade,
    'public': isPublic,
  };
}

/// Last saved Diário per-assessment grades for one discipline (source "Diário").
final class DiarioGradeSnapshot {
  const DiarioGradeSnapshot({
    required this.term,
    required this.capturedAt,
    required this.assessments,
    this.finalSituationCode,
    this.finalSituationDescription,
    this.totalFaltas,
    this.absenceFraction,
  });

  /// Decodes `users/{uid}/courses/{id}/gradeSnapshots/diario`.
  factory DiarioGradeSnapshot.fromFirestore(Map<String, Object?> data) {
    if (data['schemaVersion'] != 1) {
      throw const FormatException('Invalid Diário snapshot schema version');
    }
    final raw = data['assessmentsJson'];
    if (raw is! String) {
      throw const FormatException('Invalid Diário snapshot');
    }
    final decoded = jsonDecode(raw);
    return DiarioGradeSnapshot._decode(
      term: data['term'],
      capturedAt: _timestamp(data['capturedAt']),
      assessments: decoded is Map ? decoded['assessments'] : null,
      finalSituationCode: data['finalSituationCode'],
      finalSituationDescription: data['finalSituationDescription'],
      totalFaltas: data['totalFaltas'],
      absenceFraction: data['absenceFraction'],
    );
  }

  factory DiarioGradeSnapshot.fromJson(Map<String, Object?> value) =>
      DiarioGradeSnapshot._decode(
        term: value['term'],
        capturedAt: DateTime.parse(value['capturedAt'] as String).toUtc(),
        assessments: value['assessments'],
        finalSituationCode: value['finalSituationCode'],
        finalSituationDescription: value['finalSituationDescription'],
        totalFaltas: value['totalFaltas'],
        absenceFraction: value['absenceFraction'],
      );

  factory DiarioGradeSnapshot._decode({
    required Object? term,
    required DateTime capturedAt,
    required Object? assessments,
    required Object? finalSituationCode,
    required Object? finalSituationDescription,
    required Object? totalFaltas,
    required Object? absenceFraction,
  }) {
    if (term is! String ||
        !RegExp(r'^20[2-9][0-9]-[12]$').hasMatch(term) ||
        assessments is! List ||
        (totalFaltas != null && totalFaltas is! int) ||
        (absenceFraction != null && absenceFraction is! num)) {
      throw const FormatException('Invalid Diário snapshot');
    }
    return DiarioGradeSnapshot(
      term: term,
      capturedAt: capturedAt,
      assessments: [
        for (final assessment in assessments)
          DiarioAssessment.fromJson(
            Map<String, Object?>.from(assessment as Map),
          ),
      ],
      finalSituationCode: _optionalString(finalSituationCode),
      finalSituationDescription: _optionalString(finalSituationDescription),
      totalFaltas: totalFaltas as int?,
      absenceFraction: (absenceFraction as num?)?.toDouble(),
    );
  }

  final String term;
  final DateTime capturedAt;
  final List<DiarioAssessment> assessments;
  final String? finalSituationCode;
  final String? finalSituationDescription;
  final int? totalFaltas;

  /// Fraction of course hours missed (numeroTotalFaltas / cargaHoraria), a 0-1
  /// absence ratio; UFMG fails a student at >= 0.25. Not an attendance percent.
  final double? absenceFraction;

  /// Assessments the Diário has already graded, in their published order.
  List<DiarioAssessment> get graded => [
    for (final assessment in assessments)
      if (assessment.hasGrade) assessment,
  ];

  /// Assessments that exist but have no grade yet.
  List<DiarioAssessment> get ungraded => [
    for (final assessment in assessments)
      if (!assessment.hasGrade) assessment,
  ];

  Map<String, Object?> toJson() => {
    'term': term,
    'capturedAt': capturedAt.toUtc().toIso8601String(),
    'assessments': [for (final assessment in assessments) assessment.toJson()],
    'finalSituationCode': finalSituationCode,
    'finalSituationDescription': finalSituationDescription,
    'totalFaltas': totalFaltas,
    'absenceFraction': absenceFraction,
  };
}

DateTime _timestamp(Object? value) {
  if (value is! Timestamp) {
    throw const FormatException('Invalid Diário snapshot timestamp');
  }
  return value.toDate().toUtc();
}

String? _optionalString(Object? value) {
  if (value == null) return null;
  if (value is! String || value.isEmpty) {
    throw const FormatException('Invalid Diário snapshot text');
  }
  return value;
}

/// Account/course scoped copy for offline reading.
final class CourseDiarioSnapshotCache {
  CourseDiarioSnapshotCache({SharedPreferencesAsync? preferences})
    : _preferences = preferences ?? SharedPreferencesAsync();

  final SharedPreferencesAsync _preferences;

  String _key(String user, String course) =>
      'course_diario_snapshot.v1.${Uri.encodeComponent(user)}.${Uri.encodeComponent(course)}';

  Future<DiarioGradeSnapshot?> read(String user, String course) async {
    final value = await _preferences.getString(_key(user, course));
    if (value == null) return null;
    return DiarioGradeSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(value) as Map),
    );
  }

  Future<void> write(
    String user,
    String course,
    DiarioGradeSnapshot? snapshot,
  ) => snapshot == null
      ? _preferences.remove(_key(user, course))
      : _preferences.setString(_key(user, course), jsonEncode(snapshot));
}
