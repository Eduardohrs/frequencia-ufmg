import 'dart:async';

import 'package:flutter/material.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../backend/python_backend_transport.dart';
import '../../data/academic_agenda.dart';
import '../../data/academic_records.dart';
import '../../data/calendar_status.dart';
import '../../data/failure_reason.dart';
import '../../data/moodle_inbox_snapshot.dart';
import '../../data/ufmg_mail.dart';
import '../../design/app_feedback.dart';
import '../../design/adaptive_app_shell.dart';
import '../../observability/app_logger.dart';
import '../ufmg/academic_sync_feedback.dart';
import 'moodle_inbox_page.dart';
import 'ufmg_mail_page.dart';
import 'pending_material_failures.dart';

typedef PendingAttendanceItem = ({CourseRecord course, SessionRecord session});
typedef PendingDateItem = ({CourseRecord course, AgendaEntry entry});

/// Pending classes of one discipline, newest first.
typedef PendingAttendanceGroup = ({
  CourseRecord course,
  List<PendingAttendanceItem> items,
});

/// Disciplines summarized before "Ver todas" expands every pending class.
const pendingAttendanceGroupLimit = 5;

/// One group per discipline, the one with the most recent pending class
/// first. [items] must already be sorted newest first.
List<PendingAttendanceGroup> groupPendingAttendance(
  List<PendingAttendanceItem> items,
) {
  final groups = <String, PendingAttendanceGroup>{};
  for (final item in items) {
    (groups[item.course.id] ??= (
      course: item.course,
      items: [],
    )).items.add(item);
  }
  return groups.values.toList();
}

/// Fresh academic snapshot for Avisos. Null fields keep the values already
/// shown; sessions of courses in [failedCourseIds] keep their last data.
final class PendingSessionLoadResult {
  const PendingSessionLoadResult({
    required this.sessionsByCourse,
    this.failedCourseIds = const {},
    this.courses,
    this.datesByCourse,
    this.unavailableDateCourses,
    this.syncIssues,
    this.isLocalCopy,
  });

  final Map<String, List<SessionRecord>> sessionsByCourse;
  final Set<String> failedCourseIds;
  final List<CourseRecord>? courses;
  final Map<String, List<PythonMoodleDate>>? datesByCourse;
  final Set<String>? unavailableDateCourses;
  final List<AcademicSyncIssue>? syncIssues;
  final bool? isLocalCopy;
}

/// Notifications and unresolved work derived from the saved academic snapshot.
/// Opening this screen never starts another Moodle synchronization.
class PendingCenterPage extends StatefulWidget {
  const PendingCenterPage({
    required this.courses,
    required this.sessionsByCourse,
    required this.datesByCourse,
    required this.now,
    required this.logger,
    required this.onOpenAttendance,
    required this.onOpenDate,
    required this.onOpenCalendar,
    required this.onOpenSyncIssue,
    required this.onReviewSchedules,
    this.loadSessions,
    this.loadSessionsOnOpen = false,
    this.scheduleGateway,
    this.syncIssues = const [],
    this.unavailableDateCourses = const {},
    this.isLocalCopy = false,
    this.loadMaterialFailures,
    this.onOpenMaterials,
    this.moodleInboxRepository,
    this.ufmgMailReader,
    super.key,
  });

  final List<CourseRecord> courses;
  final Map<String, List<SessionRecord>> sessionsByCourse;
  final Map<String, List<PythonMoodleDate>> datesByCourse;
  final DateTime Function() now;
  final AppLogger logger;
  final BackendSchedulePendencyGateway? scheduleGateway;
  final List<AcademicSyncIssue> syncIssues;
  final Set<String> unavailableDateCourses;
  final bool isLocalCopy;
  final Future<void> Function(CourseRecord course, SessionRecord session)
  onOpenAttendance;
  final Future<void> Function(CourseRecord course, AgendaEntry entry)
  onOpenDate;
  final Future<void> Function() onOpenCalendar;
  final Future<void> Function() onOpenSyncIssue;
  final Future<void> Function(String? pendencyId) onReviewSchedules;
  final Future<PendingSessionLoadResult> Function()? loadSessions;
  final bool loadSessionsOnOpen;

