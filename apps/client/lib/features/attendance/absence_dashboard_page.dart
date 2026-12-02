import '../../observability/app_logger.dart';
import '../../observability/audited_operation.dart';
import '../../observability/operation_diagnostics.dart';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../data/academic_records.dart';
import '../../data/academic_repositories.dart';
import '../../data/calendar_status.dart';
import '../../design/app_feedback.dart';
import '../../design/attendance_progress_bar.dart';
import '../../design/course_identity.dart';
import '../../domain/attendance.dart';

final class CourseAbsenceSummary {
  CourseAbsenceSummary._({
    required this.course,
    required this.sessions,
    required this.now,
    required this.location,
  });

  factory CourseAbsenceSummary.from(
    CourseRecord course,
    Iterable<SessionRecord> allSessions, {
    required DateTime now,
    required tz.Location location,
  }) {
    final sessions =
        allSessions
            .where(
              (session) =>
                  course.tracksAttendance && _countsAcademically(session),
            )
            .toList()
          ..sort((left, right) => left.startsAt.compareTo(right.startsAt));
    return CourseAbsenceSummary._(
      course: course,
      sessions: sessions,
      now: now,
      location: location,
    );
  }

  final CourseRecord course;
  final List<SessionRecord> sessions;
  final DateTime now;
  final tz.Location location;

  List<SessionRecord> get _countedSessions =>
      sessions.where(_countsAcademically).toList(growable: false);

  int get consumedAbsences => sessions.fold(
    0,
    (total, session) =>
        total +
        (!_countsAcademically(session) ||
                session.calendarStatus == SessionCalendarStatus.noCall
            ? 0
            : session.absences ?? 0),
  );

  int get eligibleLessons => _countedSessions.fold(
    0,
    (total, session) => total + session.lessonCount.value,
  );

  int get absenceLimit => eligibleLessons ~/ 4;

  int get remainingAbsences => max(0, absenceLimit - consumedAbsences);

  int get pendingSessions => sessions.where((session) {
    if (!_countsAcademically(session) ||
        session.calendarStatus == SessionCalendarStatus.noCall ||
        session.absences != null) {
      return false;
    }
    final localSession = tz.TZDateTime.from(session.startsAt, location);
    final localNow = tz.TZDateTime.from(now, location);
    return DateTime(
      localSession.year,
      localSession.month,
      localSession.day,
    ).isBefore(DateTime(localNow.year, localNow.month, localNow.day));
  }).length;

  int get presentLessons => _countedSessions.fold(0, (total, session) {
    final lessonCount = session.lessonCount.value;
    if (session.calendarStatus == SessionCalendarStatus.noCall) {
      return total + lessonCount;
    }
    final absences = session.absences;
    return total + (absences == null ? 0 : max(0, lessonCount - absences));
  });

  int get unresolvedLessons =>
      max(0, eligibleLessons - presentLessons - consumedAbsences);

  bool get minimumAttendanceGuaranteed =>
      eligibleLessons > 0 && presentLessons >= (eligibleLessons * .75).ceil();

  /// How many more classes the student can still miss, worded as an
  /// allowance ("Pode faltar mais 4 encontros") so it can't be mistaken for
  /// the number of classes left in the semester.
  String get remainingMeetingsLabel {
    if (!course.tracksAttendance) return 'Não se aplica';
    if (sessions.isEmpty) return _noMoreMeetings;
    final counted = _countedSessions;
    final lessonCounts = counted.map((item) => item.lessonCount.value).toSet();
    final callCounts = counted.map((item) => item.callCount.value).toSet();
    if (lessonCounts.length != 1 || callCounts.length != 1) {
      return remainingAbsences == 1
          ? 'Pode faltar mais 1 aula de 50 min'
          : 'Pode faltar mais $remainingAbsences aulas de 50 min';
    }
    final raw = remainingAbsences / lessonCounts.single;
    final usable = callCounts.single == 1
        ? raw.floorToDouble()
        : (raw * 2).floor() / 2;
    final value = usable == usable.truncateToDouble()
        ? usable.toInt().toString()
        : usable.toStringAsFixed(1).replaceFirst('.', ',');
    if (usable == 0) return _noMoreMeetings;
    return 'Pode faltar mais $value ${usable == 1 ? 'encontro' : 'encontros'}';
  }

