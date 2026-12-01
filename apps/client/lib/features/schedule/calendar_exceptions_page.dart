import '../../design/app_feedback.dart';
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../backend/python_backend_transport.dart';
import '../../data/academic_records.dart';
import '../../data/academic_repositories.dart';
import '../../data/calendar_status.dart';
import '../../domain/attendance.dart';
import '../../observability/app_logger.dart';
import '../../observability/audited_operation.dart';

typedef ExceptionIdGenerator = String Function();
typedef ExceptionCurrentTime = DateTime Function();
typedef MakeupDatePicker =
    Future<DateTime?> Function(BuildContext context, DateTime initial);
typedef MakeupTimePicker =
    Future<TimeOfDay?> Function(BuildContext context, TimeOfDay initial);

class CalendarExceptionsPage extends StatefulWidget {
  // Runtime defaults keep production callers free from utility objects.
  // ignore: prefer_const_constructors_in_immutables
  CalendarExceptionsPage({
    required this.courseId,
    required this.repository,
    required this.logger,
    required this.location,
    this.sessionGateway,
    this.sessionWritesEnabled = false,
    this.androidOfflineQueueEnabled = false,
    this.initialSessions,
    this.courseName,
    this.initialSessionId,
    this.otherCourses = const [],
    this.tracksAttendance = true,
    ExceptionIdGenerator? idGenerator,
    ExceptionCurrentTime? now,
    MakeupDatePicker? pickDate,
    MakeupTimePicker? pickTime,
    super.key,
  }) : idGenerator = idGenerator ?? _newExceptionId,
       now = now ?? DateTime.now,
       pickDate = pickDate ?? _showMakeupDatePicker,
       pickTime = pickTime ?? _showMakeupTimePicker,
       assert(!sessionWritesEnabled || sessionGateway != null),
       assert(
         !androidOfflineQueueEnabled ||
             repository is OfflineSessionMutationQueue,
       );

  final String courseId;
  final String? courseName;

  /// Session to show first when opened from a specific date.
  final String? initialSessionId;

  /// Other disciplines whose classes a makeup session must not overlap.
  final List<CourseRecord> otherCourses;

  /// False for disciplines without roll call: no attendance result is shown.
  final bool tracksAttendance;
  final SessionRepository repository;
  final AppLogger logger;
  final tz.Location location;
  final BackendSessionGateway? sessionGateway;
  final bool sessionWritesEnabled;
  final bool androidOfflineQueueEnabled;
  final List<SessionRecord>? initialSessions;
  final ExceptionIdGenerator idGenerator;
  final ExceptionCurrentTime now;
  final MakeupDatePicker pickDate;
  final MakeupTimePicker pickTime;

  @override
  State<CalendarExceptionsPage> createState() => _CalendarExceptionsPageState();
}

