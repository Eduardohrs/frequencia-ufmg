import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';

import 'academic_period.dart';
import 'academic_records.dart';
import 'academic_repositories.dart';
import 'calendar_status.dart';

/// Portable, versioned copy of the data a student typed into the app:
/// courses, weekly meetings and per-class attendance. Data that the app
/// re-derives from UFMG/Moodle (snapshots, sync state), credentials and logs
/// are never part of it.
const userDataExportFormat = 'frequencia-ufmg-export';
const userDataExportVersion = 1;
const _maxCourses = 60;
const _maxMeetingsPerCourse = 100;
const _maxSessionsPerCourse = 1000;
const _timestampKey = r'$timestamp';

/// Largest backup file the app reads. Decoding enforces the same bound, so a
/// file that export verified is always small enough to be read back.
const maxBackupBytes = 32 * 1024 * 1024;

final class ExportedCourse {
  const ExportedCourse({
    required this.course,
    required this.meetings,
    required this.sessions,
  });

  final CourseRecord course;
  final List<MeetingRecord> meetings;
  final List<SessionRecord> sessions;
}

final class UserDataExport {
  const UserDataExport({required this.exportedAt, required this.courses});

  final DateTime exportedAt;
  final List<ExportedCourse> courses;

  int get meetingCount =>
      courses.fold(0, (total, item) => total + item.meetings.length);
  int get sessionCount =>
      courses.fold(0, (total, item) => total + item.sessions.length);

  /// Serialises with a SHA-256 checksum over the canonical data block.
  String encode() {
    final data = {
      'courses': [
        for (final item in courses)
          {
            'id': item.course.id,
            'document': _toJson(item.course.toFirestore()),
            'meetings': [
              for (final meeting in item.meetings)
                {'id': meeting.id, 'document': _toJson(meeting.toFirestore())},
            ],
            'sessions': [
              for (final session in item.sessions)
                {'id': session.id, 'document': _toJson(session.toFirestore())},
            ],
          },
      ],
    };
    return const JsonEncoder.withIndent('  ').convert({
      'format': userDataExportFormat,
      'version': userDataExportVersion,
      'exportedAt': exportedAt.toUtc().toIso8601String(),
      'sha256': _checksum(data),
      'data': data,
    });
  }

  /// Strictly parses an exported file. Throws [FormatException] for anything
  /// truncated, tampered, from another format/version, or outside the schema.
  static UserDataExport decode(String text, {int maxBytes = maxBackupBytes}) {
    if (utf8.encode(text).length > maxBytes) {
      throw const FormatException('O arquivo é grande demais para um backup.');
    }
    try {
      return _decode(text);
    } on FormatException {
      rethrow;
    } on Object {
      throw const FormatException('Estrutura de backup inválida.');
    }
  }

  static UserDataExport _decode(String text) {
    final Object? root;
    try {
      root = jsonDecode(text);
    } on FormatException {
      throw const FormatException('O arquivo está incompleto ou corrompido.');
    }
    final map = _map(root, const {
      'format',
      'version',
      'exportedAt',
      'sha256',
      'data',
    });
    if (map['format'] != userDataExportFormat) {
      throw const FormatException('Este arquivo não é um backup do app.');
    }
    if (map['version'] != userDataExportVersion) {
      throw const FormatException('Versão de backup não suportada.');
    }
    final data = _map(map['data'], const {'courses'});
    if (map['sha256'] is! String || map['sha256'] != _checksum(data)) {
      throw const FormatException(
        'O arquivo foi alterado ou está incompleto (checksum inválido).',
      );
    }
    final exportedAt = DateTime.tryParse(map['exportedAt'] as String? ?? '');
    if (exportedAt == null) throw const FormatException('Data inválida.');
    final rawCourses = _list(data['courses'], _maxCourses);
    final courses = <ExportedCourse>[];
    final courseIds = <String>{};
    for (final raw in rawCourses) {
      final entry = _map(raw, const {'id', 'document', 'meetings', 'sessions'});
      final id = _id(entry['id']);
      if (!courseIds.add(id)) {
        throw const FormatException('Disciplina repetida.');
      }
      final meetings = <MeetingRecord>[];
      final meetingIds = <String>{};
      for (final item in _list(entry['meetings'], _maxMeetingsPerCourse)) {
        final meeting = _map(item, const {'id', 'document'});
        final meetingId = _id(meeting['id']);
        if (!meetingIds.add(meetingId)) {
          throw const FormatException('Horário repetido.');
        }
        meetings.add(
          MeetingRecord.fromFirestore(
            meetingId,
            _fromJson(meeting['document']) as Map<String, Object?>,
          ),
        );
      }
      final sessions = <SessionRecord>[];
      final sessionIds = <String>{};
      for (final item in _list(entry['sessions'], _maxSessionsPerCourse)) {
        final session = _map(item, const {'id', 'document'});
        final sessionId = _id(session['id']);
        if (!sessionIds.add(sessionId)) {
          throw const FormatException('Aula repetida.');
        }
        sessions.add(
          SessionRecord.fromFirestore(
            sessionId,
            _fromJson(session['document']) as Map<String, Object?>,
          ),
        );
      }
      courses.add(
        ExportedCourse(
          course: CourseRecord.fromFirestore(
            id,
            _fromJson(entry['document']) as Map<String, Object?>,
          ),
          meetings: meetings,
          sessions: sessions,
        ),
      );
    }
    return UserDataExport(exportedAt: exportedAt.toUtc(), courses: courses);
  }
}

