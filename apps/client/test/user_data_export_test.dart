import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/academic_repositories.dart';
import 'package:frequencia_ufmg/data/calendar_status.dart';
import 'package:frequencia_ufmg/data/user_data_export.dart';
import 'package:frequencia_ufmg/domain/attendance.dart';

final _created = DateTime.utc(2026, 7, 1);
final _updated = DateTime.utc(2026, 7, 2);

CourseRecord _course(
  String id, {
  String name = 'Algoritmos I',
  CourseModality modality = CourseModality.inPerson,
  String? code,
  String term = '2026-2',
}) => CourseRecord(
  id: id,
  modality: modality,
  code: code ?? 'DCC${id.hashCode.abs() % 900 + 100}',
  name: name,
  nickname: id == 'b' ? 'ALG' : null,
  workload: 60,
  term: term,
  startsOn: id == 'a' ? DateTime.utc(2026, 8, 3) : null,
  endsOn: id == 'a' ? DateTime.utc(2026, 12, 5) : null,
  createdAt: _created,
  updatedAt: _updated,
);

MeetingRecord _meeting(String id) => MeetingRecord(
  id: id,
  weekday: DateTime.monday,
  startMinutes: 480,
  endMinutes: 580,
  lessonCount: QuantidadeAulas.two,
  callCount: NumeroChamadas.one,
  createdAt: _created,
  updatedAt: _updated,
);

SessionRecord _session(
  String id, {
  SituacaoFrequencia? status,
  int day = 3,
  SessionCalendarStatus calendar = SessionCalendarStatus.scheduled,
}) => SessionRecord(
  id: id,
  startsAt: DateTime.utc(2026, 8, day, 11),
  endsAt: DateTime.utc(2026, 8, day, 13),
  lessonCount: QuantidadeAulas.two,
  callCount: NumeroChamadas.two,
  attendanceStatus: status,
  absences: status == null ? null : 0,
  calendarStatus: calendar,
  assessmentTitle: id == 's2' ? 'Prova 1' : null,
  createdAt: _created,
  updatedAt: _updated,
);

final class _Store
    implements CourseRepository, MeetingRepository, SessionRepository {
  final courses = <String, CourseRecord>{};
  final meetings = <String, Map<String, MeetingRecord>>{};
  final sessions = <String, Map<String, SessionRecord>>{};
  var writes = 0;

  @override
  Future<List<CourseRecord>> listCourses() async => courses.values.toList();
  @override
  Future<void> saveCourse(CourseRecord course) async {
    writes++;
    courses[course.id] = course;
  }

  @override
  Future<void> deleteCourse(String courseId) async => courses.remove(courseId);
  @override
  Future<List<MeetingRecord>> listMeetings(String courseId) async =>
      (meetings[courseId] ?? {}).values.toList();
  @override
  Future<void> saveMeeting(String courseId, MeetingRecord meeting) async {
    writes++;
    (meetings[courseId] ??= {})[meeting.id] = meeting;
  }

  @override
  Future<void> deleteMeeting(String courseId, String meetingId) async =>
      meetings[courseId]?.remove(meetingId);
  @override
  Future<List<SessionRecord>> listSessions(String courseId) async =>
      (sessions[courseId] ?? {}).values.toList();
  @override
  Future<void> saveSession(String courseId, SessionRecord session) async {
    writes++;
    (sessions[courseId] ??= {})[session.id] = session;
  }

  @override
  Future<void> deleteSession(String courseId, String sessionId) async =>
      sessions[courseId]?.remove(sessionId);

  String snapshot() => jsonEncode({
    for (final id in (courses.keys.toList()..sort()))
      id: {
        'course': courses[id]!.toFirestore().toString(),
        'meetings': [
          for (final key in ((meetings[id] ?? {}).keys.toList()..sort()))
            meetings[id]![key]!.toFirestore().toString(),
        ],
        'sessions': [
          for (final key in ((sessions[id] ?? {}).keys.toList()..sort()))
            sessions[id]![key]!.toFirestore().toString(),
        ],
      },
  });
}

UserDataPortability _portability(_Store store) => UserDataPortability(
  courses: store,
  meetings: store,
  sessions: store,
  now: () => DateTime.utc(2026, 12, 2, 12),
);

_Store _seeded() {
  final store = _Store();
  store.courses['b'] = _course('b');
  store.courses['a'] = _course('a', name: 'CÁLCULO III');
  store.meetings['a'] = {'m1': _meeting('m1')};
  store.sessions['a'] = {
    's2': _session('s2', status: SituacaoFrequencia.present, day: 10),
    's1': _session('s1'),
  };
  return store;
}