  static const _noMoreMeetings = 'Não pode faltar mais nenhum encontro';
}

bool _countsAcademically(SessionRecord session) =>
    session.calendarStatus.requiresAttendance ||
    session.calendarStatus == SessionCalendarStatus.noCall;

class AbsenceDashboardPage extends StatefulWidget {
  const AbsenceDashboardPage({
    required this.courses,
    required this.repository,
    required this.location,
    required this.now,
    this.initialSessionsByCourse,
    this.onOpenCourse,
    this.logger,
    super.key,
  });

  final Future<void> Function(CourseRecord)? onOpenCourse;
  final AppLogger? logger;
  final List<CourseRecord> courses;
  final SessionRepository repository;
  final tz.Location location;
  final DateTime Function() now;
  final Map<String, List<SessionRecord>>? initialSessionsByCourse;

  @override
  State<AbsenceDashboardPage> createState() => _AbsenceDashboardPageState();
}

class _AbsenceDashboardPageState extends State<AbsenceDashboardPage> {
  List<CourseAbsenceSummary> _summaries = const [];
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _event(String name, Map<String, Object> fields) {
    final logger = widget.logger;
    if (logger != null) {
      emitOperationalEvent(logger, name, {
        'screen': 'absence_dashboard',
        'operation_id': newCorrelationId('absence_dashboard'),
        ...fields,
      });
    }
  }

  Future<void> _open(CourseRecord course) async {
    final operationId = newCorrelationId('absence_navigation');
    _event('absence_course_open_started', {
      'course_id': course.id,
      'course_code': course.code,
      'operation_id': operationId,
    });
    try {
      await widget.onOpenCourse!(course);
      _event('absence_course_open_finished', {
        'course_id': course.id,
        'operation_id': operationId,
        'applied_to_view': mounted,
      });
    } catch (error, stack) {
      final logger = widget.logger;
      if (logger != null) {
        recordOperationalFailure(logger, error, stack, 'absence_course_open', {
          'course_id': course.id,
          'operation_id': operationId,
        }, failureCode: 'absence_navigation_failed');
      }
    }
  }

  Future<void> _load() async {
    final watch = Stopwatch()..start();
    final operationId = newCorrelationId('absence_read');
    _event('absence_overview_read_started', {'operation_id': operationId});
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final initial = widget.initialSessionsByCourse;
      final summaries = initial != null
          ? [
              for (final course in widget.courses)
                CourseAbsenceSummary.from(
                  course,
                  initial[course.id] ?? const [],
                  now: widget.now(),
                  location: widget.location,
                ),
            ]
          : await Future.wait([
              for (final course in widget.courses)
                widget.repository
                    .listSessions(course.id)
                    .then(
                      (sessions) => CourseAbsenceSummary.from(
                        course,
                        sessions,
                        now: widget.now(),
                        location: widget.location,
                      ),
                    ),
            ]);
      summaries.sort(compareAbsencePriority);
      _event('absence_overview_read_succeeded', {
        'operation_id': operationId,
        'item_count': summaries.length,
        'duration_ms': watch.elapsedMilliseconds,
        'applied_to_view': mounted,
      });
      if (mounted) setState(() => _summaries = summaries);
    } catch (error, stack) {
      final logger = widget.logger;
      if (logger != null) {
        recordOperationalFailure(
          logger,
          error,
          stack,
          'absence_overview_read',
          {
            'duration_ms': watch.elapsedMilliseconds,
            'operation_id': operationId,
          },
          failureCode: 'absence_overview_read_failed',
        );
      }
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Faltas restantes')),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: Padding(padding: const EdgeInsets.all(20), child: _content()),
        ),
      ),
    ),
  );

  Widget _content() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_failed) {
      return _MessageState(
        icon: Icons.cloud_off_outlined,
        title: 'Não foi possível calcular suas faltas.',
        actionLabel: 'Tentar novamente',
        onAction: _load,
      );
    }
    if (_summaries.isEmpty) {
      return const _MessageState(
        icon: Icons.menu_book_outlined,
        title: 'Nenhuma disciplina cadastrada',
        description:
            'Adicione as matérias deste período na aba Início para acompanhar suas faltas.',
      );
    }
    return SingleChildScrollView(
      key: const Key('absence-overview-list'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _GlobalSnapshot(summaries: _summaries),
          const SizedBox(height: 24),
          Text('Por disciplina', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 6),
          Text(
            'O limite corresponde a 25% das aulas sujeitas a chamada.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          for (var index = 0; index < _summaries.length; index++) ...[
            if (index > 0) const SizedBox(height: 8),
            _SummaryCard(
              summary: _summaries[index],
              location: widget.location,
              onOpen: widget.onOpenCourse == null
                  ? null
                  : () => _open(_summaries[index].course),
            ),
          ],
        ],
      ),
    );
  }
}

