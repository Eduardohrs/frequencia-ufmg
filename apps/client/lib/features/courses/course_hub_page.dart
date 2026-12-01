import 'package:flutter/foundation.dart';

import '../../data/python_overview_repository.dart';
import '../../data/academic_agenda.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:url_launcher/url_launcher.dart';

import '../../backend/python_backend_transport.dart';
import '../../data/academic_records.dart';
import '../../data/academic_repositories.dart';
import '../../data/calendar_status.dart';
import '../../data/course_diario_snapshot.dart';
import '../../data/course_grade_snapshot.dart';
import '../../data/course_notice_snapshot.dart';
import '../../data/study_plan.dart';
import '../../data/ufmg_sync_schedule.dart';
import '../../design/attendance_progress_bar.dart';
import '../../design/app_theme.dart';
import '../../design/course_identity.dart';
import '../../observability/app_logger.dart';
import '../../observability/audited_operation.dart';
import '../../observability/operation_diagnostics.dart';
import '../attendance/absence_dashboard_page.dart';
import '../activities/course_workspace_page.dart';
import '../attendance/attendance_page.dart';
import '../schedule/calendar_exceptions_page.dart';
import '../schedule/course_schedule_page.dart';
import '../schedule/general_calendar_page.dart';
import '../ufmg/ufmg_connection_page.dart';
import '../ufmg/academic_sync_controller.dart';

class CourseHubPage extends StatefulWidget {
  const CourseHubPage({
    required this.course,
    required this.allCourses,
    required this.courseRepository,
    required this.meetingRepository,
    required this.sessionRepository,
    required this.logger,
    required this.now,
    this.initialSessionsByCourse,
    this.calendarNavigation,
    this.onOpenCourse,
    this.onScheduleChanged,
    this.overviewUpdates,
    this.onEdit,
    this.refreshOverview,
    this.workspaceGateway,
    this.datesByCourse = const {},
    this.unavailableDateCourses = const {},
    this.attendanceEvaluator,
    this.scheduleGateway,
    this.sessionGateway,
    this.ufmgSessionGateway,
    this.ufmgSyncSchedule,
    this.userId,
    this.academicSync,
    this.scheduleReadsEnabled = true,
    this.scheduleWritesEnabled = false,
    this.sessionWritesEnabled = false,
    this.androidOfflineQueueEnabled = false,
    this.materialsLoadTimeout = const Duration(seconds: 20),
    this.gradeRepository,
    this.studyPlanSource,
    this.noticeRepository,
    this.openExternalUri,
    super.key,
  });

  final ValueListenable<AcademicOverviewSnapshot?>? overviewUpdates;
  final Future<void> Function()? refreshOverview;
  final BackendAcademicWorkspaceGateway? workspaceGateway;
  final CalendarNavigationState? calendarNavigation;
  final Future<void> Function(CourseRecord)? onOpenCourse;

  /// Called after a confirmed timetable/period edit so reminders re-plan.
  final VoidCallback? onScheduleChanged;
  final CourseRecord course;
  final Future<CourseRecord?> Function(CourseRecord)? onEdit;
  final List<CourseRecord> allCourses;
  final CourseRepository courseRepository;
  final MeetingRepository meetingRepository;
  final SessionRepository sessionRepository;
  final AppLogger logger;
  final DateTime Function() now;
  final Map<String, List<SessionRecord>>? initialSessionsByCourse;
  final Map<String, List<PythonMoodleDate>> datesByCourse;
  final Set<String> unavailableDateCourses;
  final BackendAttendanceEvaluator? attendanceEvaluator;
  final BackendScheduleGateway? scheduleGateway;
  final BackendSessionGateway? sessionGateway;
  final BackendUFMGSessionGateway? ufmgSessionGateway;
  final UFMGSyncScheduleGateway? ufmgSyncSchedule;
  final String? userId;
  final AcademicSyncController? academicSync;
  final bool scheduleReadsEnabled;
  final bool scheduleWritesEnabled;
  final bool sessionWritesEnabled;
  final bool androidOfflineQueueEnabled;
  final Duration materialsLoadTimeout;

  /// Saved Moodle grades; `null` hides the grade card entirely.
  final CourseGradeRepository? gradeRepository;

  /// Saved SIGA study plan, read for the course's official final result.
  final StudyPlanSource? studyPlanSource;

  /// Saved Moodle announcements; `null` hides the "Avisos" card entirely.
  final CourseNoticeRepository? noticeRepository;

  /// Opens a Moodle page outside the app (defaults to the system browser).
  final Future<bool> Function(Uri uri)? openExternalUri;

  @override
  State<CourseHubPage> createState() => _CourseHubPageState();
}

class _CourseHubPageState extends State<CourseHubPage> {
  static final _location = tz.getLocation('America/Sao_Paulo');
  List<SessionRecord> _sessions = const [];
  PythonMoodleCourseContent? _materials;
  MoodleGradeSnapshot? _grades;
  DiarioGradeSnapshot? _diario;
  SigaCourseResult? _siga;
  MoodleNoticeSnapshot? _notices;
  bool _sessionsFailed = false;
  bool _courseFailed = false;
  bool _loading = true;
  bool _materialsFailed = false;
  bool _materialsLoading = false;
  int _generation = 0;
  bool _localSessionsRefreshed = false;
  late CourseRecord _course;

  @override
  void initState() {
    super.initState();
    _course = widget.course;
    widget.overviewUpdates?.addListener(_overviewChanged);
    _load();
  }

  @override
  void dispose() {
    widget.overviewUpdates?.removeListener(_overviewChanged);
    super.dispose();
  }

  void _overviewChanged() {
    final snapshot = widget.overviewUpdates?.value;
    if (snapshot == null) return;
    setState(() {
      for (final course in snapshot.courses) {
        if (course.id == _course.id) _course = course;
      }
      final sessions = snapshot.sessionsByCourse[_course.id];
      if (sessions != null) {
        _localSessionsRefreshed = false;
        _sessions = List.of(sessions)
          ..sort((a, b) => a.startsAt.compareTo(b.startsAt));
        _sessionsFailed = false;
      }
    });
  }

  Map<String, List<PythonMoodleDate>> get _datesByCourse =>
      widget.overviewUpdates?.value?.datesByCourse ?? widget.datesByCourse;
  Set<String> get _unavailableDateCourses =>
      widget.overviewUpdates?.value?.unavailableDateCourses ??
      widget.unavailableDateCourses;

