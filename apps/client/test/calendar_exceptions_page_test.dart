import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/academic_repositories.dart';
import 'package:frequencia_ufmg/data/calendar_status.dart';
import 'package:frequencia_ufmg/domain/attendance.dart';
import 'package:frequencia_ufmg/features/schedule/calendar_exceptions_page.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

void main() {
  tz_data.initializeTimeZones();
  final location = tz.getLocation('America/Sao_Paulo');
  final now = DateTime.utc(2026, 8, 1, 12);
  const courseId = 'poo';

  testWidgets('uses saved sessions when the direct repository is offline', (
    tester,
  ) async {
    final saved = _session('saved', DateTime.utc(2026, 8, 3, 11), now);
    final repository = _FakeSessionRepository([])
      ..listError = StateError('offline');

    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
          initialSessions: [saved],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip('Alterar sessão de 03/08/2026'), findsOneWidget);
    expect(find.text('Não foi possível carregar o calendário.'), findsNothing);
  });

  testWidgets('marks a session as cancelled or without roll call', (
    tester,
  ) async {
    final first = _session('first', DateTime.utc(2026, 8, 3, 11), now);
    final second = _session('second', DateTime.utc(2026, 8, 5, 11), now);
    final repository = _FakeSessionRepository([first, second]);
    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: logger,
          location: location,
          now: () => now,
          idGenerator: () => 'makeup-1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Alterar sessão de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancelada/feriado'));
    await tester.pumpAndSettle();

    expect(
      repository.byId('first').calendarStatus,
      SessionCalendarStatus.cancelled,
    );
    expect(
      repository.byId('second').calendarStatus,
      SessionCalendarStatus.scheduled,
    );
    expect(find.text('Cancelada/feriado'), findsOneWidget);
    expect(
      logger.events,
      containsAllInOrder([
        'calendar_exception_started',
        'calendar_exception_succeeded',
      ]),
    );

    await tester.tap(find.byTooltip('Alterar sessão de 05/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Aula sem chamada'));
    await tester.pumpAndSettle();
    expect(
      repository.byId('second').calendarStatus,
      SessionCalendarStatus.noCall,
    );
    expect(find.text('Aula sem chamada'), findsOneWidget);

    await tester.tap(find.byTooltip('Entenda os tipos de aula'));
    await tester.pumpAndSettle();
    expect(find.text('Como as aulas entram no cálculo'), findsOneWidget);
    expect(find.textContaining('presença garantida'), findsOneWidget);
    expect(
      find.textContaining('continua aparecendo na agenda'),
      findsOneWidget,
    );
    expect(find.textContaining('agenda operacional'), findsNothing);
    await tester.tap(find.text('Entendi'));
    await tester.pumpAndSettle();
    expect(find.text('Como as aulas entram no cálculo'), findsNothing);
  });

  testWidgets('persists calendar categories through Python when enabled', (
    tester,
  ) async {
    final repository = _FakeSessionRepository([
      _session('first', DateTime.utc(2026, 8, 3, 11), now),
    ]);
    final gateway = _SessionGateway(now);
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
          sessionGateway: gateway,
          sessionWritesEnabled: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Alterar sessão de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Aula sem chamada'));
    await tester.pumpAndSettle();

    expect(gateway.calendarCalls.single, ('poo', 'first', 'no_call'));
    expect(repository.saveCalls, isEmpty);
    expect(
      repository.byId('first').calendarStatus,
      SessionCalendarStatus.scheduled,
    );
    expect(find.text('Aula sem chamada'), findsOneWidget);
  });

  testWidgets('queues a calendar status when Android loses the backend', (
    tester,
  ) async {
    final repository = _FakeSessionRepository([
      _session('first', DateTime.utc(2026, 8, 3, 11), now),
    ]);
    final logger = _RecordingAppLogger();
    final gateway = _SessionGateway(
      now,
      failure: const PythonBackendException(PythonBackendError.timeout),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: logger,
          location: location,
          now: () => now,
          sessionGateway: gateway,
          sessionWritesEnabled: true,
          androidOfflineQueueEnabled: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Alterar sessão de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Aula sem chamada'));
    await tester.pumpAndSettle();

    expect(
      repository.saveCalls.single.calendarStatus,
      SessionCalendarStatus.noCall,
    );
    expect(
      find.text(
        'Salvo no aparelho. A sincronização continuará automaticamente.',
      ),
      findsOneWidget,
    );
    expect(logger.events, contains('android_offline_calendar_status_queued'));
  });

  testWidgets(
    'queues a calendar status when offline prevents credential acquisition',
    (tester) async {
      final repository = _FakeSessionRepository([
        _session('first', DateTime.utc(2026, 8, 3, 11), now),
      ]);
      final logger = _RecordingAppLogger();
      final gateway = _SessionGateway(
        now,
        failure: const PythonBackendException(
          PythonBackendError.credentialsUnavailable,
          credential: PythonBackendCredential.appCheck,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CalendarExceptionsPage(
            courseId: courseId,
            repository: repository,
            logger: logger,
            location: location,
            now: () => now,
            sessionGateway: gateway,
            sessionWritesEnabled: true,
            androidOfflineQueueEnabled: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Alterar sessão de 03/08/2026'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Aula sem chamada'));
      await tester.pumpAndSettle();

      expect(
        repository.saveCalls.single.calendarStatus,
        SessionCalendarStatus.noCall,
      );
      expect(
        find.text(
          'Salvo no aparelho. A sincronização continuará automaticamente.',
        ),
        findsOneWidget,
      );
      expect(logger.events, contains('android_offline_calendar_status_queued'));
    },
  );

  testWidgets('observes a rejected offline calendar delivery', (tester) async {
    final repository = _FakeSessionRepository([
      _session('first', DateTime.utc(2026, 8, 3, 11), now),
    ])..saveError = StateError('delivery rejected');
    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: logger,
          location: location,
          now: () => now,
          sessionGateway: _SessionGateway(
            now,
            failure: const PythonBackendException(PythonBackendError.timeout),
          ),
          sessionWritesEnabled: true,
          androidOfflineQueueEnabled: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Alterar sessão de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Aula sem chamada'));
    await tester.pumpAndSettle();

    expect(
      logger.errorContexts,
      contains('android_offline_calendar_status_delivery'),
    );
  });

  testWidgets('adds and removes an evaluative activity independently', (
    tester,
  ) async {
    final repository = _FakeSessionRepository([
      _session('first', DateTime.utc(2026, 8, 3, 11), now),
    ]);
    final logger = _RecordingAppLogger();
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: logger,
          location: location,
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Editar avaliação de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Cancelar'));
    await tester.pumpAndSettle();
    expect(repository.byId('first').assessmentTitle, isNull);

    await tester.tap(find.byTooltip('Editar avaliação de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('assessment-title')),
      'Prova 1',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Salvar'));
    await tester.pumpAndSettle();

    expect(repository.byId('first').assessmentTitle, 'Prova 1');
    expect(find.textContaining('Avaliação: Prova 1'), findsOneWidget);
    expect(
      logger.events,
      containsAllInOrder([
        'assessment_update_started',
        'assessment_update_succeeded',
      ]),
    );

    repository.saveError = StateError('offline');
    await tester.tap(find.byTooltip('Editar avaliação de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('assessment-title')),
      'Prova alterada',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Salvar'));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível salvar a avaliação.'), findsOneWidget);
    expect(repository.byId('first').assessmentTitle, 'Prova 1');
    repository.saveError = null;

    await tester.tap(find.byTooltip('Editar avaliação de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('assessment-title')), '');
    await tester.tap(find.widgetWithText(FilledButton, 'Salvar'));
    await tester.pumpAndSettle();
    expect(repository.byId('first').assessmentTitle, isNull);
  });

  testWidgets('restores a calendar exception without losing attendance data', (
    tester,
  ) async {
    final cancelled = _session(
      'first',
      DateTime.utc(2026, 8, 3, 11),
      now,
      status: SessionCalendarStatus.cancelled,
      attendanceStatus: SituacaoFrequencia.present,
      absences: 0,
    );
    final repository = _FakeSessionRepository([cancelled]);
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
          idGenerator: () => 'makeup-1',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Alterar sessão de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Restaurar aula'));
    await tester.pumpAndSettle();

    final restored = repository.byId('first');
    expect(restored.calendarStatus, SessionCalendarStatus.scheduled);
    expect(restored.attendanceStatus, SituacaoFrequencia.present);
    expect(restored.absences, 0);
    expect(restored.createdAt, cancelled.createdAt);
  });

  testWidgets('adds and validates a makeup session', (tester) async {
    final repository = _FakeSessionRepository([]);
    final pickers = _Pickers();
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
          idGenerator: () => 'makeup-1',
          pickDate: pickers.pickDate,
          pickTime: pickers.pickTime,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Nenhuma aula cadastrada'), findsOneWidget);

    await tester.tap(find.byKey(const Key('add-makeup-session')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
    await tester.pumpAndSettle();
    expect(find.text('Escolha a data.'), findsOneWidget);
    expect(find.text('Escolha o horário de início.'), findsOneWidget);

    // Dismissed pickers keep the fields empty.
    await tester.tap(find.byKey(const Key('makeup-date')));
    await tester.tap(find.byKey(const Key('makeup-start')));
    await tester.pumpAndSettle();
    expect(find.text('Escolha a data.'), findsOneWidget);

    await pickers.choose(
      tester,
      DateTime(2026, 8, 4),
      const TimeOfDay(hour: 14, minute: 0),
    );
    expect(find.text('Escolha a data.'), findsNothing);
    expect(find.text('04/08/2026'), findsOneWidget);
    expect(find.text('14:00'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
    await tester.pumpAndSettle();

    final added = repository.byId('makeup-1');
    expect(added.calendarStatus, SessionCalendarStatus.makeup);
    expect(added.startsAt, DateTime.utc(2026, 8, 4, 17));
    expect(added.endsAt, DateTime.utc(2026, 8, 4, 18, 40));
    expect(find.text('Reposição'), findsOneWidget);

    await tester.tap(find.byTooltip('Alterar sessão de 04/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancelada/feriado'));
    await tester.pumpAndSettle();
    expect(
      repository.byId('makeup-1').calendarStatus,
      SessionCalendarStatus.cancelled,
    );
  });

  testWidgets('recovers from load and status update failures', (tester) async {
    final repository = _FakeSessionRepository([
      _session('first', DateTime.utc(2026, 8, 3, 11), now),
    ])..listError = StateError('offline');
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível carregar as aulas.'), findsOneWidget);

    repository.listError = null;
    await tester.tap(find.text('Tentar novamente'));
    await tester.pumpAndSettle();
    repository.saveError = StateError('offline');
    await tester.tap(find.byTooltip('Alterar sessão de 03/08/2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancelada/feriado'));
    await tester.pumpAndSettle();
    expect(find.text('Não foi possível alterar a sessão.'), findsOneWidget);
    expect(
      repository.byId('first').calendarStatus,
      SessionCalendarStatus.scheduled,
    );
  });

  testWidgets(
    'rejects past and failed makeup sessions and edits configuration',
    (tester) async {
      final repository = _FakeSessionRepository([]);
      final pickers = _Pickers();
      await tester.pumpWidget(
        MaterialApp(
          home: CalendarExceptionsPage(
            courseId: courseId,
            repository: repository,
            logger: _RecordingAppLogger(),
            location: location,
            now: () => now,
            pickDate: pickers.pickDate,
            pickTime: pickers.pickTime,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-makeup-session')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('makeup-calls-1')));
      await tester.pumpAndSettle();
      expect(find.text('1 chamada'), findsWidgets);
      expect(find.text('1 chamadas'), findsNothing);
      await tester.tap(find.text('2 chamadas').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('makeup-lessons')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1 aulas').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('makeup-lessons')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('4 aulas').last);
      await tester.pumpAndSettle();

      await pickers.choose(
        tester,
        DateTime(2026, 7, 1),
        const TimeOfDay(hour: 8, minute: 0),
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
      await tester.pumpAndSettle();
      expect(find.text('A reposição precisa estar no futuro.'), findsOneWidget);

      repository.saveError = StateError('offline');
      pickers.date = DateTime(2099, 1, 5);
      await tester.tap(find.byKey(const Key('makeup-date-picker')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
      await tester.pumpAndSettle();
      expect(
        find.text('Não foi possível adicionar a reposição.'),
        findsOneWidget,
      );

      repository.saveError = null;
      await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
      await tester.pumpAndSettle();
      expect(repository.sessions.single.id, startsWith('makeup-'));
      expect(repository.sessions.single.lessonCount, QuantidadeAulas.four);
    },
  );

  testWidgets('rejects makeup sessions overlapping an active session', (
    tester,
  ) async {
    final weekly = _session('weekly', DateTime.utc(2099, 1, 5, 11), now);
    final cancelled = _session(
      'cancelled',
      DateTime.utc(2099, 1, 6, 11),
      now,
      status: SessionCalendarStatus.cancelled,
    );
    final repository = _FakeSessionRepository([weekly, cancelled]);
    final pickers = _Pickers();
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
          idGenerator: () => 'makeup-1',
          pickDate: pickers.pickDate,
          pickTime: pickers.pickTime,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('add-makeup-session')));
    await tester.pumpAndSettle();
    // 09:00 BRT (12:00Z) conflita com a aula das 08:00-09:40 BRT (11:00-12:40Z)
    await pickers.choose(
      tester,
      DateTime(2099, 1, 5),
      const TimeOfDay(hour: 9, minute: 0),
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
    await tester.pumpAndSettle();
    expect(
      find.text('Conflita com programada de 05/01/2099 às 08:00.'),
      findsOneWidget,
    );
    expect(repository.sessions.length, 2); // apenas as iniciais, nada salvo

    // 10:00 BRT em outro dia nao conflita (a sessao cancelada nao bloqueia)
    await pickers.choose(
      tester,
      DateTime(2099, 1, 6),
      const TimeOfDay(hour: 10, minute: 0),
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Conflita com'), findsNothing);
    expect(repository.sessions.length, 3);
    expect(repository.sessions.last.id, 'makeup-1');
  });

  testWidgets('makeup dialog fills date and time via pickers (CW22)', (
    tester,
  ) async {
    final repository = _FakeSessionRepository([]);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('pt', 'BR'),
        supportedLocales: const [Locale('pt', 'BR')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-makeup-session')));
    await tester.pumpAndSettle();

    // Nothing is typed: both fields are read-only and open the pickers.
    for (final key in const ['makeup-date', 'makeup-start']) {
      expect(
        tester
            .widget<TextField>(
              find.descendant(
                of: find.byKey(Key(key)),
                matching: find.byType(TextField),
              ),
            )
            .readOnly,
        isTrue,
      );
    }
    expect(find.text('AAAA-MM-DD'), findsNothing);

    // date picker: abre no mês atual (08/2026) e escolhe o dia 20
    await tester.tap(find.byKey(const Key('makeup-date-picker')));
    await tester.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await tester.tap(find.text('20').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('makeup-date')))
          .controller!
          .text,
      '20/08/2026',
    );

    // time picker: abre e confirma, preenchendo o campo formatado
    await tester.tap(find.byKey(const Key('makeup-start-picker')));
    await tester.pumpAndSettle();
    expect(find.byType(TimePickerDialog), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('makeup-start')))
          .controller!
          .text,
      '08:00',
    );
  });

  testWidgets(
    'jump-to-next-session scrolls the list to the upcoming class (CW21)',
    (tester) async {
      final currentNow = DateTime.utc(2026, 8, 20, 12); // 20/08 09:00 BRT
      final sessions = [
        for (var day = 1; day <= 30; day++)
          _session('s$day', DateTime.utc(2026, 8, day, 11), currentNow),
      ];
      final repository = _FakeSessionRepository(sessions);
      await tester.pumpWidget(
        MaterialApp(
          home: CalendarExceptionsPage(
            courseId: courseId,
            repository: repository,
            logger: _RecordingAppLogger(),
            location: location,
            now: () => currentNow,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // proxima aula: 21/08 (a de 20/08 11:00Z ja passou); a lista ja abre
      // nela. Volta ao topo e usa o atalho.
      final target = find.text('21/08/2026 • 08:00');
      expect(target, findsOneWidget);
      await tester.drag(find.byType(ListView), const Offset(0, 5000));
      await tester.pumpAndSettle();
      expect(target, findsNothing);

      await tester.tap(find.byKey(const Key('jump-to-next-session')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      expect(target, findsOneWidget);
      final top = tester.getTopLeft(target).dy;
      expect(top, greaterThanOrEqualTo(0));
      expect(top, lessThan(600));
    },
  );

  testWidgets('assessment editor shows course and date context (CW14)', (
    tester,
  ) async {
    final repository = _FakeSessionRepository([
      _session('first', DateTime.utc(2026, 8, 3, 11), now),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          courseName: 'POO',
          repository: repository,
          logger: _RecordingAppLogger(),
          location: location,
          now: () => now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Editar avaliação de 03/08/2026'));
    await tester.pumpAndSettle();
    expect(find.text('POO • 03/08/2026 • 08:00'), findsOneWidget);
  });

  testWidgets(
    'jump-to-next-session falls back to the last class when all are past (CW21)',
    (tester) async {
      final currentNow = DateTime.utc(2026, 8, 20, 12);
      final sessions = [
        for (var day = 1; day <= 3; day++)
          _session('s$day', DateTime.utc(2026, 8, day, 11), currentNow),
      ];
      final repository = _FakeSessionRepository(sessions);
      await tester.pumpWidget(
        MaterialApp(
          home: CalendarExceptionsPage(
            courseId: courseId,
            repository: repository,
            logger: _RecordingAppLogger(),
            location: location,
            now: () => currentNow,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final target = find.text('03/08/2026 • 08:00');
      await tester.tap(find.byKey(const Key('jump-to-next-session')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(target, findsOneWidget);
      final top = tester.getTopLeft(target).dy;
      expect(top, greaterThanOrEqualTo(0));
      expect(top, lessThan(600));
    },
  );
  testWidgets(
    'makeup overlapping a class of another discipline is rejected (CW23)',
    (tester) async {
      final repository = _FakeSessionRepository([])
        ..otherByCourse['calc'] = [
          _session('calc-class', DateTime.utc(2099, 1, 5, 11), now),
        ]
        ..otherByCourse['remote'] = [
          _session('remote-class', DateTime.utc(2099, 1, 7, 11), now),
        ];
      final pickers = _Pickers();
      CourseRecord other(String id, String name, CourseModality modality) =>
          CourseRecord(
            id: id,
            code: id.toUpperCase(),
            name: name,
            workload: 60,
            term: '2099-1',
            modality: modality,
            createdAt: now,
            updatedAt: now,
          );
      await tester.pumpWidget(
        MaterialApp(
          home: CalendarExceptionsPage(
            courseId: courseId,
            repository: repository,
            logger: _RecordingAppLogger(),
            location: location,
            now: () => now,
            idGenerator: () => 'makeup-1',
            otherCourses: [
              other('remote', 'EAD', CourseModality.online),
              other('calc', 'Cálculo', CourseModality.inPerson),
            ],
            pickDate: pickers.pickDate,
            pickTime: pickers.pickTime,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-makeup-session')));
      await tester.pumpAndSettle();

      await pickers.choose(
        tester,
        DateTime(2099, 1, 5),
        const TimeOfDay(hour: 9, minute: 0),
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
      await tester.pumpAndSettle();
      expect(
        find.text('Conflita com aula de Cálculo em 05/01/2099 às 08:00.'),
        findsOneWidget,
      );
      expect(repository.saveCalls, isEmpty);
      // Online disciplines do not occupy physical time and are not read.
      expect(repository.listedCourses, isNot(contains('remote')));

      repository.failingCourses.add('calc');
      pickers.date = DateTime(2099, 1, 7);
      await tester.tap(find.byKey(const Key('makeup-date-picker')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Não foi possível conferir as aulas das outras disciplinas. '
          'Tente novamente.',
        ),
        findsOneWidget,
      );
      expect(repository.saveCalls, isEmpty);

      repository.failingCourses.clear();
      await tester.tap(find.widgetWithText(FilledButton, 'Adicionar'));
      await tester.pumpAndSettle();
      expect(repository.saveCalls.single.id, 'makeup-1');
    },
  );

  testWidgets(
    'shows the course and separates class type from attendance (CW07/CW14)',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final currentNow = DateTime.utc(2026, 8, 20, 12);
      final sessions = [
        for (var day = 1; day <= 7; day++)
          _session('s$day', DateTime.utc(2026, 8, day, 11), currentNow),
      ];
      sessions[0] = _session(
        's1',
        DateTime.utc(2026, 8, 1, 11),
        currentNow,
        attendanceStatus: SituacaoFrequencia.present,
        absences: 0,
      );
      sessions[1] = _session(
        's2',
        DateTime.utc(2026, 8, 2, 11),
        currentNow,
        attendanceStatus: SituacaoFrequencia.arrivedLate,
        absences: 1,
      );
      sessions[2] = _session(
        's3',
        DateTime.utc(2026, 8, 3, 11),
        currentNow,
        attendanceStatus: SituacaoFrequencia.leftEarly,
        absences: 1,
      );
      sessions[3] = _session(
        's4',
        DateTime.utc(2026, 8, 4, 11),
        currentNow,
        attendanceStatus: SituacaoFrequencia.absent,
        absences: 2,
      );
      sessions[4] = _session(
        's5',
        DateTime.utc(2026, 8, 5, 11),
        currentNow,
        status: SessionCalendarStatus.noCall,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CalendarExceptionsPage(
            courseId: courseId,
            courseName: 'POO',
            repository: _FakeSessionRepository(sessions),
            logger: _RecordingAppLogger(),
            location: location,
            now: () => currentNow,
            initialSessionId: 's1',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('calendar-exceptions-course')),
        findsOneWidget,
      );
      expect(find.text('POO'), findsOneWidget);
      expect(find.text('Programada • Presente (0 faltas)'), findsOneWidget);
      expect(
        find.text('Programada • Chegou atrasado (1 falta)'),
        findsOneWidget,
      );
      expect(
        find.text('Programada • Saiu mais cedo (1 falta)'),
        findsOneWidget,
      );
      expect(find.text('Programada • Ausente (2 faltas)'), findsOneWidget);
      expect(find.text('Aula sem chamada'), findsOneWidget);
      expect(find.text('Programada • Frequência não informada'), findsWidgets);
    },
  );

  testWidgets(
    'opens positioned at the chosen session and hides attendance without roll call (CW21)',
    (tester) async {
      final currentNow = DateTime.utc(2026, 8, 20, 12);
      final sessions = [
        for (var day = 1; day <= 30; day++)
          _session('s$day', DateTime.utc(2026, 8, day, 11), currentNow),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: CalendarExceptionsPage(
            courseId: courseId,
            repository: _FakeSessionRepository(sessions),
            logger: _RecordingAppLogger(),
            location: location,
            now: () => currentNow,
            tracksAttendance: false,
            initialSessionId: 's27',
          ),
        ),
      );
      await tester.pumpAndSettle();
      final target = find.text('27/08/2026 • 08:00');
      expect(target, findsOneWidget);
      expect(find.text('01/08/2026 • 08:00'), findsNothing);
      expect(find.textContaining('Frequência'), findsNothing);
      expect(find.textContaining('Programada •'), findsNothing);
    },
  );

  testWidgets('general access opens at the next class (CW21)', (tester) async {
    final currentNow = DateTime.utc(2026, 8, 20, 12);
    final sessions = [
      for (var day = 1; day <= 30; day++)
        _session('s$day', DateTime.utc(2026, 8, day, 11), currentNow),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: CalendarExceptionsPage(
          courseId: courseId,
          repository: _FakeSessionRepository(sessions),
          logger: _RecordingAppLogger(),
          location: location,
          now: () => currentNow,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final target = find.text('21/08/2026 • 08:00');
    expect(target, findsOneWidget);
    expect(find.text('01/08/2026 • 08:00'), findsNothing);
    // Future classes have no attendance result yet.
    expect(find.text('Programada'), findsWidgets);
  });
}

final class _Pickers {
  DateTime? date;
  TimeOfDay? time;

  Future<DateTime?> pickDate(BuildContext _, DateTime _) async => date;

  Future<TimeOfDay?> pickTime(BuildContext _, TimeOfDay _) async => time;

  Future<void> choose(WidgetTester tester, DateTime day, TimeOfDay at) async {
    date = day;
    time = at;
    await tester.tap(find.byKey(const Key('makeup-date')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('makeup-start')));
    await tester.pumpAndSettle();
  }
}

SessionRecord _session(
  String id,
  DateTime startsAt,
  DateTime now, {
  SessionCalendarStatus status = SessionCalendarStatus.scheduled,
  SituacaoFrequencia? attendanceStatus,
  int? absences,
}) => SessionRecord(
  id: id,
  startsAt: startsAt,
  endsAt: startsAt.add(const Duration(minutes: 100)),
  lessonCount: QuantidadeAulas.two,
  callCount: NumeroChamadas.one,
  attendanceStatus: attendanceStatus,
  absences: absences,
  calendarStatus: status,
  createdAt: now,
  updatedAt: now,
);

SessionRecord _copySession(
  SessionRecord source, {
  required SessionCalendarStatus calendarStatus,
  required DateTime updatedAt,
}) => SessionRecord(
  id: source.id,
  startsAt: source.startsAt,
  endsAt: source.endsAt,
  lessonCount: source.lessonCount,
  callCount: source.callCount,
  firstPing: source.firstPing,
  secondPing: source.secondPing,
  attendanceStatus: source.attendanceStatus,
  absences: source.absences,
  calendarStatus: calendarStatus,
  assessmentTitle: source.assessmentTitle,
  createdAt: source.createdAt,
  updatedAt: updatedAt,
);

final class _FakeSessionRepository
    implements SessionRepository, OfflineSessionMutationQueue {
  _FakeSessionRepository(List<SessionRecord> sessions)
    : sessions = [...sessions];

  final List<SessionRecord> sessions;
  Object? listError;
  Object? saveError;
  final saveCalls = <SessionRecord>[];
  final otherByCourse = <String, List<SessionRecord>>{};
  final failingCourses = <String>{};
  final listedCourses = <String>[];

  SessionRecord byId(String id) =>
      sessions.singleWhere((item) => item.id == id);

  @override
  Future<void> deleteSession(String courseId, String sessionId) async {}

  @override
  Future<List<SessionRecord>> listSessions(String courseId) async {
    listedCourses.add(courseId);
    if (listError case final error?) throw error;
    if (failingCourses.contains(courseId)) throw StateError('offline');
    return [...(otherByCourse[courseId] ?? sessions)];
  }

  @override
  Future<void> saveSession(String courseId, SessionRecord session) async {
    if (saveError case final error?) throw error;
    saveCalls.add(session);
    sessions.removeWhere((item) => item.id == session.id);
    sessions.add(session);
  }

  @override
  Future<void> patchAttendance(
    String courseId,
    String sessionId, {
    required SituacaoFrequencia status,
    required int? absences,
    required DateTime updatedAt,
  }) => throw UnimplementedError();

  @override
  Future<void> patchCalendarStatus(
    String courseId,
    String sessionId, {
    required SessionCalendarStatus status,
    required DateTime updatedAt,
  }) => saveSession(
    courseId,
    _copySession(byId(sessionId), calendarStatus: status, updatedAt: updatedAt),
  );
}

final class _SessionGateway implements BackendSessionGateway {
  _SessionGateway(this.updatedAt, {this.failure});

  final DateTime updatedAt;
  final Object? failure;
  final calendarCalls = <(String, String, String)>[];

  @override
  Future<PythonCalendarStatusMutation> saveCalendarStatus({
    required String courseId,
    required String sessionId,
    required String calendarStatus,
  }) async {
    if (failure case final error?) throw error;
    calendarCalls.add((courseId, sessionId, calendarStatus));
    return PythonCalendarStatusMutation(
      calendarStatus: calendarStatus,
      updatedAt: updatedAt,
    );
  }

  @override
  Future<PythonAttendanceMutation> saveAttendance({
    required String courseId,
    required String sessionId,
    required String status,
    required int maximumAbsences,
    required bool useDefaultAbsences,
    int? correctedAbsences,
  }) => throw UnimplementedError();
}

final class _RecordingAppLogger implements AppLogger {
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
  }) async => errorContexts.add(context);
}
