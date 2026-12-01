import 'package:frequencia_ufmg/data/ufmg_credential_vault.dart';
import 'package:frequencia_ufmg/design/course_visuals.dart';
import 'package:frequencia_ufmg/data/academic_records.dart';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:frequencia_ufmg/data/material_scope_cache.dart';
import 'package:frequencia_ufmg/data/material_preparation_failure_cache.dart';
import 'package:frequencia_ufmg/observability/firestore_app_logger.dart';
import 'package:frequencia_ufmg/observability/operational_log_store.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/ufmg_sync_schedule.dart';
import 'package:frequencia_ufmg/data/failure_reason.dart';
import 'package:frequencia_ufmg/data/material_batch_report.dart';
import 'package:frequencia_ufmg/data/material_file_cache.dart';
import 'package:frequencia_ufmg/features/ufmg/ufmg_connection_page.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:frequencia_ufmg/observability/error_log_details.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

void main() {
  setUp(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });

  testWidgets(
    'global material catalog identifies courses by local nickname and keeps code secondary',
    (tester) async {
      final model = CourseVisualCatalog();
      final now = DateTime.utc(2026);
      await model.update('owner', [
        CourseRecord(
          id: 'local-poo',
          code: 'DCC203',
          name: 'Programação Orientada a Objetos',
          nickname: 'POO prática',
          workload: 60,
          term: '2026-2',
          createdAt: now,
          updatedAt: now,
        ),
      ]);
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      gateway.materialCatalog = await gateway.discoverMoodleContent();
      await tester.pumpWidget(
        CourseVisualHost(
          catalog: model,
          child: MaterialApp(
            home: UFMGConnectionPage(
              view: UFMGView.materials,
              gateway: gateway,
              logger: _Logger(),
              userId: 'owner',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('POO prática'), findsOneWidget);
      expect(find.textContaining('DCC203 • 3 materiais'), findsOneWidget);
      expect(find.text('Materiais do Moodle'), findsNothing);
      expect(
        find.textContaining('Arquivos são baixados diretamente'),
        findsNothing,
      );
      expect(find.text('Disciplina MAT001'), findsOneWidget);
    },
  );

  testWidgets(
    'local library ignores expired UFMG and can recover its own cache',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: false,
          reauthenticationRequired: true,
        ),
      )..statusError = StateError('must not consult');
      final cache = _MaterialCache()..listError = StateError('disk busy');
      final logger = _Logger();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            gateway: gateway,
            logger: logger,
            view: UFMGView.savedFiles,
            materialFileCache: cache,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Não foi possível ler os arquivos salvos.'),
        findsOneWidget,
      );
      expect(logger.events, isNot(contains('ufmg_session_status_started')));
      expect(gateway.materialCatalogCalls, 0);
      cache.listError = null;
      cache.files.add(
        const CachedMaterialFile(
          id: 'legacy',
          name: 'Anterior.pdf',
          size: 10,
          mimeType: 'application/pdf',
        ),
      );
      await tester.tap(find.text('Tentar novamente'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, 'Anterior.pdf'));
      await tester.pumpAndSettle();
      expect(cache.opened, ['legacy']);
    },
  );

  testWidgets(
    'course file scope survives offline and clearing preserves other courses',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: false,
          reauthenticationRequired: true,
        ),
      )..statusError = StateError('do not consult');
      gateway.materialCatalog = await gateway.discoverMoodleContent();
      final cache = _MaterialCache()
        ..files.addAll([
          const CachedMaterialFile(
            id: '2026-2/3701/102/one',
            name: 'Minha.pdf',
            size: 10,
            mimeType: 'application/pdf',
          ),
          const CachedMaterialFile(
            id: '2026-2/8888/1/other',
            name: 'Outra.pdf',
            size: 20,
            mimeType: 'application/pdf',
          ),
        ]);
      final logger = _Logger();
      Future<void> open() async {
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              gateway: gateway,
              logger: logger,
              userId: 'owner',
              materialCourseId: 'local-poo',
              materialCourseCode: 'DCC203',
              materialCourseTerm: '2026-2',
              materialFileCache: cache,
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await open();
      expect(find.text('Minha.pdf'), findsOneWidget);
      expect(find.text('Outra.pdf'), findsNothing);
      expect(
        await MaterialScopeCache().read('owner', 'local-poo'),
        contains('2026-2/3701/'),
      );
      expect(await MaterialScopeCache().read('other', 'local-poo'), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      gateway.materialCatalogError = StateError('offline catalog');
      await open();
      expect(find.text('Minha.pdf'), findsOneWidget);
      expect(
        find.text('Não foi possível atualizar o catálogo.'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('cached-material-clear')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remover todas'));
      await tester.pumpAndSettle();
      expect(cache.clearCalls, 0);
      expect(cache.removed, ['2026-2/3701/102/one']);
      expect(cache.files.single.name, 'Outra.pdf');
      await tester.ensureVisible(find.text('Todos os arquivos do dispositivo'));
      await tester.tap(find.text('Todos os arquivos do dispositivo'));
      await tester.pumpAndSettle();
      expect(find.text('Outra.pdf'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Outra.pdf'), findsNothing);
      gateway.materialCatalogError = null;
      await tester.tap(find.text('Tentar novamente'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Não foi possível atualizar o catálogo'),
        findsNothing,
      );
    },
  );

  testWidgets(
    'course materials retain active queues and can reach account and full library',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: false,
          reauthenticationRequired: true,
        ),
      );
      gateway.materialCatalog = await gateway.discoverMoodleContent();
      final cache = _BackgroundMaterialCache();
      for (final entry in [
        ('2026-2/3701/1/active', MaterialDownloadState.running),
        ('2026-2/3701/1/waiting', MaterialDownloadState.enqueued),
        ('2026-2/3701/1/fail', MaterialDownloadState.failed),
        ('2026-2/8888/1/fail', MaterialDownloadState.failed),
      ]) {
        cache.progress.add(
          MaterialDownloadProgress(
            id: entry.$1,
            name: entry.$1,
            state: entry.$2,
            downloaded: 0,
            total: 10,
          ),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            gateway: gateway,
            logger: _Logger(),
            userId: 'owner',
            materialFileCache: cache,
            materialCourseId: 'local-poo',
            materialCourseCode: 'DCC203',
            materialCourseTerm: '2026-2',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('cached-material-clear')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remover todas'));
      await tester.pumpAndSettle();
      expect(
        cache.progress.map((p) => p.id),
        containsAll([
          '2026-2/3701/1/active',
          '2026-2/3701/1/waiting',
          '2026-2/8888/1/fail',
        ]),
      );
      expect(
        cache.progress.map((p) => p.id),
        isNot(contains('2026-2/3701/1/fail')),
      );
      expect(cache.clearCalls, 0);
      await tester.ensureVisible(
        find.text('Materiais de todas as disciplinas'),
      );
      await tester.tap(find.text('Materiais de todas as disciplinas'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Gerenciar conexão'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'unmapped local files explain recovery and catalog retry is independent',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: false,
          reauthenticationRequired: true,
        ),
      )..materialCatalogError = StateError('catalog offline');
      final cache = _BackgroundMaterialCache()
        ..files.add(
          const CachedMaterialFile(
            id: 'legacy',
            name: 'Antigo.pdf',
            size: 10,
            mimeType: 'application/pdf',
          ),
        );
      cache.progress.add(
        const MaterialDownloadProgress(
          id: 'failed',
          name: 'Falhou.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 10,
        ),
      );
      Future<void> open(UFMGView view, {bool scoped = false}) async {
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              view: view,
              gateway: gateway,
              logger: _Logger(),
              materialFileCache: cache,
              materialCourseId: scoped ? 'local-poo' : null,
              materialCourseCode: scoped ? 'DCC203' : null,
              materialCourseTerm: scoped ? '2026-2' : null,
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await open(UFMGView.materials, scoped: true);
      expect(
        find.textContaining('Há arquivos sem disciplina identificada'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      cache.listError = StateError('disk');
      await open(UFMGView.materials, scoped: true);
      expect(
        find.text('Não foi possível ler os arquivos salvos agora.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      cache.listError = null;
      await open(UFMGView.savedFiles);
      expect(
        find.textContaining('Para tentar baixar novamente'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await open(UFMGView.materials);
      gateway.materialCatalogError = null;
      await tester.tap(
        find.text('Não foi possível ler o catálogo. Tentar novamente'),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Não foi possível ler o catálogo. Tentar novamente'),
        findsNothing,
      );
    },
  );

  for (final writeFails in [false, true]) {
    testWidgets(
      'scope failures are serialized and never hide material content ($writeFails)',
      (tester) async {
        final gateway = _Gateway(
          status: const PythonUFMGSessionStatus(
            connected: false,
            reauthenticationRequired: true,
          ),
        );
        gateway.materialCatalog = await gateway.discoverMoodleContent();
        final store = _ScopeLogStore();
        final logger = FirestoreAppLogger(
          store: store,
          currentUserId: () => 'owner',
          platform: 'android',
        );
        if (!writeFails) {
          await SharedPreferencesAsync().setString(
            'material_scope.v1.owner.local-poo',
            'broken JSON',
          );
        }
        final scope = MaterialScopeCache(
          preferences: writeFails
              ? _FailingScopePreferences()
              : SharedPreferencesAsync(),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              gateway: gateway,
              logger: logger,
              userId: 'owner',
              materialCourseId: 'local-poo',
              materialCourseCode: 'DCC203',
              materialCourseTerm: '2026-2',
              materialScopeCache: scope,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('material-scope-header')), findsOneWidget);
        final failure = store.documents.singleWhere(
          (row) =>
              row['operation'] ==
              (writeFails ? 'material_scope_write' : 'material_scope_read'),
        );
        final details =
            jsonDecode(failure['errorDetails']! as String)
                as Map<String, dynamic>;
        expect(
          details['stage'],
          writeFails ? 'scope_cache_write' : 'scope_cache_read',
        );
        expect(details['course_id'], 'local-poo');
        expect(failure['durationMs'], isA<int>());
        expect(failure['correlationId'], isNotEmpty);
      },
    );
  }
  testWidgets(
    'reviews unmatched dates and failed courses without losing successful imports',
    (tester) async {
      final gateway =
          _Gateway(
              status: const PythonUFMGSessionStatus(
                connected: true,
                reauthenticationRequired: false,
              ),
            )
            ..importResult = const PythonMoodleDateImportResult(
              total: 2,
              matched: 0,
              unmatched: 2,
              created: 0,
              updated: 0,
              unchanged: 0,
              unmatchedEvents: [
                {
                  'source_id': '1',
                  'title': 'Prazo sem curso',
                  'term': '2026-2',
                  'reason': 'course_not_found',
                  'moodle_course_id': '42',
                  'match_count': 0,
                },
                {
                  'source_id': '2',
                  'title': 'Prazo ambiguo',
                  'term': '2026-2',
                  'reason': 'ambiguous_course',
                  'moodle_course_id': '43',
                  'match_count': 2,
                },
              ],
              failedCourses: [
                {
                  'course_id': 'poo',
                  'course_code': 'ELE631',
                  'stage': 'dates_persistence',
                  'reason': 'FirestoreUnavailable',
                  'event_count': 1,
                },
              ],
            );
      final opened = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            gateway: gateway,
            logger: _Logger(),
            openExternalUri: (uri) async {
              opened.add(uri);
              return true;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final sync = find.byKey(const Key('ufmg-sync-moodle'));
      await tester.ensureVisible(sync);
      await tester.tap(sync);
      await tester.pumpAndSettle();
      final issues = find.byKey(const Key('moodle-date-import-issues'));
      await tester.ensureVisible(issues);
      await tester.tap(issues);
      await tester.pumpAndSettle();
      expect(find.text('Prazo sem curso'), findsOneWidget);
      expect(
        find.text('Mais de uma disciplina corresponde · 2026-2'),
        findsOneWidget,
      );
      expect(find.text('Não foi possível atualizar ELE631'), findsOneWidget);
      final link = find.text('Ver no Moodle').first;
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(
        opened.single.toString(),
        'https://virtual.ufmg.br/20262/course/view.php?id=42',
      );
    },
  );
  testWidgets('connects without displaying or retaining the password', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: false,
      ),
    );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: logger),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
    expect(find.textContaining('senha não é armazenada'), findsNothing);
    final autofillGroup = tester.widget<AutofillGroup>(
      find.byType(AutofillGroup),
    );
    expect(autofillGroup.onDisposeAction, AutofillContextAction.cancel);
    final usernameField = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const Key('ufmg-username')),
        matching: find.byType(TextField),
      ),
    );
    final passwordField = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const Key('ufmg-password')),
        matching: find.byType(TextField),
      ),
    );
    expect(usernameField.autofillHints, const [AutofillHints.username]);
    expect(passwordField.autofillHints, const [AutofillHints.password]);
    expect(passwordField.textInputAction, TextInputAction.done);
    await tester.enterText(
      find.byKey(const Key('ufmg-username')),
      '2025019259',
    );
    await tester.enterText(
      find.byKey(const Key('ufmg-password')),
      'private-password',
    );
    tester.testTextInput.log.clear();
    await tester.tap(find.byKey(const Key('ufmg-connect')));
    await tester.pumpAndSettle();

    expect(gateway.credentials, [('2025019259', 'private-password')]);
    expect(find.text('UFMG conectada'), findsOneWidget);
    expect(find.text('private-password'), findsNothing);
    expect(find.byKey(const Key('ufmg-password')), findsNothing);
    expect(
      tester.testTextInput.log,
      contains(
        isA<MethodCall>()
            .having(
              (call) => call.method,
              'method',
              'TextInput.finishAutofillContext',
            )
            .having((call) => call.arguments, 'shouldSave', isTrue),
      ),
    );
    expect(
      logger.events,
      containsAll([
        'ufmg_session_status_succeeded',
        'ufmg_session_connect_succeeded',
      ]),
    );
    expect(
      logger.parameters,
      anyElement(
        equals({'screen': 'ufmg_connection', 'action': 'ufmg_connect'}),
      ),
    );
    expect(logger.parameters.toString(), isNot(contains('private-password')));
  });

  testWidgets('shows only the selected discipline in material scope', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..materialCatalog = PythonMoodleContentDiscovery(
            candidateTotal: 2,
            metaturmaCandidateTotal: 0,
            courses: [
              _catalogCourse('dcc203', 'DCC203', 'Plano de POO', '101'),
              _catalogCourse('mat001', 'MAT001', 'Plano de Cálculo', '102'),
            ],
          );

    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          gateway: gateway,
          logger: _Logger(),
          materialCourseId: 'different-id',
          materialCourseCode: 'DCC203',
          materialCourseTerm: '2026-2',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Materiais • DCC203'), findsOneWidget);
    expect(find.byKey(const Key('material-scope-header')), findsOneWidget);
    expect(find.byKey(const Key('material-course-mark')), findsOneWidget);
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    expect(find.text('Plano de POO'), findsOneWidget);
    expect(find.text('Plano de Cálculo'), findsNothing);
    expect(find.text('Sincronizar dados'), findsNothing);
    expect(gateway.materialCatalogCalls, 1);
  });

  testWidgets('syncs SIGA while connected and shows the safe summary', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
        createdAt: DateTime.utc(2026, 10, 12, 12),
        expiresAt: DateTime.utc(2026, 10, 12, 21),
      ),
    );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: logger),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
    await tester.pumpAndSettle();

    expect(gateway.syncCalls, 1);
    expect(
      find.textContaining(
        '2 disciplinas importadas. 3 já estavam cadastradas.',
      ),
      findsNothing,
    );
    expect(logger.events, contains('ufmg_sync_succeeded'));
  });

  testWidgets('keeps connection controls available when date listing fails', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..dateListError = StateError('dates unavailable');
    final logger = _Logger();

    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: logger),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('UFMG conectada'), findsOneWidget);
    expect(find.byKey(const Key('ufmg-sync-moodle')), findsOneWidget);
    expect(logger.events, isNot(contains('moodle_date_list_started')));
  });

  testWidgets('syncs courses and schedules and exposes preserved conflicts', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: logger),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
    await tester.pumpAndSettle();

    expect(gateway.syncCalls, 1);
    expect(find.textContaining('2 grades atualizadas'), findsNothing);
    expect(find.textContaining('1 conflito preservado'), findsNothing);
    expect(find.textContaining('3 já estavam cadastradas'), findsNothing);
    expect(logger.events, contains('ufmg_sync_succeeded'));
  });

  testWidgets('imports structured Moodle dates and reports unmatched items', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: logger),
      ),
    );
    await tester.pumpAndSettle();

    final button = find.byKey(const Key('ufmg-sync-moodle'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();

    expect(gateway.dateImportCalls, 1);
    expect(gateway.contentDiscoveryCalls, 1);
    expect(find.textContaining('2 datas do Moodle importadas'), findsNothing);
    expect(find.textContaining('1 data atualizada'), findsNothing);
    expect(
      find.textContaining('1 data não pôde ser ligada a uma disciplina'),
      findsNothing,
    );
    expect(logger.events, contains('moodle_sync_succeeded'));
    expect(find.text('Trabalho prático'), findsNothing);
    expect(find.byKey(const Key('ufmg-open-materials')), findsNothing);
    expect(logger.events, isNot(contains('moodle_date_list_started')));
  });

  testWidgets('shows every Moodle date kind and maps import failures', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..dates = [
            PythonMoodleDate(
              id: 'moodle-1',
              courseId: 'dcc203',
              courseCode: 'DCC203',
              title: 'Questionário',
              dueAt: DateTime.utc(2026, 10, 20),
              kind: 'quiz',
            ),
            PythonMoodleDate(
              id: 'moodle-2',
              courseId: 'dcc203',
              courseCode: 'DCC203',
              title: 'Seminário',
              dueAt: DateTime.utc(2026, 10, 21),
              kind: 'event',
            ),
          ];
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.quiz_outlined), findsNothing);
    expect(find.byIcon(Icons.event_outlined), findsNothing);

    final cases = <(Object, String)>[
      (
        const PythonBackendException(
          PythonBackendError.ufmgReauthenticationRequired,
        ),
        'Sua sessão expirou. Reconecte para sincronizar o Moodle.',
      ),
      (
        const PythonBackendException(PythonBackendError.unavailable),
        'Não foi possível sincronizar com o Moodle agora.',
      ),
      (
        const PythonBackendException(PythonBackendError.rateLimited),
        'Muitas tentativas seguidas. Aguarde um pouco e tente novamente.',
      ),
      (
        const PythonBackendException(PythonBackendError.invalidResponse),
        'Não foi possível sincronizar os dados do Moodle.',
      ),
      (
        StateError('unexpected'),
        'Não foi possível sincronizar os dados do Moodle.',
      ),
    ];
    for (final (error, message) in cases) {
      gateway.dateImportError = error;
      final button = find.byKey(const Key('ufmg-sync-moodle'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      if (error is PythonBackendException &&
          error.code == PythonBackendError.ufmgReauthenticationRequired) {
        gateway.status = const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              key: UniqueKey(),
              gateway: gateway,
              logger: _Logger(),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }
    }
  });

  testWidgets('does not update a disposed page after a late Moodle failure', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    gateway.dateImportCompleter = Completer<PythonMoodleDateImportResult>();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();
    final button = find.byKey(const Key('ufmg-sync-moodle'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    gateway.dateImportCompleter!.completeError(StateError('late'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'keeps completed synchronization distinct from local summary failures',
    (tester) async {
      final gateway = _UnifiedGateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      gateway.issueWithoutCourse = true;
      final schedule = _FailingSummarySchedule();
      final logger = _Logger()..failErrorWrite = true;
      await tester.pumpWidget(
        CourseVisualHost(
          catalog: CourseVisualCatalog(),
          child: MaterialApp(
            home: UFMGConnectionPage(
              gateway: gateway,
              logger: logger,
              userId: 'owner',
              syncSchedule: schedule,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pumpAndSettle();
      expect(gateway.unifiedSyncCalls, 1);
      expect(
        find.textContaining('não foi possível atualizar o resumo'),
        findsOneWidget,
      );
      expect(logger.errorContexts, contains('academic_sync_result_refresh'));
      expect(find.text('Revisar última sincronização'), findsOneWidget);
      schedule.fail = false;
      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pumpAndSettle();
      schedule.fail = true;
      await tester.ensureVisible(find.text('Revisar última sincronização'));
      await tester.tap(find.text('Revisar última sincronização'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('não foi possível carregar a revisão'),
        findsOneWidget,
      );
      expect(logger.errorContexts, contains('academic_sync_result_review'));
      schedule.fail = false;
      await tester.ensureVisible(find.text('Revisar última sincronização'));
      await tester.tap(find.text('Revisar última sincronização'));
      await tester.pumpAndSettle();
      expect(find.text('Dados acadêmicos'), findsWidgets);
      await tester.tap(find.text('Entendi'));
      await tester.pumpAndSettle();
      expect(gateway.unifiedSyncCalls, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('runs every ready SIGA stage through one synchronization', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final logger = _Logger();
    final schedule = UFMGSyncSchedule(
      now: () => DateTime.utc(2026, 10, 13, 12),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          gateway: gateway,
          logger: logger,
          userId: 'user-1',
          syncSchedule: schedule,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
    await tester.pumpAndSettle();

    expect(gateway.syncCalls, 1);
    expect(find.textContaining('2 disciplinas importadas'), findsNothing);
    expect(find.textContaining('2 grades atualizadas'), findsNothing);
    expect(find.textContaining('1 conflito preservado'), findsNothing);
    expect(logger.events, contains('ufmg_sync_succeeded'));
    expect(await schedule.isDue('user-1'), isFalse);
  });

  testWidgets('presents one focused action for SIGA and one for Moodle', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('ufmg-sync-siga')), findsOneWidget);
    expect(find.text('Disciplinas e horários'), findsOneWidget);
    expect(find.byKey(const Key('ufmg-sync-moodle')), findsOneWidget);
    expect(find.text('Datas, planos de ensino e cronogramas'), findsOneWidget);
    expect(find.byKey(const Key('ufmg-sync')), findsNothing);
    expect(find.byKey(const Key('ufmg-import-courses')), findsNothing);
    expect(find.byKey(const Key('ufmg-import-schedules')), findsNothing);
    expect(find.byKey(const Key('moodle-import-dates')), findsNothing);
    expect(find.byKey(const Key('moodle-discover-content')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('synchronizes all sources and shows only review exceptions', (
    tester,
  ) async {
    final gateway = _UnifiedGateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..showNonRepresentablePlanRow = true;
    final logger = _Logger();
    final schedule = UFMGSyncSchedule(now: () => DateTime.utc(2026, 10, 24));
    var calendarOpened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          gateway: gateway,
          logger: logger,
          userId: 'user-1',
          syncSchedule: schedule,
          onOpenCalendar: () async => calendarOpened++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('ufmg-sync-all')), findsOneWidget);
    expect(find.byKey(const Key('ufmg-sync-siga')), findsNothing);
    expect(find.byKey(const Key('ufmg-sync-moodle')), findsNothing);
    await tester.tap(find.byKey(const Key('ufmg-sync-all')));
    await tester.pumpAndSettle();

    expect(gateway.unifiedSyncCalls, 1);
    expect(find.text('Pendências da sincronização'), findsNothing);
    await tester.ensureVisible(find.text('Revisar última sincronização'));
    await tester.tap(find.text('Revisar última sincronização'));
    await tester.pumpAndSettle();
    expect(find.text('Pendências da sincronização'), findsOneWidget);
    expect(find.text('ELE028'), findsWidgets);
    expect(find.textContaining('24/10 · 19:00 · Circuitos'), findsOneWidget);
    expect(find.text('MAT001'), findsWidgets);
    expect(
      find.text('Escolha o plano de ensino na disciplina.'),
      findsOneWidget,
    );
    expect(find.text('ESA019'), findsWidgets);
    expect(
      find.text(
        'Plano de ensino ainda não publicado. Seus dados foram mantidos.',
      ),
      findsNothing,
    );
    expect(find.text('Não foi possível atualizar ESA019.'), findsWidgets);
    expect(
      find.text(
        'As alterações seguras não foram salvas. Confira os itens abaixo e tente sincronizar novamente.',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('Não importada · 22/11 · 19:00 · Reposição especial'),
      findsOneWidget,
    );
    expect(find.textContaining('3 unidades'), findsOneWidget);
    expect(find.textContaining('precisa de revisão'), findsOneWidget);
    expect(logger.events, contains('academic_sync_succeeded'));
    expect(await schedule.isDue('user-1'), isFalse);
    await tester.tap(find.text('Entendi'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-open-calendar')));
    expect(calendarOpened, 1);
  });

  testWidgets(
    'account synchronization does not depend on another date or catalog read',
    (tester) async {
      final gateway = _UnifiedGateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      final logger = _Logger();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: logger),
        ),
      );
      await tester.pumpAndSettle();
      gateway.dateListError = StateError('dates unavailable');
      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          'A sincronização terminou, mas não foi possível atualizar o resumo',
        ),
        findsNothing,
      );
      expect(gateway.unifiedSyncCalls, 1);
      expect(
        logger.errorContexts,
        isNot(contains('academic_sync_result_refresh')),
      );
    },
  );

  testWidgets('without a UFMG session the Moodle part can still be synced', (
    tester,
  ) async {
    final gateway = _UnifiedGateway(
      status: const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: true,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
    expect(find.text('Sincronizar Moodle'), findsOneWidget);
    expect(find.byKey(const Key('ufmg-sync-all')), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle-only')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle-only')));
    await tester.pumpAndSettle();
    expect(gateway.unifiedSyncCalls, 1);

    // Without the unified sync gateway there is nothing to offer.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: false,
              reauthenticationRequired: false,
            ),
          ),
          logger: _Logger(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Sincronizar Moodle'), findsNothing);
  });

  testWidgets('reports unified synchronization failures and expired sessions', (
    tester,
  ) async {
    for (final failure in [
      const PythonBackendException(PythonBackendError.unavailable),
      const PythonBackendException(
        PythonBackendError.ufmgReauthenticationRequired,
      ),
    ]) {
      final gateway = _UnifiedGateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      )..unifiedSyncError = failure;
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pumpAndSettle();

      if (failure.code == PythonBackendError.ufmgReauthenticationRequired) {
        expect(
          find.text('Sua sessão expirou. Reconecte para sincronizar.'),
          findsOneWidget,
        );
      } else {
        expect(find.byKey(const Key('ufmg-source-all-error')), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'shows official holiday details and applies only after confirmation',
    (tester) async {
      final gateway =
          _UnifiedGateway(
              status: const PythonUFMGSessionStatus(
                connected: true,
                reauthenticationRequired: false,
              ),
            )
            ..officialCalendarChanges = [
              PythonOfficialCalendarChange(
                courseId: 'ele028',
                courseCode: 'ELE028',
                sessionId: 'session-1',
                date: DateTime(2026, 10, 12),
                startsAt: DateTime.utc(2026, 10, 12, 22),
                endsAt: DateTime.utc(2026, 10, 12, 23, 40),
                eventTitle: 'Feriado: Nossa Senhora Aparecida',
              ),
            ];
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pumpAndSettle();

      expect(find.text('Atualizar feriados oficiais?'), findsOneWidget);
      expect(find.text('ELE028'), findsWidgets);
      expect(find.textContaining('12/10'), findsOneWidget);
      expect(find.textContaining('Nossa Senhora Aparecida'), findsOneWidget);
      expect(gateway.officialCalendarApplyCalls, 0);
      await tester.tap(find.text('Aplicar 1 alteração'));
      await tester.pumpAndSettle();
      expect(gateway.officialCalendarApplyCalls, 1);
      expect(find.textContaining('1 aula atualizada'), findsOneWidget);
    },
  );

  testWidgets('keeps official calendar preview optional and non-blocking', (
    tester,
  ) async {
    final gateway =
        _UnifiedGateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..officialCalendarChanges = [
            PythonOfficialCalendarChange(
              courseId: 'ele028',
              courseCode: 'ELE028',
              sessionId: 'session-1',
              date: DateTime(2026, 10, 12),
              startsAt: DateTime.utc(2026, 10, 12, 22),
              endsAt: DateTime.utc(2026, 10, 12, 23, 40),
              eventTitle: 'Feriado oficial',
            ),
          ];
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: logger),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agora não'));
    await tester.pumpAndSettle();
    expect(gateway.officialCalendarApplyCalls, 0);

    gateway.officialCalendarError = const PythonBackendException(
      PythonBackendError.unavailable,
    );
    await tester.tap(find.byKey(const Key('ufmg-sync-all')));
    await tester.pumpAndSettle();
    expect(logger.errorContexts, contains('official_calendar_sync'));
    expect(logger.errorContexts, contains('official_calendar_preview'));
    expect(logger.events, contains('official_calendar_preview_started'));
    expect(logger.events, contains('official_calendar_preview_succeeded'));
    expect(logger.events, contains('official_calendar_preview_failed'));
  });

  testWidgets(
    'presents the connected account as independent academic sources',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Conta acadêmica UFMG'), findsOneWidget);
      expect(find.byKey(const Key('ufmg-account-overview')), findsOneWidget);
      expect(find.text('Fontes acadêmicas'), findsOneWidget);
      expect(find.byKey(const Key('ufmg-sources-grid')), findsOneWidget);
      expect(find.byKey(const Key('ufmg-source-siga')), findsOneWidget);
      expect(find.byKey(const Key('ufmg-source-moodle')), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('ufmg-manage-connection')),
      );
      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      expect(find.text('Seus registros são preservados'), findsNothing);
    },
  );

  testWidgets('formats observed UFMG credential age at each scale', (
    tester,
  ) async {
    final cases = <(int, String)>[
      (30, 'Conectada há menos de 1 min'),
      (120, 'Conectada há 2 min'),
      (3600, 'Conectada há 1 h'),
      (3660, 'Conectada há 1 h 1 min'),
      (86400, 'Conectada há 1 dia'),
      (172800, 'Conectada há 2 dias'),
    ];

    for (final (ageSeconds, label) in cases) {
      final gateway = _Gateway(
        status: PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
          ageSeconds: ageSeconds,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            key: ValueKey(ageSeconds),
            gateway: gateway,
            logger: _Logger(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(label), findsOneWidget);
    }
  });

  testWidgets('keeps Moodle available after a SIGA synchronization failure', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..syncError = const PythonBackendException(
            PythonBackendError.ufmgUnavailable,
          );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('ufmg-source-siga-error')), findsOneWidget);
    expect(find.byKey(const Key('ufmg-sync-moodle')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('ufmg-sync-moodle')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('points synchronized results back to disciplines and calendar', (
    tester,
  ) async {
    var coursesOpened = 0;
    var calendarOpened = 0;
    final logger = _Logger();
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          gateway: gateway,
          logger: logger,
          onOpenCourses: () async => coursesOpened++,
          onOpenCalendar: () async => calendarOpened++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-open-courses')));
    await tester.tap(find.byKey(const Key('ufmg-open-courses')));
    expect(coursesOpened, 1);
    expect(
      logger.parameters,
      contains(containsPair('action', 'ufmg_open_courses')),
    );

    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-open-calendar')));
    await tester.tap(find.byKey(const Key('ufmg-open-calendar')));
    expect(calendarOpened, 1);
    expect(
      logger.parameters,
      contains(containsPair('action', 'ufmg_open_calendar')),
    );
  });

  testWidgets('explains synchronization failures and expired sessions', (
    tester,
  ) async {
    final failures = <(Object, String)>[
      (
        const PythonBackendException(
          PythonBackendError.ufmgReauthenticationRequired,
        ),
        'Sua sessão expirou. Reconecte para sincronizar.',
      ),
      (
        const PythonBackendException(PythonBackendError.ufmgUnavailable),
        'Não foi possível sincronizar com a UFMG agora.',
      ),
      (
        const PythonBackendException(PythonBackendError.rateLimited),
        'Muitas tentativas seguidas.',
      ),
      (
        const PythonBackendException(PythonBackendError.invalidResponse),
        'Não foi possível sincronizar os dados da UFMG.',
      ),
      (StateError('offline'), 'Não foi possível sincronizar os dados da UFMG.'),
    ];

    for (final failure in failures) {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      )..syncError = failure.$1;
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
      await tester.pumpAndSettle();

      expect(find.textContaining(failure.$2), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('handles expired and failed SIGA synchronization safely', (
    tester,
  ) async {
    final failures = <(Object, String)>[
      (
        const PythonBackendException(
          PythonBackendError.ufmgReauthenticationRequired,
        ),
        'Sua sessão expirou. Reconecte para sincronizar.',
      ),
      (
        const PythonBackendException(PythonBackendError.ufmgUnavailable),
        'Não foi possível sincronizar com a UFMG agora.',
      ),
      (
        const PythonBackendException(PythonBackendError.unavailable),
        'Não foi possível sincronizar com a UFMG agora.',
      ),
      (
        const PythonBackendException(PythonBackendError.timeout),
        'Não foi possível sincronizar com a UFMG agora.',
      ),
      (
        const PythonBackendException(PythonBackendError.rateLimited),
        'Muitas tentativas seguidas. Aguarde um pouco e tente novamente.',
      ),
      (
        const PythonBackendException(PythonBackendError.invalidResponse),
        'Não foi possível sincronizar os dados da UFMG.',
      ),
      (
        StateError('unexpected'),
        'Não foi possível sincronizar os dados da UFMG.',
      ),
    ];
    for (var index = 0; index < failures.length; index++) {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      )..syncError = failures[index].$1;
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey('schedule-failure-$index'),
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
      await tester.pumpAndSettle();

      expect(find.text(failures[index].$2), findsOneWidget);
    }
  });

  testWidgets('asks for reconnection when the saved UFMG session expired', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
              createdAt: DateTime.utc(2026, 10, 12, 12),
              expiresAt: DateTime.utc(2026, 10, 12, 21),
            ),
          )
          ..syncError = const PythonBackendException(
            PythonBackendError.ufmgReauthenticationRequired,
          );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
    await tester.pumpAndSettle();

    expect(
      find.text('Sua sessão expirou. Reconecte para sincronizar.'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
  });

  testWidgets('explains import outages, throttling, and unexpected failures', (
    tester,
  ) async {
    final failures = <(Object, String)>[
      (
        const PythonBackendException(PythonBackendError.timeout),
        'Não foi possível sincronizar com a UFMG agora.',
      ),
      (
        const PythonBackendException(PythonBackendError.unavailable),
        'Não foi possível sincronizar com a UFMG agora.',
      ),
      (
        const PythonBackendException(PythonBackendError.rateLimited),
        'Muitas tentativas seguidas. Aguarde um pouco e tente novamente.',
      ),
      (
        const PythonBackendException(PythonBackendError.invalidResponse),
        'Não foi possível sincronizar os dados da UFMG.',
      ),
      (
        StateError('unexpected'),
        'Não foi possível sincronizar os dados da UFMG.',
      ),
    ];
    for (var index = 0; index < failures.length; index++) {
      final gateway = _Gateway(
        status: PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
          createdAt: DateTime.utc(2026, 10, 12, 12),
          expiresAt: DateTime.utc(2026, 10, 12, 21),
        ),
      )..syncError = failures[index].$1;
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(index),
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-siga')));
      await tester.pumpAndSettle();

      expect(find.text(failures[index].$2), findsOneWidget);
    }
  });

  testWidgets(
    'shows expired state, reconnects, and disconnects after confirmation',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: false,
          reauthenticationRequired: true,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Sua sessão expirou'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('ufmg-username')), 'student');
      await tester.enterText(find.byKey(const Key('ufmg-password')), 'secret');
      await tester.tap(find.byKey(const Key('ufmg-connect')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-disconnect')));
      await tester.tap(find.byKey(const Key('ufmg-disconnect')));
      await tester.pumpAndSettle();
      expect(find.text('Desconectar da UFMG?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Desconectar'));
      await tester.pumpAndSettle();

      expect(gateway.disconnectCalls, 1);
      expect(find.byKey(const Key('ufmg-username')), findsOneWidget);
    },
  );

  testWidgets('explains invalid credentials and lets the user retry', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: false,
              reauthenticationRequired: false,
            ),
          )
          ..connectError = const PythonBackendException(
            PythonBackendError.ufmgCredentialsInvalid,
          );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('ufmg-username')), 'student');
    await tester.enterText(find.byKey(const Key('ufmg-password')), 'wrong');
    await tester.tap(find.byKey(const Key('ufmg-connect')));
    await tester.pumpAndSettle();

    expect(find.text('Usuário ou senha da UFMG inválidos.'), findsOneWidget);
    expect(find.byKey(const Key('ufmg-password')), findsOneWidget);
    expect(find.text('wrong'), findsNothing);
  });

  testWidgets(
    'reports status and disconnect failures and supports cancellation',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: false,
          reauthenticationRequired: false,
        ),
      )..statusError = StateError('offline');
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Não foi possível consultar a conexão com a UFMG.'),
        findsOneWidget,
      );

      gateway.statusError = null;
      gateway.status = PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
        createdAt: DateTime.utc(2026, 10, 12, 12),
        expiresAt: DateTime.utc(2026, 10, 12, 21),
      );
      await tester.pumpWidget(
        MaterialApp(
          key: const Key('connected-app'),
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-reconnect')));
      await tester.tap(find.byKey(const Key('ufmg-reconnect')));
      await tester.pumpAndSettle();
      expect(find.text('Renovar conexão'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('ufmg-username')),
        'temporary',
      );
      await tester.enterText(
        find.byKey(const Key('ufmg-password')),
        'temporary',
      );
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('ufmg-username')), findsNothing);

      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-disconnect')));
      await tester.tap(find.byKey(const Key('ufmg-disconnect')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Cancelar'));
      await tester.pumpAndSettle();
      expect(gateway.disconnectCalls, 0);

      gateway.disconnectError = const PythonBackendException(
        PythonBackendError.ufmgUnavailable,
      );
      await tester.ensureVisible(find.byKey(const Key('ufmg-disconnect')));
      await tester.tap(find.byKey(const Key('ufmg-disconnect')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Desconectar'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'A UFMG está indisponível no momento. Tente novamente mais tarde.',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('validates the form and maps retryable and generic failures', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: false,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-connect')));
    await tester.pumpAndSettle();
    expect(find.text('Informe seu usuário da UFMG.'), findsOneWidget);
    expect(find.text('Informe sua senha da UFMG.'), findsOneWidget);

    for (final entry in [
      (
        const PythonBackendException(PythonBackendError.rateLimited),
        'Muitas tentativas seguidas. Aguarde um pouco e tente novamente.',
      ),
      (
        const PythonBackendException(PythonBackendError.timeout),
        'A UFMG está indisponível no momento. Tente novamente mais tarde.',
      ),
      (
        StateError('unexpected'),
        'Não foi possível atualizar a conexão com a UFMG.',
      ),
    ]) {
      gateway.connectError = entry.$1;
      await tester.enterText(find.byKey(const Key('ufmg-username')), 'student');
      await tester.enterText(find.byKey(const Key('ufmg-password')), 'secret');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text(entry.$2), findsOneWidget);
    }
  });

  testWidgets('rejects usernames with spaces and space-only passwords', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: false,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('ufmg-username')), 'stu dent');
    await tester.enterText(find.byKey(const Key('ufmg-password')), '   ');
    await tester.tap(find.byKey(const Key('ufmg-connect')));
    await tester.pumpAndSettle();
    expect(find.text('O usuário da UFMG não usa espaços.'), findsOneWidget);
    expect(find.text('Informe sua senha da UFMG.'), findsOneWidget);
    expect(gateway.credentials, isEmpty);
    // Username com espaço nas pontas também é recusado.
    await tester.enterText(find.byKey(const Key('ufmg-username')), ' student ');
    await tester.enterText(find.byKey(const Key('ufmg-password')), 'secret');
    await tester.tap(find.byKey(const Key('ufmg-connect')));
    await tester.pumpAndSettle();
    expect(find.text('O usuário da UFMG não usa espaços.'), findsOneWidget);
    expect(gateway.credentials, isEmpty);
    // Válido conecta e envia o username sem espaços.
    await tester.enterText(find.byKey(const Key('ufmg-username')), 'student');
    await tester.tap(find.byKey(const Key('ufmg-connect')));
    await tester.pumpAndSettle();
    expect(gateway.credentials, [('student', 'secret')]);
  });

  testWidgets('discovers and explains Moodle content candidates', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final logger = _Logger();
    final openedUris = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
          openExternalUri: (uri) async {
            openedUris.add(uri);
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final button = find.byKey(const Key('ufmg-sync-moodle'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();

    expect(gateway.contentDiscoveryCalls, 1);
    expect(find.textContaining('3 itens encontrados'), findsNothing);
    expect(find.byKey(const Key('ufmg-academic-agenda')), findsNothing);
    expect(find.textContaining('Download direto disponível'), findsNothing);
    expect(find.text('DCC203 • 3 materiais'), findsOneWidget);
    expect(find.text('MAT001 • Nenhum material encontrado'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    expect(find.text('Plano de ensino'), findsOneWidget);
    expect(find.text('Possível plano de ensino'), findsOneWidget);
    expect(find.text('Possível cronograma'), findsOneWidget);
    expect(find.text('Material da disciplina • Metaturma'), findsOneWidget);
    expect(find.byKey(const Key('moodle-material-open-103')), findsNothing);
    await tester.tap(find.byKey(const Key('moodle-material-open-101')));
    await tester.pumpAndSettle();
    expect(openedUris, [
      Uri.parse('https://virtual.ufmg.br/20262/mod/page/view.php?id=101'),
    ]);
    expect(logger.events, contains('moodle_material_open_succeeded'));
    expect(
      find.textContaining('Disciplina não localizada no Moodle'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Mais de uma disciplina correspondente no Moodle'),
      findsOneWidget,
    );
    expect(logger.events, contains('moodle_sync_succeeded'));
    expect(logger.events, contains('moodle_sync_succeeded'));
  });

  testWidgets('imports teaching plans in one batch from the overview', (
    tester,
  ) async {
    PythonMoodleContentDiscovery discoveryWithPlans(int count) {
      return PythonMoodleContentDiscovery(
        candidateTotal: count,
        metaturmaCandidateTotal: 0,
        courses: [
          for (var i = 0; i < count; i++)
            PythonMoodleCourseContent(
              courseId: 'course-$i',
              courseCode: 'C$i',
              term: '2026-2',
              moodleCourseId: '${100 + i}',
              status: PythonMoodleContentStatus.found,
              candidates: [
                PythonMoodleContentCandidate(
                  sourceId: '${700 + i}',
                  moodleCourseId: '${100 + i}',
                  kind: 'link',
                  title: 'Plano de ensino',
                  url: Uri.parse(
                    'https://virtual.ufmg.br/20262/mod/url/view.php?id=${700 + i}',
                  ),
                  relevance: 'teaching_plan',
                  origin: PythonMoodleContentOrigin.canonical,
                ),
              ],
            ),
        ],
      );
    }

    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..materialCatalog = discoveryWithPlans(2);
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final batchButton = find.byKey(const Key('moodle-teaching-plan-batch'));
    await tester.ensureVisible(batchButton);
    expect(find.text('Validar 2 planos em lote'), findsOneWidget);
    await tester.tap(batchButton);
    await tester.pumpAndSettle();

    expect(gateway.teachingPlanBatchRequests, hasLength(1));
    expect(
      gateway.teachingPlanBatchRequests.single
          .map((plan) => plan.sourceId)
          .toList(),
      ['700', '701'],
    );
    expect(find.text('2 planos de ensino importados.'), findsOneWidget);
    expect(logger.actions, contains('moodle_teaching_plan_batch_import'));
    expect(logger.events, contains('moodle_teaching_plan_import_succeeded'));

    gateway.teachingPlanBatchFailed = 1;
    await tester.ensureVisible(batchButton);
    await tester.tap(batchButton);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 300));

    expect(gateway.teachingPlanBatchRequests, hasLength(2));
    expect(find.text('2 planos importados, 1 falharam.'), findsOneWidget);
  });

  testWidgets('batch skips ambiguous courses and splits beyond 20 plans', (
    tester,
  ) async {
    PythonMoodleCourseContent courseWithPlan(String id, int planCount) {
      return PythonMoodleCourseContent(
        courseId: id,
        courseCode: id.toUpperCase(),
        term: '2026-2',
        moodleCourseId: id,
        status: PythonMoodleContentStatus.found,
        candidates: [
          for (var i = 0; i < planCount; i++)
            PythonMoodleContentCandidate(
              sourceId: '$id-$i',
              moodleCourseId: id,
              kind: 'link',
              title: 'Plano de ensino $i',
              url: Uri.parse(
                'https://virtual.ufmg.br/20262/mod/url/view.php?id=$i',
              ),
              relevance: 'teaching_plan',
              origin: PythonMoodleContentOrigin.canonical,
            ),
        ],
      );
    }

    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..materialCatalog = PythonMoodleContentDiscovery(
            candidateTotal: 26,
            metaturmaCandidateTotal: 0,
            courses: [
              for (var i = 0; i < 25; i++) courseWithPlan('c$i', 1),
              courseWithPlan('amb', 2),
            ],
          );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final batchButton = find.byKey(const Key('moodle-teaching-plan-batch'));
    await tester.ensureVisible(batchButton);
    expect(find.text('Validar 25 planos em lote'), findsOneWidget);
    await tester.tap(batchButton);
    await tester.pumpAndSettle();

    expect(
      gateway.teachingPlanBatchRequests.map((plans) => plans.length).toList(),
      [20, 5],
    );
    expect(
      gateway.teachingPlanBatchRequests
          .expand((plans) => plans)
          .any((plan) => plan.courseId == 'amb'),
      isFalse,
    );
    expect(find.text('25 planos de ensino importados.'), findsOneWidget);
  });

  testWidgets('shows a failure snackbar when the batch import fails', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..materialCatalog = PythonMoodleContentDiscovery(
            candidateTotal: 2,
            metaturmaCandidateTotal: 0,
            courses: [
              for (var i = 0; i < 2; i++)
                PythonMoodleCourseContent(
                  courseId: 'course-$i',
                  courseCode: 'C$i',
                  term: '2026-2',
                  moodleCourseId: '${100 + i}',
                  status: PythonMoodleContentStatus.found,
                  candidates: [
                    PythonMoodleContentCandidate(
                      sourceId: '${700 + i}',
                      moodleCourseId: '${100 + i}',
                      kind: 'link',
                      title: 'Plano de ensino',
                      url: Uri.parse(
                        'https://virtual.ufmg.br/20262/mod/url/view.php?id=${700 + i}',
                      ),
                      relevance: 'teaching_plan',
                      origin: PythonMoodleContentOrigin.canonical,
                    ),
                  ],
                ),
            ],
          )
          ..teachingPlanBatchError = StateError('boom');
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(
      find.byKey(const Key('moodle-teaching-plan-batch')),
    );
    await tester.tap(find.byKey(const Key('moodle-teaching-plan-batch')));
    await tester.pumpAndSettle();

    expect(gateway.teachingPlanBatchRequests, hasLength(1));
    expect(
      find.text('Não foi possível importar os planos agora.'),
      findsOneWidget,
    );
    expect(logger.events, contains('moodle_teaching_plan_import_failed'));
    expect(logger.errorContexts, contains('moodle_teaching_plan_batch'));
  });

  testWidgets('validates an official Diario plan without downloading it', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..undatedAssessmentTotal = 6
          ..reconciliationMissing = 2
          ..reconciliationConflicting = 1
          ..reconciliationAssessmentsLinked = 1
          ..reconciliationOutsideSchedule = 1
          ..reconciliationExcluded = [
            PythonTeachingPlanChange(
              action: 'excluded',
              date: DateTime.utc(2026, 8, 12),
              startsAt: '19:00',
              endsAt: '20:40',
              subject: 'Reposição especial',
              reason: 'unsupported_lesson_count',
              lessonCount: 3,
            ),
          ]
          ..materialCatalog = PythonMoodleContentDiscovery(
            candidateTotal: 1,
            metaturmaCandidateTotal: 0,
            courses: [
              PythonMoodleCourseContent(
                courseId: 'dcc203',
                courseCode: 'DCC203',
                term: '2026-2',
                moodleCourseId: '3701',
                status: PythonMoodleContentStatus.found,
                candidates: [
                  PythonMoodleContentCandidate(
                    sourceId: '701',
                    moodleCourseId: '3701',
                    kind: 'link',
                    title: 'Plano de ensino',
                    url: Uri.parse(
                      'https://virtual.ufmg.br/20262/mod/url/view.php?id=701',
                    ),
                    relevance: 'teaching_plan',
                    origin: PythonMoodleContentOrigin.canonical,
                  ),
                ],
              ),
            ],
          );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    final probeButton = find.byKey(const Key('moodle-diario-probe-701'));
    await tester.ensureVisible(probeButton);
    await tester.tap(probeButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Aplicar alterações em DCC203?'), findsOneWidget);
    expect(find.textContaining('Adicionar aula'), findsWidgets);
    expect(find.textContaining('Aula 1'), findsOneWidget);
    expect(find.textContaining('Aula 2'), findsOneWidget);
    expect(find.textContaining('Reposição especial'), findsOneWidget);
    expect(
      find.textContaining('quantidade de aulas não reconhecida'),
      findsOneWidget,
    );
    expect(
      find.textContaining('58 de 60 horas-aula de 50 minutos'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('teaching-plan-reconciliation-cancel')),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await tester.ensureVisible(probeButton);
    await tester.tap(probeButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.byKey(const Key('teaching-plan-reconciliation-apply')),
    );
    await tester.pumpAndSettle();

    expect(gateway.diarioImportRequests, [
      ('dcc203', '2026-2', '701'),
      ('dcc203', '2026-2', '701'),
    ]);
    expect(gateway.reconciliationRequests, [
      ('dcc203', false),
      ('dcc203', false),
      ('dcc203', true),
    ]);
    expect(
      find.text(
        'Plano importado: 2 avaliações, 30 aulas e 2 critérios. '
        '6 avaliações ainda estão sem data. 2 atualizações aplicadas ao calendário. '
        '1 conflito precisa de revisão. '
        '1 item fora da grade foi mantido fora da frequência.',
      ),
      findsOneWidget,
    );
    expect(logger.events, contains('moodle_teaching_plan_import_succeeded'));
    gateway.diarioNotPublished = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.ensureVisible(probeButton);
    await tester.tap(probeButton);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('O plano de ensino ainda não foi publicado.'),
      findsOneWidget,
    );
    expect(gateway.reconciliationRequests.length, 3);
  });

  testWidgets(
    'explains outside-grade plan items when there is nothing to apply',
    (tester) async {
      final gateway =
          _Gateway(
              status: const PythonUFMGSessionStatus(
                connected: true,
                reauthenticationRequired: false,
              ),
            )
            ..reconciliationOutsideSchedule = 18
            ..reconciliationConflicting = 1
            ..reconciliationExcluded = [
              PythonTeachingPlanChange(
                action: 'excluded',
                date: DateTime.utc(2026, 8, 12),
                startsAt: '19:00',
                endsAt: '20:40',
                subject: 'Reposição especial',
                reason: 'unsupported_lesson_count',
                lessonCount: 3,
              ),
            ]
            ..materialCatalog = PythonMoodleContentDiscovery(
              candidateTotal: 1,
              metaturmaCandidateTotal: 0,
              courses: [
                PythonMoodleCourseContent(
                  courseId: 'dcc203',
                  courseCode: 'DCC203',
                  term: '2026-2',
                  moodleCourseId: '3701',
                  status: PythonMoodleContentStatus.found,
                  candidates: [
                    PythonMoodleContentCandidate(
                      sourceId: '701',
                      moodleCourseId: '3701',
                      kind: 'link',
                      title: 'Plano de ensino',
                      url: Uri.parse(
                        'https://virtual.ufmg.br/20262/mod/url/view.php?id=701',
                      ),
                      relevance: 'teaching_plan',
                      origin: PythonMoodleContentOrigin.canonical,
                    ),
                  ],
                ),
              ],
            );
      final logger = _Logger();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: logger,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('moodle-content-dcc203')),
      );
      await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
      await tester.pumpAndSettle();
      final probeButton = find.byKey(const Key('moodle-diario-probe-701'));
      await tester.ensureVisible(probeButton);
      await tester.tap(probeButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.byKey(const Key('teaching-plan-no-change-notice')),
        findsOneWidget,
      );
      expect(
        find.text('Plano importado sem alterações automáticas'),
        findsOneWidget,
      );
      expect(
        find.textContaining('18 itens estão fora da grade'),
        findsOneWidget,
      );
      expect(
        find.textContaining('1 conflito precisa de revisão manual'),
        findsOneWidget,
      );
      expect(find.textContaining('Reposição especial'), findsOneWidget);
      expect(
        find.textContaining('quantidade de aulas não reconhecida'),
        findsOneWidget,
      );
      expect(gateway.reconciliationRequests, [('dcc203', false)]);
      expect(
        logger.actions,
        contains('moodle_teaching_plan_review_notice_shown'),
      );

      await tester.tap(
        find.byKey(const Key('teaching-plan-no-change-notice-close')),
      );
      await tester.pumpAndSettle();

      expect(
        logger.actions,
        contains('moodle_teaching_plan_review_notice_acknowledged'),
      );
      expect(
        find.textContaining('18 itens fora da grade foram mantidos'),
        findsOneWidget,
      );
    },
  );

  testWidgets('explains expired Diario validation', (tester) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..materialCatalog = PythonMoodleContentDiscovery(
            candidateTotal: 1,
            metaturmaCandidateTotal: 0,
            courses: [
              PythonMoodleCourseContent(
                courseId: 'dcc203',
                courseCode: 'DCC203',
                term: '2026-2',
                moodleCourseId: '3701',
                status: PythonMoodleContentStatus.found,
                candidates: [
                  PythonMoodleContentCandidate(
                    sourceId: '701',
                    moodleCourseId: '3701',
                    kind: 'link',
                    title: 'Plano de ensino',
                    url: Uri.parse(
                      'https://virtual.ufmg.br/20262/mod/url/view.php?id=701',
                    ),
                    relevance: 'teaching_plan',
                    origin: PythonMoodleContentOrigin.canonical,
                  ),
                ],
              ),
            ],
          );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    final probeButton = find.byKey(const Key('moodle-diario-probe-701'));
    await tester.ensureVisible(probeButton);

    gateway.diarioProbeError = const PythonBackendException(
      PythonBackendError.ufmgReauthenticationRequired,
    );
    await tester.tap(probeButton);
    await tester.pumpAndSettle();
    expect(
      find.text('Reconecte a UFMG para importar este plano.'),
      findsOneWidget,
    );

    expect(logger.events, contains('moodle_teaching_plan_import_failed'));
  });

  testWidgets('explains an unexpected Diario validation failure', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..diarioProbeError = StateError('invalid response')
          ..materialCatalog = PythonMoodleContentDiscovery(
            candidateTotal: 1,
            metaturmaCandidateTotal: 0,
            courses: [
              PythonMoodleCourseContent(
                courseId: 'dcc203',
                courseCode: 'DCC203',
                term: '2026-2',
                moodleCourseId: '3701',
                status: PythonMoodleContentStatus.found,
                candidates: [
                  PythonMoodleContentCandidate(
                    sourceId: '701',
                    moodleCourseId: '3701',
                    kind: 'link',
                    title: 'Plano de ensino',
                    url: Uri.parse(
                      'https://virtual.ufmg.br/20262/mod/url/view.php?id=701',
                    ),
                    relevance: 'teaching_plan',
                    origin: PythonMoodleContentOrigin.canonical,
                  ),
                ],
              ),
            ],
          );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    final probeButton = find.byKey(const Key('moodle-diario-probe-701'));
    await tester.ensureVisible(probeButton);
    await tester.tap(probeButton);
    await tester.pumpAndSettle();

    expect(
      find.text('Não foi possível importar este plano de ensino.'),
      findsOneWidget,
    );
  });

  testWidgets('keeps academic sources usable on a phone with enlarged text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: UFMGConnectionPage(
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: _Logger(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('ufmg-account-overview')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('ufmg-source-moodle')));
    await tester.ensureVisible(find.byKey(const Key('ufmg-manage-connection')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows the persisted material catalog before a new Moodle sync', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    gateway.materialCatalog = await gateway.discoverMoodleContent();
    gateway.contentDiscoveryCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(gateway.materialCatalogCalls, 1);
    expect(gateway.contentDiscoveryCalls, 0);
    expect(find.text('Seus materiais'), findsOneWidget);
    expect(find.byKey(const Key('moodle-content-dcc203')), findsOneWidget);
  });

  testWidgets(
    'keeps Moodle sync useful when capability probing is unavailable',
    (tester) async {
      final gateway =
          _Gateway(
              status: const PythonUFMGSessionStatus(
                connected: true,
                reauthenticationRequired: false,
              ),
            )
            ..capabilityError = const PythonBackendException(
              PythonBackendError.unavailable,
            );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Não foi possível validar o download direto agora'),
        findsNothing,
      );
      expect(find.textContaining('3 itens encontrados'), findsNothing);
    },
  );

  testWidgets('downloads Moodle file materials without a browser login', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final openedUris = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          openExternalUri: (uri) async {
            openedUris.add(uri);
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pumpAndSettle();

    expect(gateway.materialFileRequests, [('2026-2', '3701', '102')]);
    expect(openedUris.single.pathSegments[1], 'tokenpluginfile.php');
  });

  testWidgets('saves and opens an Android private material copy', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final cache = _MaterialCache();
    final logger = _Logger();
    final openedUris = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
          materialFileCache: cache,
          openExternalUri: (uri) async {
            openedUris.add(uri);
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pumpAndSettle();

    expect(openedUris, isEmpty);
    expect(cache.saved.single.name, 'Cronograma.pdf');
    expect(find.text('Cronograma.pdf'), findsOneWidget);
    expect(find.text('123 B no dispositivo'), findsOneWidget);
    expect(logger.events, contains('moodle_material_cache_save_succeeded'));

    final cachedOpen = find.widgetWithText(ListTile, 'Cronograma.pdf');
    await tester.ensureVisible(cachedOpen);
    await tester.tap(cachedOpen);
    await tester.pumpAndSettle();
    expect(cache.opened, [cache.files.single.id]);
    expect(logger.events, contains('moodle_material_cache_open_succeeded'));
    final cachedOpenButton = find.byKey(
      Key('cached-material-open-${cache.files.single.id}'),
    );
    await tester.ensureVisible(cachedOpenButton);
    await tester.tap(cachedOpenButton);
    await tester.pumpAndSettle();
    expect(cache.opened, [cache.files.single.id, cache.files.single.id]);
  });

  testWidgets('queues Android material downloads without blocking the page', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final cache = _BackgroundMaterialCache();
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pumpAndSettle();

    expect(cache.queued.single.name, 'Cronograma.pdf');
    expect(cache.saved, isEmpty);
    expect(find.text('Download iniciado.'), findsOneWidget);
    expect(
      logger.events,
      contains('moodle_material_download_enqueue_succeeded'),
    );
  });

  testWidgets('shows native download queue progress in the app', (
    tester,
  ) async {
    final logger = _Logger();
    final cache = _BackgroundMaterialCache()
      ..progress.addAll([
        const MaterialDownloadProgress(
          id: 'queued-id',
          name: 'Plano offline.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 100,
          failureCode: 'timeout',
        ),
        const MaterialDownloadProgress(
          id: 'finished-id',
          name: 'Concluído.pdf',
          state: MaterialDownloadState.succeeded,
          downloaded: 100,
          total: 100,
        ),
      ]);
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: logger,
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Plano offline.pdf'), findsOneWidget);
    expect(
      find.text('Falhou: o Moodle demorou para responder'),
      findsOneWidget,
    );
    expect(logger.events, contains('moodle_material_download_failed'));

    final dismiss = find.byKey(
      const Key('material-download-dismiss-queued-id'),
    );
    await tester.ensureVisible(dismiss);
    await tester.tap(dismiss);
    await tester.pumpAndSettle();

    expect(find.text('Plano offline.pdf'), findsNothing);
    expect(cache.progress.map((download) => download.id), ['finished-id']);
    final interaction = logger.events.lastIndexOf('ui_interaction');
    expect(interaction, isNonNegative);
    expect(
      logger.parameters[interaction],
      containsPair('action', 'moodle_material_download_failure_dismiss'),
    );
  });

  testWidgets('keeps a failed download visible when dismissing it fails', (
    tester,
  ) async {
    final cache = _BackgroundMaterialCache()
      ..dismissError = StateError('native failure')
      ..progress.add(
        const MaterialDownloadProgress(
          id: 'failed-id',
          name: 'Falha.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 100,
          failureCode: 'io_failure',
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final dismiss = find.byKey(
      const Key('material-download-dismiss-failed-id'),
    );
    await tester.ensureVisible(dismiss);
    await tester.tap(dismiss);
    await tester.pumpAndSettle();

    expect(find.text('Falha.pdf'), findsOneWidget);
    expect(find.text('Não foi possível remover a falha.'), findsOneWidget);
  });

  testWidgets('downloads every file material from one discipline as a batch', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final cache = _BackgroundMaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('moodle-download-all')));
    await tester.pumpAndSettle();
    expect(find.text('Baixar todos os materiais?'), findsOneWidget);
    await tester.tap(find.text('Baixar'));
    await tester.pumpAndSettle();

    expect(cache.queued, hasLength(1));
    expect(cache.queued.single.name, 'Cronograma.pdf');
    expect(find.text('1 de 1 materiais preparados'), findsOneWidget);
  });

  testWidgets('enqueues a batch only after every authorization is prepared', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final secondCandidate = PythonMoodleContentCandidate(
      sourceId: '104',
      moodleCourseId: '3701',
      kind: 'file',
      title: 'Exercícios',
      url: Uri.parse(
        'https://virtual.ufmg.br/20262/mod/resource/view.php?id=104',
      ),
      relevance: 'other',
      origin: PythonMoodleContentOrigin.canonical,
    );
    final original = await gateway.discoverMoodleContent();
    final course = original.courses.first;
    gateway.materialCatalog = PythonMoodleContentDiscovery(
      candidateTotal: original.candidateTotal + 1,
      metaturmaCandidateTotal: original.metaturmaCandidateTotal,
      courses: [
        PythonMoodleCourseContent(
          courseId: course.courseId,
          courseCode: course.courseCode,
          term: course.term,
          moodleCourseId: course.moodleCourseId,
          status: course.status,
          candidates: [...course.candidates, secondCandidate],
        ),
        ...original.courses.skip(1),
      ],
    );
    gateway.materialFileCompleters['102'] = Completer();
    gateway.materialFileCompleters['104'] = Completer();
    final cache = _BackgroundMaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final downloadAll = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(downloadAll);
    await tester.tap(downloadAll);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pump();

    gateway.materialFileCompleters['102']!.complete([
      _materialFile('Cronograma.pdf', 123),
    ]);
    await tester.pump();
    expect(cache.queued, isEmpty);
    expect(cache.preparationActive, isTrue);

    gateway.materialFileCompleters['104']!.complete([
      _materialFile('Exercicios.pdf', 456),
    ]);
    await tester.pumpAndSettle();
    expect(cache.queued.map((item) => item.name), [
      'Cronograma.pdf',
      'Exercicios.pdf',
    ]);
    expect(cache.preparationActive, isFalse);
    expect(cache.preparationReleases, 1);
  });

  for (final unmount in [false, true]) {
    testWidgets(
      'logs preparation startup denial without requests or a stuck spinner (unmount=$unmount)',
      (tester) async {
        final gateway = _Gateway(
          status: const PythonUFMGSessionStatus(
            connected: true,
            reauthenticationRequired: false,
          ),
        );
        final cache = _BackgroundMaterialCache()
          ..preparationStart = Completer<void>();
        final logger = _Logger();
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              view: UFMGView.materials,
              gateway: gateway,
              logger: logger,
              materialFileCache: cache,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
        await tester.pumpAndSettle();
        final downloadAll = find.byKey(const Key('moodle-download-all'));
        await tester.ensureVisible(downloadAll);
        await tester.tap(downloadAll);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Baixar'));
        await tester.pump();
        if (unmount) {
          await tester.pumpWidget(const MaterialApp(home: SizedBox()));
        }
        final denial = PlatformException(
          code: 'material_preparation_start_denied',
          message: 'Android rejected the scope',
          details: {
            'stage': 'foreground_ack',
            'cause_type': 'ForegroundServiceStartNotAllowedException',
          },
        );
        cache.preparationStart!.completeError(denial);
        await tester.pumpAndSettle();
        expect(gateway.materialFileRequests, isEmpty);
        expect(cache.queued, isEmpty);
        expect(logger.events, contains('moodle_material_batch_prepare_failed'));
        expect(logger.errors, contains(same(denial)));
        final details = ErrorLogDetails.from(denial);
        expect(details.code, 'material_preparation_start_denied');
        expect(details.details, contains('foreground_ack'));
        expect(
          details.details,
          contains('ForegroundServiceStartNotAllowedException'),
        );
        if (!unmount) {
          expect(
            find.text(
              'Não foi possível iniciar a preparação em segundo plano. Tente novamente.',
            ),
            findsOneWidget,
          );
          expect(find.text('Tentar novamente (1)'), findsOneWidget);
        }
      },
    );
  }

  testWidgets('offers one global batch action for Moodle file materials', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final cache = _BackgroundMaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();

    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    expect(find.text('Baixar todos os materiais?'), findsOneWidget);
    await tester.tap(find.text('Baixar'));
    await tester.pumpAndSettle();

    expect(cache.queued, hasLength(1));
    expect(find.text('1 de 1 materiais preparados'), findsOneWidget);
  });

  for (final fileStillExists in [false, true]) {
    testWidgets(
      'completed queue history only skips a real cached copy: $fileStillExists',
      (tester) async {
        final gateway = _Gateway(
          status: const PythonUFMGSessionStatus(
            connected: true,
            reauthenticationRequired: false,
          ),
        );
        const id = '2026-2/3701/102/Cronograma.pdf';
        final cache = _BackgroundMaterialCache()
          ..progress.add(
            const MaterialDownloadProgress(
              id: id,
              name: 'Cronograma.pdf',
              state: MaterialDownloadState.succeeded,
              downloaded: 123,
              total: 123,
            ),
          );
        if (fileStillExists) {
          cache.files.add(
            const CachedMaterialFile(
              id: id,
              name: 'Cronograma.pdf',
              size: 123,
              mimeType: 'application/pdf',
            ),
          );
        }
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              view: UFMGView.materials,
              gateway: gateway,
              logger: _Logger(),
              materialFileCache: cache,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
        await tester.pumpAndSettle();
        final global = find.byKey(const Key('moodle-download-all'));
        await tester.ensureVisible(global);
        await tester.tap(global);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Baixar'));
        await tester.pumpAndSettle();
        expect(cache.queued, hasLength(fileStillExists ? 0 : 1));
      },
    );
  }

  testWidgets('deduplicates a repeated material batch', (tester) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final cache = _BackgroundMaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();

    for (var attempt = 0; attempt < 2; attempt++) {
      final global = find.byKey(const Key('moodle-download-all'));
      await tester.ensureVisible(global);
      await tester.tap(global);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Baixar'));
      await tester.pumpAndSettle();
    }

    expect(cache.queued, hasLength(1));
  });

  testWidgets('retries only failed batch materials', (tester) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..materialFileFailuresRemaining = 1;
    final cache = _BackgroundMaterialCache();
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pumpAndSettle();

    expect(find.text('0 de 1 materiais preparados'), findsOneWidget);
    expect(logger.errorContexts, contains('moodle_material_prepare'));
    final details = ErrorLogDetails.from(logger.errors.single);
    expect(details.code, 'unavailable');
    expect(details.message, contains('prepare_files'));
    expect(details.message, contains('3701'));
    expect(details.message, contains('102'));
    await tester.tap(find.byKey(const Key('moodle-download-retry-failed')));
    await tester.pumpAndSettle();

    expect(cache.queued, hasLength(1));
    expect(find.text('1 de 1 materiais preparados'), findsOneWidget);
    expect(gateway.materialFileRequests, hasLength(2));
    expect(logger.events, contains('moodle_material_prepare_succeeded'));
  });

  testWidgets('reports empty file metadata as a diagnosable batch failure', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..materialFiles = const [];
    final cache = _BackgroundMaterialCache();
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pumpAndSettle();
    expect(cache.queued, isEmpty);
    expect(find.text('0 de 1 materiais preparados'), findsOneWidget);
    expect(logger.errorContexts, contains('moodle_material_prepare'));
    expect(
      ErrorLogDetails.from(logger.errors.single).message,
      contains('moodle_material_has_no_files'),
    );
  });

  testWidgets('cancels a material batch without enqueueing files', (
    tester,
  ) async {
    final cache = _BackgroundMaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();

    expect(cache.queued, isEmpty);
  });

  testWidgets('stores a material batch in a synchronous local cache', (
    tester,
  ) async {
    final cache = _MaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pumpAndSettle();

    expect(cache.saved, hasLength(1));
    expect(find.text('Cronograma.pdf'), findsOneWidget);
  });

  testWidgets('releases deduplication after queue and cache failures', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final queue = _BackgroundMaterialCache()
      ..enqueueError = StateError('queue');
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: queue,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    final download = find.byKey(const Key('moodle-material-open-102'));
    await tester.tap(download);
    await tester.pumpAndSettle();
    queue.enqueueError = null;
    await tester.tap(download);
    await tester.pumpAndSettle();
    expect(queue.enqueueAttempts, 2);
    expect(queue.queued, hasLength(1));

    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    final local = _MaterialCache()..saveError = StateError('disk');
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: local,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    final localDownload = find.byKey(const Key('moodle-material-open-102'));
    await tester.ensureVisible(localDownload);
    await tester.tap(localDownload);
    await tester.pumpAndSettle();
    local.saveError = null;
    await tester.tap(localDownload);
    await tester.pumpAndSettle();
    expect(local.saveAttempts, 2);
    expect(local.saved, hasLength(1));
  });

  testWidgets('reports one batch failure when multiple files cannot enqueue', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..materialFiles = [
            _materialFile('One.pdf', 10),
            _materialFile('Two.pdf', 20),
          ];
    final queue = _BackgroundMaterialCache()
      ..enqueueError = StateError('queue');
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: queue,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pumpAndSettle();

    expect(queue.enqueueAttempts, 2);
    expect(find.text('Tentar novamente (1)'), findsOneWidget);
  });

  testWidgets('retries a failed native download from its catalog identity', (
    tester,
  ) async {
    final cache = _BackgroundMaterialCache()
      ..progress.add(
        const MaterialDownloadProgress(
          id: '2026-2/3701/102/Cronograma.pdf',
          name: 'Cronograma.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 123,
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final retry = find.byKey(
      const Key('material-download-retry-2026-2/3701/102/Cronograma.pdf'),
    );
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pump(const Duration(seconds: 2));

    expect(cache.queued, hasLength(1));
  });

  testWidgets('reports a failed native retry when the file disappeared', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..materialFiles = [_materialFile('Outro.pdf', 20)];
    final cache = _BackgroundMaterialCache()
      ..progress.add(
        const MaterialDownloadProgress(
          id: '2026-2/3701/102/Cronograma.pdf',
          name: 'Cronograma.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 123,
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final retry = find.byKey(
      const Key('material-download-retry-2026-2/3701/102/Cronograma.pdf'),
    );
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();

    expect(
      find.text('"Cronograma.pdf" não está mais no Moodle.'),
      findsOneWidget,
    );
  });

  testWidgets('shows non-blocking preparation progress during a batch', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..materialFilesCompleter = Completer<List<PythonMoodleMaterialFile>>();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: _BackgroundMaterialCache(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pump();

    expect(find.text('0 de 1 materiais processados'), findsOneWidget);
    gateway.materialFilesCompleter!.complete([
      _materialFile('Cronograma.pdf', 123),
    ]);
    await tester.pumpAndSettle();
  });

  testWidgets('ignores repeated taps while a material download is resolving', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..materialFilesCompleter = Completer<List<PythonMoodleMaterialFile>>();
    final cache = _BackgroundMaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    final download = find.byKey(const Key('moodle-material-open-102'));
    await tester.tap(download);
    await tester.tap(download);
    await tester.pump();

    expect(gateway.materialFileRequests, [('2026-2', '3701', '102')]);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    gateway.materialFilesCompleter!.complete([
      _materialFile('Cronograma.pdf', 123),
    ]);
    await tester.pumpAndSettle();
    expect(cache.queued, hasLength(1));
  });

  testWidgets('removes one or every private material copy', (tester) async {
    final cache = _BackgroundMaterialCache()
      ..files.addAll(const [
        CachedMaterialFile(
          id: 'one',
          name: 'Plano.pdf',
          size: 2048,
          mimeType: 'application/pdf',
        ),
        CachedMaterialFile(
          id: 'two',
          name: 'Notas.txt',
          size: 512,
          mimeType: 'text/plain',
        ),
      ])
      ..progress.add(
        const MaterialDownloadProgress(
          id: 'failed-id',
          name: 'Falha antiga.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 0,
          failureCode: 'timeout',
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: false,
              reauthenticationRequired: true,
            ),
          ),
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('2.5 KB no dispositivo'), findsOneWidget);
    await tester.ensureVisible(
      find.byKey(const Key('cached-material-remove-one')),
    );
    await tester.tap(find.byKey(const Key('cached-material-remove-one')));
    await tester.pumpAndSettle();
    expect(cache.removed, ['one']);
    expect(find.text('Plano.pdf'), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('cached-material-clear')));
    await tester.tap(find.byKey(const Key('cached-material-clear')));
    await tester.pumpAndSettle();
    expect(find.text('Remover as cópias listadas?'), findsOneWidget);
    await tester.tap(find.text('Remover todas'));
    await tester.pumpAndSettle();
    expect(cache.clearCalls, 1);
    expect(cache.progress, isEmpty);
    expect(find.text('Arquivos neste dispositivo'), findsNothing);
  });

  testWidgets('downloads to the local cache without a duplicate action sheet', (
    tester,
  ) async {
    final cache = _MaterialCache();
    final openedUris = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: _Logger(),
          materialFileCache: cache,
          openExternalUri: (uri) async {
            openedUris.add(uri);
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pumpAndSettle();

    expect(find.text('O que deseja fazer?'), findsNothing);
    expect(openedUris, isEmpty);
    expect(cache.saved, hasLength(1));
    expect(cache.saved.single.name, 'Cronograma.pdf');
  });

  testWidgets('keeps cache failures non-blocking and observable', (
    tester,
  ) async {
    final cache = _MaterialCache()
      ..files.add(
        const CachedMaterialFile(
          id: 'one',
          name: 'Plano.pdf',
          size: 10,
          mimeType: 'application/pdf',
        ),
      )
      ..openError = StateError('open')
      ..removeError = StateError('remove')
      ..clearError = StateError('clear');
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: false,
              reauthenticationRequired: true,
            ),
          ),
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final fileTile = find.widgetWithText(ListTile, 'Plano.pdf');
    await tester.ensureVisible(fileTile);
    await tester.tap(fileTile);
    await tester.pumpAndSettle();
    expect(
      find.text('Não foi possível abrir a cópia offline.'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));

    final remove = find.byKey(const Key('cached-material-remove-one'));
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(
      find.text('Não foi possível remover a cópia offline.'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));

    await tester.ensureVisible(find.byKey(const Key('cached-material-clear')));
    await tester.tap(find.byKey(const Key('cached-material-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    expect(cache.clearCalls, 0);

    await tester.tap(find.byKey(const Key('cached-material-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remover todas'));
    await tester.pumpAndSettle();
    expect(
      find.text('Não foi possível limpar as cópias offline.'),
      findsOneWidget,
    );
  });

  testWidgets('hides a failed private cache without blocking UFMG', (
    tester,
  ) async {
    final cache = _MaterialCache()..listError = StateError('disk');
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: false,
              reauthenticationRequired: false,
            ),
          ),
          logger: logger,
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Gerenciar conexão'), findsOneWidget);
    expect(logger.events, contains('moodle_material_cache_list_failed'));
  });

  testWidgets('keeps offline copies usable while the UFMG check is pending', (
    tester,
  ) async {
    final statusCompleter = Completer<PythonUFMGSessionStatus>();
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: false,
        reauthenticationRequired: false,
      ),
    )..statusCompleter = statusCompleter;
    final cache = _MaterialCache()
      ..files.add(
        const CachedMaterialFile(
          id: 'offline',
          name: 'Offline.pdf',
          size: 50,
          mimeType: 'application/pdf',
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Conferindo a conexão com a UFMG…'), findsNothing);
    expect(find.text('Offline.pdf'), findsOneWidget);
    await tester.tap(find.widgetWithText(ListTile, 'Offline.pdf'));
    await tester.pump();
    expect(cache.opened, ['offline']);

    statusCompleter.complete(gateway.status);
    await tester.pumpAndSettle();
  });

  testWidgets('lets the student choose among multiple Moodle files', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..materialFiles = [
            _materialFile('Resumo.txt', 500),
            _materialFile('Plano.pdf', 2048),
            _materialFile('Apostila.pdf', 2 * 1024 * 1024),
          ];
    final openedUris = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          materialFileCache: const DisabledMaterialFileCache(),
          openExternalUri: (uri) async {
            openedUris.add(uri);
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Escolha um arquivo'), findsOneWidget);
    expect(find.text('500 B'), findsOneWidget);
    expect(find.text('2.0 KB'), findsOneWidget);
    expect(find.text('2.0 MB'), findsOneWidget);
    final choice = tester.widget<ListTile>(
      find.widgetWithText(ListTile, 'Plano.pdf'),
    );
    choice.onTap!();
    await tester.pumpAndSettle();

    expect(openedUris.single.path, contains('plano.pdf'));
  });

  testWidgets('explains missing and expired Moodle download authorization', (
    tester,
  ) async {
    final gateway =
        _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          )
          ..materialFilesError = const PythonBackendException(
            PythonBackendError.moodleAuthorizationRequired,
          );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pumpAndSettle();
    expect(
      find.text('Reconecte a conta UFMG para baixar "Cronograma".'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));

    gateway
      ..materialFilesError = null
      ..materialFiles = [];
    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pumpAndSettle();
    expect(find.text('"Cronograma" não está mais no Moodle.'), findsOneWidget);
    gateway.materialFilesError = StateError('unexpected');
    await tester.pump(const Duration(seconds: 5));
    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pumpAndSettle();
    expect(
      find.text('Não foi possível preparar "Cronograma" para download.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'CW18: a failed preparation is named, classified and retryable from the file hub',
    (tester) async {
      final gateway =
          _Gateway(
              status: const PythonUFMGSessionStatus(
                connected: true,
                reauthenticationRequired: false,
              ),
            )
            ..materialFilesError = const PythonBackendException(
              PythonBackendError.unavailable,
            );
      final cache = _BackgroundMaterialCache();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            materialFileCache: cache,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('moodle-content-dcc203')),
      );
      await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('moodle-material-open-102')));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Sem conexão com a UFMG para baixar "Cronograma". '
          'Tente novamente quando estiver online.',
        ),
        findsOneWidget,
      );
      // falha de preparação entra na central de arquivos com retry
      await tester.ensureVisible(
        find.byKey(const Key('material-download-retry-2026-2/3701/102')),
      );
      expect(
        find.byKey(const Key('material-download-retry-2026-2/3701/102')),
        findsOneWidget,
      );
      // retry com a rede de volta enfileira e limpa a falha persistente
      gateway.materialFilesError = null;
      await tester.tap(
        find.byKey(const Key('material-download-retry-2026-2/3701/102')),
      );
      await tester.pumpAndSettle();
      expect(cache.queued.single.name, 'Cronograma.pdf');
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('material-download-retry-2026-2/3701/102')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'CW19: one batch action per scope and the empty cache card stays hidden',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      final cache = _BackgroundMaterialCache();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            materialFileCache: cache,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
      await tester.pumpAndSettle();
      // só uma disciplina com materiais baixáveis: só o botão global
      expect(find.byKey(const Key('moodle-download-all')), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('moodle-content-dcc203')),
      );
      await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moodle-download-all-dcc203')), findsNothing);
      // cartão de cópias vazio não aparece
      expect(find.text('Arquivos neste dispositivo'), findsNothing);
    },
  );

  testWidgets(
    'CW19: with two disciplines the per-discipline batch action appears inside the card',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      final original = await gateway.discoverMoodleContent();
      final second = PythonMoodleCourseContent(
        courseId: 'mat001',
        courseCode: 'MAT001',
        term: '2026-2',
        moodleCourseId: '4953',
        status: PythonMoodleContentStatus.found,
        candidates: [
          PythonMoodleContentCandidate(
            sourceId: '201',
            moodleCourseId: '4953',
            kind: 'file',
            title: 'Slides',
            url: Uri.parse(
              'https://virtual.ufmg.br/20262/mod/resource/view.php?id=201',
            ),
            relevance: 'other',
            origin: PythonMoodleContentOrigin.canonical,
          ),
        ],
      );
      gateway.materialCatalog = PythonMoodleContentDiscovery(
        candidateTotal: original.candidateTotal + 1,
        metaturmaCandidateTotal: original.metaturmaCandidateTotal,
        courses: [
          ...original.courses.where(
            (c) => c.status != PythonMoodleContentStatus.empty,
          ),
          second,
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            materialFileCache: _BackgroundMaterialCache(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('moodle-download-all')), findsOneWidget);
      expect(find.textContaining('MAT001'), findsWidgets);
      await tester.ensureVisible(
        find.byKey(const Key('moodle-content-dcc203')),
      );
      await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('moodle-download-all-dcc203')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('moodle-download-all-mat001')), findsNothing);
      await tester.tap(find.byKey(const Key('moodle-download-all-dcc203')));
      await tester.pumpAndSettle();
      expect(find.text('Baixar todos de DCC203?'), findsOneWidget);
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'CW18: dismissing a preparation failure removes it from the file hub',
    (tester) async {
      final gateway =
          _Gateway(
              status: const PythonUFMGSessionStatus(
                connected: true,
                reauthenticationRequired: false,
              ),
            )
            ..materialFilesError = const PythonBackendException(
              PythonBackendError.ufmgUnavailable,
            );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            materialFileCache: _BackgroundMaterialCache(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('moodle-content-dcc203')),
      );
      await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('moodle-material-open-102')));
      await tester.pumpAndSettle();
      // ufmgUnavailable também classifica como falta de rede
      expect(
        find.text(
          'Sem conexão com a UFMG para baixar "Cronograma". '
          'Tente novamente quando estiver online.',
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const Key('material-download-dismiss-2026-2/3701/102')),
      );
      await tester.tap(
        find.byKey(const Key('material-download-dismiss-2026-2/3701/102')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('material-download-progress-2026-2/3701/102')),
        findsNothing,
      );
      expect(find.text('Arquivos neste dispositivo'), findsNothing);
    },
  );

  Future<_Gateway> catalogGateway({bool twoDisciplines = false}) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    final original = await gateway.discoverMoodleContent();
    gateway.materialCatalog = PythonMoodleContentDiscovery(
      candidateTotal: original.candidateTotal + (twoDisciplines ? 1 : 0),
      metaturmaCandidateTotal: original.metaturmaCandidateTotal,
      courses: [
        ...original.courses.where(
          (c) => c.status != PythonMoodleContentStatus.empty,
        ),
        if (twoDisciplines)
          PythonMoodleCourseContent(
            courseId: 'mat001',
            courseCode: 'MAT001',
            term: '2026-2',
            moodleCourseId: '4953',
            status: PythonMoodleContentStatus.found,
            candidates: [
              PythonMoodleContentCandidate(
                sourceId: '201',
                moodleCourseId: '4953',
                kind: 'file',
                title: 'Slides',
                url: Uri.parse(
                  'https://virtual.ufmg.br/20262/mod/resource/view.php?id=201',
                ),
                relevance: 'other',
                origin: PythonMoodleContentOrigin.canonical,
              ),
            ],
          ),
      ],
    );
    return gateway;
  }

  MaterialPreparationFailureRecord preparationRecord(
    String sourceId,
    String name, {
    String courseId = '3701',
    String code = 'unavailable',
  }) => MaterialPreparationFailureRecord(
    materialId: '2026-2/$courseId/$sourceId',
    materialName: name,
    term: '2026-2',
    moodleCourseId: courseId,
    sourceId: sourceId,
    courseCode: 'DCC203',
    code: code,
    at: '2026-11-30T10:00:00.000Z',
  );

  testWidgets(
    'offline batch keeps every failed file with its cause in one write and one event',
    (tester) async {
      final gateway = await catalogGateway(twoDisciplines: true)
        ..materialFilesError = const PythonBackendException(
          PythonBackendError.unavailable,
        );
      final logger = _Logger();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: logger,
            userId: 'user-1',
            materialFileCache: _BackgroundMaterialCache(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final global = find.byKey(const Key('moodle-download-all'));
      await tester.ensureVisible(global);
      await tester.tap(global);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Baixar'));
      await tester.pumpAndSettle();

      final stored = await MaterialPreparationFailureCache().read('user-1');
      expect(stored.map((record) => record.materialName).toSet(), {
        'Cronograma',
        'Slides',
      });
      expect(stored.every((record) => record.code == 'unavailable'), isTrue);
      expect(find.text('Falhou: sem conexão com a UFMG'), findsNWidgets(2));
      final events = [
        for (var i = 0; i < logger.events.length; i++)
          if (logger.events[i] == 'moodle_material_preparation_failed')
            logger.parameters[i],
      ];
      expect(events, hasLength(1));
      expect(events.single?['material_count'], 2);
      expect(events.single?['failure_reason'], 'network');
    },
  );

  Future<void> downloadAll(WidgetTester tester) async {
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'an offline batch hands the platform one report for the whole batch',
    (tester) async {
      final gateway = await catalogGateway(twoDisciplines: true)
        ..materialFilesError = const PythonBackendException(
          PythonBackendError.unavailable,
        );
      final cache = _BackgroundMaterialCache();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            materialFileCache: cache,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await downloadAll(tester);

      final report = cache.reports.single;
      expect(report.failedCount, 2);
      expect(report.failureReason, FailureReason.network);
      expect(report.fileIds, isEmpty);
      expect(report.label, '2 disciplinas');
      expect(report.courseId, isNull);
      expect(report.batchId, contains('materialBatch'));
    },
  );

  testWidgets('a scoped batch names its discipline and the files it queued', (
    tester,
  ) async {
    final gateway = await catalogGateway()
      ..materialFiles = [
        _materialFile('Aula1.pdf', 5),
        _materialFile('Aula2.pdf', 6),
      ];
    final cache = _BackgroundMaterialCache();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          gateway: gateway,
          logger: _Logger(),
          userId: 'user-1',
          materialCourseId: 'local-poo',
          materialCourseCode: 'DCC203',
          materialCourseName: 'POO',
          materialCourseTerm: '2026-2',
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await downloadAll(tester);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    final report = cache.reports.single;
    expect(report.courseId, 'local-poo');
    expect(report.label, 'POO');
    expect(report.failedCount, 0);
    expect(report.failureReason, isNull);
    expect(report.fileIds, [
      '2026-2/3701/102/Aula1.pdf',
      '2026-2/3701/102/Aula2.pdf',
    ]);
  });

  testWidgets('a batch that cannot start is reported once as failed', (
    tester,
  ) async {
    final gateway = await catalogGateway();
    final start = Completer<void>();
    final cache = _BackgroundMaterialCache()..preparationStart = start;
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          userId: 'user-1',
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final global = find.byKey(const Key('moodle-download-all'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Baixar'));
    await tester.pump();
    start.completeError(PlatformException(code: 'foreground_denied'));
    await tester.pumpAndSettle();

    final report = cache.reports.single;
    expect(report.failedCount, 1);
    expect(report.failureReason, FailureReason.other);
    expect(report.label, 'Disciplina DCC203');
    expect(report.courseId, 'dcc203');
  });

  testWidgets('a batch report the platform rejects is logged, not shown', (
    tester,
  ) async {
    final gateway = await catalogGateway()
      ..materialFilesError = const PythonBackendException(
        PythonBackendError.unavailable,
      );
    final logger = _Logger();
    final cache = _BackgroundMaterialCache()
      ..reportError = PlatformException(code: 'invalid_material_download');
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
          userId: 'user-1',
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await downloadAll(tester);

    expect(cache.reports, isEmpty);
    expect(find.text('Falhou: sem conexão com a UFMG'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('"Tentar todos" reloads a failed catalog, then runs the batch', (
    tester,
  ) async {
    await MaterialPreparationFailureCache().recordAll('user-1', [
      preparationRecord('102', 'Cronograma'),
    ]);
    final gateway = await catalogGateway(twoDisciplines: true)
      ..materialFiles = [_materialFile('Slides.pdf', 5)]
      ..materialCatalogError = const PythonBackendException(
        PythonBackendError.unavailable,
      );
    final cache = _BackgroundMaterialCache()
      ..progress.add(
        const MaterialDownloadProgress(
          id: '2026-2/4953/201/Slides.pdf',
          name: 'Slides.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 5,
          failureCode: 'unavailable',
        ),
      );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: logger,
          userId: 'user-1',
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(gateway.materialCatalogCalls, 1);
    final retryAll = find.byKey(const Key('material-download-retry-all'));

    // Still offline: the catalog is retried, the reason is shown and the
    // discipline gets its single notice. Never a silent no-op.
    await tester.ensureVisible(retryAll);
    await tester.tap(retryAll);
    await tester.pumpAndSettle();
    expect(gateway.materialCatalogCalls, 2);
    expect(
      find.text(
        'Sem conexão com a UFMG. Tente novamente quando estiver online.',
      ),
      findsOneWidget,
    );
    expect(cache.queued, isEmpty);
    final offline = cache.reports.single;
    expect(offline.failedCount, 2);
    expect(offline.failureReason, FailureReason.network);
    expect(offline.label, 'Materiais do Moodle');
    expect(offline.fileIds, isEmpty);
    expect(logger.events, contains('moodle_material_retry_all_finished'));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // Back online: the same tap reloads the catalog and queues the files.
    gateway.materialCatalogError = null;
    await tester.ensureVisible(retryAll);
    await tester.tap(retryAll);
    await tester.pumpAndSettle();
    expect(gateway.materialCatalogCalls, 3);
    expect(cache.queued, hasLength(2));
    expect(cache.reports.last.failedCount, 0);
    expect(cache.reports.last.fileIds, hasLength(2));
    expect(find.text('2 arquivos voltaram para a fila.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  // Offline the catalog read fails in the transport or before it, when no
  // Firebase/App Check credential can be fetched: both are a network wait.
  for (final code in [
    PythonBackendError.unavailable,
    PythonBackendError.credentialsUnavailable,
  ]) {
    testWidgets(
      'Avisos retry offline in a discipline reports a network notice: ${code.name}',
      (tester) async {
        await MaterialPreparationFailureCache().recordAll('user-1', [
          preparationRecord('102', 'Cronograma'),
          preparationRecord('999', 'Removido'),
        ]);
        final gateway = await catalogGateway()
          ..materialCatalogError = PythonBackendException(
            code,
            requestContext: 'stage=transport',
          );
        final cache = _BackgroundMaterialCache();
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              gateway: gateway,
              logger: _Logger(),
              userId: 'user-1',
              materialCourseId: 'local-poo',
              materialCourseCode: 'DCC203',
              materialCourseName: 'POO',
              materialCourseTerm: '2026-2',
              materialFileCache: cache,
              retryFailedOnLoad: true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Sem conexão com a UFMG. Tente novamente quando estiver online.',
          ),
          findsOneWidget,
        );
        final report = cache.reports.single;
        expect(report.label, 'POO');
        expect(report.courseId, 'local-poo');
        expect(report.failedCount, 2);
        expect(report.failureReason, FailureReason.network);
      },
    );
  }

  testWidgets('a second "Tentar todos" during a batch explains the wait', (
    tester,
  ) async {
    await MaterialPreparationFailureCache().recordAll('user-1', [
      preparationRecord('102', 'Cronograma'),
    ]);
    final gateway = await catalogGateway(twoDisciplines: true)
      ..materialFiles = [_materialFile('Slides.pdf', 5)];
    final start = Completer<void>();
    final cache = _BackgroundMaterialCache()
      ..preparationStart = start
      ..progress.add(
        const MaterialDownloadProgress(
          id: '2026-2/4953/201/Slides.pdf',
          name: 'Slides.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 5,
          failureCode: 'timeout',
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          userId: 'user-1',
          materialFileCache: cache,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final retryAll = find.byKey(const Key('material-download-retry-all'));
    await tester.ensureVisible(retryAll);
    await tester.tap(retryAll);
    await tester.pump();
    await tester.tap(retryAll);
    await tester.pump();
    expect(find.text('Os arquivos já estão sendo preparados.'), findsOneWidget);
    start.complete();
    await tester.pumpAndSettle();
    expect(cache.reports, hasLength(1));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('a single retry that fails again keeps its new cause', (
    tester,
  ) async {
    await MaterialPreparationFailureCache().recordAll('user-1', [
      preparationRecord('102', 'Cronograma'),
    ]);
    final gateway = await catalogGateway()
      ..materialFilesError = const PythonBackendException(
        PythonBackendError.moodleAuthorizationRequired,
      );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          userId: 'user-1',
          materialFileCache: _BackgroundMaterialCache(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // One failure: the single retry is enough, no "Tentar todos".
    expect(find.byKey(const Key('material-download-retry-all')), findsNothing);
    final retry = find.byKey(
      const Key('material-download-retry-2026-2/3701/102'),
    );
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(
      find.text('Reconecte a conta UFMG para baixar "Cronograma".'),
      findsOneWidget,
    );
    final stored = await MaterialPreparationFailureCache().read('user-1');
    expect(stored.single.code, 'moodleAuthorizationRequired');
  });

  testWidgets(
    '"Tentar todos" retries every failed file of the list as one batch',
    (tester) async {
      await MaterialPreparationFailureCache().recordAll('user-1', [
        preparationRecord('102', 'Cronograma'),
      ]);
      final gateway = await catalogGateway(twoDisciplines: true)
        ..materialFiles = [_materialFile('Slides.pdf', 5)];
      final cache = _BackgroundMaterialCache()
        ..progress.add(
          const MaterialDownloadProgress(
            id: '2026-2/4953/201/Slides.pdf',
            name: 'Slides.pdf',
            state: MaterialDownloadState.failed,
            downloaded: 0,
            total: 5,
            failureCode: 'timeout',
          ),
        );
      final logger = _Logger();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: logger,
            userId: 'user-1',
            materialFileCache: cache,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final retryAll = find.byKey(const Key('material-download-retry-all'));
      await tester.ensureVisible(retryAll);
      expect(find.text('Tentar todos (2)'), findsOneWidget);
      // Single-file retry and removal stay next to it.
      expect(
        find.byKey(const Key('material-download-retry-2026-2/3701/102')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const Key('material-download-dismiss-2026-2/4953/201/Slides.pdf'),
        ),
        findsOneWidget,
      );
      await tester.tap(retryAll);
      await tester.pumpAndSettle();

      expect(logger.actions, contains('moodle_material_retry_all'));
      expect(cache.queued, hasLength(2));
      final report = cache.reports.single;
      expect(report.failedCount, 0);
      expect(report.fileIds, hasLength(2));
      expect(find.text('2 arquivos voltaram para a fila.'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'a batch that cannot start in background still records each file',
    (tester) async {
      final gateway = await catalogGateway();
      final start = Completer<void>();
      final cache = _BackgroundMaterialCache()..preparationStart = start;
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            materialFileCache: cache,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final global = find.byKey(const Key('moodle-download-all'));
      await tester.ensureVisible(global);
      await tester.tap(global);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Baixar'));
      await tester.pump();
      start.completeError(PlatformException(code: 'foreground_denied'));
      await tester.pumpAndSettle();
      final stored = await MaterialPreparationFailureCache().read('user-1');
      expect(stored.single.code, 'foreground_denied');
    },
  );

  testWidgets(
    'Avisos retry reruns every retryable failure of the scope once, as a batch',
    (tester) async {
      await MaterialPreparationFailureCache().recordAll('user-1', [
        preparationRecord('102', 'Cronograma'),
      ]);
      final gateway = await catalogGateway(twoDisciplines: true)
        ..materialFiles = [_materialFile('Slides.pdf', 5)];
      final cache = _BackgroundMaterialCache()
        ..progress.addAll(const [
          MaterialDownloadProgress(
            id: '2026-2/4953/201/Slides.pdf',
            name: 'Slides.pdf',
            state: MaterialDownloadState.failed,
            downloaded: 0,
            total: 5,
            failureCode: 'io_failure',
          ),
          MaterialDownloadProgress(
            id: '2026-2/4953/201/Antigo.pdf',
            name: 'Antigo.pdf',
            state: MaterialDownloadState.failed,
            downloaded: 0,
            total: 5,
            failureCode: 'upstream_404',
          ),
        ]);
      final logger = _Logger();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: logger,
            userId: 'user-1',
            materialFileCache: cache,
            retryFailedOnLoad: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Cronograma: re-prepared (first file); Slides.pdf: same file again.
      expect(cache.queued.map((download) => download.name), [
        'Slides.pdf',
        'Slides.pdf',
      ]);
      expect(gateway.materialFileRequests, hasLength(2));
      expect(find.text('2 arquivos voltaram para a fila.'), findsOneWidget);
      expect(logger.actions, contains('moodle_material_retry_all'));
      // The file removed from Moodle stays listed, without a retry.
      expect(find.text('Não está mais no Moodle'), findsOneWidget);
      expect(
        find.byKey(
          const Key('material-download-retry-2026-2/4953/201/Antigo.pdf'),
        ),
        findsNothing,
      );
      expect(
        find.byKey(
          const Key('material-download-dismiss-2026-2/4953/201/Antigo.pdf'),
        ),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(await MaterialPreparationFailureCache().read('user-1'), isEmpty);
    },
  );

  for (final (error, message) in [
    (
      const PythonBackendException(PythonBackendError.timeout),
      'Sem conexão com a UFMG. Tente novamente quando estiver online.',
    ),
    (
      const PythonBackendException(
        PythonBackendError.moodleAuthorizationRequired,
      ),
      'Reconecte a conta UFMG para baixar os arquivos.',
    ),
    (StateError('unexpected'), 'Não foi possível repetir os downloads.'),
  ]) {
    testWidgets(
      'Avisos retry that fails again explains why once and keeps the cause: $message',
      (tester) async {
        await MaterialPreparationFailureCache().recordAll('user-1', [
          preparationRecord('102', 'Cronograma'),
        ]);
        final gateway = await catalogGateway()
          ..materialFilesError = error;
        await tester.pumpWidget(
          MaterialApp(
            home: UFMGConnectionPage(
              view: UFMGView.materials,
              gateway: gateway,
              logger: _Logger(),
              userId: 'user-1',
              materialFileCache: _BackgroundMaterialCache(),
              retryFailedOnLoad: true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(message), findsOneWidget);
        final stored = await MaterialPreparationFailureCache().read('user-1');
        expect(
          stored.single.code,
          error is PythonBackendException ? error.code.name : 'StateError',
        );
      },
    );
  }

  testWidgets('Avisos retry reports partial success and a single file', (
    tester,
  ) async {
    await MaterialPreparationFailureCache().recordAll('user-1', [
      preparationRecord('102', 'Cronograma'),
      preparationRecord('999', 'Removido'),
    ]);
    final gateway = await catalogGateway();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          userId: 'user-1',
          materialFileCache: _BackgroundMaterialCache(),
          retryFailedOnLoad: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 de 2 arquivos voltaram para a fila.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
    await MaterialPreparationFailureCache().clear('user-1');
    await MaterialPreparationFailureCache().recordAll('user-1', [
      preparationRecord('102', 'Cronograma'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
          userId: 'user-1',
          materialFileCache: _BackgroundMaterialCache(),
          retryFailedOnLoad: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 arquivo voltou para a fila.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('Avisos retry with nothing retryable stays silent', (
    tester,
  ) async {
    await MaterialPreparationFailureCache().recordAll('user-1', [
      preparationRecord('102', 'Cronograma', code: 'no_files'),
    ]);
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: await catalogGateway(),
          logger: logger,
          userId: 'user-1',
          materialFileCache: _BackgroundMaterialCache(),
          retryFailedOnLoad: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(logger.actions, isNot(contains('moodle_material_retry_all')));
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets(
    'retrying while the catalog is offline reports the network, not a generic failure',
    (tester) async {
      await MaterialPreparationFailureCache().recordAll('user-1', [
        preparationRecord('102', 'Cronograma'),
      ]);
      final gateway = await catalogGateway()
        ..materialCatalogError = const PythonBackendException(
          PythonBackendError.unavailable,
        );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            materialFileCache: _BackgroundMaterialCache(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final retry = find.byKey(
        const Key('material-download-retry-2026-2/3701/102'),
      );
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Sem conexão com a UFMG para baixar "Cronograma". '
          'Tente novamente quando estiver online.',
        ),
        findsOneWidget,
      );
      expect(gateway.materialFileRequests, isEmpty);
      // The failed catalog read is retried with a fresh state.
      gateway.materialCatalogError = null;
      await tester.tap(
        find.text('Não foi possível ler o catálogo. Tentar novamente'),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(gateway.materialFileRequests, hasLength(1));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('does not launch a late Moodle file response after disposal', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..materialFilesCompleter = Completer<List<PythonMoodleMaterialFile>>();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: gateway,
          logger: _Logger(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('moodle-material-open-102')));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    gateway.materialFilesCompleter!.complete([
      _materialFile('Primeiro.pdf', 1),
      _materialFile('Segundo.pdf', 2),
    ]);
    await tester.pumpAndSettle();
    expect(find.byType(UFMGConnectionPage), findsNothing);
  });

  testWidgets(
    'uses the material course identity instead of the canonical one',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      )..foundMoodleCourseId = null;
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: _Logger(),
            materialFileCache: const DisabledMaterialFileCache(),
            openExternalUri: (_) async => true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('moodle-content-dcc203')),
      );
      await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('moodle-material-open-102')));
      await tester.pumpAndSettle();
      expect(gateway.materialFileRequests, [('2026-2', '3701', '102')]);
    },
  );

  testWidgets('explains when Moodle refuses to open a material', (
    tester,
  ) async {
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: logger,
          userId: 'user-1',
          openExternalUri: (_) async => false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('moodle-material-open-101')));
    await tester.pumpAndSettle();

    expect(
      find.text('Não foi possível abrir "Plano de ensino" no Moodle.'),
      findsOneWidget,
    );
    expect(logger.events, contains('moodle_material_open_failed'));
    // A link is not a transfer: nothing is kept as a failed download.
    expect(
      logger.events,
      isNot(contains('moodle_material_preparation_failed')),
    );
  });

  testWidgets('uses the platform launcher for Moodle materials by default', (
    tester,
  ) async {
    const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, (_) async => true);
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(launcherChannel, null),
    );
    final logger = _Logger();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(
          view: UFMGView.materials,
          gateway: _Gateway(
            status: const PythonUFMGSessionStatus(
              connected: true,
              reauthenticationRequired: false,
            ),
          ),
          logger: logger,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('moodle-content-dcc203')));
    await tester.tap(find.byKey(const Key('moodle-content-dcc203')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('moodle-material-open-101')));
    await tester.pumpAndSettle();

    expect(logger.events, contains('moodle_material_open_succeeded'));
  });

  testWidgets('handles content discovery failure and expired session', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();
    gateway.contentDiscoveryError = StateError('failed');
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    expect(
      find.text('Não foi possível sincronizar os dados do Moodle.'),
      findsOneWidget,
    );

    gateway.contentDiscoveryError = const PythonBackendException(
      PythonBackendError.ufmgReauthenticationRequired,
    );
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pumpAndSettle();
    expect(
      find.text('Sua sessão expirou. Reconecte para sincronizar o Moodle.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'retries discovery safely when its first response is interrupted',
    (tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      gateway.materialCatalog = await gateway.discoverMoodleContent();
      gateway.contentDiscoveryCalls = 0;
      gateway.transientContentDiscoveryFailures = 1;
      final logger = _Logger();

      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            view: UFMGView.materials,
            gateway: gateway,
            logger: logger,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
      await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
      await tester.pumpAndSettle();

      expect(gateway.contentDiscoveryCalls, 2);
      expect(gateway.materialCatalogCalls, 2);
      expect(find.textContaining('3 itens encontrados'), findsNothing);
      expect(
        find.text('Não foi possível sincronizar os dados do Moodle.'),
        findsNothing,
      );
      expect(logger.events, contains('moodle_sync_retrying'));
      expect(logger.events, contains('moodle_sync_recovered'));
    },
  );

  testWidgets('ignores a late content discovery failure after disposal', (
    tester,
  ) async {
    final gateway = _Gateway(
      status: const PythonUFMGSessionStatus(
        connected: true,
        reauthenticationRequired: false,
      ),
    )..contentDiscoveryCompleter = Completer<PythonMoodleContentDiscovery>();
    await tester.pumpWidget(
      MaterialApp(
        home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.tap(find.byKey(const Key('ufmg-sync-moodle')));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    gateway.contentDiscoveryCompleter!.completeError(StateError('late'));
    await tester.pumpAndSettle();
    expect(find.byType(UFMGConnectionPage), findsNothing);
  });
  testWidgets(
    'opens the schedule pendency review from the sync exceptions dialog',
    (tester) async {
      final gateway = _PendencyGateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      final logger = _Logger();
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            gateway: gateway,
            logger: logger,
            userId: 'user-1',
            syncSchedule: UFMGSyncSchedule(
              now: () => DateTime.utc(2026, 10, 24),
            ),
            onOpenCalendar: () async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Revisar última sincronização'));
      await tester.tap(find.text('Revisar última sincronização'));
      await tester.pumpAndSettle();

      expect(find.text('Pendências da sincronização'), findsOneWidget);
      expect(
        find.byKey(const Key('ufmg-review-schedule-pendencies')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('ufmg-review-schedule-pendencies')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Pendências da sincronização'), findsNothing);
      expect(find.text('Pendências de horário'), findsOneWidget);
      expect(find.textContaining('DCC203'), findsOneWidget);
      expect(logger.actions, contains('ufmg_review_schedule_pendencies'));

      await tester.tap(find.byKey(const Key('pendency-apply-pend-1')));
      await tester.pumpAndSettle();
      expect(gateway.decisions, [
        ('pend-1', PythonScheduleDecision.aplicarMudanca),
      ]);
      expect(find.text('Mudança aplicada'), findsOneWidget);

      await tester.tap(find.byKey(const Key('pendency-review-close')));
      await tester.pumpAndSettle();
      expect(find.text('Pendências de horário'), findsNothing);
    },
  );

  testWidgets(
    'hides the pendency review when the gateway cannot list pendencies',
    (tester) async {
      final gateway = _UnifiedGateway(
        status: const PythonUFMGSessionStatus(
          connected: true,
          reauthenticationRequired: false,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(
            gateway: gateway,
            logger: _Logger(),
            userId: 'user-1',
            syncSchedule: UFMGSyncSchedule(
              now: () => DateTime.utc(2026, 10, 24),
            ),
            onOpenCalendar: () async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('ufmg-sync-all')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Revisar última sincronização'));
      await tester.tap(find.text('Revisar última sincronização'));
      await tester.pumpAndSettle();

      expect(find.text('Pendências da sincronização'), findsOneWidget);
      expect(
        find.byKey(const Key('ufmg-review-schedule-pendencies')),
        findsNothing,
      );
    },
  );

  group('device password (Android opt-in)', () {
    late UfmgCredentialVault previous;
    setUp(() => previous = ufmgCredentialVault);
    tearDown(() => ufmgCredentialVault = previous);

    Future<_Gateway> pumpDisconnected(WidgetTester tester) async {
      final gateway = _Gateway(
        status: const PythonUFMGSessionStatus(
          connected: false,
          reauthenticationRequired: true,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();
      return gateway;
    }

    Future<void> pumpPage(WidgetTester tester, _Gateway gateway) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        MaterialApp(
          home: UFMGConnectionPage(gateway: gateway, logger: _Logger()),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> connect(WidgetTester tester) async {
      await tester.enterText(find.byKey(const Key('ufmg-username')), 'student');
      await tester.enterText(find.byKey(const Key('ufmg-password')), 'secret');
      await tester.ensureVisible(find.byKey(const Key('ufmg-connect')));
      await tester.tap(find.byKey(const Key('ufmg-connect')));
      await tester.pumpAndSettle();
    }

    bool? rememberValue(WidgetTester tester) => tester
        .widget<CheckboxListTile>(
          find.byKey(const Key('ufmg-remember-password')),
        )
        .value;

    testWidgets('saves the password only after explicit consent', (
      tester,
    ) async {
      final vault = _DeviceVault();
      ufmgCredentialVault = vault;
      await pumpDisconnected(tester);

      expect(find.text('Lembrar minha senha neste celular'), findsOneWidget);
      expect(find.text(rememberPasswordConsent), findsOneWidget);
      expect(rememberValue(tester), isFalse);
      await tester.ensureVisible(
        find.byKey(const Key('ufmg-remember-password')),
      );
      await tester.tap(find.byKey(const Key('ufmg-remember-password')));
      await tester.pump();
      await connect(tester);

      expect(vault.saved?.username, 'student');
      expect(vault.saved?.password, 'secret');
      expect(find.text('secret'), findsNothing);
    });

    testWidgets('without consent nothing is stored, and opting out forgets', (
      tester,
    ) async {
      final empty = _DeviceVault();
      ufmgCredentialVault = empty;
      await pumpDisconnected(tester);
      await connect(tester);
      expect(empty.saved, isNull);
      expect(empty.forgets, 0);

      final saved = _DeviceVault(
        saved: const UfmgSavedCredential(username: 'student', password: 'old'),
      );
      ufmgCredentialVault = saved;
      await tester.pumpWidget(const SizedBox());
      await pumpDisconnected(tester);
      expect(rememberValue(tester), isTrue);
      await tester.ensureVisible(
        find.byKey(const Key('ufmg-remember-password')),
      );
      await tester.tap(find.byKey(const Key('ufmg-remember-password')));
      await tester.pump();
      await connect(tester);
      expect(saved.saved, isNull);
      expect(saved.forgets, 1);
    });

    testWidgets('forget button and disconnect delete the saved password', (
      tester,
    ) async {
      final vault = _DeviceVault(
        saved: const UfmgSavedCredential(
          username: 'student',
          password: 'secret',
        ),
      );
      ufmgCredentialVault = vault;
      final gateway = await pumpDisconnected(tester);
      await connect(tester);
      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-forget-password')));
      await tester.tap(find.byKey(const Key('ufmg-forget-password')));
      await tester.pumpAndSettle();
      expect(vault.saved, isNull);
      expect(find.text('Senha apagada deste celular.'), findsOneWidget);
      expect(find.byKey(const Key('ufmg-forget-password')), findsNothing);

      vault.saved = const UfmgSavedCredential(
        username: 'student',
        password: 'x',
      );
      await pumpPage(tester, gateway);
      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-disconnect')));
      await tester.tap(find.byKey(const Key('ufmg-disconnect')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Desconectar'));
      await tester.pumpAndSettle();
      expect(gateway.disconnectCalls, 1);
      expect(vault.saved, isNull);
    });

    testWidgets('keystore failures only disable the optional feature', (
      tester,
    ) async {
      ufmgCredentialVault = _DeviceVault(readFails: true);
      await pumpDisconnected(tester);
      expect(rememberValue(tester), isFalse);

      final failing = _DeviceVault(writeFails: true);
      ufmgCredentialVault = failing;
      await tester.pumpWidget(const SizedBox());
      final gateway = await pumpDisconnected(tester);
      await tester.ensureVisible(
        find.byKey(const Key('ufmg-remember-password')),
      );
      await tester.tap(find.byKey(const Key('ufmg-remember-password')));
      await tester.pump();
      await connect(tester);
      expect(failing.saved, isNull);
      expect(find.text('UFMG conectada'), findsOneWidget);

      failing.saved = const UfmgSavedCredential(username: 'a', password: 'b');
      await pumpPage(tester, gateway);
      await tester.tap(find.byKey(const Key('ufmg-manage-connection')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('ufmg-forget-password')));
      await tester.tap(find.byKey(const Key('ufmg-forget-password')));
      await tester.pumpAndSettle();
      expect(failing.saved, isNotNull);
    });
  });
}

PythonMoodleMaterialFile _materialFile(String name, int size) =>
    PythonMoodleMaterialFile(
      name: name,
      url: Uri.parse(
        'https://virtual.ufmg.br/20262/tokenpluginfile.php/'
        'aaaaaaaaaaaaaaaa/700/mod_resource/content/1/${name.toLowerCase()}'
        '?forcedownload=1',
      ),
      size: size,
      mimeType: 'application/pdf',
    );

PythonMoodleCourseContent _catalogCourse(
  String courseId,
  String courseCode,
  String title,
  String sourceId,
) => PythonMoodleCourseContent(
  courseId: courseId,
  courseCode: courseCode,
  term: '2026-2',
  moodleCourseId: '3701',
  status: PythonMoodleContentStatus.found,
  candidates: [
    PythonMoodleContentCandidate(
      sourceId: sourceId,
      moodleCourseId: '3701',
      kind: 'page',
      title: title,
      url: Uri.parse(
        'https://virtual.ufmg.br/20262/mod/page/view.php?id=$sourceId',
      ),
      relevance: 'teaching_plan',
      origin: PythonMoodleContentOrigin.canonical,
    ),
  ],
);

final class _DeviceVault implements UfmgCredentialVault {
  _DeviceVault({this.saved, this.readFails = false, this.writeFails = false});

  UfmgSavedCredential? saved;
  final bool readFails;
  final bool writeFails;
  int forgets = 0;

  @override
  bool get isSupported => true;

  @override
  Future<UfmgSavedCredential?> read() async {
    if (readFails) throw StateError('keystore');
    return saved;
  }

  @override
  Future<void> save({
    required String username,
    required String password,
  }) async {
    if (writeFails) throw StateError('keystore');
    saved = UfmgSavedCredential(username: username, password: password);
  }

  @override
  Future<void> forget() async {
    if (writeFails) throw StateError('keystore');
    forgets++;
    saved = null;
  }
}

final class _PendencyGateway extends _UnifiedGateway
    implements BackendSchedulePendencyGateway {
  _PendencyGateway({required super.status});

  final decisions = <(String, PythonScheduleDecision)>[];
  bool _resolved = false;

  PythonSchedulePendency get _pendency => PythonSchedulePendency(
    id: 'pend-1',
    courseId: 'course-1',
    courseCode: 'DCC203',
    courseName: 'POO',
    currentSchedule: 'seg 07:30 (2 aulas)',
    newSchedule: 'qua 10:00 (2 aulas)',
    reason: 'manual_schedule_diverged',
    status: _resolved ? 'resolved' : 'pending',
    decision: _resolved ? 'aplicar_mudanca' : null,
  );

  @override
  Future<List<PythonSchedulePendency>> listSchedulePendencies() async {
    return [_pendency];
  }

  @override
  Future<PythonSchedulePendency> decideSchedulePendency(
    String pendencyId, {
    required PythonScheduleDecision decision,
  }) async {
    decisions.add((pendencyId, decision));
    _resolved = true;
    return _pendency;
  }
}

class _Gateway
    implements
        BackendUFMGSessionGateway,
        BackendDiarioPlanGateway,
        BackendTeachingPlanBatchGateway {
  _Gateway({required this.status});

  PythonUFMGSessionStatus status;
  PythonMoodleDateImportResult? importResult;
  Object? connectError;
  Object? statusError;
  Object? materialCatalogError;
  Completer<PythonUFMGSessionStatus>? statusCompleter;
  Object? disconnectError;
  Object? importError;
  Object? scheduleImportError;
  Object? dateImportError;
  Object? dateListError;
  Completer<PythonMoodleDateImportResult>? dateImportCompleter;
  Object? syncError;
  Object? contentDiscoveryError;
  int transientContentDiscoveryFailures = 0;
  Object? capabilityError;
  Object? materialFilesError;
  int materialFileFailuresRemaining = 0;
  List<PythonMoodleMaterialFile>? materialFiles;
  Completer<List<PythonMoodleMaterialFile>>? materialFilesCompleter;
  final materialFileCompleters =
      <String, Completer<List<PythonMoodleMaterialFile>>>{};
  String? foundMoodleCourseId = '3701';
  Completer<PythonMoodleContentDiscovery>? contentDiscoveryCompleter;
  final credentials = <(String, String)>[];
  int disconnectCalls = 0;
  int importCalls = 0;
  int scheduleImportCalls = 0;
  int dateImportCalls = 0;
  List<PythonMoodleDate> dates = const [];
  int syncCalls = 0;
  int contentDiscoveryCalls = 0;
  int materialCatalogCalls = 0;
  final materialFileRequests = <(String, String, String)>[];
  final diarioProbeRequests = <(String, String)>[];
  final diarioImportRequests = <(String, String, String)>[];
  final teachingPlanBatchRequests = <List<PythonTeachingPlanBatchItem>>[];
  Object? teachingPlanBatchError;
  int teachingPlanBatchFailed = 0;
  final reconciliationRequests = <(String, bool)>[];
  Object? diarioProbeError;
  bool diarioNotPublished = false;
  int undatedAssessmentTotal = 0;
  int reconciliationMissing = 0;
  int reconciliationConflicting = 0;
  int reconciliationAssessmentsLinked = 0;
  int reconciliationOutsideSchedule = 0;
  List<PythonTeachingPlanChange> reconciliationExcluded = const [];
  String reconciliationWorkloadStatus = 'below_expected';
  PythonMoodleContentDiscovery materialCatalog =
      const PythonMoodleContentDiscovery(
        courses: [],
        candidateTotal: 0,
        metaturmaCandidateTotal: 0,
      );

  @override
  Future<PythonMoodleContentDiscovery> listMoodleMaterialCatalog() async {
    materialCatalogCalls++;
    if (materialCatalogError case final error?) throw error;
    return materialCatalog;
  }

  @override
  Future<PythonMoodleMobileCapabilities> probeMoodleMobileCapabilities() async {
    if (capabilityError case final error?) throw error;
    return const PythonMoodleMobileCapabilities(
      term: '2026-2',
      directDownloadSupported: true,
      downloadFiles: true,
      privateFileAccess: true,
      webserviceTokenIssued: true,
    );
  }

  @override
  Future<PythonMoodleSyncResult> syncMoodle() async {
    final importedDates = await importMoodleDates();
    final discovery = await discoverMoodleContent();
    PythonMoodleMobileCapabilities? capabilities;
    try {
      capabilities = await probeMoodleMobileCapabilities();
    } on PythonBackendException catch (error) {
      if (error.code == PythonBackendError.ufmgReauthenticationRequired) {
        rethrow;
      }
    } catch (_) {}
    return PythonMoodleSyncResult(
      dates: importedDates,
      candidateTotal: discovery.candidateTotal,
      capabilities: capabilities,
    );
  }

  @override
  Future<PythonDiarioPlanProbe> probeMoodleDiarioPlan({
    required String term,
    required String sourceId,
  }) async {
    diarioProbeRequests.add((term, sourceId));
    if (diarioProbeError case final error?) throw error;
    return PythonDiarioPlanProbe(
      term: term,
      sourceId: sourceId,
      delivery: 'redirect',
      contentLength: 1536,
    );
  }

  @override
  Future<PythonTeachingPlanImport> importMoodleTeachingPlan({
    required String courseId,
    required String term,
    required String sourceId,
  }) async {
    diarioImportRequests.add((courseId, term, sourceId));
    if (diarioProbeError case final error?) throw error;
    return PythonTeachingPlanImport(
      notPublished: diarioNotPublished,
      assessmentTotal: 2,
      undatedAssessmentTotal: undatedAssessmentTotal,
      criteriaTotal: 2,
      scheduleTotal: 30,
      createdDates: 2,
      updatedDates: 0,
      removedDates: 0,
    );
  }

  @override
  Future<PythonTeachingPlanBatchResult> importMoodleTeachingPlansBatch({
    required List<PythonTeachingPlanBatchItem> plans,
  }) async {
    teachingPlanBatchRequests.add(plans);
    if (teachingPlanBatchError case final error?) throw error;
    return PythonTeachingPlanBatchResult(
      imported: [
        for (final _ in plans)
          PythonTeachingPlanImport(
            notPublished: false,
            assessmentTotal: 2,
            undatedAssessmentTotal: 0,
            criteriaTotal: 1,
            scheduleTotal: 30,
            createdDates: 2,
            updatedDates: 0,
            removedDates: 0,
          ),
      ],
      failed: teachingPlanBatchFailed,
    );
  }

  @override
  Future<PythonTeachingPlanReconciliation> reconcileMoodleTeachingPlan({
    required String courseId,
    required bool apply,
  }) async {
    reconciliationRequests.add((courseId, apply));
    return PythonTeachingPlanReconciliation(
      mode: apply ? 'applied' : 'preview',
      matched: 30 - reconciliationMissing - reconciliationConflicting,
      missing: apply ? 0 : reconciliationMissing,
      conflicting: reconciliationConflicting,
      assessmentsLinked: reconciliationAssessmentsLinked,
      assessmentConflicts: 0,
      outsideSchedule: reconciliationOutsideSchedule,
      applied: apply ? reconciliationMissing : 0,
      changes: List.generate(
        reconciliationMissing,
        (index) => PythonTeachingPlanChange(
          action: 'create_session',
          date: DateTime.utc(2026, 8, 10 + index),
          startsAt: '19:00',
          endsAt: '20:40',
          subject: 'Aula ${index + 1}',
        ),
      ),
      excluded: reconciliationExcluded,
      workloadValidation: PythonWorkloadValidation(
        status: reconciliationWorkloadStatus,
        expectedLessonUnits: 60,
        actualLessonUnits: 58,
        differenceLessonUnits: -2,
        expectedTypicalMeetings: 30,
        activeEncounters: 29,
        excludedEncounters: 0,
        scheduledLessonUnits: 58,
        noCallLessonUnits: 0,
        makeupLessonUnits: 0,
      ),
    );
  }

  @override
  Future<List<PythonMoodleMaterialFile>> listMoodleMaterialFiles({
    required String term,
    required String courseId,
    required String sourceId,
  }) async {
    materialFileRequests.add((term, courseId, sourceId));
    if (materialFileCompleters[sourceId] case final completer?) {
      return completer.future;
    }
    if (materialFilesCompleter case final completer?) return completer.future;
    if (materialFileFailuresRemaining > 0) {
      materialFileFailuresRemaining--;
      throw const PythonBackendException(PythonBackendError.unavailable);
    }
    if (materialFilesError case final error?) throw error;
    return materialFiles ??
        [
          PythonMoodleMaterialFile(
            name: 'Cronograma.pdf',
            url: Uri.parse(
              'https://virtual.ufmg.br/20262/tokenpluginfile.php/'
              'aaaaaaaaaaaaaaaa/700/mod_resource/content/1/cronograma.pdf'
              '?forcedownload=1',
            ),
            size: 123,
            mimeType: 'application/pdf',
          ),
        ];
  }

  @override
  Future<PythonMoodleContentDiscovery> discoverMoodleContent() async {
    contentDiscoveryCalls++;
    if (contentDiscoveryCompleter case final completer?) {
      return completer.future;
    }
    if (transientContentDiscoveryFailures > 0) {
      transientContentDiscoveryFailures--;
      throw const PythonBackendException(PythonBackendError.unavailable);
    }
    if (contentDiscoveryError case final error?) throw error;
    final discovery = PythonMoodleContentDiscovery(
      candidateTotal: 3,
      metaturmaCandidateTotal: 1,
      courses: [
        PythonMoodleCourseContent(
          courseId: 'dcc203',
          courseCode: 'DCC203',
          term: '2026-2',
          moodleCourseId: foundMoodleCourseId,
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
            PythonMoodleContentCandidate(
              sourceId: '102',
              moodleCourseId: '3701',
              kind: 'file',
              title: 'Cronograma',
              url: Uri.parse(
                'https://virtual.ufmg.br/20262/mod/resource/view.php?id=102',
              ),
              relevance: 'schedule',
              origin: PythonMoodleContentOrigin.canonical,
            ),
            PythonMoodleContentCandidate(
              sourceId: '103',
              moodleCourseId: '4999',
              kind: 'text',
              title: 'Avisos',
              url: null,
              relevance: 'other',
              origin: PythonMoodleContentOrigin.metaturma,
            ),
          ],
        ),
        PythonMoodleCourseContent(
          courseId: 'mat001',
          courseCode: 'MAT001',
          term: '2026-2',
          moodleCourseId: '4953',
          status: PythonMoodleContentStatus.empty,
          candidates: [],
        ),
        PythonMoodleCourseContent(
          courseId: 'ele028',
          courseCode: 'ELE028',
          term: '2026-2',
          moodleCourseId: null,
          status: PythonMoodleContentStatus.unmatched,
          candidates: [],
        ),
        PythonMoodleCourseContent(
          courseId: 'amb001',
          courseCode: 'AMB001',
          term: '2026-2',
          moodleCourseId: null,
          status: PythonMoodleContentStatus.ambiguous,
          candidates: [],
        ),
      ],
    );
    materialCatalog = discovery;
    return discovery;
  }

  @override
  Future<PythonUFMGCourseImportResult> importUFMGCourses() async {
    importCalls++;
    if (importError case final error?) throw error;
    return const PythonUFMGCourseImportResult(
      created: 2,
      existing: 3,
      total: 5,
    );
  }

  @override
  Future<PythonUFMGScheduleImportResult> importUFMGSchedules() async {
    scheduleImportCalls++;
    if (scheduleImportError case final error?) throw error;
    return const PythonUFMGScheduleImportResult(
      total: 5,
      updated: 2,
      unchanged: 1,
      conflicts: 1,
      missingCourses: 1,
      meetingsImported: 3,
      pendenciesCreated: 0,
    );
  }

  @override
  Future<PythonMoodleDateImportResult> importMoodleDates() async {
    dateImportCalls++;
    if (dateImportCompleter case final completer?) return completer.future;
    if (dateImportError case final error?) throw error;
    dates = [
      PythonMoodleDate(
        id: 'moodle-910',
        courseId: 'dcc203',
        courseCode: 'DCC203',
        title: 'Trabalho prático',
        dueAt: DateTime.utc(2026, 10, 22, 23),
        kind: 'assignment',
      ),
    ];
    return importResult ??
        const PythonMoodleDateImportResult(
          total: 4,
          matched: 3,
          unmatched: 1,
          created: 2,
          updated: 1,
          unchanged: 0,
        );
  }

  @override
  Future<List<PythonMoodleDate>> listMoodleDates() async {
    if (dateListError case final error?) throw error;
    return dates;
  }

  @override
  Future<PythonUFMGSigaSyncResult> syncSiga() async {
    syncCalls++;
    if (syncError case final error?) throw error;
    return PythonUFMGSigaSyncResult(
      courses: const PythonUFMGCourseImportResult(
        created: 2,
        existing: 3,
        total: 5,
      ),
      schedules: const PythonUFMGScheduleImportResult(
        total: 5,
        updated: 2,
        unchanged: 2,
        conflicts: 1,
        missingCourses: 0,
        meetingsImported: 3,
        pendenciesCreated: 0,
      ),
      checkedAt: DateTime.utc(2026, 10, 13, 12),
      nextAutomaticSyncAt: DateTime.utc(2026, 12, 6),
    );
  }

  @override
  Future<PythonUFMGSessionStatus> getUFMGSessionStatus() async {
    if (statusCompleter case final completer?) return completer.future;
    if (statusError case final error?) throw error;
    return status;
  }

  @override
  Future<PythonUFMGSessionStatus> connectUFMG({
    required String username,
    required String password,
  }) async {
    credentials.add((username, password));
    if (connectError case final error?) throw error;
    return status = PythonUFMGSessionStatus(
      connected: true,
      reauthenticationRequired: false,
      createdAt: DateTime.utc(2026, 10, 12, 12),
      expiresAt: DateTime.utc(2026, 10, 12, 21),
    );
  }

  @override
  Future<PythonUFMGSessionStatus> disconnectUFMG() async {
    disconnectCalls++;
    if (disconnectError case final error?) throw error;
    return status = const PythonUFMGSessionStatus(
      connected: false,
      reauthenticationRequired: false,
    );
  }
}

final class _UnifiedGateway extends _Gateway
    implements
        BackendUnifiedAcademicSyncGateway,
        BackendOfficialCalendarGateway {
  _UnifiedGateway({required super.status});

  int unifiedSyncCalls = 0;
  Object? unifiedSyncError;
  bool issueWithoutCourse = false;
  bool showNonRepresentablePlanRow = false;
  List<PythonOfficialCalendarChange> officialCalendarChanges = const [];
  int officialCalendarApplyCalls = 0;
  Object? officialCalendarError;

  @override
  Future<PythonOfficialCalendarPreview> previewOfficialCalendar() async {
    if (officialCalendarError case final error?) throw error;
    return PythonOfficialCalendarPreview(candidates: officialCalendarChanges);
  }

  @override
  Future<PythonOfficialCalendarApplyResult> applyOfficialCalendar(
    List<PythonOfficialCalendarChange> changes,
  ) async {
    officialCalendarApplyCalls++;
    return PythonOfficialCalendarApplyResult(
      applied: changes.length,
      skipped: 0,
    );
  }

  @override
  Future<PythonUnifiedAcademicSyncResult> syncAllAcademicData() async {
    unifiedSyncCalls++;
    if (unifiedSyncError case final error?) throw error;
    return PythonUnifiedAcademicSyncResult(
      siga: await syncSiga(),
      moodle: await syncMoodle(),
      teachingPlans: PythonTeachingPlanSyncSummary(
        available: 4 + (showNonRepresentablePlanRow ? 1 : 0),
        imported: 1,
        applied: 0,
        unchanged: 0,
        reviewRequired: 4 + (showNonRepresentablePlanRow ? 1 : 0),
      ),
      exceptions: [
        if (issueWithoutCourse)
          const PythonAcademicSyncException(
            courseId: "",
            courseCode: "",
            reason: "update_failed",
            candidateCount: 0,
            changes: [],
            conflicting: 0,
            assessmentConflicts: 0,
          ),
        const PythonAcademicSyncException(
          courseId: 'uni001',
          courseCode: 'UNI001',
          reason: 'teaching_plan_not_published',
          candidateCount: 1,
          changes: [],
          conflicting: 0,
          assessmentConflicts: 0,
        ),
        PythonAcademicSyncException(
          courseId: 'ele028',
          courseCode: 'ELE028',
          reason: 'reconciliation_conflict',
          candidateCount: 1,
          changes: [
            PythonTeachingPlanChange(
              action: 'create_session',
              date: DateTime.utc(2026, 10, 24),
              startsAt: '19:00',
              endsAt: '20:40',
              subject: 'Circuitos',
            ),
          ],
          conflicting: 1,
          assessmentConflicts: 0,
        ),
        const PythonAcademicSyncException(
          courseId: 'mat001',
          courseCode: 'MAT001',
          reason: 'ambiguous_teaching_plan',
          candidateCount: 2,
          changes: [],
          conflicting: 0,
          assessmentConflicts: 0,
        ),
        const PythonAcademicSyncException(
          courseId: 'esa019',
          courseCode: 'ESA019',
          reason: 'teaching_plan_unavailable',
          candidateCount: 1,
          changes: [],
          conflicting: 0,
          assessmentConflicts: 0,
        ),
        if (showNonRepresentablePlanRow)
          PythonAcademicSyncException(
            courseId: 'ele065',
            courseCode: 'ELE065',
            reason: 'teaching_plan_occurrences_not_representable',
            candidateCount: 1,
            changes: const [],
            conflicting: 0,
            assessmentConflicts: 0,
            applyError: 'ValueError',
            excluded: [
              PythonTeachingPlanChange(
                action: 'excluded',
                date: DateTime.utc(2026, 11, 22),
                startsAt: '19:00',
                endsAt: '20:40',
                subject: 'Reposição especial',
                reason: 'unsupported_lesson_count',
                lessonCount: 3,
              ),
              PythonTeachingPlanChange(
                action: 'excluded',
                date: DateTime.utc(2026, 11, 23),
                startsAt: '19:00',
                endsAt: '20:40',
                subject: 'Atividade nova',
                reason: 'new_server_reason',
              ),
            ],
          ),
      ],
    );
  }
}

final class _Logger implements AppLogger {
  bool failErrorWrite = false;
  final events = <String>[];
  final parameters = <Map<String, Object>?>[];
  final errorContexts = <String>[];
  final errors = <Object>[];

  Iterable<Object?> get actions =>
      parameters.map((parameters) => parameters?['action']);

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {
    events.add(name);
    this.parameters.add(parameters);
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
    errors.add(error);
    if (failErrorWrite) throw StateError("logger unavailable");
  }
}

class _MaterialCache implements MaterialFileCache {
  final files = <CachedMaterialFile>[];
  final saved = <MaterialDownload>[];
  final opened = <String>[];
  final removed = <String>[];
  int clearCalls = 0;
  bool disposed = false;
  Object? listError;
  Object? openError;
  Object? removeError;
  Object? clearError;
  Object? saveError;
  int saveAttempts = 0;

  @override
  bool get isAvailable => true;

  @override
  Future<List<CachedMaterialFile>> list() async {
    if (listError case final error?) throw error;
    return List.of(files);
  }

  @override
  Future<CachedMaterialFile> save(MaterialDownload download) async {
    saveAttempts++;
    if (saveError case final error?) throw error;
    saved.add(download);
    final file = CachedMaterialFile(
      id: download.id,
      name: download.name,
      size: download.expectedSize,
      mimeType: download.mimeType,
    );
    files
      ..removeWhere((existing) => existing.id == file.id)
      ..add(file);
    return file;
  }

  @override
  Future<void> open(String id) async {
    if (openError case final error?) throw error;
    opened.add(id);
  }

  @override
  Future<void> remove(String id) async {
    if (removeError case final error?) throw error;
    removed.add(id);
    files.removeWhere((file) => file.id == id);
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    if (clearError case final error?) throw error;
    files.clear();
  }

  @override
  void dispose() => disposed = true;
}

final class _BackgroundMaterialCache extends _MaterialCache
    implements
        BackgroundMaterialDownloadQueue,
        BackgroundMaterialPreparation,
        BackgroundMaterialBatchReporter {
  final queued = <MaterialDownload>[];
  final reports = <MaterialBatchReport>[];
  Object? reportError;

  @override
  Future<void> reportBatch(MaterialBatchReport report) async {
    if (reportError case final error?) throw error;
    reports.add(report);
  }

  final progress = <MaterialDownloadProgress>[];
  Object? enqueueError;
  Object? dismissError;
  int enqueueAttempts = 0;
  bool preparationActive = false;
  int preparationReleases = 0;
  Completer<void>? preparationStart;

  @override
  Future<T> prepareInBackground<T>(
    Future<T> Function() action, {
    required int materialCount,
  }) async {
    await preparationStart?.future;
    preparationActive = true;
    try {
      return await action();
    } finally {
      preparationActive = false;
      preparationReleases++;
    }
  }

  @override
  Future<List<MaterialDownloadProgress>> listDownloads() async => progress;

  @override
  Future<void> dismissDownload(String id) async {
    if (dismissError case final error?) throw error;
    progress.removeWhere((download) => download.id == id);
  }

  @override
  Future<void> enqueue(MaterialDownload download) async {
    enqueueAttempts++;
    if (enqueueError case final error?) throw error;
    queued.add(download);
  }
}

class _FailingScopePreferences extends SharedPreferencesAsync {
  @override
  Future<void> setString(String key, String value) async =>
      throw StateError('scope disk write');
}

class _ScopeLogStore implements OperationalLogStore {
  final documents = <Map<String, Object?>>[];
  @override
  Future<void> add(String userId, Map<String, Object?> document) async {
    documents.add(document);
  }
}

final class _FailingSummarySchedule implements UFMGSyncScheduleGateway {
  bool fail = true;
  @override
  Future<bool> isDue(String userId) async => false;
  @override
  Future<void> record(String userId, DateTime nextAutomaticSyncAt) async {
    if (fail) throw StateError('local preferences unavailable');
  }
}