  Future<void> _readSection<T>(
    String stage,
    Future<T> Function() read,
    void Function(T) adopt,
    void Function() fail,
    int generation,
  ) async {
    final watch = Stopwatch()..start();
    final operationId = newCorrelationId('course_hub_$stage');
    final fields = <String, Object>{
      'operation_id': operationId,
      'screen': 'course',
      'course_id': _course.id,
      'course_code': _course.code,
      'stage': stage,
    };
    emitOperationalEvent(widget.logger, 'course_hub_read_started', fields);
    try {
      final result = await read();
      if (!mounted || generation != _generation) {
        emitOperationalEvent(widget.logger, 'course_hub_read_succeeded', {
          ...fields,
          'duration_ms': watch.elapsedMilliseconds,
          'applied_to_view': false,
        });
        return;
      }
      setState(() => adopt(result));
      emitOperationalEvent(widget.logger, 'course_hub_read_succeeded', {
        ...fields,
        'applied_to_view': true,
        'duration_ms': watch.elapsedMilliseconds,
      });
    } catch (error, stack) {
      recordOperationalFailure(
        widget.logger,
        error,
        stack,
        'course_hub_${stage}_failed',
        {
          ...fields,
          'duration_ms': watch.elapsedMilliseconds,
          'retained_previous': true,
        },
        failureCode: 'course_hub_read_failed',
      );
      if (mounted && generation == _generation) setState(fail);
    }
  }

  Future<void> _load({bool refresh = false}) async {
    final generation = ++_generation;
    final initial = refresh
        ? null
        : widget.initialSessionsByCourse?[_course.id];
    if (initial != null) _sessions = List.of(initial);
    // The catalog is independent: it must not block attendance and timetable.
    unawaited(_loadMaterials());
    unawaited(_loadGrades());
    unawaited(_loadDiarioGrades());
    unawaited(_loadSigaResult());
    unawaited(_loadNotices());
    await Future.wait([
      if (refresh && widget.refreshOverview != null)
        _readSection(
          'overview',
          widget.refreshOverview!,
          (_) => _overviewChanged(),
          () => _sessionsFailed = true,
          generation,
        )
      else ...[
        if (initial == null)
          _readSection(
            'sessions',
            () => widget.sessionRepository.listSessions(_course.id),
            (value) {
              _sessions = List.of(value)
                ..sort((a, b) => a.startsAt.compareTo(b.startsAt));
              _sessionsFailed = false;
              _localSessionsRefreshed = refresh;
            },
            () => _sessionsFailed = true,
            generation,
          ),
        if (refresh)
          _readSection(
            'course',
            widget.courseRepository.listCourses,
            (value) {
              for (final course in value) {
                if (course.id == _course.id) _course = course;
              }
              _courseFailed = false;
            },
            () => _courseFailed = true,
            generation,
          ),
      ],
    ]);
    if (!mounted || generation != _generation) return;
    recordAgendaPresentation(
      logger: widget.logger,
      screen: 'course',
      importedCount: _datesByCourse[_course.id]?.length ?? 0,
      entryCount: courseAgenda(
        _course,
        _sessions,
        _datesByCourse[_course.id] ?? [],
      ).length,
      unavailableCourses: _unavailableDateCourses.where(
        (id) => id == _course.id,
      ),
    );
    setState(() => _loading = false);
  }

  int _gradeGeneration = 0;
  Future<void> _loadGrades() async {
    final repository = widget.gradeRepository;
    if (repository == null) return;
    final generation = ++_gradeGeneration;
    try {
      final grades = await repository.readMoodleGrades(_course.id);
      if (!mounted || generation != _gradeGeneration) return;
      // A snapshot from another semester never describes this course.
      setState(() => _grades = grades?.term == _course.term ? grades : null);
    } catch (_) {
      // The repository already logged the failure and had no saved copy:
      // grades stay hidden instead of showing an error.
    }
  }

  int _diarioGeneration = 0;
  Future<void> _loadDiarioGrades() async {
    final repository = widget.gradeRepository;
    if (repository == null) return;
    final generation = ++_diarioGeneration;
    try {
      final diario = await repository.readDiarioGrades(_course.id);
      if (!mounted || generation != _diarioGeneration) return;
      // A snapshot from another semester never describes this course.
      setState(() => _diario = diario?.term == _course.term ? diario : null);
    } catch (_) {
      // The repository already logged the failure and had no saved copy:
      // the Diário breakdown stays hidden instead of showing an error.
    }
  }

  int _sigaGeneration = 0;
  Future<void> _loadSigaResult() async {
    final source = widget.studyPlanSource;
    if (source == null) return;
    final generation = ++_sigaGeneration;
    try {
      final load = await source.load();
      if (!mounted || generation != _sigaGeneration) return;
      setState(
        () => _siga = load.snapshot?.resultFor(
          code: _course.code,
          term: _course.term,
        ),
      );
    } catch (_) {
      // Without a readable study plan the card shows Moodle only.
    }
  }

  int _noticeGeneration = 0;
  Future<void> _loadNotices() async {
    final repository = widget.noticeRepository;
    if (repository == null) return;
    final generation = ++_noticeGeneration;
    try {
      final notices = await repository.readMoodleNotices(_course.id);
      if (!mounted || generation != _noticeGeneration) return;
      // A snapshot from another semester never describes this course.
      setState(() => _notices = notices?.term == _course.term ? notices : null);
    } catch (_) {
      // The repository already logged the failure and had no saved copy:
      // announcements stay hidden instead of showing an error.
    }
  }

