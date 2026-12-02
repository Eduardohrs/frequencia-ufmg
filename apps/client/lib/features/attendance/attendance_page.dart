import '../navigation/product_navigation.dart';
import '../settings/automatic_attendance_controller.dart';
import '../../design/app_feedback.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../data/academic_records.dart';
import '../../backend/python_backend_transport.dart';
import '../../data/academic_repositories.dart';
import '../../data/calendar_status.dart';
import '../../design/app_motion.dart';
import '../../design/app_theme.dart';
import '../../design/course_identity.dart';
import '../../domain/attendance.dart';
import '../../observability/app_logger.dart';
import '../../observability/audited_operation.dart';

class AttendancePage extends StatefulWidget {
  const AttendancePage({
    required this.courseId,
    required this.repository,
    required this.logger,
    required this.location,
    required this.now,
    this.attendanceEvaluator,
    this.sessionGateway,
    this.sessionWritesEnabled = false,
    this.androidOfflineQueueEnabled = false,
    this.courseCode,
    this.courseName,
    this.initialSessionId,
    this.initialSessions,
    super.key,
  }) : assert(!sessionWritesEnabled || sessionGateway != null),
       assert(
         !androidOfflineQueueEnabled ||
             repository is OfflineSessionMutationQueue,
       );

  final String courseId;
  final SessionRepository repository;
  final AppLogger logger;
  final tz.Location location;
  final DateTime Function() now;
  final BackendAttendanceEvaluator? attendanceEvaluator;
  final BackendSessionGateway? sessionGateway;
  final bool sessionWritesEnabled;
  final bool androidOfflineQueueEnabled;
  final String? courseCode;
  final String? courseName;
  final String? initialSessionId;
  final List<SessionRecord>? initialSessions;

  @override
  State<AttendancePage> createState() => _AttendancePageState();
}