class _CalendarExceptionsPageState extends State<CalendarExceptionsPage> {
  List<SessionRecord> _sessions = const [];
  static const double _itemExtent = 96;
  final ScrollController _scrollController = ScrollController();
  bool _loading = true;
  bool _loadFailed = false;
  String? _savingId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final sessions =
          widget.initialSessions ??
          await widget.repository.listSessions(widget.courseId);
      if (mounted) {
        setState(() => _sessions = _sorted(sessions));
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _scrollTo(_initialTarget(), animate: false),
        );
      }
    } catch (_) {
      if (mounted) setState(() => _loadFailed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _changeStatus(
    SessionRecord session,
    SessionCalendarStatus status,
  ) async {
    setState(() => _savingId = session.id);
    try {
      late SessionRecord updated;
      var queuedOffline = false;
      await runAuditedOperation<void>(
        logger: widget.logger,
        operation: AuditedOperation.calendarException,
        action: () async {
          var savedStatus = status;
          var savedAt = widget.now().toUtc();
          if (widget.sessionWritesEnabled) {
            try {
              final result = await widget.sessionGateway!.saveCalendarStatus(
                courseId: widget.courseId,
                sessionId: session.id,
                calendarStatus: status.code,
              );
              savedStatus = SessionCalendarStatus.fromCode(
                result.calendarStatus,
              );
              savedAt = result.updatedAt;
            } catch (error) {
              if (!widget.androidOfflineQueueEnabled ||
                  !isTransientPythonBackendFailure(error)) {
                rethrow;
              }
              queuedOffline = true;
            }
          }
          updated = _copySession(
            session,
            calendarStatus: savedStatus,
            assessmentTitle: session.assessmentTitle,
            updatedAt: savedAt,
          );
          if (!widget.sessionWritesEnabled || queuedOffline) {
            final delivery = queuedOffline
                ? (widget.repository as OfflineSessionMutationQueue)
                      .patchCalendarStatus(
                        widget.courseId,
                        updated.id,
                        status: savedStatus,
                        updatedAt: savedAt,
                      )
                : widget.repository.saveSession(widget.courseId, updated);
            if (queuedOffline) {
              unawaited(
                widget.logger.logEvent(
                  'android_offline_calendar_status_queued',
                  parameters: {
                    'operation': 'calendar_exception',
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
                    context: 'android_offline_calendar_status_delivery',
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
          _sessions = _sorted([
            for (final item in _sessions)
              if (item.id != updated.id) item,
            updated,
          ]);
        });
        if (queuedOffline) {
          _message(
            'Salvo no aparelho. A sincronização continuará automaticamente.',
          );
        }
      }
    } catch (_) {
      if (mounted) _message('Não foi possível alterar a sessão.');
    } finally {
      if (mounted) setState(() => _savingId = null);
    }
  }

  Future<void> _openMakeupEditor() => showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _MakeupSessionDialog(
      onSave: _addMakeup,
      initialDate: tz.TZDateTime.from(widget.now(), widget.location),
      pickDate: widget.pickDate,
      pickTime: widget.pickTime,
    ),
  );

  Future<void> _editAssessment(SessionRecord session) async {
    final local = tz.TZDateTime.from(session.startsAt, widget.location);
    final title = await showDialog<String?>(
      context: context,
      builder: (_) => _AssessmentDialog(
        initialTitle: session.assessmentTitle,
        courseName: widget.courseName,
        dateLabel: '${_date(local)} • ${_time(local)}',
      ),
    );
    if (title == null || !mounted) return;
    setState(() => _savingId = session.id);
    try {
      final updated = _copySession(
        session,
        calendarStatus: session.calendarStatus,
        assessmentTitle: title.isEmpty ? null : title,
        updatedAt: widget.now().toUtc(),
      );
      await runAuditedOperation<void>(
        logger: widget.logger,
        operation: AuditedOperation.assessmentUpdate,
        action: () => widget.repository.saveSession(widget.courseId, updated),
      );
      if (mounted) {
        setState(() {
          _sessions = _sorted([
            for (final item in _sessions)
              if (item.id != updated.id) item,
            updated,
          ]);
        });
      }
    } catch (_) {
      if (mounted) _message('Não foi possível salvar a avaliação.');
    } finally {
      if (mounted) setState(() => _savingId = null);
    }
  }

  Future<String?> _addMakeup(_MakeupInput input) async {
    final timestamp = widget.now().toUtc();
    final startsAt = tz.TZDateTime(
      widget.location,
      input.date.year,
      input.date.month,
      input.date.day,
      input.startMinutes ~/ 60,
      input.startMinutes % 60,
    );
    if (startsAt.isBefore(tz.TZDateTime.from(widget.now(), widget.location))) {
      return 'A reposição precisa estar no futuro.';
    }
    final endsAt = startsAt
        .add(Duration(minutes: input.lessonCount.value * 50))
        .toUtc();
    final conflict =
        _overlapConflict(startsAt.toUtc(), endsAt) ??
        await _otherCourseConflict(startsAt.toUtc(), endsAt);
    if (conflict != null) {
      return conflict;
    }
    final session = SessionRecord(
      id: widget.idGenerator(),
      startsAt: startsAt.toUtc(),
      endsAt: endsAt,
      lessonCount: input.lessonCount,
      callCount: input.callCount,
      calendarStatus: SessionCalendarStatus.makeup,
      createdAt: timestamp,
      updatedAt: timestamp,
    );
    try {
      await runAuditedOperation<void>(
        logger: widget.logger,
        operation: AuditedOperation.calendarException,
        action: () => widget.repository.saveSession(widget.courseId, session),
      );
      if (mounted) {
        setState(() => _sessions = _sorted([..._sessions, session]));
      }
      return null;
    } catch (_) {
      return 'Não foi possível adicionar a reposição.';
    }
  }

  SessionRecord? _nextSession() {
    final nowUtc = widget.now().toUtc();
    for (final session in _sessions) {
      if (!session.startsAt.isBefore(nowUtc)) return session;
    }
    return _sessions.isEmpty ? null : _sessions.last;
  }

  SessionRecord? _initialTarget() {
    final id = widget.initialSessionId;
    return _sessions.where((s) => s.id == id).firstOrNull ?? _nextSession();
  }

  void _jumpToNextSession() => _scrollTo(_nextSession(), animate: true);

  void _scrollTo(SessionRecord? target, {required bool animate}) {
    if (target == null || !mounted || !_scrollController.hasClients) return;
    final index = _sessions.indexWhere((s) => s.id == target.id);
    final offset = (index * _itemExtent).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    if (animate) {
      _scrollController.animateTo(
        offset,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    } else {
      _scrollController.jumpTo(offset);
    }
  }

  String? _overlapConflict(DateTime startsAt, DateTime endsAt) {
    final existing = _firstOverlap(_sessions, startsAt, endsAt);
    if (existing == null) return null;
    final local = tz.TZDateTime.from(existing.startsAt, widget.location);
    return 'Conflita com ${_statusLabel(existing.calendarStatus).toLowerCase()} '
        'de ${_date(local)} às ${_time(local)}.';
  }

  /// Classes of other disciplines happen at the same physical time, so a
  /// makeup session cannot overlap them either. Unknown state blocks saving.
  Future<String?> _otherCourseConflict(
    DateTime startsAt,
    DateTime endsAt,
  ) async {
    for (final course in widget.otherCourses) {
      if (course.modality == CourseModality.online) continue;
      final List<SessionRecord> sessions;
      try {
        sessions = await widget.repository.listSessions(course.id);
      } catch (_) {
        return 'Não foi possível conferir as aulas das outras disciplinas. '
            'Tente novamente.';
      }
      final existing = _firstOverlap(sessions, startsAt, endsAt);
      if (existing != null) {
        final local = tz.TZDateTime.from(existing.startsAt, widget.location);
        return 'Conflita com aula de ${course.displayName} '
            'em ${_date(local)} às ${_time(local)}.';
      }
    }
    return null;
  }

  void _message(String value) {
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(value)));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: widget.courseName == null
          ? const Text('Aulas e reposições')
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Aulas e reposições'),
                Text(
                  widget.courseName!,
                  key: const Key('calendar-exceptions-course'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
      actions: [
        IconButton(
          key: const Key('jump-to-next-session'),
          tooltip: 'Ir para a próxima aula',
          onPressed: _jumpToNextSession,
          icon: const Icon(Icons.today_outlined),
        ),
        IconButton(
          tooltip: 'Entenda os tipos de aula',
          onPressed: _showHelp,
          icon: const Icon(Icons.help_outline),
        ),
      ],
    ),
    floatingActionButton: FloatingActionButton.extended(
      key: const Key('add-makeup-session'),
      onPressed: _openMakeupEditor,
      icon: const Icon(Icons.add),
      label: const Text('Adicionar reposição'),
    ),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 24, 20, 96),
            child: _content(),
          ),
        ),
      ),
    ),
  );

  Widget _content() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_loadFailed) {
      return Center(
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
      );
    }
    if (_sessions.isEmpty) {
      return const AppEmptyState(
        icon: Icons.event_outlined,
        title: 'Nenhuma aula cadastrada',
        message: 'Configure sua grade para organizar aulas e reposições.',
      );
    }
    return ListView(
      controller: _scrollController,
      itemExtent: _itemExtent,
      children: [
        for (var i = 0; i < _sessions.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _sessionCard(_sessions[i]),
          ),
      ],
    );
  }

  Widget _sessionCard(SessionRecord session) {
    final local = tz.TZDateTime.from(session.startsAt, widget.location);
    final date = _date(local);
    return Card(
      elevation: 0,
      child: ListTile(
        title: Text('$date • ${_time(local)}'),
        subtitle: Text(
          [
            _statusLabel(session.calendarStatus),
            if (widget.tracksAttendance)
              ?_attendanceLabel(session, widget.now()),
            if (session.assessmentTitle != null)
              'Avaliação: ${session.assessmentTitle}',
          ].join(' • '),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: _savingId == session.id
            ? const SizedBox.square(
                dimension: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Editar avaliação de $date',
                    onPressed: () => _editAssessment(session),
                    icon: Icon(
                      session.assessmentTitle == null
                          ? Icons.assignment_outlined
                          : Icons.assignment,
                    ),
                  ),
                  PopupMenuButton<SessionCalendarStatus>(
                    tooltip: 'Alterar sessão de $date',
                    onSelected: (status) => _changeStatus(session, status),
                    itemBuilder: (_) => switch (session.calendarStatus) {
                      SessionCalendarStatus.scheduled => const [
                        PopupMenuItem(
                          value: SessionCalendarStatus.cancelled,
                          child: Text('Cancelada/feriado'),
                        ),
                        PopupMenuItem(
                          value: SessionCalendarStatus.noCall,
                          child: Text('Aula sem chamada'),
                        ),
                      ],
                      SessionCalendarStatus.makeup => const [
                        PopupMenuItem(
                          value: SessionCalendarStatus.cancelled,
                          child: Text('Cancelada/feriado'),
                        ),
                        PopupMenuItem(
                          value: SessionCalendarStatus.noCall,
                          child: Text('Aula sem chamada'),
                        ),
                      ],
                      _ => const [
                        PopupMenuItem(
                          value: SessionCalendarStatus.scheduled,
                          child: Text('Restaurar aula'),
                        ),
                      ],
                    },
                  ),
                ],
              ),
      ),
    );
  }

  Future<void> _showHelp() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Como as aulas entram no cálculo'),
      content: const Text(
        'Aulas programadas e reposições entram no total de aulas e no cálculo '
        'de faltas.\n\nCancelada/feriado indica que a aula não aconteceu. '
        'Aula sem chamada indica que a aula aconteceu e vale como presença '
        'garantida: ela continua aparecendo na agenda e não conta falta. '
        'Cancelada/feriado não entra no cálculo.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Entendi'),
        ),
      ],
    ),
  );
}

