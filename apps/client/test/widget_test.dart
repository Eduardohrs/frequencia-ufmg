import 'package:frequencia_ufmg/data/account_erasure.dart';
import 'package:frequencia_ufmg/data/document_store.dart';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'fixtures/attendance_permission_fixture.dart';
import 'package:frequencia_ufmg/data/first_checkpoint.dart';
import 'dart:async';
import 'fixtures/academic_sync_fixture.dart';

import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/auth/auth_gateway.dart';
import 'package:frequencia_ufmg/auth/auth_user.dart';
import 'package:frequencia_ufmg/backend/firebase_python_backend.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/academic_repositories.dart';
import 'package:frequencia_ufmg/data/python_course_repository.dart';
import 'package:frequencia_ufmg/data/python_overview_repository.dart';
import 'package:frequencia_ufmg/main.dart' as app;
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:timezone/data/latest.dart' as tz_data;

void main() {
  testWidgets(
    'production application uses Portuguese material controls and 24-hour times',
    (tester) async {
      final gateway = _FakeAuthGateway();
      addTearDown(gateway.close);
      await tester.pumpWidget(
        app.FrequenciaUFMGApp(
          authGateway: gateway,
          logger: _FakeAppLogger(),
          courseRepositoryFactory: (_) => _FakeCourseRepository(),
          meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
          sessionRepositoryFactory: (_) => _FakeSessionRepository(),
          backendIdentityVerifier: _FakeOverviewBackend(),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 500));
      final context = tester.element(find.text('Entrar com Google'));
      expect(Localizations.localeOf(context), const Locale('pt', 'BR'));
      expect(const TimeOfDay(hour: 23, minute: 59).format(context), '23:59');
      expect(MaterialLocalizations.of(context).cancelButtonLabel, 'Cancelar');
      await tester.tap(find.text('Entrar com Google'));
      await tester.pump();
    },
  );

  setUp(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          FirstCheckpointGateway.channel,
          (_) async => null,
        );
  });
  TestWidgetsFlutterBinding.ensureInitialized();
  TestFirebaseCoreHostApi.setUp(_FirebaseCoreHostApi());
  SharedPreferencesAsyncPlatform.instance =
      InMemorySharedPreferencesAsync.empty();
  tz_data.initializeTimeZones();

  test('selects Python course persistence only for a course gateway', () {
    final logger = _FakeAppLogger();
    final gateway = _FakeCourseBackend();

    final repository = app.resolveCourseRepositoryFactory(gateway)(
      'user',
      logger,
    );

    expect(repository, isA<PythonCourseRepository>());
  });

  testWidgets('shows Android download link on signed-out home', (tester) async {
    final gateway = _FakeAuthGateway();
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    final previousGateway = app.authGatewayFactory;
    final previousLogger = app.appLoggerFactory;
    final previousCourse = app.courseRepositoryFactory;
    final previousMeeting = app.meetingRepositoryFactory;
    final previousSession = app.sessionRepositoryFactory;
    final previousBackend = app.backendIdentityVerifierFactory;
    app.authGatewayFactory = () => gateway;
    app.appLoggerFactory = () => logger;
    app.courseRepositoryFactory = (_, _) => _FakeCourseRepository();
    app.meetingRepositoryFactory = (_, _) => _FakeMeetingRepository();
    app.sessionRepositoryFactory = (_, _) => _FakeSessionRepository();
    app.backendIdentityVerifierFactory = () => _FakeAdaptiveBackend();
    try {
      await app.main();
      await tester.pumpAndSettle();
      expect(find.text('Baixar para Android'), findsOneWidget);
    } finally {
      app.authGatewayFactory = previousGateway;
      app.appLoggerFactory = previousLogger;
      app.courseRepositoryFactory = previousCourse;
      app.meetingRepositoryFactory = previousMeeting;
      app.sessionRepositoryFactory = previousSession;
      app.backendIdentityVerifierFactory = previousBackend;
    }
  });

  testWidgets(
    'bootstrap wires academic refresh without blocking signed-out startup',
    (tester) async {
      final gateway = _FakeAuthGateway();
      final logger = _FakeAppLogger();
      addTearDown(gateway.close);
      final previousBackend = app.backendIdentityVerifierFactory;
      final previousFlutter = FlutterError.onError;
      final previousPlatform = PlatformDispatcher.instance.onError;
      app.authGatewayFactory = () => gateway;
      app.appLoggerFactory = () => logger;
      app.courseRepositoryFactory = (_, _) => _FakeCourseRepository();
      app.meetingRepositoryFactory = (_, _) => _FakeMeetingRepository();
      app.sessionRepositoryFactory = (_, _) => _FakeSessionRepository();
      app.backendIdentityVerifierFactory = () => _FakeAdaptiveBackend();
      try {
        await app.main();
        await tester.pumpAndSettle();
        final widget = tester.widget<app.FrequenciaUFMGApp>(
          find.byType(app.FrequenciaUFMGApp),
        );
        expect(widget.academicSyncSchedule, isNotNull);
        expect(find.text('Entrar com Google'), findsOneWidget);
      } finally {
        app.backendIdentityVerifierFactory = previousBackend;
        FlutterError.onError = previousFlutter;
        PlatformDispatcher.instance.onError = previousPlatform;
      }
    },
  );

  testWidgets('bootstraps Firebase and shows the signed-out experience', (
    tester,
  ) async {
    final gateway = _FakeAuthGateway();
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    final previousBackend = app.backendIdentityVerifierFactory;
    app.authGatewayFactory = () => gateway;
    app.appLoggerFactory = () => logger;
    app.courseRepositoryFactory = (_, _) => _FakeCourseRepository();
    app.meetingRepositoryFactory = (_, _) => _FakeMeetingRepository();
    app.sessionRepositoryFactory = (_, _) => _FakeSessionRepository();
    app.backendIdentityVerifierFactory = () => _FakeAdaptiveBackend();
    final previousFlutterHandler = FlutterError.onError;
    final previousPlatformHandler = PlatformDispatcher.instance.onError;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await app.main();
      await tester.pump();

      expect(find.text('Frequência UFMG'), findsOneWidget);
      expect(find.text('Entrar com Google'), findsOneWidget);
      expect(
        logger.events.where(
          (e) =>
              !e.startsWith('automatic_checkpoint_') &&
              !e.startsWith('attendance_setup_') &&
              !e.startsWith('first_checkpoint_'),
        ),
        ['app_started'],
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
      app.backendIdentityVerifierFactory = previousBackend;
      FlutterError.onError = previousFlutterHandler;
      PlatformDispatcher.instance.onError = previousPlatformHandler;
    }
  });

  testWidgets('renders before startup analytics delivery completes', (
    tester,
  ) async {
    final gateway = _FakeAuthGateway();
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    final previousBackend = app.backendIdentityVerifierFactory;
    app.authGatewayFactory = () => gateway;
    app.appLoggerFactory = () => logger;
    app.courseRepositoryFactory = (_, _) => _FakeCourseRepository();
    app.meetingRepositoryFactory = (_, _) => _FakeMeetingRepository();
    app.sessionRepositoryFactory = (_, _) => _FakeSessionRepository();
    app.backendIdentityVerifierFactory = () => _FakeAdaptiveBackend();
    final previousFlutterHandler = FlutterError.onError;
    final previousPlatformHandler = PlatformDispatcher.instance.onError;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      final startup = app.main();
      await tester.pumpAndSettle();

      // The app should have rendered with the login screen
      final renderedBeforeDelivery = find
          .text('Entrar com Google')
          .evaluate()
          .isNotEmpty;
      await startup;
      expect(renderedBeforeDelivery, isTrue);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      app.backendIdentityVerifierFactory = previousBackend;
      FlutterError.onError = previousFlutterHandler;
      PlatformDispatcher.instance.onError = previousPlatformHandler;
    }
  });

  testWidgets('ignores a failing App Check warm-up during startup', (
    tester,
  ) async {
    final gateway = _FakeAuthGateway();
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    final backend = _FakeAdaptiveBackend()
      ..warmUpError = StateError('no token');
    final previousBackend = app.backendIdentityVerifierFactory;
    app.authGatewayFactory = () => gateway;
    app.appLoggerFactory = () => logger;
    app.courseRepositoryFactory = (_, _) => _FakeCourseRepository();
    app.meetingRepositoryFactory = (_, _) => _FakeMeetingRepository();
    app.sessionRepositoryFactory = (_, _) => _FakeSessionRepository();
    app.backendIdentityVerifierFactory = () => backend;
    try {
      await app.main();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 100));

      expect(backend.warmUpCalls, 1);
      expect(find.text('Entrar com Google'), findsOneWidget);
    } finally {
      app.backendIdentityVerifierFactory = previousBackend;
    }
  });

  testWidgets('bootstraps the repository for an authenticated user', (
    tester,
  ) async {
    final gateway = _FakeAuthGateway(
      initialUser: AuthUser(id: 'user-42', email: 'aluno@ufmg.br'),
    );
    final logger = _FakeAppLogger();
    var repositoryUserId = '';
    addTearDown(gateway.close);
    app.authGatewayFactory = () => gateway;
    app.appLoggerFactory = () => logger;
    app.backendIdentityVerifierFactory = () => _FakeOverviewBackend();
    app.courseRepositoryFactory = (userId, _) {
      repositoryUserId = userId;
      return _FakeCourseRepository();
    };
    app.meetingRepositoryFactory = (_, _) => _FakeMeetingRepository();
    app.sessionRepositoryFactory = (_, _) => _FakeSessionRepository();
    final previousFlutterHandler = FlutterError.onError;
    final previousPlatformHandler = PlatformDispatcher.instance.onError;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await app.main();
      await tester.pumpAndSettle();

      expect(repositoryUserId, 'user-42');
      expect(find.text('Suas disciplinas'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      FlutterError.onError = previousFlutterHandler;
      PlatformDispatcher.instance.onError = previousPlatformHandler;
    }
  });

  testWidgets('bootstraps the Firebase fallback when Python overview fails', (
    tester,
  ) async {
    final gateway = _FakeAuthGateway(
      initialUser: AuthUser(id: 'user-42', email: 'aluno@ufmg.br'),
    );
    final logger = _FakeAppLogger();
    final course = CourseRecord(
      id: 'course-1',
      code: 'DCC203',
      name: 'POO',
      workload: 60,
      term: '2026-2',
      createdAt: DateTime.utc(2026, 7),
      updatedAt: DateTime.utc(2026, 7),
    );
    final backend = _FailingFullBackend();
    addTearDown(gateway.close);
    await tester.pumpWidget(
      app.FrequenciaUFMGApp(
        authGateway: gateway,
        logger: logger,
        courseRepositoryFactory: (_) =>
            app.resolveCourseRepositoryFactory(backend)('user-42', logger),
        fallbackCourseRepositoryFactory: (_) => _FakeCourseRepository([course]),
        meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
        sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        backendIdentityVerifier: backend,
        overviewRepository: PythonOverviewRepository(
          gateway: backend,
          logger: logger,
        ),
        overviewReadsEnabled: true,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('DCC203'), findsOneWidget);
    expect(logger.events, contains('academic_overview_fallback_succeeded'));
    expect(logger.errorContexts, contains('academic_overview_load'));
  });

  testWidgets(
    'verifies the optional Python backend once per authenticated user',
    (tester) async {
      final gateway = _FakeAuthGateway(
        initialUser: AuthUser(id: 'user-42', email: 'aluno@ufmg.br'),
      );
      final logger = _FakeAppLogger();
      final verifier = _FakeBackendVerifier();
      addTearDown(gateway.close);

      await tester.pumpWidget(
        app.FrequenciaUFMGApp(
          authGateway: gateway,
          logger: logger,
          backendIdentityVerifier: verifier,
          courseRepositoryFactory: (_) => _FakeCourseRepository(),
          meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
          sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump();

      expect(verifier.calls, 1);
      expect(
        logger.events.where(
          (e) =>
              !e.startsWith('automatic_checkpoint_') &&
              !e.startsWith('attendance_setup_') &&
              !e.startsWith('first_checkpoint_'),
        ),
        [
          'python_backend_identity_succeeded',
          'course_visuals_updated',
          'agenda_presented',
        ],
      );

      await tester.pump();
      expect(verifier.calls, 1);
    },
  );

  testWidgets(
    'skips the backend identity probe while the local cache is fresh',
    (tester) async {
      final gateway = _FakeAuthGateway(
        initialUser: AuthUser(id: 'user-cache', email: 'aluno@ufmg.br'),
      );
      final logger = _FakeAppLogger();
      final verifier = _FakeBackendVerifier();
      addTearDown(gateway.close);
      final encoded = base64Url
          .encode(utf8.encode('user-cache'))
          .replaceAll('=', '');
      await SharedPreferencesAsync().setString(
        'identity_verified.v1.$encoded',
        DateTime.now().toUtc().toIso8601String(),
      );

      await tester.pumpWidget(
        app.FrequenciaUFMGApp(
          authGateway: gateway,
          logger: logger,
          backendIdentityVerifier: verifier,
          courseRepositoryFactory: (_) => _FakeCourseRepository(),
          meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
          sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump();

      expect(verifier.calls, 0);
      expect(logger.events, contains('python_backend_identity_skipped_cached'));
    },
  );

  testWidgets('backend verification failure never blocks the Firebase UI', (
    tester,
  ) async {
    final gateway = _FakeAuthGateway(
      initialUser: AuthUser(id: 'user-42', email: 'aluno@ufmg.br'),
    );
    final logger = _FakeAppLogger();
    final verifier = _FakeBackendVerifier(fails: true);
    addTearDown(gateway.close);

    await tester.pumpWidget(
      app.FrequenciaUFMGApp(
        authGateway: gateway,
        logger: logger,
        backendIdentityVerifier: verifier,
        courseRepositoryFactory: (_) => _FakeCourseRepository(),
        meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
        sessionRepositoryFactory: (_) => _FakeSessionRepository(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Suas disciplinas'), findsOneWidget);
    expect(logger.errorContexts, ['python_backend_identity']);
  });

  testWidgets('signs in and presents the authenticated user', (tester) async {
    final completer = Completer<void>();
    final gateway = _FakeAuthGateway(signInCompleter: completer);
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    await tester.pumpWidget(
      app.FrequenciaUFMGApp(
        authGateway: gateway,
        logger: logger,
        courseRepositoryFactory: (_) => _FakeCourseRepository(),
        meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
        sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        backendIdentityVerifier: _FakeOverviewBackend(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Entrar com Google'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(gateway.signInCalls, 1);

    completer.complete();
    await tester.pumpAndSettle();
    expect(find.text('Olá, Eduardo'), findsOneWidget);
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    expect(find.text('eduardo@ufmg.br'), findsOneWidget);
    await tester.tap(find.byTooltip('Voltar'));
    await tester.pumpAndSettle();
    expect(find.text('Nenhuma disciplina cadastrada'), findsOneWidget);
    expect(
      logger.events.where(
        (e) =>
            !e.startsWith('automatic_checkpoint_') &&
            !e.startsWith('attendance_setup_') &&
            !e.startsWith('first_checkpoint_'),
      ),
      [
        'auth_google_sign_in_started',
        'auth_google_sign_in_succeeded',
        'python_backend_identity_succeeded',
        'course_visuals_updated',
        'agenda_presented',
      ],
    );
  });

  testWidgets('shows a friendly message when sign-in fails', (tester) async {
    final gateway = _FakeAuthGateway(signInFails: true);
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    await tester.pumpWidget(
      app.FrequenciaUFMGApp(
        authGateway: gateway,
        logger: logger,
        courseRepositoryFactory: (_) => _FakeCourseRepository(),
        meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
        sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        backendIdentityVerifier: _FakeOverviewBackend(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Entrar com Google'));
    await tester.pumpAndSettle();

    expect(
      find.text('Não foi possível entrar. Tente novamente.'),
      findsOneWidget,
    );
    expect(find.text('Entrar com Google'), findsOneWidget);
    expect(
      logger.events.where(
        (e) =>
            !e.startsWith('automatic_checkpoint_') &&
            !e.startsWith('attendance_setup_') &&
            !e.startsWith('first_checkpoint_'),
      ),
      ['auth_google_sign_in_started', 'auth_google_sign_in_failed'],
    );
    expect(logger.errorContexts, ['auth_google_sign_in']);
  });

  testWidgets('deletes the account from Ajustes and returns to sign-in', (
    tester,
  ) async {
    final gateway = _FakeAuthGateway(
      initialUser: AuthUser(id: '1', email: 'aluno@ufmg.br'),
    );
    addTearDown(gateway.close);
    final erased = <String>[];
    final logger = _FakeAppLogger();
    await tester.pumpWidget(
      app.FrequenciaUFMGApp(
        authGateway: gateway,
        logger: logger,
        courseRepositoryFactory: (_) => _FakeCourseRepository(),
        meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
        sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        accountErasureFactory: (userId) => AccountErasure(
          userId: userId,
          store: _ErasureStore(),
          localCleanup: [
            () async {
              erased.add(userId);
              gateway.calls.add('erase');
            },
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-delete-account')),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.byKey(const Key('settings-delete-account')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('delete-account-confirmation')),
      'EXCLUIR',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('delete-account-confirm')));
    await tester.pumpAndSettle();

    expect(erased, ['1']);
    expect(gateway.calls, ['confirm', 'erase', 'delete']);
    expect(gateway.deleteCalls, 1);
    expect(find.text('Entrar com Google'), findsOneWidget);
    expect(logger.events, contains('account_deletion_succeeded'));
  });

  testWidgets('signs out and returns to the login screen', (tester) async {
    final gateway = _FakeAuthGateway(
      initialUser: AuthUser(id: '1', email: 'aluno@ufmg.br'),
    );
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    await tester.pumpWidget(
      app.FrequenciaUFMGApp(
        authGateway: gateway,
        logger: logger,
        courseRepositoryFactory: (_) => _FakeCourseRepository(),
        meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
        sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        backendIdentityVerifier: _FakeOverviewBackend(),
      ),
    );

    expect(find.text('Suas disciplinas'), findsOneWidget);
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Sair da conta'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('Sair da conta'));
    await tester.pumpAndSettle();

    // AppSettingsPage onSignOut: pops to AuthGate then calls _signOut()
    // _signOut() calls widget.onSignOut() which shows dialog in AuthGate
    // showDialog is async, so we need to wait for it
    await tester.pumpAndSettle(const Duration(seconds: 1));

    // Try to find and confirm the logout dialog
    final dialogText = find.text('Tem certeza que deseja sair?').evaluate();
    if (dialogText.isNotEmpty) {
      // Dialog is visible, confirm it
      await tester.tap(find.text('Sair'));
      await tester.pumpAndSettle();
    } else {
      // Dialog might not have appeared yet, try another approach
      // The dialog Sair button should be visible
      final dialogSairButtons = find.text('Sair').evaluate();
      if (dialogSairButtons.isNotEmpty) {
        await tester.tap(find.text('Sair'));
        await tester.pumpAndSettle();
      }
    }

    expect(gateway.signOutCalls, 1);
    expect(find.text('Entrar com Google'), findsOneWidget);
    expect(
      logger.events.where(
        (e) =>
            !e.startsWith('automatic_checkpoint_') &&
            !e.startsWith('attendance_setup_') &&
            !e.startsWith('first_checkpoint_'),
      ),
      [
        'python_backend_identity_succeeded',
        'course_visuals_updated',
        'agenda_presented',
        'auth_logout_started',
        'auth_logout_succeeded',
      ],
    );
  });

  testWidgets('cancels logout when user taps Cancelar', (tester) async {
    final gateway = _FakeAuthGateway(
      initialUser: AuthUser(id: '1', email: 'aluno@ufmg.br'),
    );
    final logger = _FakeAppLogger();
    addTearDown(gateway.close);
    await tester.pumpWidget(
      app.FrequenciaUFMGApp(
        authGateway: gateway,
        logger: logger,
        courseRepositoryFactory: (_) => _FakeCourseRepository(),
        meetingRepositoryFactory: (_) => _FakeMeetingRepository(),
        sessionRepositoryFactory: (_) => _FakeSessionRepository(),
        backendIdentityVerifier: _FakeOverviewBackend(),
      ),
    );

    expect(find.text('Suas disciplinas'), findsOneWidget);
    await tester.tap(find.byKey(const Key('profile-menu')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Sair da conta'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('Sair da conta'));
    await tester.pumpAndSettle();

    // Wait for logout dialog
    await tester.pumpAndSettle(const Duration(seconds: 1));

    // Cancel logout
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();

    // User should still be logged in
    expect(gateway.signOutCalls, 0);
    expect(find.text('Suas disciplinas'), findsOneWidget);
  });
}

class _FakeAppLogger implements AppLogger {
  _FakeAppLogger();

  final events = <String>[];
  final errorContexts = <String>[];

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {
    events.add(name);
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
  }
}

final class _FakeBackendVerifier implements BackendIdentityVerifier {
  _FakeBackendVerifier({this.fails = false});

  final bool fails;
  int calls = 0;

  @override
  Future<void> verifyIdentity() async {
    calls += 1;
    if (fails) throw StateError('private backend failure');
  }
}

final class _FakeCourseBackend
    implements BackendIdentityVerifier, BackendCourseGateway {
  @override
  Future<void> verifyIdentity() async {}

  @override
  Future<List<PythonCourse>> listCourses() async => [];

  @override
  Future<PythonCourse> saveCourse(PythonCourse course) async => course;

  @override
  Future<void> deleteCourse(String courseId) async {}
}

final class _FakeOverviewBackend
    implements
        BackendIdentityVerifier,
        BackendOverviewGateway,
        BackendScheduleGateway,
        BackendUFMGSessionGateway {
  @override
  Future<void> verifyIdentity() async {}

  @override
  Future<List<PythonOverviewItem>> loadOverview() async => [];

  @override
  Future<PythonSchedule> getSchedule(String courseId) =>
      throw UnimplementedError();

  @override
  Future<PythonSchedule> saveSchedule({
    required String courseId,
    required DateTime? startsOn,
    required DateTime? endsOn,
    required List<PythonMeeting> meetings,
    required bool confirmDestructive,
  }) => throw UnimplementedError();

  @override
  Future<PythonUFMGSessionStatus> getUFMGSessionStatus() async =>
      const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: false,
      );

  @override
  Future<PythonUFMGSessionStatus> connectUFMG({
    required String username,
    required String password,
  }) => throw UnimplementedError();

  @override
  Future<PythonUFMGSessionStatus> disconnectUFMG() =>
      throw UnimplementedError();

  @override
  Future<PythonUFMGCourseImportResult> importUFMGCourses() =>
      throw UnimplementedError();

  @override
  Future<PythonUFMGScheduleImportResult> importUFMGSchedules() =>
      throw UnimplementedError();

  @override
  Future<PythonMoodleDateImportResult> importMoodleDates() =>
      throw UnimplementedError();

  @override
  Future<List<PythonMoodleDate>> listMoodleDates() async => const [];

  @override
  Future<PythonMoodleContentDiscovery> discoverMoodleContent() =>
      throw UnimplementedError();

  @override
  Future<PythonMoodleContentDiscovery> listMoodleMaterialCatalog() =>
      throw UnimplementedError();

  @override
  Future<PythonMoodleMobileCapabilities> probeMoodleMobileCapabilities() =>
      throw UnimplementedError();

  @override
  Future<PythonMoodleSyncResult> syncMoodle() => throw UnimplementedError();

  @override
  Future<List<PythonMoodleMaterialFile>> listMoodleMaterialFiles({
    required String term,
    required String courseId,
    required String sourceId,
  }) => throw UnimplementedError();

  @override
  Future<PythonUFMGSigaSyncResult> syncSiga() => throw UnimplementedError();
}

final class _FailingFullBackend
    implements
        BackendIdentityVerifier,
        BackendOverviewGateway,
        BackendCourseGateway {
  @override
  Future<void> verifyIdentity() async {}

  @override
  Future<List<PythonOverviewItem>> loadOverview() =>
      Future.error(StateError('backend unavailable'));

  @override
  Future<List<PythonCourse>> listCourses() =>
      Future.error(StateError('backend unavailable'));

  @override
  Future<PythonCourse> saveCourse(PythonCourse course) async => course;

  @override
  Future<void> deleteCourse(String courseId) async {}
}

final class _FakeCourseRepository implements CourseRepository {
  _FakeCourseRepository([this.courses = const []]);

  final List<CourseRecord> courses;

  @override
  Future<void> deleteCourse(String courseId) async {}

  @override
  Future<List<CourseRecord>> listCourses() async => List.of(courses);

  @override
  Future<void> saveCourse(CourseRecord course) async {}
}

final class _FakeMeetingRepository implements MeetingRepository {
  @override
  Future<void> deleteMeeting(String courseId, String meetingId) async {}

  @override
  Future<List<MeetingRecord>> listMeetings(String courseId) async => [];

  @override
  Future<void> saveMeeting(String courseId, MeetingRecord meeting) async {}
}

final class _FakeSessionRepository implements SessionRepository {
  @override
  Future<void> deleteSession(String courseId, String sessionId) async {}

  @override
  Future<List<SessionRecord>> listSessions(String courseId) async => [];

  @override
  Future<void> saveSession(String courseId, SessionRecord session) async {}
}

class _FakeAuthGateway implements AuthGateway {
  _FakeAuthGateway({
    AuthUser? initialUser,
    this.signInCompleter,
    this.signInFails = false,
  }) : _currentUser = initialUser {
    // Emit initial state after the stream has listeners
    _controller.onListen = () => _controller.add(_currentUser);
  }

  final _controller = StreamController<AuthUser?>.broadcast();
  final Completer<void>? signInCompleter;
  final bool signInFails;
  AuthUser? _currentUser;
  int signInCalls = 0;
  int signOutCalls = 0;

  @override
  AuthUser? get currentUser => _currentUser;

  @override
  Stream<AuthUser?> get authStateChanges => _controller.stream;

  @override
  Future<void> signInWithGoogle() async {
    signInCalls++;
    if (signInFails) throw Exception('test failure');
    await signInCompleter?.future;
    _currentUser = AuthUser(
      id: '1',
      email: 'eduardo@ufmg.br',
      displayName: 'Eduardo',
      photoUrl: 'https://example.test/photo.png',
    );
    _controller.add(_currentUser);
  }

  @override
  Future<void> signOut() async {
    signOutCalls++;
    _currentUser = null;
    _controller.add(null);
  }

  int deleteCalls = 0;
  int confirmCalls = 0;
  bool confirmCancels = false;
  final calls = <String>[];

  @override
  Future<void> confirmIdentity() async {
    confirmCalls++;
    calls.add('confirm');
    if (confirmCancels) throw IdentityNotConfirmed();
  }

  @override
  Future<void> deleteAccount() async {
    calls.add('delete');
    deleteCalls++;
    _currentUser = null;
    _controller.add(null);
  }

  Future<void> close() => _controller.close();
}

class _FirebaseCoreHostApi implements TestFirebaseCoreHostApi {
  @override
  Future<List<CoreInitializeResponse>> initializeCore() async => [];

  @override
  Future<CoreInitializeResponse> initializeApp(
    String appName,
    CoreFirebaseOptions options,
  ) async {
    return CoreInitializeResponse(
      name: appName,
      options: options,
      pluginConstants: {},
    );
  }

  @override
  Future<CoreFirebaseOptions> optionsFromResource() async {
    return CoreFirebaseOptions(
      apiKey: 'test',
      projectId: 'test',
      appId: 'test',
      messagingSenderId: 'test',
    );
  }
}

final class _FakeAdaptiveBackend extends _FakeOverviewBackend
    implements BackendUnifiedAcademicSyncGateway, BackendWarmUp {
  Object? warmUpError;
  int warmUpCalls = 0;

  @override
  Future<PythonUnifiedAcademicSyncResult> syncAllAcademicData() async =>
      syncResult();

  @override
  Future<void> warmUp() async {
    warmUpCalls++;
    if (warmUpError case final error?) throw error;
  }
}

final class _ErasureStore implements DocumentStore {
  @override
  Future<List<StoredDocument>> list(String collectionPath) async => const [];

  @override
  Future<void> deleteAll(Iterable<String> documentPaths) async {}

  @override
  Future<void> set(String documentPath, Map<String, Object?> data) async {}

  @override
  Future<void> update(String documentPath, Map<String, Object?> data) async {}
}