class _AttendancePageState extends State<AttendancePage> {
  List<SessionRecord> _sessions = const [];
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final sessions = List<SessionRecord>.of(
        widget.initialSessions ??
            await widget.repository.listSessions(widget.courseId),
      );
      sessions.sort((a, b) => a.startsAt.compareTo(b.startsAt));
      if (mounted) setState(() => _sessions = sessions);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _edit(SessionRecord session) => showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _AttendanceDialog(
      session: session,
      contextLabel:
          '${widget.courseName ?? widget.courseCode ?? 'Disciplina'} • ${_sessionRange(tz.TZDateTime.from(session.startsAt, widget.location), tz.TZDateTime.from(session.endsAt, widget.location))}',
      attendanceEvaluator: widget.sessionWritesEnabled
          ? null
          : widget.attendanceEvaluator,
      onSave: (status, absences) => _save(session, status, absences),
    ),
  );

  Future<String?> _save(
    SessionRecord source,
    SituacaoFrequencia status,
    int? absences, {
    bool undo = false,
  }) async {
    try {
      late SessionRecord updated;
      var queuedOffline = false;
      await runAuditedOperation<void>(
        logger: widget.logger,
        operation: AuditedOperation.manualAttendance,
        action: () async {
          var savedStatus = status;
          var savedAbsences = absences;
          var savedAt = widget.now().toUtc();
          if (widget.sessionWritesEnabled) {
            try {
              final result = await widget.sessionGateway!.saveAttendance(
                courseId: widget.courseId,
                sessionId: source.id,
                status: status.code,
                maximumAbsences: source.lessonCount.value,
                useDefaultAbsences: source.attendanceStatus == null,
                correctedAbsences: source.attendanceStatus == null
                    ? null
                    : absences,
              );
              savedStatus = SituacaoFrequencia.fromCode(result.status);
              savedAbsences = result.absences;
              savedAt = result.updatedAt;
            } catch (error) {
              if (!widget.androidOfflineQueueEnabled ||
                  !isTransientPythonBackendFailure(error)) {
                rethrow;
              }
              queuedOffline = true;
            }
          }
          updated = SessionRecord(
            id: source.id,
            startsAt: source.startsAt,
            endsAt: source.endsAt,
            lessonCount: source.lessonCount,
            callCount: source.callCount,
            firstPing: source.firstPing,
            secondPing: source.secondPing,
            attendanceStatus: savedStatus,
            absences: savedAbsences,
            calendarStatus: source.calendarStatus,
            assessmentTitle: source.assessmentTitle,
            createdAt: source.createdAt,
            updatedAt: savedAt,
          );
          if (!widget.sessionWritesEnabled || queuedOffline) {
            final delivery = queuedOffline
                ? (widget.repository as OfflineSessionMutationQueue)
                      .patchAttendance(
                        widget.courseId,
                        updated.id,
                        status: savedStatus,
                        absences: savedAbsences,
                        updatedAt: savedAt,
                      )
                : widget.repository.saveSession(widget.courseId, updated);
            if (queuedOffline) {
              unawaited(
                widget.logger.logEvent(
                  'android_offline_attendance_queued',
                  parameters: {
                    'operation': 'manual_attendance',
                    'operation_id': currentOperationId!,
                    'outcome': 'queued',
                  },
                ),
              );
              unawaited(
                delivery.catchError((Object error, StackTrace stackTrace) {
                  return widget.logger.recordError(
                    error,
                    stackTrace,
                    context: 'android_offline_attendance_delivery',
                  );
                }),
              );
            } else {
              await delivery;
            }
          }
        },
      );
      if (mounted) {
        setState(() {
          _sessions = [
            for (final item in _sessions)
              if (item.id != updated.id) item,
            updated,
          ]..sort((a, b) => a.startsAt.compareTo(b.startsAt));
        });
      }
      if (queuedOffline && mounted) {
        _message(
          'Salvo no aparelho. A sincronização continuará automaticamente.',
        );
      } else if (mounted) {
        final previous = source.attendanceStatus;
        _message(
          undo ? 'Alteração desfeita.' : 'Frequência salva.',
          action: undo
              ? null
              : SnackBarAction(
                  key: const Key('attendance-undo'),
                  label: 'Desfazer',
                  onPressed: () => unawaited(
                    _save(
                      updated,
                      previous ?? SituacaoFrequencia.pending,
                      previous == null ? null : source.absences,
                      undo: true,
                    ).then((error) {
                      if (error != null && mounted) _message(error);
                    }),
                  ),
                ),
        );
      }
      return null;
    } catch (_) {
      return 'Não foi possível salvar a frequência.';
    }
  }

  void _message(String value, {SnackBarAction? action}) {
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(value), action: action));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        widget.courseCode == null
            ? 'Frequência por aula'
            : 'Frequência • ${widget.courseName ?? widget.courseCode}',
      ),
    ),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Padding(padding: const EdgeInsets.all(20), child: _content()),
        ),
      ),
    ),
  );

  Widget _content() {
    if (_loading) {
      return const AppStateTransition(
        stateKey: ValueKey('attendance-loading'),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_failed) {
      return AppStateTransition(
        stateKey: const ValueKey('attendance-error'),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Não foi possível carregar as aulas.'),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: _load,
                child: const Text('Tentar novamente'),
              ),
            ],
          ),
        ),
      );
    }
    if (_sessions.isEmpty) {
      return const AppStateTransition(
        stateKey: ValueKey('attendance-empty'),
        child: AppEmptyState(
          icon: Icons.event_outlined,
          title: 'Nenhuma aula cadastrada',
          message: 'Defina os horários na grade da disciplina.',
        ),
      );
    }
    final sections = _sections();
    final pendingCount = _sessions.where(_isPending).length;
    final upcomingCount = _sessions.where(_isUpcoming).length;
    final registeredCount = _sessions
        .where((item) => item.absences != null)
        .length;
    return AppStateTransition(
      stateKey: const ValueKey('attendance-loaded'),
      child: CustomScrollView(
        slivers: [
          if (widget.courseCode case final code?) ...[
            SliverToBoxAdapter(child: _courseHeader(code)),
            const SliverToBoxAdapter(child: SizedBox(height: 16)),
          ],
          SliverToBoxAdapter(
            child: _attendanceOverview(
              pendingCount: pendingCount,
              registeredCount: registeredCount,
              upcomingCount: upcomingCount,
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 8)),
          for (var index = 0; index < sections.length; index++) ...[
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.only(top: index == 0 ? 0 : 20, bottom: 8),
                child: Text(
                  sections[index].title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ),
            SliverList.separated(
              itemCount: sections[index].sessions.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (_, sessionIndex) =>
                  _sessionCard(sections[index].sessions[sessionIndex]),
            ),
          ],
        ],
      ),
    );
  }

  Widget _courseHeader(String code) => Row(
    key: const Key('attendance-course-header'),
    children: [
      CourseMark(
        key: const Key('attendance-course-mark'),
        code: code,
        size: 48,
      ),
      const SizedBox(width: 12),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.courseName ?? code,
              style: Theme.of(
                context,
              ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            Text(
              'Registros de frequência',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _attendanceOverview({
    required int pendingCount,
    required int registeredCount,
    required int upcomingCount,
  }) => Card(
    key: const Key('attendance-overview'),
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Wrap(
        spacing: 20,
        runSpacing: 8,
        children: [
          _OverviewValue(
            value:
                '$pendingCount ${pendingCount == 1 ? 'pendência' : 'pendências'}',
            label: 'para resolver',
          ),
          _OverviewValue(value: '$registeredCount', label: 'registradas'),
          _OverviewValue(
            value: '$upcomingCount',
            label: upcomingCount == 1 ? 'próxima' : 'próximas',
          ),
        ],
      ),
    ),
  );

  bool _isPending(SessionRecord session) {
    final local = tz.TZDateTime.from(session.startsAt, widget.location);
    final now = tz.TZDateTime.from(widget.now(), widget.location);
    return _requiresAttendance(session) &&
        session.absences == null &&
        DateTime(
          local.year,
          local.month,
          local.day,
        ).isBefore(DateTime(now.year, now.month, now.day));
  }

  bool _isUpcoming(SessionRecord session) {
    final local = tz.TZDateTime.from(session.startsAt, widget.location);
    final now = tz.TZDateTime.from(widget.now(), widget.location);
    return DateTime(
      local.year,
      local.month,
      local.day,
    ).isAfter(DateTime(now.year, now.month, now.day));
  }

  List<_AttendanceSection> _sections() {
    final localNow = tz.TZDateTime.from(widget.now(), widget.location);
    final today = DateTime(localNow.year, localNow.month, localNow.day);
    final current = <SessionRecord>[];
    final pending = <SessionRecord>[];
    final upcoming = <SessionRecord>[];
    final history = <SessionRecord>[];
    for (final session in _sessions) {
      final local = tz.TZDateTime.from(session.startsAt, widget.location);
      final day = DateTime(local.year, local.month, local.day);
      if (day == today) {
        current.add(session);
      } else if (_requiresAttendance(session) &&
          session.absences == null &&
          day.isBefore(today)) {
        pending.add(session);
      } else if (day.isAfter(today)) {
        upcoming.add(session);
      } else {
        history.add(session);
      }
    }
    pending.sort((left, right) => right.startsAt.compareTo(left.startsAt));
    history.sort((left, right) => right.startsAt.compareTo(left.startsAt));
    final ordered = <_AttendanceSection>[
      if (widget.initialSessionId != null && pending.isNotEmpty)
        _AttendanceSection('Pendências anteriores', pending),
      if (current.isNotEmpty) _AttendanceSection('Hoje', current),
      if (widget.initialSessionId == null && pending.isNotEmpty)
        _AttendanceSection('Pendências anteriores', pending),
      if (upcoming.isNotEmpty) _AttendanceSection('Próximas aulas', upcoming),
      if (history.isNotEmpty) _AttendanceSection('Histórico', history),
    ];
    return ordered;
  }

  Widget _sessionCard(SessionRecord session) {
    final local = tz.TZDateTime.from(session.startsAt, widget.location);
    final inactive = !_requiresAttendance(session);
    final selected = session.id == widget.initialSessionId;
    final localNow = tz.TZDateTime.from(widget.now(), widget.location);
    final today = DateTime(localNow.year, localNow.month, localNow.day);
    final day = DateTime(local.year, local.month, local.day);
    final overdue =
        !inactive && session.absences == null && day.isBefore(today);
    // CW16: the alert highlight lasts only while the pendency is open; once
    // resolved the card looks like any other registered class.
    final highlighted = selected && overdue;
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      key: Key('attendance-session-${session.id}'),
      elevation: 0,
      // A class still waiting for its attendance is a to-do, not an absence:
      // keep the card neutral and flag it with a warning chip. Red stays
      // reserved for confirmed absences and errors.
      color: highlighted ? colorScheme.tertiaryContainer : null,
      child: ListTile(
        title: Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(_dateTime(local)),
            if (overdue) const _StatusBadge('Falta informar', pending: true),
            if (highlighted) const _StatusBadge('Selecionada pelo alerta'),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              inactive
                  ? _calendarLabel(session.calendarStatus)
                  : session.attendanceStatus == null &&
                        widget.now().isBefore(session.startsAt)
                  ? 'Aula prevista'
                  : session.attendanceStatus == null &&
                        widget.now().isBefore(session.endsAt)
                  ? 'Em andamento'
                  : _attendanceLabel(session),
            ),
            if (!inactive)
              Builder(
                builder: (context) {
                  final controller = ProductNavigation.of(context)?.attendance;
                  Widget evidence() {
                    final hasCapture =
                        session.firstPing != null ||
                        session.secondPing != null ||
                        (controller?.reports.any(
                              (r) =>
                                  r['course_id'] == widget.courseId &&
                                  r['session_id'] == session.id &&
                                  r['starts_at_ms'] ==
                                      session.startsAt.millisecondsSinceEpoch &&
                                  r['ends_at_ms'] ==
                                      session.endsAt.millisecondsSinceEpoch,
                            ) ??
                            false);
                    if (!overdue && !hasCapture) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        attendanceEvidence(
                              widget.courseId,
                              session,
                              widget.now(),
                              reports: controller?.reports ?? const [],
                              localReadFailed: controller?.reportError ?? false,
                            ) ??
                            '',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    );
                  }

                  return controller == null
                      ? evidence()
                      : ListenableBuilder(
                          listenable: controller,
                          builder: (context, _) => evidence(),
                        );
                },
              ),
          ],
        ),
        trailing: IconButton(
          tooltip: inactive
              ? session.calendarStatus == SessionCalendarStatus.noCall
                    ? 'Presença garantida'
                    : 'Sessão sem frequência'
              : '${session.attendanceStatus == null ? 'Registrar' : 'Editar'} frequência de ${_date(local)}',
          onPressed: inactive ? null : () => _edit(session),
          icon: const Icon(Icons.edit_outlined),
        ),
      ),
    );
  }
}