class _AssessmentDialog extends StatefulWidget {
  const _AssessmentDialog({this.initialTitle, this.courseName, this.dateLabel});

  final String? initialTitle;
  final String? courseName;
  final String? dateLabel;

  @override
  State<_AssessmentDialog> createState() => _AssessmentDialogState();
}

class _AssessmentDialogState extends State<_AssessmentDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Atividade avaliativa'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.courseName != null && widget.dateLabel != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              '${widget.courseName} • ${widget.dateLabel}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        TextField(
          key: const Key('assessment-title'),
          controller: _controller,
          autofocus: true,
          maxLength: 120,
          decoration: const InputDecoration(
            labelText: 'Título',
            hintText: 'Ex.: Prova 1, seminário ou entrega',
            helperText: 'Deixe vazio para remover a avaliação.',
          ),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancelar'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
        child: const Text('Salvar'),
      ),
    ],
  );
}

final class _MakeupInput {
  const _MakeupInput({
    required this.date,
    required this.startMinutes,
    required this.lessonCount,
    required this.callCount,
  });

  final DateTime date;
  final int startMinutes;
  final QuantidadeAulas lessonCount;
  final NumeroChamadas callCount;
}

class _MakeupSessionDialog extends StatefulWidget {
  const _MakeupSessionDialog({
    required this.onSave,
    required this.initialDate,
    required this.pickDate,
    required this.pickTime,
  });

