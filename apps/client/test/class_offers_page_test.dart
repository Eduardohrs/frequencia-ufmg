import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/class_offers.dart';
import 'package:frequencia_ufmg/data/class_offers_source.dart';
import 'package:frequencia_ufmg/data/class_offers_watch.dart';
import 'package:frequencia_ufmg/data/study_plan.dart';
import 'package:frequencia_ufmg/features/offers/class_offers_page.dart';

import 'helpers/class_offers_fixture.dart';
import 'helpers/study_plan_fixture.dart';

const _reauth = PythonBackendException(
  PythonBackendError.ufmgReauthenticationRequired,
);

Future<void> _pump(
  WidgetTester tester,
  FakeOfferDocuments documents, {
  FakeOffersGateway? gateway,
  StudyPlanSource? studyPlan,
  Future<void> Function()? onConnectUfmg,
}) async {
  tester.view.physicalSize = const Size(900, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: ClassOffersPage(
        source: ClassOffersSource(
          documents: documents,
          gateway: gateway ?? FakeOffersGateway(),
          logger: SilentLogger(),
          studyPlan: studyPlan,
        ),
        onConnectUfmg: onConnectUfmg,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Finder _key(String value) => find.byKey(Key(value));

OfferPreferences _saved(FakeOfferDocuments documents) =>
    OfferPreferences.fromJson(documents.written.last);

StudyPlanSource _plan() => StudyPlanSource(
  _Reader(
    studyPlanDocument(
      plans: [
        studyPlanJson(
          semesters: [
            {
              'term': '2027-1',
              'workload': {'min': 60, 'max': null},
              'globalGrade': null,
              'activities': [
                studyPlanActivityJson(code: 'DIG-DCC002'),
                studyPlanActivityJson(code: 'DIG-ZZZ999'),
              ],
            },
          ],
        ),
      ],
    ),
  ),
);

void main() {
  testWidgets('shows offers, news, clashes and the plan, and saves choices', (
    tester,
  ) async {
    final documents = FakeOfferDocuments(
      snapshot: snapshotJson(
        reports: [
          reportJson(
            offers: [
              offerJson(teachers: ['FULANA DE TAL']),
              offerJson(code: 'EEE100', turma: 'TB', seats: null),
            ],
          ),
          reportJson(key: 'course:02001', offers: const [], error: 'timeout'),
          reportJson(key: 'department:1008', read: false, error: 'timeout'),
        ],
        changes: [changeJson()],
      ),
      preferences: preferencesJson(
        follows: [
          _follow('course', '10008', 'mine'),
          _follow('course', '02001', 'interest'),
          _follow('department', '1008', 'interest'),
          _follow('course', '09000', 'interest'),
        ],
        choices: ['EEE100|TB', 'GONE100|TZ'],
      ),
    );
    await _pump(tester, documents, studyPlan: _plan());

    expect(find.text('Semestre 2027/1'), findsOneWidget);
    expect(find.text('Novidades (1)'), findsOneWidget);
    expect(find.textContaining('(meu curso)'), findsOneWidget);
    expect(find.textContaining('2 turmas · lida em'), findsOneWidget);
    expect(find.textContaining('Nada publicado ainda para 2027/1'), findsOne);
    expect(find.textContaining('a última tentativa falhou'), findsOneWidget);
    expect(find.text('Não foi possível ler esta oferta ainda.'), findsOne);
    expect(find.text('Aguardando a primeira leitura.'), findsOneWidget);
    expect(find.textContaining('Choque com EEE100 TB'), findsWidgets);
    expect(find.textContaining('no seu plano'), findsWidgets);
    expect(_key('offers-plan-missing'), findsOneWidget);
    expect(_key('offer-gone-GONE100|TZ'), findsOneWidget);

    await _tap(tester, _key('offers-mark-seen'));
    expect(_key('offer-change-c1'), findsNothing);

    await _tap(tester, _key('offer-course:10008-DCC002|TA'));
    expect(_saved(documents).choices, contains('DCC002|TA'));
    await _tap(tester, _key('offer-chosen-DCC002|TA'));
    expect(_saved(documents).choices, isNot(contains('DCC002|TA')));
    await _tap(tester, find.byTooltip('Remover das escolhidas'));
    expect(_saved(documents).choices, {'EEE100|TB'});

    await _tap(tester, _key('offers-only-planned'));
    expect(_key('offer-course:10008-EEE100|TB'), findsNothing);
    expect(_key('offer-course:10008-DCC002|TA'), findsOneWidget);
    await tester.enterText(_key('offers-search'), 'nada disso');
    await tester.pumpAndSettle();
    expect(find.text('Nenhuma turma corresponde ao filtro.'), findsOneWidget);

    documents.writeFailure = StateError('offline');
    await _tap(tester, _key('offer-chosen-EEE100|TB'));
    expect(find.text('Não foi possível salvar. Tente novamente.'), findsOne);
    expect(_key('offer-chosen-EEE100|TB'), findsOneWidget);
  });

  testWidgets('shows progress while the offers are being read', (tester) async {
    final answer = Completer<int>();
    await tester.pumpWidget(
      MaterialApp(
        home: ClassOffersPage(
          source: ClassOffersSource(
            documents: FakeOfferDocuments(),
            gateway: FakeOffersGateway([answer.future]),
            logger: SilentLogger(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(_key('offers-progress'), findsOneWidget);
    answer.complete(0);
    await tester.pumpAndSettle();
    expect(_key('offers-progress'), findsNothing);
  });

  testWidgets('offers to retry when the documents cannot be read', (
    tester,
  ) async {
    final documents = FakeOfferDocuments()..readFailure = StateError('x');
    await _pump(tester, documents);

    documents.readFailure = null;
    await _tap(tester, _key('offers-retry'));

    expect(_key('offers-empty'), findsOneWidget);
  });

  testWidgets('asks to connect UFMG and reports other failures', (
    tester,
  ) async {
    var connections = 0;
    final gateway = FakeOffersGateway([
      _reauth,
      0,
      const PythonBackendException(PythonBackendError.unavailable),
    ]);
    await _pump(
      tester,
      FakeOfferDocuments(),
      gateway: gateway,
      onConnectUfmg: () async => connections += 1,
    );

    expect(_key('offers-login'), findsOneWidget);
    await _tap(tester, find.text('Conectar'));
    expect(connections, 1);
    expect(_key('offers-login'), findsNothing);
    await _tap(tester, _key('offers-refresh'));
    expect(_key('offers-failed'), findsOneWidget);
    expect(gateway.forced, [false, false, true]);
  });

  testWidgets('personalizes follows, alerts and times to avoid', (
    tester,
  ) async {
    final documents = FakeOfferDocuments(
      snapshot: snapshotJson(),
      preferences: preferencesJson(follows: const []),
    );
    final gateway = FakeOffersGateway();
    await _pump(tester, documents, gateway: gateway);

    await _tap(tester, find.text('Escolher cursos'));
    await _tap(tester, _key('follow-add'));
    await _tap(tester, find.text('Cancelar'));
    await _tap(tester, _key('follow-add'));
    await tester.enterText(_key('catalog-search'), 'engenharia');
    await tester.pumpAndSettle();
    await _tap(tester, _key('catalog-course:10008'));
    await _tap(tester, _key('follow-add'));
    expect(_key('catalog-course:10008'), findsNothing);
    await _tap(tester, _key('catalog-department:1008'));
    expect(_saved(documents).follows.map((f) => f.role), [
      OfferFollowRole.mine,
      OfferFollowRole.interest,
    ]);

    await _tap(tester, find.byTooltip('Marcar como meu curso'));
    await _tap(tester, find.byTooltip('Marcar como de interesse').first);
    expect(_saved(documents).follows.map((f) => f.role), [
      OfferFollowRole.interest,
      OfferFollowRole.mine,
    ]);
    await _tap(tester, find.byTooltip('Deixar de seguir').last);
    expect(_saved(documents).follows.single.code, '10008');

    await _tap(tester, _key('alert-seats'));
    await _tap(tester, _key('alert-added'));
    expect(_saved(documents).alerts, {
      OfferChangeKind.schedule,
      OfferChangeKind.seats,
    });

    await _tap(tester, _key('avoid-add'));
    await _tap(tester, find.text('Cancelar'));
    await _tap(tester, _key('avoid-add'));
    for (final day in ['mon', 'tue', 'wed', 'thu', 'fri']) {
      await _tap(tester, _key('avoid-day-$day'));
    }
    expect(find.textContaining('Escolha um dia'), findsOneWidget);
    await _tap(tester, _key('avoid-day-sat'));
    await _tap(tester, _key('avoid-start'));
    await _tap(tester, find.text('07:30').last);
    await _tap(tester, _key('avoid-end'));
    await _tap(tester, find.text('11:30').last);
    await _tap(tester, _key('avoid-save'));
    expect(_saved(documents).avoid.single.label, 'Sáb 07:30–11:30');
    await _tap(tester, find.byTooltip('Remover horário'));
    expect(_saved(documents).avoid, isEmpty);

    // Changing what is followed reads the offers again.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(gateway.forced, [false, false]);
  });

  testWidgets('reads a new follow only after it is saved', (tester) async {
    final gate = Completer<void>();
    final documents = FakeOfferDocuments(
      snapshot: snapshotJson(),
      preferences: preferencesJson(follows: const []),
    )..writeGate = gate.future;
    final gateway = FakeOffersGateway();
    await _pump(tester, documents, gateway: gateway);

    await _tap(tester, find.text('Escolher cursos'));
    await _tap(tester, _key('follow-add'));
    await _tap(tester, _key('catalog-course:10008'));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(gateway.forced, [false]);

    gate.complete();
    await tester.pumpAndSettle();
    expect(gateway.forced, [false, false]);
  });

  testWidgets('reads again when a follow changes during a refresh', (
    tester,
  ) async {
    final running = Completer<int>();
    final gateway = FakeOffersGateway([running.future]);
    await tester.pumpWidget(
      MaterialApp(
        home: ClassOffersPage(
          source: ClassOffersSource(
            documents: FakeOfferDocuments(
              snapshot: snapshotJson(),
              preferences: preferencesJson(follows: const []),
            ),
            gateway: gateway,
            logger: SilentLogger(),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await settle();
    await tester.tap(_key('offers-settings'));
    await settle();
    await tester.tap(_key('follow-add'));
    await settle();
    await tester.tap(_key('catalog-course:10008'));
    await settle();
    await tester.pageBack();
    await settle();
    expect(gateway.forced, [false]);

    running.complete(0);
    await tester.pumpAndSettle();
    expect(gateway.forced, [false, false]);
  });

  testWidgets('keeps a choice made while the offers are read again', (
    tester,
  ) async {
    final plan = _SlowReader();
    final documents = FakeOfferDocuments(
      snapshot: snapshotJson(),
      preferences: preferencesJson(),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: ClassOffersPage(
          source: ClassOffersSource(
            documents: documents,
            gateway: FakeOffersGateway(),
            logger: SilentLogger(),
            studyPlan: StudyPlanSource(plan),
          ),
        ),
      ),
    );
    await tester.pump();
    plan.answer();
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // The reload after the refresh is now waiting for the study plan.
    final tile = _key('offer-course:10008-DCC002|TA');
    await tester.tap(tile);
    await tester.pump();
    plan.answer();
    await tester.pumpAndSettle();

    expect(tester.widget<CheckboxListTile>(tile).value, isTrue);
    expect(_saved(documents).choices, {'DCC002|TA'});
  });

  testWidgets('a failed save never undoes a newer one', (tester) async {
    final gate = Completer<void>();
    final documents = FakeOfferDocuments(
      snapshot: snapshotJson(
        reports: [
          reportJson(
            offers: [
              offerJson(),
              offerJson(turma: 'TB'),
            ],
          ),
        ],
        changes: [for (var i = 0; i < 40; i++) changeJson(id: 'c$i')],
      ),
      preferences: preferencesJson(),
    );
    await _pump(tester, documents);
    expect(find.text('Novidades (40)'), findsOneWidget);
    final first = _key('offer-course:10008-DCC002|TA');
    final second = _key('offer-course:10008-DCC002|TB');
    tester.view.physicalSize = const Size(900, 12000);
    await tester.pumpAndSettle();

    documents
      ..writeGate = gate.future
      ..writeFailure = StateError('offline');
    await tester.tap(first);
    await tester.pump();
    await tester.tap(second);
    await tester.pump();
    documents.writeFailure = null;
    // The second write starts only after the first has failed.
    documents.writeGate = null;
    gate.complete();
    await tester.pumpAndSettle();

    expect(_saved(documents).choices, {'DCC002|TA', 'DCC002|TB'});
    expect(tester.widget<CheckboxListTile>(second).value, isTrue);
  });

  testWidgets('explains the missing catalog and the follow limit', (
    tester,
  ) async {
    await _pump(tester, FakeOfferDocuments());
    await _tap(tester, _key('offers-settings'));
    expect(find.textContaining('A lista de cursos chega'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await _pump(
      tester,
      FakeOfferDocuments(
        snapshot: snapshotJson(),
        preferences: preferencesJson(
          follows: [
            for (var i = 0; i < maxFollowedReports; i++)
              _follow('course', '2000$i', 'interest'),
          ],
        ),
      ),
    );
    await _tap(tester, _key('offers-settings'));
    expect(find.textContaining('Limite de 8'), findsOneWidget);
  });
  testWidgets('turns phone notifications off where the device offers them', (
    tester,
  ) async {
    final documents = FakeOfferDocuments(
      snapshot: snapshotJson(changes: [changeJson()]),
      preferences: preferencesJson(),
    );
    final watch = _Watch();
    await tester.pumpWidget(
      MaterialApp(
        home: ClassOffersPage(
          source: ClassOffersSource(
            documents: documents,
            gateway: FakeOffersGateway(),
            logger: SilentLogger(),
            watch: watch,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(watch.marked, {'c1'});

    await _tap(tester, _key('offers-settings'));
    await _tap(tester, _key('offers-notifications'));

    expect(_saved(documents).notifications, isFalse);
    expect(watch.enabled.last, isFalse);
  });
}

Map<String, Object?> _follow(String kind, String code, String role) => {
  'kind': kind,
  'code': code,
  'name': 'ITEM $code',
  'role': role,
};

final class _Reader implements StudyPlanDocumentReader {
  _Reader(this.data);

  final Map<String, Object?> data;

  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) async =>
      StudyPlanDocument(data, fromCache: false);
}

final class _SlowReader implements StudyPlanDocumentReader {
  final _waiting = <Completer<StudyPlanDocument?>>[];

  void answer() => _waiting.removeAt(0).complete(null);

  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) {
    final next = Completer<StudyPlanDocument?>();
    _waiting.add(next);
    return next.future;
  }
}

final class _Watch implements ClassOffersWatch {
  final enabled = <bool>[];
  final marked = <String>{};

  @override
  Future<void> configure({required bool enabled}) async =>
      this.enabled.add(enabled);

  @override
  Future<bool> takeOpenRequest() async => false;

  @override
  Future<void> markNotified(Iterable<String> ids) async => marked.addAll(ids);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
