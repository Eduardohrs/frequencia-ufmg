import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../backend/python_backend_transport.dart';
import '../observability/app_logger.dart';

/// Opt-in, device-only storage for the MinhaUFMG password.
///
/// The password is encrypted with a non-exportable Android Keystore key and
/// never leaves the device except in the existing login request. It is never
/// stored by the server and never logged. Only Android offers it: on the web
/// any script running on the page could read it.
abstract interface class UfmgCredentialVault {
  bool get isSupported;

  Future<UfmgSavedCredential?> read();

  Future<void> save({required String username, required String password});

  Future<void> forget();
}

@immutable
final class UfmgSavedCredential {
  const UfmgSavedCredential({required this.username, required this.password});

  final String username;
  final String password;

  @override
  String toString() => 'UfmgSavedCredential(<redacted>)';
}

final class SecureUfmgCredentialVault implements UfmgCredentialVault {
  SecureUfmgCredentialVault({FlutterSecureStorage? storage, bool? android})
    : _storage = storage ?? const FlutterSecureStorage(),
      _android =
          android ??
          (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  static const _usernameKey = 'ufmg_device_username';
  static const _passwordKey = 'ufmg_device_password';

  final FlutterSecureStorage _storage;
  final bool _android;

  @override
  bool get isSupported => _android;

  @override
  Future<UfmgSavedCredential?> read() async {
    if (!_android) return null;
    final username = await _storage.read(key: _usernameKey);
    final password = await _storage.read(key: _passwordKey);
    if (username == null ||
        username.isEmpty ||
        password == null ||
        password.isEmpty) {
      return null;
    }
    return UfmgSavedCredential(username: username, password: password);
  }

  @override
  Future<void> save({
    required String username,
    required String password,
  }) async {
    if (!_android) return;
    await _storage.write(key: _usernameKey, value: username);
    await _storage.write(key: _passwordKey, value: password);
  }

  @override
  Future<void> forget() async {
    if (!_android) return;
    await _storage.delete(key: _usernameKey);
    await _storage.delete(key: _passwordKey);
  }
}

/// Process-wide vault; tests replace it.
UfmgCredentialVault ufmgCredentialVault = SecureUfmgCredentialVault();

/// The silent reconnect bound to the process-wide vault, for sync controllers.
Future<bool> Function() silentUfmgReconnector(
  BackendUFMGSessionGateway gateway,
  AppLogger logger,
) =>
    () => silentUfmgReconnect(
      vault: ufmgCredentialVault,
      gateway: gateway,
      logger: logger,
    );

/// Logs in again with the saved password after UFMG rejected the session.
///
/// Returns true only when a new session was created. A rejected password is
/// forgotten so the app falls back to the normal reconnect screen.
Future<bool> silentUfmgReconnect({
  required UfmgCredentialVault vault,
  required BackendUFMGSessionGateway gateway,
  required AppLogger logger,
}) async {
  if (!vault.isSupported) return false;
  final UfmgSavedCredential? saved;
  try {
    saved = await vault.read();
  } catch (_) {
    _log(logger, 'ufmg_silent_reconnect_skipped', {'reason': 'vault_failed'});
    return false;
  }
  if (saved == null) return false;
  try {
    final status = await gateway.connectUFMG(
      username: saved.username,
      password: saved.password,
    );
    _log(logger, 'ufmg_silent_reconnect_finished', {
      'connected': status.connected,
    });
    return status.connected;
  } on PythonBackendException catch (failure) {
    if (failure.code == PythonBackendError.ufmgCredentialsInvalid) {
      await vault.forget();
    }
    _log(logger, 'ufmg_silent_reconnect_failed', {'code': failure.code.name});
    return false;
  }
}

void _log(AppLogger logger, String event, Map<String, Object> fields) {
  unawaited(
    logger
        .logEvent(event, parameters: {'operation': 'ufmg_session', ...fields})
        .catchError((Object _) {}),
  );
}