  Future<void> _openNotice(MoodleNotice notice) async {
    _logNavigation('moodle_notice');
    final launcher = widget.openExternalUri ?? _openExternalUri;
    var opened = false;
    try {
      opened = await launcher(notice.url);
    } catch (_) {
      opened = false;
    }
    if (opened || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Não foi possível abrir o aviso no Moodle.'),
      ),
    );
  }

  int _catalogGeneration = 0;
  Future<void> _loadMaterials() async {
    final gateway = widget.ufmgSessionGateway;
    if (gateway == null) return;
    final generation = ++_catalogGeneration;
    setState(() => _materialsLoading = true);
    final watch = Stopwatch()..start();
    final fields = <String, Object>{
      'operation_id': newCorrelationId('course_catalog'),
      'screen': 'course',
      'course_id': _course.id,
      'course_code': _course.code,
      'stage': 'catalog',
    };
    emitOperationalEvent(widget.logger, 'course_hub_catalog_started', fields);
    try {
      final catalog = await gateway.listMoodleMaterialCatalog().timeout(
        widget.materialsLoadTimeout,
      );
      if (!mounted || generation != _catalogGeneration) {
        emitOperationalEvent(widget.logger, 'course_hub_catalog_succeeded', {
          ...fields,
          'duration_ms': watch.elapsedMilliseconds,
          'applied_to_view': false,
        });
        return;
      }
      PythonMoodleCourseContent? match;
      for (final item in catalog.courses) {
        if (_matchesCourse(item)) {
          match = item;
          break;
        }
      }
      setState(() {
        _materials = match;
        _materialsFailed = false;
      });
      emitOperationalEvent(widget.logger, 'course_hub_catalog_succeeded', {
        ...fields,
        'duration_ms': watch.elapsedMilliseconds,
        'material_count': match?.candidates.length ?? 0,
        'applied_to_view': true,
      });
    } catch (error, stack) {
      recordOperationalFailure(
        widget.logger,
        error,
        stack,
        'course_hub_catalog_failed',
        {
          ...fields,
          'duration_ms': watch.elapsedMilliseconds,
          'retained_previous': _materials != null,
        },
        failureCode: 'course_catalog_read_failed',
      );
      if (mounted && generation == _catalogGeneration) {
        setState(() => _materialsFailed = true);
      }
    } finally {
      if (mounted && generation == _catalogGeneration) {
        setState(() => _materialsLoading = false);
      }
    }
  }

  bool _matchesCourse(PythonMoodleCourseContent item) =>
      item.courseId == _course.id ||
      (item.courseCode.toUpperCase() == _course.code.toUpperCase() &&
          item.term == _course.term);

  void _logNavigation(String action) =>
      emitOperationalEvent(widget.logger, 'course_hub_navigation', {
        'operation_id': newCorrelationId('course_navigation'),
        'screen': 'course',
        'action': action,
        'course_id': _course.id,
        'course_code': _course.code,
      });

  Future<void> _openAttendance([SessionRecord? session]) async {
    _logNavigation('attendance');
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => AttendancePage(
          courseId: _course.id,
          courseCode: _course.code,
          courseName: _course.displayName,
          repository: widget.sessionRepository,
          logger: widget.logger,
          location: _location,
          now: widget.now,
          attendanceEvaluator: widget.attendanceEvaluator,
          sessionGateway: widget.sessionGateway,
          sessionWritesEnabled: widget.sessionWritesEnabled,
          androidOfflineQueueEnabled: widget.androidOfflineQueueEnabled,
          initialSessions: _sessions,
          initialSessionId: session?.id ?? _firstPending?.id,
        ),
      ),
    );
    if (mounted) await _reloadSessions();
  }

  Future<void> _openLessons(SessionRecord session) async {
    _logNavigation('lessons');
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CalendarExceptionsPage(
          courseId: _course.id,
          courseName: _course.displayName,
          initialSessionId: session.id,
          tracksAttendance: _course.tracksAttendance,
          otherCourses: [
            for (final item in widget.allCourses)
              if (item.id != _course.id) item,
          ],
          repository: widget.sessionRepository,
          logger: widget.logger,
          location: _location,
          now: widget.now,
          sessionGateway: widget.sessionGateway,
          sessionWritesEnabled: widget.sessionWritesEnabled,
          androidOfflineQueueEnabled: widget.androidOfflineQueueEnabled,
        ),
      ),
    );
    if (mounted) await _reloadSessions();
  }

  Future<void> _reloadSessions() => _load(refresh: true);

  SessionRecord? get _firstPending {
    if (!_course.tracksAttendance) return null;
    final today = tz.TZDateTime.from(widget.now(), _location);
    for (final session in _sessions.reversed) {
      final local = tz.TZDateTime.from(session.startsAt, _location);
      final beforeToday = DateTime(
        local.year,
        local.month,
        local.day,
      ).isBefore(DateTime(today.year, today.month, today.day));
      if (beforeToday &&
          session.calendarStatus.requiresAttendance &&
          session.absences == null) {
        return session;
      }
    }
    return null;
  }

  /// Actions of this course run here; an entry of another course opens
  /// that course instead of acting on the wrong one.
  Future<void> _forCourse(
    CourseRecord course,
    Future<void> Function() action,
  ) async {
    if (course.id == _course.id) return action();
    await widget.onOpenCourse?.call(course);
  }

  Future<void> _openCalendar([AgendaEntry? event]) async {
    _logNavigation('calendar');
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => GeneralCalendarPage(
          navigationState: widget.calendarNavigation,
          onOpenCourse: widget.onOpenCourse,
          onOpenActivities: _workspaceGateway == null
              ? null
              : (course, {String? focusDateId}) => _forCourse(
                  course,
                  () => _openWorkspace(
                    _workspaceGateway!,
                    fromCalendar: true,
                    focusDateId: focusDateId,
                  ),
                ),
          onChangeSessionStatus: _changeSessionStatus,
          onOpenAttendance: (course, session) =>
              _forCourse(course, () => _openAttendance(session)),
          onOpenLessons: (course, session) =>
              _forCourse(course, () => _openLessons(session)),
          initialDate: event?.startsAt,
          logger: widget.logger,
          overviewUpdates: _localSessionsRefreshed
              ? null
              : widget.overviewUpdates,
          courses: [
            for (final item
                in widget.overviewUpdates?.value?.courses ?? widget.allCourses)
              item.id == _course.id ? _course : item,
          ],
          datesByCourse: _datesByCourse,
          unavailableDateCourses: _unavailableDateCourses,
          repository: widget.sessionRepository,
          location: _location,
          now: widget.now,
          initialCourseId: _course.id,
          initialSessionsByCourse: {
            ...?widget.initialSessionsByCourse,
            _course.id: _sessions,
          },
        ),
      ),
    );
  }

  Future<void> _openSchedule() async {
    _logNavigation('schedule');
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CourseSchedulePage(
          course: _course,
          courseRepository: widget.courseRepository,
          repository: widget.meetingRepository,
          sessionRepository: widget.sessionRepository,
          logger: widget.logger,
          attendanceEvaluator: widget.attendanceEvaluator,
          scheduleGateway: widget.scheduleGateway,
          scheduleReadsEnabled: widget.scheduleReadsEnabled,
          sessionGateway: widget.sessionGateway,
          scheduleWritesEnabled: widget.scheduleWritesEnabled,
          sessionWritesEnabled: widget.sessionWritesEnabled,
          androidOfflineQueueEnabled: widget.androidOfflineQueueEnabled,
          initialSessionsByCourse: widget.initialSessionsByCourse,
          allCourses: widget.allCourses,
          datesByCourse: _datesByCourse,
          unavailableDateCourses: _unavailableDateCourses,
          allCourseIds: widget.allCourses.map((item) => item.id),
          onScheduleChanged: widget.onScheduleChanged,
        ),
      ),
    );
    if (mounted) await _load(refresh: true);
  }

  BackendAcademicWorkspaceGateway? get _workspaceGateway {
    if (widget.workspaceGateway case final gateway?) return gateway;
    if (widget.ufmgSessionGateway
        case BackendAcademicWorkspaceGateway gateway) {
      return gateway;
    }
    return null;
  }

  Future<void> _changeSessionStatus(
    String courseId,
    String sessionId,
    SessionCalendarStatus status,
  ) async {
    final sessions = await widget.sessionRepository.listSessions(courseId);
    final current = sessions.firstWhere((s) => s.id == sessionId);
    await widget.sessionRepository.saveSession(
      courseId,
      SessionRecord(
        id: current.id,
        startsAt: current.startsAt,
        endsAt: current.endsAt,
        lessonCount: current.lessonCount,
        callCount: current.callCount,
        firstPing: current.firstPing,
        secondPing: current.secondPing,
        attendanceStatus: current.attendanceStatus,
        absences: current.absences,
        calendarStatus: status,
        assessmentTitle: current.assessmentTitle,
        createdAt: current.createdAt,
        updatedAt: widget.now().toUtc(),
      ),
    );
    if (mounted) await _load(refresh: true);
  }

  Future<void> _openWorkspace(
    BackendAcademicWorkspaceGateway gateway, {
    bool fromCalendar = false,
    String? focusDateId,
    String? focusActivityId,
  }) async {
    _logNavigation('activities_and_plan');
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CourseWorkspacePage(
          course: _course,
          gateway: gateway,
          logger: widget.logger,
          now: widget.now,
          userId: widget.userId,
          focusDateId: focusDateId,
          focusActivityId: focusActivityId,
          datesCache: () async => _datesByCourse[_course.id],
          onOpenCalendar: fromCalendar
              ? () async => Navigator.of(context).pop()
              : null,
          onConnect: widget.ufmgSessionGateway == null
              ? null
              : () => _openMaterials(manageConnection: true),
        ),
      ),
    );
    if (mounted) await _load(refresh: true);
  }

  Future<void> _openMaterials({bool manageConnection = false}) async {
    _logNavigation('materials');
    final gateway = widget.ufmgSessionGateway!;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => UFMGConnectionPage(
          academicSync: widget.academicSync,
          gateway: gateway,
          logger: widget.logger,
          userId: widget.userId,
          syncSchedule: widget.ufmgSyncSchedule,
          materialCourseId: manageConnection ? null : _course.id,
          materialCourseCode: manageConnection ? null : _course.code,
          materialCourseName: manageConnection ? null : _course.displayName,
          materialCourseTerm: manageConnection ? null : _course.term,
        ),
      ),
    );
    if (mounted) await _load(refresh: true);
  }

  Future<void> _editIdentity() async {
    final edited = await widget.onEdit!(_course);
    if (mounted && edited != null) setState(() => _course = edited);
  }

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: {
      LogicalKeySet(LogicalKeyboardKey.escape): const _CloseHubIntent(),
    },
    child: Actions(
      actions: {
        _CloseHubIntent: CallbackAction<_CloseHubIntent>(
          onInvoke: (_) {
            unawaited(Navigator.of(context).maybePop());
            return null;
          },
        ),
      },
      child: _buildScaffold(context),
    ),
  );

  Widget _buildScaffold(BuildContext context) => Scaffold(
    appBar: AppBar(
      toolbarHeight: 64,
      actions: [
        if (_course.modality != CourseModality.online)
          IconButton(
            key: const Key('course-hub-open-schedule'),
            tooltip: 'Grade e período',
            onPressed: _openSchedule,
            icon: const Icon(Icons.edit_calendar_outlined),
          ),
        if (widget.onEdit != null)
          if (MediaQuery.sizeOf(context).width < 500 ||
              MediaQuery.textScalerOf(context).scale(14) > 20)
            IconButton(
              key: const Key('course-hub-edit-name'),
              tooltip: 'Nome e apelido',
              onPressed: _editIdentity,
              icon: const Icon(Icons.edit_outlined),
            )
          else
            TextButton.icon(
              key: const Key('course-hub-edit-name'),
              onPressed: _editIdentity,
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: const Text('Nome e apelido'),
            ),
      ],
      leadingWidth: 76,
      leading: Padding(
        padding: const EdgeInsets.only(left: 18, top: 8, bottom: 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.secondaryContainer,
            shape: BoxShape.circle,
          ),
          child: IconButton(
            key: const Key('course-hub-back'),
            tooltip: 'Voltar',
            color: Theme.of(context).colorScheme.onSecondaryContainer,
            onPressed: () => Navigator.of(context).maybePop(),
            icon: const Icon(Icons.arrow_back),
          ),
        ),
      ),
    ),
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 780;
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1080),
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                  compact ? 18 : 36,
                  compact ? 24 : 42,
                  compact ? 18 : 36,
                  56,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_sessionsFailed || _courseFailed)
                      TextButton(
                        key: const Key('course-hub-retry'),
                        onPressed: () => _load(refresh: true),
                        child: const Text(
                          'Atualização incompleta. Tentar novamente',
                        ),
                      ),

                    _courseIdentity(compact),
                    if (_firstPending != null) ...[
                      const SizedBox(height: 24),
                      _pendingAction(compact),
                    ],
                    SizedBox(height: compact ? 28 : 34),
                    _courseContent(compact),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    ),
  );

  Widget _courseIdentity(bool compact) => Row(
    key: const Key('course-hub-identity'),
    children: [
      CourseMark(
        key: const Key('course-hub-course-mark'),
        code: _course.code,
        size: compact ? 50 : 62,
      ),
      SizedBox(width: compact ? 12 : 18),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 0,
              runSpacing: 2,
              children: [
                Text(
                  _course.code,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                    letterSpacing: .6,
                  ),
                ),
                Text(
                  ' · ${_course.term.replaceFirst('-', '/')}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                    letterSpacing: .6,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _course.displayName,
              maxLines: compact ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style:
                  (compact
                          ? Theme.of(context).textTheme.headlineSmall
                          : Theme.of(context).textTheme.headlineMedium)
                      ?.copyWith(fontWeight: FontWeight.w700),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _pendingAction(bool compact) {
    final pending = _firstPending!;
    return Container(
      key: const Key('course-hub-pending-action'),
      padding: const EdgeInsets.all(16),
      decoration: _panelDecoration(context),
      child: compact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _pendingCopy(pending),
                const SizedBox(height: 16),
                FilledButton(
                  key: const Key('course-hub-open-attendance'),
                  onPressed: _openAttendance,
                  child: const Text('Resolver agora'),
                ),
              ],
            )
          : Row(
              children: [
                Expanded(child: _pendingCopy(pending)),
                const SizedBox(width: 20),
                FilledButton(
                  key: const Key('course-hub-open-attendance'),
                  onPressed: _openAttendance,
                  child: const Text('Resolver agora'),
                ),
              ],
            ),
    );
  }

  Widget _pendingCopy(SessionRecord pending) => Row(
    children: [
      Container(
        width: 9,
        height: 9,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Theme.of(context).colorScheme.error,
          boxShadow: [
            BoxShadow(
              color: Theme.of(context).colorScheme.error.withValues(alpha: .15),
              spreadRadius: 6,
            ),
          ],
        ),
      ),
      const SizedBox(width: 14),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Frequência pendente',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 3),
            Text(
              _pendingDescription(pending),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _courseContent(bool compact) {
    final main = Column(
      children: [
        _frequencySection(),
        const SizedBox(height: 28),
        _agendaSection(),
      ],
    );
    final side = Column(
      children: [
        _materialsSection(),
        if (_grades != null || _siga != null || _diario != null) ...[
          const SizedBox(height: 28),
          _gradesSection(_grades, _siga, _diario),
        ],
        if (_notices case final notices?) ...[
          const SizedBox(height: 28),
          _NoticesSection(
            key: const Key('course-hub-notices'),
            snapshot: notices,
            stamp: _stamp,
            onOpen: _openNotice,
          ),
        ],
      ],
    );
    return KeyedSubtree(
      key: const Key('course-hub-section-grid'),
      child: compact
          ? Column(children: [main, const SizedBox(height: 28), side])
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 165, child: main),
                const SizedBox(width: 28),
                Expanded(flex: 80, child: side),
              ],
            ),
    );
  }

  Widget _frequencySection() {
    if (!_course.tracksAttendance) {
      return _Panel(
        key: const Key('course-hub-frequency'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  _course.policyLabel,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(width: 6),
                Tooltip(
                  key: const Key('course-hub-no-call-tooltip'),
                  message:
                      'Sem chamada: esta disciplina não exige registro de presença.',
                  child: Icon(
                    Icons.info_outline,
                    size: 18,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Tooltip(
              key: const Key('course-hub-no-attendance-tooltip'),
              message:
                  'Frequência: não se aplica. Atividades e materiais continuam disponíveis.',
              child: Text(
                'Frequência: não se aplica. Atividades e materiais continuam disponíveis.',
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(height: 1.3),
              ),
            ),
          ],
        ),
      );
    }
    final summary = CourseAbsenceSummary.from(
      _course,
      _sessions,
      now: widget.now(),
      location: _location,
    );
    return _Panel(
      key: const Key('course-hub-frequency'),
      child: Column(
        key: const Key('course-hub-frequency-summary'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionHeading(
            eyebrow: 'Situação atual',
            title: 'Frequência',
            action: TextButton.icon(
              key: Key(
                _firstPending == null
                    ? 'course-hub-open-attendance'
                    : 'course-hub-open-attendance-secondary',
              ),
              onPressed: _openAttendance,
              iconAlignment: IconAlignment.end,
              icon: const Icon(Icons.arrow_forward, size: 18),
              label: const Text('Ver registros'),
            ),
          ),
          const SizedBox(height: 22),
          if (_sessionsFailed)
            const Text('Não foi possível carregar a frequência agora.')
          else if (_loading && _sessions.isEmpty)
            const Text('Carregando…')
          else
            _FrequencyFigure(summary: summary),
        ],
      ),
    );
  }

  Widget _agendaSection() {
    final now = widget.now();
    final upcoming = courseAgenda(
      _course,
      _sessions,
      _datesByCourse[_course.id] ?? [],
    ).where((event) => !event.startsAt.isBefore(now)).take(3).toList();
    return _HubSection(
      key: const Key('course-hub-agenda'),
      eyebrow: 'Agenda',
      title: 'Próximas datas',
      actionKey: const Key('course-hub-open-calendar'),
      actionLabel: 'Ver agenda',
      onAction: _openCalendar,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_workspaceGateway case final gateway?)
            TextButton.icon(
              key: const Key('course-hub-workspace'),
              onPressed: () => _openWorkspace(gateway),
              icon: const Icon(Icons.assignment_outlined, size: 18),
              label: const Text('Atividades e plano'),
            ),
          if (_unavailableDateCourses.contains(_course.id))
            const Text(
              'Datas não atualizadas. Exibindo as informações disponíveis.',
            ),
          upcoming.isEmpty
              ? const Text('Nenhuma avaliação ou entrega futura encontrada.')
              : Column(
                  children: [
                    for (final session in upcoming)
                      _EventRow(
                        session: session,
                        date: _shortDate(session.startsAt),
                        onOpen: () => _openCalendar(session),
                      ),
                  ],
                ),
        ],
      ),
    );
  }

  Widget _materialsSection() {
    final count = _materials?.candidates.length ?? 0;
    return _HubSection(
      key: const Key('course-hub-materials'),
      eyebrow: 'Moodle',
      title: 'Materiais',
      actionKey: const Key('course-hub-open-materials'),
      actionLabel: 'Ver todos',
      onAction: widget.ufmgSessionGateway == null ? null : _openMaterials,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_materialsFailed) ...[
            const Text('Não foi possível atualizar os materiais.'),
            TextButton(
              key: const Key('course-hub-retry-materials'),
              onPressed: _materialsLoading ? null : _loadMaterials,
              child: const Text('Tentar novamente'),
            ),
          ],
          if (count > 0)
            _MaterialPreview(
              candidate: _materials!.candidates.first,
              count: count,
            )
          else if (_materialsLoading)
            const Text('Carregando materiais…')
          else if (!_materialsFailed)
            const Text('Nenhum material sincronizado para esta disciplina.'),
        ],
      ),
    );
  }

  // Reconciliation between the two grade sources:
  // * SIGA is the official final result of the course; when it has one, that
  //   is THE final grade. Moodle holds activity grades during the term and is
  //   shown only as a breakdown: the two are never summed or averaged, and an
  //   empty grade is never turned into zero.
  // * The Moodle course total is shown, as "Parcial no Moodle", only while
  //   SIGA has no final grade for the course (never two "final" numbers), and
  //   never when Moodle has not published it.
  // * Moodle items without a grade are folded into one "N atividades ainda
  //   sem nota" line; with no grade anywhere a single quiet line remains.
  // * Metaturma origins keep their labels and each item appears once.
  Widget _gradesSection(
    MoodleGradeSnapshot? grades,
    SigaCourseResult? siga,
    DiarioGradeSnapshot? diario,
  ) {
    final gateway = _workspaceGateway;
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final strong = theme.textTheme.bodyLarge?.copyWith(
      fontWeight: FontWeight.w700,
    );
    final sigaFinalGrade = siga?.grade != null;
    final totals = grades?.totals ?? const <MoodleGradeTotal>[];
    final seen = <int>{};
    final groups = <Widget>[];
    for (final total in totals) {
      final items = [
        for (final item in grades!.itemsFor(total.moodleCourseId))
          if (seen.add(item.id)) item,
      ];
      final graded = [
        for (final item in items)
          if (item.grade != null) item,
      ];
      final pending = [
        for (final item in items)
          if (item.grade == null) item,
      ];
      final totalGrade = sigaFinalGrade ? null : total.grade;
      if (totalGrade == null && items.isEmpty) continue;
      Widget row(MoodleGradeItem item) => _GradeItemRow(
        item: item,
        onOpen: item.activityId == null || gateway == null
            ? null
            : () => _openWorkspace(gateway, focusActivityId: item.activityId),
      );
      groups.add(
        Column(
          key: Key('course-hub-grade-group-${total.moodleCourseId}'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (totalGrade != null)
              Text(
                '${_gradeLabel('Parcial no Moodle', total, totals.length)}: '
                '$totalGrade',
                key: Key('course-hub-grade-total-${total.moodleCourseId}'),
                style: strong,
              )
            else
              Text(
                _gradeLabel('Atividades no Moodle', total, totals.length),
                style: theme.textTheme.titleSmall,
              ),
            for (final item in graded) row(item),
            if (pending.isNotEmpty)
              _PendingGradeItems(
                key: Key('course-hub-grade-pending-${total.moodleCourseId}'),
                rows: [for (final item in pending) row(item)],
              ),
            const SizedBox(height: 12),
          ],
        ),
      );
    }
    // The Diário is the official per-assessment breakdown; it is shown as its
    // own labeled block and is never merged or averaged with Moodle or SIGA.
    final diarioBlock = diario == null
        ? const <Widget>[]
        : _diarioBlock(diario, theme, strong, muted);
    final diarioHasContent = diarioBlock.isNotEmpty;
    final moodleHasGrade =
        totals.any((total) => total.grade != null) ||
        (grades?.courses ?? const []).any(
          (course) => course.items.any(
            (item) => !item.isCourseTotal && item.grade != null,
          ),
        );
    final anyGrade = siga != null || moodleHasGrade || diarioHasContent;
    final itemsAt = grades?.itemsCapturedAt;
    final sigaDetails = siga == null
        ? ''
        : [
            ?siga.attendanceLabel,
            if (siga.grade != null) ?siga.statusLabel,
          ].join(' · ');
    return _Panel(
      key: const Key('course-hub-grades'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _SectionHeading(
            eyebrow: 'Avaliação',
            title: 'Notas',
            action: SizedBox.shrink(),
          ),
          const SizedBox(height: 16),
          if (siga != null) ...[
            Text(
              'Resultado no SIGA: ${siga.grade ?? siga.statusLabel}',
              key: const Key('course-hub-grade-siga'),
              style: strong,
            ),
            if (sigaDetails.isNotEmpty)
              Text(
                sigaDetails,
                key: const Key('course-hub-grade-siga-details'),
                style: theme.textTheme.bodyMedium,
              ),
            const SizedBox(height: 12),
          ],
          ...diarioBlock,
          if (!anyGrade) ...[
            Text(
              'Nenhuma nota publicada ainda',
              key: const Key('course-hub-grades-empty'),
              style: muted,
            ),
            const SizedBox(height: 12),
          ] else ...[
            if (diarioHasContent && groups.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  'Moodle',
                  key: const Key('course-hub-grade-moodle-heading'),
                  style: theme.textTheme.titleSmall,
                ),
              ),
            ...groups,
          ],
          if (siga != null)
            Text(
              'SIGA · atualizado em ${_stamp(siga.capturedAt)}',
              key: const Key('course-hub-grade-siga-captured'),
              style: muted,
            ),
          if (diario != null)
            Text(
              'Diário · atualizado em ${_stamp(diario.capturedAt)}',
              key: const Key('course-hub-grade-diario-captured'),
              style: muted,
            ),
          if (grades != null)
            Text(
              'Moodle · atualizada em ${_stamp(grades.capturedAt)}',
              key: const Key('course-hub-grades-captured'),
              style: muted,
            ),
          if (grades != null &&
              itemsAt != null &&
              _stamp(itemsAt) != _stamp(grades.capturedAt))
            Text(
              'Itens do Moodle · atualizados em ${_stamp(itemsAt)}',
              key: const Key('course-hub-grade-items-captured'),
              style: muted,
            ),
        ],
      ),
    );
  }

  String _gradeLabel(String label, MoodleGradeTotal total, int count) =>
      count == 1
      ? label
      : total.isMetaturma
      ? '$label (metaturma)'
      : '$label (turma)';

  /// The official Diário per-assessment breakdown, as its own labeled block.
  /// Empty (so the block is hidden) when the Diário carries nothing to show.
  List<Widget> _diarioBlock(
    DiarioGradeSnapshot diario,
    ThemeData theme,
    TextStyle? strong,
    TextStyle? muted,
  ) {
    final graded = diario.graded;
    final ungraded = diario.ungraded;
    final situation =
        diario.finalSituationDescription ?? diario.finalSituationCode;
    final absences = _diarioAbsences(diario);
    final hasAssessments = graded.isNotEmpty || ungraded.isNotEmpty;
    if (!hasAssessments && situation == null && absences == null) {
      return const [];
    }
    return [
      if (hasAssessments) ...[
        Text(
          'Avaliações (Diário)',
          key: const Key('course-hub-grade-diario-heading'),
          style: theme.textTheme.titleSmall,
        ),
        for (var index = 0; index < graded.length; index++)
          Text(
            _diarioAssessmentLine(graded[index]),
            key: Key('course-hub-grade-diario-assessment-$index'),
            style: strong,
          ),
        if (ungraded.isNotEmpty)
          Text(
            ungraded.length == 1
                ? '1 avaliação sem nota ainda'
                : '${ungraded.length} avaliações sem nota ainda',
            key: const Key('course-hub-grade-diario-pending'),
            style: muted,
          ),
      ],
      if (situation != null)
        Text(
          'Situação no Diário: $situation',
          key: const Key('course-hub-grade-diario-situation'),
          style: theme.textTheme.bodyMedium,
        ),
      if (absences != null)
        Text(
          absences,
          key: const Key('course-hub-grade-diario-absences'),
          style: muted,
        ),
      const SizedBox(height: 12),
    ];
  }

  String _diarioAssessmentLine(DiarioAssessment assessment) {
    final buffer = StringBuffer(assessment.name);
    buffer.write(': ${_diarioNumber(assessment.grade!)}');
    if (assessment.maxValue != null) {
      buffer.write('/${_diarioNumber(assessment.maxValue!)}');
    }
    if (assessment.weight != null) {
      buffer.write(' · peso ${_diarioNumber(assessment.weight!)}');
    }
    final date = assessment.date;
    if (date != null) {
      buffer.write(
        ' · ${date.day.toString().padLeft(2, '0')}/'
        '${date.month.toString().padLeft(2, '0')}',
      );
    }
    return buffer.toString();
  }

  /// The official Diário absences, never labeled as attendance. [absenceFraction]
  /// is the fraction of course hours missed (UFMG fails at >= 0.25), shown as a
  /// percentage of the workload so it is never read as an attendance figure.
  String? _diarioAbsences(DiarioGradeSnapshot diario) {
    final parts = <String>[
      if (diario.totalFaltas != null)
        diario.totalFaltas == 1 ? '1 falta' : '${diario.totalFaltas} faltas',
      if (diario.absenceFraction != null)
        '${(diario.absenceFraction! * 100).toStringAsFixed(1).replaceAll('.', ',')}'
            '% da carga horária (limite 25%)',
    ];
    return parts.isEmpty ? null : 'Diário: ${parts.join(' · ')}';
  }

  /// Brazilian number: no trailing decimals for integers, comma otherwise.
  String _diarioNumber(double value) => value == value.roundToDouble()
      ? value.toInt().toString()
      : value.toString().replaceAll('.', ',');

  String _stamp(DateTime value) {
    final local = tz.TZDateTime.from(value, _location);
    return '${_shortDate(value)} ${_clock(local.hour * 60 + local.minute)}';
  }

  String _shortDate(DateTime value) {
    final local = tz.TZDateTime.from(value, _location);
    return '${local.day.toString().padLeft(2, '0')}/${local.month.toString().padLeft(2, '0')}';
  }

  String _pendingDescription(SessionRecord session) {
    final local = tz.TZDateTime.from(session.startsAt, _location);
    const months = [
      'janeiro',
      'fevereiro',
      'março',
      'abril',
      'maio',
      'junho',
      'julho',
      'agosto',
      'setembro',
      'outubro',
      'novembro',
      'dezembro',
    ];
    return '${local.day} de ${months[local.month - 1]} · ${_clock(local.hour * 60 + local.minute)}';
  }
}

