import 'package:flutter/material.dart';

import '../../data/study_plan.dart';

/// Read-only view of the SIGA study plans: current enrollment first, then the
/// current ("vigente") or a simulated plan, semester by semester.
class StudyPlanPage extends StatefulWidget {
  const StudyPlanPage({required this.source, super.key});

  final StudyPlanSource source;

  @override
  State<StudyPlanPage> createState() => _StudyPlanPageState();
}

class _StudyPlanPageState extends State<StudyPlanPage> {
  late Future<StudyPlanLoad> _load = widget.source.load();
  int _selected = 0;

  void _retry() => setState(() {
    _load = widget.source.load();
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Plano de estudos')),
    body: FutureBuilder<StudyPlanLoad>(
      future: _load,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return _Message(
            key: const Key('study-plan-error'),
            text: 'Não foi possível abrir o plano de estudos.',
            action: TextButton(
              onPressed: _retry,
              child: const Text('Tentar novamente'),
            ),
          );
        }
        final load = snapshot.data;
        if (load == null) {
          return const Center(child: CircularProgressIndicator());
        }
        final plan = load.snapshot;
        if (plan == null) {
          return const _Message(
            key: Key('study-plan-empty'),
            text:
                'O plano de estudos ainda não foi lido do SIGA. Ele chega '
                'sozinho na próxima sincronização com a conta UFMG '
                'conectada. Para buscar agora: Ajustes > Conta acadêmica '
                'UFMG > Gerenciar conexão, marque "Atualizar também '
                'matrícula e planos" e toque em "Sincronizar tudo".',
          );
        }
        final selected = _selected < plan.plans.length ? _selected : 0;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _Source(snapshot: plan, fromCache: load.fromCache),
                const SizedBox(height: 16),
                _Enrollment(enrollment: plan.enrollment),
                const SizedBox(height: 24),
                Text(
                  'Planejamento curricular',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                if (plan.plans.isEmpty)
                  const Text('Nenhum plano de estudos encontrado no SIGA.')
                else ...[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final (index, item) in plan.plans.indexed)
                        ChoiceChip(
                          key: Key('study-plan-choice-$index'),
                          label: Text(_planLabel(item)),
                          selected: index == selected,
                          onSelected: (_) => setState(() => _selected = index),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _Plan(
                    key: ValueKey(selected),
                    plan: plan.plans[selected],
                    currentTerm: plan.enrollment.term,
                  ),
                ],
              ],
            ),
          ),
        );
      },
    ),
  );
}

String _planLabel(StudyPlan plan) => switch (plan.kind) {
  StudyPlanKind.current => 'Vigente',
  StudyPlanKind.simulated =>
    plan.createdAt == null ? 'Simulado' : 'Simulado de ${plan.createdAt}',
};

String _term(String term) => term.replaceFirst('-', '/');

String _timestamp(DateTime value) {
  final local = value.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.day)}/${two(local.month)}/${local.year} '
      '${two(local.hour)}:${two(local.minute)}';
}

class _Message extends StatelessWidget {
  const _Message({required this.text, this.action, super.key});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, textAlign: TextAlign.center),
          ?action,
        ],
      ),
    ),
  );
}

class _Source extends StatelessWidget {
  const _Source({required this.snapshot, required this.fromCache});

  final StudyPlanSnapshot snapshot;
  final bool fromCache;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        'Fonte: SIGA · capturado em ${_timestamp(snapshot.capturedAt)}',
        key: const Key('study-plan-source'),
      ),
      if (fromCache)
        const Text(
          'Sem conexão: exibindo a cópia salva neste aparelho.',
          key: Key('study-plan-offline'),
        ),
      Text(
        'Somente leitura. Alterações no plano são feitas no próprio SIGA.',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  );
}

class _Enrollment extends StatelessWidget {
  const _Enrollment({required this.enrollment});

  final StudyPlanEnrollment enrollment;

  @override
  Widget build(BuildContext context) => Card(
    key: const Key('study-plan-enrollment'),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            enrollment.term == null
                ? 'Matrícula atual'
                : 'Matrícula atual · ${_term(enrollment.term!)}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          if (enrollment.courses.isEmpty)
            const Text('Nenhuma disciplina matriculada no semestre atual.')
          else
            for (final course in enrollment.courses)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '${course.code} · ${course.name} · ${course.workload} h',
                ),
              ),
        ],
      ),
    ),
  );
}

class _Plan extends StatelessWidget {
  const _Plan({required this.plan, required this.currentTerm, super.key});

  final StudyPlan plan;
  final String? currentTerm;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (plan.warnings.isNotEmpty)
        Card(
          key: const Key('study-plan-warnings'),
          color: Theme.of(context).colorScheme.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.warning_amber_outlined,
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'O SIGA aponta ${plan.warnings.length == 1 ? '1 inconsistência' : '${plan.warnings.length} inconsistências'} neste plano',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                  ],
                ),
                for (final warning in plan.warnings)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '${_term(warning.term)} · ${warning.description} '
                      '(detectada em ${warning.detectedAt})',
                    ),
                  ),
              ],
            ),
          ),
        ),
      if (plan.semesters.isEmpty)
        const Padding(
          padding: EdgeInsets.all(8),
          child: Text('Este plano não tem semestres.'),
        ),
      for (final semester in plan.semesters)
        Card(
          child: ExpansionTile(
            key: PageStorageKey(
              'study-plan-${plan.kind.name}-${semester.term}',
            ),
            initiallyExpanded: semester.term == currentTerm,
            title: Text(_term(semester.term)),
            subtitle: Text(
              [
                'Carga horária total: ${semester.workload.label}',
                if (semester.globalGrade != null)
                  'Nota semestral global: ${semester.globalGrade}',
              ].join(' · '),
            ),
            children: [
              for (final activity in semester.activities)
                _Activity(activity: activity),
            ],
          ),
        ),
    ],
  );
}

class _Activity extends StatelessWidget {
  const _Activity({required this.activity});

  final StudyPlanActivity activity;

  @override
  Widget build(BuildContext context) {
    final details = [
      activity.workload.label,
      if (activity.referencePeriod != null)
        '${activity.referencePeriod}º período',
      ?activity.group,
    ].join(' · ');
    final prerequisites = [
      ...activity.prerequisites,
      ?activity.additionalPrerequisite,
    ];
    final result = [
      if (activity.grade != null) 'Nota ${activity.grade}',
      if (activity.attendance != null) 'Frequência ${activity.attendance}',
      ?activity.status,
    ].join(' · ');
    return ListTile(
      title: Text('${activity.code} · ${activity.title}'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (activity.subject != null) Text(activity.subject!),
          Text(details),
          if (prerequisites.isNotEmpty)
            Text('Pré-requisitos: ${prerequisites.join('; ')}'),
          if (result.isNotEmpty) Text(result),
          if (activity.notes != null) Text(activity.notes!),
        ],
      ),
    );
  }
}