final class _AttendanceSection {
  const _AttendanceSection(this.title, this.sessions);

  final String title;
  final List<SessionRecord> sessions;
}

class _OverviewValue extends StatelessWidget {
  const _OverviewValue({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: value,
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
        TextSpan(text: ' $label'),
      ],
    ),
  );
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge(this.label, {this.pending = false});

  final String label;
  final bool pending;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final warning =
        Theme.of(context).extension<AppSemanticColors>()?.warning ??
        colors.tertiary;
    return DecoratedBox(
      key: pending ? const Key('attendance-pending-badge') : null,
      decoration: BoxDecoration(
        color: pending ? warning.withValues(alpha: .14) : colors.surface,
        border: pending
            ? Border.all(color: warning.withValues(alpha: .6))
            : null,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Text(label, style: Theme.of(context).textTheme.labelMedium),
      ),
    );
  }
}

bool _requiresAttendance(SessionRecord session) =>
    session.calendarStatus.requiresAttendance;

class _AttendanceDialog extends StatefulWidget {
  const _AttendanceDialog({
    required this.session,
    required this.onSave,
    required this.contextLabel,
    this.attendanceEvaluator,
  });
  final String contextLabel;

  final SessionRecord session;
  final Future<String?> Function(SituacaoFrequencia, int?) onSave;
  final BackendAttendanceEvaluator? attendanceEvaluator;