  final Future<String?> Function(_MakeupInput input) onSave;
  final DateTime initialDate;
  final MakeupDatePicker pickDate;
  final MakeupTimePicker pickTime;

  @override
  State<_MakeupSessionDialog> createState() => _MakeupSessionDialogState();
}

class _MakeupSessionDialogState extends State<_MakeupSessionDialog> {
  final _formKey = GlobalKey<FormState>();
  final _dateController = TextEditingController();
  final _startController = TextEditingController();
  DateTime? _day;
  TimeOfDay? _start;
  QuantidadeAulas _lessons = QuantidadeAulas.two;
  NumeroChamadas _calls = NumeroChamadas.one;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _dateController.dispose();
    _startController.dispose();
    super.dispose();
  }

  // CW22: date and time come only from the pickers; nothing is typed.
  Future<void> _pickDate() async {
    final initial = widget.initialDate;
    final picked = await widget.pickDate(
      context,
      _day ?? DateTime(initial.year, initial.month, initial.day),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _day = DateTime(picked.year, picked.month, picked.day);
      _dateController.text = _date(_day!);
    });
    _formKey.currentState!.validate();
  }

  Future<void> _pickTime() async {
    final picked = await widget.pickTime(
      context,
      _start ?? const TimeOfDay(hour: 8, minute: 0),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _start = picked;
      _startController.text =
          '${picked.hour.toString().padLeft(2, '0')}:'
          '${picked.minute.toString().padLeft(2, '0')}';
    });
    _formKey.currentState!.validate();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await widget.onSave(
      _MakeupInput(
        date: _day!,
        startMinutes: _start!.hour * 60 + _start!.minute,
        lessonCount: _lessons,
        callCount: _calls,
      ),
    );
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

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Nova reposição'),
    content: SizedBox(
      width: 460,
      child: Form(
        key: _formKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                key: const Key('makeup-date'),
                controller: _dateController,
                enabled: !_saving,
                readOnly: true,
                onTap: _pickDate,
                decoration: InputDecoration(
                  labelText: 'Data',
                  hintText: 'Toque para escolher',
                  suffixIcon: IconButton(
                    key: const Key('makeup-date-picker'),
                    tooltip: 'Escolher data no calendário',
                    onPressed: _saving ? null : _pickDate,
                    icon: const Icon(Icons.calendar_month),
                  ),
                ),
                validator: (_) => _day == null ? 'Escolha a data.' : null,
              ),
              const SizedBox(height: 16),
              TextFormField(
                key: const Key('makeup-start'),
                controller: _startController,
                enabled: !_saving,
                readOnly: true,
                onTap: _pickTime,
                decoration: InputDecoration(
                  labelText: 'Horário de início',
                  hintText: 'Toque para escolher',
                  suffixIcon: IconButton(
                    key: const Key('makeup-start-picker'),
                    tooltip: 'Escolher horário',
                    onPressed: _saving ? null : _pickTime,
                    icon: const Icon(Icons.schedule),
                  ),
                ),
                validator: (_) =>
                    _start == null ? 'Escolha o horário de início.' : null,
              ),
              const SizedBox(height: 16),
              DropdownButtonFormField<QuantidadeAulas>(
                key: const Key('makeup-lessons'),
                initialValue: _lessons,
                decoration: const InputDecoration(labelText: 'Duração'),
                items: [
                  for (final value in QuantidadeAulas.values)
                    DropdownMenuItem(
                      value: value,
                      child: Text('${value.value} aulas'),
                    ),
                ],
                onChanged: _saving
                    ? null
                    : (value) => setState(() {
                        _lessons = value!;
                        if (value == QuantidadeAulas.one) {
                          _calls = NumeroChamadas.one;
                        }
                      }),
              ),
              const SizedBox(height: 16),
              DropdownButtonFormField<NumeroChamadas>(
                key: ValueKey('makeup-calls-${_calls.value}'),
                initialValue: _calls,
                decoration: const InputDecoration(labelText: 'Chamadas'),
                items: [
                  for (final value in NumeroChamadas.values)
                    DropdownMenuItem(
                      value: value,
                      enabled:
                          !(_lessons == QuantidadeAulas.one &&
                              value == NumeroChamadas.two),
                      child: Text(
                        '${value.value} ${value.value == 1 ? 'chamada' : 'chamadas'}',
                      ),
                    ),
                ],
                onChanged: _saving
                    ? null
                    : (value) => setState(() => _calls = value!),
              ),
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
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.of(context).pop(),
        child: const Text('Cancelar'),
      ),
      FilledButton(
        onPressed: _saving ? null : _submit,
        child: const Text('Adicionar'),
      ),
    ],
  );
}