class _GlobalSnapshot extends StatelessWidget {
  const _GlobalSnapshot({required this.summaries});

  final List<CourseAbsenceSummary> summaries;

  @override
  Widget build(BuildContext context) {
    final pending = summaries.fold<int>(
      0,
      (total, summary) => total + summary.pendingSessions,
    );
    final atLimit = summaries
        .where(
          (summary) =>
              summary.eligibleLessons > 0 && summary.remainingAbsences == 0,
        )
        .length;
    return Card(
      key: const Key('global-absence-snapshot'),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final courseLabel = summaries.length == 1
              ? 'disciplina acompanhada'
              : 'disciplinas acompanhadas';
          final counters = [
            if (pending > 0)
              _SnapshotValue(value: '$pending', label: 'registros pendentes'),
            if (atLimit > 0)
              _SnapshotValue(value: '$atLimit', label: 'no limite de faltas'),
          ];
          if (constraints.maxWidth < 520) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                counters.isEmpty
                    ? '${summaries.length} $courseLabel · tudo em dia'
                    : '${summaries.length} $courseLabel · ${counters.map((c) => '${c.value} ${c.label}').join(' · ')}',
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            );
          }
          return Padding(
            padding: const EdgeInsets.all(20),
            child: Wrap(
              spacing: 28,
              runSpacing: 16,
              children: [
                _SnapshotValue(
                  value: '${summaries.length}',
                  label: courseLabel,
                ),
                ...counters,
                if (counters.isEmpty)
                  _SnapshotValue(value: 'Tudo em dia', label: 'neste momento'),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _SnapshotValue extends StatelessWidget {
  const _SnapshotValue({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    label: '$value $label',
    child: ExcludeSemantics(
      child: SizedBox(
        width: 180,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value, style: Theme.of(context).textTheme.headlineMedium),
            const SizedBox(height: 2),
            Text(label, style: Theme.of(context).textTheme.bodyMedium),
          ],
        ),
      ),
    ),
  );
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({
    required this.summary,
    required this.location,
    this.onOpen,
  });
  final VoidCallback? onOpen;

  final CourseAbsenceSummary summary;
  final tz.Location location;

  @override
  Widget build(BuildContext context) {
    final course = summary.course;
    if (!course.tracksAttendance) {
      return Card(
        child: ListTile(
          onTap: onOpen,
          leading: CourseMark(code: course.code, size: 40),
          title: Text(course.displayName),
          subtitle: Text('${course.policyLabel} • Frequência: não se aplica'),
        ),
      );
    }
    return Card(
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        title: Row(
          children: [
            CourseMark(
              key: Key('absence-course-mark-${course.id}'),
              code: course.code,
              size: 36,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    course.displayName,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Text(
                    course.code,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 8),
            Text(
              '${summary.consumedAbsences} de ${countLabel(summary.absenceLimit, 'falta usada', 'faltas usadas')}'
              ' • ${_pendingLabel(summary.pendingSessions)}',
            ),
            const SizedBox(height: 10),
            _RemainingBadge(label: summary.remainingMeetingsLabel),
            const SizedBox(height: 12),
            _AttendanceBar(summary: summary),
          ],
        ),
        children: [
          if (course.nickname != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Text(
                course.name,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (onOpen != null)
            TextButton(
              onPressed: onOpen,
              child: const Text('Abrir disciplina'),
            ),
          if (summary.sessions.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 4, 20, 20),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Nenhuma aula contabilizada ainda'),
              ),
            )
          else
            for (final session in summary.sessions)
              _SessionImpactTile(session: session, location: location),
        ],
      ),
    );
  }
}

class _RemainingBadge extends StatelessWidget {
  const _RemainingBadge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Text(
    label,
    style: Theme.of(context).textTheme.labelLarge?.copyWith(
      color: Theme.of(context).colorScheme.primary,
      fontWeight: FontWeight.w700,
    ),
  );
}

class _AttendanceBar extends StatelessWidget {
  const _AttendanceBar({required this.summary});

  final CourseAbsenceSummary summary;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label:
          '${countLabel(summary.presentLessons, 'presença', 'presenças')}, '
          '${countLabel(summary.consumedAbsences, 'falta', 'faltas')} e '
          '${countLabel(summary.unresolvedLessons, 'aula ainda não definida', 'aulas ainda não definidas')}; '
          'marco de frequência mínima em 75%',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AttendanceProgressBar(
            present: summary.presentLessons,
            unresolved: summary.unresolvedLessons,
            absent: summary.consumedAbsences,
            barKey: ValueKey('attendance-bar-${summary.course.id}'),
            markerKey: ValueKey('attendance-limit-marker-${summary.course.id}'),
          ),
          const SizedBox(height: 4),
          Text(
            summary.minimumAttendanceGuaranteed
                ? 'Frequência mínima garantida'
                : 'Marco de frequência mínima: 75%',
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ],
      ),
    );
  }
}