class _CloseHubIntent extends Intent {
  const _CloseHubIntent();
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child, super.key});
  final Widget child;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(22),
    decoration: _panelDecoration(context),
    child: child,
  );
}

class _HubSection extends StatelessWidget {
  const _HubSection({
    required this.eyebrow,
    required this.title,
    required this.child,
    required this.actionLabel,
    this.actionKey,
    this.onAction,
    super.key,
  });
  final String eyebrow;
  final String title;
  final Widget child;
  final String actionLabel;
  final Key? actionKey;
  final VoidCallback? onAction;
  @override
  Widget build(BuildContext context) => _Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeading(
          eyebrow: eyebrow,
          title: title,
          action: TextButton(
            key: actionKey,
            onPressed: onAction,
            child: Text(actionLabel),
          ),
        ),
        const SizedBox(height: 16),
        child,
      ],
    ),
  );
}

BoxDecoration _panelDecoration(BuildContext context, {double radius = 18}) =>
    BoxDecoration(
      color: Theme.of(context).colorScheme.surface.withValues(alpha: .84),
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(color: _semantic(context).separator),
    );

AppSemanticColors _semantic(BuildContext context) =>
    Theme.of(context).extension<AppSemanticColors>() ??
    const AppSemanticColors(
      success: Color(0xFF197A3E),
      warning: Color(0xFF925900),
      info: Color(0xFF1769AA),
      subtleSurface: Color(0xFFEEF2EF),
      separator: Color(0xFFDCE3DE),
    );

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({
    required this.eyebrow,
    required this.title,
    required this.action,
  });
  final String eyebrow;
  final String title;
  final Widget action;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final copy = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            eyebrow.toUpperCase(),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w700,
              letterSpacing: .6,
            ),
          ),
          const SizedBox(height: 4),
          Text(title, style: Theme.of(context).textTheme.titleLarge),
        ],
      );
      if (constraints.maxWidth < 300) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            copy,
            Align(alignment: Alignment.centerLeft, child: action),
          ],
        );
      }
      return Row(
        children: [
          Expanded(child: copy),
          action,
        ],
      );
    },
  );
}