SessionRecord _copySession(
  SessionRecord source, {
  required SessionCalendarStatus calendarStatus,
  required String? assessmentTitle,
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
  assessmentTitle: assessmentTitle,
  createdAt: source.createdAt,
  updatedAt: updatedAt,
);

List<SessionRecord> _sorted(Iterable<SessionRecord> sessions) =>
    sessions.toList(growable: false)
      ..sort((left, right) => left.startsAt.compareTo(right.startsAt));

String _statusLabel(SessionCalendarStatus status) => switch (status) {
  SessionCalendarStatus.scheduled => 'Programada',
  SessionCalendarStatus.cancelled ||
  SessionCalendarStatus.holiday => 'Cancelada/feriado',
  SessionCalendarStatus.noCall => 'Aula sem chamada',
  SessionCalendarStatus.makeup => 'Reposição',
};

SessionRecord? _firstOverlap(
  Iterable<SessionRecord> sessions,
  DateTime startsAt,
  DateTime endsAt,
) {
  for (final existing in sessions) {
    if (existing.calendarStatus == SessionCalendarStatus.cancelled ||
        existing.calendarStatus == SessionCalendarStatus.holiday) {
      continue;
    }
    if (startsAt.isBefore(existing.endsAt) &&
        existing.startsAt.isBefore(endsAt)) {
      return existing;
    }
  }
  return null;
}

/// Attendance result, kept apart from the class type (CW07). Classes that
/// do not count for attendance and future classes have no result to show.
String? _attendanceLabel(SessionRecord session, DateTime now) {
  if (!session.calendarStatus.requiresAttendance) return null;
  final status = session.attendanceStatus;
  if (status == null || status == SituacaoFrequencia.pending) {
    return session.startsAt.isAfter(now) ? null : 'Frequência não informada';
  }
  final absences = session.absences ?? 0;
  final label = switch (status) {
    SituacaoFrequencia.present => 'Presente',
    SituacaoFrequencia.arrivedLate => 'Chegou atrasado',
    SituacaoFrequencia.leftEarly => 'Saiu mais cedo',
    _ => 'Ausente',
  };
  return '$label (${absences == 1 ? '1 falta' : '$absences faltas'})';
}

Future<DateTime?> _showMakeupDatePicker(
  BuildContext context,
  DateTime initial,
) => showDatePicker(
  context: context,
  initialDate: initial,
  firstDate: DateTime(initial.year - 1),
  lastDate: DateTime(initial.year + 2, 12, 31),
);

Future<TimeOfDay?> _showMakeupTimePicker(
  BuildContext context,
  TimeOfDay initial,
) => showTimePicker(context: context, initialTime: initial);

String _date(DateTime date) =>
    '${date.day.toString().padLeft(2, '0')}/'
    '${date.month.toString().padLeft(2, '0')}/${date.year}';

String _time(DateTime date) =>
    '${date.hour.toString().padLeft(2, '0')}:'
    '${date.minute.toString().padLeft(2, '0')}';

String _newExceptionId() {
  final random = Random.secure();
  return 'makeup-${DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36)}-'
      '${random.nextInt(1 << 30).toRadixString(36)}';
}
