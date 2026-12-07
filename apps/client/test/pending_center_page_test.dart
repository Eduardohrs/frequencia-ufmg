import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest.dart' as tz_data;

import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/moodle_inbox_snapshot.dart';
import 'package:frequencia_ufmg/data/ufmg_mail.dart';
import 'package:frequencia_ufmg/domain/attendance.dart';
import 'package:frequencia_ufmg/features/notifications/pending_center_page.dart';
import 'package:frequencia_ufmg/features/notifications/pending_material_failures.dart';
import 'package:frequencia_ufmg/features/ufmg/academic_sync_feedback.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';

import 'helpers/moodle_inbox_fixture.dart';

final _now = DateTime.utc(2026, 11, 29, 18);

CourseRecord _course() => CourseRecord(
  id: 'course-1',
  code: 'DCC203',
  name: 'Programação Orientada a Objetos',
  nickname: 'POO',
  workload: 60,
  term: '2026-2',
  createdAt: _now,
  updatedAt: _now,
);

SessionRecord _session({
  required String id,
  required DateTime startsAt,
  int? absences,
}) => SessionRecord(
  id: id,
  startsAt: startsAt,
  endsAt: startsAt.add(const Duration(hours: 2)),
  lessonCount: QuantidadeAulas.two,
  callCount: NumeroChamadas.one,
  absences: absences,
  createdAt: _now,
  updatedAt: _now,
);

PythonMoodleDate _date() => PythonMoodleDate(
  id: 'moodle-activity-7',
  courseId: 'course-1',
  courseCode: 'DCC203',
  title: 'Lista de exercícios',
  dueAt: _now.add(const Duration(days: 1)),
  kind: 'assignment',
);