/// What a restore would do, shown before anything is written.
final class RestorePreview {
  const RestorePreview({
    required this.newCourses,
    required this.updatedCourses,
    required this.unchangedCourses,
    required this.meetings,
    required this.sessions,
    this.conflicts = const [],
    this.duplicateCodes = const [],
    this.expiredCourses = 0,
  });

  final int newCourses;
  final int updatedCourses;
  final int unchangedCourses;
  final int meetings;
  final int sessions;

  /// Classes kept from the account that would overlap a restored class.
  final List<RestoreConflict> conflicts;

  /// Course codes that a restored discipline shares with another discipline
  /// under a different id; the editors would reject both afterwards.
  final List<String> duplicateCodes;

  /// Disciplines of terms the app already deletes (30 days after the term
  /// ends). They stay in the file and are not written back.
  final int expiredCourses;

  bool get blocked => conflicts.isNotEmpty || duplicateCodes.isNotEmpty;
}

/// Two classes that would happen at the same time after the restore.
/// [other] is either a class that stays in the account or, when
/// [otherFromBackup] is true, another class of the same backup.
final class RestoreConflict {
  const RestoreConflict({
    required this.restoredCourseId,
    required this.restored,
    required this.otherCourseId,
    required this.other,
    required this.otherFromBackup,
  });

  final String restoredCourseId;
  final SessionRecord restored;
  final String otherCourseId;
  final SessionRecord other;
  final bool otherFromBackup;
}

final class RestoreConflictException implements Exception {
  const RestoreConflictException(
    this.conflicts, {
    this.duplicateCodes = const [],
  });
  final List<RestoreConflict> conflicts;
  final List<String> duplicateCodes;
}

final class UserDataPortability {
  const UserDataPortability({
    required this.courses,
    required this.meetings,
    required this.sessions,
    required this.now,
  });

  final CourseRepository courses;
  final MeetingRepository meetings;
  final SessionRepository sessions;
  final DateTime Function() now;

  Future<UserDataExport> export() async {
    final list = await courses.listCourses();
    if (list.length > _maxCourses) {
      throw const FormatException('Disciplinas demais para exportar.');
    }
    final sorted = [...list]..sort((a, b) => a.id.compareTo(b.id));
    return UserDataExport(
      exportedAt: now().toUtc(),
      courses: [
        for (final course in sorted)
          ExportedCourse(
            course: course,
            meetings: [...await meetings.listMeetings(course.id)]
              ..sort((a, b) => a.id.compareTo(b.id)),
            sessions: [...await sessions.listSessions(course.id)]
              ..sort((a, b) => a.id.compareTo(b.id)),
          ),
      ],
    );
  }

  /// Courses the app would keep: expired terms are left out, because the
  /// next reload deletes them (see `AcademicPeriodPolicy.isExpired`).
  UserDataExport _restorable(UserDataExport backup) {
    final policy = AcademicPeriodPolicy(now());
    return UserDataExport(
      exportedAt: backup.exportedAt,
      courses: [
        for (final item in backup.courses)
          if (!policy.isExpired(item.course)) item,
      ],
    );
  }

  /// Codes shared by a restored course and another course under a
  /// different id, among the courses that exist after the restore.
  static List<String> _duplicateCodes(
    UserDataExport backup,
    Map<String, CourseRecord> existing,
  ) {
    final restoredIds = {for (final item in backup.courses) item.course.id};
    final owners = <String, String>{
      for (final course in existing.values)
        if (!restoredIds.contains(course.id))
          course.code.toUpperCase(): course.id,
    };
    final duplicates = <String>{};
    for (final item in backup.courses) {
      final code = item.course.code.toUpperCase();
      final owner = owners.putIfAbsent(code, () => item.course.id);
      if (owner != item.course.id) duplicates.add(code);
    }
    return duplicates.toList()..sort();
  }