class _FrequencyFigure extends StatelessWidget {
  const _FrequencyFigure({required this.summary});
  final CourseAbsenceSummary summary;
  @override
  Widget build(BuildContext context) {
    final figure = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${summary.remainingAbsences}',
          style: Theme.of(context).textTheme.displaySmall?.copyWith(
            color: _semantic(context).success,
            fontWeight: FontWeight.w700,
            letterSpacing: -1.5,
            height: .95,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'saldo de faltas',
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          summary.remainingMeetingsLabel,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
    final track = AttendanceProgressBar(
      present: summary.presentLessons,
      unresolved: summary.unresolvedLessons,
      absent: summary.consumedAbsences,
      barKey: const Key('course-hub-frequency-track'),
      markerKey: const Key('course-hub-frequency-limit-marker'),
    );
    return LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth < 520
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [figure, const SizedBox(height: 22), track],
            )
          : Row(
              children: [
                SizedBox(width: 136, child: figure),
                const SizedBox(width: 20),
                Expanded(child: track),
              ],
            ),
    );
  }
}

class _EventRow extends StatelessWidget {
  const _EventRow({
    required this.session,
    required this.date,
    required this.onOpen,
  });
  final VoidCallback onOpen;
  final AgendaEntry session;
  final String date;
  @override
  Widget build(BuildContext context) {
    final parts = date.split('/');
    return InkWell(
      onTap: onOpen,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 11),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: _semantic(context).separator)),
        ),
        child: Row(
          children: [
            Container(
              width: 46,
              height: 50,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _semantic(context).subtleSurface,
                borderRadius: BorderRadius.circular(13),
              ),
              child: Text(
                '${parts[0]}\n${parts[1]}',
                textAlign: TextAlign.center,
                style: Theme.of(
                  context,
                ).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Text(
                compactAcademicTitle(session.title!),
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            const Icon(Icons.chevron_right, size: 20),
          ],
        ),
      ),
    );
  }
}