  /// Device-only failed files; read on open and after every resolution.
  final Future<List<PendingMaterialFailure>> Function()? loadMaterialFailures;

  /// Opens the materials of a discipline (null: files without one), retrying
  /// all of its failed files once when [retry] is set.
  final Future<void> Function(String? courseId, {required bool retry})?
  onOpenMaterials;

  /// Saved Moodle direct messages; `null` hides the "Mensagens do Moodle"
  /// entry entirely.
  final MoodleInboxRepository? moodleInboxRepository;

  /// The UFMG inbox; `null` hides the "E-mail UFMG" entry.
  final UfmgMailReader? ufmgMailReader;

  @override
  State<PendingCenterPage> createState() => _PendingCenterPageState();
}

class _PendingCenterPageState extends State<PendingCenterPage> {
  List<PythonSchedulePendency> _schedulePendencies = const [];
  late List<CourseRecord> _courses = widget.courses;
  late Map<String, List<PythonMoodleDate>> _datesByCourse =
      widget.datesByCourse;
  late Set<String> _unavailableDateCourses = widget.unavailableDateCourses;
  late List<AcademicSyncIssue> _syncIssues = widget.syncIssues;
  late bool _isLocalCopy = widget.isLocalCopy;
  late Map<String, List<SessionRecord>> _sessionsByCourse = {
    for (final entry in widget.sessionsByCourse.entries)
      entry.key: List<SessionRecord>.of(entry.value),
  };
  List<PendingMaterialFailure> _materialFailures = const [];
  bool _loadingSchedules = false;
  bool _scheduleLoadFailed = false;
  bool _loadingSessions = false;
  bool _sessionsLoadFailed = false;
  Set<String> _failedSessionCourses = const {};
  late bool _sessionsLoaded = !widget.loadSessionsOnOpen;
  MoodleInboxSnapshot? _inbox;
  UfmgMailResult? _mail;
  bool _inboxLoaded = false;
  bool _showAllAttendance = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadInbox());
    unawaited(_loadMail());
    unawaited(_loadSchedules());
    unawaited(_loadMaterialFailures());
    if (widget.loadSessionsOnOpen) unawaited(_refreshSessions());
  }

  Future<void> _loadMaterialFailures() async {
    final load = widget.loadMaterialFailures;
    if (load == null) return;
    try {
      final failures = await load();
      if (mounted) setState(() => _materialFailures = failures);
    } catch (error, stack) {
      unawaited(
        widget.logger
            .recordError(error, stack, context: 'pending_center_materials')
            .catchError((_) => null),
      );
    }
  }

  Future<void> _loadInbox() async {
    final repository = widget.moodleInboxRepository;
    if (repository == null) return;
    try {
      final inbox = await repository.readInbox();
      if (mounted) {
        setState(() {
          _inbox = inbox;
          _inboxLoaded = true;
        });
      }
    } catch (_) {
      // The repository already logged the failure and had no saved copy:
      // the entry stays without a count.
    }
  }

  Future<void> _loadMail() async {
    final reader = widget.ufmgMailReader;
    if (reader == null) return;
    final mail = await reader.readInbox();
    if (mounted) setState(() => _mail = mail);
  }

  Future<void> _openMail(UfmgMailReader reader) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        settings: const RouteSettings(name: 'ufmg_mail'),
        builder: (_) => UfmgMailPage(reader: reader),
      ),
    );
    if (mounted) await _loadMail();
  }

  int get _unreadMail => switch (_mail) {
    UfmgMailLoaded(:final mailbox) => mailbox.unreadCount,
    _ => 0,
  };

  String _mailDescription() => switch (_mail) {
    null => 'Caixa de entrada da UFMG',
    UfmgMailFailed(:final problem) => switch (problem) {
      UfmgMailProblem.notConnected => 'Conecte a conta UFMG',
      UfmgMailProblem.unavailable => 'Indisponível agora',
    },
    UfmgMailLoaded(:final mailbox) => switch (mailbox.unreadCount) {
      0 => 'Nenhum e-mail não lido',
      1 => '1 e-mail não lido',
      final count => '$count e-mails não lidos',
    },
  };

  Future<void> _openInbox(MoodleInboxRepository repository) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        settings: const RouteSettings(name: 'moodle_inbox'),
        builder: (_) => MoodleInboxPage(repository: repository),
      ),
    );
    if (mounted) await _loadInbox();
  }

  String _inboxDescription() {
    final inbox = _inbox;
    if (!_inboxLoaded) return 'Conversas do Moodle';
    if (inbox == null) return 'Aparecem após a próxima sincronização';
    return switch (inbox.unreadCount) {
      0 => 'Nenhuma mensagem não lida',
      1 => '1 mensagem não lida',
      final count => '$count mensagens não lidas',
    };
  }

  Future<void> _openMaterials(String? courseId, {required bool retry}) async {
    await widget.onOpenMaterials!(courseId, retry: retry);
    if (mounted) await _loadMaterialFailures();
  }

  /// One entry per discipline: the batch, not each file, is the pending item.
  List<({String? courseId, List<PendingMaterialFailure> files})>
  _materialGroups() {
    final groups = <String?, List<PendingMaterialFailure>>{};
    for (final failure in _materialFailures) {
      final known = _courses.any((course) => course.id == failure.courseId);
      (groups[known ? failure.courseId : null] ??= []).add(failure);
    }
    return [
      for (final entry in groups.entries)
        (courseId: entry.key, files: entry.value),
    ];
  }

  String _materialGroupTitle(String? courseId) =>
      _courses
          .where((course) => course.id == courseId)
          .firstOrNull
          ?.displayName ??
      'Outros materiais';

  String _materialGroupDescription(List<PendingMaterialFailure> files) {
    final reasons = {for (final file in files) failureReasonForCode(file.code)};
    final count = files.length == 1
        ? '1 arquivo não baixado'
        : '${files.length} arquivos não baixados';
    final next = reasons.contains(FailureReason.authentication)
        ? 'Reconecte a conta UFMG.'
        : reasons.contains(FailureReason.network)
        ? 'Sem conexão. Tente novamente quando estiver online.'
        : reasons.length == 1 && reasons.contains(FailureReason.absent)
        ? (files.length == 1
              ? 'Não está mais no Moodle.'
              : 'Não estão mais no Moodle.')
        : 'Tente novamente.';
    return '$count · $next';
  }

  Future<void> _refreshSessions() async {
    final load = widget.loadSessions;
    if (load == null || !mounted) return;
    setState(() {
      _loadingSessions = true;
      _sessionsLoadFailed = false;
    });
    try {
      final snapshot = await load();
      if (mounted) {
        setState(() {
          final courses = snapshot.courses ?? _courses;
          final courseIds = {for (final course in courses) course.id};
          _courses = courses;
          // Keep the last data of courses whose read failed this time.
          _sessionsByCourse = {
            for (final entry in _sessionsByCourse.entries)
              if (courseIds.contains(entry.key)) entry.key: entry.value,
            ...snapshot.sessionsByCourse,
          };
          _datesByCourse = snapshot.datesByCourse ?? _datesByCourse;
          _unavailableDateCourses =
              snapshot.unavailableDateCourses ?? _unavailableDateCourses;
          _syncIssues = snapshot.syncIssues ?? _syncIssues;
          _isLocalCopy = snapshot.isLocalCopy ?? _isLocalCopy;
          _failedSessionCourses = snapshot.failedCourseIds;
          _sessionsLoadFailed = _failedSessionCourses.isNotEmpty;
          _sessionsLoaded = true;
          _loadingSessions = false;
        });
      }
    } catch (error, stack) {
      unawaited(
        widget.logger
            .recordError(error, stack, context: 'pending_center_sessions')
            .catchError((_) => null),
      );
      if (mounted) {
        setState(() {
          _sessionsLoadFailed = true;
          _failedSessionCourses = {for (final course in _courses) course.id};
          _sessionsLoaded = true;
          _loadingSessions = false;
        });
      }
    }
  }

  Future<void> _loadSchedules() async {
    final gateway = widget.scheduleGateway;
    if (gateway == null || !mounted) return;
    setState(() {
      _loadingSchedules = true;
      _scheduleLoadFailed = false;
    });
    try {
      final pendencies = await gateway.listSchedulePendencies();
      if (!mounted) return;
      setState(() {
        _schedulePendencies = pendencies
            .where((item) => !item.isResolved)
            .toList(growable: false);
        _loadingSchedules = false;
      });
    } catch (error, stack) {
      unawaited(
        widget.logger
            .recordError(error, stack, context: 'pending_center_schedules')
            .catchError((_) => null),
      );
      if (!mounted) return;
      setState(() {
        _scheduleLoadFailed = true;
        _loadingSchedules = false;
      });
    }
  }

  /// Reloads schedule changes and the academic snapshot after a resolution
  /// flow returns. Global navigation may have closed Avisos meanwhile.
  Future<void> _refreshAll() async {
    if (!mounted) return;
    await Future.wait([
      _loadSchedules(),
      _refreshSessions(),
      _loadMaterialFailures(),
    ]);
  }

  Future<void> _reviewSchedules(String? pendencyId) async {
    await widget.onReviewSchedules(pendencyId);
    await _refreshAll();
  }

  Future<void> _openSyncIssue() async {
    await widget.onOpenSyncIssue();
    await _refreshAll();
  }

  Future<void> _openAttendance(PendingAttendanceItem item) async {
    await widget.onOpenAttendance(item.course, item.session);
    if (mounted) await _refreshSessions();
  }

  List<AcademicSyncIssue> get _visibleSyncIssues {
    return _syncIssues
        .where(
          (issue) =>
              issue.stage != 'schedule' ||
              (widget.scheduleGateway != null &&
                  (_loadingSchedules ||
                      _scheduleLoadFailed ||
                      _schedulePendencies.isNotEmpty)),
        )
        .toList(growable: false);
  }

  List<PendingAttendanceItem> _attendancePendencies() {
    final location = tz.getLocation('America/Sao_Paulo');
    final localNow = tz.TZDateTime.from(widget.now(), location);
    final today = DateTime(localNow.year, localNow.month, localNow.day);
    final pending = <PendingAttendanceItem>[];
    for (final course in _courses) {
      if (!course.tracksAttendance) continue;
      for (final session
          in _sessionsByCourse[course.id] ?? const <SessionRecord>[]) {
        final local = tz.TZDateTime.from(session.startsAt, location);
        final day = DateTime(local.year, local.month, local.day);
        if (session.calendarStatus.requiresAttendance &&
            session.absences == null &&
            day.isBefore(today)) {
          pending.add((course: course, session: session));
        }
      }
    }
    pending.sort((a, b) => b.session.startsAt.compareTo(a.session.startsAt));
    return pending;
  }

  List<PendingDateItem> _upcomingDates() {
    final start = widget.now();
    final end = start.add(const Duration(days: 7));
    final upcoming = <PendingDateItem>[];
    for (final course in _courses) {
      for (final entry in courseAgenda(
        course,
        _sessionsByCourse[course.id] ?? const <SessionRecord>[],
        _datesByCourse[course.id] ?? const <PythonMoodleDate>[],
      )) {
        if (!entry.startsAt.isBefore(start) && entry.startsAt.isBefore(end)) {
          upcoming.add((course: course, entry: entry));
        }
      }
    }
    upcoming.sort((a, b) => a.entry.startsAt.compareTo(b.entry.startsAt));
    return upcoming;
  }

  String _syncIssueTitle(AcademicSyncIssue issue) {
    final course = _courses
        .where(
          (item) =>
              item.id == issue.courseId ||
              (issue.courseCode.isNotEmpty && item.code == issue.courseCode),
        )
        .firstOrNull;
    if (course != null) return course.displayName;
    if (issue.courseCode.isNotEmpty) return issue.courseCode;
    return switch (issue.stage) {
      'schedule' => 'Horário da disciplina',
      'dates' => 'Datas das disciplinas',
      'activities' => 'Atividades do Moodle',
      'teaching_plan' => 'Plano de ensino',
      _ => 'Sincronização acadêmica',
    };
  }

  String _syncIssueDescription(AcademicSyncIssue issue) =>
      switch (issue.reason) {
        'schedule_review' => 'Há uma mudança de horário para revisar.',
        'unmatched_dates' => 'Algumas datas precisam ser conferidas.',
        'teaching_plan_not_published' => 'O plano ainda não foi publicado.',
        'update_failed' => 'Não foi possível atualizar esta informação.',
        _ => 'Abra o resultado para ver o próximo passo.',
      };

  Widget _materialGroupCard(
    String? courseId,
    List<PendingMaterialFailure> files,
  ) {
    final reasons = {for (final file in files) failureReasonForCode(file.code)};
    final retryable = files
        .where(
          (file) => failureReasonForCode(file.code) != FailureReason.absent,
        )
        .length;
    final open = widget.onOpenMaterials;
    final key = courseId ?? 'other';
    final reconnect = reasons.contains(FailureReason.authentication);
    final retry = open != null && retryable > 0;
    return Card(
      key: Key('pending-center-files-$key'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: const Icon(Icons.file_download_off_outlined),
            title: Text(_materialGroupTitle(courseId)),
            subtitle: Text(_materialGroupDescription(files)),
            trailing: open == null ? null : const Icon(Icons.chevron_right),
            onTap: open == null
                ? null
                : () => unawaited(_openMaterials(courseId, retry: false)),
          ),
          if (reconnect || retry)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 4,
                children: [
                  // A rejected Moodle token needs the account first; the
                  // retry stays next to it for after reconnecting.
                  if (reconnect)
                    TextButton(
                      key: Key('pending-center-files-reconnect-$key'),
                      onPressed: () => unawaited(_openSyncIssue()),
                      child: const Text('Reconectar'),
                    ),
                  if (retry)
                    TextButton.icon(
                      key: Key('pending-center-files-retry-$key'),
                      onPressed: () =>
                          unawaited(_openMaterials(courseId, retry: true)),
                      icon: const Icon(Icons.refresh),
                      label: Text(
                        retryable == 1
                            ? 'Tentar novamente'
                            : 'Tentar todos ($retryable)',
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _attendanceItemCard(PendingAttendanceItem item) => Card(
    key: Key('pending-center-attendance-${item.course.id}-${item.session.id}'),
    child: ListTile(
      leading: const Icon(Icons.edit_calendar_outlined),
      title: Text(item.course.displayName),
      subtitle: Text(saoPauloDateTime(item.session.startsAt)),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => unawaited(_openAttendance(item)),
    ),
  );

  /// One row per discipline; it opens the most recent pending class, the
  /// same review a single row opened, from where the others are reachable.
  Widget _attendanceGroupCard(PendingAttendanceGroup group) {
    final latest = group.items.first;
    final count = group.items.length;
    final when = saoPauloDateTime(latest.session.startsAt);
    return Card(
      key: Key(
        'pending-center-attendance-${group.course.id}-${latest.session.id}',
      ),
      child: ListTile(
        leading: const Icon(Icons.edit_calendar_outlined),
        title: Text(group.course.displayName),
        subtitle: Text(
          count == 1 ? when : '$count aulas sem registro · última em $when',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => unawaited(_openAttendance(latest)),
      ),
    );
  }

  List<Widget> _attendanceSection(List<PendingAttendanceItem> attendance) {
    final groups = groupPendingAttendance(attendance);
    final summarized = groups.take(pendingAttendanceGroupLimit).toList();
    final hidden = attendance.length > summarized.length;
    return [
      _SectionTitle(
        'Frequência',
        subtitle: countLabel(
          attendance.length,
          'aula pendente',
          'aulas pendentes',
        ),
      ),
      if (_showAllAttendance)
        for (final item in attendance) _attendanceItemCard(item)
      else
        for (final group in summarized) _attendanceGroupCard(group),
      if (hidden || _showAllAttendance)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const Key('pending-center-attendance-toggle'),
            onPressed: () =>
                setState(() => _showAllAttendance = !_showAllAttendance),
            child: Text(
              _showAllAttendance
                  ? 'Mostrar resumo'
                  : 'Ver todas (${attendance.length})',
            ),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final attendance = _attendancePendencies();
    final upcoming = _upcomingDates();
    final materialGroups = _materialGroups();
    final hasActionable =
        materialGroups.isNotEmpty ||
        attendance.isNotEmpty ||
        _schedulePendencies.isNotEmpty ||
        _visibleSyncIssues.isNotEmpty ||
        _scheduleLoadFailed ||
        _sessionsLoadFailed ||
        _unavailableDateCourses.isNotEmpty ||
        (_inbox?.unreadCount ?? 0) > 0 ||
        _unreadMail > 0;
    final inboxRepository = widget.moodleInboxRepository;
    final unreadMessages = _inbox?.unreadCount ?? 0;
    final mailReader = widget.ufmgMailReader;
    final unreadMail = _unreadMail;
    return AdaptiveAppShell(
      externalNavigation: true,
      title: 'Avisos',
      selectedIndex: 0,
      body: ListView(
        key: const Key('pending-center-list'),
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 36),
        children: [
          if (_isLocalCopy)
            const _QuietNotice(
              icon: Icons.cloud_off_outlined,
              message: 'Mostrando a última cópia salva neste aparelho.',
            ),
          if (!hasActionable &&
              _sessionsLoaded &&
              !_loadingSessions &&
              !_loadingSchedules)
            const _QuietNotice(
              key: Key('pending-center-clear'),
              icon: Icons.check_circle_outline,
              message: 'Tudo em dia.',
            ),
          if (_visibleSyncIssues.isNotEmpty) ...[
            _SectionTitle('Sincronização'),
            for (final issue in _visibleSyncIssues)
              Card(
                key: Key(
                  'pending-center-sync-${issue.stage}-${issue.courseId.isEmpty ? issue.courseCode : issue.courseId}',
                ),
                child: ListTile(
                  leading: const Icon(Icons.sync_problem_outlined),
                  title: Text(_syncIssueTitle(issue)),
                  subtitle: Text(_syncIssueDescription(issue)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => unawaited(
                    issue.stage == 'schedule'
                        ? _reviewSchedules(null)
                        : _openSyncIssue(),
                  ),
                ),
              ),
          ],
          if (_scheduleLoadFailed) ...[
            _SectionTitle('Horários'),
            Card(
              key: const Key('pending-center-schedule-error'),
              child: ListTile(
                leading: const Icon(Icons.schedule_outlined),
                title: const Text('Não foi possível carregar as mudanças'),
                subtitle: const Text('Tente novamente.'),
                trailing: IconButton(
                  tooltip: 'Tentar novamente',
                  onPressed: _loadingSchedules
                      ? null
                      : () => unawaited(_loadSchedules()),
                  icon: const Icon(Icons.refresh),
                ),
              ),
            ),
          ],
          if (_loadingSchedules && _schedulePendencies.isEmpty)
            const LinearProgressIndicator(
              key: Key('schedule-pendencies-loading'),
            ),
          if (_schedulePendencies.isNotEmpty) ...[
            _SectionTitle('Horários'),
            for (final item in _schedulePendencies)
              Card(
                key: Key('pending-center-schedule-${item.id}'),
                child: ListTile(
                  leading: const Icon(Icons.schedule_outlined),
                  title: Text(item.courseName),
                  subtitle: Text(
                    '${item.currentSchedule} → ${item.newSchedule}',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => unawaited(_reviewSchedules(item.id)),
                ),
              ),
          ],
          if (materialGroups.isNotEmpty) ...[
            _SectionTitle('Arquivos'),
            for (final group in materialGroups)
              _materialGroupCard(group.courseId, group.files),
          ],
          if (mailReader != null) ...[
            _SectionTitle('E-mail UFMG'),
            Card(
              key: const Key('pending-center-ufmg-mail'),
              child: ListTile(
                leading: Badge(
                  isLabelVisible: unreadMail > 0,
                  label: Text('$unreadMail'),
                  child: const Icon(Icons.mail_outline),
                ),
                title: const Text('E-mail UFMG'),
                subtitle: Text(_mailDescription()),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => unawaited(_openMail(mailReader)),
              ),
            ),
          ],
          if (inboxRepository != null) ...[
            _SectionTitle('Moodle'),
            Card(
              key: const Key('pending-center-moodle-inbox'),
              child: ListTile(
                leading: Badge(
                  isLabelVisible: unreadMessages > 0,
                  label: Text('$unreadMessages'),
                  child: const Icon(Icons.forum_outlined),
                ),
                title: const Text('Mensagens do Moodle'),
                subtitle: Text(_inboxDescription()),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => unawaited(_openInbox(inboxRepository)),
              ),
            ),
          ],
          if (_loadingSessions)
            const LinearProgressIndicator(
              key: Key('pending-center-sessions-loading'),
            ),
          if (_sessionsLoadFailed) ...[
            _SectionTitle('Frequência'),
            Card(
              key: const Key('pending-center-sessions-error'),
              child: ListTile(
                leading: const Icon(Icons.cloud_off_outlined),
                title: Text(
                  _sessionsByCourse.isEmpty
                      ? 'Não foi possível conferir as presenças'
                      : 'Não foi possível conferir todas as presenças',
                ),
                subtitle: Text(
                  _sessionsByCourse.isEmpty
                      ? 'Tente novamente.'
                      : 'Falha em ${countLabel(_failedSessionCourses.length, 'disciplina', 'disciplinas')}. Tente novamente.',
                ),
                trailing: IconButton(
                  tooltip: 'Tentar novamente',
                  onPressed: _loadingSessions
                      ? null
                      : () => unawaited(_refreshSessions()),
                  icon: const Icon(Icons.refresh),
                ),
              ),
            ),
          ],
          if (attendance.isNotEmpty) ..._attendanceSection(attendance),
          if (upcoming.isNotEmpty) ...[
            _SectionTitle('Nos próximos 7 dias'),
            for (final item in upcoming)
              Card(
                key: Key(
                  'pending-center-date-${item.course.id}-${item.entry.date?.id ?? item.entry.session?.id}',
                ),
                child: ListTile(
                  leading: const Icon(Icons.event_outlined),
                  title: Text(
                    item.entry.title?.isNotEmpty == true
                        ? item.entry.title!
                        : 'Aula',
                  ),
                  subtitle: Text(
                    '${item.course.displayName} · ${saoPauloDateTime(item.entry.startsAt)}',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () =>
                      unawaited(widget.onOpenDate(item.course, item.entry)),
                ),
              ),
          ],
          if (upcoming.isEmpty && _unavailableDateCourses.isEmpty)
            _SectionTitle('Próximos 7 dias', subtitle: 'Sem prazos próximos.'),
          if (_unavailableDateCourses.isNotEmpty)
            Card(
              key: const Key('pending-center-dates-unavailable'),
              child: ListTile(
                leading: const Icon(Icons.event_busy_outlined),
                title: const Text('Não foi possível conferir todos os prazos'),
                subtitle: const Text('Toque para atualizar as disciplinas.'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => unawaited(_openSyncIssue()),
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('pending-center-open-calendar'),
              onPressed: () => unawaited(widget.onOpenCalendar()),
              icon: const Icon(Icons.calendar_month_outlined),
              label: const Text('Abrir calendário'),
            ),
          ),
        ],
      ),
    );
  }
}

/// "dd/MM/yyyy · HH:mm" in São Paulo time, shared by Avisos screens.
String saoPauloDateTime(DateTime value) {
  final local = tz.TZDateTime.from(value, tz.getLocation('America/Sao_Paulo'));
  final day = local.day.toString().padLeft(2, '0');
  final month = local.month.toString().padLeft(2, '0');
  final hour = local.hour.toString().padLeft(2, '0');
  final minute = local.minute.toString().padLeft(2, '0');
  return '$day/$month/${local.year} · $hour:$minute';
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title, {this.subtitle});
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 24, bottom: 8),
    child: Row(
      children: [
        Expanded(
          child: Text(title, style: Theme.of(context).textTheme.titleMedium),
        ),
        if (subtitle != null)
          Text(
            subtitle!,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    ),
  );
}

class _QuietNotice extends StatelessWidget {
  const _QuietNotice({required this.icon, required this.message, super.key});
  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: [
        Icon(icon, size: 18, color: Theme.of(context).colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(child: Text(message)),
      ],
    ),
  );
}
