import '../backend/python_backend_transport.dart';
import '../observability/app_logger.dart';
import '../observability/audited_operation.dart';
import 'class_offers.dart';
import 'class_offers_watch.dart';
import 'study_plan.dart';

/// Raw access to the two class-offer documents of one user.
abstract interface class ClassOffersDocuments {
  Future<String?> readSnapshotJson();

  Future<String?> readPreferencesJson();

  Future<void> writePreferencesJson(String json);
}

enum OffersRefreshOutcome { updated, needsUfmgLogin, failed }

final class ClassOffersState {
  const ClassOffersState({required this.preferences, this.snapshot});

  final OfferPreferences preferences;

  /// Null until the first successful refresh.
  final ClassOffersSnapshot? snapshot;
}

/// Loads, refreshes and saves class offers for the offers screens.
final class ClassOffersSource {
  ClassOffersSource({
    required ClassOffersDocuments documents,
    required BackendClassOffersGateway gateway,
    required AppLogger logger,
    Future<bool> Function()? reconnect,
    StudyPlanSource? studyPlan,
    ClassOffersWatch? watch,
  }) : _documents = documents,
       _gateway = gateway,
       _logger = logger,
       _reconnect = reconnect,
       _studyPlan = studyPlan,
       _watch = watch;

  /// The server reads at least one report per call, and one call may be spent
  /// finding out that the UFMG session expired.
  static const _maxCalls = maxFollowedReports + 1;

  final ClassOffersDocuments _documents;
  final BackendClassOffersGateway _gateway;
  final AppLogger _logger;
  final Future<bool> Function()? _reconnect;
  final StudyPlanSource? _studyPlan;
  final ClassOffersWatch? _watch;

  /// Whether this device can notify about new offers.
  bool get supportsNotifications => _watch != null;

  Future<ClassOffersState> load() async {
    final preferences = await _documents.readPreferencesJson();
    final snapshot = await _documents.readSnapshotJson();
    final parsed = preferences == null
        ? const OfferPreferences()
        : OfferPreferences.fromJson(preferences);
    await _schedule(parsed);
    return ClassOffersState(
      preferences: parsed,
      snapshot: snapshot == null
          ? null
          : ClassOffersSnapshot.fromJson(snapshot),
    );
  }

  Future<void> save(OfferPreferences preferences) async {
    await runAuditedOperation(
      logger: _logger,
      operation: AuditedOperation.classOffersPreferencesSave,
      action: () => _documents.writePreferencesJson(preferences.toJson()),
    );
    await _schedule(preferences);
  }

  /// Schedules the check from the saved preferences, for an account that just
  /// signed in and has not opened the offers yet.
  Future<void> restoreSchedule() => _deviceStep((watch) async {
    final saved = await _documents.readPreferencesJson();
    if (saved == null) return;
    await watch.configure(
      enabled: OfferPreferences.fromJson(saved).wantsNotifications,
    );
  });

  /// Whether a tapped notification asked for the offers screen; true once.
  Future<bool> takeOpenRequest() async {
    var requested = false;
    await _deviceStep((watch) async {
      requested = await watch.takeOpenRequest();
    });
    return requested;
  }

  /// Records that [state]'s news were on screen, so they are not notified.
  Future<void> markShown(ClassOffersState state) async {
    final snapshot = state.snapshot;
    if (snapshot == null) return;
    await _deviceStep(
      (watch) => watch.markNotified(
        state.preferences.unseen(snapshot).map((change) => change.id),
      ),
    );
  }

  Future<void> _schedule(OfferPreferences preferences) => _deviceStep(
    (watch) => watch.configure(enabled: preferences.wantsNotifications),
  );

  /// Notifications are optional: their failures never block the offers.
  Future<void> _deviceStep(
    Future<void> Function(ClassOffersWatch watch) step,
  ) async {
    final watch = _watch;
    if (watch == null) return;
    try {
      await step(watch);
    } catch (error) {
      await _logger.logEvent(
        'class_offers_watch_failed',
        parameters: {'failure': error.runtimeType.toString()},
      );
    }
  }

  /// Asks the backend to read stale maps, logging in again with the saved
  /// UFMG password when the session expired.
  Future<OffersRefreshOutcome> refresh({bool force = false}) async {
    try {
      await runAuditedOperation(
        logger: _logger,
        operation: AuditedOperation.classOffersRefresh,
        action: () => _refresh(force),
      );
      return OffersRefreshOutcome.updated;
    } on PythonBackendException catch (error) {
      return error.code == PythonBackendError.ufmgReauthenticationRequired
          ? OffersRefreshOutcome.needsUfmgLogin
          : OffersRefreshOutcome.failed;
    } catch (_) {
      return OffersRefreshOutcome.failed;
    }
  }

  Future<void> _refresh(bool force) async {
    var reconnected = false;
    for (var call = 0; call < _maxCalls; call += 1) {
      try {
        final pending = await _gateway.refreshClassOffers(force: force);
        // A forced refresh stays forced: the server skips what it just read.
        if (pending == 0) return;
      } on PythonBackendException catch (error) {
        final reconnect = _reconnect;
        if (error.code != PythonBackendError.ufmgReauthenticationRequired ||
            reconnected ||
            reconnect == null ||
            !await reconnect()) {
          rethrow;
        }
        reconnected = true;
      }
    }
  }

  /// Activity codes planned for [term] (`2027/1`) in the current study plan;
  /// empty when the plan is unavailable.
  Future<Map<String, String>> plannedActivities(String term) async {
    final source = _studyPlan;
    if (source == null) return const {};
    try {
      final plan = (await source.load()).snapshot?.plans.firstOrNull;
      return {
        for (final semester in plan?.semesters ?? const <StudyPlanSemester>[])
          if (semester.term.replaceAll('-', '/') == term)
            for (final activity in semester.activities)
              activity.code.split('-').last: activity.title,
      };
    } catch (_) {
      return const {};
    }
  }
}
