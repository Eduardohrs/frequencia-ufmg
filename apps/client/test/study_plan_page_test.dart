import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/study_plan.dart';
import 'package:frequencia_ufmg/features/ufmg/study_plan_page.dart';

import 'helpers/study_plan_fixture.dart';

void main() {
  Future<void> open(WidgetTester tester, StudyPlanDocumentReader reader) async {
    await tester.pumpWidget(
      MaterialApp(home: StudyPlanPage(source: StudyPlanSource(reader))),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shows enrollment apart from the current plan by semester', (
    tester,
  ) async {
    await open(tester, _Reader([studyPlanDocument()]));

    expect(find.byKey(const Key('study-plan-source')), findsOneWidget);
    expect(find.textContaining('Fonte: SIGA · capturado em'), findsOneWidget);
    expect(find.byKey(const Key('study-plan-offline')), findsNothing);
    expect(
      find.text(
        'Somente leitura. Alterações no plano são feitas no próprio SIGA.',
      ),
      findsOneWidget,
    );
    expect(find.text('Matrícula atual · 2026/2'), findsOneWidget);
    expect(find.text('DCC001 · Algoritmos · 60 h'), findsOneWidget);
    expect(find.text('Vigente'), findsOneWidget);
    expect(find.text('Simulado de 25/11/26 14:23'), findsOneWidget);
    expect(
      find.text('O SIGA aponta 1 inconsistência neste plano'),
      findsOneWidget,
    );
    expect(
      find.text(
        '2026/2 · Pré-requisito não cumprido (detectada em 01/12/2026 10:00)',
      ),
      findsOneWidget,
    );
    expect(
      find.text('Carga horária total: 360 h · Nota semestral global: 80,50'),
      findsOneWidget,
    );
    expect(find.text('Carga horária total: 360–420 h'), findsOneWidget);
    // The current term is open; past terms start collapsed.
    expect(find.text('DCC002 · ALGORITMOS I'), findsOneWidget);
    expect(find.text('DCC001 · ALGORITMOS I'), findsNothing);
    expect(find.text('Não cursada'), findsOneWidget);

    await tester.tap(find.text('2025/1'));
    await tester.pumpAndSettle();
    expect(find.text('DCC001 · ALGORITMOS I'), findsOneWidget);
    expect(
      find.text('60 h · 1º período · Obrigatórias / Núcleo Específico'),
      findsOneWidget,
    );
    expect(find.text('Pré-requisitos: DCC000 - INTRODUCAO'), findsOneWidget);
    expect(find.text('Nota 85,0 · Frequência S · Aprovado'), findsOneWidget);
  });

  testWidgets('switches to a simulated plan without warnings', (tester) async {
    await open(tester, _Reader([studyPlanDocument()]));

    await tester.tap(find.byKey(const Key('study-plan-choice-1')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('study-plan-warnings')), findsNothing);
    expect(find.text('2026/2'), findsOneWidget);
  });

  testWidgets('shows every optional field and plural warnings', (tester) async {
    final document = studyPlanDocument(
      enrollment: {'term': null, 'courses': <Object?>[]},
      plans: [
        studyPlanJson(
          kind: 'simulado',
          warnings: [
            for (final _ in [1, 2])
              {'term': '2027-1', 'description': 'Choque', 'detectedAt': 'x'},
          ],
          semesters: [
            {
              'term': '2027-1',
              'workload': {'min': 30, 'max': 30},
              'globalGrade': null,
              'activities': [
                studyPlanActivityJson(
                  subject: 'Tópicos em redes',
                  notes: 'Turma especial',
                  additional: 'Autorização do colegiado',
                  prerequisites: const [],
                  grade: null,
                  attendance: null,
                  status: null,
                  period: null,
                ),
              ],
            },
          ],
        ),
        studyPlanJson(semesters: const []),
      ],
    );
    await open(tester, _Reader([document]));

    expect(find.text('Matrícula atual'), findsOneWidget);
    expect(
      find.text('Nenhuma disciplina matriculada no semestre atual.'),
      findsOneWidget,
    );
    expect(find.text('Simulado'), findsOneWidget);
    expect(
      find.text('O SIGA aponta 2 inconsistências neste plano'),
      findsOneWidget,
    );
    await tester.tap(find.text('2027/1'));
    await tester.pumpAndSettle();
    expect(find.text('Tópicos em redes'), findsOneWidget);
    expect(find.text('Turma especial'), findsOneWidget);
    expect(
      find.text('Pré-requisitos: Autorização do colegiado'),
      findsOneWidget,
    );
    expect(
      find.text('60 h · Obrigatórias / Núcleo Específico'),
      findsOneWidget,
    );
    expect(find.text('Carga horária total: 30 h'), findsOneWidget);

    await tester.tap(find.byKey(const Key('study-plan-choice-1')));
    await tester.pumpAndSettle();
    expect(find.text('Este plano não tem semestres.'), findsOneWidget);
  });

  testWidgets('explains when SIGA has no plan', (tester) async {
    await open(tester, _Reader([studyPlanDocument(plans: const [])]));
    expect(
      find.text('Nenhum plano de estudos encontrado no SIGA.'),
      findsOneWidget,
    );
  });

  testWidgets('shows the cached copy offline', (tester) async {
    await open(tester, _Reader([studyPlanDocument()], offline: true));
    expect(find.byKey(const Key('study-plan-offline')), findsOneWidget);
  });

  testWidgets('explains that the plan was never read', (tester) async {
    await open(tester, _Reader([null]));
    expect(find.byKey(const Key('study-plan-empty')), findsOneWidget);
    expect(find.textContaining('Consultar novamente'), findsNothing);
    expect(
      find.textContaining('Ajustes > Conta acadêmica UFMG > Gerenciar conexão'),
      findsOneWidget,
    );
    expect(
      find.textContaining('"Atualizar também matrícula e planos"'),
      findsOneWidget,
    );
    expect(find.textContaining('"Sincronizar tudo"'), findsOneWidget);
    expect(find.textContaining('próxima sincronização'), findsOneWidget);
  });

  testWidgets('shows a spinner, an error and retries', (tester) async {
    final pending = Completer<StudyPlanDocument?>();
    final reader = _Reader([
      {'schemaVersion': 9},
      studyPlanDocument(),
    ], pending: pending);
    await tester.pumpWidget(
      MaterialApp(home: StudyPlanPage(source: StudyPlanSource(reader))),
    );
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    pending.complete(null);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('study-plan-error')), findsOneWidget);
    await tester.tap(find.text('Tentar novamente'));
    await tester.pumpAndSettle();
    expect(find.text('Vigente'), findsOneWidget);
  });
}

final class _Reader implements StudyPlanDocumentReader {
  _Reader(this.documents, {this.offline = false, this.pending});

  final List<Map<String, Object?>?> documents;
  final bool offline;
  final Completer<StudyPlanDocument?>? pending;
  var _calls = 0;

  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) async {
    if (offline && !cacheOnly) throw StateError('offline');
    final index = _calls++;
    if (index == 0 && pending != null) await pending!.future;
    final data = documents[index];
    return data == null ? null : StudyPlanDocument(data, fromCache: offline);
  }
}
