import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/academic_records.dart' show prettyCourseName;
import '../../data/class_offers.dart';
import '../../design/app_theme.dart';

const _alertLabels = {
  OfferChangeKind.added: 'Turmas novas',
  OfferChangeKind.schedule: 'Mudança de horário',
  OfferChangeKind.seats: 'Mudança de vagas',
};

/// What to follow, which changes to hear about, and times to avoid. Every
/// change is saved immediately through [onChanged].
class ClassOffersSettingsPage extends StatefulWidget {
  const ClassOffersSettingsPage({
    required this.preferences,
    required this.catalog,
    required this.onChanged,
    this.showNotifications = false,
    super.key,
  });

  final OfferPreferences preferences;
  final List<OfferCatalogEntry> catalog;
  final Future<void> Function(OfferPreferences preferences) onChanged;

  /// Only devices that can run the periodic check offer the switch.
  final bool showNotifications;

  @override
  State<ClassOffersSettingsPage> createState() =>
      _ClassOffersSettingsPageState();
}

class _ClassOffersSettingsPageState extends State<ClassOffersSettingsPage> {
  late OfferPreferences _preferences = widget.preferences;

  void _change(OfferPreferences preferences) {
    setState(() => _preferences = preferences);
    unawaited(widget.onChanged(preferences));
  }

  Future<void> _addFollow() async {
    final followed = {for (final follow in _preferences.follows) follow.key};
    final entry = await showDialog<OfferCatalogEntry>(
      context: context,
      builder: (_) => _CatalogDialog(
        entries: [
          for (final entry in widget.catalog)
            if (!followed.contains(entry.key)) entry,
        ],
      ),
    );
    if (entry == null || !mounted) return;
    _change(
      _preferences.copyWith(
        follows: [
          ..._preferences.follows,
          OfferFollow(
            kind: entry.kind,
            code: entry.code,
            name: entry.name,
            role: _preferences.follows.isEmpty
                ? OfferFollowRole.mine
                : OfferFollowRole.interest,
          ),
        ],
      ),
    );
  }

  Future<void> _addWindow() async {
    final window = await showDialog<AvoidWindow>(
      context: context,
      builder: (_) => const _AvoidDialog(),
    );
    if (window == null || !mounted) return;
    _change(_preferences.copyWith(avoid: [..._preferences.avoid, window]));
  }

