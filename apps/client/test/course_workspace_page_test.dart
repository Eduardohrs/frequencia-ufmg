import 'package:flutter/rendering.dart';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'package:frequencia_ufmg/data/course_activity_snapshot_cache.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:frequencia_ufmg/data/material_file_cache.dart';
import 'package:frequencia_ufmg/features/activities/course_workspace_page.dart';
import 'package:frequencia_ufmg/observability/firestore_app_logger.dart';
import 'package:frequencia_ufmg/observability/operational_log_store.dart';
import 'package:timezone/data/latest.dart' as tz;

final now = DateTime.utc(2026, 10, 28, 12);
final course = CourseRecord(
  id: 'poo',
  code: 'ELE631',
  name: 'POO',
  workload: 60,
  term: '2026-2',
  createdAt: now,
  updatedAt: now,
);
final activity = PythonMoodleActivity(
  id: '20',
  title: 'Protótipo',
  kind: 'assign',
  url: Uri.parse('https://virtual.ufmg.br/20262/mod/assign/view.php?id=20'),
);
PythonMoodleDate date(String id, String title) => PythonMoodleDate(
  id: id,
  courseId: 'poo',
  courseCode: 'ELE631',
  title: title,
  dueAt: now.add(const Duration(days: 2)),
  kind: 'assignment',
);

