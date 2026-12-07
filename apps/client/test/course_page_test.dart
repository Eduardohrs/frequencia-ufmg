import 'fixtures/product_experience_fixture.dart' as experience;
import 'package:frequencia_ufmg/features/navigation/product_navigation.dart';
import 'helpers/calendar_controls.dart';
import 'helpers/study_plan_fixture.dart';
import 'package:frequencia_ufmg/features/schedule/general_calendar_page.dart';
import 'package:frequencia_ufmg/design/course_visuals.dart';
import 'automatic_checkpoint_scheduler_test.dart' show Harness;
import 'first_checkpoint_test.dart' as checkpoint_fixture;
import 'package:frequencia_ufmg/features/ufmg/academic_sync_host.dart';
import 'package:frequencia_ufmg/features/ufmg/ufmg_connection_page.dart';
import 'package:frequencia_ufmg/features/notifications/pending_center_page.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:frequencia_ufmg/data/study_plan.dart';
import 'package:frequencia_ufmg/data/material_batch_report.dart';
import 'package:frequencia_ufmg/data/material_preparation_failure_cache.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:frequencia_ufmg/data/first_checkpoint.dart';
import 'package:frequencia_ufmg/features/courses/course_hub_page.dart';
import 'dart:async';
import 'dart:convert';
import 'package:frequencia_ufmg/observability/firestore_app_logger.dart';
import 'package:frequencia_ufmg/observability/operational_log_store.dart';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/auth/auth_user.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/ufmg_credential_vault.dart';
import 'package:frequencia_ufmg/backend/academic_sync_progress.dart';
import 'fixtures/academic_sync_fixture.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/user_data_export.dart';
import 'package:frequencia_ufmg/features/settings/backup_file_io.dart';
import 'package:frequencia_ufmg/data/course_diario_snapshot.dart';
import 'package:frequencia_ufmg/data/course_grade_snapshot.dart';
import 'package:frequencia_ufmg/data/course_notice_snapshot.dart';
import 'package:frequencia_ufmg/features/activities/course_workspace_page.dart';
import 'package:frequencia_ufmg/data/attendance_permissions.dart';
import 'fixtures/attendance_permission_fixture.dart';
import 'package:frequencia_ufmg/data/academic_repositories.dart';
import 'package:frequencia_ufmg/data/document_store.dart';
import 'package:frequencia_ufmg/data/calendar_status.dart';
import 'package:frequencia_ufmg/data/course_draft_store.dart';
import 'package:frequencia_ufmg/data/python_overview_repository.dart';
import 'package:frequencia_ufmg/data/ufmg_sync_schedule.dart';
import 'package:frequencia_ufmg/domain/attendance.dart';
import 'package:frequencia_ufmg/features/courses/course_page.dart';
import 'package:frequencia_ufmg/features/attendance/attendance_page.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:frequencia_ufmg/data/class_offers_source.dart';
import 'package:frequencia_ufmg/data/class_offers_watch.dart';

import 'helpers/class_offers_fixture.dart';