void main() {
  setUpAll(tz_data.initializeTimeZones);
  _materialTests();
  _attendanceGroupTests();
  _inboxTests();
  _ufmgMailTests();

  testWidgets('routes pending attendance and an upcoming activity', (
    tester,
  ) async {
    final logger = _Logger();
    final calls = <String>[];
    final course = _course();
    final oldClass = _session(
      id: 'class-yesterday',
      startsAt: _now.subtract(const Duration(days: 1)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: {
            course.id: [oldClass],
          },
          datesByCourse: {
            course.id: [_date()],
          },
          now: () => _now,
          logger: logger,
          onOpenAttendance: (selected, session) async =>
              calls.add('attendance:${selected.id}:${session.id}'),
          onOpenDate: (selected, entry) async =>
              calls.add('date:${selected.id}:${entry.date?.id}'),
          onOpenCalendar: () async => calls.add('calendar'),
          onOpenSyncIssue: () async => calls.add('sync'),
          onReviewSchedules: (_) async => calls.add('schedules'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('POO'), findsOneWidget);
    expect(find.text('Lista de exercícios'), findsOneWidget);
    await tester.tap(
      find.byKey(
        const Key('pending-center-attendance-course-1-class-yesterday'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('pending-center-date-course-1-moodle-activity-7')),
    );
    await tester.pumpAndSettle();

    expect(calls, [
      'attendance:course-1:class-yesterday',
      'date:course-1:moodle-activity-7',
    ]);
    expect(logger.errors, isEmpty);
  });

  testWidgets('shows the saved-copy state and a calm empty state', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: const [],
          sessionsByCourse: const {},
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          isLocalCopy: true,
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Mostrando a última cópia salva neste aparelho.'),
      findsOneWidget,
    );
    expect(find.text('Tudo em dia.'), findsOneWidget);
    expect(find.text('Sem prazos próximos.'), findsOneWidget);
  });

  testWidgets('loads attendance from separate reads when overview is absent', (
    tester,
  ) async {
    final course = _course();
    final session = _session(
      id: 'fallback-pending',
      startsAt: _now.subtract(const Duration(days: 1)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: const {},
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          loadSessions: () async => PendingSessionLoadResult(
            sessionsByCourse: {
              course.id: [session],
            },
          ),
          loadSessionsOnOpen: true,
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(
        const Key('pending-center-attendance-course-1-fallback-pending'),
      ),
      findsOneWidget,
    );
    expect(find.text('Tudo em dia.'), findsNothing);
  });

  testWidgets('removes corrected attendance after returning to Avisos', (
    tester,
  ) async {
    final course = _course();
    var current = _session(
      id: 'corrected-pending',
      startsAt: _now.subtract(const Duration(days: 1)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: {
            course.id: [current],
          },
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          loadSessions: () async => PendingSessionLoadResult(
            sessionsByCourse: {
              course.id: [current],
            },
          ),
          onOpenAttendance: (_, _) async {
            current = _session(
              id: 'corrected-pending',
              startsAt: current.startsAt,
              absences: 0,
            );
          },
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    final key = const Key(
      'pending-center-attendance-course-1-corrected-pending',
    );
    expect(find.byKey(key), findsOneWidget);

    await tester.tap(find.byKey(key));
    await tester.pumpAndSettle();

    expect(find.byKey(key), findsNothing);
    expect(find.text('Tudo em dia.'), findsOneWidget);
  });

  testWidgets('keeps the current list and logs a failed session refresh', (
    tester,
  ) async {
    final course = _course();
    final session = _session(
      id: 'still-visible',
      startsAt: _now.subtract(const Duration(days: 1)),
    );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: {
            course.id: [session],
          },
          datesByCourse: const {},
          now: () => _now,
          logger: logger,
          loadSessions: () => Future.error(StateError('offline')),
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('pending-center-attendance-course-1-still-visible')),
    );
    await tester.pumpAndSettle();

    expect(find.text('POO'), findsOneWidget);
    expect(logger.errors, contains('pending_center_sessions'));
    expect(
      find.byKey(const Key('pending-center-sessions-error')),
      findsOneWidget,
    );
    expect(find.text('Tudo em dia.'), findsNothing);
  });

  testWidgets('fallback failure does not claim that everything is clear', (
    tester,
  ) async {
    var attempts = 0;
    final course = _course();
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: const {},
          datesByCourse: const {},
          now: () => _now,
          logger: logger,
          loadSessions: () async {
            attempts++;
            if (attempts == 1) throw StateError('offline');
            return PendingSessionLoadResult(
              sessionsByCourse: {course.id: const []},
            );
          },
          loadSessionsOnOpen: true,
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('pending-center-sessions-error')),
      findsOneWidget,
    );
    expect(find.text('Tudo em dia.'), findsNothing);
    await tester.tap(find.byTooltip('Tentar novamente'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(
      find.byKey(const Key('pending-center-sessions-error')),
      findsNothing,
    );
    expect(find.text('Tudo em dia.'), findsOneWidget);
    expect(logger.errors, contains('pending_center_sessions'));
  });

  testWidgets('identifies the discipline and routes its sync issue', (
    tester,
  ) async {
    final course = _course();
    var openedResult = false;
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: const {},
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          syncIssues: const [
            AcademicSyncIssue(
              'course-1',
              'DCC203',
              'activities',
              'update_failed',
            ),
          ],
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async => openedResult = true,
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('POO'), findsOneWidget);
    expect(
      find.text('Não foi possível atualizar esta informação.'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('pending-center-sync-activities-course-1')),
    );
    await tester.pumpAndSettle();
    expect(openedResult, isTrue);
  });

  testWidgets('opens the exact schedule review and routes schedule notices', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 2200);
    tester.view.devicePixelRatio = 1;
    final course = _course();
    final gateway = _ScheduleGateway()
      ..items = const [
        PythonSchedulePendency(
          id: 'pendency-1',
          courseId: 'course-1',
          courseCode: 'DCC203',
          courseName: 'Programação Orientada a Objetos',
          currentSchedule: 'terça, 14h',
          newSchedule: 'quinta, 14h',
          reason: 'Mudança da fonte',
          status: 'pending',
        ),
      ];
    final reviewedIds = <String?>[];
    var openedCalendar = false;
    var openedSyncResult = false;
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: const {},
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          scheduleGateway: gateway,
          syncIssues: const [
            AcademicSyncIssue('', 'DCC203', 'schedule', 'schedule_review'),
            AcademicSyncIssue('', '', 'dates', 'unmatched_dates'),
            AcademicSyncIssue(
              '',
              '',
              'teaching_plan',
              'teaching_plan_not_published',
            ),
            AcademicSyncIssue('', '', 'other', 'new_reason'),
          ],
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async => openedCalendar = true,
          onOpenSyncIssue: () async => openedSyncResult = true,
          onReviewSchedules: (id) async => reviewedIds.add(id),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('terça, 14h → quinta, 14h'), findsOneWidget);
    expect(find.text('POO'), findsOneWidget);
    expect(find.text('Datas das disciplinas'), findsOneWidget);
    expect(find.text('Plano de ensino'), findsOneWidget);
    expect(find.text('Sincronização acadêmica'), findsOneWidget);

    await tester.tap(
      find.byKey(const Key('pending-center-schedule-pendency-1')),
    );
    await tester.pumpAndSettle();
    expect(reviewedIds, ['pendency-1']);
    await tester.tap(
      find.byKey(const Key('pending-center-sync-schedule-DCC203')),
    );
    await tester.pumpAndSettle();
    expect(reviewedIds, ['pendency-1', null]);
    await tester.tap(find.byKey(const Key('pending-center-sync-other-')));
    await tester.pumpAndSettle();
    expect(openedSyncResult, isTrue);
    await tester.tap(find.byKey(const Key('pending-center-open-calendar')));
    await tester.pumpAndSettle();
    expect(openedCalendar, isTrue);
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  testWidgets('schedule query failure can be retried', (tester) async {
    final gateway = _ScheduleGateway()..failFirstRead = true;
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: const [],
          sessionsByCourse: const {},
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          scheduleGateway: gateway,
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível carregar as mudanças'), findsOneWidget);
    expect(find.text('Tudo em dia.'), findsNothing);
    expect(gateway.readCount, 1);

    await tester.tap(find.byTooltip('Tentar novamente'));
    await tester.pumpAndSettle();
    expect(gateway.readCount, 2);
    expect(find.text('Não foi possível carregar as mudanças'), findsNothing);
    expect(find.text('Tudo em dia.'), findsOneWidget);
  });

  testWidgets('hides historical schedule notice after no open change remains', (
    tester,
  ) async {
    final course = _course();
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: const {},
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          scheduleGateway: _ScheduleGateway(),
          syncIssues: const [
            AcademicSyncIssue(
              'course-1',
              'DCC203',
              'schedule',
              'schedule_review',
            ),
          ],
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Há uma mudança de horário para revisar.'), findsNothing);
    expect(
      find.byKey(const Key('pending-center-sync-schedule-course-1')),
      findsNothing,
    );
    expect(find.text('Tudo em dia.'), findsOneWidget);
  });

  testWidgets('refreshes schedules and sessions after resolving a change', (
    tester,
  ) async {
    final course = _course();
    final pending = _session(
      id: 'schedule-pending',
      startsAt: _now.subtract(const Duration(days: 1)),
    );
    var currentSessions = <SessionRecord>[pending];
    final gateway = _ScheduleGateway()
      ..items = const [
        PythonSchedulePendency(
          id: 'pendency-1',
          courseId: 'course-1',
          courseCode: 'DCC203',
          courseName: 'Programação Orientada a Objetos',
          currentSchedule: 'terça, 14h',
          newSchedule: 'quinta, 14h',
          reason: 'Mudança da fonte',
          status: 'pending',
        ),
      ];
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: {course.id: currentSessions},
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          scheduleGateway: gateway,
          loadSessions: () async => PendingSessionLoadResult(
            sessionsByCourse: {course.id: currentSessions},
          ),
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {
            gateway.items = const [];
            currentSessions = const [];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(
        const Key('pending-center-attendance-course-1-schedule-pending'),
      ),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const Key('pending-center-schedule-pendency-1')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('pending-center-schedule-pendency-1')),
      findsNothing,
    );
    expect(
      find.byKey(
        const Key('pending-center-attendance-course-1-schedule-pending'),
      ),
      findsNothing,
    );
    expect(find.text('Tudo em dia.'), findsOneWidget);
  });

  testWidgets('shows an actionable notice when course dates were unavailable', (
    tester,
  ) async {
    var openedSync = false;
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [_course()],
          sessionsByCourse: const {},
          datesByCourse: const {},
          unavailableDateCourses: const {'course-1'},
          now: () => _now,
          logger: _Logger(),
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async => openedSync = true,
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Tudo em dia.'), findsNothing);
    expect(find.text('Sem prazos próximos.'), findsNothing);
    await tester.tap(find.byKey(const Key('pending-center-dates-unavailable')));
    await tester.pumpAndSettle();
    expect(openedSync, isTrue);
  });

  testWidgets('partial refresh keeps the last sessions of failed courses', (
    tester,
  ) async {
    final first = _course();
    final second = CourseRecord(
      id: 'course-2',
      code: 'DCC205',
      name: 'Estruturas de Dados',
      workload: 60,
      term: '2026-2',
      createdAt: _now,
      updatedAt: _now,
    );
    final yesterday = _now.subtract(const Duration(days: 1));
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [first, second],
          sessionsByCourse: {
            first.id: [_session(id: 'kept', startsAt: yesterday)],
            second.id: [_session(id: 'solved', startsAt: yesterday)],
          },
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          loadSessions: () async => PendingSessionLoadResult(
            sessionsByCourse: {
              second.id: [
                _session(id: 'solved', startsAt: yesterday, absences: 0),
              ],
            },
            failedCourseIds: {first.id},
          ),
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('pending-center-attendance-course-2-solved')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('pending-center-attendance-course-2-solved')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('pending-center-attendance-course-1-kept')),
      findsOneWidget,
    );
    expect(
      find.text('Não foi possível conferir todas as presenças'),
      findsOneWidget,
    );
    expect(find.text('Tudo em dia.'), findsNothing);
  });

  testWidgets('returning from a sync shows the refreshed snapshot', (
    tester,
  ) async {
    final course = _course();
    var synced = false;
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: [course],
          sessionsByCourse: {course.id: const []},
          datesByCourse: const {},
          unavailableDateCourses: {course.id},
          isLocalCopy: true,
          syncIssues: const [
            AcademicSyncIssue('course-1', 'DCC203', 'dates', 'update_failed'),
          ],
          now: () => _now,
          logger: _Logger(),
          loadSessions: () async => PendingSessionLoadResult(
            sessionsByCourse: {course.id: const []},
            courses: [course],
            datesByCourse: synced
                ? {
                    course.id: [_date()],
                  }
                : const {},
            unavailableDateCourses: synced ? const {} : {course.id},
            syncIssues: const [],
            isLocalCopy: !synced,
          ),
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async => synced = true,
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('pending-center-sync-dates-course-1')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('pending-center-dates-unavailable')));
    await tester.pumpAndSettle();

    expect(synced, isTrue);
    expect(
      find.byKey(const Key('pending-center-dates-unavailable')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('pending-center-sync-dates-course-1')),
      findsNothing,
    );
    expect(
      find.text('Mostrando a última cópia salva neste aparelho.'),
      findsNothing,
    );
    expect(find.text('Lista de exercícios'), findsOneWidget);
  });

  for (final flow in ['attendance', 'schedule', 'sync']) {
    testWidgets('a $flow flow that closes Avisos does not refresh it', (
      tester,
    ) async {
      final course = _course();
      final navigatorKey = GlobalKey<NavigatorState>();
      var loads = 0;
      final release = Completer<void>();
      Future<void> closeAvisos() {
        navigatorKey.currentState!.pop();
        return release.future;
      }

      await tester.pumpWidget(
        MaterialApp(navigatorKey: navigatorKey, home: const SizedBox()),
      );
      final gateway = _ScheduleGateway()
        ..items = const [
          PythonSchedulePendency(
            id: 'pendency-1',
            courseId: 'course-1',
            courseCode: 'DCC203',
            courseName: 'Programação Orientada a Objetos',
            currentSchedule: 'terça, 14h',
            newSchedule: 'quinta, 14h',
            reason: 'Mudança da fonte',
            status: 'pending',
          ),
        ];
      navigatorKey.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => PendingCenterPage(
            courses: [course],
            sessionsByCourse: {
              course.id: [
                _session(
                  id: 'class-yesterday',
                  startsAt: _now.subtract(const Duration(days: 1)),
                ),
              ],
            },
            datesByCourse: const {},
            unavailableDateCourses: {course.id},
            now: () => _now,
            logger: _Logger(),
            scheduleGateway: gateway,
            loadSessions: () async {
              loads++;
              return const PendingSessionLoadResult(sessionsByCourse: {});
            },
            onOpenAttendance: (_, _) => closeAvisos(),
            onOpenDate: (_, _) async {},
            onOpenCalendar: () async {},
            onOpenSyncIssue: closeAvisos,
            onReviewSchedules: (_) => closeAvisos(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final key = switch (flow) {
        'attendance' => const Key(
          'pending-center-attendance-course-1-class-yesterday',
        ),
        'schedule' => const Key('pending-center-schedule-pendency-1'),
        _ => const Key('pending-center-dates-unavailable'),
      };
      await tester.ensureVisible(find.byKey(key));
      await tester.tap(find.byKey(key));
      await tester.pumpAndSettle();
      expect(find.byType(PendingCenterPage), findsNothing);
      release.complete();
      await tester.pumpAndSettle();

      expect(find.byType(PendingCenterPage), findsNothing);
      expect(loads, 0);
      expect(gateway.readCount, 1);
      expect(tester.takeException(), isNull);
    });
  }
}

void _materialTests() {
  PendingMaterialFailure failure(
    String id,
    String code, {
    String? courseId = 'course-1',
  }) => PendingMaterialFailure(
    id: '2026-2/3701/$id',
    name: '$id.pdf',
    code: code,
    courseId: courseId,
  );

  Widget page({
    required Future<List<PendingMaterialFailure>> Function() load,
    required List<String> calls,
    bool canOpen = true,
    _Logger? logger,
  }) => MaterialApp(
    home: PendingCenterPage(
      courses: [_course()],
      sessionsByCourse: const {},
      datesByCourse: const {},
      now: () => _now,
      logger: logger ?? _Logger(),
      onOpenAttendance: (_, _) async {},
      onOpenDate: (_, _) async {},
      onOpenCalendar: () async {},
      onOpenSyncIssue: () async => calls.add('sync'),
      onReviewSchedules: (_) async {},
      loadMaterialFailures: load,
      onOpenMaterials: canOpen
          ? (courseId, {required retry}) async =>
                calls.add('materials:$courseId:$retry')
          : null,
    ),
  );

  testWidgets('groups failed files per discipline with one batch retry', (
    tester,
  ) async {
    final calls = <String>[];
    var loads = 0;
    await tester.pumpWidget(
      page(
        calls: calls,
        load: () async {
          loads++;
          return [
            failure('a', 'unavailable'),
            failure('b', 'io_failure'),
            failure('c', 'upstream_404', courseId: null),
            failure('d', 'no_files', courseId: 'removed-course'),
          ];
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Arquivos'), findsOneWidget);
    expect(find.text('Tudo em dia.'), findsNothing);
    expect(find.text('POO'), findsOneWidget);
    expect(
      find.text(
        '2 arquivos não baixados · Sem conexão. Tente novamente quando estiver online.',
      ),
      findsOneWidget,
    );
    // Unknown discipline joins the files without one; nothing to retry.
    expect(find.text('Outros materiais'), findsOneWidget);
    expect(
      find.text('2 arquivos não baixados · Não estão mais no Moodle.'),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('pending-center-files-retry-other')),
      findsNothing,
    );
    expect(find.text('Tentar todos (2)'), findsOneWidget);
    await tester.tap(
      find.byKey(const Key('pending-center-files-retry-course-1')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pending-center-files-other')));
    await tester.pumpAndSettle();
    expect(calls, ['materials:course-1:true', 'materials:null:false']);
    expect(loads, 3);
  });

  testWidgets('a rejected token offers reconnect next to the retry', (
    tester,
  ) async {
    final calls = <String>[];
    await tester.pumpWidget(
      page(
        calls: calls,
        load: () async => [
          failure('a', 'upstream_403'),
          failure('b', 'unavailable'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('2 arquivos não baixados · Reconecte a conta UFMG.'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('pending-center-files-reconnect-course-1')),
    );
    await tester.pumpAndSettle();
    expect(calls, ['sync']);
    expect(
      find.byKey(const Key('pending-center-files-retry-course-1')),
      findsOneWidget,
    );
  });

  testWidgets('single files read naturally and other causes ask to retry', (
    tester,
  ) async {
    await tester.pumpWidget(
      page(
        calls: [],
        canOpen: false,
        load: () async => [
          failure('a', 'upstream_410', courseId: null),
          failure('b', 'body_too_large'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('1 arquivo não baixado · Não está mais no Moodle.'),
      findsOneWidget,
    );
    expect(
      find.text('1 arquivo não baixado · Tente novamente.'),
      findsOneWidget,
    );
    expect(find.text('Tentar novamente'), findsNothing);
    // Without a materials route there is no retry or navigation.
    expect(
      find.byKey(const Key('pending-center-files-retry-course-1')),
      findsNothing,
    );
    final tile = tester.widget<ListTile>(
      find.descendant(
        of: find.byKey(const Key('pending-center-files-course-1')),
        matching: find.byType(ListTile),
      ),
    );
    expect(tile.onTap, isNull);
  });

  testWidgets('an unreadable failure list keeps the center usable', (
    tester,
  ) async {
    final logger = _Logger();
    await tester.pumpWidget(
      page(
        calls: [],
        logger: logger,
        load: () async => throw StateError('disk'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Arquivos'), findsNothing);
    expect(find.text('Tudo em dia.'), findsOneWidget);
    expect(logger.errors, ['pending_center_materials']);
  });
}

final class _Logger implements AppLogger {
  final errors = <String>[];

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {}

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async => errors.add(context);
}

final class _ScheduleGateway implements BackendSchedulePendencyGateway {
  int readCount = 0;
  bool failFirstRead = false;
  List<PythonSchedulePendency> items = const [];

  @override
  Future<List<PythonSchedulePendency>> listSchedulePendencies() async {
    readCount++;
    if (failFirstRead && readCount == 1) throw StateError('temporary failure');
    return items;
  }

  @override
  Future<PythonSchedulePendency> decideSchedulePendency(
    String pendencyId, {
    required PythonScheduleDecision decision,
  }) => throw UnimplementedError();
}

void _inboxTests() {
  Widget page(MoodleInboxRepository repository) => MaterialApp(
    home: PendingCenterPage(
      courses: const [],
      sessionsByCourse: const {},
      datesByCourse: const {},
      now: () => _now,
      logger: _Logger(),
      onOpenAttendance: (_, _) async {},
      onOpenDate: (_, _) async {},
      onOpenCalendar: () async {},
      onOpenSyncIssue: () async {},
      onReviewSchedules: (_) async {},
      moodleInboxRepository: repository,
    ),
  );

  String subtitle(WidgetTester tester) {
    final tile = tester.widget<ListTile>(
      find.descendant(
        of: find.byKey(const Key('pending-center-moodle-inbox')),
        matching: find.byType(ListTile),
      ),
    );
    return (tile.subtitle! as Text).data!;
  }

  MoodleInboxSnapshot snapshot(List<int> unread) =>
      MoodleInboxSnapshot.fromFirestore(
        inboxDocument(
          conversations: [
            for (final (index, count) in unread.indexed)
              inboxConversation(id: 100 - index, unread: count),
          ],
        ),
      );

  testWidgets('Avisos opens Moodle messages with the unread total', (
    tester,
  ) async {
    final pending = Completer<MoodleInboxSnapshot?>();
    final repository = FakeMoodleInboxRepository([
      pending,
      snapshot([2, 1]),
      snapshot([0]),
    ]);
    await tester.pumpWidget(page(repository));
    await tester.pump();
    expect(subtitle(tester), 'Conversas do Moodle');

    pending.complete(snapshot([2, 1]));
    await tester.pumpAndSettle();
    expect(find.text('Mensagens do Moodle'), findsOneWidget);
    expect(subtitle(tester), '3 mensagens não lidas');
    expect(find.text('3'), findsOneWidget);
    // Unread messages are something to look at, so not "Tudo em dia".
    expect(find.text('Tudo em dia.'), findsNothing);

    await tester.tap(find.byKey(const Key('pending-center-moodle-inbox')));
    await tester.pumpAndSettle();
    expect(find.text('Professora Ana'), findsNWidgets(2));
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Returning reloads the count.
    expect(repository.reads, 3);
    expect(subtitle(tester), 'Nenhuma mensagem não lida');
    expect(find.text('Tudo em dia.'), findsOneWidget);
  });

  testWidgets('Avisos explains a missing, single or unreadable inbox', (
    tester,
  ) async {
    await tester.pumpWidget(page(FakeMoodleInboxRepository([null])));
    await tester.pumpAndSettle();
    expect(subtitle(tester), 'Aparecem após a próxima sincronização');

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      page(
        FakeMoodleInboxRepository([
          snapshot([1]),
        ]),
      ),
    );
    await tester.pumpAndSettle();
    expect(subtitle(tester), '1 mensagem não lida');

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      page(FakeMoodleInboxRepository([StateError('offline')])),
    );
    await tester.pumpAndSettle();
    expect(subtitle(tester), 'Conversas do Moodle');
  });

  testWidgets('an inbox read finishing after closing Avisos is ignored', (
    tester,
  ) async {
    final pending = Completer<MoodleInboxSnapshot?>();
    await tester.pumpWidget(page(FakeMoodleInboxRepository([pending])));
    await tester.pumpWidget(const SizedBox());
    pending.complete(null);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

void _attendanceGroupTests() {
  CourseRecord course(int index) => CourseRecord(
    id: 'course-$index',
    code: 'DCC$index',
    name: 'Disciplina $index',
    workload: 60,
    term: '2026-2',
    createdAt: _now,
    updatedAt: _now,
  );

  testWidgets(
    'summarizes pending classes per discipline, newest first, behind Arquivos',
    (tester) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final courses = [for (var i = 1; i <= 7; i++) course(i)];
      // Discipline i has i pending classes; its newest is i days ago.
      final sessions = {
        for (final (index, item) in courses.indexed)
          item.id: [
            for (var day = 0; day <= index; day++)
              _session(
                id: 's${index + 1}-$day',
                startsAt: _now.subtract(Duration(days: index + 1 + day)),
              ),
          ],
      };
      final opened = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: PendingCenterPage(
            courses: courses,
            sessionsByCourse: sessions,
            datesByCourse: const {},
            now: () => _now,
            logger: _Logger(),
            onOpenAttendance: (selected, session) async =>
                opened.add('${selected.id}:${session.id}'),
            onOpenDate: (_, _) async {},
            onOpenCalendar: () async {},
            onOpenSyncIssue: () async {},
            onReviewSchedules: (_) async {},
            loadMaterialFailures: () async => const [
              PendingMaterialFailure(
                id: '2026-2/3701/1',
                name: 'a.pdf',
                code: 'unavailable',
                courseId: 'course-1',
              ),
            ],
            onOpenMaterials: (_, {required retry}) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1 + 2 + ... + 7 classes, five disciplines in the summary.
      expect(find.text('28 aulas pendentes'), findsOneWidget);
      expect(find.text('Ver todas (28)'), findsOneWidget);
      expect(
        find.byKey(const Key('pending-center-attendance-course-1-s1-0')),
        findsOneWidget,
      );
      expect(find.text('Disciplina 6'), findsNothing);
      expect(
        find.textContaining('5 aulas sem registro · última em'),
        findsOneWidget,
      );
      // Short actionable cards come before the attendance backlog.
      expect(
        tester.getTopLeft(find.text('Arquivos')).dy,
        lessThan(tester.getTopLeft(find.text('Frequência')).dy),
      );
      final upcoming = find.text('Próximos 7 dias');
      await tester.scrollUntilVisible(upcoming, 200);
      expect(upcoming, findsOneWidget);

      final group = find.byKey(
        const Key('pending-center-attendance-course-3-s3-0'),
      );
      await tester.scrollUntilVisible(group, -200);
      await tester.tap(group);
      await tester.pumpAndSettle();
      // The group opens the review of its most recent pending class.
      expect(opened, ['course-3:s3-0']);

      final toggle = find.byKey(const Key('pending-center-attendance-toggle'));
      await tester.scrollUntilVisible(toggle, 200);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      final older = find.byKey(
        const Key('pending-center-attendance-course-7-s7-6'),
      );
      await tester.scrollUntilVisible(older, 300);
      await tester.tap(older);
      await tester.pumpAndSettle();
      expect(opened.last, 'course-7:s7-6');

      await tester.scrollUntilVisible(find.text('Mostrar resumo'), 300);
      await tester.tap(find.text('Mostrar resumo'));
      await tester.pumpAndSettle();
      expect(find.text('Mostrar resumo'), findsNothing);
      expect(find.text('Disciplina 7'), findsNothing);
    },
  );

  testWidgets('a single pending class per discipline needs no expansion', (
    tester,
  ) async {
    final courses = [course(1), course(2)];
    await tester.pumpWidget(
      MaterialApp(
        home: PendingCenterPage(
          courses: courses,
          sessionsByCourse: {
            for (final item in courses)
              item.id: [
                _session(
                  id: 'only',
                  startsAt: _now.subtract(const Duration(days: 1)),
                ),
              ],
          },
          datesByCourse: const {},
          now: () => _now,
          logger: _Logger(),
          onOpenAttendance: (_, _) async {},
          onOpenDate: (_, _) async {},
          onOpenCalendar: () async {},
          onOpenSyncIssue: () async {},
          onReviewSchedules: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('2 aulas pendentes'), findsOneWidget);
    expect(
      find.byKey(const Key('pending-center-attendance-toggle')),
      findsNothing,
    );
    expect(find.textContaining('aulas sem registro'), findsNothing);
  });

  test('groups keep the order of the newest pending class', () {
    final first = course(1);
    final second = course(2);
    SessionRecord at(String id, int days) => _session(
      id: id,
      startsAt: _now.subtract(Duration(days: days)),
    );
    final groups = groupPendingAttendance([
      (course: second, session: at('b1', 1)),
      (course: first, session: at('a1', 2)),
      (course: second, session: at('b2', 3)),
    ]);
    expect(groups.map((group) => group.course.id), ['course-2', 'course-1']);
    expect(groups.first.items.map((item) => item.session.id), ['b1', 'b2']);
  });
}

void _ufmgMailTests() {
  Widget page(UfmgMailReader reader) => MaterialApp(
    home: PendingCenterPage(
      courses: const [],
      sessionsByCourse: const {},
      datesByCourse: const {},
      now: () => _now,
      logger: _Logger(),
      onOpenAttendance: (_, _) async {},
      onOpenDate: (_, _) async {},
      onOpenCalendar: () async {},
      onOpenSyncIssue: () async {},
      onReviewSchedules: (_) async {},
      ufmgMailReader: reader,
    ),
  );

  String subtitle(WidgetTester tester) {
    final tile = tester.widget<ListTile>(
      find.descendant(
        of: find.byKey(const Key('pending-center-ufmg-mail')),
        matching: find.byType(ListTile),
      ),
    );
    return (tile.subtitle! as Text).data!;
  }

  UfmgMailResult unread(int count) => UfmgMailLoaded(
    UfmgMailbox(
      messages: [
        for (var uid = 1; uid <= count; uid++)
          UfmgMailMessage(
            id: '$uid'.padLeft(32, '0'),
            sender: 'DRCA',
            subject: 'Aviso $uid',
            receivedAt: null,
            unread: true,
          ),
      ],
      unreadCount: count,
    ),
  );

  testWidgets('Avisos opens the UFMG inbox with the unread total', (
    tester,
  ) async {
    final pending = Completer<UfmgMailResult>();
    final reader = _MailReader([pending, unread(2), unread(0)]);
    await tester.pumpWidget(page(reader));
    await tester.pump();
    expect(subtitle(tester), 'Caixa de entrada da UFMG');

    pending.complete(unread(2));
    await tester.pumpAndSettle();
    expect(subtitle(tester), '2 e-mails não lidos');
    expect(find.text('Tudo em dia.'), findsNothing);

    await tester.tap(find.byKey(const Key('pending-center-ufmg-mail')));
    await tester.pumpAndSettle();
    expect(find.text('Aviso 2'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(subtitle(tester), 'Nenhum e-mail não lido');
    expect(find.text('Tudo em dia.'), findsOneWidget);
  });

  testWidgets('Avisos explains each UFMG inbox state', (tester) async {
    final cases = {
      unread(1): '1 e-mail não lido',
      const UfmgMailFailed(UfmgMailProblem.notConnected):
          'Conecte a conta UFMG',
      const UfmgMailFailed(UfmgMailProblem.unavailable): 'Indisponível agora',
    };
    for (final MapEntry(key: result, value: text) in cases.entries) {
      await tester.pumpWidget(page(_MailReader([result])));
      await tester.pumpAndSettle();
      expect(subtitle(tester), text);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a mail read finishing after closing Avisos is ignored', (
    tester,
  ) async {
    final pending = Completer<UfmgMailResult>();
    await tester.pumpWidget(page(_MailReader([pending])));
    await tester.pumpWidget(const SizedBox());
    pending.complete(unread(0));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

final class _MailReader implements UfmgMailReader {
  _MailReader(this._results);

  final List<Object> _results;

  @override
  Future<UfmgMailResult> readInbox() async {
    final next = _results.length > 1 ? _results.removeAt(0) : _results.first;
    return switch (next) {
      Completer<UfmgMailResult>(:final future) => future,
      final UfmgMailResult result => result,
      _ => throw StateError('unexpected'),
    };
  }

  @override
  Future<String?> readBody(String id) async => null;
}