  Future<RestorePreview> preview(UserDataExport file) async {
    final backup = _restorable(file);
    final existing = {
      for (final course in await courses.listCourses()) course.id: course,
    };
    var created = 0;
    var updated = 0;
    var unchanged = 0;
    for (final item in backup.courses) {
      final current = existing[item.course.id];
      if (current == null) {
        created++;
      } else if (_sameContent(
        current.toFirestore(),
        item.course.toFirestore(),
      )) {
        unchanged++;
      } else {
        updated++;
      }
    }
    return RestorePreview(
      newCourses: created,
      updatedCourses: updated,
      unchangedCourses: unchanged,
      meetings: backup.meetingCount,
      sessions: backup.sessionCount,
      conflicts: await _conflicts(backup, existing),
      duplicateCodes: _duplicateCodes(backup, existing),
      expiredCourses: file.courses.length - backup.courses.length,
    );
  }

  /// The schedule after the restore (restored classes plus the account's
  /// classes the backup does not overwrite) must have no overlapping classes,
  /// within or across disciplines. Cancelled and holiday classes free their
  /// slot, and online disciplines don't clash with other disciplines, as in
  /// the calendar editor.
  Future<List<RestoreConflict>> _conflicts(
    UserDataExport backup,
    Map<String, CourseRecord> existing,
  ) async {
    final online = <String>{
      for (final course in existing.values)
        if (course.modality == CourseModality.online) course.id,
    };
    final slots = <_Slot>[];
    final restored = <String, Set<String>>{};
    // Courses whose online status the restore flips: pairs of their kept
    // classes may start or stop clashing, so those pairs are checked too.
    final flipped = <String>{};
    for (final item in backup.courses) {
      final id = item.course.id;
      final wasOnline = online.remove(id);
      final isOnline = item.course.modality == CourseModality.online;
      if (isOnline) online.add(id);
      if (existing.containsKey(id) && wasOnline != isOnline) flipped.add(id);
      restored[id] = {for (final session in item.sessions) session.id};
      for (final session in item.sessions) {
        if (_occupies(session)) slots.add(_Slot(id, session, fromBackup: true));
      }
    }
    for (final courseId in existing.keys) {
      for (final session in await sessions.listSessions(courseId)) {
        if (!(restored[courseId]?.contains(session.id) ?? false) &&
            _occupies(session)) {
          slots.add(_Slot(courseId, session, fromBackup: false));
        }
      }
    }
    slots.sort((a, b) => a.session.startsAt.compareTo(b.session.startsAt));
    final conflicts = <RestoreConflict>[];
    for (var i = 0; i < slots.length; i++) {
      final a = slots[i];
      for (var j = i + 1; j < slots.length; j++) {
        final b = slots[j];
        if (!b.session.startsAt.isBefore(a.session.endsAt)) break;
        if (!a.fromBackup &&
            !b.fromBackup &&
            !flipped.contains(a.courseId) &&
            !flipped.contains(b.courseId)) {
          continue;
        }
        if (a.courseId != b.courseId &&
            (online.contains(a.courseId) || online.contains(b.courseId))) {
          continue;
        }
        final (restoredSlot, other) = a.fromBackup ? (a, b) : (b, a);
        conflicts.add(
          RestoreConflict(
            restoredCourseId: restoredSlot.courseId,
            restored: restoredSlot.session,
            otherCourseId: other.courseId,
            other: other.session,
            otherFromBackup: other.fromBackup,
          ),
        );
      }
    }
    return conflicts;
  }

  static bool _occupies(SessionRecord session) =>
      session.calendarStatus != SessionCalendarStatus.cancelled &&
      session.calendarStatus != SessionCalendarStatus.holiday;