void main() {
  tz.initializeTimeZones();

  test('Moodle ISO instants are shown in São Paulo time, one per line', () {
    expect(
      readableDatesText(
        'Disponível a partir de: 2026-08-18T16:12:00+00:00 '
        'Vencimento: 2026-09-28T02:59:00+00:00',
      ),
      'Disponível a partir de: 18/08/2026 13:12\nVencimento: 27/09/2026 23:59',
    );
    expect(
      readableDatesText('Prazo final: 2026-12-01T12:00Z'),
      'Prazo final: 01/12/2026 09:00',
    );
    expect(readableDatesText('Vencimento: amanhã'), 'Vencimento: amanhã');
  });
  for (final width in [320.0, 390.0, 1200.0]) {
    testWidgets(
      'complete opening and deadline remain readable online and from cache at $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SharedPreferencesAsyncPlatform.instance =
            InMemorySharedPreferencesAsync.empty();
        const dates =
            'Aberto: segunda-feira, 2 de novembro de 2026, 00:00\nVencimento: quinta-feira, 5 de novembro de 2026, 23:59';
        final gateway = _Gateway()
          ..detail = PythonMoodleActivityDetail(
            activity: activity,
            description: 'Enunciado salvo',
            datesText: dates,
            hasDueDate: true,
            submissionState: 'submitted',
            submissionText: 'Enviado para avaliação',
            files: [],
            attachmentCount: 0,
            term: '2026-2',
          );
        final logs = _Logs();
        for (final offline in [false, true]) {
          if (offline) {
            gateway.readError = StateError('unavailable after snapshot');
          }
          await tester.pumpWidget(
            _app(gateway, logs, userId: 'long-deadline-owner'),
          );
          await tester.pumpAndSettle();
          final text = find.text(dates);
          expect(text, findsOneWidget);
          final paragraph = tester.renderObject<RenderParagraph>(text);
          expect(paragraph.didExceedMaxLines, isFalse);
          expect(
            paragraph.getBoxesForSelection(
              const TextSelection(
                baseOffset: dates.length - 5,
                extentOffset: dates.length,
              ),
            ),
            isNotEmpty,
          );
          expect(
            find.textContaining(offline ? 'Cópia local:' : 'Atualizado:'),
            findsOneWidget,
          );
          expect(gateway.detailCalls, 0);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        }
      },
    );
  }
  for (final hasDue in [false, true]) {
    testWidgets(
      'activity summary exposes saved submission and known deadline without opening Moodle ($hasDue)',
      (tester) async {
        final gateway = _Gateway()
          ..detail = PythonMoodleActivityDetail(
            activity: activity,
            description: 'Enunciado salvo',
            datesText: hasDue ? 'Vencimento: 05/11/2026 23:59' : '',
            hasDueDate: hasDue,
            submissionState: 'submitted',
            submissionText: hasDue ? 'Enviado para avaliação' : '',
            files: [],
            attachmentCount: 0,
            term: '2026-2',
          );
        await tester.pumpWidget(_app(gateway, _Logs()));
        await tester.pumpAndSettle();
        expect(
          find.text(
            hasDue ? 'Envio: Enviado para avaliação' : 'Envio: não informado',
          ),
          findsOneWidget,
        );
        expect(
          find.text('Vencimento: 05/11/2026 23:59'),
          hasDue ? findsOneWidget : findsNothing,
        );
        expect(find.textContaining('Atualizado:'), findsOneWidget);
        expect(gateway.detailCalls, 0);
      },
    );
  }
  testWidgets(
    'first failed sync does not promise a cache and a valid empty snapshot remains valid',
    (tester) async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final logs = _Logs();
      final gateway = _Gateway()..readError = StateError('offline');
      await tester.pumpWidget(_app(gateway, logs, userId: 'new-user'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Não foi possível carregar. Ainda não há dados salvos desta seção.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('última cópia salva'), findsNothing);
      gateway.readError = null;
      gateway.activities = [];
      await tester.tap(find.text('Tentar novamente'));
      await tester.pumpAndSettle();
      expect(
        find.text('Nenhuma atividade disponível nesta disciplina.'),
        findsOneWidget,
      );
      expect(find.textContaining('Não foi possível'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      gateway.readError = StateError('offline again');
      await tester.pumpWidget(_app(gateway, logs, userId: 'new-user'));
      await tester.pumpAndSettle();
      expect(
        find.text('Não foi possível atualizar. Exibindo a última cópia salva.'),
        findsOneWidget,
      );
      expect(
        find.text('Nenhuma atividade disponível nesta disciplina.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('plan cache failure is logged without blocking server plan', (
    tester,
  ) async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    final logs = _Logs();
    await tester.pumpWidget(
      _app(_Gateway(), logs, userId: 'owner', cache: _BrokenPlanCache()),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Plano'));
    await tester.pumpAndSettle();
    expect(find.text('Soma das notas'), findsOneWidget);
    final errors = logs.documents
        .where((d) => d['event'] == 'app_exception')
        .toList();
    expect(
      errors.where((d) => '${d['errorDetails']}'.contains('plan_cache_read')),
      isNotEmpty,
    );
    expect(
      errors.where((d) => '${d['errorDetails']}'.contains('plan_cache_write')),
      isNotEmpty,
    );
  });
  testWidgets(
    'plan remains readable after a fresh page opens without backend',
    (tester) async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final logs = _Logs();
      await tester.pumpWidget(_app(_Gateway(), logs, userId: 'owner'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(find.text('Soma das notas'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        _app(
          _Gateway()..readError = StateError('offline'),
          logs,
          userId: 'owner',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(find.text('Cópia local do plano de ensino.'), findsOneWidget);
      expect(find.text('Soma das notas'), findsOneWidget);
      await tester.tap(find.text('Cronograma (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Revisão'), findsOneWidget);
    },
  );
  testWidgets(
    'manual plan review pauses only this course and retains data on failed writes',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final gateway = _PolicyGateway();
      final logs = _Logs();
      await tester.pumpWidget(_app(gateway, logs));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace-plan-menu')), findsOneWidget);
      Future<void> openSyncDialog() async {
        await tester.tap(find.byKey(const Key('workspace-plan-menu')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('workspace-plan-toggle-sync-pause')),
        );
        await tester.pumpAndSettle();
      }

      await openSyncDialog();
      await tester.tap(find.byKey(const Key('course-plan-sync-paused')));
      await tester.pumpAndSettle();
      expect(gateway.paused, isTrue);
      await openSyncDialog();
      expect(find.text('Busca pausada por você.'), findsOneWidget);
      await tester.tap(find.text('Fechar'));
      await tester.pumpAndSettle();
      gateway.failWrite = true;
      await openSyncDialog();
      await tester.tap(find.byKey(const Key('course-plan-sync-paused')));
      await tester.pumpAndSettle();
      expect(
        find.text('Não foi possível salvar essa preferência.'),
        findsOneWidget,
      );
      expect(gateway.paused, isTrue);
      await tester.pumpWidget(const SizedBox());
      gateway.failRead = true;
      await tester.pumpWidget(_app(gateway, logs));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(find.text('Soma das notas'), findsOneWidget);
    },
  );

  testWidgets(
    'failure opening synchronization leaves the saved activity available',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: CourseWorkspacePage(
            course: course,
            gateway: _Gateway(),
            logger: FirestoreAppLogger(
              store: _Logs(),
              currentUserId: () => 'owner',
              platform: 'web',
            ),
            now: () => now,
            onConnect: () async => throw StateError('route unavailable'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sincronizar Moodle'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Não foi possível abrir a sincronização'),
        findsOneWidget,
      );
      expect(find.text('Protótipo'), findsOneWidget);
    },
  );
  testWidgets(
    'a fresh page opens the saved activity after restart with backend and Moodle unavailable',
    (tester) async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final logs = _Logs();
      final gateway = _Gateway();
      await tester.pumpWidget(_app(gateway, logs, userId: 'owner'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Atualizado:'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      final offline = _Gateway()
        ..readError = StateError('server unavailable')
        ..detailError = StateError('server unavailable');
      await tester.pumpWidget(_app(offline, logs, userId: 'owner'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Cópia local:'), findsOneWidget);
      expect(find.text('Protótipo'), findsOneWidget);
      await tester.tap(find.text('Protótipo'));
      await tester.pumpAndSettle();
      expect(find.text('Enunciado completo'), findsOneWidget);
      expect(offline.detailCalls, 0);
      await tester.tap(find.byTooltip('Fechar atividade'));
      await tester.pumpAndSettle();
      expect(
        logs.documents.any(
          (d) => d['event'] == 'course_activity_open_succeeded',
        ),
        isTrue,
      );
      final saved = await CourseActivitySnapshotCache().read(
        'owner',
        'poo',
        '2026-2',
      );
      expect(saved!.details.single.description, 'Enunciado completo');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.pumpWidget(_app(offline, logs, userId: 'different'));
      await tester.pumpAndSettle();
      expect(find.text('Protótipo'), findsNothing);
      expect(find.textContaining('Não foi possível carregar'), findsOneWidget);
    },
  );
  testWidgets(
    'cache failures are diagnosed without blocking the saved server snapshot',
    (tester) async {
      final logs = _Logs();
      await tester.pumpWidget(
        _app(_Gateway(), logs, userId: 'owner', cache: _BrokenSnapshotCache()),
      );
      await tester.pumpAndSettle();
      expect(find.text('Protótipo'), findsOneWidget);
      expect(
        find.textContaining('Não foi possível salvar no aparelho'),
        findsOneWidget,
      );
      final errors = logs.documents
          .where((d) => d['event'] == 'app_exception')
          .map((d) => jsonDecode(d['errorDetails']! as String))
          .toList();
      expect(
        errors.any(
          (d) =>
              d['context'] == 'activity_snapshot_cache_read' ||
              d['stage'] == 'activity_snapshot_cache_read',
        ),
        isTrue,
      );
      expect(
        logs.documents.where((d) => d['event'] == 'app_exception'),
        hasLength(2),
      );
    },
  );
  testWidgets(
    'plan dates use local readable dates and retain unknown source labels',
    (tester) async {
      final gateway = _Gateway()
        ..plan = {
          'criteria': [],
          'schedule': [
            {
              'subject': 'Data a definir',
              'date': 'A definir',
              'starts_at': '19:00',
            },
          ],
          'assessments': [
            {
              'title': 'Prova',
              'scheduled_at': '2026-11-02T22:00:00Z',
              'value': '30',
            },
          ],
        };
      await tester.pumpWidget(_app(gateway, _Logs()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Avaliações (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cronograma (1)'));
      await tester.pumpAndSettle();
      expect(find.text('02/11/2026 19:00 · Valor: 30'), findsOneWidget);
      expect(find.text('A definir · 19:00'), findsOneWidget);
    },
  );
  testWidgets(
    'attachment authorization failure leaves assignment content usable',
    (tester) async {
      final gateway = _Gateway()
        ..detail = PythonMoodleActivityDetail(
          activity: activity,
          description: 'Texto preservado',
          datesText: '',
          hasDueDate: false,
          submissionState: 'unknown',
          submissionText: '',
          files: [],
          attachmentCount: 1,
          term: '2026-2',
        );
      await tester.pumpWidget(_app(gateway, _Logs()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Protótipo'));
      await tester.pumpAndSettle();
      expect(find.text('Texto preservado'), findsOneWidget);
      expect(gateway.detailCalls, 0);
      await tester.tap(find.text('instructions.pdf'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Não foi possível baixar os anexos.'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Fechar atividade'));
      await tester.pumpAndSettle();
    },
  );
  testWidgets(
    'course workspace reads activities, edits independent deadlines and shows full plan',
    (tester) async {
      final gateway = _Gateway();
      final store = _Logs();
      await tester.pumpWidget(_app(gateway, store));
      await tester.pumpAndSettle();
      expect(find.text('Protótipo'), findsOneWidget);
      await tester.tap(find.text('Protótipo'));
      await tester.pumpAndSettle();
      expect(find.text('Enunciado completo'), findsOneWidget);
      expect(find.text('Nenhum envio feito'), findsOneWidget);
      await tester.tap(find.byTooltip('Fechar atividade'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('workspace-add-date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(find.text('Informe um título'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('workspace-date-title')),
        'Prazo pessoal',
      );
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Questionário').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('workspace-pick-date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('workspace-pick-time')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(find.text('Prazo pessoal'), findsOneWidget);
      expect(gateway.dates.last.id, startsWith('manual-'));
      await tester.tap(find.text('Prova importada'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('workspace-date-edit')), findsOneWidget);
      await tester.tap(find.byKey(const Key('workspace-date-edit')));
      await tester.pumpAndSettle();
      expect(
        find.text('Sua correção será preservada nas próximas sincronizações.'),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('workspace-date-title')),
        'Correção pessoal',
      );
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(gateway.dates.first.title, 'Correção pessoal');
      await tester.tap(find.text('Prazo pessoal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Excluir prazo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      expect(find.text('Prazo pessoal'), findsOneWidget);
      await tester.tap(find.text('Prazo pessoal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Excluir prazo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Excluir'));
      await tester.pumpAndSettle();
      expect(gateway.dates, hasLength(1));
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(find.text('Soma das notas'), findsOneWidget);
      await tester.tap(find.text('Avaliações (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Prova 1'), findsOneWidget);
      await tester.tap(find.text('Cronograma (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Revisão'), findsOneWidget);
      final successes = store.documents.where(
        (d) => d['event'] == 'course_workspace_mutation_succeeded',
      );
      expect(successes, hasLength(3));
      expect(
        successes.every(
          (d) => jsonDecode(d['details']! as String)['course_id'] == 'poo',
        ),
        isTrue,
      );
    },
  );
  testWidgets(
    'failed section can retry while dates stay usable and a failed save keeps data',
    (tester) async {
      final gateway = _Gateway()..readError = StateError('offline');
      final store = _Logs();
      await tester.pumpWidget(_app(gateway, store));
      await tester.pumpAndSettle();
      expect(find.textContaining('Não foi possível carregar'), findsOneWidget);
      gateway.readError = null;
      await tester.tap(find.text('Tentar novamente'));
      await tester.pumpAndSettle();
      expect(find.text('Protótipo'), findsOneWidget);
      gateway.detailError = StateError('source timeout');
      await tester.tap(find.text('Protótipo'));
      await tester.pumpAndSettle();
      expect(find.text('Enunciado completo'), findsOneWidget);
      await tester.tap(find.byTooltip('Fechar atividade'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      gateway.saveError = StateError('denied');
      await tester.tap(find.text('Prova importada'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('workspace-date-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('workspace-date-title')),
        'Não salvar',
      );
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();
      expect(find.text('Prova importada'), findsOneWidget);
      expect(find.textContaining('Não foi possível salvar'), findsOneWidget);
      gateway.plan = null;
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Nenhum plano de ensino importado'),
        findsOneWidget,
      );
      final errors = store.documents
          .where((d) => d['event'] == 'app_exception')
          .toList();
      expect(errors, hasLength(2));
      expect(
        jsonDecode(errors.first['errorDetails']! as String)['stage'],
        'activities',
      );
    },
  );
  for (final mode in ['web', 'web-denied', 'saved', 'queue', 'failure']) {
    testWidgets(
      'activity attachments use direct download and preserve offline behavior: $mode',
      (tester) async {
        final file = PythonMoodleMaterialFile(
          name: 'instructions.pdf',
          url: Uri.parse(
            'https://virtual.ufmg.br/20262/tokenpluginfile.php/syntheticprivate123456/1/mod_assign/introattachment/0/instructions.pdf?forcedownload=1',
          ),
          size: 0,
          mimeType: 'application/pdf',
        );
        final gateway = _Gateway()
          ..detail = PythonMoodleActivityDetail(
            activity: activity,
            description: '',
            datesText: 'Vencimento: 1/11',
            hasDueDate: true,
            submissionState: 'unknown',
            submissionText: '',
            files: [file],
            attachmentCount: 1,
            term: '2026-2',
          );
        final store = _Logs();
        final cache = mode == 'queue'
            ? _QueueCache()
            : _FileCache(
                available: !mode.startsWith('web'),
                fail: mode == 'failure',
              );
        final opened = <Uri>[];
        await tester.pumpWidget(
          _app(
            gateway,
            store,
            files: cache,
            open: (uri) async {
              opened.add(uri);
              return mode != 'web-denied';
            },
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Protótipo'));
        await tester.pumpAndSettle();
        expect(
          find.text('Situação do envio não informada pelo Moodle.'),
          findsOneWidget,
        );
        await tester.ensureVisible(find.text('instructions.pdf'));
        await tester.tap(find.text('instructions.pdf'));
        await tester.pumpAndSettle();
        if (mode.startsWith('web')) {
          expect(opened.single, file.url);
        } else if (mode == 'queue') {
          expect((cache as _QueueCache).queued.single.source, file.url);
        } else if (mode == 'saved') {
          expect(cache.saved.single.expectedSize, 0);
        }
        expect(
          store.documents.toString(),
          isNot(contains('syntheticprivate123456')),
        );
        final failed = mode == 'failure' || mode == 'web-denied';
        expect(
          store.documents.any(
            (d) =>
                d['event'] ==
                (failed
                    ? 'app_exception'
                    : 'course_activity_download_scheduled'),
          ),
          isTrue,
        );
        await tester.tap(find.byTooltip('Fechar atividade'));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets(
    'reconnect is explicit and empty sections remain distinct from failures',
    (tester) async {
      final gateway = _Gateway()
        ..readError = const PythonBackendException(
          PythonBackendError.ufmgReauthenticationRequired,
        );
      final store = _Logs();
      var connections = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: CourseWorkspacePage(
            course: course,
            gateway: gateway,
            logger: FirestoreAppLogger(
              store: store,
              currentUserId: () => 'owner',
              platform: 'web',
            ),
            now: () => now,
            onConnect: () async {
              connections++;
              gateway.readError = null;
              gateway.activities = [];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      // CW11: botão de conexão só para falha de autenticação UFMG
      expect(find.text('Conexão UFMG'), findsOneWidget);
      await tester.tap(find.text('Conexão UFMG'));
      await tester.pumpAndSettle();
      expect(connections, 1);
      expect(
        find.text('Nenhuma atividade disponível nesta disciplina.'),
        findsOneWidget,
      );
      gateway.dates.clear();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      expect(find.text('Nenhum prazo cadastrado.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('workspace-add-date')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      gateway.plan = {'criteria': [], 'schedule': [], 'assessments': []};
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(find.text('Não informados no plano.'), findsOneWidget);
    },
  );

  testWidgets(
    'CW11: network failure offers retry only, not a reconnect shortcut',
    (tester) async {
      final gateway = _Gateway()..readError = StateError('offline');
      final store = _Logs();
      await tester.pumpWidget(_app(gateway, store, onConnect: () async {}));
      await tester.pumpAndSettle();
      expect(find.textContaining('Não foi possível carregar'), findsOneWidget);
      expect(find.text('Tentar novamente'), findsOneWidget);
      expect(find.text('Conexão UFMG'), findsNothing);
    },
  );

  testWidgets(
    'CW28: offline dates tab reuses the calendar snapshot and says so',
    (tester) async {
      final gateway = _Gateway()..datesError = StateError('offline');
      final store = _Logs();
      await tester.pumpWidget(
        _app(
          gateway,
          store,
          onConnect: () async {},
          datesCache: () async => [date('moodle-1', 'Prova importada')],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      expect(find.text('Prova importada'), findsOneWidget);
      expect(find.text('Cópia local dos prazos (agenda).'), findsOneWidget);
      expect(find.text('Não foi possível carregar'), findsNothing);
      expect(find.text('Conexão UFMG'), findsNothing);
      expect(
        store.documents.any(
          (d) => d['event'] == 'course_workspace_dates_cache_fallback',
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'CW28: a broken local dates cache falls back to the plain failure',
    (tester) async {
      final gateway = _Gateway()..datesError = StateError('offline');
      final store = _Logs();
      await tester.pumpWidget(
        _app(
          gateway,
          store,
          onConnect: () async {},
          datesCache: () async => throw StateError('cache corrompido'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Ainda não há dados salvos desta seção.'),
        findsOneWidget,
      );
      expect(
        store.documents
            .where((d) => d['event'] == 'app_exception')
            .any(
              (d) => d.toString().contains('course_workspace_dates_cache_read'),
            ),
        isTrue,
      );
    },
  );

  testWidgets(
    'CW11: moodle authorization failure also offers the reconnect action',
    (tester) async {
      final gateway = _Gateway()
        ..readError = const PythonBackendException(
          PythonBackendError.moodleAuthorizationRequired,
        );
      await tester.pumpWidget(_app(gateway, _Logs(), onConnect: () async {}));
      await tester.pumpAndSettle();
      expect(find.text('Conexão UFMG'), findsOneWidget);
    },
  );

  testWidgets(
    'CW11: a course without Moodle snapshot is an empty section, not a failure',
    (tester) async {
      final gateway = _Gateway()
        ..readError = const PythonBackendException(
          PythonBackendError.notSynced,
        );
      final store = _Logs();
      await tester.pumpWidget(_app(gateway, store, onConnect: () async {}));
      await tester.pumpAndSettle();
      expect(
        find.text('Nenhuma atividade disponível nesta disciplina.'),
        findsOneWidget,
      );
      expect(find.textContaining('Não foi possível'), findsNothing);
      expect(find.text('Tentar novamente'), findsNothing);
      expect(find.text('Conexão UFMG'), findsNothing);
      expect(
        store.documents.any(
          (d) =>
              d['event'] == 'course_workspace_read_absent' &&
              d.toString().contains('notSynced'),
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'CW11: no network says so, keeps the saved copy and offers only retry',
    (tester) async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final gateway = _Gateway()
        ..readError = const PythonBackendException(
          PythonBackendError.unavailable,
        );
      final store = _Logs();
      await tester.pumpWidget(
        _app(gateway, store, userId: 'offline-user', onConnect: () async {}),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Sem conexão e ainda não há dados salvos desta seção.'),
        findsOneWidget,
      );
      expect(find.text('Conexão UFMG'), findsNothing);
      gateway.readError = null;
      await tester.tap(find.text('Tentar novamente'));
      await tester.pumpAndSettle();
      expect(find.text('Protótipo'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      gateway.readError = const PythonBackendException(
        PythonBackendError.timeout,
      );
      await tester.pumpWidget(
        _app(gateway, store, userId: 'offline-user', onConnect: () async {}),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Sem conexão. Exibindo a última cópia salva.'),
        findsOneWidget,
      );
      expect(find.text('Protótipo'), findsOneWidget);
    },
  );

  testWidgets(
    'CW11: a rejected Moodle token asks to reconnect, with or without a copy',
    (tester) async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final gateway = _Gateway()
        ..readError = const PythonBackendException(
          PythonBackendError.moodleAuthorizationRequired,
        );
      final store = _Logs();
      await tester.pumpWidget(
        _app(gateway, store, userId: 'auth-user', onConnect: () async {}),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Reconecte a conta UFMG para carregar esta seção.'),
        findsOneWidget,
      );
      gateway.readError = null;
      await tester.tap(find.text('Tentar novamente'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      gateway.readError = const PythonBackendException(
        PythonBackendError.ufmgReauthenticationRequired,
      );
      await tester.pumpWidget(
        _app(gateway, store, userId: 'auth-user', onConnect: () async {}),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Reconecte a conta UFMG para atualizar. Exibindo a última cópia salva.',
        ),
        findsOneWidget,
      );
      expect(find.text('Conexão UFMG'), findsOneWidget);
    },
  );

  testWidgets(
    'CW28: offline dates tab without any cached snapshot still reports a failure',
    (tester) async {
      final gateway = _Gateway()..datesError = StateError('offline');
      final store = _Logs();
      await tester.pumpWidget(_app(gateway, store, onConnect: () async {}));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Ainda não há dados salvos desta seção.'),
        findsOneWidget,
      );
      expect(find.text('Tentar novamente'), findsOneWidget);
      expect(find.text('Conexão UFMG'), findsNothing);
    },
  );

  testWidgets(
    'focusDateId opens that exact deadline, never an activity by title (CW03)',
    (tester) async {
      final gateway = _Gateway();
      gateway.dates
        ..clear()
        ..addAll([date('moodle-1', 'Protótipo'), date('moodle-2', 'Outro')]);
      await tester.pumpWidget(_app(gateway, _Logs(), focus: 'moodle-2'));
      await tester.pumpAndSettle();
      // Detail of the deadline with that source id, in its course context.
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('Outro'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('POO'),
        ),
        findsOneWidget,
      );
      // The activity that shares a title with another deadline is not opened.
      expect(find.text('Enunciado completo'), findsNothing);
      // Editing is an explicit secondary action (CW04).
      expect(
        find.widgetWithText(OutlinedButton, 'Editar prazo'),
        findsOneWidget,
      );
    },
  );

  testWidgets('focusActivityId opens that activity by Moodle id (grades)', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_Gateway(), _Logs(), focusActivity: '20'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('Enunciado completo'), findsOneWidget);
  });

  testWidgets('focusActivityId of a missing activity explains it', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_Gateway(), _Logs(), focusActivity: '404'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(
      find.text('Esta atividade não está mais disponível.'),
      findsOneWidget,
    );
  });

  testWidgets('focusActivityId waits for activities that failed to load', (
    tester,
  ) async {
    final gateway = _Gateway()..readError = StateError('offline');
    await tester.pumpWidget(_app(gateway, _Logs(), focusActivity: '20'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('Esta atividade não está mais disponível.'), findsNothing);
  });

  testWidgets('focusDateId of a removed deadline explains it (CW03)', (
    tester,
  ) async {
    final gateway = _Gateway();
    await tester.pumpWidget(_app(gateway, _Logs(), focus: 'moodle-404'));
    await tester.pumpAndSettle();
    expect(find.text('Este prazo não está mais disponível.'), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('Prova importada'), findsOneWidget);
  });

  testWidgets('focusDateId whose dates cannot load shows the failure', (
    tester,
  ) async {
    final gateway = _Gateway()..datesError = StateError('offline');
    await tester.pumpWidget(_app(gateway, _Logs(), focus: 'moodle-1'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('Este prazo não está mais disponível.'), findsNothing);
    expect(find.text('Tentar novamente'), findsOneWidget);
  });

  testWidgets(
    'deadlines list upcoming first, collapses history, no title association (CW05)',
    (tester) async {
      final gateway = _Gateway();
      gateway.dates
        ..clear()
        ..addAll([
          PythonMoodleDate(
            id: 'old-1',
            courseId: 'poo',
            courseCode: 'ELE631',
            title: 'Prova antiga',
            dueAt: now.subtract(const Duration(days: 3)),
            kind: 'exam',
          ),
          PythonMoodleDate(
            id: 'moodle-1',
            courseId: 'poo',
            courseCode: 'ELE631',
            title: 'Protótipo',
            dueAt: now.add(const Duration(days: 2)),
            kind: 'assignment',
          ),
          PythonMoodleDate(
            id: 'moodle-2',
            courseId: 'poo',
            courseCode: 'ELE631',
            title: 'Trabalho final',
            dueAt: now.add(const Duration(days: 9)),
            kind: 'assignment',
          ),
        ]);
      await tester.pumpWidget(_app(gateway, _Logs()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Prazos'));
      await tester.pumpAndSettle();
      expect(find.text('Histórico (1)'), findsOneWidget);
      expect(find.text('Prova antiga'), findsNothing);
      expect(find.text('Trabalho final'), findsOneWidget);
      // A deadline is never tied to an activity just because titles match.
      expect(find.textContaining('Envio:'), findsNothing);
      await tester.tap(find.text('Histórico (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Prova antiga'), findsOneWidget);
    },
  );

  testWidgets(
    'plan hides empty sections and keeps sync pause in the secondary menu (CW06)',
    (tester) async {
      final gateway = _PolicyGateway()
        ..plan = {
          'criteria': [
            {'description': 'Soma das notas', 'value': '100'},
          ],
          'schedule': [],
          'assessments': [],
        };
      await tester.pumpWidget(_app(gateway, _Logs()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Plano'));
      await tester.pumpAndSettle();
      expect(find.text('Soma das notas'), findsOneWidget);
      expect(find.textContaining('Avaliações ('), findsNothing);
      expect(find.textContaining('Cronograma ('), findsNothing);
      expect(find.text('Pausar busca do plano'), findsNothing);
      expect(find.byKey(const Key('workspace-plan-menu')), findsOneWidget);
    },
  );

  testWidgets('deadline detail is primary and editing is secondary (CW04)', (
    tester,
  ) async {
    final gateway = _Gateway();
    gateway.dates
      ..clear()
      ..add(
        PythonMoodleDate(
          id: 'moodle-1',
          courseId: 'poo',
          courseCode: 'ELE631',
          title: 'Protótipo',
          dueAt: now.add(const Duration(days: 2)),
          kind: 'assignment',
        ),
      );
    await tester.pumpWidget(_app(gateway, _Logs()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Prazos'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Protótipo'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Envio:'), findsNothing);
    expect(find.widgetWithText(OutlinedButton, 'Editar prazo'), findsOneWidget);
  });
}

Widget _app(
  _Gateway gateway,
  _Logs store, {
  MaterialFileCache? files,
  Future<bool> Function(Uri)? open,
  String? userId,
  CourseActivitySnapshotCache? cache,
  String? focus,
  String? focusActivity,
  Future<List<PythonMoodleDate>?> Function()? datesCache,
  Future<void> Function()? onConnect,
}) => MaterialApp(
  home: CourseWorkspacePage(
    course: course,
    gateway: gateway,
    logger: FirestoreAppLogger(
      store: store,
      currentUserId: () => 'owner',
      platform: 'web',
    ),
    now: () => now,
    materialFileCache: files,
    userId: userId,
    focusDateId: focus,
    focusActivityId: focusActivity,
    snapshotCache: cache,
    openExternalUri: open,
    datesCache: datesCache,
    onConnect: onConnect,
  ),
);

class _Gateway implements BackendAcademicWorkspaceGateway {
  final dates = [date('moodle-1', 'Prova importada')];
  Object? readError, detailError, saveError, datesError;
  int detailCalls = 0;
  List<PythonMoodleActivity> activities = [activity];
  PythonMoodleActivityDetail? detail;
  Map<String, Object?>? plan = {
    'criteria': [
      {'description': 'Soma das notas', 'value': '100'},
    ],
    'schedule': [
      {'subject': 'Revisão', 'date': '2026-11-01', 'starts_at': '19:00'},
    ],
    'assessments': [
      {'title': 'Prova 1', 'scheduled_at': '2026-11-02', 'value': '30'},
    ],
  };
  @override
  Future<PythonCourseActivitySnapshot> loadCourseActivitySnapshot(
    String id,
  ) async {
    if (readError != null) throw readError!;
    return PythonCourseActivitySnapshot.fromJson({
      'course_id': id,
      'term': '2026-2',
      'synced_at': '2026-10-28T12:00:00Z',
      'activities': [
        for (final a in activities)
          {
            'source_id': a.id,
            'title': a.title,
            'kind': a.kind,
            'url': a.url.toString(),
            'origin': a.origin,
            'description': detail?.description ?? 'Enunciado completo',
            'dates_text': detail?.datesText ?? '',
            'has_due_date': detail?.hasDueDate ?? false,
            'submission_state': detail?.submissionState ?? 'not_submitted',
            'submission_text': detail?.submissionText ?? 'Nenhum envio feito',
            'term': '2026-2',
            'attachments': [
              for (var i = 0; i < (detail?.attachmentCount ?? 0); i++)
                {'name': 'instructions.pdf'},
            ],
            'files': [],
          },
      ],
    });
  }

  @override
  Future<List<PythonMoodleActivity>> listCourseActivities(String id) async {
    if (readError != null) throw readError!;
    return activities;
  }

  @override
  Future<PythonMoodleActivityDetail> loadCourseActivity(
    String courseId,
    String id,
  ) async {
    detailCalls++;
    if (detailError != null) throw detailError!;
    return detail ??
        PythonMoodleActivityDetail(
          activity: activity,
          description: 'Enunciado completo',
          datesText: '',
          hasDueDate: false,
          submissionState: 'not_submitted',
          submissionText: 'Nenhum envio feito',
          files: [],
          attachmentCount: 0,
          term: '2026-2',
        );
  }

  @override
  Future<List<PythonMoodleDate>> listCourseDates(String id) async {
    if (datesError != null) throw datesError!;
    return List.of(dates);
  }

  @override
  Future<Map<String, Object?>?> loadCoursePlan(String id) async {
    if (readError != null) throw readError!;
    return plan;
  }

  @override
  Future<void> saveCourseDate(
    String courseId,
    String id, {
    required String title,
    required DateTime dueAt,
    required String kind,
  }) async {
    if (saveError != null) throw saveError!;
    final i = dates.indexWhere((d) => d.id == id);
    if (i >= 0) {
      dates[i] = date(id, title);
    } else {
      dates.add(date(id, title));
    }
  }

  @override
  Future<void> deleteCourseDate(String courseId, String id) async {
    dates.removeWhere((d) => d.id == id);
  }
}

class _Logs implements OperationalLogStore {
  final documents = <Map<String, Object?>>[];
  @override
  Future<void> add(String id, Map<String, Object?> document) async =>
      documents.add(document);
}

class _FileCache implements MaterialFileCache {
  _FileCache({this.available = true, this.fail = false});
  final bool available, fail;
  final saved = <MaterialDownload>[];
  @override
  bool get isAvailable => available;
  @override
  Future<CachedMaterialFile> save(MaterialDownload download) async {
    if (fail) throw StateError('download rejected');
    saved.add(download);
    return CachedMaterialFile(
      id: download.id,
      name: download.name,
      size: 10,
      mimeType: download.mimeType,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
  @override
  void dispose() {}
}

class _QueueCache extends _FileCache
    implements BackgroundMaterialDownloadQueue {
  final queued = <MaterialDownload>[];
  @override
  Future<void> enqueue(MaterialDownload download) async {
    queued.add(download);
  }
}

class _BrokenSnapshotCache extends CourseActivitySnapshotCache {
  @override
  Future<PythonCourseActivitySnapshot?> read(
    String user,
    String course,
    String term,
  ) async => throw StateError('local read unavailable');
  @override
  Future<void> write(
    String user,
    PythonCourseActivitySnapshot snapshot,
  ) async => throw StateError('local storage full');
}

class _PolicyGateway extends _Gateway
    implements BackendCourseSyncPolicyGateway {
  bool paused = false, failRead = false, failWrite = false;
  @override
  Future<bool> coursePlanSyncPaused(String courseId) async {
    expect(courseId, 'poo');
    if (failRead) throw StateError('read unavailable');
    return paused;
  }

  @override
  Future<void> setCoursePlanSyncPaused(
    String courseId, {
    required bool paused,
  }) async {
    expect(courseId, 'poo');
    if (failWrite) throw StateError('write unavailable');
    this.paused = paused;
  }
}

class _BrokenPlanCache extends CourseActivitySnapshotCache {
  @override
  Future<Map<String, Object?>?> readPlan(
    String user,
    String course,
    String term,
  ) async => throw StateError('corrupt plan cache');
  @override
  Future<void> writePlan(
    String user,
    String course,
    String term,
    Map<String, Object?>? plan,
  ) async => throw StateError('plan storage full');
}
