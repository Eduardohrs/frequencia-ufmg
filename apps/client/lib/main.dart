import 'package:shared_preferences/shared_preferences.dart';
import 'data/ufmg_credential_vault.dart';
import 'data/account_erasure.dart';
import 'data/material_file_cache_factory.dart';
import 'package:http/http.dart' as http;
import 'data/app_update.dart';
import 'dart:async';

import 'features/navigation/product_navigation.dart';

import 'package:flutter_localizations/flutter_localizations.dart';

import 'design/course_visuals.dart';
import 'features/ufmg/academic_sync_host.dart';
import 'data/first_checkpoint.dart';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:timezone/data/latest.dart' as tz_data;

import 'auth/auth_gate.dart';
import 'auth/auth_gateway.dart';
import 'auth/firebase_auth_gateway.dart';
import 'backend/firebase_python_backend.dart';
import 'backend/cached_schedule_gateway.dart';
import 'backend/python_backend_transport.dart';
import 'data/academic_repositories.dart';
import 'data/academic_agenda.dart';
import 'data/course_grade_snapshot.dart';
import 'data/course_notice_snapshot.dart';
import 'data/document_store.dart';
import 'data/firebase_document_store.dart';
import 'data/identity_verification_cache.dart';
import 'data/moodle_inbox_snapshot.dart';
import 'data/cached_academic_overview_repository.dart';
import 'data/firebase_current_user.dart';
import 'data/firebase_course_repository.dart';
import 'data/class_offers_source.dart';
import 'data/class_offers_watch.dart';
import 'data/firebase_class_offers_documents.dart';
import 'data/firebase_study_plan_reader.dart';
import 'data/firestore_configuration.dart';
import 'data/python_course_repository.dart';
import 'data/python_overview_repository.dart';
import 'data/repository_academic_overview.dart';
import 'data/shared_preferences_academic_overview_cache.dart';
import 'data/shared_preferences_schedule_cache.dart';
import 'data/study_plan.dart';
import 'data/ufmg_sync_schedule.dart';
import 'design/app_theme.dart';
import 'firebase_options.dart';
import 'observability/app_logger.dart';
import 'observability/error_reporting.dart';
import 'observability/firebase_logger_composition.dart';
import 'observability/resilient_app_logger.dart';

typedef AuthGatewayFactory = AuthGateway Function();
typedef AppLoggerFactory = AppLogger Function();
typedef MainCourseRepositoryFactory =
    CourseRepository Function(String userId, AppLogger logger);
typedef MainMeetingRepositoryFactory =
    MeetingRepository Function(String userId, AppLogger logger);
typedef MainSessionRepositoryFactory =
    SessionRepository Function(String userId, AppLogger logger);
typedef BackendIdentityVerifierFactory = BackendIdentityVerifier? Function();

@visibleForTesting
AuthGatewayFactory authGatewayFactory = FirebaseAuthGateway.new;

@visibleForTesting
AppLoggerFactory appLoggerFactory = createFirebaseLogger;

@visibleForTesting
MainCourseRepositoryFactory courseRepositoryFactory =
    createFirebaseCourseRepository;

@visibleForTesting
MainMeetingRepositoryFactory meetingRepositoryFactory =
    createFirebaseMeetingRepository;

@visibleForTesting
MainSessionRepositoryFactory sessionRepositoryFactory =
    createFirebaseSessionRepository;

@visibleForTesting
BackendIdentityVerifierFactory backendIdentityVerifierFactory =
    createFirebasePythonBackendVerifier;