void main() {
  test('exports, decodes and restores into an empty account', () async {
    final source = _seeded();
    final backup = await _portability(source).export();
    expect(backup.courses.map((c) => c.course.id), ['a', 'b']);
    expect(backup.meetingCount, 1);
    expect(backup.sessionCount, 2);
    expect(backup.courses.first.sessions.map((s) => s.id), ['s1', 's2']);

    final text = backup.encode();
    expect(text, isNot(contains('token')));
    final decoded = UserDataExport.decode(text);
    expect(decoded.exportedAt, DateTime.utc(2026, 12, 2, 12));
    expect(decoded.encode(), text);

    final target = _Store();
    final portability = _portability(target);
    final preview = await portability.preview(decoded);
    expect(preview.newCourses, 2);
    expect(preview.updatedCourses, 0);
    expect(preview.unchangedCourses, 0);
    expect(preview.meetings, 1);
    expect(preview.sessions, 2);

    await portability.restore(decoded);
    expect(target.snapshot(), source.snapshot());
    expect(target.courses['a']!.startsOn, DateTime.utc(2026, 8, 3));
    expect(target.courses['b']!.nickname, 'ALG');
    expect(
      target.sessions['a']!['s2']!.attendanceStatus,
      SituacaoFrequencia.present,
    );
  });

  test('restore is idempotent and keeps records only in the account', () async {
    final source = _seeded();
    final backup = UserDataExport.decode(
      (await _portability(source).export()).encode(),
    );
    final target = _seeded();
    target.courses['extra'] = _course('extra');
    target.courses['b'] = _course('b', name: 'Outro nome');
    final portability = _portability(target);

    final preview = await portability.preview(backup);
    expect(preview.newCourses, 0);
    expect(preview.updatedCourses, 1);
    expect(preview.unchangedCourses, 1);

    await portability.restore(backup);
    final once = target.snapshot();
    await portability.restore(backup);
    expect(target.snapshot(), once);
    expect(target.courses.keys, containsAll(['a', 'b', 'extra']));
    expect(target.courses['b']!.name, 'Algoritmos I');
  });

  test(
    'updates keep createdAt, move updatedAt forward and skip equal records',
    () async {
      final backup = UserDataExport.decode(
        (await _portability(_seeded()).export()).encode(),
      );
      final target = _seeded();
      final later = DateTime.utc(2026, 12, 3);
      final edited = SessionRecord(
        id: 's2',
        startsAt: DateTime.utc(2026, 8, 10, 11),
        endsAt: DateTime.utc(2026, 8, 10, 13),
        lessonCount: QuantidadeAulas.two,
        callCount: NumeroChamadas.two,
        attendanceStatus: SituacaoFrequencia.absent,
        absences: 2,
        createdAt: _created,
        updatedAt: later,
      );
      target.sessions['a']!['s2'] = edited;
      target.meetings['a']!['m1'] = MeetingRecord(
        id: 'm1',
        weekday: DateTime.tuesday,
        startMinutes: 480,
        endMinutes: 580,
        lessonCount: QuantidadeAulas.two,
        callCount: NumeroChamadas.one,
        createdAt: _created,
        updatedAt: _updated,
      );
      target.writes = 0;

      await _portability(target).restore(backup);

      final restored = target.sessions['a']!['s2']!;
      expect(restored.attendanceStatus, SituacaoFrequencia.present);
      expect(restored.createdAt, _created);
      expect(restored.updatedAt, later);
      final meeting = target.meetings['a']!['m1']!;
      expect(meeting.weekday, DateTime.monday);
      expect(meeting.updatedAt, DateTime.utc(2026, 12, 2, 12));
      expect(target.writes, 2);
    },
  );

  test('refuses to overlap classes that stay in the account', () async {
    final backup = UserDataExport.decode(
      (await _portability(_seeded()).export()).encode(),
    );
    final target = _Store();
    target.courses['other'] = _course('other');
    target.sessions['other'] = {'x': _session('x')};
    final portability = _portability(target);

    final preview = await portability.preview(backup);
    expect(preview.conflicts, hasLength(1));
    expect(preview.conflicts.single.otherCourseId, 'other');
    expect(preview.conflicts.single.other.id, 'x');
    expect(preview.conflicts.single.otherFromBackup, isFalse);
    expect(preview.conflicts.single.restoredCourseId, 'a');
    expect(preview.conflicts.single.restored.id, 's1');
    await expectLater(
      portability.restore(backup),
      throwsA(
        isA<RestoreConflictException>().having(
          (e) => e.conflicts.length,
          'conflicts',
          1,
        ),
      ),
    );
    expect(target.writes, 0);
  });

  group('rejects', () {
    late String valid;
    late Map<String, Object?> root;

    setUp(() async {
      valid = (await _portability(_seeded()).export()).encode();
      root = jsonDecode(valid) as Map<String, Object?>;
    });

    void rejects(String text, Matcher message) => expect(
      () => UserDataExport.decode(text),
      throwsA(
        isA<FormatException>().having((e) => e.message, 'message', message),
      ),
    );

    test('a truncated file', () {
      rejects(valid.substring(0, valid.length ~/ 2), contains('incompleto'));
    });

    test('a tampered file', () {
      rejects(
        valid.replaceFirst('Algoritmos I', 'Algoritmos X'),
        contains('checksum'),
      );
      rejects(jsonEncode({...root, 'sha256': 7}), contains('checksum'));
    });

    test('another format, version or shape', () {
      rejects(
        jsonEncode({...root, 'format': 'x'}),
        contains('não é um backup'),
      );
      rejects(jsonEncode({...root, 'version': 2}), contains('Versão'));
      rejects(jsonEncode({...root, 'extra': 1}), contains('Estrutura'));
      rejects(jsonEncode([1]), contains('Estrutura'));
      rejects(jsonEncode({...root, 'exportedAt': 'ontem'}), contains('Data'));
    });

    String signed(Map<String, Object?> data) {
      // Builds a file with a correct checksum around arbitrary data by
      // reusing the encoder on an empty export and swapping the payload.
      final empty =
          jsonDecode(
                UserDataExport(
                  exportedAt: DateTime.utc(2026),
                  courses: const [],
                ).encode(),
              )
              as Map<String, Object?>;
      expect(empty['data'], {'courses': []});
      return jsonEncode({...empty, 'data': data, 'sha256': _checksumOf(data)});
    }

    test('duplicated, invalid or schema-breaking records', () {
      final data = root['data']! as Map<String, Object?>;
      final courses = data['courses']! as List<Object?>;
      final first = courses.first! as Map<String, Object?>;
      rejects(
        signed({
          'courses': [first, first],
        }),
        contains('Disciplina repetida'),
      );
      final meeting = (first['meetings']! as List).first;
      rejects(
        signed({
          'courses': [
            {
              ...first,
              'meetings': [meeting, meeting],
            },
          ],
        }),
        contains('Horário repetido'),
      );
      final session = (first['sessions']! as List).first;
      rejects(
        signed({
          'courses': [
            {
              ...first,
              'sessions': [session, session],
            },
          ],
        }),
        contains('Aula repetida'),
      );
      for (final id in ['', ' a', 'a/b', '..', 'x' * 129, 7]) {
        rejects(
          signed({
            'courses': [
              {...first, 'id': id},
            ],
          }),
          contains('Identificador'),
        );
      }
      rejects(
        signed({
          'courses': [
            {
              ...first,
              'document': {
                ...(first['document']! as Map<String, Object?>),
                'createdAt': {r'$timestamp': 'nunca'},
              },
            },
          ],
        }),
        contains('Data inválida'),
      );
      rejects(
        signed({
          'courses': [
            {...first, 'document': 'texto'},
          ],
        }),
        contains('Estrutura'),
      );
      rejects(
        signed({'courses': List.filled(61, first)}),
        contains('Estrutura'),
      );
    });
  });

  test('refuses to export more courses than a backup may hold', () async {
    final store = _Store();
    for (var i = 0; i < 61; i++) {
      store.courses['c$i'] = _course('c$i');
    }
    expect(() => _portability(store).export(), throwsA(isA<FormatException>()));
  });

  test('refuses a backup whose own classes overlap', () async {
    final source = _seeded();
    source.sessions['b'] = {'clash': _session('clash')};
    final backup = await _portability(source).export();
    final target = _Store();
    final preview = await _portability(target).preview(backup);
    expect(preview.conflicts, hasLength(1));
    final conflict = preview.conflicts.single;
    expect(conflict.otherFromBackup, isTrue);
    expect({conflict.restoredCourseId, conflict.otherCourseId}, {'a', 'b'});
    await expectLater(
      _portability(target).restore(backup),
      throwsA(isA<RestoreConflictException>()),
    );
    expect(target.writes, 0);
  });

  test('cancelled, holiday and online classes free their slot', () async {
    final source = _seeded();
    source.courses['b'] = _course('b', modality: CourseModality.online);
    source.sessions['b'] = {'live': _session('live')};
    source.sessions['a']!['off'] = _session(
      'off',
      day: 17,
      calendar: SessionCalendarStatus.cancelled,
    );
    final backup = await _portability(source).export();
    final target = _Store();
    target.courses['x'] = _course('x');
    target.sessions['x'] = {
      'holiday': _session('holiday', calendar: SessionCalendarStatus.holiday),
      'busy': _session('busy', day: 17),
      'busy2': _session('busy2', day: 17),
    };
    target.courses['web'] = _course('web', modality: CourseModality.online);
    target.sessions['web'] = {'stream': _session('stream')};

    // `off` is cancelled, so the kept `busy` class may use its slot; the
    // online disciplines don't clash with in-person ones; two kept classes
    // that already overlap are not the restore's to judge.
    final portability = _portability(target);
    expect((await portability.preview(backup)).conflicts, isEmpty);
    await portability.restore(backup);
    expect(target.sessions['b']!.keys, ['live']);
  });

  test('a discipline the backup makes in-person clashes again', () async {
    final source = _Store();
    source.courses['b'] = _course('b');
    source.sessions['b'] = {'live': _session('live')};
    final backup = await _portability(source).export();
    final target = _Store();
    target.courses['b'] = _course('b', modality: CourseModality.online);
    target.courses['a'] = _course('a');
    target.sessions['a'] = {'s1': _session('s1')};
    final conflicts = (await _portability(target).preview(backup)).conflicts;
    expect(conflicts.single.other.id, 's1');
    expect(conflicts.single.restored.id, 'live');
  });

  test('refuses files larger than a backup can be', () {
    final text = UserDataExport(
      exportedAt: DateTime.utc(2026, 12, 2),
      courses: const [],
    ).encode();
    expect(UserDataExport.decode(text).courses, isEmpty);
    expect(
      () => UserDataExport.decode(text, maxBytes: text.length - 1),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('grande demais'),
        ),
      ),
    );
  });

  test('refuses a course code another discipline already uses', () async {
    final backup = await _portability(_seeded()).export();
    final target = _Store();
    final code = backup.courses.first.course.code;
    target.courses['recreated'] = _course('recreated', code: code);
    final portability = _portability(target);

    expect((await portability.preview(backup)).duplicateCodes, [code]);
    expect((await portability.preview(backup)).blocked, isTrue);
    await expectLater(
      portability.restore(backup),
      throwsA(
        isA<RestoreConflictException>().having(
          (e) => e.duplicateCodes,
          'codes',
          [code],
        ),
      ),
    );
    expect(target.writes, 0);

    // Restoring over the same id is an update, not a collision.
    target.courses.remove('recreated');
    target.courses['a'] = backup.courses.first.course;
    expect((await portability.preview(backup)).duplicateCodes, isEmpty);
  });

  test('leaves courses of expired terms in the file', () async {
    final source = _seeded();
    source.courses['old'] = _course('old', term: '2025-2');
    source.sessions['old'] = {'past': _session('past', day: 24)};
    final backup = await _portability(source).export();
    final target = _Store();
    final portability = _portability(target);

    final preview = await portability.preview(backup);
    expect(preview.expiredCourses, 1);
    expect(preview.newCourses, 2);
    expect(preview.sessions, 2);
    await portability.restore(backup);
    expect(target.courses.keys, isNot(contains('old')));
    expect(target.sessions.keys, isNot(contains('old')));
  });

  test(
    'a course the backup makes in-person rechecks its kept classes',
    () async {
      final source = _Store();
      source.courses['b'] = _course('b');
      final backup = await _portability(source).export();
      final target = _Store();
      target.courses['b'] = _course('b', modality: CourseModality.online);
      target.sessions['b'] = {'live': _session('live')};
      target.courses['a'] = _course('a');
      target.sessions['a'] = {'s1': _session('s1')};

      final conflicts = (await _portability(target).preview(backup)).conflicts;
      expect(conflicts, hasLength(1));
      expect(conflicts.single.otherFromBackup, isFalse);
      expect(
        {conflicts.single.restored.id, conflicts.single.other.id},
        {'live', 's1'},
      );
    },
  );
}

String _checksumOf(Map<String, Object?> data) {
  // Same canonical form as the encoder: sorted keys, compact JSON.
  Object? sorted(Object? value) => switch (value) {
    Map() => {
      for (final key in (value.keys.cast<String>().toList()..sort()))
        key: sorted(value[key]),
    },
    List() => [for (final item in value) sorted(item)],
    _ => value,
  };
  return sha256.convert(utf8.encode(jsonEncode(sorted(data)))).toString();
}
