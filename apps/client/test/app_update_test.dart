import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/app_update.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _sha = '57415e4c4488fbd94db26689f2d7839785b95ba00af7873a70eef87419caca81';

Map<String, Object?> _release({
  String tag = 'v0.0.159',
  String body = 'Build 159 / abc / APK SHA-256: $_sha',
  Object? assets,
}) => {
  'tag_name': tag,
  'body': body,
  'assets':
      assets ??
      [
        {'name': 'frequencia-ufmg.apk.sha256', 'browser_download_url': 'x'},
        {
          'name': 'frequencia-ufmg.apk',
          'browser_download_url':
              'https://github.com/Eduardohrs/frequencia-ufmg/releases/download/'
              'v0.0.159/frequencia-ufmg.apk',
        },
      ],
};

AppUpdateChecker _checker(
  Object? payload, {
  String current = '0.0.158',
  int status = 200,
  List<http.Request>? requests,
}) => AppUpdateChecker(
  currentVersion: current,
  client: MockClient((request) async {
    requests?.add(request);
    return http.Response(jsonEncode(payload), status);
  }),
);

void main() {
  test('finds a newer signed APK on the latest release', () async {
    final requests = <http.Request>[];
    final update = await _checker(_release(), requests: requests).check();
    expect(update?.version, '0.0.159');
    expect(update?.sha256, _sha);
    expect(
      update?.apkUri.toString(),
      'https://github.com/Eduardohrs/frequencia-ufmg/releases/download/'
      'v0.0.159/frequencia-ufmg.apk',
    );
    expect(
      requests.single.url.toString(),
      'https://api.github.com/repos/Eduardohrs/frequencia-ufmg/releases/latest',
    );
    expect(requests.single.headers['Accept'], 'application/vnd.github+json');
  });

  test('compares every version part numerically', () async {
    expect(
      await _checker(_release(tag: 'v1.0.0'), current: '0.9.9').check(),
      isNotNull,
    );
    expect(
      await _checker(_release(tag: 'v0.0.10'), current: '0.0.9').check(),
      isNotNull,
    );
    expect(
      await _checker(_release(tag: 'v0.0.158'), current: '0.0.158').check(),
      isNull,
    );
    expect(
      await _checker(_release(tag: 'v0.0.157'), current: '0.0.158').check(),
      isNull,
    );
    expect(
      await _checker(_release(tag: 'v0.1.0'), current: '1.0.0').check(),
      isNull,
    );
  });

  test('stays quiet for unversioned builds without asking GitHub', () async {
    final requests = <http.Request>[];
    for (final current in ['', 'dev', '0.0', 'v0.0.1']) {
      expect(
        await _checker(
          _release(),
          current: current,
          requests: requests,
        ).check(),
        isNull,
      );
    }
    expect(requests, isEmpty);
  });

  test('ignores releases that are not well formed', () async {
    for (final payload in <Object?>[
      _release(tag: '0.0.159'),
      _release(tag: 'v0.0.159-beta'),
      {'body': 'APK SHA-256: $_sha', 'assets': []},
      _release(body: 'no checksum here'),
      _release(body: 'APK SHA-256: ${'A' * 64}'),
      {'tag_name': 'v0.0.159', 'assets': []},
      _release(assets: 'nope'),
      _release(assets: <Object?>[]),
      _release(assets: ['frequencia-ufmg.apk']),
      _release(
        assets: [
          {'name': 'frequencia-ufmg.apk'},
        ],
      ),
      [1, 2],
      'text',
    ]) {
      expect(await _checker(payload).check(), isNull, reason: '$payload');
    }
  });

  test('refuses download links outside this repository on GitHub', () async {
    for (final url in [
      'http://github.com/Eduardohrs/frequencia-ufmg/releases/download/v/a.apk',
      'https://evil.example/Eduardohrs/frequencia-ufmg/releases/download/v/a',
      'https://github.com/someone/else/releases/download/v/a.apk',
      'https://github.com/Eduardohrs/frequencia-ufmg/archive/main.zip',
      'https://[::1',
    ]) {
      final payload = _release(
        assets: [
          {'name': 'frequencia-ufmg.apk', 'browser_download_url': url},
        ],
      );
      expect(await _checker(payload).check(), isNull, reason: url);
    }
  });

  test('never throws when GitHub fails', () async {
    expect(await _checker(_release(), status: 403).check(), isNull);
    final broken = AppUpdateChecker(
      currentVersion: '0.0.1',
      client: MockClient((_) async => http.Response('{not json', 200)),
    );
    expect(await broken.check(), isNull);
    final offline = AppUpdateChecker(
      currentVersion: '0.0.1',
      client: MockClient((_) async => throw http.ClientException('offline')),
    );
    expect(await offline.check(), isNull);
  });

  test('only stamped Android builds check for updates', () {
    final client = MockClient((_) async => http.Response('', 404));
    AppUpdateChecker? build(
      bool web,
      TargetPlatform platform,
      String version,
    ) => appUpdateCheckerFor(
      isWeb: web,
      platform: platform,
      version: version,
      client: () => client,
    );
    final android = build(false, TargetPlatform.android, '0.0.200');
    expect(android?.currentVersion, '0.0.200');
    expect(android?.client, same(client));
    expect(build(true, TargetPlatform.android, '0.0.200'), isNull);
    expect(build(false, TargetPlatform.iOS, '0.0.200'), isNull);
    expect(build(false, TargetPlatform.android, ''), isNull);
  });
}