@visibleForTesting
MainCourseRepositoryFactory resolveCourseRepositoryFactory(
  BackendIdentityVerifier? backend,
) => backend is BackendCourseGateway
    ? (String _, AppLogger logger) => PythonCourseRepository(
        gateway: backend as BackendCourseGateway,
        logger: logger,
      )
    : courseRepositoryFactory;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  tz_data.initializeTimeZones();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  if (kIsWeb) {
    // coverage:ignore-start
    FirebaseFirestore.instance.settings = firestoreWebSettings;
    // coverage:ignore-end
  }
  final logger = ResilientAppLogger(appLoggerFactory());
  final backend = backendIdentityVerifierFactory();
  if (backend case BackendWarmUp warmUp) {
    // Cold start: prime App Check in the background so the first authenticated
    // backend call does not wait for the provider exchange.
    unawaited(warmUp.warmUp().catchError((Object _) => ''));
  }
  final effectiveCourseRepositoryFactory = resolveCourseRepositoryFactory(
    backend,
  );
  final overviewRepository = backend is BackendOverviewGateway
      ? CachedAcademicOverviewRepository(
          remote: CurrentUserAcademicOverviewRepository(
            currentUserId: currentFirebaseUserId,
            // These closures only compose the Firebase plugin boundary. The
            // aggregate behavior is covered with injected repositories.
            // coverage:ignore-start
            courseRepositoryFor: (userId) =>
                courseRepositoryFactory(userId, logger),
            sessionRepositoryFor: (userId) =>
                sessionRepositoryFactory(userId, logger),
            dateRepositoryFor: (userId) => FirestoreAcademicDateRepository(
              userId: userId,
              store: TimeoutDocumentStore(
                FirebaseDocumentStore(FirebaseFirestore.instance),
              ),
              logger: logger,
            ),
            // coverage:ignore-end
            logger: logger,
          ),
          cache: SharedPreferencesAcademicOverviewCache(),
          currentUserId: currentFirebaseUserId,
          logger: logger,
        )
      : null;
  final scheduleGateway = backend is BackendScheduleGateway
      ? CachedScheduleGateway(
          remote: backend as BackendScheduleGateway,
          cache: SharedPreferencesScheduleCache(),
          currentUserId: currentFirebaseUserId,
          logger: logger,
        )
      : null;
  configureErrorReporting(logger);
  runApp(
    FrequenciaUFMGApp(
      authGateway: authGatewayFactory(),
      logger: logger,
      courseRepositoryFactory: (userId) =>
          effectiveCourseRepositoryFactory(userId, logger),
      fallbackCourseRepositoryFactory: (userId) =>
          courseRepositoryFactory(userId, logger),
      meetingRepositoryFactory: (userId) =>
          meetingRepositoryFactory(userId, logger),
      sessionRepositoryFactory: (userId) =>
          sessionRepositoryFactory(userId, logger),
      backendIdentityVerifier: backend,
      attendanceEvaluator: backend is BackendAttendanceEvaluator
          ? backend as BackendAttendanceEvaluator
          : null,
      scheduleGateway: scheduleGateway,
      sessionGateway: backend is BackendSessionGateway
          ? backend as BackendSessionGateway
          : null,
      ufmgSessionGateway: backend is BackendUFMGSessionGateway
          ? backend as BackendUFMGSessionGateway
          : null,
      // coverage:ignore-start
      studyPlanSourceFactory: backend is BackendUFMGSessionGateway
          ? (userId) => StudyPlanSource(
              FirebaseStudyPlanReader(FirebaseFirestore.instance, userId),
            )
          : null,
      // coverage:ignore-end
      // coverage:ignore-start
      classOffersSourceFactory: backend is BackendClassOffersGateway
          ? (userId) => createClassOffersSource(
              userId,
              backend!,
              logger,
              !kIsWeb && defaultTargetPlatform == TargetPlatform.android
                  ? DeviceClassOffersWatch(userId, SharedPreferencesAsync())
                  : null,
            )
          : null,
      // coverage:ignore-end
      ufmgSyncSchedule: backend is BackendUFMGSessionGateway
          ? UFMGSyncSchedule()
          : null,
      academicSyncSchedule: backend is BackendUnifiedAcademicSyncGateway
          ? UFMGSyncSchedule.academic()
          : null,
      overviewRepository: overviewRepository,
      // coverage:ignore-start
      gradeRepositoryFactory: (userId) =>
          createFirebaseCourseGradeRepository(userId, logger),
      noticeRepositoryFactory: (userId) =>
          createFirebaseCourseNoticeRepository(userId, logger),
      moodleInboxRepositoryFactory: (userId) =>
          createFirebaseMoodleInboxRepository(userId, logger),
      // coverage:ignore-end
      scheduleReadsEnabled: false,
      scheduleWritesEnabled: pythonScheduleWritesEnabled,
      sessionWritesEnabled: pythonSessionWritesEnabled,
      overviewReadsEnabled: pythonOverviewReadsEnabled,
      checkpointDeliveryUpdates:
          !kIsWeb && defaultTargetPlatform == TargetPlatform.android
          ? FirstCheckpointGateway.deliveryUpdates
          : null,
      androidOfflineQueueEnabled:
          !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
      // coverage:ignore-start
      accountErasureFactory: (userId) => AccountErasure(
        userId: userId,
        store: TimeoutDocumentStore(
          FirebaseDocumentStore(FirebaseFirestore.instance),
        ),
        backend: backend is BackendAccountGateway
            ? backend as BackendAccountGateway
            : null,
        localCleanup: [
          ufmgCredentialVault.forget,
          () => clearAccountPreferences(SharedPreferencesAsync(), userId),
          () => clearAccountMaterials(createMaterialFileCache(userId)),
        ],
      ),
      // coverage:ignore-end
      appUpdateChecker: appUpdateCheckerFor(
        isWeb: kIsWeb,
        platform: defaultTargetPlatform,
        version: appReleaseVersion,
        client: http.Client.new,
      ),
    ),
  );
  await logger.logEvent('app_started');
}