class _MaterialPreview extends StatelessWidget {
  const _MaterialPreview({required this.candidate, required this.count});
  final PythonMoodleContentCandidate candidate;
  final int count;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Container(height: 1, color: _semantic(context).separator),
      const SizedBox(height: 12),
      Row(
        children: [
          Container(
            width: 38,
            height: 44,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Theme.of(
                context,
              ).colorScheme.errorContainer.withValues(alpha: .65),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Text(
              candidate.kind == 'file' ? 'PDF' : 'WEB',
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(fontWeight: FontWeight.w800),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  candidate.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 3),
                Text(
                  'Disponível no Moodle',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const Icon(Icons.arrow_forward, size: 19),
        ],
      ),
      const SizedBox(height: 10),
      Text(
        '$count ${count == 1 ? 'material disponível' : 'materiais disponíveis'}',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ],
  );
}

/// Moodle items without a grade, folded into one expandable line.
class _PendingGradeItems extends StatefulWidget {
  const _PendingGradeItems({required this.rows, super.key});
  final List<Widget> rows;
  @override
  State<_PendingGradeItems> createState() => _PendingGradeItemsState();
}

class _PendingGradeItemsState extends State<_PendingGradeItems> {
  bool _expanded = false;
  @override
  Widget build(BuildContext context) {
    final count = widget.rows.length;
    final muted = Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _expanded = !_expanded),
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    count == 1
                        ? '1 atividade ainda sem nota'
                        : '$count atividades ainda sem nota',
                    style: muted,
                  ),
                ),
                Icon(
                  _expanded ? Icons.expand_less : Icons.expand_more,
                  size: 18,
                ),
              ],
            ),
          ),
        ),
        if (_expanded) ...widget.rows,
      ],
    );
  }
}

