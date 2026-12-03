import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/class_offers.dart';
import 'package:frequencia_ufmg/data/class_offers_source.dart';
import 'package:frequencia_ufmg/data/class_offers_watch.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'helpers/class_offers_fixture.dart';

const _reauth = PythonBackendException(
  PythonBackendError.ufmgReauthenticationRequired,
);

ClassOffersSource _source(
  FakeOfferDocuments documents,
  ClassOffersWatch watch, [
  List<Object>? answers,
]) => ClassOffersSource(
  documents: documents,
  gateway: FakeOffersGateway(answers),
  logger: SilentLogger(),
  watch: watch,
);

FakeOfferDocuments _documents({int changes = 1}) => FakeOfferDocuments(
  preferences: preferencesJson(),
  snapshot: snapshotJson(
    changes: [for (var i = 0; i < changes; i++) changeJson(id: 'c$i')],
  ),
);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late List<MethodCall> calls;

  setUp(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    calls = [];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      classOffersChannel,
      (call) async {
        calls.add(call);
        return call.method == 'begin' ? 'user-1' : null;
      },
    );
  });

  tearDown(
    () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
      classOffersChannel,
      null,
    ),
  );

  DeviceClassOffersWatch device() =>
      DeviceClassOffersWatch('user-1', SharedPreferencesAsync());

  test('schedules through the device and remembers what it told', () async {
    final watch = device();

    await watch.configure(enabled: true);
    expect(calls.single.arguments, {'userId': 'user-1', 'enabled': true});
    expect(await watch.loginNoticeShown(), isFalse);
    await watch.setLoginNoticeShown(true);
    expect(await watch.loginNoticeShown(), isTrue);
    await watch.markNotified(['a', 'b']);
    await watch.markNotified(['b']);
    expect(await watch.notified(), {'a', 'b'});
    await watch.markNotified([for (var i = 0; i < 300; i++) 'n$i']);
    expect(await watch.notified(), hasLength(300));
    expect(await watch.notified(), isNot(contains('a')));
    // Account erasure removes keys that carry the user id as a segment.
    expect(
      await SharedPreferencesAsync().getKeys(),
      everyElement(endsWith('.user-1')),
    );
  });

  test('asks the device once for a tapped notification', () async {
    var tapped = true;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      classOffersChannel,
      (call) async {
        if (call.method != 'takeOpen') return null;
        final answer = tapped;
        tapped = false;
        return answer;
      },
    );
    final source = _source(FakeOfferDocuments(), device());

    expect(await source.takeOpenRequest(), isTrue);
    expect(await source.takeOpenRequest(), isFalse);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      classOffersChannel,
      (_) async => null,
    );
    expect(await source.takeOpenRequest(), isFalse);
  });

  test('restores the schedule from the saved preferences', () async {
    await _source(FakeOfferDocuments(), device()).restoreSchedule();
    expect(calls, isEmpty);

    await _source(_documents(), device()).restoreSchedule();
    expect((calls.single.arguments as Map)['enabled'], isTrue);
  });

  test('notifies each wanted change once', () async {
    final documents = _documents(changes: 8);
    final watch = device();
    final notices = <(String, String)>[];
    Future<void> check() => runClassOffersCheck(
      source: _source(documents, watch),
      watch: watch,
      notify: (title, body) async => notices.add((title, body)),
    );

    await check();
    await check();

    expect(notices.single.$1, '8 novidades na oferta de turmas');
    expect(notices.single.$2.split('\n'), hasLength(7));
    expect(notices.single.$2, endsWith('e mais 2'));
    documents.snapshot = snapshotJson(changes: [changeJson(id: 'late')]);
    await check();
    expect(notices.last.$1, 'Novidade na oferta de turmas');
    expect(notices.last.$2, startsWith('DCC002 TA · Turma nova'));
  });

  test('keeps news pending when the notification cannot be shown', () async {
    final watch = device();

    await expectLater(
      runClassOffersCheck(
        source: _source(_documents(), watch),
        watch: watch,
        notify: (_, _) async => throw PlatformException(code: 'blocked'),
      ),
      throwsA(isA<PlatformException>()),
    );
    expect(await watch.notified(), isEmpty);
  });

  test('asks once to reconnect UFMG until a check works again', () async {
    final documents = FakeOfferDocuments(preferences: preferencesJson());
    final watch = device();
    final titles = <String>[];
    Future<void> check(Object answer) => runClassOffersCheck(
      source: _source(documents, watch, [answer]),
      watch: watch,
      notify: (title, _) async => titles.add(title),
    );

    await check(_reauth);
    await check(_reauth);
    expect(titles, ['Oferta de turmas parada']);
    await check(const PythonBackendException(PythonBackendError.unavailable));
    expect(await watch.loginNoticeShown(), isTrue);
    await check(0);
    expect(await watch.loginNoticeShown(), isFalse);
  });

  test('does nothing once notifications are off and cancels', () async {
    final watch = device();
    final gateway = FakeOffersGateway();

    await runClassOffersCheck(
      source: ClassOffersSource(
        documents: FakeOfferDocuments(),
        gateway: gateway,
        logger: SilentLogger(),
        watch: watch,
      ),
      watch: watch,
      notify: (_, _) async => fail('nothing to tell'),
    );

    expect(gateway.forced, isEmpty);
    expect((calls.single.arguments as Map)['enabled'], isFalse);
  });

  test('news already on screen are not notified', () async {
    final watch = device();
    final source = _source(_documents(), watch);

    await source.markShown(await source.load());
    await source.markShown(
      const ClassOffersState(preferences: OfferPreferences()),
    );

    expect(source.supportsNotifications, isTrue);
    expect(await watch.notified(), {'c0'});
  });

  test('a device failure never blocks the offers', () async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      classOffersChannel,
      (_) async => throw PlatformException(code: 'schedule_failed'),
    );
    final documents = _documents();
    final source = _source(documents, device());

    await source.save((await source.load()).preferences);

    expect(documents.written, hasLength(1));
  });

  group('headless entrypoint', () {
    test('runs a check for the signed-in account', () async {
      await runClassOffersBackground(
        logger: SilentLogger.new,
        build: (userId) async {
          expect(userId, 'user-1');
          final watch = device();
          return (_source(_documents(), watch), watch);
        },
      );

      expect(calls.map((c) => c.method), [
        'begin',
        'configure',
        'configure',
        'notify',
        'done',
      ]);
    });

    test('cancels the schedule of another account', () async {
      await runClassOffersBackground(
        logger: SilentLogger.new,
        build: (_) async => null,
      );

      expect(calls.map((c) => c.method), ['begin', 'configure', 'done']);
      expect((calls[1].arguments as Map)['enabled'], isFalse);
    });

    test('records the stage of a failure and finishes', () async {
      final logger = _Errors();
      await runClassOffersBackground(
        logger: () => logger,
        build: (_) async => throw StateError('no firebase'),
      );
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        classOffersChannel,
        (call) async {
          calls.add(call);
          if (call.method == 'notify') {
            throw PlatformException(code: 'notifications_blocked');
          }
          return call.method == 'begin' ? 'user-1' : null;
        },
      );
      await runClassOffersBackground(
        logger: () => logger,
        build: (_) async {
          final watch = device();
          return (_source(_documents(), watch), watch);
        },
      );

      expect(logger.stages, ['initialize', 'notify']);
      expect(calls.last.method, 'done');
    });
  });
}

final class _Errors implements AppLogger {
  final stages = <Object?>[];

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async {
    if (context == 'class_offers_background') stages.add(parameters?['stage']);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}