  @override
  Widget build(BuildContext context) {
    final titles = Theme.of(context).textTheme;
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.only(top: AppSpacing.lg, bottom: AppSpacing.xs),
      child: Semantics(
        header: true,
        child: Text(text, style: titles.titleMedium),
      ),
    );
    final follows = _preferences.follows;
    return Scaffold(
      appBar: AppBar(title: const Text('Cursos, avisos e horários')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.all(AppSpacing.md),
            children: [
              heading('Cursos e departamentos seguidos'),
              for (final follow in follows)
                ListTile(
                  key: Key('follow-${follow.key}'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(prettyCourseName(follow.name)),
                  subtitle: Text(
                    '${follow.kind == OfferReportKind.course ? 'Curso' : 'Departamento'}'
                    ' · ${follow.role == OfferFollowRole.mine ? 'meu curso' : 'de interesse'}',
                  ),
                  leading: IconButton(
                    tooltip: follow.role == OfferFollowRole.mine
                        ? 'Marcar como de interesse'
                        : 'Marcar como meu curso',
                    icon: Icon(
                      follow.role == OfferFollowRole.mine
                          ? Icons.star
                          : Icons.star_border,
                    ),
                    onPressed: () => _change(
                      _preferences.copyWith(
                        follows: [
                          for (final other in follows)
                            other.key == follow.key
                                ? other.withRole(
                                    other.role == OfferFollowRole.mine
                                        ? OfferFollowRole.interest
                                        : OfferFollowRole.mine,
                                  )
                                : other,
                        ],
                      ),
                    ),
                  ),
                  trailing: IconButton(
                    tooltip: 'Deixar de seguir',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _change(
                      _preferences.copyWith(
                        follows: [
                          for (final other in follows)
                            if (other.key != follow.key) other,
                        ],
                      ),
                    ),
                  ),
                ),
              if (widget.catalog.isEmpty)
                const Text(
                  'A lista de cursos chega na primeira atualização, com a '
                  'conta UFMG conectada.',
                )
              else if (follows.length >= maxFollowedReports)
                const Text('Limite de $maxFollowedReports itens seguidos.')
              else
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    key: const Key('follow-add'),
                    onPressed: _addFollow,
                    icon: const Icon(Icons.add),
                    label: const Text('Seguir curso ou departamento'),
                  ),
                ),
              if (widget.showNotifications) ...[
                heading('Notificações'),
                SwitchListTile(
                  key: const Key('offers-notifications'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Avisar no celular'),
                  subtitle: const Text(
                    'Verifica cerca de duas vezes por dia. Precisa da senha '
                    'UFMG salva neste aparelho; o Android pode atrasar.',
                  ),
                  value: _preferences.notifications,
                  onChanged: (value) =>
                      _change(_preferences.copyWith(notifications: value)),
                ),
              ],
              heading('Avisar sobre'),
              for (final entry in _alertLabels.entries)
                SwitchListTile(
                  key: Key('alert-${entry.key.name}'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(entry.value),
                  value: _preferences.alerts.contains(entry.key),
                  onChanged: (value) => _change(
                    _preferences.copyWith(
                      alerts: value
                          ? {..._preferences.alerts, entry.key}
                          : ({..._preferences.alerts}..remove(entry.key)),
                    ),
                  ),
                ),
              heading('Horários a evitar'),
              const Text(
                'Turmas nesses horários aparecem com alerta, assim como '
                'turmas escolhidas que se chocam.',
              ),
              for (final (index, window) in _preferences.avoid.indexed)
                ListTile(
                  key: Key('avoid-$index'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(window.label),
                  trailing: IconButton(
                    tooltip: 'Remover horário',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _change(
                      _preferences.copyWith(
                        avoid: [..._preferences.avoid]..removeAt(index),
                      ),
                    ),
                  ),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const Key('avoid-add'),
                  onPressed: _addWindow,
                  icon: const Icon(Icons.add),
                  label: const Text('Adicionar horário a evitar'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CatalogDialog extends StatefulWidget {
  const _CatalogDialog({required this.entries});

  final List<OfferCatalogEntry> entries;

  @override
  State<_CatalogDialog> createState() => _CatalogDialogState();
}

class _CatalogDialogState extends State<_CatalogDialog> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final query = normalizeOfferSearch(_query);
    final shown = [
      for (final entry in widget.entries)
        if (normalizeOfferSearch(entry.name).contains(query)) entry,
    ];
    return AlertDialog(
      title: const Text('Seguir'),
      content: SizedBox(
        width: 480,
        height: 420,
        child: Column(
          children: [
            TextField(
              key: const Key('catalog-search'),
              onChanged: (value) => setState(() => _query = value),
              decoration: const InputDecoration(
                labelText: 'Nome do curso ou departamento',
                prefixIcon: Icon(Icons.search),
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: shown.length,
                itemBuilder: (context, index) {
                  final entry = shown[index];
                  return ListTile(
                    key: Key('catalog-${entry.key}'),
                    title: Text(prettyCourseName(entry.name)),
                    subtitle: Text(
                      entry.kind == OfferReportKind.course
                          ? 'Curso'
                          : 'Departamento',
                    ),
                    onTap: () => Navigator.of(context).pop(entry),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancelar'),
        ),
      ],
    );
  }
}

class _AvoidDialog extends StatefulWidget {
  const _AvoidDialog();

  @override
  State<_AvoidDialog> createState() => _AvoidDialogState();
}

class _AvoidDialogState extends State<_AvoidDialog> {
  static final _times = [
    for (var minutes = 7 * 60; minutes <= 23 * 60; minutes += 30)
      '${(minutes ~/ 60).toString().padLeft(2, '0')}:'
          '${(minutes % 60).toString().padLeft(2, '0')}',
  ];

  final Set<String> _days = {'mon', 'tue', 'wed', 'thu', 'fri'};
  String _start = '07:00';
  String _end = '12:00';

  Widget _time(String label, Key key, String value, ValueChanged<String> set) =>
      Row(
        children: [
          SizedBox(width: 48, child: Text(label)),
          DropdownButton<String>(
            key: key,
            value: value,
            items: [
              for (final time in _times)
                DropdownMenuItem(value: time, child: Text(time)),
            ],
            onChanged: (picked) => setState(() => set(picked!)),
          ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final valid = _days.isNotEmpty && _start.compareTo(_end) < 0;
    return AlertDialog(
      title: const Text('Horário a evitar'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: AppSpacing.xxs,
            children: [
              for (final day in offerDays.take(6))
                FilterChip(
                  key: Key('avoid-day-$day'),
                  label: Text(offerDayLabels[day]!),
                  selected: _days.contains(day),
                  onSelected: (value) => setState(
                    () => value ? _days.add(day) : _days.remove(day),
                  ),
                ),
            ],
          ),
          _time('De', const Key('avoid-start'), _start, (v) => _start = v),
          _time('Até', const Key('avoid-end'), _end, (v) => _end = v),
          if (!valid) const Text('Escolha um dia e um fim depois do início.'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          key: const Key('avoid-save'),
          onPressed: valid
              ? () => Navigator.of(
                  context,
                ).pop(AvoidWindow(days: {..._days}, start: _start, end: _end))
              : null,
          child: const Text('Adicionar'),
        ),
      ],
    );
  }
}