class _GradeItemRow extends StatelessWidget {
  const _GradeItemRow({required this.item, this.onOpen});
  final MoodleGradeItem item;
  final VoidCallback? onOpen;
  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    final details = [
      if (item.range case final range?) 'Intervalo $range',
      ?item.percentage,
    ].join(' · ');
    return InkWell(
      key: Key('course-hub-grade-item-${item.id}'),
      onTap: onOpen,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.name ?? 'Item de nota',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  if (details.isNotEmpty) Text(details, style: muted),
                  if (item.feedback case final feedback?)
                    Text(
                      'Comentário: $feedback',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: muted,
                    ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Flexible(
              flex: 2,
              child: Text(
                item.grade ?? 'Sem nota publicada',
                textAlign: TextAlign.end,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: item.grade == null
                      ? Theme.of(context).colorScheme.onSurfaceVariant
                      : null,
                ),
              ),
            ),
            if (onOpen != null) ...[
              const SizedBox(width: 4),
              const Icon(Icons.chevron_right, size: 18),
            ],
          ],
        ),
      ),
    );
  }
}

class _NoticesSection extends StatefulWidget {
  const _NoticesSection({
    required this.snapshot,
    required this.stamp,
    required this.onOpen,
    super.key,
  });
  final MoodleNoticeSnapshot snapshot;
  final String Function(DateTime) stamp;
  final Future<void> Function(MoodleNotice) onOpen;

