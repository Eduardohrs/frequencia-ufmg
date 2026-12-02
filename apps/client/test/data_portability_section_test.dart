import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/academic_repositories.dart';
import 'package:frequencia_ufmg/data/user_data_export.dart';
import 'package:frequencia_ufmg/domain/attendance.dart';
import 'package:frequencia_ufmg/features/settings/backup_file_io.dart';
import 'package:frequencia_ufmg/features/settings/data_portability_section.dart';

final _at = DateTime.utc(2026, 7, 1);

CourseRecord _course(String id, String name) => CourseRecord(
  id: id,
  code: 'DCC${100 + id.codeUnitAt(0)}',
  name: name,
  workload: 60,
  term: '2026-2',
  createdAt: _at,
  updatedAt: _at,
);

final class _Repos
    implements CourseRepository, MeetingRepository, SessionRepository {
  final courses = <String, CourseRecord>{};
  Object? listError;
  Object? saveError;

  @override
  Future<List<CourseRecord>> listCourses() async {
    if (listError case final error?) throw error;
    return courses.values.toList();
  }

  @override
  Future<void> saveCourse(CourseRecord course) async {
    if (saveError case final error?) throw error;
    courses[course.id] = course;
  }

  @override
  Future<void> deleteCourse(String courseId) async {}
  @override
  Future<List<MeetingRecord>> listMeetings(String courseId) async => [];
  @override
  Future<void> saveMeeting(String courseId, MeetingRecord meeting) async {}
  @override
  Future<void> deleteMeeting(String courseId, String meetingId) async {}
  final sessions = <String, List<SessionRecord>>{};

  @override
  Future<List<SessionRecord>> listSessions(String courseId) async =>
      sessions[courseId] ?? const [];
  @override
  Future<void> saveSession(String courseId, SessionRecord session) async {}
  @override
  Future<void> deleteSession(String courseId, String sessionId) async {}
}

final class _Files implements BackupFileIo {
  String? savedName;
  String? savedContents;
  bool saveResult = true;
  String? toOpen;
  Object? openError;

  @override
  Future<bool> save(String fileName, String contents) async {
    savedName = fileName;
    savedContents = contents;
    return saveResult;
  }

  @override
  Future<String?> open() async {
    if (openError case final error?) throw error;
    return toOpen;
  }
}