// coverage:ignore-start
// Composes the Firebase plugins; the pieces are tested with fakes.
ClassOffersSource createClassOffersSource(
  String userId,
  BackendIdentityVerifier backend,
  AppLogger logger,
  ClassOffersWatch? watch,
) => ClassOffersSource(
  documents: FirebaseClassOffersDocuments(FirebaseFirestore.instance, userId),
  gateway: backend as BackendClassOffersGateway,
  logger: logger,
  reconnect: backend is BackendUFMGSessionGateway
      ? silentUfmgReconnector(backend as BackendUFMGSessionGateway, logger)
      : null,
  studyPlan: StudyPlanSource(
    FirebaseStudyPlanReader(FirebaseFirestore.instance, userId),
  ),
  watch: watch,
);

/// Entrypoint of the headless engine the Android class-offers worker starts.
@pragma('vm:entry-point')
Future<void> classOffersBackground() async {
  WidgetsFlutterBinding.ensureInitialized();
  AppLogger logger() => ResilientAppLogger(appLoggerFactory());
  await runClassOffersBackground(
    logger: logger,
    build: (userId) async {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
      final user = await FirebaseAuth.instance.authStateChanges().first;
      final backend = backendIdentityVerifierFactory();
      if (user?.uid != userId || backend is! BackendClassOffersGateway) {
        return null;
      }
      final watch = DeviceClassOffersWatch(userId, SharedPreferencesAsync());
      return (
        createClassOffersSource(userId, backend!, logger(), watch),
        watch,
      );
    },
  );
}
// coverage:ignore-end

class FrequenciaUFMGApp extends StatelessWidget {
  const FrequenciaUFMGApp({
    required this.authGateway,
    required this.logger,
    required this.courseRepositoryFactory,
    this.fallbackCourseRepositoryFactory,
    required this.meetingRepositoryFactory,
    required this.sessionRepositoryFactory,
    this.backendIdentityVerifier,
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
  Widget build(BuildContext context) {
    return ProductNavigation(
      builder: (navigation) => MaterialApp(
        navigatorObservers: [navigation.observer],
        title: 'Frequência UFMG',
        locale: const Locale('pt', 'BR'),
        supportedLocales: const [Locale('pt', 'BR')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
          child: CourseVisualHost(
            child: navigation.frame(context, AcademicSyncHost(child: child!)),
          ),
        ),
        theme: AppTheme.light(),
        darkTheme: AppTheme.dark(),
        highContrastTheme: AppTheme.light(highContrast: true),
        highContrastDarkTheme: AppTheme.dark(highContrast: true),
        themeMode: ThemeMode.system,
        home: AuthGate(
          authGateway: authGateway,
          logger: logger,
          courseRepositoryFactory: courseRepositoryFactory,
          fallbackCourseRepositoryFactory: fallbackCourseRepositoryFactory,
          meetingRepositoryFactory: meetingRepositoryFactory,
          sessionRepositoryFactory: sessionRepositoryFactory,
          backendIdentityVerifier: backendIdentityVerifier,
          identityVerificationCache:
              SharedPreferencesIdentityVerificationCache(),
          attendanceEvaluator: attendanceEvaluator,
          scheduleGateway: scheduleGateway,
          sessionGateway: sessionGateway,
          ufmgSessionGateway: ufmgSessionGateway,
          studyPlanSourceFactory: studyPlanSourceFactory,
          classOffersSourceFactory: classOffersSourceFactory,
          ufmgSyncSchedule: ufmgSyncSchedule,
          academicSyncSchedule: academicSyncSchedule,
          overviewRepository: overviewRepository,
          gradeRepositoryFactory: gradeRepositoryFactory,
          noticeRepositoryFactory: noticeRepositoryFactory,
          moodleInboxRepositoryFactory: moodleInboxRepositoryFactory,
          scheduleReadsEnabled: scheduleReadsEnabled,
          scheduleWritesEnabled: scheduleWritesEnabled,
          sessionWritesEnabled: sessionWritesEnabled,
          overviewReadsEnabled: overviewReadsEnabled,
          androidOfflineQueueEnabled: androidOfflineQueueEnabled,
          checkpointDeliveryUpdates: checkpointDeliveryUpdates,
          accountErasureFactory: accountErasureFactory,
          appUpdateChecker: appUpdateChecker,
        ),
      ),
    );
  }
}