  @override
  State<_AttendanceDialog> createState() => _AttendanceDialogState();
}

class _AttendanceDialogState extends State<_AttendanceDialog> {
  final _formKey = GlobalKey<FormState>();
  late SituacaoFrequencia _status;
  late final TextEditingController _absences;
  bool _saving = false;
  String? _error;

  bool get _editing => widget.session.attendanceStatus != null;

  @override
  void initState() {
    super.initState();
    _status = widget.session.attendanceStatus ?? SituacaoFrequencia.present;
    _absences = TextEditingController();
    final savedAbsences = widget.session.absences;
    if (widget.session.attendanceStatus != null) {
      _absences.text = savedAbsences?.toString() ?? '';
    } else {
      _setSuggestedAbsences();
    }
  }

  void _setSuggestedAbsences() {
    if (!_editing) return;
    final session = SessaoAula(
      widget.session.id,
      ConfiguracaoSessao(
        aulas: widget.session.lessonCount,
        chamadas: widget.session.callCount,
      ),
    );
    _absences.text = session.calcularFaltas(_status)?.toString() ?? '';
  }

  @override
  void dispose() {
    _absences.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    String? error;
    try {
      final value = _editing
          ? _status == SituacaoFrequencia.pending
                ? null
                : int.parse(_absences.text)
          : await _defaultAbsences();
      error = await widget.onSave(_status, value);
    } catch (_) {
      error = 'Não foi possível calcular as faltas. Tente novamente.';
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _saving = false;
        _error = error;
      });
    }
  }

  Future<int?> _defaultAbsences() async {
    final evaluator = widget.attendanceEvaluator;
    if (evaluator == null) {
      return SessaoAula(
        widget.session.id,
        ConfiguracaoSessao(
          aulas: widget.session.lessonCount,
          chamadas: widget.session.callCount,
        ),
      ).calcularFaltas(_status);
    }
    final decision = await evaluator.evaluateAttendanceStatus(
      lessons: widget.session.lessonCount.value,
      calls: widget.session.callCount.value,
      status: _status.code,
    );
    if (decision.status != _status.code) {
      throw const PythonBackendException(PythonBackendError.invalidResponse);
    }
    return decision.absences;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(_editing ? 'Editar frequência' : 'Registrar frequência'),
    content: SizedBox(
      width: 440,
      child: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              widget.contextLabel,
              key: const Key('attendance-dialog-context'),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<SituacaoFrequencia>(
              key: const Key('attendance-status'),
              initialValue: _status,
              decoration: const InputDecoration(labelText: 'Situação'),
              items: [
                for (final status in SituacaoFrequencia.values)
                  DropdownMenuItem(
                    value: status,
                    child: Text(_statusName(status)),
                  ),
              ],
              onChanged: _saving
                  ? null
                  : (value) => setState(() {
                      _status = value!;
                      _setSuggestedAbsences();
                    }),
            ),
            const SizedBox(height: 16),
            if (_editing)
              TextFormField(
                key: const Key('attendance-absences'),
                controller: _absences,
                enabled: !_saving && _status != SituacaoFrequencia.pending,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Faltas nesta sessão',
                ),
                validator: (value) {
                  if (_status == SituacaoFrequencia.pending) return null;
                  final parsed = int.tryParse(value ?? '');
                  if (parsed == null ||
                      parsed < 0 ||
                      parsed > widget.session.lessonCount.value) {
                    return 'Use um valor entre 0 e ${widget.session.lessonCount.value}.';
                  }
                  return null;
                },
              )
            else
              const Text('As faltas serão calculadas automaticamente.'),
            if (_error != null) ...[
              const SizedBox(height: 16),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.of(context).pop(),
        child: const Text('Cancelar'),
      ),
      FilledButton(
        onPressed: _saving ? null : _submit,
        child: const Text('Salvar'),
      ),
    ],
  );
}