  /// Notices shown before "Mostrar todos"; pinned ones come first.
  static const preview = 5;

  @override
  State<_NoticesSection> createState() => _NoticesSectionState();
}

class _NoticesSectionState extends State<_NoticesSection> {
  bool _showAll = false;

  @override
  Widget build(BuildContext context) {
    final notices = widget.snapshot.notices;
    final visible = _showAll
        ? notices
        : notices.take(_NoticesSection.preview).toList();
    final muted = Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _SectionHeading(
            eyebrow: 'Moodle',
            title: 'Avisos',
            action: SizedBox.shrink(),
          ),
          const SizedBox(height: 12),
          if (notices.isEmpty)
            Text(
              'Nenhum aviso publicado no Moodle',
              key: const Key('course-hub-notices-empty'),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          for (final notice in visible)
            _NoticeTile(
              key: Key(
                'course-hub-notice-${notice.moodleCourseId}-${notice.discussionId}',
              ),
              notice: notice,
              stamp: widget.stamp,
              onOpen: () => widget.onOpen(notice),
            ),
          if (notices.length > _NoticesSection.preview)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const Key('course-hub-notices-toggle'),
                onPressed: () => setState(() => _showAll = !_showAll),
                child: Text(
                  _showAll
                      ? 'Mostrar menos avisos'
                      : 'Mostrar todos os ${notices.length} avisos',
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            'Moodle · atualizado em ${widget.stamp(widget.snapshot.capturedAt)}',
            key: const Key('course-hub-notices-captured'),
            style: muted,
          ),
        ],
      ),
    );
  }
}

class _NoticeTile extends StatefulWidget {
  const _NoticeTile({
    required this.notice,
    required this.stamp,
    required this.onOpen,
    super.key,
  });
  final MoodleNotice notice;
  final String Function(DateTime) stamp;
  final VoidCallback onOpen;

  /// Texts longer than this can be expanded beyond three lines.
  static const collapsibleLength = 160;

  @override
  State<_NoticeTile> createState() => _NoticeTileState();
}

class _NoticeTileState extends State<_NoticeTile> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final notice = widget.notice;
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final details = [
      ?notice.author,
      widget.stamp(notice.created),
      if (notice.isMetaturma) 'metaturma',
      if (notice.hasAttachment) 'com anexo',
    ].join(' · ');
    final collapsible = notice.text.length > _NoticeTile.collapsibleLength;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (notice.pinned)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Icon(
                    Icons.push_pin_outlined,
                    size: 14,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    'Fixado',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          Text(
            notice.subject ?? 'Aviso sem assunto',
            style: theme.textTheme.bodyLarge?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(details, style: muted),
          if (notice.text.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              notice.text,
              maxLines: _expanded ? null : 3,
              overflow: _expanded ? null : TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
          ],
          Wrap(
            spacing: 4,
            children: [
              if (collapsible)
                TextButton(
                  key: Key('course-hub-notice-expand-${notice.discussionId}'),
                  onPressed: () => setState(() => _expanded = !_expanded),
                  child: Text(_expanded ? 'Mostrar menos' : 'Mostrar mais'),
                ),
              TextButton.icon(
                key: Key('course-hub-notice-open-${notice.discussionId}'),
                onPressed: widget.onOpen,
                icon: const Icon(Icons.open_in_new, size: 16),
                label: const Text('Abrir no Moodle'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

Future<bool> _openExternalUri(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);

String _clock(int minutes) =>
    '${(minutes ~/ 60).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';