  /// Writes every record by its original id. Records whose content already
  /// matches are skipped and existing ones keep their creation time, so
  /// running it twice yields the same state. Records that exist only in the
  /// account are kept; a restore that would overlap them is refused.
  Future<void> restore(UserDataExport file) async {
    final backup = _restorable(file);
    final existingCourses = {
      for (final course in await courses.listCourses()) course.id: course,
    };
    final conflicts = await _conflicts(backup, existingCourses);
    final duplicateCodes = _duplicateCodes(backup, existingCourses);
    if (conflicts.isNotEmpty || duplicateCodes.isNotEmpty) {
      throw RestoreConflictException(conflicts, duplicateCodes: duplicateCodes);
    }
    final writeTime = now().toUtc();
    for (final item in backup.courses) {
      final courseId = item.course.id;
      final course = _reconcile(
        item.course.toFirestore(),
        existingCourses[courseId]?.toFirestore(),
        writeTime,
      );
      if (course != null) {
        await courses.saveCourse(CourseRecord.fromFirestore(courseId, course));
      }
      final isNew = !existingCourses.containsKey(courseId);
      final currentMeetings = isNew
          ? const <String, MeetingRecord>{}
          : {
              for (final meeting in await meetings.listMeetings(courseId))
                meeting.id: meeting,
            };
      for (final meeting in item.meetings) {
        final data = _reconcile(
          meeting.toFirestore(),
          currentMeetings[meeting.id]?.toFirestore(),
          writeTime,
        );
        if (data != null) {
          await meetings.saveMeeting(
            courseId,
            MeetingRecord.fromFirestore(meeting.id, data),
          );
        }
      }
      final currentSessions = isNew
          ? const <String, SessionRecord>{}
          : {
              for (final session in await sessions.listSessions(courseId))
                session.id: session,
            };
      for (final session in item.sessions) {
        final data = _reconcile(
          session.toFirestore(),
          currentSessions[session.id]?.toFirestore(),
          writeTime,
        );
        if (data != null) {
          await sessions.saveSession(
            courseId,
            SessionRecord.fromFirestore(session.id, data),
          );
        }
      }
    }
  }
}

/// Null when nothing needs writing. A new record keeps the backup's audit
/// fields; an existing one keeps its createdAt and moves updatedAt forward,
/// as the Firestore rules require for updates.
Map<String, Object?>? _reconcile(
  Map<String, Object?> backup,
  Map<String, Object?>? current,
  DateTime writeTime,
) {
  if (current == null) return backup;
  if (_sameContent(backup, current)) return null;
  final currentUpdated = (current['updatedAt']! as Timestamp).toDate().toUtc();
  final updated = writeTime.isAfter(currentUpdated)
      ? writeTime
      : currentUpdated;
  return {
    ...backup,
    'createdAt': current['createdAt'],
    'updatedAt': Timestamp.fromDate(updated),
  };
}

bool _sameContent(Map<String, Object?> left, Map<String, Object?> right) {
  Map<String, Object?> content(Map<String, Object?> data) => {...data}
    ..remove('createdAt')
    ..remove('updatedAt');
  return _canonical(_toJson(content(left))) ==
      _canonical(_toJson(content(right)));
}

String _checksum(Object? data) =>
    sha256.convert(utf8.encode(_canonical(data))).toString();

String _canonical(Object? value) => jsonEncode(_sorted(value));

Object? _sorted(Object? value) => switch (value) {
  Map() => {
    for (final key in (value.keys.cast<String>().toList()..sort()))
      key: _sorted(value[key]),
  },
  List() => [for (final item in value) _sorted(item)],
  _ => value,
};

Object? _toJson(Object? value) => switch (value) {
  Timestamp() => {_timestampKey: value.toDate().toUtc().toIso8601String()},
  Map() => {
    for (final entry in value.entries)
      entry.key as String: _toJson(entry.value),
  },
  List() => [for (final item in value) _toJson(item)],
  _ => value,
};

Object? _fromJson(Object? value) {
  if (value is Map) {
    if (value.length == 1 && value.containsKey(_timestampKey)) {
      final parsed = DateTime.tryParse(value[_timestampKey] as String? ?? '');
      if (parsed == null) throw const FormatException('Data inválida.');
      return Timestamp.fromDate(parsed.toUtc());
    }
    return <String, Object?>{
      for (final entry in value.entries)
        entry.key as String: _fromJson(entry.value),
    };
  }
  if (value is List) return [for (final item in value) _fromJson(item)];
  return value;
}

Map<String, Object?> _map(Object? value, Set<String> keys) {
  if (value is! Map<String, Object?> ||
      value.length != keys.length ||
      !value.keys.every(keys.contains)) {
    throw const FormatException('Estrutura de backup inválida.');
  }
  return value;
}

List<Object?> _list(Object? value, int max) {
  if (value is! List<Object?> || value.length > max) {
    throw const FormatException('Estrutura de backup inválida.');
  }
  return value;
}

String _id(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.length > 128 ||
      value.trim() != value ||
      value.contains('/') ||
      value == '.' ||
      value == '..') {
    throw const FormatException('Identificador inválido.');
  }
  return value;
}

final class _Slot {
  const _Slot(this.courseId, this.session, {required this.fromBackup});

  final String courseId;
  final SessionRecord session;
  final bool fromBackup;
}