class _SessionImpactTile extends StatelessWidget {
  const _SessionImpactTile({required this.session, required this.location});

  final SessionRecord session;
  final tz.Location location;

  @override
  Widget build(BuildContext context) {
    final localDate = tz.TZDateTime.from(session.startsAt, location);
    final absences = session.absences;
    return ListTile(
      dense: true,
      title: Text(
        '${_date(localDate)} • '
        '${session.calendarStatus == SessionCalendarStatus.noCall ? 'Presença garantida' : _statusName(session.attendanceStatus)}',
      ),
      subtitle: Text(
        session.calendarStatus == SessionCalendarStatus.noCall
            ? 'Aula realizada sem chamada • 0 faltas'
            : absences == null
            ? 'Faltar nesta aula conta ${_absenceLabel(session.lessonCount.value)}'
            : '${_registeredLabel(absences)} • máximo de '
                  '${_absenceLabel(session.lessonCount.value)} nesta sessão',
      ),
    );
  }
}

class _MessageState extends StatelessWidget {
  const _MessageState({
    required this.icon,
    required this.title,
    this.description,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String? description;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 30, color: scheme.onSurfaceVariant),
          const SizedBox(height: 16),
          Text(
            title,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (description case final description?) ...[
            const SizedBox(height: 6),
            Text(
              description,
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
          if (actionLabel case final actionLabel?) ...[
            const SizedBox(height: 16),
            OutlinedButton(onPressed: onAction, child: Text(actionLabel)),
          ],
        ],
      ),
    );
  }
}

String _pendingLabel(int count) => switch (count) {
  0 => 'nenhuma pendência anterior',
  1 => '1 sessão anterior pendente',
  _ => '$count sessões anteriores pendentes',
};

String _registeredLabel(int count) =>
    count == 1 ? '1 falta registrada' : '$count faltas registradas';

String _absenceLabel(int count) => count == 1 ? '1 falta' : '$count faltas';

String _date(DateTime value) =>
    '${value.day.toString().padLeft(2, '0')}/'
    '${value.month.toString().padLeft(2, '0')}/${value.year}';

String _statusName(SituacaoFrequencia? status) => switch (status) {
  SituacaoFrequencia.present => 'Presente',
  SituacaoFrequencia.arrivedLate => 'Chegou atrasado',
  SituacaoFrequencia.leftEarly => 'Saiu mais cedo',
  SituacaoFrequencia.absent => 'Ausente',
  SituacaoFrequencia.pending || null => 'Sem registro',
};

int compareAbsencePriority(
  CourseAbsenceSummary left,
  CourseAbsenceSummary right,
) {
  int rank(CourseAbsenceSummary value) =>
      !value.course.tracksAttendance || value.eligibleLessons == 0
      ? 3
      : value.consumedAbsences > value.absenceLimit
      ? 0
      : value.remainingAbsences == 0
      ? 1
      : 2;
  var result = rank(left).compareTo(rank(right));
  if (result != 0) return result;
  result = left.remainingAbsences.compareTo(right.remainingAbsences);
  if (result != 0) return result;
  result = right.pendingSessions.compareTo(left.pendingSessions);
  return result != 0 ? result : left.course.code.compareTo(right.course.code);
}
