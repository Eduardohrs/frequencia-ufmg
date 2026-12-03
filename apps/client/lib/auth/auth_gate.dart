import '../data/class_offers_source.dart';
import '../data/account_erasure.dart';
import '../data/app_update.dart';
import '../design/course_visuals.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/link.dart';

import 'auth_gateway.dart';
import 'auth_user.dart';
import '../backend/python_backend_transport.dart';
import '../data/academic_repositories.dart';
import '../data/course_grade_snapshot.dart';
import '../data/course_notice_snapshot.dart';
import '../data/identity_verification_cache.dart';
import '../data/moodle_inbox_snapshot.dart';
import '../data/python_overview_repository.dart';
import '../data/study_plan.dart';
import '../data/ufmg_sync_schedule.dart';
import '../features/courses/course_page.dart';
import '../observability/app_logger.dart';
import '../observability/audited_operation.dart';

class AuthGate extends StatefulWidget {
  const AuthGate({
    required this.authGateway,
    required this.logger,
    required this.courseRepositoryFactory,
    this.fallbackCourseRepositoryFactory,
    required this.meetingRepositoryFactory,
    required this.sessionRepositoryFactory,
    this.backendIdentityVerifier,
    this.identityVerificationCache,
    this.attendanceEvaluator,
    this.scheduleGateway,
    this.sessionGateway,
    this.ufmgSessionGateway,
    this.studyPlanSourceFactory,
    this.classOffersSourceFactory,
    this.ufmgSyncSchedule,
    this.academicSyncSchedule,
    this.overviewRepository,
    this.gradeRepositoryFactory,
    this.noticeRepositoryFactory,
    this.moodleInboxRepositoryFactory,
    this.scheduleReadsEnabled = true,
    this.scheduleWritesEnabled = false,
    this.sessionWritesEnabled = false,
    this.overviewReadsEnabled = false,
    this.androidOfflineQueueEnabled = false,
    this.checkpointDeliveryUpdates,
    this.accountErasureFactory,
    this.appUpdateChecker,
    super.key,
  });

  final AuthGateway authGateway;
  final AppLogger logger;
  final CourseRepository Function(String userId) courseRepositoryFactory;
  final CourseRepository Function(String userId)?
  fallbackCourseRepositoryFactory;
  final MeetingRepository Function(String userId) meetingRepositoryFactory;
  final SessionRepository Function(String userId) sessionRepositoryFactory;
  final BackendIdentityVerifier? backendIdentityVerifier;
  final IdentityVerificationCache? identityVerificationCache;
  final BackendAttendanceEvaluator? attendanceEvaluator;
  final BackendScheduleGateway? scheduleGateway;
  final BackendSessionGateway? sessionGateway;
  final BackendUFMGSessionGateway? ufmgSessionGateway;
  final StudyPlanSource Function(String userId)? studyPlanSourceFactory;
  final ClassOffersSource Function(String userId)? classOffersSourceFactory;
  final UFMGSyncScheduleGateway? ufmgSyncSchedule;
  final UFMGSyncScheduleGateway? academicSyncSchedule;
  final AcademicOverviewRepository? overviewRepository;
  final CourseGradeRepository Function(String userId)? gradeRepositoryFactory;
  final CourseNoticeRepository Function(String userId)? noticeRepositoryFactory;
  final MoodleInboxRepository Function(String userId)?
  moodleInboxRepositoryFactory;
  final bool scheduleReadsEnabled;
  final bool scheduleWritesEnabled;
  final bool sessionWritesEnabled;
  final bool overviewReadsEnabled;
  final bool androidOfflineQueueEnabled;
  final Stream<Map<String, Object?>>? checkpointDeliveryUpdates;
  final AppUpdateChecker? appUpdateChecker;

  /// Builds the eraser used by "Excluir conta e dados"; null hides it.
  final AccountErasure Function(String userId)? accountErasureFactory;

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  bool _busy = false;
  String? _error;
  String? _repositoryUserId;
  CourseRepository? _courseRepository;
  CourseRepository? _fallbackCourseRepository;
  MeetingRepository? _meetingRepository;
  SessionRepository? _sessionRepository;
  String? _verifiedBackendUserId;

  void _verifyBackendFor(String userId) {
    final verifier = widget.backendIdentityVerifier;
    if (verifier == null || _verifiedBackendUserId == userId) return;
    _verifiedBackendUserId = userId;
    unawaited(_verifyBackend(verifier, userId));
  }

  Future<void> _verifyBackend(
    BackendIdentityVerifier verifier,
    String userId,
  ) async {
    final cache = widget.identityVerificationCache;
    if (cache != null && await cache.isFresh(userId)) {
      await widget.logger.logEvent('python_backend_identity_skipped_cached');
      return;
    }
    try {
      await verifier.verifyIdentity();
      await widget.logger.logEvent('python_backend_identity_succeeded');
      await cache?.record(userId, DateTime.now().toUtc());
    } catch (error, stackTrace) {
      await widget.logger.recordError(
        error,
        stackTrace,
        context: 'python_backend_identity',
      );
    }
  }

  CourseRepository _repositoryFor(String userId) {
    if (_repositoryUserId != userId) {
      _repositoryUserId = userId;
      _courseRepository = widget.courseRepositoryFactory(userId);
      _fallbackCourseRepository =
          widget.fallbackCourseRepositoryFactory?.call(userId) ??
          _courseRepository;
      _meetingRepository = widget.meetingRepositoryFactory(userId);
      _sessionRepository = widget.sessionRepositoryFactory(userId);
    }
    return _courseRepository!;
  }

