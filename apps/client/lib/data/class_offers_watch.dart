import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../observability/app_logger.dart';
import '../observability/audited_operation.dart' show newCorrelationId;
import '../observability/operation_diagnostics.dart';
import 'class_offers_source.dart';

const classOffersChannel = MethodChannel('br.ufmg.frequencia/class_offers');

/// The device side of new-offer notifications: the periodic Android check and
/// what it has already told the user.
abstract interface class ClassOffersWatch {
  /// Schedules or cancels the periodic check.
  Future<void> configure({required bool enabled});

  /// Whether a tapped notification asked for the offers screen; true once.
  Future<bool> takeOpenRequest();

  Future<Set<String>> notified();

  Future<void> markNotified(Iterable<String> ids);

  Future<bool> loginNoticeShown();

  Future<void> setLoginNoticeShown(bool shown);
}

final class DeviceClassOffersWatch implements ClassOffersWatch {
  DeviceClassOffersWatch(this.userId, this._preferences);

  static const _kept = 300;

  final String userId;
  final SharedPreferencesAsync _preferences;

  // The user id is a key segment so that account erasure removes these.
  String get _notifiedKey => 'class_offers.notified.$userId';
  String get _loginKey => 'class_offers.login_notice.$userId';

  @override
  Future<void> configure({required bool enabled}) => classOffersChannel
      .invokeMethod('configure', {'userId': userId, 'enabled': enabled});

  @override
  Future<bool> takeOpenRequest() async =>
      await classOffersChannel.invokeMethod<bool>('takeOpen', {
        'userId': userId,
      }) ??
      false;

  @override
  Future<Set<String>> notified() async => {
    ...?await _preferences.getStringList(_notifiedKey),
  };

  @override
  Future<void> markNotified(Iterable<String> ids) async {
    final known = await notified();
    final added = ids.where((id) => !known.contains(id)).toList();
    if (added.isEmpty) return;
    final all = [...known, ...added];
    await _preferences.setStringList(
      _notifiedKey,
      all.sublist(all.length > _kept ? all.length - _kept : 0),
    );
  }

  @override
  Future<bool> loginNoticeShown() async =>
      await _preferences.getBool(_loginKey) ?? false;

  @override
  Future<void> setLoginNoticeShown(bool shown) =>
      _preferences.setBool(_loginKey, shown);
}

typedef OfferNotifier = Future<void> Function(String title, String body);

/// One periodic check: refresh the followed maps and tell the user about the
/// changes they asked for and have not seen.
Future<void> runClassOffersCheck({
  required ClassOffersSource source,
  required ClassOffersWatch watch,
  required OfferNotifier notify,
}) async {
  // Loading also cancels the schedule once notifications are no longer wanted.
  if (!(await source.load()).preferences.wantsNotifications) return;
  final outcome = await source.refresh();
  if (outcome == OffersRefreshOutcome.needsUfmgLogin) {
    if (!await watch.loginNoticeShown()) {
      await notify(
        'Oferta de turmas parada',
        'Conecte a conta UFMG no app para voltar a receber avisos.',
      );
      await watch.setLoginNoticeShown(true);
    }
  } else if (outcome == OffersRefreshOutcome.updated) {
    await watch.setLoginNoticeShown(false);
  }
  final state = await source.load();
  final snapshot = state.snapshot;
  if (snapshot == null) return;
  final known = await watch.notified();
  final fresh = [
    for (final change in state.preferences.unseen(snapshot))
      if (!known.contains(change.id)) change,
  ];
  if (fresh.isEmpty) return;
  const shown = 6;
  await notify(
    fresh.length == 1
        ? 'Novidade na oferta de turmas'
        : '${fresh.length} novidades na oferta de turmas',
    [
      for (final change in fresh.take(shown))
        '${change.code} ${change.turma} · ${change.summary}',
      if (fresh.length > shown) 'e mais ${fresh.length - shown}',
    ].join('\n'),
  );
  await watch.markNotified(fresh.map((change) => change.id));
}

/// Body of the headless engine started by the Android worker. [build] returns
/// null when [userId] is no longer the signed-in account.
Future<void> runClassOffersBackground({
  required Future<(ClassOffersSource, ClassOffersWatch)?> Function(
    String userId,
  )
  build,
  required AppLogger Function() logger,
}) async {
  final stopwatch = Stopwatch()..start();
  final operationId = newCorrelationId('class_offers_background');
  var stage = 'begin';
  try {
    final userId = await classOffersChannel.invokeMethod<String>('begin');
    stage = 'initialize';
    final parts = await build(userId!);
    if (parts == null) {
      stage = 'cancel';
      await classOffersChannel.invokeMethod('configure', {
        'userId': userId,
        'enabled': false,
      });
    } else {
      stage = 'check';
      await runClassOffersCheck(
        source: parts.$1,
        watch: parts.$2,
        notify: (title, body) async {
          stage = 'notify';
          await classOffersChannel.invokeMethod('notify', {
            'title': title,
            'body': body,
          });
          stage = 'check';
        },
      );
    }
  } catch (error, stack) {
    // The next period tries again.
    recordOperationalFailure(
      logger(),
      error,
      stack,
      'class_offers_background',
      {
        'operation_id': operationId,
        'stage': stage,
        'duration_ms': stopwatch.elapsedMilliseconds,
      },
      failureCode: 'class_offers_background_failed',
    );
  } finally {
    await classOffersChannel.invokeMethod('done');
  }
}
