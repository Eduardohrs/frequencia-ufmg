import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// The version this build was released as (`--dart-define=APP_VERSION`).
const appReleaseVersion = String.fromEnvironment('APP_VERSION');

/// The checker for this build. The web build is always current, so only an
/// Android APK stamped with its release version looks for a newer one.
AppUpdateChecker? appUpdateCheckerFor({
  required bool isWeb,
  required TargetPlatform platform,
  required String version,
  required http.Client Function() client,
}) => !isWeb && platform == TargetPlatform.android && version.isNotEmpty
    ? AppUpdateChecker(client: client(), currentVersion: version)
    : null;

final class AppUpdate {
  const AppUpdate({
    required this.version,
    required this.apkUri,
    required this.sha256,
  });

  final String version;
  final Uri apkUri;
  final String sha256;
}

/// Looks for a newer signed APK on the public GitHub release. Installing is
/// always the person's choice and Android asks for confirmation; nothing is
/// downloaded or installed silently.
final class AppUpdateChecker {
  AppUpdateChecker({
    required this.client,
    required this.currentVersion,
    this.repository = 'Eduardohrs/frequencia-ufmg',
  });

  final http.Client client;
  final String currentVersion;
  final String repository;

  static final _tag = RegExp(r'^v(\d+)\.(\d+)\.(\d+)$');
  static final _version = RegExp(r'^(\d+)\.(\d+)\.(\d+)$');
  static final _sha = RegExp(r'APK SHA-256: ([0-9a-f]{64})');

  /// Null when this build is current, unversioned, or the release can't be
  /// read; an update check must never get in the way of the app.
  Future<AppUpdate?> check() async {
    final current = _version.firstMatch(currentVersion);
    if (current == null) return null;
    try {
      final response = await client
          .get(
            Uri.https('api.github.com', '/repos/$repository/releases/latest'),
            headers: const {'Accept': 'application/vnd.github+json'},
          )
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return null;
      final body = jsonDecode(response.body);
      if (body is! Map) return null;
      final tag = _tag.firstMatch(body['tag_name'] as String? ?? '');
      final sha = _sha.firstMatch(body['body'] as String? ?? '');
      if (tag == null || sha == null) return null;
      if (!_newer(tag, current)) return null;
      final assets = body['assets'];
      if (assets is! List) return null;
      for (final asset in assets) {
        if (asset is Map && asset['name'] == 'frequencia-ufmg.apk') {
          final uri = Uri.tryParse(
            asset['browser_download_url'] as String? ?? '',
          );
          if (uri == null ||
              uri.scheme != 'https' ||
              uri.host != 'github.com' ||
              !uri.path.startsWith('/$repository/releases/download/')) {
            return null;
          }
          return AppUpdate(
            version: '${tag[1]}.${tag[2]}.${tag[3]}',
            apkUri: uri,
            sha256: sha[1]!,
          );
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static bool _newer(RegExpMatch latest, RegExpMatch current) {
    for (var i = 1; i <= 3; i++) {
      final a = int.parse(latest[i]!);
      final b = int.parse(current[i]!);
      if (a != b) return a > b;
    }
    return false;
  }
}