void main() {
  late _Repos repos;
  late _Files files;
  late int restored;

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DataPortabilitySection(
            portability: UserDataPortability(
              courses: repos,
              meetings: repos,
              sessions: repos,
              now: () => DateTime.utc(2026, 12, 2, 12),
            ),
            files: files,
            onRestored: () => restored++,
          ),
        ),
      ),
    );
  }

  setUp(() {
    repos = _Repos()..courses['a'] = _course('a', 'Algoritmos I');
    files = _Files();
    restored = 0;
  });

  testWidgets('exports a dated backup file', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const Key('settings-export')));
    await tester.pumpAndSettle();
    expect(files.savedName, 'frequencia-ufmg-backup-2026-12-02.json');
    expect(UserDataExport.decode(files.savedContents!).courses, hasLength(1));
    expect(find.text('Backup salvo: 1 disciplinas e 0 aulas.'), findsOneWidget);
  });

  testWidgets('a cancelled save and a failed export', (tester) async {
    files.saveResult = false;
    await pump(tester);
    await tester.tap(find.byKey(const Key('settings-export')));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);

    repos.listError = StateError('offline');
    await tester.tap(find.byKey(const Key('settings-export')));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível exportar seus dados.'), findsOneWidget);
  });

  testWidgets('restores after a preview and reloads', (tester) async {
    final backup = UserDataExport(
      exportedAt: DateTime.utc(2026, 11, 20, 12),
      courses: [
        ExportedCourse(
          course: _course('a', 'Algoritmos II'),
          meetings: const [],
          sessions: const [],
        ),
        ExportedCourse(
          course: _course('b', 'Cálculo III'),
          meetings: const [],
          sessions: const [],
        ),
      ],
    );
    files.toOpen = backup.encode();
    await pump(tester);

    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(find.text('Backup de 20/11/2026.'), findsOneWidget);
    expect(find.text('1 disciplinas novas'), findsOneWidget);
    expect(find.text('1 disciplinas atualizadas'), findsOneWidget);
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    expect(repos.courses['a']!.name, 'Algoritmos I');

    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('restore-confirm')));
    await tester.pumpAndSettle();
    expect(repos.courses['a']!.name, 'Algoritmos II');
    expect(repos.courses.keys, containsAll(['a', 'b']));
    expect(find.text('Backup restaurado.'), findsOneWidget);
    expect(restored, 1);

    repos.courses['a'] = _course('a', 'Algoritmos I');
    repos.saveError = StateError('offline');
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('restore-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('A restauração parou no meio'), findsOneWidget);
    expect(restored, 1);
  });

  testWidgets('blocks a restore that overlaps classes kept in the account', (
    tester,
  ) async {
    SessionRecord session(String id) => SessionRecord(
      id: id,
      startsAt: DateTime.utc(2026, 8, 3, 11),
      endsAt: DateTime.utc(2026, 8, 3, 13),
      lessonCount: QuantidadeAulas.two,
      callCount: NumeroChamadas.one,
      createdAt: _at,
      updatedAt: _at,
    );
    repos.sessions['a'] = [session('kept')];
    files.toOpen = UserDataExport(
      exportedAt: DateTime.utc(2026, 11, 20, 12),
      courses: [
        ExportedCourse(
          course: _course('b', 'Cálculo III'),
          meetings: const [],
          sessions: [session('restored')],
        ),
      ],
    ).encode();
    await pump(tester);
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('restore-conflicts')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('restore-confirm')))
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();

    // A class added between the preview and the confirmation still blocks.
    repos.sessions.clear();
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    repos.sessions['a'] = [session('kept')];
    await tester.tap(find.byKey(const Key('restore-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Nada foi gravado'), findsOneWidget);
    expect(repos.courses.keys, ['a']);
  });

  testWidgets('blocks a backup whose own classes overlap', (tester) async {
    SessionRecord session(String id) => SessionRecord(
      id: id,
      startsAt: DateTime.utc(2026, 8, 3, 11),
      endsAt: DateTime.utc(2026, 8, 3, 13),
      lessonCount: QuantidadeAulas.two,
      callCount: NumeroChamadas.one,
      createdAt: _at,
      updatedAt: _at,
    );
    files.toOpen = UserDataExport(
      exportedAt: DateTime.utc(2026, 11, 20, 12),
      courses: [
        ExportedCourse(
          course: _course('b', 'Cálculo III'),
          meetings: const [],
          sessions: [session('one'), session('two')],
        ),
      ],
    ).encode();
    await pump(tester);
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('O backup tem 1 par(es) de aulas no mesmo horário'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('restore-confirm')))
          .onPressed,
      isNull,
    );
  });

  testWidgets('explains duplicate codes and expired terms', (tester) async {
    final old = CourseRecord(
      id: 'old',
      code: 'MAT001',
      name: 'Cálculo I',
      workload: 60,
      term: '2025-2',
      createdAt: _at,
      updatedAt: _at,
    );
    final clash = CourseRecord(
      id: 'other',
      code: repos.courses['a']!.code,
      name: 'Algoritmos I',
      workload: 60,
      term: '2026-2',
      createdAt: _at,
      updatedAt: _at,
    );
    files.toOpen = UserDataExport(
      exportedAt: DateTime.utc(2026, 11, 20, 12),
      courses: [
        for (final course in [old, clash])
          ExportedCourse(
            course: course,
            meetings: const [],
            sessions: const [],
          ),
      ],
    ).encode();
    await pump(tester);
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('restore-duplicate-codes')), findsOneWidget);
    expect(find.byKey(const Key('restore-expired')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('restore-confirm')))
          .onPressed,
      isNull,
    );
  });

  testWidgets('explains a preview that cannot reach the account', (
    tester,
  ) async {
    files.toOpen = UserDataExport(
      exportedAt: DateTime.utc(2026, 11, 20, 12),
      courses: const [],
    ).encode();
    repos.listError = StateError('offline');
    await pump(tester);
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.textContaining('Não foi possível comparar o backup'),
      findsOneWidget,
    );
  });

  testWidgets('explains unreadable files and ignores a cancelled pick', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    files.toOpen = '{"format":';
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(
      find.text('O arquivo está incompleto ou corrompido.'),
      findsOneWidget,
    );

    files.openError = StateError('denied');
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível ler o backup.'), findsOneWidget);
  });
}
