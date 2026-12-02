import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/auth/auth_user.dart';
import 'package:frequencia_ufmg/data/app_update.dart';
import 'package:frequencia_ufmg/features/settings/app_update_tile.dart';
import 'package:frequencia_ufmg/features/settings/settings_page.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _sha = '57415e4c4488fbd94db26689f2d7839785b95ba00af7873a70eef87419caca81';
final _apk = Uri.parse(
  'https://github.com/Eduardohrs/frequencia-ufmg/releases/download/'
  'v0.0.200/frequencia-ufmg.apk',
);

AppUpdateChecker _checker({String tag = 'v0.0.200'}) => AppUpdateChecker(
  currentVersion: '0.0.158',
  client: MockClient(
    (_) async => http.Response(
      jsonEncode({
        'tag_name': tag,
        'body': 'APK SHA-256: $_sha',
        'assets': [
          {
            'name': 'frequencia-ufmg.apk',
            'browser_download_url': _apk.toString(),
          },
        ],
      }),
      200,
    ),
  ),
);

Widget _host(AppUpdateChecker checker, Future<bool> Function(Uri) openUri) =>
    MaterialApp(
      home: Scaffold(
        body: AppUpdateTile(checker: checker, openUri: openUri),
      ),
    );

void main() {
  testWidgets('offers a newer APK and opens its download', (t) async {
    final opened = <Uri>[];
    await t.pumpWidget(
      _host(_checker(), (uri) async {
        opened.add(uri);
        return true;
      }),
    );
    await t.pumpAndSettle();
    expect(find.text('Nova versão 0.0.200 disponível'), findsOneWidget);
    expect(find.textContaining('SHA-256: 57415e4c4488…'), findsOneWidget);
    await t.tap(find.byKey(const Key('settings-app-update')));
    await t.pumpAndSettle();
    expect(opened, [_apk]);
    expect(find.text('Não foi possível abrir o download.'), findsNothing);
  });

  testWidgets('stays hidden when the app is current', (t) async {
    await t.pumpWidget(_host(_checker(tag: 'v0.0.158'), (_) async => true));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('settings-app-update')), findsNothing);
  });

  testWidgets('says so when the download cannot be opened', (t) async {
    for (final openUri in <Future<bool> Function(Uri)>[
      (_) async => false,
      (_) async => throw StateError('no browser'),
    ]) {
      await t.pumpWidget(_host(_checker(), openUri));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('settings-app-update')));
      await t.pump();
      expect(find.text('Não foi possível abrir o download.'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await t.pumpAndSettle();
    }
  });

  testWidgets('settings shows the update notice on Android builds', (t) async {
    final opened = <Uri>[];
    await t.pumpWidget(
      MaterialApp(
        home: AppSettingsPage(
          user: const AuthUser(id: 'owner', email: 'x@ufmg.br'),
          logger: _Logger(),
          onSignOut: () async {},
          appUpdateChecker: _checker(),
          openExternalUri: (uri) async {
            opened.add(uri);
            return true;
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('settings-app-update')));
    await t.pumpAndSettle();
    expect(opened, [_apk]);
  });
}

final class _Logger implements AppLogger {
  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {}

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async {}
}