String _attendanceLabel(SessionRecord session) {
  final status = session.attendanceStatus;
  if (status == null) return 'Sem registro';
  final absences = session.absences;
  return '${_statusName(status)} • ${absences == null ? 'faltas pendentes' : '$absences ${absences == 1 ? 'falta' : 'faltas'}'}';
}

String _statusName(SituacaoFrequencia status) => switch (status) {
  SituacaoFrequencia.present => 'Presente',
  SituacaoFrequencia.arrivedLate => 'Chegou atrasado',
  SituacaoFrequencia.leftEarly => 'Saiu mais cedo',
  SituacaoFrequencia.absent => 'Ausente',
  SituacaoFrequencia.pending => 'A confirmar',
};

String _calendarLabel(SessionCalendarStatus status) => switch (status) {
  SessionCalendarStatus.noCall => 'Aula sem chamada • presença garantida',
  SessionCalendarStatus.makeup => 'Reposição • sem frequência',
  SessionCalendarStatus.cancelled ||
  SessionCalendarStatus.holiday => 'Cancelada/feriado • sem frequência',
  _ => '',
};

String _date(DateTime value) =>
    '${value.day.toString().padLeft(2, '0')}/${value.month.toString().padLeft(2, '0')}/${value.year}';

String _hm(DateTime value) =>
    '${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';

String _dateTime(DateTime value) => '${_date(value)} • ${_hm(value)}';

/// "30/11/2026 • 20:55–22:35" for a same-day class instead of repeating the
/// date on both ends.
String _sessionRange(DateTime start, DateTime end) {
  final sameDay = _date(start) == _date(end);
  return '${_dateTime(start)}–${sameDay ? _hm(end) : _dateTime(end)}';
}