void main() {
  tz_data.initializeTimeZones();
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(
            'br.ufmg.frequencia.frequencia_ufmg/attendance_permissions',
          ),
          (_) async => {
            ...readyPermissionSnapshot,
            'battery_unrestricted': true,
            'exact_alarms': true,
          },
        );
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          FirstCheckpointGateway.channel,
          (_) async => null,
        );
  });
  final user = AuthUser(
    id: 'user-1',
    email: 'eduardo@ufmg.br',
    displayName: 'Eduardo',
  );
  final now = DateTime.utc(2026, 9, 27, 12);

  testWidgets('home reloads when the local day changes while open (CW29)', (
    tester,
  ) async {
    var current = DateTime.utc(2026, 9, 27, 12); // 27/09 09:00 BRT
    final repo = _FakeCourseRepository(
      courses: [
        CourseRecord(
          id: 'course-1',
          code: 'DCC203',
          name: 'Programação Orientada a Objetos',
          workload: 60,
          term: '2026-2',
          createdAt: current,
          updatedAt: current,
        ),
      ],
    );
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repo,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => current,
          idGenerator: () => 'course-1',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('27 de setembro'), findsOneWidget);
    final callsBefore = repo.listCalls;

    // vira a meia-noite no horario local (28/09 00:30 BRT = 03:30Z)
    current = DateTime.utc(2026, 9, 28, 3, 30);
    await tester.pump(const Duration(minutes: 2));
    await tester.pumpAndSettle();

    expect(repo.listCalls, greaterThan(callsBefore));
    expect(find.textContaining('28 de setembro'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final fails in [false, true]) {
    testWidgets(
      'personal label telemetry survives serialization (failure=$fails)',
      (tester) async {
        final store = _HubLogStore();
        final logger = FirestoreAppLogger(
          store: store,
          currentUserId: () => user.id,
          platform: 'web',
        );
        final repo = _FakeCourseRepository(
          courses: [
            CourseRecord(
              id: 'course-1',
              code: 'DCC203',
              name: 'Programação Orientada a Objetos',
              workload: 60,
              term: '2026-2',
              createdAt: now,
              updatedAt: now,
            ),
          ],
        );
        await tester.pumpWidget(
          CourseVisualHost(child: _app(repo, user, now, logger: logger)),
        );
        await tester.pumpAndSettle();
        await _selectCourseAction(tester, 'course-1', 'Editar');
        await tester.ensureVisible(find.byKey(const Key('course-nickname')));
        await tester.enterText(
          find.byKey(const Key('course-nickname')),
          'POO pessoal',
        );
        if (fails) repo.saveError = StateError('write denied');
        await tester.tap(find.text('Salvar'));
        await tester.pumpAndSettle();
        final start = store.documents.singleWhere(
          (row) => row['event'] == 'course_identity_save_started',
        );
        final end = store.documents.singleWhere(
          (row) => fails
              ? row['operation'] == 'course_identity_save'
              : row['event'] == 'course_identity_save_succeeded',
        );
        final details =
            jsonDecode(end[fails ? 'errorDetails' : 'details']! as String)
                as Map<String, dynamic>;
        expect(end['correlationId'], start['correlationId']);
        expect(end['durationMs'], isA<int>());
        expect(details['stage'], 'repository_write');
        expect(details['course_id'], 'course-1');
        expect(details['course_name'], 'Programação Orientada a Objetos');
        expect(jsonEncode(details), isNot(contains('password')));
        expect(repo.courses.single.nickname, fails ? null : 'POO pessoal');
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
  testWidgets(
    'personal label edits from hub, rejects overflow, persists and reports failure',
    (tester) async {
      final stamp = now;
      final repo = _FakeCourseRepository(
        courses: [
          CourseRecord(
            id: 'course-1',
            code: 'DCC203',
            name: 'Programação Orientada a Objetos',
            workload: 60,
            term: '2026-2',
            createdAt: stamp,
            updatedAt: stamp,
          ),
        ],
      );
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(_app(repo, user, now, logger: logger));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('course-card-course-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('course-hub-edit-name')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('course-nickname')));
      await tester.enterText(
        find.byKey(const Key('course-nickname')),
        'x' * 49,
      );
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(find.text('Use no máximo 48 caracteres.'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('course-nickname')),
        'Minha POO',
      );
      repo.saveError = StateError('write denied');
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(
        find.text('Não foi possível salvar a disciplina.'),
        findsOneWidget,
      );
      expect(repo.courses.single.nickname, isNull);
      expect(logger.errorContexts, contains('course_identity_save'));
      repo.saveError = null;
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(repo.courses.single.nickname, 'Minha POO');
      expect(repo.courses.single.name, 'Programação Orientada a Objetos');
      expect(find.text('Minha POO'), findsOneWidget);
      final started = logger.eventFields['course_identity_save_started']!;
      final ended = logger.eventFields['course_identity_save_succeeded']!;
      expect(ended['operation_id'], started['operation_id']);
      expect(ended['course_id'], 'course-1');
      expect(ended['duration_ms'], isA<int>());
      await tester.tap(find.byKey(const Key('course-hub-back')));
      await tester.pumpAndSettle();
      expect(find.text('Minha POO'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(_app(repo, user, now));
      await tester.pumpAndSettle();
      expect(find.text('Minha POO'), findsOneWidget);
      await _selectCourseAction(tester, 'course-1', 'Editar');
      await tester.ensureVisible(find.byKey(const Key('course-nickname')));
      await tester.enterText(find.byKey(const Key('course-nickname')), '');
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(repo.courses.single.nickname, isNull);
      expect(find.text('Programação Orientada a Objetos'), findsOneWidget);
    },
  );

  testWidgets(
    'Home date opens the exact event, retains course name and returns',
    (tester) async {
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'Programação Orientada a Objetos',
        nickname: 'POO prática',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final repo = _FakeCourseRepository(courses: [course]);
      final session = SessionRecord(
        id: 'exam',
        startsAt: now.add(const Duration(days: 1)),
        endsAt: now.add(const Duration(days: 1, hours: 2)),
        lessonCount: QuantidadeAulas.two,
        callCount: NumeroChamadas.one,
        assessmentTitle: 'Entrega específica está marcado(a) para esta data',
        createdAt: now,
        updatedAt: now,
      );
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: repo,
            ufmgSessionGateway: _WorkspaceGateway(),
            overviewReadsEnabled: true,
            overviewRepository: _FakeOverviewRepository(
              AcademicOverviewSnapshot(
                courses: [course],
                sessionsByCourse: {
                  'course-1': [session],
                },
              ),
            ),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({
              'course-1': [session],
            }),
            user: user,
            logger: logger,
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Entrega específica'), findsOneWidget);
      await tester.tap(find.byKey(const Key('upcoming-course-1-exam')));
      await tester.pumpAndSettle();
      expect(find.text('Fechar'), findsOneWidget);
      expect(
        find.text('Entrega específica está marcado(a) para esta data'),
        findsOneWidget,
      );
      expect(find.text('POO prática'), findsWidgets);
      expect(logger.events, contains('calendar_entry_opened'));
      await tester.scrollUntilVisible(
        find.text('Fechar'),
        60,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(find.text('Fechar'));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('upcoming-course-1-exam')), findsOneWidget);
    },
  );

  for (final fromHub in [false, true]) {
    testWidgets(
      'agenda and activities preserve discipline, view and month (hub=$fromHub)',
      (tester) async {
        final course = CourseRecord(
          id: 'course-1',
          code: 'DCC203',
          name: 'Programação Orientada a Objetos',
          nickname: 'POO',
          workload: 60,
          term: '2026-2',
          createdAt: now,
          updatedAt: now,
        );
        final gateway = _WorkspaceGateway();
        final logger = _RecordingAppLogger();
        final sessions = _FakeSessionRepository({
          'course-1': [
            SessionRecord(
              id: 'delivery',
              startsAt: DateTime.utc(2026, 10, 19, 22),
              endsAt: DateTime.utc(2026, 10, 20),
              lessonCount: QuantidadeAulas.two,
              callCount: NumeroChamadas.one,
              assessmentTitle: 'Entrega da disciplina',
              createdAt: now,
              updatedAt: now,
            ),
          ],
        });
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              repository: _FakeCourseRepository(courses: [course]),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: sessions,
              user: user,
              logger: logger,
              onSignOut: () async {},
              now: () => now,
              ufmgSessionGateway: gateway,
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (fromHub) {
          await tester.tap(find.byKey(const Key('course-card-course-1')));
          await tester.pumpAndSettle();
          await tester.ensureVisible(
            find.byKey(const Key('course-hub-open-calendar')),
          );
          await tester.tap(find.byKey(const Key('course-hub-open-calendar')));
        } else {
          await tester.tap(find.byKey(const Key('nav-general-calendar')));
        }
        await tester.pumpAndSettle();
        if (!fromHub) {
          await openCalendarFilters(tester);
          await tester.tap(find.byKey(const Key('calendar-course-filter')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('POO').last);
          await tester.pumpAndSettle();
          await applyCalendarFilters(tester);
        }
        await openCalendarFilters(tester);
        await tester.tap(find.byKey(const ValueKey('calendar-range-week')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mês').last);
        await tester.pumpAndSettle();
        await applyCalendarFilters(tester);
        await tester.tap(find.byTooltip('Próximo período'));
        await tester.pumpAndSettle();
        expect(find.text('Outubro 2026'), findsOneWidget);
        if (fromHub) {
          await calendarDisplay(tester, 'Lista');
          await tester.pumpAndSettle();
          await tester.tap(
            find.textContaining('Avaliação: Entrega da disciplina'),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Ver atividades e plano'));
        } else {
          await tester.tap(find.byKey(const Key('calendar-open-activities')));
        }
        await tester.pumpAndSettle();
        expect(gateway.requested, 'course-1');
        expect(
          find.byKey(const Key('workspace-open-calendar')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('workspace-open-calendar')));
        await tester.pumpAndSettle();
        expect(logger.events, contains('calendar_activities_open_succeeded'));
        if (fromHub) {
          expect(find.byKey(const Key('month-calendar-grid')), findsNothing);
          await calendarDisplay(tester, 'Agenda');
          await tester.pumpAndSettle();
        }
        expect(find.text('Outubro 2026'), findsOneWidget);
        expect(find.text('POO'), findsWidgets);
      },
    );
  }

  testWidgets('settings keeps files in courses without asking UFMG status', (
    tester,
  ) async {
    final gateway = _UFMGGateway();
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
          ufmgSessionGateway: gateway,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Arquivos no aparelho'), findsNothing);
    expect(find.text('Arquivos no dispositivo'), findsNothing);
    expect(gateway.statusCalls, 0);
  });
  for (final injected in [false, true]) {
    testWidgets(
      'loading saved sessions automatically schedules without opening diagnostics (injected=$injected)',
      (tester) async {
        final h = Harness();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              FirstCheckpointGateway.channel,
              (call) => h.scheduler.perform(
                call.method,
                Map<String, Object?>.from(call.arguments as Map),
              ),
            );
        final snapshot = AcademicOverviewSnapshot(
          courses: [checkpoint_fixture.course()],
          sessionsByCourse: {
            'poo': [checkpoint_fixture.session('automatic')],
          },
        );
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              repository: _FakeCourseRepository(),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: _FakeSessionRepository(),
              user: user,
              logger: h.logger,
              onSignOut: () async {},
              overviewRepository: _FakeOverviewRepository(snapshot),
              overviewReadsEnabled: true,
              automaticCheckpointScheduler: injected ? h.scheduler : null,
              attendancePermissions: h.permissions,
              now: () => checkpoint_fixture.now,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(h.reports, hasLength(2));
        expect(find.text('Presença automática'), findsNothing);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(h.calls.where((c) => c.$1 == 'schedule'), hasLength(2));
        expect(h.logger.errors, isEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
  testWidgets(
    'hub late sessions and catalog retain terminal telemetry after disposal',
    (tester) async {
      final course = CourseRecord(
        id: 'poo',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final sessions = Completer<List<SessionRecord>>();
      final catalog = Completer<PythonMoodleContentDiscovery>();
      final store = _HubLogStore();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CourseHubPage(
            course: course,
            allCourses: [course],
            courseRepository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository()
              ..pending = sessions.future,
            ufmgSessionGateway: _UFMGGateway()..pendingCatalog = catalog.future,
            logger: FirestoreAppLogger(
              store: store,
              currentUserId: () => 'owner',
              platform: 'web',
            ),
            now: () => now,
          ),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      sessions.complete([]);
      catalog.complete(
        const PythonMoodleContentDiscovery(
          courses: [],
          candidateTotal: 0,
          metaturmaCandidateTotal: 0,
        ),
      );
      await tester.pumpAndSettle();
      for (final event in [
        'course_hub_read_succeeded',
        'course_hub_catalog_succeeded',
      ]) {
        expect(
          store.documents
              .where((row) => row['event'] == event)
              .any(
                (row) =>
                    (jsonDecode(row['details']! as String)
                        as Map)['applied_to_view'] ==
                    false,
              ),
          true,
        );
      }
    },
  );
  testWidgets(
    'hub upcoming row opens the correct calendar week with course filter',
    (tester) async {
      final course = CourseRecord(
        id: 'poo',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CourseHubPage(
            course: course,
            allCourses: [course],
            courseRepository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            logger: _RecordingAppLogger(),
            now: () => now,
            datesByCourse: {
              'poo': [
                PythonMoodleDate(
                  id: 'event',
                  courseId: 'poo',
                  courseCode: 'DCC203',
                  title: 'Entrega futura',
                  dueAt: DateTime.utc(2026, 10, 5, 12),
                  kind: 'assignment',
                ),
              ],
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Entrega futura'));
      await tester.tap(find.text('Entrega futura'));
      await tester.pumpAndSettle();
      expect(find.text('05/10/2026 – 11/10/2026'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Entrega futura'), findsOneWidget);
    },
  );
  testWidgets(
    'Home deadline opens that exact deadline in the course workspace (CW03)',
    (tester) async {
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'Programação Orientada a Objetos',
        nickname: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      PythonMoodleDate deadline(String id, String title, int days) =>
          PythonMoodleDate(
            id: id,
            courseId: 'course-1',
            courseCode: 'DCC203',
            title: title,
            dueAt: now.add(Duration(days: days)),
            kind: 'assignment',
          );
      final dates = [
        deadline('moodle-8', 'Lista RLC', 1),
        deadline('moodle-9', 'Lista 6', 2),
      ];
      final gateway = _WorkspaceGateway()..dates = dates;
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(courses: [course]),
            ufmgSessionGateway: gateway,
            overviewReadsEnabled: true,
            overviewRepository: _FakeOverviewRepository(
              AcademicOverviewSnapshot(
                courses: [course],
                sessionsByCourse: const {'course-1': []},
                datesByCourse: {'course-1': dates},
              ),
            ),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({'course-1': []}),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('upcoming-course-1-moodle-9')));
      await tester.pumpAndSettle();
      final sheet = find.byType(BottomSheet);
      expect(sheet, findsOneWidget);
      expect(
        find.descendant(of: sheet, matching: find.text('Lista 6')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('Lista RLC')),
        findsNothing,
      );
      expect(
        find.descendant(of: sheet, matching: find.text('POO')),
        findsOneWidget,
      );
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('upcoming-course-1-moodle-9')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Home lesson opens Aulas e reposições at that date with the course (CW13/CW14)',
    (tester) async {
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'Programação Orientada a Objetos',
        nickname: 'POO prática',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final session = SessionRecord(
        id: 'exam',
        startsAt: now.add(const Duration(days: 1)),
        endsAt: now.add(const Duration(days: 1, hours: 2)),
        lessonCount: QuantidadeAulas.two,
        callCount: NumeroChamadas.one,
        assessmentTitle: 'Prova 1',
        createdAt: now,
        updatedAt: now,
      );
      final overview = _FakeOverviewRepository(
        AcademicOverviewSnapshot(
          courses: [course],
          sessionsByCourse: {
            'course-1': [session],
          },
        ),
      );
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(courses: [course]),
            overviewReadsEnabled: true,
            overviewRepository: overview,
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({
              'course-1': [session],
            }),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('upcoming-course-1-exam')));
      await tester.pumpAndSettle();
      final lessons = find.byKey(const Key('calendar-entry-lessons'));
      await tester.scrollUntilVisible(
        lessons,
        60,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(lessons);
      await tester.pumpAndSettle();
      expect(find.text('Aulas e reposições'), findsOneWidget);
      expect(
        find.byKey(const Key('calendar-exceptions-course')),
        findsOneWidget,
      );
      expect(find.text('POO prática'), findsWidgets);
      final loads = overview.loadCalls;
      await tester.pageBack();
      await tester.pumpAndSettle();
      // Summaries are reloaded after returning from the lesson actions.
      expect(overview.loadCalls, greaterThan(loads));
    },
  );

  testWidgets(
    'hub calendar lesson actions act on this course and route other courses (CW13)',
    (tester) async {
      CourseRecord course(String id, String name) => CourseRecord(
        id: id,
        code: id.toUpperCase(),
        name: name,
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      SessionRecord lesson(String id, int hour) => SessionRecord(
        id: id,
        startsAt: DateTime.utc(2026, 9, 27, hour),
        endsAt: DateTime.utc(2026, 9, 27, hour, 100),
        lessonCount: QuantidadeAulas.two,
        callCount: NumeroChamadas.one,
        createdAt: now,
        updatedAt: now,
      );
      final poo = course('poo', 'POO');
      final calc = course('calc', 'Cálculo');
      final sessions = _FakeSessionRepository({
        'poo': [lesson('p1', 9)],
        'calc': [lesson('c1', 15)],
      });
      final opened = <String>[];
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CourseHubPage(
            course: poo,
            allCourses: [poo, calc],
            courseRepository: _FakeCourseRepository(courses: [poo, calc]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: sessions,
            logger: _RecordingAppLogger(),
            now: () => now,
            initialSessionsByCourse: {
              'calc': [lesson('c1', 15)],
            },
            onOpenCourse: (item) async => opened.add(item.id),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('course-hub-open-calendar')),
      );
      await tester.tap(find.byKey(const Key('course-hub-open-calendar')));
      await tester.pumpAndSettle();
      await calendarDisplay(tester, 'Lista');
      await tester.pumpAndSettle();

      Future<void> act(String entry, Key action) async {
        await tester.tap(find.text(entry));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(action),
          60,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(find.byKey(action));
        await tester.pumpAndSettle();
      }

      await act(
        '06:00 – 07:40 • Programada',
        const Key('calendar-entry-attendance'),
      );
      expect(find.byKey(const Key('attendance-session-p1')), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await act(
        '06:00 – 07:40 • Programada',
        const Key('calendar-entry-lessons'),
      );
      expect(find.text('Aulas e reposições'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Limpar filtros ativos'));
      await tester.pumpAndSettle();
      await act(
        '12:00 – 13:40 • Programada',
        const Key('calendar-entry-lessons'),
      );
      expect(opened, ['calc']);
      expect(find.text('Aulas e reposições'), findsNothing);
    },
  );

  testWidgets(
    'course hub opens the owned activity workspace through both gateway configurations',
    (tester) async {
      final course = CourseRecord(
        id: 'poo',
        code: 'ELE631',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      for (final explicit in [true, false]) {
        final gateway = _WorkspaceGateway();
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            key: UniqueKey(),
            home: CourseHubPage(
              course: course,
              allCourses: [course],
              courseRepository: _FakeCourseRepository(courses: [course]),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: _FakeSessionRepository({'poo': []}),
              logger: _RecordingAppLogger(),
              now: () => now,
              workspaceGateway: explicit ? gateway : null,
              ufmgSessionGateway: explicit ? null : gateway,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final action = find.byKey(const Key('course-hub-workspace'));
        await tester.ensureVisible(action);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(
          find.text('Nenhuma atividade disponível nesta disciplina.'),
          findsOneWidget,
        );
        expect(gateway.requested, 'poo');
        if (!explicit) {
          await tester.tap(find.text('Sincronizar Moodle'));
          await tester.pumpAndSettle();
          expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
          await tester.pageBack();
          await tester.pumpAndSettle();
        }
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('course-hub-workspace')), findsOneWidget);
      }
    },
  );
  testWidgets(
    'CW28: hub workspace reuses the calendar dates snapshot when offline',
    (tester) async {
      final course = CourseRecord(
        id: 'poo',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final gateway =
          _WorkspaceGateway(); // listCourseDates falha (noSuchMethod)
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          key: UniqueKey(),
          home: CourseHubPage(
            course: course,
            allCourses: [course],
            courseRepository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({'poo': []}),
            logger: _RecordingAppLogger(),
            now: () => now,
            workspaceGateway: gateway,
            datesByCourse: {
              'poo': [
                PythonMoodleDate(
                  id: 'moodle-1',
                  courseId: 'poo',
                  courseCode: 'DCC203',
                  title: 'Entrega futura',
                  dueAt: DateTime.utc(2026, 10, 5, 12),
                  kind: 'assignment',
                ),
              ],
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('course-hub-workspace')));
      await tester.tap(find.byKey(const Key('course-hub-workspace')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      expect(find.text('Entrega futura'), findsOneWidget);
      expect(find.text('Cópia local dos prazos (agenda).'), findsOneWidget);
    },
  );

  testWidgets(
    'CW28: hub workspace reads deadlines from the latest agenda snapshot',
    (tester) async {
      final course = CourseRecord(
        id: 'poo',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final updates = ValueNotifier<AcademicOverviewSnapshot?>(null);
      addTearDown(updates.dispose);
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          key: UniqueKey(),
          home: CourseHubPage(
            course: course,
            allCourses: [course],
            courseRepository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({'poo': []}),
            logger: _RecordingAppLogger(),
            now: () => now,
            workspaceGateway: _WorkspaceGateway(),
            overviewUpdates: updates,
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The agenda snapshot arrives after the hub opened (local-first load).
      updates.value = AcademicOverviewSnapshot(
        courses: [course],
        sessionsByCourse: const {'poo': []},
        datesByCourse: {
          'poo': [
            PythonMoodleDate(
              id: 'moodle-2',
              courseId: 'poo',
              courseCode: 'DCC203',
              title: 'Lista salva na agenda',
              dueAt: DateTime.utc(2026, 10, 6, 12),
              kind: 'assignment',
            ),
          ],
        },
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('course-hub-workspace')));
      await tester.tap(find.byKey(const Key('course-hub-workspace')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      expect(find.text('Lista salva na agenda'), findsOneWidget);
      expect(find.text('Cópia local dos prazos (agenda).'), findsOneWidget);
    },
  );

  test('overviewDatesCache reads the local-first agenda snapshot', () async {
    final snapshot = AcademicOverviewSnapshot(
      courses: const [],
      sessionsByCourse: const {},
      datesByCourse: {
        'poo': [
          PythonMoodleDate(
            id: 'moodle-1',
            courseId: 'poo',
            courseCode: 'DCC203',
            title: 'Entrega futura',
            dueAt: DateTime.utc(2026, 10, 5, 12),
            kind: 'assignment',
          ),
        ],
      },
    );
    final local = _LocalFirstOverviewRepository(
      cached: snapshot,
      refreshed: Future.value(snapshot),
    );
    final reader = overviewDatesCache(local, 'poo');
    expect(reader, isNotNull);
    expect(await reader!(), hasLength(1));
    expect(await overviewDatesCache(local, 'outra')!(), isNull);
    expect(overviewDatesCache(null, 'poo'), isNull);
    expect(
      overviewDatesCache(_FakeOverviewRepository(snapshot), 'poo'),
      isNull,
    );
  });

  testWidgets(
    'hub refreshes metadata and sessions on schedule return, retaining data on failure',
    (tester) async {
      CourseRecord makeCourse(String name) => CourseRecord(
        id: 'poo',
        code: 'DCC203',
        name: name,
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final repository = _FakeCourseRepository(courses: [makeCourse('POO')]);
      final meetings = _FakeMeetingRepository();
      final sessions = _FakeSessionRepository({'poo': []});
      final updates = ValueNotifier<AcademicOverviewSnapshot?>(
        AcademicOverviewSnapshot(
          courses: repository.courses,
          sessionsByCourse: const {'poo': []},
        ),
      );
      addTearDown(updates.dispose);
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CourseHubPage(
            course: repository.courses.single,
            allCourses: repository.courses,
            courseRepository: repository,
            meetingRepository: meetings,
            sessionRepository: sessions,
            overviewUpdates: updates,
            initialSessionsByCourse: const {'poo': []},
            logger: logger,
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('course-hub-open-schedule')),
      );
      await tester.tap(find.byKey(const Key('course-hub-open-schedule')));
      await tester.pumpAndSettle();
      repository.courses[0] = makeCourse('POO atualizada');
      sessions.sessions['poo'] = [
        SessionRecord(
          id: 'new',
          startsAt: now.add(const Duration(days: 1)),
          endsAt: now.add(const Duration(days: 1, hours: 2)),
          lessonCount: QuantidadeAulas.two,
          callCount: NumeroChamadas.one,
          assessmentTitle: 'Prova nova',
          createdAt: now,
          updatedAt: now,
        ),
      ];
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('POO atualizada'), findsOneWidget);
      expect(find.text('Prova nova'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('course-hub-open-calendar')),
      );
      await tester.tap(find.byKey(const Key('course-hub-open-calendar')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Próximo período'));
      await tester.pumpAndSettle();
      await calendarDisplay(tester, 'Lista');
      await tester.pumpAndSettle();
      expect(find.textContaining('Prova nova'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      sessions.listError = StateError('offline');
      meetings.listError = StateError('offline');
      repository.listError = StateError('offline');
      await tester.ensureVisible(
        find.byKey(const Key('course-hub-open-schedule')),
      );
      await tester.tap(find.byKey(const Key('course-hub-open-schedule')));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Prova nova'), findsOneWidget);
      expect(find.byKey(const Key('course-hub-retry')), findsOneWidget);
      sessions.listError = null;
      meetings.listError = null;
      repository.listError = null;
      await tester.ensureVisible(find.byKey(const Key('course-hub-retry')));
      await tester.tap(find.byKey(const Key('course-hub-retry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('course-hub-retry')), findsNothing);
      expect(
        logger.errorContexts,
        containsAll(['course_hub_sessions_failed', 'course_hub_course_failed']),
      );
    },
  );

  testWidgets('hub distinguishes catalog failure from empty and retries', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'poo',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final gateway = _UFMGGateway()
      ..catalogError = StateError('catalog unavailable');
    final logStore = _HubLogStore();
    final logger = FirestoreAppLogger(
      store: logStore,
      currentUserId: () => 'owner',
      platform: 'web',
    );
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CourseHubPage(
          course: course,
          allCourses: [course],
          courseRepository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          logger: logger,
          now: () => now,
          ufmgSessionGateway: gateway,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Não foi possível atualizar os materiais.'),
      findsOneWidget,
    );
    expect(
      find.text('Nenhum material sincronizado para esta disciplina.'),
      findsNothing,
    );
    final failed = logStore.documents.singleWhere(
      (d) => d['operation'] == 'course_hub_catalog_failed',
    );
    final details =
        jsonDecode(failed['errorDetails']! as String) as Map<String, dynamic>;
    expect(details['stage'], 'catalog');
    expect(details['course_id'], 'poo');
    expect(details['cause_type'], 'StateError');
    expect(failed['correlationId'], isNotEmpty);
    gateway.catalogError = null;
    await tester.ensureVisible(
      find.byKey(const Key('course-hub-retry-materials')),
    );
    await tester.tap(find.byKey(const Key('course-hub-retry-materials')));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível atualizar os materiais.'), findsNothing);
    expect(
      find.text('Nenhum material sincronizado para esta disciplina.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'open hub and calendar update after sync, preserving partial results and local time',
    (tester) async {
      final course = CourseRecord(
        id: 'poo',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final updates = ValueNotifier<AcademicOverviewSnapshot?>(null);
      addTearDown(updates.dispose);
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CourseHubPage(
            course: course,
            allCourses: [course],
            courseRepository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            initialSessionsByCourse: const {'poo': []},
            logger: logger,
            now: () => now,
            overviewUpdates: updates,
          ),
        ),
      );
      await tester.pumpAndSettle();
      updates.value = AcademicOverviewSnapshot(
        courses: [course],
        sessionsByCourse: {'poo': []},
        unavailableDateCourses: {'poo'},
        datesByCourse: {
          'poo': [
            PythonMoodleDate(
              id: 'moodle-1',
              courseId: 'poo',
              courseCode: 'DCC203',
              title: 'Entrega meia-noite',
              kind: 'assignment',
              dueAt: DateTime.utc(2026, 9, 28, 1),
            ),
          ],
        },
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Entrega meia-noite'));
      expect(find.text('Entrega meia-noite'), findsOneWidget);
      expect(find.textContaining('Datas não atualizadas'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('course-hub-open-calendar')),
      );
      await tester.tap(find.byKey(const Key('course-hub-open-calendar')));
      await tester.pumpAndSettle();
      await calendarDisplay(tester, 'Lista');
      await tester.pumpAndSettle();
      expect(find.text('POO • 27/09/2026'), findsOneWidget);
      expect(find.textContaining('22:00 • Prazo'), findsOneWidget);
      expect(find.textContaining('Algumas datas'), findsOneWidget);
      updates.value = AcademicOverviewSnapshot(
        courses: [course],
        sessionsByCourse: {'poo': []},
        datesByCourse: const {},
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Entrega meia-noite'), findsNothing);
      expect(find.textContaining('Algumas datas'), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      updates.value = AcademicOverviewSnapshot(
        courses: [course],
        sessionsByCourse: const {},
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Nenhuma avaliação'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final width in [390.0, 1200.0]) {
    testWidgets(
      'imported standalone deadlines reach home, course and calendar at $width',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 1000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final course = CourseRecord(
          id: 'online',
          code: 'DCC203',
          name: 'POO',
          workload: 60,
          term: '2026-2',
          modality: CourseModality.online,
          attendancePolicy: CourseAttendancePolicy.noCall,
          createdAt: now,
          updatedAt: now,
        );
        final logger = _RecordingAppLogger();
        final dates = [
          PythonMoodleDate(
            id: 'moodle-1',
            courseId: 'online',
            courseCode: 'DCC203',
            title: 'Entrega Parte 2',
            dueAt: now.add(const Duration(hours: 2)),
            kind: 'assignment',
          ),
        ];
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              repository: _FakeCourseRepository(),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: _FakeSessionRepository(),
              user: user,
              logger: logger,
              onSignOut: () async {},
              now: () => now,
              overviewReadsEnabled: true,
              overviewRepository: _FakeOverviewRepository(
                AcademicOverviewSnapshot(
                  courses: [course],
                  sessionsByCourse: const {},
                  datesByCourse: {'online': dates},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Entrega Parte 2'), findsOneWidget);
        if (width < 900) {
          expect(
            tester.getTopLeft(find.text('Próximas datas')).dy,
            lessThan(tester.getTopLeft(find.text('Minhas disciplinas')).dy),
          );
        }
        expect(logger.events, contains('agenda_presented'));
        await tester.ensureVisible(find.byKey(const Key('course-card-online')));
        await tester.tap(find.byKey(const Key('course-card-online')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Entrega Parte 2'));
        expect(find.text('Entrega Parte 2'), findsOneWidget);
        await tester.ensureVisible(
          find.byKey(const Key('course-hub-open-calendar')),
        );
        await tester.tap(find.byKey(const Key('course-hub-open-calendar')));
        await tester.pumpAndSettle();
        await calendarDisplay(tester, 'Lista');
        await tester.pumpAndSettle();
        expect(find.textContaining('Entrega Parte 2'), findsOneWidget);
        expect(find.textContaining('Prazo'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final injected in [true, false]) {
    testWidgets(
      'profile opens the permission screen without touching attendance (injected=$injected)',
      (tester) async {
        const channel = MethodChannel(
          'br.ufmg.frequencia.frequencia_ufmg/attendance_permissions',
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              channel,
              (_) async => readyPermissionSnapshot,
            );
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        final logger = _RecordingAppLogger();
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              repository: _FakeCourseRepository(),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: _FakeSessionRepository(),
              user: user,
              logger: logger,
              onSignOut: () async {},
              now: () => now,
              attendancePermissions: injected ? _PermissionGateway() : null,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('profile-menu')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('profile-permissions')), findsNothing);
        expect(find.text('Ajustes'), findsWidgets);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('Minhas disciplinas'), findsOneWidget);
      },
    );
  }

  testWidgets('restoring a backup from Ajustes reloads the course list', (
    tester,
  ) async {
    final repository = _FakeCourseRepository();
    final backup = UserDataExport(
      exportedAt: DateTime.utc(2026, 11, 20),
      courses: [
        ExportedCourse(
          course: CourseRecord(
            id: 'restored',
            code: 'DCC203',
            name: 'Programação Orientada a Objetos',
            workload: 60,
            term: '2026-2',
            createdAt: DateTime.utc(2026, 7, 1),
            updatedAt: DateTime.utc(2026, 7, 1),
          ),
          meetings: const [],
          sessions: const [],
        ),
      ],
    );
    await tester.pumpWidget(
      _NavigationApp(
        home: CoursePage(
          repository: repository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => DateTime.utc(2026, 12, 2, 12),
          backupFiles: _BackupFiles(backup.encode()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final listCalls = repository.listCalls;
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-restore')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('restore-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('Backup restaurado.'), findsOneWidget);
    expect(repository.courses.map((course) => course.id), ['restored']);
    expect(repository.listCalls, greaterThan(listCalls + 1));
  });

  for (var failure = 0; failure < 3; failure++) {
    testWidgets(
      'first checkpoint route and logout cleanup (failure=$failure)',
      (tester) async {
        SharedPreferencesAsyncPlatform.instance =
            InMemorySharedPreferencesAsync.empty();
        final calls = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(FirstCheckpointGateway.channel, (
              call,
            ) async {
              calls.add(call.method);
              if (call.method == 'deactivate' && failure > 0) {
                throw PlatformException(code: 'storage_failed');
              }
              return call.method == 'deactivate' ? null : [];
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(FirstCheckpointGateway.channel, null),
        );
        final logger = _RecordingAppLogger()..failRecording = failure == 2;
        var signedOut = false;
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              attendancePermissions: _PermissionGateway(),
              repository: _FakeCourseRepository(),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: _FakeSessionRepository(),
              user: user,
              logger: logger,
              onSignOut: () async {
                signedOut = true;
              },
              now: () => now,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('profile-menu')));
        await tester.pumpAndSettle();
        expect(find.text('Histórico de capturas'), findsNothing);
        await tester.scrollUntilVisible(
          find.text('Sair da conta'),
          300,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(find.text('Sair da conta'));
        await tester.pumpAndSettle();
        expect(calls, contains('deactivate'));
        expect(signedOut, isTrue);
        if (failure > 0) {
          expect(
            logger.errorContexts,
            contains('first_checkpoint_logout_cleanup'),
          );
        }
      },
    );
  }

  testWidgets(
    'notification opens pings after loading and resume without duplicate routes',
    (tester) async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final updates = StreamController<Map<String, Object?>>.broadcast();
      addTearDown(updates.close);
      final courses = _FakeCourseRepository()
        ..pending = Completer<List<CourseRecord>>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        FirstCheckpointGateway.channel,
        (_) async => [],
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          FirstCheckpointGateway.channel,
          null,
        ),
      );
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: courses,
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            attendancePermissions: _PermissionGateway(),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
            checkpointDeliveryUpdates: updates.stream,
          ),
        ),
      );
      updates.add({
        'action': 'open_checkpoints',
        'account_id': 'foreign',
        'open_revision': 1,
      });
      updates.add({
        'action': 'open_checkpoints',
        'account_id': user.id,
        'open_revision': 'bad',
      });
      updates.add({
        'action': 'open_checkpoints',
        'account_id': user.id,
        'open_revision': 1,
      });
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Ajustes'),
        ),
        findsNothing,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      courses.pending!.complete([]);
      courses.pending = null;
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Ajustes'),
        ),
        findsNothing,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Ajustes'),
        ),
        findsOneWidget,
      );
      updates.add({
        'action': 'open_checkpoints',
        'account_id': user.id,
        'open_revision': 2,
      });
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Ajustes'),
        ),
        findsOneWidget,
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Ajustes'),
        ),
        findsNothing,
      );
      updates.add({
        'action': 'open_checkpoints',
        'account_id': user.id,
        'open_revision': 2,
      });
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Ajustes'),
        ),
        findsNothing,
      );
      updates.add({
        'action': 'open_checkpoints',
        'account_id': user.id,
        'open_revision': 3,
      });
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('notification navigation failure records its exact stage', (
    tester,
  ) async {
    final updates = StreamController<Map<String, Object?>>.broadcast();
    addTearDown(updates.close);
    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, _) => Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (_) => CoursePage(
                repository: _FakeCourseRepository(),
                meetingRepository: _FakeMeetingRepository(),
                sessionRepository: _FakeSessionRepository(),
                attendancePermissions: _PermissionGateway(),
                user: user,
                logger: logger,
                onSignOut: () async {},
                now: () => now,
                checkpointDeliveryUpdates: updates.stream,
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    updates.add({
      'action': 'open_checkpoints',
      'account_id': user.id,
      'open_revision': 1,
    });
    await tester.pumpAndSettle();
    expect(
      logger.errorContexts,
      contains('checkpoint_notification_navigation'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'checkpoint confirmations refresh once and defer while backgrounded',
    (tester) async {
      final updates = StreamController<Map<String, Object?>>.broadcast();
      addTearDown(updates.close);
      final courses = _FakeCourseRepository();
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: courses,
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            user: user,
            logger: logger,
            onSignOut: () async {},
            now: () => now,
            checkpointDeliveryUpdates: updates.stream,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final original = courses.listCalls;
      updates.add({'account_id': 'other', 'revision': 1});
      updates.add({'account_id': user.id, 'revision': 0});
      updates.add({'account_id': user.id, 'revision': 'bad'});
      await tester.pumpAndSettle();
      expect(courses.listCalls, original);
      updates.add({'account_id': user.id, 'revision': 1});
      await tester.pumpAndSettle();
      expect(courses.listCalls, original + 1);
      updates.add({'account_id': user.id, 'revision': 1});
      await tester.pumpAndSettle();
      expect(courses.listCalls, original + 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      updates.add({'account_id': user.id, 'revision': 2});
      await tester.pumpAndSettle();
      expect(courses.listCalls, original + 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(courses.listCalls, original + 2);
      updates.addError(StateError('native stream failed'));
      await tester.pumpAndSettle();
      expect(logger.errorContexts, contains('checkpoint_delivery_updates'));
      expect(logger.events, contains('checkpoint_delivery_ui_refresh'));
      logger.failDeliveryLog = true;
      updates.add({'account_id': user.id, 'revision': 3});
      await tester.pumpAndSettle();
      expect(courses.listCalls, original + 3);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test('derives the academic term from the calendar half-year', () {
    expect(academicTermFor(DateTime(2026, 1, 1)), '2026-1');
    expect(academicTermFor(DateTime(2026, 6, 30)), '2026-1');
    expect(academicTermFor(DateTime(2026, 7, 1)), '2026-2');
    expect(academicTermFor(DateTime(2026, 12, 31)), '2026-2');
  });

  testWidgets("recovering yesterday's result does not postpone a due refresh", (
    tester,
  ) async {
    final gateway = _RecoveredUFMGGateway();
    // The saved job is recovered GET-only (restoreAcademicSync) …
    gateway.progress.restoreResponse.complete(syncResult(partial: true));
    // … and the due automatic refresh is the only POST create (syncWithProgress).
    gateway.progress.response.complete(syncResult(partial: true));
    final schedule = _FakeUFMGSyncSchedule(due: true);
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: gateway,
          academicSyncSchedule: schedule,
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(gateway.progress.restoreCalls, 1);
    expect(gateway.progress.calls, 1); // exactly one POST create in total
    expect(schedule.deadlines.length, 2);
    await tester.pumpWidget(const SizedBox());
    await gateway.progress.updates.close();
  });

  for (final scenario in [
    'success',
    'not_due',
    'expired',
    'not_connected',
    'job_failure',
    'schedule_failure',
    'schedule_read_failure',
  ]) {
    testWidgets('automatic academic synchronization: $scenario', (
      tester,
    ) async {
      final gateway = _ProgressUFMGGateway(
        connected: !['expired', 'not_connected'].contains(scenario),
        reauthenticationRequired: scenario == 'expired',
      );
      final schedule = _FakeUFMGSyncSchedule(
        due: scenario != 'not_due',
        failRecording: scenario == 'schedule_failure',
        failReading: scenario == 'schedule_read_failure',
      );
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            user: user,
            logger: logger,
            onSignOut: () async {},
            ufmgSessionGateway: gateway,
            academicSyncSchedule: schedule,
            now: () => now,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final shouldStart = [
        'success',
        'job_failure',
        'schedule_failure',
      ].contains(scenario);
      expect(gateway.progress.calls, shouldStart ? 1 : 0);
      if (shouldStart) {
        expect(find.text('Minhas disciplinas'), findsOneWidget);
        if (scenario == 'job_failure') {
          gateway.progress.response.completeError(
            StateError('worker unavailable'),
          );
        } else {
          gateway.progress.response.complete(syncResult(partial: true));
        }
      }
      await tester.pumpAndSettle();
      if (scenario == 'not_due') {
        expect(logger.events, contains('academic_auto_sync_skipped'));
      }
      if (scenario == 'expired') {
        expect(find.textContaining('Reconecte à UFMG'), findsOneWidget);
      }
      if (scenario == 'job_failure') {
        expect(logger.errorContexts, contains('academic_auto_sync'));
        expect(
          schedule.deadlines.last,
          now.toUtc().add(const Duration(minutes: 15)),
        );
      }
      if (scenario == 'success') {
        expect(
          schedule.deadlines.last,
          now.toUtc().add(const Duration(hours: 6)),
        );
      }
      if (scenario == 'schedule_failure') {
        expect(logger.errorContexts, contains('academic_auto_schedule_write'));
      }
      await tester.pumpWidget(const SizedBox());
      await gateway.progress.updates.close();
    });
  }

  for (final width in [390.0, 1200.0]) {
    for (final navigation in [false, true]) {
      testWidgets(
        'sync indicator leaves floating actions reachable width=$width navigation=$navigation',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = Size(width, 844);
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final gateway = _ProgressUFMGGateway();
          await tester.pumpWidget(
            _NavigationApp(
              builder: (context, child) => AcademicSyncHost(child: child!),
              home: CoursePage(
                repository: _FakeCourseRepository(),
                meetingRepository: _FakeMeetingRepository(),
                sessionRepository: _FakeSessionRepository(),
                user: user,
                logger: _RecordingAppLogger(),
                onSignOut: () async {},
                ufmgSessionGateway: gateway,
                academicSyncSchedule: _FakeUFMGSyncSchedule(due: true),
                now: () => now,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 100));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const Key('academic-sync-indicator')),
            findsOneWidget,
          );
          var taps = 0;
          unawaited(
            Navigator.of(tester.element(find.byType(CoursePage))).push<void>(
              MaterialPageRoute(
                builder: (_) => Scaffold(
                  appBar: AppBar(title: const Text('Prazos')),
                  bottomNavigationBar: navigation
                      ? NavigationBar(
                          destinations: const [
                            NavigationDestination(
                              icon: Icon(Icons.home),
                              label: 'Início',
                            ),
                            NavigationDestination(
                              icon: Icon(Icons.calendar_month),
                              label: 'Calendário',
                            ),
                          ],
                        )
                      : null,
                  floatingActionButton: FloatingActionButton.extended(
                    key: const Key('test-deadline-action'),
                    onPressed: () => taps++,
                    label: const Text('Adicionar prazo'),
                  ),
                  body: ListView(
                    children: [
                      const SizedBox(height: 400),
                      TextButton(
                        key: const Key('test-inline-action'),
                        onPressed: () => taps++,
                        child: const Text('Editar registro'),
                      ),
                      const SizedBox(height: 900),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          for (final completed in [false, true]) {
            if (completed) {
              gateway.progress.response.complete(syncResult(partial: true));
              await tester.pumpAndSettle();
            }
            final indicator = tester.getRect(
              find.byKey(const Key('academic-sync-indicator')),
            );
            final action = tester.getRect(
              find.byKey(const Key('test-deadline-action')),
            );
            expect(indicator.overlaps(action), isFalse);
            expect(
              indicator.overlaps(tester.getRect(find.byType(ListView))),
              isFalse,
            );
            await tester.tap(find.byKey(const Key('test-deadline-action')));
            await tester.pump();
            expect(taps, completed ? 3 : 1);
            final inline = find.byKey(const Key('test-inline-action'));
            await tester.ensureVisible(inline);
            await tester.pumpAndSettle();
            expect(indicator.overlaps(tester.getRect(inline)), isFalse);
            await tester.tap(inline);
            await tester.pump();
            expect(taps, completed ? 4 : 2);
          }
          await tester.tap(
            find.byTooltip('Dispensar este aviso de sincronização'),
          );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const Key('academic-sync-indicator')),
            findsNothing,
          );
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
          await gateway.progress.updates.close();
        },
      );
    }
  }

  testWidgets(
    'sync survives leaving the connection page and remains visible above the calendar',
    (tester) async {
      final gateway = _ProgressUFMGGateway();
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            user: user,
            logger: logger,
            onSignOut: () async {},
            ufmgSessionGateway: gateway,
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('profile-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-academic-account')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-force-refresh')));
      await tester.tap(find.byKey(const Key('ufmg-force-refresh')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('ufmg-sync-all')));
      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pump();
      expect(gateway.progress.lastForce, isTrue);
      await tester.pump(const Duration(milliseconds: 100));
      expect(gateway.progress.calls, 1);
      expect(find.byKey(const Key('academic-sync-indicator')), findsOneWidget);
      Navigator.of(tester.element(find.text('Conta acadêmica UFMG'))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-general-calendar')));
      await tester.pumpAndSettle();
      gateway.progress.updates.add(
        AcademicSyncProgress(
          operationId: gateway.progress.operationId!,
          completed: 1,
          status: 'running',
        ),
      );
      await tester.pump();
      expect(find.text('Datas e materiais'), findsOneWidget);
      expect(find.text('Calendário'), findsWidgets);
      gateway.progress.response.complete(syncResult(partial: true));
      await tester.pumpAndSettle();
      expect(gateway.progress.calls, 1);
      await tester.tap(find.byKey(const Key('academic-sync-indicator')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Ver resultado'));
      await tester.pumpAndSettle();
      // P0-2: "Ver resultado" abre a página de conexão já apresentando o
      // resultado real da sincronização, sem exigir login/segundo toque.
      expect(find.text('Pendências da sincronização'), findsOneWidget);
      await tester.tap(find.text('Entendi'));
      await tester.pumpAndSettle();
      expect(find.text('Revisar última sincronização'), findsOneWidget);
      await tester.ensureVisible(find.text('Revisar última sincronização'));
      await tester.tap(find.text('Revisar última sincronização'));
      await tester.pumpAndSettle();
      expect(gateway.progress.calls, 1);
      await tester.tap(find.text('Entendi'));
      await tester.pumpAndSettle();
      gateway.failDates = true;
      await tester.ensureVisible(find.text('Revisar última sincronização'));
      await tester.tap(find.text('Revisar última sincronização'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('não foi possível carregar a revisão'),
        findsNothing,
      );
      expect(gateway.progress.calls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      await gateway.progress.updates.close();
    },
  );

  testWidgets(
    'online courses have no attendance pendency or timetable action in the hub',
    (tester) async {
      final course = CourseRecord(
        id: 'online',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        modality: CourseModality.online,
        attendancePolicy: CourseAttendancePolicy.noCall,
        createdAt: now,
        updatedAt: now,
      );
      final repository = _FakeCourseRepository(courses: [course]);
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: repository,
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({
              'online': [
                _session('pending', now.subtract(const Duration(days: 3))),
              ],
            }),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('past-attendance-pending-alert')),
        findsNothing,
      );
      await tester.ensureVisible(find.byKey(const Key('course-card-online')));
      await tester.tap(find.byKey(const Key('course-card-online')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Frequência: não se aplica'), findsOneWidget);
      expect(find.byKey(const Key('course-hub-open-attendance')), findsNothing);
      expect(find.byKey(const Key('course-hub-schedule')), findsNothing);
      expect(find.byKey(const Key('course-hub-agenda')), findsOneWidget);
    },
  );

  testWidgets('shows loading, empty state, and reloads after an error', (
    tester,
  ) async {
    final repository = _FakeCourseRepository()
      ..listError = StateError('offline');

    await tester.pumpWidget(_app(repository, user, now));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pumpAndSettle();

    expect(
      find.text('Não foi possível carregar suas disciplinas.'),
      findsOneWidget,
    );
    repository.listError = null;
    await tester.tap(find.text('Tentar novamente'));
    await tester.pumpAndSettle();

    expect(find.text('Nenhuma disciplina cadastrada'), findsOneWidget);
    expect(find.text('Adicionar disciplina'), findsNWidgets(2));
  });

  testWidgets('creates, edits, and deletes a course', (tester) async {
    final repository = _FakeCourseRepository();

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('course-code')), 'DCC203');
    await tester.enterText(
      find.byKey(const Key('course-name')),
      'Programação Orientada a Objetos',
    );
    expect(find.byKey(const Key('course-workload')), findsNothing);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses.single.id, 'course-1');
    expect(repository.courses.single.term, '2026-2');
    expect(repository.courses.single.startsOn, DateTime.utc(2026, 7));
    expect(repository.courses.single.endsOn, DateTime.utc(2026, 12, 31));
    expect(repository.courses.single.createdAt, now);
    expect(find.text('DCC203'), findsOneWidget);
    expect(find.text('Programação Orientada a Objetos'), findsOneWidget);
    expect(find.text('2026-2'), findsOneWidget);
    expect(find.byKey(const Key('course-mark-course-1')), findsOneWidget);

    await _selectCourseAction(tester, 'course-1', 'Editar');
    await tester.enterText(find.byKey(const Key('course-name')), 'POO');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses.single.name, 'POO');
    expect(repository.courses.single.createdAt, now);
    expect(repository.courses.single.updatedAt, now);
    expect(find.text('POO'), findsOneWidget);

    await _selectCourseAction(tester, 'course-1', 'Excluir');
    expect(find.text('Excluir disciplina?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancelar'));
    await tester.pumpAndSettle();
    expect(repository.courses, hasLength(1));

    await _selectCourseAction(tester, 'course-1', 'Excluir');
    await tester.tap(find.widgetWithText(FilledButton, 'Excluir'));
    await tester.pumpAndSettle();

    expect(repository.courses, isEmpty);
    expect(find.text('Nenhuma disciplina cadastrada'), findsOneWidget);
  });

  testWidgets('creates a distinct course when another course already exists', (
    tester,
  ) async {
    final existing = CourseRecord(
      id: 'existing-course',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [existing]);
    final logger = _RecordingAppLogger();

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: logger,
          onSignOut: () async {},
          now: () => now,
          idGenerator: () => 'new-course',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _fillNewCourse(tester, code: 'DCC204', name: 'Algoritmos');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses, hasLength(2));
    expect(repository.courses.map((course) => course.id), {
      'existing-course',
      'new-course',
    });
    expect(
      logger.events,
      containsAllInOrder([
        'course_create_editor_opened',
        'course_create_started',
        'course_create_succeeded',
      ]),
    );
  });

  testWidgets('rejects duplicate course codes ignoring letter case', (
    tester,
  ) async {
    final existing = CourseRecord(
      id: 'existing-course',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [existing]);
    final logger = _RecordingAppLogger();

    await tester.pumpWidget(_app(repository, user, now, logger: logger));
    await tester.pumpAndSettle();
    await _fillNewCourse(tester, code: 'dcc203', name: 'Outra disciplina');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses, [existing]);
    expect(
      find.text('Já existe uma disciplina com o código DCC203.'),
      findsOneWidget,
    );
    expect(logger.events, contains('course_create_duplicate_code'));
  });

  testWidgets('hides the automatic term on creation and allows editing it', (
    tester,
  ) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [course]);

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-term')), findsNothing);
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();

    await _selectCourseAction(tester, 'course-1', 'Editar');
    expect(find.byKey(const Key('course-term')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('course-term')), '2027-1');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses.single.term, '2027-1');
  });

  testWidgets('rejects editing a course outside current or next term', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [course]);

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await _selectCourseAction(tester, 'course-1', 'Editar');
    await tester.enterText(find.byKey(const Key('course-term')), '2026-1');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(
      find.text('Escolha o período atual (2026-2) ou o próximo (2027-1).'),
      findsOneWidget,
    );
    expect(repository.courses.single.term, '2026-2');
  });

  testWidgets('preserves a custom date range while editing metadata', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      startsOn: DateTime.utc(2026, 8, 3),
      endsOn: DateTime.utc(2026, 11, 30),
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [course]);

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await _selectCourseAction(tester, 'course-1', 'Editar');
    await tester.enterText(find.byKey(const Key('course-name')), 'POO editada');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses.single.startsOn, DateTime.utc(2026, 8, 3));
    expect(repository.courses.single.endsOn, DateTime.utc(2026, 11, 30));
  });

  testWidgets('moves untouched default dates when the term changes', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      startsOn: DateTime.utc(2026, 7),
      endsOn: DateTime.utc(2026, 12, 31),
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [course]);

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await _selectCourseAction(tester, 'course-1', 'Editar');
    await tester.enterText(find.byKey(const Key('course-term')), '2027-1');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses.single.startsOn, DateTime.utc(2027));
    expect(repository.courses.single.endsOn, DateTime.utc(2027, 6, 30));
  });

  testWidgets(
    'expiration diagnostics persist course and term on success and failure',
    (tester) async {
      for (final fails in [false, true]) {
        final expired = CourseRecord(
          id: 'expired',
          code: 'DCC100',
          name: 'Antiga',
          workload: 60,
          term: '2026-1',
          createdAt: DateTime.utc(2026),
          updatedAt: now,
        );
        final repository = _FakeCourseRepository(courses: [expired]);
        if (fails) repository.deleteError = StateError('store unavailable');
        final store = _HubLogStore();
        final logger = FirestoreAppLogger(
          store: store,
          currentUserId: () => 'owner',
          platform: 'web',
        );
        await tester.pumpWidget(_app(repository, user, now, logger: logger));
        await tester.pumpAndSettle();
        final row = store.documents.singleWhere(
          (d) => fails
              ? d['operation'] == 'course_expiration_delete'
              : d['event'] == 'course_expiration_delete_succeeded',
        );
        final details =
            jsonDecode(row[fails ? 'errorDetails' : 'details']! as String)
                as Map<String, dynamic>;
        expect(details['course_id'], 'expired');
        expect(details['term'], '2026-1');
        expect(details['stage'], 'expiration_delete');
        expect(row['durationMs'], isA<int>());
        expect(row['correlationId'], isNotEmpty);
        expect(repository.courses, fails ? hasLength(1) : isEmpty);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets('deletes expired previous courses on the first load', (
    tester,
  ) async {
    final expired = CourseRecord(
      id: 'old-course',
      code: 'DCC100',
      name: 'Antiga',
      workload: 60,
      term: '2026-1',
      startsOn: DateTime.utc(2026),
      endsOn: DateTime.utc(2026, 6, 30),
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    final current = CourseRecord(
      id: 'current-course',
      code: 'DCC203',
      name: 'Atual',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [expired, current]);

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();

    expect(repository.deletedIds, ['old-course']);
    expect(find.text('DCC100'), findsNothing);
    expect(find.text('DCC203'), findsOneWidget);
  });

  testWidgets('keeps an expired course visible when automatic cleanup fails', (
    tester,
  ) async {
    final expired = CourseRecord(
      id: 'old-course',
      code: 'DCC100',
      name: 'Antiga',
      workload: 60,
      term: '2026-1',
      startsOn: DateTime.utc(2026),
      endsOn: DateTime.utc(2026, 6, 30),
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    final repository = _FakeCourseRepository(courses: [expired])
      ..deleteError = StateError('offline');

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();

    expect(find.text('DCC100'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('opens a course hub with academic sections and focused routes', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [course]);
    final meetingRepository = _FakeMeetingRepository(
      meetings: {
        'course-1': [
          MeetingRecord(
            id: 'meeting-1',
            weekday: DateTime.monday,
            startMinutes: 19 * 60,
            endMinutes: 20 * 60 + 40,
            lessonCount: QuantidadeAulas.two,
            callCount: NumeroChamadas.one,
            createdAt: now,
            updatedAt: now,
          ),
          MeetingRecord(
            id: 'meeting-2',
            weekday: DateTime.monday,
            startMinutes: 21 * 60,
            endMinutes: 22 * 60 + 40,
            lessonCount: QuantidadeAulas.two,
            callCount: NumeroChamadas.one,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      },
    );
    final sessions = _FakeSessionRepository({
      'course-1': [
        SessionRecord(
          id: 'session-1',
          startsAt: DateTime.utc(2026, 10, 19, 22),
          endsAt: DateTime.utc(2026, 10, 19, 23, 40),
          lessonCount: QuantidadeAulas.two,
          callCount: NumeroChamadas.one,
          absences: 0,
          assessmentTitle: 'Trabalho prático',
          createdAt: now,
          updatedAt: now,
        ),
      ],
    });
    final ufmgGateway = _UFMGGateway(
      materialCatalog: PythonMoodleContentDiscovery(
        courses: [
          PythonMoodleCourseContent(
            courseId: 'catalog-course',
            courseCode: 'DCC203',
            term: '2026-2',
            moodleCourseId: '3701',
            status: PythonMoodleContentStatus.found,
            candidates: [
              PythonMoodleContentCandidate(
                sourceId: '101',
                moodleCourseId: '3701',
                kind: 'page',
                title: 'Plano de ensino',
                url: Uri.parse(
                  'https://virtual.ufmg.br/20262/mod/page/view.php?id=101',
                ),
                relevance: 'teaching_plan',
                origin: PythonMoodleContentOrigin.canonical,
              ),
            ],
          ),
        ],
        candidateTotal: 1,
        metaturmaCandidateTotal: 0,
      ),
    );

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repository,
          meetingRepository: meetingRepository,
          sessionRepository: sessions,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
          ufmgSessionGateway: ufmgGateway,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('course-card-course-1')));
    await tester.pumpAndSettle();

    expect(find.text('DCC203'), findsOneWidget);
    expect(find.text('POO'), findsOneWidget);
    expect(find.byKey(const Key('course-hub-identity')), findsOneWidget);
    expect(find.byKey(const Key('course-hub-course-mark')), findsOneWidget);
    expect(
      find.byKey(const Key('course-hub-frequency-summary')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('course-hub-section-grid')), findsOneWidget);
    expect(find.byKey(const Key('course-hub-frequency')), findsOneWidget);
    expect(find.byKey(const Key('course-hub-agenda')), findsOneWidget);
    expect(find.byKey(const Key('course-hub-open-schedule')), findsOneWidget);
    expect(find.byKey(const Key('course-hub-materials')), findsOneWidget);
    expect(sessions.listedCourseIds, contains('course-1'));
    expect(find.textContaining('Trabalho prático'), findsOneWidget);
    expect(find.textContaining('Segunda'), findsNothing);
    expect(find.text('1 material disponível'), findsOneWidget);
    expect(meetingRepository.listedCourseIds, isEmpty);

    await tester.ensureVisible(
      find.byKey(const Key('course-hub-open-calendar')),
    );
    await tester.tap(find.byKey(const Key('course-hub-open-calendar')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppBar, 'Calendário'), findsOneWidget);
    expect(find.text('POO'), findsWidgets);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.ensureVisible(
      find.byKey(const Key('course-hub-open-attendance')),
    );
    await tester.tap(find.byKey(const Key('course-hub-open-attendance')));
    await tester.pumpAndSettle();
    expect(find.text('Frequência • POO'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.ensureVisible(
      find.byKey(const Key('course-hub-open-schedule')),
    );
    await tester.tap(find.byKey(const Key('course-hub-open-schedule')));
    await tester.pumpAndSettle();
    expect(find.text('Grade • POO'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('DCC203'), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('course-hub-open-materials')),
    );
    await tester.tap(find.byKey(const Key('course-hub-open-materials')));
    await tester.pumpAndSettle();
    expect(find.text('Materiais • POO'), findsOneWidget);
    await tester.tap(find.byKey(const Key('moodle-content-catalog-course')));
    await tester.pumpAndSettle();
    expect(find.text('Plano de ensino'), findsOneWidget);
    ufmgGateway.catalogError = StateError('transient catalog read');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('1 material disponível'), findsOneWidget);
    expect(
      find.text('Não foi possível atualizar os materiais.'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('course-hub-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-card-course-1')), findsOneWidget);
  });

  testWidgets('uses compact navigation for calendar and absence snapshot', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byKey(const Key('nav-home')), findsOneWidget);
    await tester.tap(find.byKey(const Key('nav-absence-dashboard')));
    await tester.pumpAndSettle();
    expect(find.text('Faltas restantes'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('nav-general-calendar')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppBar, 'Calendário'), findsOneWidget);
  });

  testWidgets('shows the compact pending action and segmented absence bar', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 900));
    final course = CourseRecord(
      id: 'course-compact',
      code: 'ELE028',
      name: 'Laboratório de Circuitos',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final recorded = SessionRecord(
      id: 'recorded',
      startsAt: DateTime.utc(2026, 9, 20, 22),
      endsAt: DateTime.utc(2026, 9, 20, 23, 40),
      lessonCount: QuantidadeAulas.two,
      callCount: NumeroChamadas.one,
      absences: 2,
      createdAt: now,
      updatedAt: now,
    );
    final pending = _session('pending', DateTime.utc(2026, 9, 26, 22));

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository({
            course.id: [recorded, pending],
          }),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('course-card-course-compact')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('course-hub-pending-action')), findsOneWidget);
    expect(find.byKey(const Key('course-hub-frequency-track')), findsOneWidget);
    expect(
      find.byKey(const Key('course-hub-frequency-limit-marker')),
      findsOneWidget,
    );
    expect(find.text('Resolver agora'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.binding.setSurfaceSize(const Size(900, 900));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-pending-action')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('does not offer to resolve non-attendance sessions', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-inactive',
      code: 'ELE028',
      name: 'Laboratório de Circuitos',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final sessions = _FakeSessionRepository({
      course.id: [
        _session(
          'cancelled',
          DateTime.utc(2026, 9, 24, 12),
          status: SessionCalendarStatus.cancelled,
        ),
        _session(
          'holiday',
          DateTime.utc(2026, 9, 25, 12),
          status: SessionCalendarStatus.holiday,
        ),
        _session(
          'no-call',
          DateTime.utc(2026, 9, 26, 12),
          status: SessionCalendarStatus.noCall,
        ),
      ],
    });

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: sessions,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('past-attendance-pending-alert')),
      findsNothing,
    );
    await tester.tap(find.byKey(const Key('course-card-course-inactive')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-pending-action')), findsNothing);
    expect(find.text('Resolver agora'), findsNothing);
    expect(find.byKey(const Key('course-hub-open-attendance')), findsOneWidget);
  });

  testWidgets('keeps independent hub sections useful after partial failures', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final meetings = _FakeMeetingRepository()
      ..listError = StateError('meeting offline');
    final sessions = _FakeSessionRepository()
      ..listError = StateError('session offline');
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: meetings,
          sessionRepository: sessions,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('course-card-course-1')));
    await tester.pumpAndSettle();

    expect(
      find.text('Não foi possível carregar a frequência agora.'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('course-hub-open-schedule')), findsOneWidget);
    expect(
      find.text('Nenhum material sincronizado para esta disciplina.'),
      findsOneWidget,
    );
    final materialsButton = tester.widget<TextButton>(
      find.byKey(const Key('course-hub-open-materials')),
    );
    expect(materialsButton.onPressed, isNull);
  });

  testWidgets('loads and reuses one Python overview snapshot', (tester) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final sessionRepository = _FakeSessionRepository();
    final courseRepository = _FakeCourseRepository();
    final overview = _FakeOverviewRepository(
      AcademicOverviewSnapshot(
        courses: [course],
        sessionsByCourse: {
          'course-1': [_session('past', DateTime.utc(2026, 9, 26, 12))],
        },
      ),
    );

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: courseRepository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: sessionRepository,
          overviewRepository: overview,
          overviewReadsEnabled: true,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Frequência pendente'), findsOneWidget);
    expect(overview.loadCalls, 1);
    expect(courseRepository.listCalls, 0);
    expect(sessionRepository.listedCourseIds, isEmpty);

    await tester.tap(find.byKey(const Key('nav-absence-dashboard')));
    await tester.pumpAndSettle();

    expect(find.text('Faltas restantes'), findsOneWidget);
    expect(sessionRepository.listedCourseIds, isEmpty);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(overview.loadCalls, 2);

    await tester.tap(find.byKey(const Key('nav-general-calendar')));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(AppBar, 'Calendário'), findsOneWidget);
    expect(sessionRepository.listedCourseIds, isEmpty);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('course-card-course-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-frequency')), findsOneWidget);
    expect(sessionRepository.listedCourseIds, isEmpty);
    await tester.ensureVisible(
      find.byKey(const Key('course-hub-open-attendance')),
    );
    await tester.tap(find.byKey(const Key('course-hub-open-attendance')));
    await tester.pumpAndSettle();
    final beforeRefresh = overview.loadCalls;
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(overview.loadCalls, beforeRefresh + 1);
    expect(sessionRepository.listedCourseIds, isEmpty);
    overview.error = StateError('backend unavailable');
    courseRepository.listError = StateError('fallback unavailable');
    await tester.ensureVisible(
      find.byKey(const Key('course-hub-open-attendance')),
    );
    await tester.tap(find.byKey(const Key('course-hub-open-attendance')));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-retry')), findsOneWidget);
    overview.error = null;
    courseRepository.listError = null;
    await tester.ensureVisible(find.byKey(const Key('course-hub-retry')));
    await tester.tap(find.byKey(const Key('course-hub-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-retry')), findsNothing);
  });

  testWidgets('shows the next assessment dates from the overview snapshot', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final course = CourseRecord(
      id: 'course-dates',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final sessions = [
      _session('plain', now.add(const Duration(days: 1))),
      _session(
        'cancelled',
        now.add(const Duration(days: 2)),
        status: SessionCalendarStatus.cancelled,
        assessmentTitle: 'Ignorada',
      ),
      _session(
        'holiday',
        now.add(const Duration(days: 3)),
        status: SessionCalendarStatus.holiday,
        assessmentTitle: 'Também ignorada',
      ),
      for (var day = 4; day <= 7; day++)
        _session(
          'assessment-$day',
          now.add(Duration(days: day)),
          assessmentTitle: 'Avaliação $day',
        ),
    ];
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          overviewRepository: _FakeOverviewRepository(
            AcademicOverviewSnapshot(
              courses: [course],
              sessionsByCourse: {'course-dates': sessions},
            ),
          ),
          overviewReadsEnabled: true,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.text('Próximas datas')).dy,
      lessThan(tester.getTopLeft(find.text('Minhas disciplinas')).dy),
    );

    expect(find.text('Avaliação 4'), findsOneWidget);
    expect(find.text('Avaliação 5'), findsOneWidget);
    expect(find.text('Avaliação 6'), findsOneWidget);
    expect(find.text('Avaliação 7'), findsNothing);
    expect(find.text('Ignorada'), findsNothing);
    await tester.tap(find.text('Ver calendário'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppBar, 'Calendário'), findsOneWidget);
  });

  testWidgets('warns when disciplines come from the saved offline copy', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final savedSession = _session(
      'saved-session',
      now.subtract(const Duration(days: 1)),
    );
    final directSessions = _FakeSessionRepository()
      ..listError = StateError('offline');

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: directSessions,
          overviewRepository:
              _FakeOverviewRepository(
                  AcademicOverviewSnapshot(
                    courses: [course],
                    sessionsByCourse: {
                      'course-1': [savedSession],
                    },
                    isLocalCopy: true,
                  ),
                )
                ..cached = AcademicOverviewSnapshot(
                  courses: [course],
                  sessionsByCourse: {
                    'course-1': [savedSession],
                  },
                  isLocalCopy: true,
                ),
          overviewReadsEnabled: true,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    // First pumpAndSettle to wait for the cached overview to be loaded
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('offline-copy-banner')), findsOneWidget);
    expect(find.text('Modo offline'), findsOneWidget);
    expect(
      find.text('Exibindo a última cópia salva neste aparelho.'),
      findsOneWidget,
    );

    // Wait for the offline banner timer to trigger setState
    // The timer is created with 500ms delay in _applyOverviewSnapshot
    // We need to use runAsync to properly handle the timer created in async code
    await tester.runAsync(() async {
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 100));
    });
    // The timer callback calls setState, so we need to settle
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('past-attendance-pending-alert')));
    await tester.pumpAndSettle();
    expect(find.text('Frequência • POO'), findsOneWidget);
    expect(directSessions.listedCourseIds, isEmpty);
  });

  testWidgets(
    'shows the saved overview before a slow authoritative refresh finishes',
    (tester) async {
      final cachedCourse = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'POO salva',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final refreshedCourse = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'POO atualizada',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final refresh = Completer<AcademicOverviewSnapshot>();
      final logger = _RecordingAppLogger();
      final overview = _LocalFirstOverviewRepository(
        cached: AcademicOverviewSnapshot(
          courses: [cachedCourse],
          sessionsByCourse: const {'course-1': []},
          isLocalCopy: true,
        ),
        refreshed: refresh.future,
      );

      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) =>
              CourseVisualHost(child: AcademicSyncHost(child: child!)),
          home: CoursePage(
            repository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            overviewRepository: overview,
            overviewReadsEnabled: true,
            user: user,
            logger: logger,
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('POO salva'), findsOneWidget);
      // P0-8: o placeholder em cache nao liga o banner de modo offline.
      expect(find.byKey(const Key('offline-copy-banner')), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // Wait for the offline banner timer to trigger setState for cached snapshot
      // The timer is created with 500ms delay in _applyOverviewSnapshot
      await tester.runAsync(() async {
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      refresh.complete(
        AcademicOverviewSnapshot(
          courses: [refreshedCourse],
          sessionsByCourse: const {'course-1': []},
        ),
      );
      await tester.pumpAndSettle();

      // Wait for the offline banner timer to trigger setState for refreshed snapshot
      await tester.runAsync(() async {
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      expect(find.text('POO atualizada'), findsOneWidget);
      expect(find.byKey(const Key('offline-copy-banner')), findsNothing);
      expect(overview.cachedCalls, 1);
      expect(overview.loadCalls, 1);
      expect(logger.events, contains('academic_overview_cache_presented'));
    },
  );

  testWidgets(
    'offline banner appears only after the authoritative load fails on top of the cached placeholder',
    (tester) async {
      final cachedCourse = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'POO salva',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final refresh = Completer<AcademicOverviewSnapshot>();
      final overview = _LocalFirstOverviewRepository(
        cached: AcademicOverviewSnapshot(
          courses: [cachedCourse],
          sessionsByCourse: const {'course-1': []},
          isLocalCopy: true,
        ),
        refreshed: refresh.future,
      );
      final courses = _FakeCourseRepository()
        ..listError = StateError('backend unavailable');
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: courses,
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            overviewRepository: overview,
            overviewReadsEnabled: true,
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('POO salva'), findsOneWidget);
      // P0-8: o placeholder em cache nao deve ligar o banner de modo offline.
      expect(find.byKey(const Key('offline-copy-banner')), findsNothing);
      refresh.completeError(StateError('overview unavailable'));
      await tester.pumpAndSettle();
      expect(find.text('POO salva'), findsOneWidget);
      expect(find.byKey(const Key('offline-copy-banner')), findsOneWidget);
      expect(find.text('Modo offline'), findsOneWidget);
    },
  );

  testWidgets(
    'sync banner stays on home and does not overlay the course page (P0-1)',
    (tester) async {
      final gateway = _RecoveredUFMGGateway();
      gateway.progress.response.complete(syncResult(partial: true));
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            ufmgSessionGateway: gateway,
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('academic-sync-indicator')), findsOneWidget);
      await tester.tap(find.byKey(const Key('course-card-course-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('academic-sync-indicator')), findsNothing);
      await tester.tap(find.byKey(const Key('course-hub-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('academic-sync-indicator')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await gateway.progress.updates.close();
    },
  );

  testWidgets('profile menu semantics label is exactly Ajustes (P1-1)', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    await tester.pumpWidget(
      _app(_FakeCourseRepository(courses: [course]), user, now),
    );
    await tester.pumpAndSettle();
    final semanticsHandle = tester.ensureSemantics();
    final labels = <String>[];
    void visit(SemanticsNode n) {
      labels.add(n.getSemanticsData().label);
      n.visitChildren((child) {
        visit(child);
        return true;
      });
    }

    visit(tester.getSemantics(find.byKey(const Key('profile-menu'))));
    // P1-1: a letra do avatar não pode virar parte do rótulo ("Ajustes E").
    expect(labels, isNot(contains('E')));
    semanticsHandle.dispose();
  });

  testWidgets(
    'home opens the actionable notices page without losing navigation',
    (tester) async {
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      await tester.pumpWidget(
        _app(_FakeCourseRepository(courses: [course]), user, now),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('pending-center-open')));
      await tester.pumpAndSettle();

      expect(find.text('Avisos'), findsOneWidget);
      expect(find.byKey(const Key('pending-center-list')), findsOneWidget);
      expect(find.byKey(const Key('nav-general-calendar')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Avisos lists failed files per discipline and retries them in place',
    (tester) async {
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'Programação Orientada a Objetos',
        nickname: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      MaterialPreparationFailureRecord record(String id, String code) {
        final parts = id.split('/');
        return MaterialPreparationFailureRecord(
          materialId: id,
          materialName: 'Material ${parts[2]}',
          term: parts[0],
          moodleCourseId: parts[1],
          sourceId: parts[2],
          courseCode: code,
          code: 'unavailable',
          at: '2026-09-27T10:00:00.000Z',
        );
      }

      await MaterialPreparationFailureCache().recordAll('user-1', [
        record('2026-2/3701/102', 'DCC203'),
        record('2026-2/9100/400', 'ELE999'),
      ]);
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({course.id: []}),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            ufmgSessionGateway: _UFMGGateway(),
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('pending-center-open')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('pending-center-files-course-1')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('pending-center-files-retry-course-1')),
      );
      await tester.pumpAndSettle();
      // Scoped materials of the same discipline, retried there.
      expect(find.text('Materiais do Moodle'), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('pending-center-files-other')));
      await tester.pumpAndSettle();
      expect(find.text('Seus materiais'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Arquivos'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a failed-batch notice opens its discipline files, or Avisos, once',
    (tester) async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final updates = StreamController<Map<String, Object?>>.broadcast();
      addTearDown(updates.close);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        FirstCheckpointGateway.channel,
        (_) async => [],
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          FirstCheckpointGateway.channel,
          null,
        ),
      );
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'Programação Orientada a Objetos',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository({course.id: []}),
            attendancePermissions: _PermissionGateway(),
            user: user,
            logger: logger,
            onSignOut: () async {},
            ufmgSessionGateway: _UFMGGateway(),
            now: () => now,
            checkpointDeliveryUpdates: updates.stream,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final namespace = materialNamespace(user.id);
      // Another account's queue, or a malformed revision, opens nothing.
      updates
        ..add({
          'action': 'open_materials',
          'namespace': materialNamespace('someone-else'),
          'course_id': course.id,
          'open_revision': 1,
        })
        ..add({
          'action': 'open_materials',
          'namespace': namespace,
          'course_id': course.id,
          'open_revision': 'bad',
        });
      await tester.pumpAndSettle();
      expect(find.text('Materiais do Moodle'), findsNothing);

      updates.add({
        'action': 'open_materials',
        'namespace': namespace,
        'course_id': course.id,
        'open_revision': 1,
      });
      await tester.pumpAndSettle();
      expect(find.text('Materiais do Moodle'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      // The same notice delivered again does not reopen it.
      updates.add({
        'action': 'open_materials',
        'namespace': namespace,
        'course_id': course.id,
        'open_revision': 1,
      });
      await tester.pumpAndSettle();
      expect(find.text('Materiais do Moodle'), findsNothing);

      updates.add({
        'action': 'open_materials',
        'namespace': namespace,
        'course_id': '',
        'open_revision': 2,
      });
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pending-center-list')), findsOneWidget);
      expect(logger.events, contains('material_failure_notice_opened'));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Avisos opens exact attendance and schedule review from Home', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'Programação Orientada a Objetos',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final session = SessionRecord(
      id: 'pending-class',
      startsAt: now.subtract(const Duration(days: 1)),
      endsAt: now
          .subtract(const Duration(days: 1))
          .add(const Duration(hours: 2)),
      lessonCount: QuantidadeAulas.two,
      callCount: NumeroChamadas.one,
      createdAt: now,
      updatedAt: now,
    );
    final gateway = _ScheduleUFMGGateway([
      const PythonSchedulePendency(
        id: 'schedule-pending',
        courseId: 'course-1',
        courseCode: 'DCC203',
        courseName: 'Programação Orientada a Objetos',
        currentSchedule: 'terça, 14h',
        newSchedule: 'quinta, 14h',
        reason: 'schedule_changed',
        status: 'pending',
      ),
    ]);
    final sessions = _FakeSessionRepository({
      course.id: [session],
    });
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: sessions,
          overviewRepository: _FakeOverviewRepository(
            AcademicOverviewSnapshot(
              courses: [course],
              sessionsByCourse: {
                course.id: [session],
              },
            ),
          ),
          overviewReadsEnabled: true,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: gateway,
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pending-center-open')));
    await tester.pumpAndSettle();
    final attendanceKey = const Key(
      'pending-center-attendance-course-1-pending-class',
    );
    expect(find.byKey(attendanceKey), findsOneWidget);
    expect(find.text('Nenhum e-mail não lido'), findsOneWidget);
    expect(
      find.byKey(const Key('pending-center-schedule-schedule-pending')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(attendanceKey));
    await tester.pumpAndSettle();
    expect(
      find.text('Frequência • Programação Orientada a Objetos'),
      findsOneWidget,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(attendanceKey), findsOneWidget);

    await tester.tap(
      find.byKey(const Key('pending-center-schedule-schedule-pending')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Pendências de horário'), findsOneWidget);
    expect(find.text('Programação Orientada a Objetos'), findsWidgets);
    await tester.tap(find.text('Fechar'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'course tiles label the next item by kind, explain saldo and sem chamada',
    (tester) async {
      CourseRecord tileCourse(String id, String code, {String? policy}) =>
          CourseRecord(
            id: id,
            code: code,
            name: code,
            workload: 60,
            term: '2026-2',
            attendancePolicy: policy == null
                ? CourseAttendancePolicy.required
                : CourseAttendancePolicy.noCall,
            createdAt: now,
            updatedAt: now,
          );
      final aula = tileCourse('aula', 'AAA001');
      final provaSessao = tileCourse('prova-sessao', 'BBB002');
      final provaQuiz = tileCourse('prova-quiz', 'CCC003');
      final entrega = tileCourse('entrega', 'DDD004');
      final evento = tileCourse('evento', 'EEE005');
      final saldo = tileCourse('saldo', 'FFF006');
      final semChamada = tileCourse('sem-chamada', 'GGG007', policy: 'no_call');
      final online = CourseRecord(
        id: 'online',
        code: 'HHH008',
        name: 'HHH008',
        workload: 60,
        term: '2026-2',
        modality: CourseModality.online,
        attendancePolicy: CourseAttendancePolicy.noCall,
        createdAt: now,
        updatedAt: now,
      );
      final courses = [
        aula,
        provaSessao,
        provaQuiz,
        entrega,
        evento,
        saldo,
        semChamada,
        online,
      ];
      final future = now.add(const Duration(days: 2));
      final sessionsByCourse = <String, List<SessionRecord>>{
        'aula': [_session('s-aula', future)],
        'prova-sessao': [
          _session('s-prova', future, assessmentTitle: 'Prova 1'),
        ],
        'saldo': [
          _session('s1', now.subtract(const Duration(days: 3))),
          _session('s2', now.subtract(const Duration(days: 2))),
        ],
        'prova-quiz': const [],
        'entrega': const [],
        'evento': const [],
        'sem-chamada': const [],
        'online': const [],
      };
      final datesByCourse = <String, List<PythonMoodleDate>>{
        'prova-quiz': [
          PythonMoodleDate(
            id: 'd-quiz',
            courseId: 'prova-quiz',
            courseCode: 'CCC003',
            title: 'Quiz',
            dueAt: future,
            kind: 'quiz',
          ),
        ],
        'entrega': [
          PythonMoodleDate(
            id: 'd-entrega',
            courseId: 'entrega',
            courseCode: 'DDD004',
            title: 'Entrega',
            dueAt: future,
            kind: 'assignment',
          ),
        ],
        'evento': [
          PythonMoodleDate(
            id: 'd-evento',
            courseId: 'evento',
            courseCode: 'EEE005',
            title: 'Evento',
            dueAt: future,
            kind: 'event',
          ),
        ],
      };
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            overviewRepository: _FakeOverviewRepository(
              AcademicOverviewSnapshot(
                courses: courses,
                sessionsByCourse: sessionsByCourse,
                datesByCourse: datesByCourse,
              ),
            ),
            overviewReadsEnabled: true,
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining(RegExp(r'Próxima aula: \d{2}/\d{2}/2026')),
        findsOneWidget,
      );
      expect(find.textContaining('Próxima prova:'), findsNWidgets(2));
      expect(find.textContaining('Próxima entrega:'), findsOneWidget);
      expect(find.textContaining('Próximo evento:'), findsOneWidget);
      expect(find.text('Saldo: 1 falta'), findsOneWidget);
      expect(
        find.byTooltip(
          'Faltas que ainda podem ser usadas antes de atingir o limite de '
          '25% das aulas (1 de 4 aulas desta disciplina).',
        ),
        findsOneWidget,
      );
      expect(find.text('Sem chamada'), findsOneWidget);
      expect(
        find.byTooltip('Sem chamada: esta disciplina não registra faltas.'),
        findsOneWidget,
      );
      expect(find.text('Online'), findsOneWidget);
      expect(
        find.byTooltip(
          'Disciplina online: não há controle de frequência presencial.',
        ),
        findsOneWidget,
      );

      // Accessibility: the tile is one button, so its merged label must lead
      // with the course identity, not the verbose 25%-rule tooltip. The
      // explanation stays a pointer-only tooltip (excludeFromSemantics).
      final semanticsHandle = tester.ensureSemantics();
      final saldoLabel = tester
          .getSemantics(find.byKey(const Key('course-card-saldo')))
          .label;
      expect(saldoLabel, contains('Saldo: 1 falta'));
      expect(saldoLabel, isNot(contains('Faltas que ainda podem ser usadas')));
      final onlineLabel = tester
          .getSemantics(find.byKey(const Key('course-card-online')))
          .label;
      expect(
        onlineLabel,
        isNot(contains('não há controle de frequência presencial')),
      );
      final semChamadaLabel = tester
          .getSemantics(find.byKey(const Key('course-card-sem-chamada')))
          .label;
      expect(semChamadaLabel, isNot(contains('não registra faltas')));
      semanticsHandle.dispose();
    },
  );

  testWidgets('uses the direct repository when overview rollout is disabled', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final courseRepository = _FakeCourseRepository(courses: [course]);
    final overview = _FakeOverviewRepository(
      AcademicOverviewSnapshot(courses: const [], sessionsByCourse: const {}),
    );

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: courseRepository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          overviewRepository: overview,
          overviewReadsEnabled: false,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('DCC203'), findsOneWidget);
    expect(courseRepository.listCalls, 1);
    expect(overview.loadCalls, 0);
  });

  testWidgets(
    'falls back to direct courses when Python overview is unavailable',
    (tester) async {
      final course = CourseRecord(
        id: 'course-1',
        code: 'DCC203',
        name: 'POO',
        workload: 60,
        term: '2026-2',
        createdAt: now,
        updatedAt: now,
      );
      final courseRepository = _FakeCourseRepository(courses: [course]);
      final sessionRepository = _FakeSessionRepository({
        'course-1': [_session('session-1', DateTime.utc(2026, 9, 26, 12))],
      });
      final logger = _RecordingAppLogger();

      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: courseRepository,
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: sessionRepository,
            overviewRepository: _FailingOverviewRepository(),
            overviewReadsEnabled: true,
            user: user,
            logger: logger,
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('DCC203'), findsOneWidget);
      expect(
        find.text('Não foi possível carregar suas disciplinas.'),
        findsNothing,
      );
      expect(courseRepository.listCalls, 1);
      expect(logger.events, contains('academic_overview_fallback_succeeded'));
      sessionRepository.listedCourseIds.clear();

      await tester.tap(find.byKey(const Key('pending-center-open')));
      await tester.pumpAndSettle();
      final attendanceKey = const Key(
        'pending-center-attendance-course-1-session-1',
      );
      expect(find.byKey(attendanceKey), findsOneWidget);
      await tester.tap(find.byKey(attendanceKey));
      await tester.pumpAndSettle();
      expect(find.byType(AttendancePage), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('nav-general-calendar')));
      await tester.pumpAndSettle();

      expect(sessionRepository.listedCourseIds, contains('course-1'));
    },
  );

  testWidgets('Avisos shows refreshed dates after syncing from a notice', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final overview = _FakeOverviewRepository(
      AcademicOverviewSnapshot(
        courses: [course],
        sessionsByCourse: {course.id: const []},
        unavailableDateCourses: {course.id},
      ),
    );
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository({course.id: const []}),
          overviewRepository: overview,
          overviewReadsEnabled: true,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: _ScheduleUFMGGateway(const []),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Stale dates on Início offer an inline retry instead of a dead-end
    // "try reloading" line, and don't also claim nothing is upcoming.
    expect(find.text('Nenhuma avaliação ou entrega próxima.'), findsNothing);
    final loadsBeforeRetry = overview.loadCalls;
    await tester.ensureVisible(find.byKey(const Key('upcoming-dates-retry')));
    await tester.tap(find.byKey(const Key('upcoming-dates-retry')));
    await tester.pumpAndSettle();
    expect(overview.loadCalls, greaterThan(loadsBeforeRetry));
    await tester.tap(find.byKey(const Key('pending-center-open')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('pending-center-dates-unavailable')),
      findsOneWidget,
    );

    overview.snapshot = AcademicOverviewSnapshot(
      courses: [course],
      sessionsByCourse: {course.id: const []},
      datesByCourse: {
        course.id: [
          PythonMoodleDate(
            id: 'moodle-1',
            courseId: course.id,
            courseCode: 'DCC203',
            title: 'Lista nova',
            kind: 'assignment',
            dueAt: now.add(const Duration(days: 1)),
          ),
        ],
      },
    );
    await tester.tap(find.byKey(const Key('pending-center-dates-unavailable')));
    await tester.pumpAndSettle();
    expect(find.byType(UFMGConnectionPage), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.byType(PendingCenterPage), findsOneWidget);
    expect(
      find.byKey(const Key('pending-center-dates-unavailable')),
      findsNothing,
    );
    expect(find.text('Lista nova'), findsOneWidget);
  });

  testWidgets('Avisos shows a retry when fallback session reads fail', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final sessionRepository = _FakeSessionRepository()
      ..listError = StateError('temporary read failure');

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: sessionRepository,
          overviewRepository: _FailingOverviewRepository(),
          overviewReadsEnabled: true,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pending-center-open')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('pending-center-sessions-error')),
      findsOneWidget,
    );
    expect(find.text('Tudo em dia.'), findsNothing);
    expect(sessionRepository.listedCourseIds.length, greaterThanOrEqualTo(2));
  });

  testWidgets('alerts about unresolved attendance from an earlier day', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final sessions = _FakeSessionRepository({
      'course-1': [
        _session('past', DateTime.utc(2026, 9, 26, 12)),
        _session('today', now),
        _session(
          'no-call',
          DateTime.utc(2026, 9, 26, 14),
          status: SessionCalendarStatus.noCall,
        ),
      ],
    });
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: sessions,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('past-attendance-pending-alert')),
      findsOneWidget,
    );
    expect(find.text('Frequência pendente'), findsOneWidget);
    expect(
      find.text('Aula de 26/09/2026 ainda sem frequência'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('past-attendance-pending-alert')));
    await tester.pumpAndSettle();
    expect(find.text('Frequência • POO'), findsOneWidget);
    expect(find.text('Pendências anteriores'), findsOneWidget);
    expect(find.text('Selecionada pelo alerta'), findsOneWidget);
    sessions.sessions['course-1'] = const [];
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('past-attendance-pending-alert')),
      findsNothing,
    );
  });

  testWidgets('shows plural pending alert and tolerates pending-load failure', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final sessions = _FakeSessionRepository({
      'course-1': [
        _session('past-1', DateTime.utc(2026, 9, 25, 12)),
        _session('past-2', DateTime.utc(2026, 9, 26, 12)),
      ],
    });
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: sessions,
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('+ 1 aula anterior pendente'), findsOneWidget);

    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(courses: [course]),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository()
            ..listError = StateError('offline'),
          key: UniqueKey(),
          user: user,
          logger: logger,
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(logger.errorContexts, ['past_attendance_pending_load']);
  });

  testWidgets('rejects changing a course to another existing code', (
    tester,
  ) async {
    final first = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final second = CourseRecord(
      id: 'course-2',
      code: 'DCC204',
      name: 'Algoritmos',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [first, second]);
    final logger = _RecordingAppLogger();

    await tester.pumpWidget(_app(repository, user, now, logger: logger));
    await tester.pumpAndSettle();
    await _selectCourseAction(tester, 'course-2', 'Editar');
    await tester.enterText(find.byKey(const Key('course-code')), 'dcc203');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses, [first, second]);
    expect(
      find.text('Já existe uma disciplina com o código DCC203.'),
      findsOneWidget,
    );
    expect(logger.events, contains('course_update_duplicate_code'));
  });

  testWidgets('validates fields and keeps the form open', (tester) async {
    final repository = _FakeCourseRepository();
    final logger = _RecordingAppLogger();

    await tester.pumpWidget(_app(repository, user, now, logger: logger));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(find.text('Informe o código.'), findsOneWidget);
    expect(find.text('Informe o nome.'), findsOneWidget);
    expect(repository.courses, isEmpty);
    expect(logger.events, contains('course_create_validation_failed'));

    await tester.enterText(find.byKey(const Key('course-code')), 'x' * 33);
    await tester.enterText(find.byKey(const Key('course-name')), 'x' * 161);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();
    expect(find.text('Use no máximo 32 caracteres.'), findsOneWidget);
    expect(find.text('Use no máximo 160 caracteres.'), findsOneWidget);

    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-code')), findsNothing);
  });

  testWidgets('55.33: busca filtra disciplinas por código, nome ou apelido', (
    tester,
  ) async {
    CourseRecord build(String id, String code, String name, String? nick) =>
        CourseRecord(
          id: id,
          code: code,
          name: name,
          nickname: nick,
          workload: 60,
          term: '2026-2',
          createdAt: now,
          updatedAt: now,
        );
    final repository = _FakeCourseRepository(
      courses: [
        build('c1', 'DCC203', 'Programação Orientada a Objetos', 'POO'),
        build('c2', 'DCC204', 'Algoritmos e Estruturas de Dados', null),
        build('c3', 'MAT002', 'Cálculo II', null),
      ],
    );
    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();

    // Com 2+ disciplinas o campo de busca aparece; com 1, não.
    expect(find.byKey(const Key('course-search')), findsOneWidget);
    expect(find.byKey(const Key('course-card-c1')), findsOneWidget);
    expect(find.byKey(const Key('course-card-c2')), findsOneWidget);
    expect(find.byKey(const Key('course-card-c3')), findsOneWidget);

    // Por apelido (sem acento, case-insensitive).
    await tester.enterText(find.byKey(const Key('course-search')), 'poo');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-card-c1')), findsOneWidget);
    expect(find.byKey(const Key('course-card-c2')), findsNothing);
    expect(find.byKey(const Key('course-card-c3')), findsNothing);

    // Por código.
    await tester.enterText(find.byKey(const Key('course-search')), 'mat');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-card-c1')), findsNothing);
    expect(find.byKey(const Key('course-card-c3')), findsOneWidget);

    // Por nome com acento no termo de busca.
    await tester.enterText(find.byKey(const Key('course-search')), 'estrutura');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-card-c2')), findsOneWidget);

    // Sem resultado mostra estado vazio.
    await tester.enterText(find.byKey(const Key('course-search')), 'zzz');
    await tester.pumpAndSettle();
    expect(
      find.text('Nenhuma disciplina encontrada para a busca.'),
      findsOneWidget,
    );

    // Limpa volta a mostrar tudo.
    await tester.enterText(find.byKey(const Key('course-search')), '');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-card-c1')), findsOneWidget);
    expect(find.byKey(const Key('course-card-c2')), findsOneWidget);
    expect(find.byKey(const Key('course-card-c3')), findsOneWidget);
  });

  testWidgets('55.33: busca não aparece com menos de duas disciplinas', (
    tester,
  ) async {
    final repository = _FakeCourseRepository(
      courses: [
        CourseRecord(
          id: 'only',
          code: 'DCC203',
          name: 'POO',
          workload: 60,
          term: '2026-2',
          createdAt: now,
          updatedAt: now,
        ),
      ],
    );
    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-card-only')), findsOneWidget);
    expect(find.byKey(const Key('course-search')), findsNothing);
  });

  testWidgets('reports save and delete failures without losing data', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'poo',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final otherCourse = CourseRecord(
      id: 'algorithms',
      code: 'DCC204',
      name: 'Algoritmos',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    final repository = _FakeCourseRepository(courses: [course, otherCourse])
      ..saveError = FirebaseException(
        plugin: 'cloud_firestore',
        code: 'permission-denied',
      )
      ..deleteError = StateError('offline');

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await _selectCourseAction(tester, 'poo', 'Editar');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Código: permission-denied'), findsOneWidget);

    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    await _selectCourseAction(tester, 'poo', 'Excluir');
    await tester.tap(find.widgetWithText(FilledButton, 'Excluir'));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível excluir a disciplina.'), findsOneWidget);
    expect(repository.courses, [course, otherCourse]);
  });

  testWidgets('exposes account details and logout action', (tester) async {
    final repository = _FakeCourseRepository();
    var logoutCalls = 0;

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async => logoutCalls++,
          now: () => now,
          idGenerator: () => 'course-1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Olá, Eduardo'), findsOneWidget);
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    expect(find.text('eduardo@ufmg.br'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Sair da conta'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('Sair da conta'));
    await tester.pumpAndSettle();
    expect(logoutCalls, 1);
  });

  testWidgets('fits a phone viewport and generates an identifier by default', (
    tester,
  ) async {
    final repository = _FakeCourseRepository();
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Adicionar'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('course-code')), 'DCC204');
    await tester.enterText(find.byKey(const Key('course-name')), 'Algoritmos');
    expect(find.byKey(const Key('course-workload')), findsNothing);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(repository.courses.single.id, isNotEmpty);
    expect(repository.courses.single.createdAt.isUtc, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('saving reaches Firestore when analytics delivery stalls', (
    tester,
  ) async {
    final store = _RecordingDocumentStore();
    final logger = _SelectivelyBlockingLogger('firestore_course_save_started');
    final repository = FirestoreCourseRepository(
      userId: user.id,
      store: store,
      logger: logger,
    );

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('course-code')), 'DCC203');
    await tester.enterText(find.byKey(const Key('course-name')), 'POO');
    expect(find.byKey(const Key('course-workload')), findsNothing);
    await tester.tap(find.text('Salvar'));
    await tester.pump();
    final reachedFirestoreBeforeAnalytics = store.savedPaths.isNotEmpty;
    logger.release();
    await tester.pumpAndSettle();

    expect(reachedFirestoreBeforeAnalytics, isTrue);
    expect(find.text('DCC203'), findsOneWidget);
  });

  testWidgets('stops saving when course creation throws unexpectedly', (
    tester,
  ) async {
    final repository = _FakeCourseRepository();

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
          idGenerator: () => throw StateError('identifier unavailable'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _fillNewCourse(tester);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Não foi possível salvar a disciplina.'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Salvar'), findsOneWidget);
  });

  testWidgets('closes the editor after saving without waiting for a reload', (
    tester,
  ) async {
    final repository = _ReloadBlockingCourseRepository();

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await _fillNewCourse(tester);
    await tester.tap(find.text('Salvar'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(repository.savedCourse?.code, 'DCC203');
    expect(find.byKey(const Key('course-code')), findsNothing);
    expect(find.text('DCC203'), findsOneWidget);
  });

  testWidgets('shows a new course while its remote save is still pending', (
    tester,
  ) async {
    final repository = _BlockingSaveCourseRepository();

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await _fillNewCourse(tester);
    await tester.tap(find.text('Salvar'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byKey(const Key('course-code')), findsNothing);
    expect(find.text('DCC203'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    repository.complete();
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('removes an optimistic course when its remote save fails', (
    tester,
  ) async {
    final repository = _FakeCourseRepository()
      ..saveError = FirebaseException(
        plugin: 'cloud_firestore',
        code: 'permission-denied',
      );

    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await _fillNewCourse(tester);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(find.text('DCC203'), findsNothing);
    expect(find.textContaining('Código: permission-denied'), findsOneWidget);
  });

  testWidgets('opens the academic UFMG account from the profile menu', (
    tester,
  ) async {
    final repository = _FakeCourseRepository();
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: _UFMGGateway(),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-academic-account')), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-academic-account')));
    await tester.pumpAndSettle();

    expect(find.text('Conta acadêmica UFMG'), findsOneWidget);
    expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
    Navigator.of(tester.element(find.byKey(const Key('ufmg-username')))).pop();
    await tester.pumpAndSettle();
    expect(repository.listCalls, 2);
  });

  testWidgets('opens the read-only study plan from the profile menu', (
    tester,
  ) async {
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: _UFMGGateway(),
          studyPlanSource: const StudyPlanSource(_EmptyStudyPlanReader()),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('settings-study-plan')));
    await tester.pumpAndSettle();

    expect(find.text('Plano de estudos'), findsOneWidget);
    expect(find.byKey(const Key('study-plan-empty')), findsOneWidget);
  });

  testWidgets('opens class offers from settings and connects UFMG there', (
    tester,
  ) async {
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: _UFMGGateway(),
          classOffersSource: ClassOffersSource(
            documents: FakeOfferDocuments(),
            gateway: FakeOffersGateway([
              const PythonBackendException(
                PythonBackendError.ufmgReauthenticationRequired,
              ),
            ]),
            logger: SilentLogger(),
          ),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('settings-class-offers')));
    await tester.tap(find.byKey(const Key('settings-class-offers')));
    await tester.pumpAndSettle();

    expect(find.text('Oferta de turmas'), findsOneWidget);
    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
  });

  testWidgets('opens class offers after a tapped notification', (tester) async {
    final watch = _TappedOffers();
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          classOffersSource: ClassOffersSource(
            documents: FakeOfferDocuments(),
            gateway: FakeOffersGateway(),
            logger: SilentLogger(),
            watch: watch,
          ),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Oferta de turmas'), findsNothing);

    watch.tapped = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(find.text('Oferta de turmas'), findsOneWidget);
    // Another tap while the screen is open does not stack a second one.
    watch.tapped = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Oferta de turmas'), findsNothing);
  });

  for (final persistent in [false, true]) {
    testWidgets(
      'returns synchronized academic sources to their app sections persistent=$persistent',
      (tester) async {
        final Widget Function({Widget? home, TransitionBuilder? builder})
        shell = persistent ? _NavigationApp.new : MaterialApp.new;
        final gateway = _UFMGGateway(
          status: const PythonUFMGSessionStatus(
            connected: true,
            reauthenticationRequired: false,
          ),
        );
        await tester.pumpWidget(
          shell(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              repository: _FakeCourseRepository(),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: _FakeSessionRepository(),
              user: user,
              logger: _RecordingAppLogger(),
              onSignOut: () async {},
              ufmgSessionGateway: gateway,
              now: () => now,
            ),
          ),
        );
        await tester.pumpAndSettle();

        Future<void> openAccount() async {
          await tester.tap(find.byKey(const Key('profile-menu')));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('settings-academic-account')));
          await tester.pumpAndSettle();
        }

        await openAccount();
        await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('ufmg-open-courses')));
        await tester.tap(find.byKey(const Key('ufmg-open-courses')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('profile-menu')), findsOneWidget);
        expect(find.text('Conta acadêmica UFMG'), findsNothing);

        await openAccount();
        await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('ufmg-open-calendar')));
        await tester.tap(find.byKey(const Key('ufmg-open-calendar')));
        await tester.pumpAndSettle();
        expect(find.widgetWithText(AppBar, 'Calendário'), findsOneWidget);
      },
    );
  }
  testWidgets('uses a navigation rail when the available width is large', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.byKey(const Key('nav-home')), findsOneWidget);
    expect(find.byKey(const Key('nav-general-calendar')), findsOneWidget);
    expect(find.byKey(const Key('nav-absence-dashboard')), findsOneWidget);
  });

  testWidgets('keeps the primary shell usable across supported breakpoints', (
    tester,
  ) async {
    final course = CourseRecord(
      id: 'responsive-course',
      code: 'DCC203',
      name: 'Programação Orientada a Objetos com nome extenso',
      workload: 60,
      term: '2026-2',
      createdAt: now,
      updatedAt: now,
    );
    for (final width in [320.0, 768.0, 1024.0, 1440.0]) {
      await tester.binding.setSurfaceSize(Size(width, 900));
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: CoursePage(
            repository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('nav-home')), findsOneWidget);
      expect(find.byKey(const Key('nav-general-calendar')), findsOneWidget);
      expect(find.byKey(const Key('nav-absence-dashboard')), findsOneWidget);
      expect(
        find.byType(width >= 840 ? NavigationRail : NavigationBar),
        findsOneWidget,
      );
      await tester.drag(find.byType(ListView).first, const Offset(0, -600));
      await tester.pumpAndSettle();
      final courseCard = find.byKey(const Key('course-card-responsive-course'));
      expect(tester.getCenter(courseCard).dy, lessThan(900));
      await tester.tap(courseCard);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('course-hub-materials')));
      expect(find.byKey(const Key('course-hub-frequency')), findsOneWidget);
      expect(find.byKey(const Key('course-hub-agenda')), findsOneWidget);
      expect(find.byKey(const Key('course-hub-open-schedule')), findsOneWidget);
      expect(find.byKey(const Key('course-hub-materials')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'width $width');
      await tester.tap(find.byKey(const Key('course-hub-back')));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('activates the primary course action from the keyboard', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_FakeCourseRepository(), user, now));
    await tester.pumpAndSettle();

    final addCourse = find.byKey(const Key('add-course'));
    final addElement = tester.element(addCourse);
    var reachedAction = false;
    for (var index = 0; index < 12 && !reachedAction; index++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final focused = FocusManager.instance.primaryFocus?.context;
      if (identical(focused, addElement)) reachedAction = true;
      focused?.visitAncestorElements((ancestor) {
        if (identical(ancestor, addElement)) {
          reachedAction = true;
          return false;
        }
        return true;
      });
    }
    expect(reachedAction, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(find.text('Nova disciplina'), findsOneWidget);
    expect(find.byKey(const Key('course-code')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('runs a due UFMG synchronization after the dashboard loads', (
    tester,
  ) async {
    final repository = _FakeCourseRepository();
    final gateway = _UFMGGateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
      createdCourses: 1,
    );
    final syncSchedule = _FakeUFMGSyncSchedule(due: true);
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: repository,
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: gateway,
          ufmgSyncSchedule: syncSchedule,
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(gateway.statusCalls, 1);
    expect(gateway.syncCalls, 1);
    expect(syncSchedule.recordedUsers, ['user-1']);
    expect(repository.listCalls, 2);
  });

  testWidgets('does not contact UFMG before the next scheduled check', (
    tester,
  ) async {
    final gateway = _UFMGGateway();
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: gateway,
          ufmgSyncSchedule: _FakeUFMGSyncSchedule(due: false),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(gateway.statusCalls, 0);
    expect(gateway.syncCalls, 0);
  });

  testWidgets('warns when an automatic synchronization needs reconnection', (
    tester,
  ) async {
    final gateway = _UFMGGateway(
      status: const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: true,
      ),
    );
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: gateway,
          ufmgSyncSchedule: _FakeUFMGSyncSchedule(due: true),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Reconecte à UFMG para atualizar'),
      findsOneWidget,
    );
    expect(gateway.syncCalls, 0);
    await tester.tap(find.byKey(const Key('nav-settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Conta acadêmica UFMG'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('ufmg-username')), 'student');
    await tester.enterText(
      find.byKey(const Key('ufmg-password')),
      'test-password',
    );
    await tester.tap(find.byKey(const Key('ufmg-connect')));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('Conta acadêmica UFMG'))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('nav-home')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ufmg-sync-notice')), findsNothing);
  });

  testWidgets('renews an expired UFMG session with the saved password', (
    tester,
  ) async {
    final previous = ufmgCredentialVault;
    addTearDown(() => ufmgCredentialVault = previous);
    ufmgCredentialVault = _SavedVault();
    final gateway = _UFMGGateway(
      status: const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: true,
      ),
    );
    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: logger,
          onSignOut: () async {},
          ufmgSessionGateway: gateway,
          ufmgSyncSchedule: _FakeUFMGSyncSchedule(due: true),
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(gateway.syncCalls, 1);
    expect(logger.events, contains('ufmg_silent_reconnect_finished'));
    expect(find.byKey(const Key('ufmg-sync-notice')), findsNothing);
  });

  testWidgets('renews an expired session before automatic academic sync', (
    tester,
  ) async {
    final previous = ufmgCredentialVault;
    addTearDown(() => ufmgCredentialVault = previous);
    ufmgCredentialVault = _SavedVault();
    final gateway = _ProgressUFMGGateway(
      connected: false,
      reauthenticationRequired: true,
    );
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: CoursePage(
          repository: _FakeCourseRepository(),
          meetingRepository: _FakeMeetingRepository(),
          sessionRepository: _FakeSessionRepository(),
          user: user,
          logger: _RecordingAppLogger(),
          onSignOut: () async {},
          ufmgSessionGateway: gateway,
          academicSyncSchedule: _FakeUFMGSyncSchedule(due: true),
          now: () => now,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(gateway.progress.calls, 1);
    gateway.progress.response.complete(syncResult(partial: false));
    await tester.pumpAndSettle();
    expect(find.textContaining('Reconecte à UFMG'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await gateway.progress.updates.close();
  });

  testWidgets('keeps local data available when automatic sync fails', (
    tester,
  ) async {
    final failures = <(Object, String)>[
      (
        const PythonBackendException(
          PythonBackendError.ufmgReauthenticationRequired,
        ),
        'Reconecte à UFMG para atualizar',
      ),
      (
        StateError('temporary outage'),
        'Não foi possível sincronizar com a UFMG agora',
      ),
    ];

    for (final failure in failures) {
      final gateway = _UFMGGateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
        syncError: failure.$1,
      );
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            ufmgSessionGateway: gateway,
            ufmgSyncSchedule: _FakeUFMGSyncSchedule(due: true),
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining(failure.$2), findsOneWidget);
      expect(
        find.text('Não foi possível carregar suas disciplinas.'),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'guided alarm permission invokes the existing native bridge then rechecks',
    (tester) async {
      final permissions = experience.ExperiencePermissions();
      permissions.flags['exact_alarms'] = false;
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(FirstCheckpointGateway.channel, (
            call,
          ) async {
            calls.add(call.method);
            if (call.method == 'request_alarm_permission') {
              permissions.flags['exact_alarms'] = true;
            }
            return [];
          });
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            repository: _FakeCourseRepository(),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            attendancePermissions: permissions,
            now: () => now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-settings')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Presença nas aulas'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('attendance-setup-continue')));
      await tester.pumpAndSettle();
      expect(calls, contains('request_alarm_permission'));
      expect(find.text('Tudo pronto'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
  for (final failure in [false, true]) {
    testWidgets(
      'result notification opens the owned lesson and reports navigation stage failure=$failure',
      (tester) async {
        final h = experience.ExperienceHarness();
        addTearDown(h.dispose);
        final course = experience.experienceCourse;
        final session = experience.experienceSession();
        h.reports = [
          experience.experienceReceipt(session),
          {
            ...experience.experienceReceipt(session),
            'moment': 'second',
            'delivery_updated_at_ms':
                experience.experienceNow.millisecondsSinceEpoch,
          },
        ];
        final events = StreamController<Map<String, Object?>>.broadcast();
        addTearDown(events.close);
        final repo = _FakeSessionRepository({
          course.id: [session],
        });
        final log = _RecordingAppLogger();
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              user: const AuthUser(id: 'owner', email: 'x@ufmg.br'),
              logger: log,
              onSignOut: () async {},
              repository: _FakeCourseRepository(courses: [course]),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: repo,
              attendanceExperience: h.controller,
              checkpointDeliveryUpdates: events.stream,
              now: () => experience.experienceNow,
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (failure) repo.listError = StateError('sessions unavailable');
        events.add({
          'action': 'open_checkpoints',
          'account_id': 'owner',
          'open_revision': 1,
        });
        await tester.pumpAndSettle();
        if (failure) {
          expect(
            log.errorContexts,
            contains('checkpoint_notification_navigation'),
          );
          expect(find.text('Selecionada pelo alerta'), findsNothing);
        } else {
          expect(find.text('Selecionada pelo alerta'), findsOneWidget);
          expect(find.textContaining('Início: no campus'), findsOneWidget);
          expect(log.events, contains('checkpoint_result_opened'));
          await tester.pageBack();
          await tester.pumpAndSettle();
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'permission completion and campus edits reconcile existing automation without technical screens',
    (tester) async {
      final h = experience.ExperienceHarness();
      addTearDown(h.dispose);
      h.permissions.flags['foreground_location'] = false;
      final scheduler = Harness();
      final course = experience.experienceCourse;
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            user: const AuthUser(id: 'owner', email: 'x@ufmg.br'),
            logger: h.logger,
            onSignOut: () async {},
            repository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            overviewReadsEnabled: true,
            overviewRepository: _FakeOverviewRepository(
              AcademicOverviewSnapshot(
                courses: [course],
                sessionsByCourse: {course.id: []},
              ),
            ),
            automaticCheckpointScheduler: scheduler.scheduler,
            attendanceExperience: h.controller,
            now: () => experience.experienceNow,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('attendance-setup-reminder')),
        findsOneWidget,
      );
      await tester.tap(find.text('Concluir'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('attendance-setup-continue')));
      await tester.pumpAndSettle();
      expect(find.text('Tudo pronto'), findsOneWidget);
      await tester.tap(find.text('Concluir'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('attendance-setup-reminder')), findsNothing);
      await tester.tap(find.byKey(const Key('nav-settings')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Local das aulas'));
      await tester.tap(find.text('Local das aulas'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Campus Pampulha'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'revoked requirements and schedule edits re-plan reminders right away',
    (tester) async {
      final h = experience.ExperienceHarness();
      addTearDown(h.dispose);
      final scheduler = Harness();
      final course = experience.experienceCourse;
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            user: const AuthUser(id: 'owner', email: 'x@ufmg.br'),
            logger: h.logger,
            onSignOut: () async {},
            repository: _FakeCourseRepository(courses: [course]),
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            overviewReadsEnabled: true,
            overviewRepository: _FakeOverviewRepository(
              AcademicOverviewSnapshot(
                courses: [course],
                sessionsByCourse: {course.id: []},
              ),
            ),
            automaticCheckpointScheduler: scheduler.scheduler,
            attendanceExperience: h.controller,
            now: () => experience.experienceNow,
          ),
        ),
      );
      await tester.pumpAndSettle();
      List<Object?> triggers() => [
        for (final e in scheduler.logger.events)
          if (e.$1 == 'automatic_checkpoint_reconcile_started')
            e.$2!['trigger'],
      ];
      expect(triggers(), contains('overview_loaded'));
      var seen = triggers().length;
      // Ready -> not ready: the plan runs again and is blocked, not stale.
      h.permissions.flags['exact_alarms'] = false;
      scheduler.permissions.flags['exact_alarms'] = false;
      unawaited(h.controller.refresh());
      await tester.pumpAndSettle();
      expect(triggers().skip(seen), ['configuration_changed']);
      expect(
        scheduler.logger.events.where(
          (e) =>
              e.$1 == 'automatic_checkpoint_reconcile_blocked' &&
              e.$2!['trigger'] == 'configuration_changed' &&
              e.$2!['reason'] == 'exact_alarm_permission_required',
        ),
        hasLength(1),
      );
      expect(h.controller.instruction, contains('alarmes'));
      // An unreadable status is not a revocation and never re-plans.
      seen = triggers().length;
      h.permissions.readError = StateError('permissions unreadable');
      unawaited(h.controller.refresh());
      await tester.pumpAndSettle();
      expect(triggers().length, seen);
      h.permissions.readError = null;
      await tester.tap(find.byKey(Key('course-card-${course.id}')));
      await tester.pumpAndSettle();
      seen = triggers().length;
      tester
          .widget<CourseHubPage>(find.byType(CourseHubPage))
          .onScheduleChanged!();
      await tester.pumpAndSettle();
      expect(triggers().skip(seen), ['schedule_changed']);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'preserves the form as a draft when the registration write is refused',
    (tester) async {
      final repository = _FakeCourseRepository()
        ..saveError = FirebaseException(
          plugin: 'cloud_firestore',
          code: 'permission-denied',
        );
      final gateway = _DraftUFMGGateway();
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _appWithGateway(repository, user, now, gateway, logger),
      );
      await tester.pumpAndSettle();
      await _fillNewCourse(tester);
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();

      expect(find.textContaining('rascunho foi guardado'), findsOneWidget);
      expect(find.textContaining('Código: permission-denied'), findsOneWidget);
      expect(gateway.savedDrafts, hasLength(1));
      final draft = gateway.savedDrafts.single;
      expect(draft.courseId, 'course-1');
      expect(draft.courseCode, 'DCC203');
      expect(draft.sessionId, 'course-create');
      expect(draft.lastError, 'permission-denied');
      expect(draft.formData['code'], 'DCC203');
      expect(draft.formData['name'], 'POO');
      expect(draft.formData['modality'], 'in_person');
      expect(draft.formData['attendance_policy'], 'required');
      expect(logger.events, contains('course_draft_saved'));
    },
  );

  testWidgets(
    'create reports a friendly message when the backend rejects a duplicate code',
    (tester) async {
      final repository = _FakeCourseRepository()
        ..saveError = const PythonBackendException(
          PythonBackendError.duplicateCourse,
        );
      final gateway = _DraftUFMGGateway();
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _appWithGateway(repository, user, now, gateway, logger),
      );
      await tester.pumpAndSettle();
      await _fillNewCourse(tester);
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();

      expect(
        find.text('Já existe uma disciplina com esse código.'),
        findsOneWidget,
      );
      expect(find.textContaining('Código:'), findsNothing);
      expect(find.textContaining('invalidResponse'), findsNothing);
      expect(gateway.savedDrafts, hasLength(1));
      expect(gateway.savedDrafts.single.lastError, 'duplicateCourse');
      expect(logger.events, contains('course_draft_saved'));
    },
  );

  testWidgets(
    'edit reports the friendly duplicate-code message without an error suffix',
    (tester) async {
      final repo = _FakeCourseRepository(
        courses: [
          CourseRecord(
            id: 'course-1',
            code: 'DCC203',
            name: 'Programação Orientada a Objetos',
            workload: 60,
            term: '2026-2',
            createdAt: now,
            updatedAt: now,
          ),
        ],
      );
      await tester.pumpWidget(_app(repo, user, now));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('course-card-course-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('course-hub-edit-name')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('course-code')), 'DCC999');
      repo.saveError = const PythonBackendException(
        PythonBackendError.duplicateCourse,
      );
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();

      expect(
        find.text('Já existe uma disciplina com esse código.'),
        findsOneWidget,
      );
      expect(find.textContaining('Código:'), findsNothing);
      expect(find.textContaining('invalidResponse'), findsNothing);
    },
  );

  group('Moodle grades in the course hub', () {
    Future<void> pumpHub(
      WidgetTester tester,
      CourseGradeRepository? grades, {
      BackendUFMGSessionGateway? gateway,
      StudyPlanSource? studyPlan,
    }) async {
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: _hubPage(
            _hubCourse(now),
            now,
            grades: grades,
            gateway: gateway,
            studyPlan: studyPlan,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('shows the Moodle total with source and capture time', (
      tester,
    ) async {
      final grades = _Grades(_gradeSnapshot());
      await pumpHub(tester, grades);
      expect(grades.requested, ['course-1']);
      expect(find.text('Notas'), findsOneWidget);
      expect(find.text('Notas no Moodle'), findsNothing);
      expect(find.text('Parcial no Moodle: 8,50'), findsOneWidget);
      expect(find.byKey(const Key('course-hub-grade-siga')), findsNothing);
      expect(find.text('Moodle · atualizado em 21/09 11:13'), findsOneWidget);
      expect(
        find.byKey(const Key('course-hub-grade-items-captured')),
        findsNothing,
      );
    });

    testWidgets('an unpublished total is never shown as zero', (tester) async {
      await pumpHub(
        tester,
        _Grades(
          _gradeSnapshot(
            totals: const [
              MoodleGradeTotal(
                moodleCourseId: 101,
                origin: 'canonical',
                grade: null,
              ),
            ],
          ),
        ),
      );
      expect(find.textContaining('Parcial no Moodle'), findsNothing);
      expect(find.textContaining('Sem nota publicada'), findsNothing);
      expect(find.text('Nenhuma nota publicada ainda'), findsOneWidget);
      expect(find.textContaining('0,0'), findsNothing);
    });

    testWidgets(
      'metaturmas keep one labeled line each and items open by Moodle id',
      (tester) async {
        final gateway = _WorkspaceGateway();
        await pumpHub(
          tester,
          _Grades(
            _gradeSnapshot(
              totals: const [
                MoodleGradeTotal(
                  moodleCourseId: 101,
                  origin: 'canonical',
                  grade: '8,50',
                ),
                MoodleGradeTotal(
                  moodleCourseId: 301,
                  origin: 'metaturma',
                  grade: null,
                ),
              ],
              itemsCapturedAt: DateTime.utc(2026, 9, 20, 10),
              courses: [
                MoodleCourseGradeItems(
                  moodleCourseId: 101,
                  origin: 'canonical',
                  items: [
                    const MoodleGradeItem(id: 1, type: 'course', grade: '8,50'),
                    MoodleGradeItem(
                      id: 7,
                      type: 'mod',
                      module: 'assign',
                      cmid: 900,
                      name: 'Lista 1',
                      grade: '8,00',
                      range: '0,00–10,00',
                      percentage: '80,00 %',
                      feedback: 'Bom trabalho',
                      gradedAt: DateTime.utc(2026, 9, 10),
                    ),
                    const MoodleGradeItem(
                      id: 8,
                      type: 'mod',
                      module: 'forum',
                      cmid: 901,
                    ),
                  ],
                ),
              ],
            ),
          ),
          gateway: gateway,
        );
        expect(find.text('Parcial no Moodle (turma): 8,50'), findsOneWidget);
        // An empty metaturma total with no items is not listed at all.
        expect(find.textContaining('metaturma'), findsNothing);
        expect(find.textContaining('Sem nota publicada'), findsNothing);
        expect(find.text('Lista 1'), findsOneWidget);
        expect(find.text('Intervalo 0,00–10,00 · 80,00 %'), findsOneWidget);
        expect(find.text('Comentário: Bom trabalho'), findsOneWidget);
        // Ungraded items are folded into one line until expanded.
        expect(find.text('Item de nota'), findsNothing);
        expect(find.text('1 atividade ainda sem nota'), findsOneWidget);
        await tester.ensureVisible(
          find.byKey(const Key('course-hub-grade-pending-101')),
        );
        await tester.tap(find.text('1 atividade ainda sem nota'));
        await tester.pumpAndSettle();
        expect(find.text('Item de nota'), findsOneWidget);
        expect(find.text('Sem nota publicada'), findsOneWidget);
        expect(
          find.text('Itens do Moodle · atualizados em 20/09 07:00'),
          findsOneWidget,
        );
        // The forum item is not a workspace activity: it does not navigate.
        await tester.tap(find.byKey(const Key('course-hub-grade-item-8')));
        await tester.pumpAndSettle();
        expect(find.byType(CourseWorkspacePage), findsNothing);
        await tester.ensureVisible(
          find.byKey(const Key('course-hub-grade-item-7')),
        );
        await tester.tap(find.byKey(const Key('course-hub-grade-item-7')));
        await tester.pumpAndSettle();
        final page = tester.widget<CourseWorkspacePage>(
          find.byType(CourseWorkspacePage),
        );
        expect(page.focusActivityId, '900');
      },
    );

    testWidgets('no snapshot, a failed read or another term show nothing', (
      tester,
    ) async {
      for (final grades in <CourseGradeRepository?>[
        null,
        _Grades(null),
        _Grades(Exception('offline')),
        _Grades(_gradeSnapshot(term: '2026-1')),
      ]) {
        await pumpHub(tester, grades);
        expect(find.byKey(const Key('course-hub-grades')), findsNothing);
        expect(find.textContaining('Moodle'), findsNothing);
      }
    });

    testWidgets('graded items show even when the total is unpublished', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(
          _gradeSnapshot(
            totals: const [
              MoodleGradeTotal(
                moodleCourseId: 101,
                origin: 'canonical',
                grade: null,
              ),
            ],
            courses: [
              MoodleCourseGradeItems(
                moodleCourseId: 101,
                origin: 'canonical',
                items: const [
                  MoodleGradeItem(id: 1, type: 'course'),
                  MoodleGradeItem(
                    id: 7,
                    type: 'mod',
                    name: 'Lista 1',
                    grade: '8,00',
                  ),
                ],
              ),
            ],
          ),
        ),
      );
      expect(find.text('Atividades no Moodle'), findsOneWidget);
      expect(find.text('Lista 1'), findsOneWidget);
      expect(find.byKey(const Key('course-hub-grades-empty')), findsNothing);
      expect(find.textContaining('Parcial no Moodle'), findsNothing);
    });

    testWidgets('SIGA final grade replaces the Moodle partial total', (
      tester,
    ) async {
      final reader = _StudyPlanReader(
        _sigaPlan(grade: '85,0', attendance: 'S', status: 'APROVADA'),
      );
      await pumpHub(
        tester,
        _Grades(
          _gradeSnapshot(
            courses: [
              MoodleCourseGradeItems(
                moodleCourseId: 101,
                origin: 'canonical',
                items: const [
                  MoodleGradeItem(id: 1, type: 'course', grade: '8,50'),
                  MoodleGradeItem(
                    id: 7,
                    type: 'mod',
                    name: 'Lista 1',
                    grade: '8,00',
                  ),
                  MoodleGradeItem(id: 8, type: 'mod', name: 'Lista 2'),
                  MoodleGradeItem(id: 9, type: 'mod', name: 'Lista 3'),
                ],
              ),
            ],
          ),
        ),
        studyPlan: StudyPlanSource(reader),
      );
      expect(find.text('Notas'), findsOneWidget);
      expect(find.text('Resultado no SIGA: 85,0'), findsOneWidget);
      expect(find.text('Frequência suficiente · Aprovada'), findsOneWidget);
      expect(find.text('SIGA · atualizado em 01/12 12:00'), findsOneWidget);
      // Never two "final" numbers: the Moodle total is hidden.
      expect(find.textContaining('Parcial no Moodle'), findsNothing);
      expect(find.text('8,50'), findsNothing);
      expect(find.text('Atividades no Moodle'), findsOneWidget);
      expect(find.text('Lista 1'), findsOneWidget);
      expect(find.text('2 atividades ainda sem nota'), findsOneWidget);
      expect(find.text('Lista 2'), findsNothing);
      expect(find.text('Moodle · atualizado em 21/09 11:13'), findsOneWidget);
    });

    testWidgets('SIGA status without a grade keeps the Moodle partial', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(_gradeSnapshot()),
        studyPlan: StudyPlanSource(
          _StudyPlanReader(
            _sigaPlan(grade: null, attendance: null, status: 'TRANCADA'),
          ),
        ),
      );
      expect(find.text('Resultado no SIGA: Trancada'), findsOneWidget);
      expect(
        find.byKey(const Key('course-hub-grade-siga-details')),
        findsNothing,
      );
      expect(find.text('Parcial no Moodle: 8,50'), findsOneWidget);
    });

    testWidgets('SIGA alone shows the card without Moodle grades', (
      tester,
    ) async {
      await pumpHub(
        tester,
        null,
        studyPlan: StudyPlanSource(
          _StudyPlanReader(
            _sigaPlan(
              code: ' dcc 203 ',
              grade: '40,0',
              attendance: 'I',
              status: 'REPROVADA POR FREQUÊNCIA',
            ),
          ),
        ),
      );
      expect(find.text('Resultado no SIGA: 40,0'), findsOneWidget);
      expect(
        find.text('Frequência insuficiente · Reprovada por frequência'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('course-hub-grades-captured')), findsNothing);
      expect(find.byKey(const Key('course-hub-grades-empty')), findsNothing);
    });

    testWidgets('a course still running in SIGA shows Moodle only', (
      tester,
    ) async {
      for (final plan in <Map<String, Object?>?>[
        _sigaPlan(grade: null, attendance: null, status: 'EM CURSO'),
        _sigaPlan(grade: null, attendance: null, status: 'A CURSAR'),
        _sigaPlan(grade: null, attendance: null, status: null),
        _sigaPlan(term: '2026-1'),
        _sigaPlan(code: 'DCC204'),
        null,
      ]) {
        await pumpHub(
          tester,
          _Grades(_gradeSnapshot()),
          studyPlan: StudyPlanSource(_StudyPlanReader(plan)),
        );
        expect(find.byKey(const Key('course-hub-grade-siga')), findsNothing);
        expect(find.text('Parcial no Moodle: 8,50'), findsOneWidget);
      }
    });

    testWidgets('an unreadable study plan never hides Moodle grades', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(_gradeSnapshot()),
        studyPlan: StudyPlanSource(
          _StudyPlanReader(const {'schemaVersion': 9}),
        ),
      );
      expect(find.byKey(const Key('course-hub-grade-siga')), findsNothing);
      expect(find.text('Parcial no Moodle: 8,50'), findsOneWidget);
    });

    testWidgets('metaturma items keep their origin label once each', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(
          _gradeSnapshot(
            totals: const [
              MoodleGradeTotal(
                moodleCourseId: 101,
                origin: 'canonical',
                grade: null,
              ),
              MoodleGradeTotal(
                moodleCourseId: 301,
                origin: 'metaturma',
                grade: '7,00',
              ),
            ],
            courses: [
              MoodleCourseGradeItems(
                moodleCourseId: 101,
                origin: 'canonical',
                items: const [
                  MoodleGradeItem(id: 7, type: 'mod', name: 'Lista 1'),
                ],
              ),
              MoodleCourseGradeItems(
                moodleCourseId: 301,
                origin: 'metaturma',
                items: const [
                  MoodleGradeItem(
                    id: 7,
                    type: 'mod',
                    name: 'Lista 1',
                    grade: '9,00',
                  ),
                ],
              ),
            ],
          ),
        ),
      );
      expect(find.text('Atividades no Moodle (turma)'), findsOneWidget);
      expect(find.text('Parcial no Moodle (metaturma): 7,00'), findsOneWidget);
      expect(find.text('1 atividade ainda sem nota'), findsOneWidget);
      // The same Moodle item id is listed once only.
      expect(find.text('Lista 1'), findsNothing);
      await tester.tap(find.text('1 atividade ainda sem nota'));
      await tester.pumpAndSettle();
      expect(find.text('Lista 1'), findsOneWidget);
      await tester.tap(find.text('1 atividade ainda sem nota'));
      await tester.pumpAndSettle();
      expect(find.text('Lista 1'), findsNothing);
    });
  });

  group('Diário grades in the course hub', () {
    Future<void> pumpHub(
      WidgetTester tester,
      CourseGradeRepository? grades, {
      StudyPlanSource? studyPlan,
    }) async {
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: _hubPage(
            _hubCourse(now),
            now,
            grades: grades,
            studyPlan: studyPlan,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('shows the per-assessment breakdown as an official source', (
      tester,
    ) async {
      await pumpHub(tester, _Grades(null, diario: _diarioSnapshot()));
      expect(find.text('Notas'), findsOneWidget);
      expect(find.text('Avaliações (Diário)'), findsOneWidget);
      expect(find.text('Prova 1: 85/100 · peso 2 · 20/11'), findsOneWidget);
      // 8,5 shows a comma decimal and no trailing zero.
      expect(find.text('Trabalho: 8,5/10'), findsOneWidget);
      expect(find.text('2 avaliações sem nota ainda'), findsOneWidget);
      expect(find.text('Situação no Diário: APROVADO'), findsOneWidget);
      // Absences shown as a share of the workload, never labeled attendance.
      expect(
        find.text('Diário: 4 faltas · 25,0% da carga horária (limite 25%)'),
        findsOneWidget,
      );
      // The Diário absence ratio is never mislabeled as attendance.
      expect(find.textContaining('Frequência (Diário)'), findsNothing);
      expect(
        find.byKey(const Key('course-hub-grade-diario-frequencia')),
        findsNothing,
      );
      expect(find.text('Diário · atualizado em 21/09 11:13'), findsOneWidget);
      expect(find.byKey(const Key('course-hub-grade-siga')), findsNothing);
      expect(find.byKey(const Key('course-hub-grades-empty')), findsNothing);
    });

    testWidgets('keeps the SIGA final result alongside the Diário breakdown', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(null, diario: _diarioSnapshot()),
        studyPlan: StudyPlanSource(
          _StudyPlanReader(
            _sigaPlan(grade: '85,0', attendance: 'S', status: 'APROVADA'),
          ),
        ),
      );
      // The official final result and the per-assessment breakdown coexist.
      expect(find.text('Resultado no SIGA: 85,0'), findsOneWidget);
      expect(find.text('Avaliações (Diário)'), findsOneWidget);
    });

    testWidgets('makes the Diário primary and labels Moodle secondary', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(_gradeSnapshot(), diario: _diarioSnapshot()),
      );
      expect(find.text('Avaliações (Diário)'), findsOneWidget);
      expect(
        find.byKey(const Key('course-hub-grade-moodle-heading')),
        findsOneWidget,
      );
      expect(find.text('Parcial no Moodle: 8,50'), findsOneWidget);
      // The two sources are never merged into one figure.
      expect(find.textContaining('média'), findsNothing);
    });

    testWidgets('an empty Diário still shows the card without faking a grade', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(
          null,
          diario: _diarioSnapshot(
            assessments: const [],
            situationDescription: null,
            situationCode: null,
            totalFaltas: null,
            absenceFraction: null,
          ),
        ),
      );
      expect(find.text('Notas'), findsOneWidget);
      expect(
        find.byKey(const Key('course-hub-grade-diario-heading')),
        findsNothing,
      );
      expect(find.text('Nenhuma nota publicada ainda'), findsOneWidget);
      expect(find.text('Diário · atualizado em 21/09 11:13'), findsOneWidget);
    });

    testWidgets(
      'a Diário with no assessments still shows the Moodle grade (EPD117)',
      (tester) async {
        // Live case: EPD117/ESA019 return only a final situation and 0 faltas,
        // with no assessments; EPD117 also has a graded Moodle item.
        await pumpHub(
          tester,
          _Grades(
            _gradeSnapshot(),
            diario: _diarioSnapshot(
              assessments: const [],
              situationCode: null,
              situationDescription: 'SEM RESULTADO LANCADO',
              totalFaltas: 0,
              absenceFraction: 0,
            ),
          ),
        );
        // Moodle still renders, clearly labeled, and the card is not broken.
        expect(find.text('Parcial no Moodle: 8,50'), findsOneWidget);
        expect(
          find.byKey(const Key('course-hub-grade-moodle-heading')),
          findsOneWidget,
        );
        expect(
          find.text('Situação no Diário: SEM RESULTADO LANCADO'),
          findsOneWidget,
        );
        expect(
          find.text('Diário: 0 faltas · 0,0% da carga horária (limite 25%)'),
          findsOneWidget,
        );
        // No per-assessment breakdown heading, and never an empty-state.
        expect(
          find.byKey(const Key('course-hub-grade-diario-heading')),
          findsNothing,
        );
        expect(find.byKey(const Key('course-hub-grades-empty')), findsNothing);
      },
    );

    testWidgets('summarizes a single ungraded assessment and a bare line', (
      tester,
    ) async {
      await pumpHub(
        tester,
        _Grades(
          null,
          diario: _diarioSnapshot(
            assessments: [
              const DiarioAssessment(name: 'Única', grade: 7, isPublic: true),
              const DiarioAssessment(
                name: 'Final',
                grade: null,
                isPublic: true,
              ),
            ],
            situationCode: '1',
            situationDescription: null,
            totalFaltas: 1,
            absenceFraction: null,
          ),
        ),
      );
      // No max value/weight/date -> just name and grade.
      expect(find.text('Única: 7'), findsOneWidget);
      expect(find.text('1 avaliação sem nota ainda'), findsOneWidget);
      // Falls back to the situation code when there is no description.
      expect(find.text('Situação no Diário: 1'), findsOneWidget);
      // With no absence fraction, only the falta count is shown.
      expect(find.text('Diário: 1 falta'), findsOneWidget);
    });

    testWidgets('ignores a Diário snapshot from another term', (tester) async {
      await pumpHub(
        tester,
        _Grades(null, diario: _diarioSnapshot(term: '2026-1')),
      );
      expect(find.text('Notas'), findsNothing);
    });

    testWidgets('hides the breakdown when the read fails offline', (
      tester,
    ) async {
      await pumpHub(tester, _Grades(null, diario: Exception('offline')));
      expect(find.text('Notas'), findsNothing);
    });
  });

  group('Moodle notices in the course hub', () {
    Future<void> pumpHub(
      WidgetTester tester,
      CourseNoticeRepository? notices, {
      Future<bool> Function(Uri uri)? openExternalUri,
    }) async {
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: _hubPage(
            _hubCourse(now),
            now,
            notices: notices,
            openExternalUri: openExternalUri,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tapVisible(WidgetTester tester, Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    testWidgets('shows pinned and labeled notices that open in Moodle', (
      tester,
    ) async {
      final opened = <Uri>[];
      final notices = _Notices(
        _noticeSnapshot([
          _notice(5, pinned: true, hasAttachment: true),
          _notice(3, origin: 'metaturma', subject: null, author: null),
        ]),
      );
      await pumpHub(
        tester,
        notices,
        openExternalUri: (uri) async {
          opened.add(uri);
          return true;
        },
      );

      expect(notices.requested, ['course-1']);
      expect(find.text('Avisos'), findsOneWidget);
      expect(find.text('Fixado'), findsOneWidget);
      expect(find.text('Prova remarcada'), findsOneWidget);
      expect(
        find.text('Professora Ana · 20/09 10:30 · com anexo'),
        findsOneWidget,
      );
      expect(find.text('Aviso sem assunto'), findsOneWidget);
      expect(find.text('20/09 10:30 · metaturma'), findsOneWidget);
      expect(find.text('Olá, turma'), findsNWidgets(2));
      expect(find.text('Moodle · atualizado em 21/09 11:13'), findsOneWidget);
      expect(find.text('Mostrar mais'), findsNothing);
      expect(find.byKey(const Key('course-hub-notices-toggle')), findsNothing);

      await tapVisible(
        tester,
        find.byKey(const Key('course-hub-notice-open-3')),
      );
      expect(opened, [
        Uri.parse('https://virtual.ufmg.br/20262/mod/forum/discuss.php?d=3'),
      ]);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('long texts expand and long lists show every notice', (
      tester,
    ) async {
      final long = 'Conteúdo do aviso ' * 20;
      await pumpHub(
        tester,
        _Notices(
          _noticeSnapshot([
            _notice(9, text: long),
            for (var index = 8; index > 2; index--) _notice(index, text: ''),
          ]),
        ),
      );

      expect(find.text('Mostrar todos os 7 avisos'), findsOneWidget);
      expect(find.byKey(const Key('course-hub-notice-101-3')), findsNothing);
      Text body() => tester.widget<Text>(find.text(long));
      expect(body().maxLines, 3);
      await tapVisible(tester, find.text('Mostrar mais'));
      expect(body().maxLines, isNull);
      await tapVisible(tester, find.text('Mostrar menos'));
      expect(body().maxLines, 3);

      await tapVisible(tester, find.text('Mostrar todos os 7 avisos'));
      expect(find.byKey(const Key('course-hub-notice-101-3')), findsOneWidget);
      await tapVisible(tester, find.text('Mostrar menos avisos'));
      expect(find.byKey(const Key('course-hub-notice-101-3')), findsNothing);
    });

    testWidgets('an empty snapshot says no notice was published', (
      tester,
    ) async {
      await pumpHub(tester, _Notices(_noticeSnapshot(const [])));
      expect(find.text('Nenhum aviso publicado no Moodle'), findsOneWidget);
      expect(find.text('Moodle · atualizado em 21/09 11:13'), findsOneWidget);
    });

    testWidgets('a notice that cannot be opened is explained', (tester) async {
      for (final launcher in <Future<bool> Function(Uri)>[
        (_) async => false,
        (_) async => throw StateError('no browser'),
      ]) {
        await pumpHub(
          tester,
          _Notices(_noticeSnapshot([_notice(5)])),
          openExternalUri: launcher,
        );
        await tapVisible(
          tester,
          find.byKey(const Key('course-hub-notice-open-5')),
        );
        expect(
          find.text('Não foi possível abrir o aviso no Moodle.'),
          findsOneWidget,
        );
        ScaffoldMessenger.of(
          tester.element(find.byType(CourseHubPage)),
        ).removeCurrentSnackBar();
        await tester.pumpAndSettle();
      }
    });

    testWidgets('uses the platform launcher by default', (tester) async {
      const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(launcherChannel, (call) async {
            calls.add(call);
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(launcherChannel, null),
      );
      await pumpHub(tester, _Notices(_noticeSnapshot([_notice(5)])));
      await tapVisible(
        tester,
        find.byKey(const Key('course-hub-notice-open-5')),
      );
      expect(
        calls.map((call) => (call.arguments as Map)['url']),
        contains('https://virtual.ufmg.br/20262/mod/forum/discuss.php?d=5'),
      );
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('no snapshot, a failed read or another term show nothing', (
      tester,
    ) async {
      for (final notices in <CourseNoticeRepository?>[
        null,
        _Notices(null),
        _Notices(Exception('offline')),
        _Notices(_noticeSnapshot([_notice(5)], term: '2026-1')),
      ]) {
        await pumpHub(tester, notices);
        expect(find.byKey(const Key('course-hub-notices')), findsNothing);
        expect(find.text('Avisos'), findsNothing);
      }
    });
  });

  testWidgets('hub renders a single back button', (tester) async {
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: _hubPage(_hubCourse(now), now),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-back')), findsOneWidget);
    expect(find.byTooltip('Voltar'), findsOneWidget);
  });

  testWidgets('escape closes the course hub', (tester) async {
    final course = _hubCourse(now);
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                key: const Key('open-hub'),
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => _hubPage(course, now),
                  ),
                ),
                child: const Text('Abrir disciplina'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('open-hub')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-section-grid')), findsOneWidget);
    Focus.of(tester.element(find.byIcon(Icons.arrow_back))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('course-hub-section-grid')), findsNothing);
    expect(find.byKey(const Key('open-hub')), findsOneWidget);
  });

  testWidgets('no-attendance course explains the policy with tooltips', (
    tester,
  ) async {
    await tester.pumpWidget(
      _NavigationApp(
        builder: (context, child) => AcademicSyncHost(child: child!),
        home: _hubPage(
          _hubCourse(now, policy: CourseAttendancePolicy.noCall),
          now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Sem chamada'), findsOneWidget);
    expect(find.byKey(const Key('course-hub-no-call-tooltip')), findsOneWidget);
    expect(
      find.byKey(const Key('course-hub-no-attendance-tooltip')),
      findsOneWidget,
    );
  });

  testWidgets(
    'materials panel offers a retry when the catalog load times out',
    (tester) async {
      final gateway = _UFMGGateway()
        ..pendingCatalog = Completer<PythonMoodleContentDiscovery>().future;
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: _hubPage(
            _hubCourse(now),
            now,
            gateway: gateway,
            materialsLoadTimeout: const Duration(milliseconds: 50),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(
        find.text('Não foi possível atualizar os materiais.'),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('course-hub-retry-materials')),
        findsOneWidget,
      );
    },
  );

  testWidgets('restores the saved draft when reopening the create editor', (
    tester,
  ) async {
    final gateway = _DraftUFMGGateway()
      ..drafts.add(
        const PythonRegistrationDraft(
          id: 'draft-1',
          courseId: 'course-1',
          courseCode: 'DCC204',
          sessionId: 'course-create',
          formData: {
            'code': 'DCC204',
            'name': 'Algoritmos',
            'nickname': 'Algos',
            'term': '2026-2',
            'modality': 'online',
            'attendance_policy': 'no_call',
          },
          lastError: 'permission-denied',
          attemptCount: 2,
        ),
      )
      ..drafts.add(
        const PythonRegistrationDraft(
          id: 'draft-other',
          courseId: 'course-2',
          courseCode: 'MAT001',
          sessionId: 'other-session',
          formData: {'code': 'MAT001', 'name': 'Cálculo'},
          attemptCount: 1,
        ),
      );
    await tester.pumpWidget(
      _appWithGateway(
        _FakeCourseRepository(),
        user,
        now,
        gateway,
        _RecordingAppLogger(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();
    // 55.33: no modo criar, apelido fica em "Opções avançadas".
    await tester.tap(find.text('Opções avançadas'));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('course-code')))
          .controller!
          .text,
      'DCC204',
    );
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('course-name')))
          .controller!
          .text,
      'Algoritmos',
    );
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('course-nickname')))
          .controller!
          .text,
      'Algos',
    );
  });

  testWidgets(
    'clears only course-create drafts after a confirmed registration',
    (tester) async {
      final gateway = _DraftUFMGGateway()
        ..drafts.add(
          const PythonRegistrationDraft(
            id: 'draft-1',
            courseId: 'course-1',
            courseCode: 'DCC203',
            sessionId: 'course-create',
            formData: {'code': 'DCC203'},
            attemptCount: 1,
          ),
        )
        ..drafts.add(
          const PythonRegistrationDraft(
            id: 'draft-other',
            courseId: 'course-2',
            courseCode: 'MAT001',
            sessionId: 'other-session',
            formData: {'code': 'MAT001'},
            attemptCount: 1,
          ),
        );
      await tester.pumpWidget(
        _appWithGateway(
          _FakeCourseRepository(),
          user,
          now,
          gateway,
          _RecordingAppLogger(),
        ),
      );
      await tester.pumpAndSettle();
      await _fillNewCourse(tester);
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();

      expect(gateway.deletedDraftIds, ['draft-1']);
      expect(gateway.drafts.map((draft) => draft.id), ['draft-other']);
      expect(find.text('DCC203'), findsOneWidget);
    },
  );

  testWidgets(
    'opens the create editor without prefill when drafts cannot be listed',
    (tester) async {
      final gateway = _DraftUFMGGateway()..listError = StateError('offline');
      final logger = _RecordingAppLogger();
      await tester.pumpWidget(
        _appWithGateway(_FakeCourseRepository(), user, now, gateway, logger),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-course')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('course-code')), findsOneWidget);
      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('course-code')))
            .controller!
            .text,
        isEmpty,
      );
      expect(logger.errorContexts, contains('course_draft_restore'));
    },
  );

  testWidgets('still reports the refused write when saving the draft fails', (
    tester,
  ) async {
    final repository = _FakeCourseRepository()
      ..saveError = FirebaseException(
        plugin: 'cloud_firestore',
        code: 'permission-denied',
      );
    final gateway = _DraftUFMGGateway()..saveError = StateError('offline');
    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      _appWithGateway(repository, user, now, gateway, logger),
    );
    await tester.pumpAndSettle();
    await _fillNewCourse(tester);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(find.textContaining('rascunho foi guardado'), findsOneWidget);
    expect(gateway.savedDrafts, isEmpty);
    expect(logger.errorContexts, contains('course_draft_save'));
  });

  testWidgets('clears drafts even when listing them during cleanup fails', (
    tester,
  ) async {
    final gateway = _DraftUFMGGateway()
      ..drafts.add(
        const PythonRegistrationDraft(
          id: 'draft-1',
          courseId: 'course-1',
          courseCode: 'DCC203',
          sessionId: 'course-create',
          formData: {'code': 'DCC203'},
          attemptCount: 1,
        ),
      );
    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      _appWithGateway(_FakeCourseRepository(), user, now, gateway, logger),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();
    gateway.listError = StateError('offline');
    await tester.enterText(find.byKey(const Key('course-code')), 'DCC203');
    await tester.enterText(find.byKey(const Key('course-name')), 'POO');
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(find.text('DCC203'), findsOneWidget);
    expect(logger.errorContexts, contains('course_draft_clear'));
  });

  testWidgets(
    'keeps the draft locally when the write and the remote draft both fail and restores it after a restart',
    (tester) async {
      final repository = _FakeCourseRepository()
        ..saveError = FirebaseException(
          plugin: 'cloud_firestore',
          code: 'permission-denied',
        );
      final gateway = _DraftUFMGGateway()..saveError = StateError('offline');
      final logger = _RecordingAppLogger();
      final store = SharedPreferencesCourseDraftStore();
      await tester.pumpWidget(
        _appWithGateway(
          repository,
          user,
          now,
          gateway,
          logger,
          draftStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await _fillNewCourse(tester);
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();

      // The local copy was confirmed even though the remote push failed.
      expect(find.textContaining('rascunho foi guardado'), findsOneWidget);
      expect(gateway.savedDrafts, isEmpty);
      expect(logger.errorContexts, contains('course_draft_save'));
      final localDraft = await store.read(user.id, 'course-create');
      expect(localDraft, isNotNull);
      expect(localDraft!['code'], 'DCC203');
      expect(localDraft['name'], 'POO');

      // Restart the app while the gateway is offline.
      gateway.listError = StateError('offline');
      final listCallsBeforeRestart = gateway.listCalls;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        _appWithGateway(
          repository,
          user,
          now,
          gateway,
          logger,
          draftStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-course')));
      await tester.pumpAndSettle();

      // The prefill came from the local store, not from the failing gateway.
      expect(gateway.listCalls, listCallsBeforeRestart);
      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('course-code')))
            .controller!
            .text,
        'DCC203',
      );
      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('course-name')))
            .controller!
            .text,
        'POO',
      );
    },
  );

  testWidgets('does not claim a saved draft when even the local store fails', (
    tester,
  ) async {
    final repository = _FakeCourseRepository()
      ..saveError = FirebaseException(
        plugin: 'cloud_firestore',
        code: 'permission-denied',
      );
    final gateway = _DraftUFMGGateway()..saveError = StateError('offline');
    final logger = _RecordingAppLogger();
    final store = _FakeCourseDraftStore(failRead: true, failSave: true);
    await tester.pumpWidget(
      _appWithGateway(
        repository,
        user,
        now,
        gateway,
        logger,
        draftStore: store,
      ),
    );
    await tester.pumpAndSettle();
    await _fillNewCourse(tester);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();

    expect(find.textContaining('rascunho foi guardado'), findsNothing);
    expect(
      find.textContaining('Não foi possível guardar o rascunho neste aparelho'),
      findsOneWidget,
    );
    expect(find.textContaining('Código: permission-denied'), findsOneWidget);
    expect(logger.errorContexts, contains('course_draft_local_read'));
    expect(logger.errorContexts, contains('course_draft_local_save'));
    expect(logger.errorContexts, contains('course_draft_save'));
    expect(gateway.savedDrafts, isEmpty);
    expect(store.saveCalls, 1);
  });

  testWidgets('clears the local draft too after a confirmed registration', (
    tester,
  ) async {
    final store = SharedPreferencesCourseDraftStore();
    await store.save(user.id, 'course-create', {
      'code': 'DCC203',
      'name': 'POO',
      'nickname': '',
      'term': '2026-2',
      'modality': 'in_person',
      'attendance_policy': 'required',
    });
    final gateway = _DraftUFMGGateway();
    await tester.pumpWidget(
      _appWithGateway(
        _FakeCourseRepository(),
        user,
        now,
        gateway,
        _RecordingAppLogger(),
        draftStore: store,
      ),
    );
    await tester.pumpAndSettle();
    await _fillNewCourse(tester);
    await tester.tap(find.text('Salvar'));
    await tester.pumpAndSettle();
    await tester.pump();

    expect(find.text('DCC203'), findsOneWidget);
    expect(await store.read(user.id, 'course-create'), isNull);
  });

  testWidgets(
    'retries a locally kept draft after a restart and clears it once the write succeeds',
    (tester) async {
      final repository = _FakeCourseRepository()
        ..saveError = FirebaseException(
          plugin: 'cloud_firestore',
          code: 'permission-denied',
        );
      final gateway = _DraftUFMGGateway()
        ..saveError = StateError('offline')
        ..drafts.add(
          const PythonRegistrationDraft(
            id: 'draft-1',
            courseId: 'course-1',
            courseCode: 'DCC203',
            sessionId: 'course-create',
            formData: {'code': 'DCC203'},
            attemptCount: 1,
          ),
        );
      final logger = _RecordingAppLogger();
      final store = SharedPreferencesCourseDraftStore();
      await tester.pumpWidget(
        _appWithGateway(
          repository,
          user,
          now,
          gateway,
          logger,
          draftStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await _fillNewCourse(tester);
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();

      expect(find.textContaining('rascunho foi guardado'), findsOneWidget);
      expect(gateway.savedDrafts, isEmpty);
      expect(gateway.deletedDraftIds, isEmpty);
      expect(await store.read(user.id, 'course-create'), isNotNull);

      // Restart the app with the backend recovered.
      repository.saveError = null;
      gateway.saveError = null;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        _appWithGateway(
          repository,
          user,
          now,
          gateway,
          logger,
          draftStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-course')));
      await tester.pumpAndSettle();

      // The editor is prefilled from the locally kept draft.
      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('course-code')))
            .controller!
            .text,
        'DCC203',
      );
      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('course-name')))
            .controller!
            .text,
        'POO',
      );
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      await tester.pump();

      expect(find.text('DCC203'), findsOneWidget);
      expect(gateway.deletedDraftIds, ['draft-1']);
      expect(gateway.drafts, isEmpty);
      expect(await store.read(user.id, 'course-create'), isNull);
    },
  );

  testWidgets(
    'still prefills from a remote draft when caching it locally fails',
    (tester) async {
      final gateway = _DraftUFMGGateway()
        ..drafts.add(
          const PythonRegistrationDraft(
            id: 'draft-1',
            courseId: 'course-1',
            courseCode: 'DCC204',
            sessionId: 'course-create',
            formData: {
              'code': 'DCC204',
              'name': 'Algoritmos',
              'nickname': 'Algos',
              'term': '2026-2',
              'modality': 'online',
              'attendance_policy': 'no_call',
            },
            attemptCount: 1,
          ),
        );
      final logger = _RecordingAppLogger();
      final store = _FakeCourseDraftStore(failSave: true);
      await tester.pumpWidget(
        _appWithGateway(
          _FakeCourseRepository(),
          user,
          now,
          gateway,
          logger,
          draftStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-course')));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('course-code')))
            .controller!
            .text,
        'DCC204',
      );
      expect(logger.errorContexts, contains('course_draft_local_cache'));
    },
  );

  testWidgets(
    'still deletes remote drafts after a confirmed registration when the local clear fails',
    (tester) async {
      final gateway = _DraftUFMGGateway()
        ..drafts.add(
          const PythonRegistrationDraft(
            id: 'draft-1',
            courseId: 'course-1',
            courseCode: 'DCC203',
            sessionId: 'course-create',
            formData: {'code': 'DCC203'},
            attemptCount: 1,
          ),
        );
      final logger = _RecordingAppLogger();
      final store = _FakeCourseDraftStore(failClear: true);
      await tester.pumpWidget(
        _appWithGateway(
          _FakeCourseRepository(),
          user,
          now,
          gateway,
          logger,
          draftStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await _fillNewCourse(tester);
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      await tester.pump();

      expect(find.text('DCC203'), findsOneWidget);
      expect(gateway.deletedDraftIds, ['draft-1']);
      expect(logger.errorContexts, contains('course_draft_local_clear'));
    },
  );

  testWidgets(
    'opens the create editor without prefill when only other sessions have remote drafts',
    (tester) async {
      final gateway = _DraftUFMGGateway()
        ..drafts.add(
          const PythonRegistrationDraft(
            id: 'draft-other',
            courseId: 'course-2',
            courseCode: 'MAT001',
            sessionId: 'other-session',
            formData: {'code': 'MAT001', 'name': 'Cálculo'},
            attemptCount: 1,
          ),
        );
      await tester.pumpWidget(
        _appWithGateway(
          _FakeCourseRepository(),
          user,
          now,
          gateway,
          _RecordingAppLogger(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-course')));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<TextFormField>(find.byKey(const Key('course-code')))
            .controller!
            .text,
        isEmpty,
      );
    },
  );
  testWidgets(
    'clears required-field errors as soon as the field is fixed (CW08)',
    (tester) async {
      final repository = _FakeCourseRepository();
      await tester.pumpWidget(_app(repository, user, now));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-course')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(find.text('Informe o código.'), findsOneWidget);
      expect(find.text('Informe o nome.'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('course-code')), 'DCC203');
      await tester.pump();
      expect(find.text('Informe o código.'), findsNothing);
      await tester.enterText(find.byKey(const Key('course-name')), 'POO');
      await tester.pump();
      expect(find.text('Informe o nome.'), findsNothing);
    },
  );

  testWidgets('save button announces the saving state with text (CW12)', (
    tester,
  ) async {
    final repository = _FakeCourseRepository();
    repository.saveGate = Completer<void>();
    await tester.pumpWidget(_app(repository, user, now));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-course')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('course-code')), 'DCC203');
    await tester.enterText(find.byKey(const Key('course-name')), 'POO');
    await tester.tap(find.text('Salvar'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Salvando...'), findsOneWidget);
    repository.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('DCC203'), findsWidgets);
  });

  testWidgets(
    'optimistic new course survives a reload that lags behind the backend (CW09)',
    (tester) async {
      final courseRepository = _FakeCourseRepository();
      courseRepository.saveGate = Completer<void>();
      final overview = _FakeOverviewRepository(
        AcademicOverviewSnapshot(courses: const [], sessionsByCourse: const {}),
      );
      await tester.pumpWidget(
        _NavigationApp(
          builder: (context, child) => AcademicSyncHost(child: child!),
          home: CoursePage(
            repository: courseRepository,
            meetingRepository: _FakeMeetingRepository(),
            sessionRepository: _FakeSessionRepository(),
            overviewRepository: overview,
            overviewReadsEnabled: true,
            user: user,
            logger: _RecordingAppLogger(),
            onSignOut: () async {},
            now: () => now,
            idGenerator: () => 'new-course',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-course')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('course-code')), 'DCC203');
      await tester.enterText(find.byKey(const Key('course-name')), 'POO');
      await tester.tap(find.text('Salvar'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      // _load rodou com o overview sem a nova disciplina: ela deve continuar
      expect(find.text('DCC203'), findsWidgets);
      courseRepository.saveGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('DCC203'), findsWidgets);
    },
  );

  for (final fromHub in [false, true]) {
    testWidgets(
      'calendar entry status action saves through the repository (fromHub=$fromHub)',
      (tester) async {
        final course = CourseRecord(
          id: 'course-1',
          code: 'DCC203',
          name: 'POO',
          workload: 60,
          term: '2026-2',
          createdAt: now,
          updatedAt: now,
        );
        final session = SessionRecord(
          id: 'exam',
          startsAt: now,
          endsAt: now.add(const Duration(hours: 2)),
          lessonCount: QuantidadeAulas.two,
          callCount: NumeroChamadas.one,
          assessmentTitle: 'Entrega específica',
          createdAt: now,
          updatedAt: now,
        );
        final sessionRepository = _FakeSessionRepository({
          'course-1': [session],
        });
        await tester.pumpWidget(
          _NavigationApp(
            builder: (context, child) => AcademicSyncHost(child: child!),
            home: CoursePage(
              repository: _FakeCourseRepository(courses: [course]),
              ufmgSessionGateway: _WorkspaceGateway(),
              overviewReadsEnabled: true,
              overviewRepository: _FakeOverviewRepository(
                AcademicOverviewSnapshot(
                  courses: [course],
                  sessionsByCourse: {
                    'course-1': [session],
                  },
                ),
              ),
              meetingRepository: _FakeMeetingRepository(),
              sessionRepository: sessionRepository,
              user: user,
              logger: _RecordingAppLogger(),
              onSignOut: () async {},
              now: () => now,
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (fromHub) {
          await tester.tap(find.byKey(const Key('course-card-course-1')));
          await tester.pumpAndSettle();
          await tester.ensureVisible(
            find.byKey(const Key('course-hub-open-calendar')),
          );
          await tester.tap(find.byKey(const Key('course-hub-open-calendar')));
          await tester.pumpAndSettle();
        } else {
          await tester.tap(find.byKey(const Key('nav-general-calendar')));
          await tester.pumpAndSettle();
        }
        if (find
            .byType(SegmentedButton<CalendarDisplay>)
            .evaluate()
            .isNotEmpty) {
          final listView = find.descendant(
            of: find.byType(SegmentedButton<CalendarDisplay>),
            matching: find.text('Lista'),
          );
          await tester.ensureVisible(listView);
          await tester.tap(listView);
          await tester.pumpAndSettle();
        }
        await tester.tap(find.textContaining('Avaliação: Entrega específica'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(const Key('calendar-entry-mark-cancelled')),
          60,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(
          find.byKey(const Key('calendar-entry-mark-cancelled')),
        );
        await tester.pumpAndSettle();
        expect(sessionRepository.savedSessions, hasLength(1));
        expect(
          sessionRepository.savedSessions.single.calendarStatus,
          SessionCalendarStatus.cancelled,
        );
        expect(find.text('Status da aula atualizado.'), findsOneWidget);
      },
    );
  }
}

Widget _appWithGateway(
  CourseRepository repository,
  AuthUser user,
  DateTime now,
  BackendUFMGSessionGateway gateway,
  AppLogger logger, {
  CourseDraftStore? draftStore,
}) => _NavigationApp(
  builder: (context, child) => AcademicSyncHost(child: child!),
  home: CoursePage(
    repository: repository,
    meetingRepository: _FakeMeetingRepository(),
    sessionRepository: _FakeSessionRepository(),
    user: user,
    logger: logger,
    onSignOut: () async {},
    ufmgSessionGateway: gateway,
    draftStore: draftStore,
    now: () => now,
    idGenerator: () => 'course-1',
  ),
);

final class _DraftUFMGGateway extends _UFMGGateway
    implements BackendRegistrationDraftGateway {
  final List<PythonRegistrationDraft> drafts = [];
  final List<PythonRegistrationDraft> savedDrafts = [];
  final List<String> deletedDraftIds = [];
  Object? listError;
  Object? saveError;
  int listCalls = 0;
  int _nextId = 0;

  @override
  Future<String> saveRegistrationDraft({
    required String courseId,
    required String courseCode,
    required String sessionId,
    required Map<String, Object?> formData,
    String? lastError,
    int attemptCount = 1,
  }) async {
    if (saveError case final error?) throw error;
    _nextId++;
    final draft = PythonRegistrationDraft(
      id: 'draft-$_nextId',
      courseId: courseId,
      courseCode: courseCode,
      sessionId: sessionId,
      formData: Map<String, Object?>.of(formData),
      lastError: lastError,
      attemptCount: attemptCount,
    );
    savedDrafts.add(draft);
    drafts.add(draft);
    return draft.id;
  }

  @override
  Future<List<PythonRegistrationDraft>> listRegistrationDrafts() async {
    listCalls++;
    if (listError case final error?) throw error;
    return List.of(drafts);
  }

  @override
  Future<void> deleteRegistrationDraft(String draftId) async {
    deletedDraftIds.add(draftId);
    drafts.removeWhere((draft) => draft.id == draftId);
  }
}

final class _FakeCourseDraftStore implements CourseDraftStore {
  _FakeCourseDraftStore({
    this.failRead = false,
    this.failSave = false,
    this.failClear = false,
  });

  final bool failRead;
  final bool failSave;
  final bool failClear;
  final Map<String, Map<String, Object?>> drafts = {};
  int readCalls = 0;
  int saveCalls = 0;
  int clearCalls = 0;

  String _scope(String userId, String sessionId) => '$userId|$sessionId';

  @override
  Future<void> save(
    String userId,
    String sessionId,
    Map<String, Object?> formData, {
    String? lastError,
  }) async {
    saveCalls++;
    if (failSave) throw StateError('local save unavailable');
    drafts[_scope(userId, sessionId)] = Map<String, Object?>.of(formData);
  }

  @override
  Future<Map<String, Object?>?> read(String userId, String sessionId) async {
    readCalls++;
    if (failRead) throw StateError('local read unavailable');
    final draft = drafts[_scope(userId, sessionId)];
    return draft == null ? null : Map<String, Object?>.of(draft);
  }

  @override
  Future<void> clear(String userId, String sessionId) async {
    clearCalls++;
    if (failClear) throw StateError('local clear unavailable');
    drafts.remove(_scope(userId, sessionId));
  }
}

Future<void> _selectCourseAction(
  WidgetTester tester,
  String courseId,
  String action,
) async {
  await tester.tap(find.byKey(ValueKey('course-actions-$courseId')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(action));
  await tester.pumpAndSettle();
}

Future<void> _fillNewCourse(
  WidgetTester tester, {
  String code = 'DCC203',
  String name = 'POO',
}) async {
  await tester.tap(find.byKey(const Key('add-course')));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const Key('course-code')), code);
  await tester.enterText(find.byKey(const Key('course-name')), name);
  expect(find.byKey(const Key('course-workload')), findsNothing);
}

Widget _app(
  CourseRepository repository,
  AuthUser user,
  DateTime now, {
  AppLogger? logger,
}) => _NavigationApp(
  builder: (context, child) => AcademicSyncHost(child: child!),
  home: CoursePage(
    repository: repository,
    meetingRepository: _FakeMeetingRepository(),
    sessionRepository: _FakeSessionRepository(),
    user: user,
    logger: logger ?? _RecordingAppLogger(),
    onSignOut: () async {},
    now: () => now,
    idGenerator: () => 'course-1',
  ),
);

CourseRecord _hubCourse(
  DateTime now, {
  CourseAttendancePolicy policy = CourseAttendancePolicy.required,
}) => CourseRecord(
  id: 'course-1',
  code: 'DCC203',
  name: 'POO',
  workload: 60,
  term: '2026-2',
  attendancePolicy: policy,
  createdAt: now,
  updatedAt: now,
);

Widget _hubPage(
  CourseRecord course,
  DateTime now, {
  BackendUFMGSessionGateway? gateway,
  Duration materialsLoadTimeout = const Duration(seconds: 20),
  CourseGradeRepository? grades,
  StudyPlanSource? studyPlan,
  CourseNoticeRepository? notices,
  Future<bool> Function(Uri uri)? openExternalUri,
}) => CourseHubPage(
  course: course,
  allCourses: [course],
  courseRepository: _FakeCourseRepository(),
  meetingRepository: _FakeMeetingRepository(),
  sessionRepository: _FakeSessionRepository(),
  ufmgSessionGateway: gateway ?? _UFMGGateway(),
  logger: _RecordingAppLogger(),
  now: () => now,
  materialsLoadTimeout: materialsLoadTimeout,
  gradeRepository: grades,
  studyPlanSource: studyPlan,
  noticeRepository: notices,
  openExternalUri: openExternalUri,
);

final class _StudyPlanReader implements StudyPlanDocumentReader {
  _StudyPlanReader(this.document);
  final Map<String, Object?>? document;
  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) async =>
      document == null ? null : StudyPlanDocument(document!, fromCache: false);
}

Map<String, Object?> _sigaPlan({
  String code = 'DCC203',
  String term = '2026-2',
  String? grade = '85,0',
  String? attendance = 'S',
  String? status = 'APROVADA',
}) => studyPlanDocument(
  plans: [
    studyPlanJson(
      semesters: [
        {
          'term': term,
          'workload': {'min': 360, 'max': null},
          'globalGrade': null,
          'activities': [
            studyPlanActivityJson(code: 'DCC999', grade: '99,0'),
            studyPlanActivityJson(
              code: code,
              grade: grade,
              attendance: attendance,
              status: status,
            ),
          ],
        },
      ],
    ),
  ],
);

final class _Notices implements CourseNoticeRepository {
  _Notices(this.result);
  final Object? result;
  final requested = <String>[];
  @override
  Future<MoodleNoticeSnapshot?> readMoodleNotices(String courseId) async {
    requested.add(courseId);
    if (result case final Exception error) throw error;
    return result as MoodleNoticeSnapshot?;
  }
}

MoodleNotice _notice(
  int discussion, {
  bool pinned = false,
  String origin = 'canonical',
  String? subject = 'Prova remarcada',
  String? author = 'Professora Ana',
  bool hasAttachment = false,
  String text = 'Olá, turma',
}) => MoodleNotice(
  discussionId: discussion,
  postId: discussion + 5000,
  forumId: 11,
  cmid: 1011,
  moodleCourseId: origin == 'canonical' ? 101 : 301,
  origin: origin,
  subject: subject,
  author: author,
  created: DateTime.utc(2026, 9, 20, 13, 30),
  modified: DateTime.utc(2026, 9, 20, 13, 30),
  pinned: pinned,
  hasAttachment: hasAttachment,
  text: text,
  url: Uri.parse(
    'https://virtual.ufmg.br/20262/mod/forum/discuss.php?d=$discussion',
  ),
);

MoodleNoticeSnapshot _noticeSnapshot(
  List<MoodleNotice> notices, {
  String term = '2026-2',
}) => MoodleNoticeSnapshot(
  term: term,
  capturedAt: DateTime.utc(2026, 9, 21, 14, 13),
  notices: notices,
);

final class _Grades implements CourseGradeRepository {
  _Grades(this.result, {this.diario});
  final Object? result;
  final Object? diario;
  final requested = <String>[];
  @override
  Future<MoodleGradeSnapshot?> readMoodleGrades(String courseId) async {
    requested.add(courseId);
    if (result case final Exception error) throw error;
    return result as MoodleGradeSnapshot?;
  }

  @override
  Future<DiarioGradeSnapshot?> readDiarioGrades(String courseId) async {
    if (diario case final Exception error) throw error;
    return diario as DiarioGradeSnapshot?;
  }
}

DiarioGradeSnapshot _diarioSnapshot({
  List<DiarioAssessment>? assessments,
  String? situationCode = '1',
  String? situationDescription = 'APROVADO',
  int? totalFaltas = 4,
  double? absenceFraction = 0.25,
  String term = '2026-2',
}) => DiarioGradeSnapshot(
  term: term,
  capturedAt: DateTime.utc(2026, 9, 21, 14, 13),
  assessments:
      assessments ??
      const [
        DiarioAssessment(
          name: 'Prova 1',
          grade: 85,
          isPublic: true,
          maxValue: 100,
          weight: 2,
          dateIso: '2026-11-20T14:00:00',
          type: 'Prova',
        ),
        DiarioAssessment(
          name: 'Trabalho',
          grade: 8.5,
          isPublic: true,
          maxValue: 10,
        ),
        DiarioAssessment(name: 'Prova 2', grade: null, isPublic: true),
        DiarioAssessment(name: 'Final', grade: null, isPublic: false),
      ],
  finalSituationCode: situationCode,
  finalSituationDescription: situationDescription,
  totalFaltas: totalFaltas,
  absenceFraction: absenceFraction,
);

MoodleGradeSnapshot _gradeSnapshot({
  List<MoodleGradeTotal>? totals,
  List<MoodleCourseGradeItems> courses = const [],
  DateTime? itemsCapturedAt,
  String term = '2026-2',
}) => MoodleGradeSnapshot(
  term: term,
  capturedAt: DateTime.utc(2026, 9, 21, 14, 13),
  itemsCapturedAt: itemsCapturedAt,
  totals:
      totals ??
      const [
        MoodleGradeTotal(
          moodleCourseId: 101,
          origin: 'canonical',
          grade: '8,50',
        ),
      ],
  courses: courses,
);

final class _FakeCourseRepository implements CourseRepository {
  _FakeCourseRepository({List<CourseRecord>? courses})
    : courses = courses ?? [];

  final List<CourseRecord> courses;
  final deletedIds = <String>[];
  Object? listError;
  Object? saveError;
  Object? deleteError;
  int listCalls = 0;
  Completer<List<CourseRecord>>? pending;
  Completer<void>? saveGate;

  @override
  Future<void> deleteCourse(String courseId) async {
    if (deleteError case final error?) throw error;
    deletedIds.add(courseId);
    courses.removeWhere((course) => course.id == courseId);
  }

  @override
  Future<List<CourseRecord>> listCourses() async {
    listCalls++;
    if (listError case final error?) throw error;
    return pending == null ? List.of(courses) : await pending!.future;
  }

  @override
  Future<void> saveCourse(CourseRecord course) async {
    if (saveError case final error?) throw error;
    if (saveGate case final gate?) await gate.future;
    courses.removeWhere((item) => item.id == course.id);
    courses.add(course);
  }
}

final class _FakeMeetingRepository implements MeetingRepository {
  _FakeMeetingRepository({this.meetings = const {}});

  final Map<String, List<MeetingRecord>> meetings;
  final listedCourseIds = <String>[];
  Object? listError;

  @override
  Future<void> deleteMeeting(String courseId, String meetingId) async {}

  @override
  Future<List<MeetingRecord>> listMeetings(String courseId) async {
    listedCourseIds.add(courseId);
    if (listError case final error?) throw error;
    return List.of(meetings[courseId] ?? const []);
  }

  @override
  Future<void> saveMeeting(String courseId, MeetingRecord meeting) async {}
}

final class _FakeSessionRepository implements SessionRepository {
  Future<List<SessionRecord>>? pending;
  _FakeSessionRepository([this.sessions = const {}]);

  final Map<String, List<SessionRecord>> sessions;
  final listedCourseIds = <String>[];
  final savedSessions = <SessionRecord>[];
  Object? listError;

  @override
  Future<void> deleteSession(String courseId, String sessionId) async {}

  @override
  Future<List<SessionRecord>> listSessions(String courseId) async {
    listedCourseIds.add(courseId);
    if (pending != null) return pending!;
    if (listError case final error?) throw error;
    return List.of(sessions[courseId] ?? const []);
  }

  @override
  Future<void> saveSession(String courseId, SessionRecord session) async {
    savedSessions.add(session);
    final list = sessions[courseId] ??= [];
    list.removeWhere((item) => item.id == session.id);
    list.add(session);
  }
}

final class _FakeOverviewRepository implements AcademicOverviewRepository {
  _FakeOverviewRepository(this.snapshot);

  AcademicOverviewSnapshot snapshot;
  Object? error;
  int loadCalls = 0;
  AcademicOverviewSnapshot? cached;

  @override
  Future<AcademicOverviewSnapshot> loadOverview() async {
    loadCalls++;
    if (error != null) throw error!;
    return snapshot;
  }

  Future<AcademicOverviewSnapshot?> loadCachedOverview() async => cached;
}

final class _LocalFirstOverviewRepository
    implements LocalFirstAcademicOverviewRepository {
  _LocalFirstOverviewRepository({
    required this.cached,
    required this.refreshed,
  });

  final AcademicOverviewSnapshot? cached;
  final Future<AcademicOverviewSnapshot> refreshed;
  int cachedCalls = 0;
  int loadCalls = 0;

  @override
  Future<AcademicOverviewSnapshot?> loadCachedOverview() async {
    cachedCalls++;
    return cached;
  }

  @override
  Future<AcademicOverviewSnapshot> loadOverview() {
    loadCalls++;
    return refreshed;
  }
}

final class _FailingOverviewRepository implements AcademicOverviewRepository {
  @override
  Future<AcademicOverviewSnapshot> loadOverview() =>
      Future.error(StateError('backend unavailable'));
}

SessionRecord _session(
  String id,
  DateTime startsAt, {
  SessionCalendarStatus status = SessionCalendarStatus.scheduled,
  String? assessmentTitle,
}) => SessionRecord(
  id: id,
  startsAt: startsAt,
  endsAt: startsAt.add(const Duration(minutes: 100)),
  lessonCount: QuantidadeAulas.two,
  callCount: NumeroChamadas.one,
  calendarStatus: status,
  assessmentTitle: assessmentTitle,
  createdAt: startsAt,
  updatedAt: startsAt,
);

final class _RecordingDocumentStore implements DocumentStore {
  final savedPaths = <String>[];
  final documents = <StoredDocument>[];

  @override
  Future<void> deleteAll(Iterable<String> documentPaths) async {}

  @override
  Future<List<StoredDocument>> list(String collectionPath) async =>
      List.of(documents);

  @override
  Future<void> set(String documentPath, Map<String, Object?> data) async {
    savedPaths.add(documentPath);
    documents
      ..clear()
      ..add(StoredDocument(id: documentPath.split('/').last, data: data));
  }

  @override
  Future<void> update(String documentPath, Map<String, Object?> data) async {}
}

final class _ReloadBlockingCourseRepository implements CourseRepository {
  CourseRecord? savedCourse;
  var _listCalls = 0;

  @override
  Future<void> deleteCourse(String courseId) async {}

  @override
  Future<List<CourseRecord>> listCourses() {
    _listCalls++;
    if (_listCalls == 1) return Future.value([]);
    return Completer<List<CourseRecord>>().future;
  }

  @override
  Future<void> saveCourse(CourseRecord course) async {
    savedCourse = course;
  }
}

final class _BlockingSaveCourseRepository implements CourseRepository {
  final _save = Completer<void>();

  void complete() => _save.complete();

  @override
  Future<void> deleteCourse(String courseId) async {}

  @override
  Future<List<CourseRecord>> listCourses() async => [];

  @override
  Future<void> saveCourse(CourseRecord course) => _save.future;
}

final class _SelectivelyBlockingLogger implements AppLogger {
  _SelectivelyBlockingLogger(this.blockedEvent);

  final String blockedEvent;
  final Completer<void> _delivery = Completer<void>();

  void release() => _delivery.complete();

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {
    if (name == blockedEvent) await _delivery.future;
  }

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async {}
}

final class _RecordingAppLogger implements AppLogger {
  bool failRecording = false;
  bool failDeliveryLog = false;
  final events = <String>[];
  final eventFields = <String, Map<String, Object>>{};
  final errorContexts = <String>[];

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {
    if (failDeliveryLog && name == 'checkpoint_delivery_ui_refresh') {
      throw StateError('logger offline');
    }
    events.add(name);
    eventFields[name] = parameters ?? {};
  }

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async {
    errorContexts.add(context);
    if (failRecording) throw StateError('logger unavailable');
  }
}

class _UFMGGateway implements BackendUFMGSessionGateway {
  Future<PythonMoodleContentDiscovery>? pendingCatalog;
  _UFMGGateway({
    this.status = const PythonUFMGSessionStatus(
      connected: false,
      reauthenticationRequired: false,
    ),
    this.createdCourses = 0,
    this.syncError,
    this.materialCatalog = const PythonMoodleContentDiscovery(
      courses: [],
      candidateTotal: 0,
      metaturmaCandidateTotal: 0,
    ),
  });

  final PythonUFMGSessionStatus status;
  final int createdCourses;
  final Object? syncError;
  final PythonMoodleContentDiscovery materialCatalog;
  Object? catalogError;
  int statusCalls = 0;
  int syncCalls = 0;

  @override
  Future<PythonMoodleContentDiscovery> discoverMoodleContent() =>
      Future.value(materialCatalog);

  @override
  Future<PythonMoodleContentDiscovery> listMoodleMaterialCatalog() async {
    if (pendingCatalog != null) return pendingCatalog!;
    if (catalogError != null) throw catalogError!;
    return materialCatalog;
  }

  @override
  Future<PythonMoodleMobileCapabilities> probeMoodleMobileCapabilities() =>
      throw UnimplementedError();

  @override
  Future<PythonMoodleSyncResult> syncMoodle() async => PythonMoodleSyncResult(
    dates: await importMoodleDates(),
    candidateTotal: materialCatalog.candidateTotal,
    capabilities: null,
  );

  @override
  Future<List<PythonMoodleMaterialFile>> listMoodleMaterialFiles({
    required String term,
    required String courseId,
    required String sourceId,
  }) => throw UnimplementedError();

  @override
  Future<PythonUFMGSigaSyncResult> syncSiga() async {
    syncCalls++;
    if (syncError case final error?) throw error;
    return PythonUFMGSigaSyncResult(
      courses: PythonUFMGCourseImportResult(
        created: createdCourses,
        existing: 0,
        total: createdCourses,
      ),
      schedules: PythonUFMGScheduleImportResult(
        total: 0,
        updated: 0,
        unchanged: 0,
        conflicts: 0,
        missingCourses: 0,
        meetingsImported: 0,
        pendenciesCreated: 0,
      ),
      checkedAt: DateTime.utc(2026, 10, 13),
      nextAutomaticSyncAt: DateTime.utc(2026, 10, 20),
    );
  }

  @override
  Future<PythonUFMGScheduleImportResult> importUFMGSchedules() =>
      throw UnimplementedError();

  @override
  Future<PythonMoodleDateImportResult> importMoodleDates() async =>
      const PythonMoodleDateImportResult(
        total: 0,
        matched: 0,
        unmatched: 0,
        created: 0,
        updated: 0,
        unchanged: 0,
      );

  @override
  Future<List<PythonMoodleDate>> listMoodleDates() async => const [];

  @override
  Future<PythonUFMGCourseImportResult> importUFMGCourses() async =>
      const PythonUFMGCourseImportResult(created: 0, existing: 0, total: 0);

  @override
  Future<PythonUFMGSessionStatus> getUFMGSessionStatus() async {
    statusCalls++;
    return status;
  }

  @override
  Future<PythonUFMGSessionStatus> connectUFMG({
    required String username,
    required String password,
  }) async => const PythonUFMGSessionStatus(
    connected: true,
    reauthenticationRequired: false,
  );

  @override
  Future<PythonUFMGSessionStatus> disconnectUFMG() =>
      throw UnimplementedError();
}

final class _ScheduleUFMGGateway extends _UFMGGateway
    implements BackendSchedulePendencyGateway, BackendUfmgMailGateway {
  _ScheduleUFMGGateway(this.items);
  final List<PythonSchedulePendency> items;

  @override
  Future<PythonUfmgMailInbox> readUfmgMailInbox() async =>
      const PythonUfmgMailInbox(messages: [], unreadCount: 0);

  @override
  Future<String> readUfmgMailMessage(String id) async => '';

  @override
  Future<List<PythonSchedulePendency>> listSchedulePendencies() async => items;

  @override
  Future<PythonSchedulePendency> decideSchedulePendency(
    String pendencyId, {
    required PythonScheduleDecision decision,
  }) async => items.singleWhere((item) => item.id == pendencyId);
}

final class _ProgressUFMGGateway extends _UFMGGateway
    implements BackendAcademicSyncProgressGateway {
  _ProgressUFMGGateway({
    bool connected = true,
    bool reauthenticationRequired = false,
  }) : super(
         status: PythonUFMGSessionStatus(
           connected: connected,
           reauthenticationRequired: reauthenticationRequired,
         ),
       );
  final progress = ProgressGateway();
  bool failDates = false;
  @override
  Future<List<PythonMoodleDate>> listMoodleDates() {
    if (failDates) return Future.error(StateError('dates unavailable'));
    return super.listMoodleDates();
  }

  @override
  Future<PythonUnifiedAcademicSyncResult> syncWithProgress(
    String operationId, {
    bool force = false,
    void Function(int attempt, String status)? onPoll,
    void Function(int attempt, String code)? onPollFailure,
  }) => progress.syncWithProgress(
    operationId,
    force: force,
    onPoll: onPoll,
    onPollFailure: onPollFailure,
  );
  @override
  Future<PythonUnifiedAcademicSyncResult> restoreAcademicSync(
    String operationId, {
    void Function(int attempt, String status)? onPoll,
    void Function(int attempt, String code)? onPollFailure,
  }) => progress.restoreAcademicSync(
    operationId,
    onPoll: onPoll,
    onPollFailure: onPollFailure,
  );
  @override
  Future<PythonUnifiedAcademicSyncResult> syncAllAcademicData() =>
      progress.syncAllAcademicData();
  @override
  Stream<AcademicSyncProgress> watchSyncProgress(String operationId) =>
      progress.watchSyncProgress(operationId);
}

final class _PermissionGateway implements AttendancePermissionsGateway {
  @override
  Future<AttendancePermissionStatus> read() async =>
      AttendancePermissionStatus.fromMap(readyPermissionSnapshot);
  @override
  Future<void> perform(AttendancePermissionAction action) async {}
}

final class _FakeUFMGSyncSchedule implements UFMGSyncScheduleGateway {
  _FakeUFMGSyncSchedule({
    required this.due,
    this.failRecording = false,
    this.failReading = false,
  });
  final bool failRecording, failReading;
  final deadlines = <DateTime>[];

  final bool due;
  final recordedUsers = <String>[];

  @override
  Future<bool> isDue(String userId) async {
    if (failReading) throw StateError("schedule unavailable");
    return due;
  }

  @override
  Future<void> record(String userId, DateTime nextAutomaticSyncAt) async {
    if (failRecording) throw StateError("local cache unavailable");
    recordedUsers.add(userId);
    deadlines.add(nextAutomaticSyncAt);
  }
}

class _HubLogStore implements OperationalLogStore {
  final documents = <Map<String, Object?>>[];
  @override
  Future<void> add(String userId, Map<String, Object?> document) async =>
      documents.add(document);
}

class _WorkspaceGateway extends _UFMGGateway
    implements BackendAcademicWorkspaceGateway {
  @override
  Future<PythonCourseActivitySnapshot> loadCourseActivitySnapshot(
    String id,
  ) async {
    requested = id;
    return PythonCourseActivitySnapshot.fromJson({
      'course_id': id,
      'term': '2026-2',
      'synced_at': '2026-10-28T12:00:00Z',
      'activities': [],
    });
  }

  String? requested;
  List<PythonMoodleDate>? dates;
  @override
  Future<List<PythonMoodleActivity>> listCourseActivities(String id) async {
    requested = id;
    return [];
  }

  @override
  Future<List<PythonMoodleDate>> listCourseDates(String id) async {
    requested = id;
    final value = dates;
    if (value == null) throw UnimplementedError();
    return value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

final class _RecoveredUFMGGateway extends _ProgressUFMGGateway
    implements BackendResumableAcademicSyncGateway {
  @override
  Future<String?> pendingAcademicSyncId() async => 'old-saved-operation';
}

class _NavigationApp extends StatelessWidget {
  const _NavigationApp({this.home, this.builder, super.key});
  final Widget? home;
  final TransitionBuilder? builder;
  @override
  Widget build(BuildContext context) => ProductNavigation(
    builder: (n) => MaterialApp(
      navigatorObservers: [n.observer],
      builder: (context, child) =>
          n.frame(context, builder?.call(context, child) ?? child!),
      home: home,
    ),
  );
}

final class _EmptyStudyPlanReader implements StudyPlanDocumentReader {
  const _EmptyStudyPlanReader();

  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) async => null;
}

final class _BackupFiles implements BackupFileIo {
  _BackupFiles(this.contents);
  final String contents;

  @override
  Future<String?> open() async => contents;

  @override
  Future<bool> save(String fileName, String contents) async => true;
}

final class _SavedVault implements UfmgCredentialVault {
  @override
  bool get isSupported => true;

  @override
  Future<UfmgSavedCredential?> read() async =>
      const UfmgSavedCredential(username: 'student', password: 'test-password');

  @override
  Future<void> save({
    required String username,
    required String password,
  }) async {}

  @override
  Future<void> forget() async {}
}

final class _TappedOffers implements ClassOffersWatch {
  bool tapped = false;

  @override
  Future<bool> takeOpenRequest() async {
    final requested = tapped;
    tapped = false;
    return requested;
  }

  @override
  Future<void> configure({required bool enabled}) async {}

  @override
  Future<void> markNotified(Iterable<String> ids) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