  Future<void> _run(
    AuditedOperation operation,
    Future<void> Function() action,
  ) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await runAuditedOperation(
        logger: widget.logger,
        operation: operation,
        action: action,
      );
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Não foi possível entrar. Tente novamente.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AuthUser?>(
      stream: widget.authGateway.authStateChanges,
      initialData: widget.authGateway.currentUser,
      builder: (context, snapshot) {
        final user = snapshot.data;
        if (snapshot.connectionState == ConnectionState.waiting &&
            user == null) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        if (user != null) {
          _verifyBackendFor(user.id);
          return CoursePage(
            repository: _repositoryFor(user.id),
            fallbackCourseRepository: _fallbackCourseRepository,
            meetingRepository: _meetingRepository!,
            sessionRepository: _sessionRepository!,
            user: user,
            logger: widget.logger,
            attendanceEvaluator: widget.attendanceEvaluator,
            scheduleGateway: widget.scheduleGateway,
            sessionGateway: widget.sessionGateway,
            ufmgSessionGateway: widget.ufmgSessionGateway,
            studyPlanSource: widget.studyPlanSourceFactory?.call(user.id),
            classOffersSource: widget.classOffersSourceFactory?.call(user.id),
            ufmgSyncSchedule: widget.ufmgSyncSchedule,
            academicSyncSchedule: widget.academicSyncSchedule,
            overviewRepository: widget.overviewRepository,
            gradeRepository: widget.gradeRepositoryFactory?.call(user.id),
            noticeRepository: widget.noticeRepositoryFactory?.call(user.id),
            moodleInboxRepository: widget.moodleInboxRepositoryFactory?.call(
              user.id,
            ),
            scheduleReadsEnabled: widget.scheduleReadsEnabled,
            scheduleWritesEnabled: widget.scheduleWritesEnabled,
            sessionWritesEnabled: widget.sessionWritesEnabled,
            overviewReadsEnabled: widget.overviewReadsEnabled,
            androidOfflineQueueEnabled: widget.androidOfflineQueueEnabled,
            checkpointDeliveryUpdates: widget.checkpointDeliveryUpdates,
            onDeleteAccount: switch (widget.accountErasureFactory) {
              final factory? => (stopDeviceWork) async {
                await runAuditedOperation<void>(
                  logger: widget.logger,
                  operation: AuditedOperation.accountDeletion,
                  action: () async {
                    // Confirm the Google account first: Firebase refuses to
                    // delete an identity whose sign-in is old, and asking
                    // after the data is gone would strand a signed-in,
                    // empty account if the person closed the prompt.
                    await widget.authGateway.confirmIdentity();
                    await factory(
                      user.id,
                    ).erase(afterBackendAccepted: stopDeviceWork);
                    await widget.authGateway.deleteAccount();
                  },
                );
                if (context.mounted) {
                  CourseVisualHost.of(context, listen: false)?.clear();
                }
              },
              null => null,
            },
            appUpdateChecker: widget.appUpdateChecker,
            onSignOut: () async {
              final confirmed = await showDialog<bool>(
                context: context,
                builder: (context) => AlertDialog(
                  title: const Text('Sair da conta'),
                  content: const Text(
                    'Tem certeza que deseja sair? Você precisará entrar novamente para acessar seus dados.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(false),
                      child: const Text('Cancelar'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.of(context).pop(true),
                      child: const Text('Sair'),
                    ),
                  ],
                ),
              );
              if (confirmed == true && context.mounted) {
                await _run(AuditedOperation.logout, widget.authGateway.signOut);
                if (context.mounted && widget.authGateway.currentUser == null) {
                  CourseVisualHost.of(context, listen: false)?.clear();
                }
              }
            },
          );
        }
        _verifiedBackendUserId = null;
        return Scaffold(
          appBar: AppBar(title: const Text('Frequência UFMG')),
          body: Center(
            child: SingleChildScrollView(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: _signedOut(context),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _signedOut(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            borderRadius: BorderRadius.circular(26),
          ),
          child: Icon(
            Icons.school_outlined,
            size: 48,
            color: Theme.of(context).colorScheme.primary,
          ),
        ),
        const SizedBox(height: 20),
        Text(
          'Seu controle de presença',
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        const SizedBox(height: 8),
        const Text(
          'Acompanhe faltas, aulas e prazos das suas disciplinas da UFMG. '
          'Entre com sua conta Google para sincronizar Android e web.',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 24),
        FilledButton.icon(
          onPressed: _busy
              ? null
              : () => _run(
                  AuditedOperation.googleSignIn,
                  widget.authGateway.signInWithGoogle,
                ),
          icon: _busy
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.login),
          label: const Text('Entrar com Google'),
        ),
        const SizedBox(height: 24),
        Link(
          uri: Uri.parse(
            'https://github.com/Eduardohrs/frequencia-ufmg/releases/latest/download/frequencia-ufmg.apk',
          ),
          builder: (context, follow) => TextButton.icon(
            onPressed: follow,
            icon: const Icon(Icons.android),
            label: const Text('Baixar para Android'),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 16),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
      ],
    );
  }
}
