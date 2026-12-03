import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/academic_records.dart' show prettyCourseName;
import '../../data/class_offers.dart';
import '../../data/class_offers_source.dart';
import '../../design/app_theme.dart';
import 'class_offers_settings_page.dart';

/// Offered turmas of the followed courses and departments, what changed, and
/// whether the ones being considered clash.
class ClassOffersPage extends StatefulWidget {
  const ClassOffersPage({required this.source, this.onConnectUfmg, super.key});

  final ClassOffersSource source;
  final Future<void> Function()? onConnectUfmg;

  @override
  State<ClassOffersPage> createState() => _ClassOffersPageState();
}

class _ClassOffersPageState extends State<ClassOffersPage> {
  ClassOffersState? _state;
  OffersRefreshOutcome? _outcome;
  Map<String, String> _planned = const {};
  bool _loadFailed = false;
  bool _refreshing = false;
  bool _refreshAgain = false;
  bool _onlyPlanned = false;
  String _query = '';
  Future<void> _saving = Future<void>.value();
  int _edits = 0;
  OfferPreferences _stored = const OfferPreferences();

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    if (!await _reload()) return;
    // What is on screen counts as told, even if the page closes mid-refresh.
    await widget.source.markShown(_state!);
    await _refresh();
  }

  Future<bool> _reload() async {
    try {
      final edits = _edits;
      await _saving;
      final state = await widget.source.load();
      final term = state.snapshot?.term;
      final planned = term == null
          ? const <String, String>{}
          : await widget.source.plannedActivities(term);
      if (!mounted) return false;
      if (edits == _edits) _stored = state.preferences;
      setState(() {
        // An edit made while reading is newer than what was read.
        _state = edits == _edits
            ? state
            : ClassOffersState(
                preferences: _state!.preferences,
                snapshot: state.snapshot,
              );
        _planned = planned;
        _loadFailed = false;
      });
      return true;
    } catch (_) {
      if (mounted) setState(() => _loadFailed = true);
      return false;
    }
  }

  Future<void> _refresh({bool force = false}) async {
    if (_refreshing) {
      // The running request may have read the follow list before it changed.
      _refreshAgain = true;
      return;
    }
    setState(() => _refreshing = true);
    final outcome = await widget.source.refresh(force: force);
    if (!mounted) return;
    if (await _reload()) await widget.source.markShown(_state!);
    if (!mounted) return;
    setState(() {
      _outcome = outcome;
      _refreshing = false;
    });
    if (_refreshAgain) {
      _refreshAgain = false;
      await _refresh();
    }
  }

  /// Writes run in order, and a refresh waits for them because the server reads
  /// the saved follow list.
  Future<void> _save(OfferPreferences preferences) {
    final previous = _state!;
    final edit = ++_edits;
    setState(
      () => _state = ClassOffersState(
        preferences: preferences,
        snapshot: previous.snapshot,
      ),
    );
    return _saving = _saving.then((_) => _write(preferences, edit));
  }

  Future<void> _write(OfferPreferences preferences, int edit) async {
    try {
      await widget.source.save(preferences);
      _stored = preferences;
    } catch (_) {
      if (!mounted) return;
      // A newer edit is still queued and carries the whole document.
      if (edit == _edits) {
        setState(
          () => _state = ClassOffersState(
            preferences: _stored,
            snapshot: _state!.snapshot,
          ),
        );
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Não foi possível salvar. Tente novamente.'),
        ),
      );
    }
  }

  Future<void> _openSettings() async {
    final state = _state!;
    final before = _followKeys(state.preferences);
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        settings: const RouteSettings(name: 'class_offers_settings'),
        builder: (_) => ClassOffersSettingsPage(
          preferences: state.preferences,
          catalog: state.snapshot?.catalog ?? const [],
          onChanged: _save,
          showNotifications: widget.source.supportsNotifications,
        ),
      ),
    );
    await _saving;
    if (!mounted) return;
    if (_followKeys(_state!.preferences) != before) await _refresh();
  }

  static String _followKeys(OfferPreferences preferences) =>
      (preferences.follows.map((f) => f.key).toList()..sort()).join(',');

  Future<void> _connect() async {
    await widget.onConnectUfmg!();
    if (mounted) await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Oferta de turmas'),
        actions: [
          IconButton(
            key: const Key('offers-refresh'),
            tooltip: 'Atualizar agora',
            onPressed: state == null || _refreshing
                ? null
                : () => _refresh(force: true),
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            key: const Key('offers-settings'),
            tooltip: 'Cursos, avisos e horários',
            onPressed: state == null ? null : _openSettings,
            icon: const Icon(Icons.tune),
          ),
        ],
      ),
      body: switch (state) {
        null when _loadFailed => Center(
          child: TextButton(
            key: const Key('offers-retry'),
            onPressed: _open,
            child: const Text(
              'Não foi possível abrir a oferta. Tentar novamente',
            ),
          ),
        ),
        null => const Center(child: CircularProgressIndicator()),
        final loaded => _content(context, loaded),
      },
    );
  }

  Widget _content(BuildContext context, ClassOffersState state) {
    final preferences = state.preferences;
    final snapshot = state.snapshot;
    final offers = snapshot?.offersByKey ?? const <String, ClassOffer>{};
    final items = <Widget>[
      if (_refreshing)
        const LinearProgressIndicator(key: Key('offers-progress')),
      if (_outcome == OffersRefreshOutcome.needsUfmgLogin)
        _Notice(
          key: const Key('offers-login'),
          text:
              'Para ler a oferta é preciso conectar a conta UFMG. '
              'O que já foi lido continua aqui.',
          action: widget.onConnectUfmg == null
              ? null
              : TextButton(onPressed: _connect, child: const Text('Conectar')),
        ),
      if (_outcome == OffersRefreshOutcome.failed)
        const _Notice(
          key: Key('offers-failed'),
          text: 'Não foi possível atualizar agora. Tente mais tarde.',
        ),
      if (preferences.follows.isEmpty)
        _Notice(
          key: const Key('offers-empty'),
          text:
              'Escolha o seu curso e os cursos ou departamentos de interesse '
              'para ver as turmas ofertadas.',
          action: FilledButton(
            onPressed: _openSettings,
            child: const Text('Escolher cursos'),
          ),
        ),
    ];
    if (snapshot != null && preferences.follows.isNotEmpty) {
      items.addAll(_sections(context, preferences, snapshot, offers));
    }
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 820),
        child: ListView.builder(
          padding: const EdgeInsets.all(AppSpacing.md),
          itemCount: items.length,
          itemBuilder: (_, index) => items[index],
        ),
      ),
    );
  }

  List<Widget> _sections(
    BuildContext context,
    OfferPreferences preferences,
    ClassOffersSnapshot snapshot,
    Map<String, ClassOffer> offers,
  ) {
    final titles = Theme.of(context).textTheme;
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.only(top: AppSpacing.lg, bottom: AppSpacing.xs),
      child: Semantics(
        header: true,
        child: Text(text, style: titles.titleMedium),
      ),
    );
    final unseen = preferences.unseen(snapshot);
    final published = {for (final offer in offers.values) offer.code};
    final missing = [
      for (final entry in _planned.entries)
        if (!published.contains(entry.key))
          '${entry.key} ${prettyCourseName(entry.value)}',
    ];
    final query = normalizeOfferSearch(_query);
    bool matches(ClassOffer offer) =>
        (!_onlyPlanned || _planned.containsKey(offer.code)) &&
        (query.isEmpty ||
            normalizeOfferSearch(
              '${offer.code} ${offer.title}',
            ).contains(query));
    return [
      Text('Semestre ${snapshot.term}', style: titles.bodySmall),
      if (unseen.isNotEmpty) ...[
        heading('Novidades (${unseen.length})'),
        for (final change in unseen)
          ListTile(
            key: Key('offer-change-${change.id}'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.fiber_new_outlined),
            title: Text(
              '${change.code} ${change.turma} · '
              '${prettyCourseName(change.title)}',
            ),
            subtitle: Text(change.summary),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const Key('offers-mark-seen'),
            onPressed: () =>
                _save(preferences.copyWith(seenAt: snapshot.changes.first.at)),
            child: const Text('Marcar como vistas'),
          ),
        ),
      ],
      if (preferences.choices.isNotEmpty) ...[
        heading('Turmas escolhidas'),
        for (final key in preferences.choices)
          if (offers[key] case final offer?)
            _offerTile(context, preferences, offer, offers, section: 'chosen')
          else
            _goneTile(preferences, key),
      ],
      if (missing.isNotEmpty) ...[
        heading('Do seu plano, ainda sem turma publicada'),
        Text(missing.join('\n'), key: const Key('offers-plan-missing')),
      ],
      const SizedBox(height: AppSpacing.lg),
      TextFormField(
        key: const Key('offers-search'),
        initialValue: _query,
        onChanged: (value) => setState(() => _query = value),
        decoration: const InputDecoration(
          labelText: 'Buscar por código ou nome',
          prefixIcon: Icon(Icons.search),
        ),
      ),
      if (_planned.isNotEmpty)
        Align(
          alignment: Alignment.centerLeft,
          child: FilterChip(
            key: const Key('offers-only-planned'),
            label: const Text('Só do meu plano'),
            selected: _onlyPlanned,
            onSelected: (value) => setState(() => _onlyPlanned = value),
          ),
        ),
      for (final follow in preferences.follows)
        ...() {
          final report = snapshot.reports
              .where((r) => r.key == follow.key)
              .firstOrNull;
          final all = report?.offers;
          final keys = {for (final offer in all ?? const []) offer.key};
          final shown = [
            for (final key in keys)
              if (offers[key] case final offer? when matches(offer)) offer,
          ]..sort((a, b) => a.key.compareTo(b.key));
          return [
            heading(
              follow.role == OfferFollowRole.mine
                  ? '${prettyCourseName(follow.name)} (meu curso)'
                  : prettyCourseName(follow.name),
            ),
            Text(_reportStatus(report, snapshot.term), style: titles.bodySmall),
            for (final offer in shown)
              _offerTile(
                context,
                preferences,
                offer,
                offers,
                section: follow.key,
              ),
            if (all != null && all.isNotEmpty && shown.isEmpty)
              const Text('Nenhuma turma corresponde ao filtro.'),
          ];
        }(),
    ];
  }

  static String _reportStatus(OfferReport? report, String term) {
    if (report == null || report.offers == null) {
      return report?.failed == true
          ? 'Não foi possível ler esta oferta ainda.'
          : 'Aguardando a primeira leitura.';
    }
    final checked = report.checkedAt?.toLocal();
    final when = checked == null
        ? ''
        : ' · lida em ${_two(checked.day)}/${_two(checked.month)} '
              'às ${_two(checked.hour)}:${_two(checked.minute)}';
    final count = report.offers!.length;
    final total = count == 0
        ? 'Nada publicado ainda para $term'
        : '$count ${count == 1 ? 'turma' : 'turmas'}';
    return '$total$when${report.failed ? ' · a última tentativa falhou' : ''}';
  }

  Widget _offerTile(
    BuildContext context,
    OfferPreferences preferences,
    ClassOffer offer,
    Map<String, ClassOffer> offers, {
    required String section,
  }) {
    final clashes = preferences.clashes(offer, offers);
    final chosen = preferences.choices.contains(offer.key);
    final warning =
        Theme.of(context).extension<AppSemanticColors>()?.warning ??
        Theme.of(context).colorScheme.error;
    final details = [
      offer.schedule,
      if (offer.seats case final seats?) '$seats vagas',
      if (offer.teachers.isNotEmpty)
        offer.teachers.map(prettyCourseName).join(', '),
    ].join(' · ');
    return CheckboxListTile(
      key: Key('offer-$section-${offer.key}'),
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      value: chosen,
      onChanged: (value) => _save(
        preferences.copyWith(
          choices: value == true
              ? {...preferences.choices, offer.key}
              : ({...preferences.choices}..remove(offer.key)),
        ),
      ),
      title: Text(
        '${offer.code} ${offer.turma} · ${prettyCourseName(offer.title)}'
        '${_planned.containsKey(offer.code) ? ' · no seu plano' : ''}',
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(details),
          for (final clash in clashes)
            Row(
              children: [
                Icon(Icons.warning_amber_rounded, size: 16, color: warning),
                const SizedBox(width: AppSpacing.xxs),
                Expanded(child: Text(clash)),
              ],
            ),
        ],
      ),
    );
  }

  Widget _goneTile(OfferPreferences preferences, String key) => ListTile(
    key: Key('offer-gone-$key'),
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.help_outline),
    title: Text(key.replaceAll('|', ' ')),
    subtitle: const Text('Não aparece na oferta lida.'),
    trailing: IconButton(
      tooltip: 'Remover das escolhidas',
      icon: const Icon(Icons.close),
      onPressed: () => _save(
        preferences.copyWith(choices: {...preferences.choices}..remove(key)),
      ),
    ),
  );
}

String _two(int value) => value.toString().padLeft(2, '0');

class _Notice extends StatelessWidget {
  const _Notice({required this.text, this.action, super.key});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text),
          if (action case final button?) ...[
            const SizedBox(height: AppSpacing.xs),
            button,
          ],
        ],
      ),
    ),
  );
}
