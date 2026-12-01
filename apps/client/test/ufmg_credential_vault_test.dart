import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/ufmg_credential_vault.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('stores, reads and forgets the password only on Android', () async {
    final vault = SecureUfmgCredentialVault(android: true);
    expect(vault.isSupported, isTrue);
    expect(await vault.read(), isNull);
    await vault.save(username: 'aluno', password: 'segredo');
    final saved = await vault.read();
    expect(saved?.username, 'aluno');
    expect(saved?.password, 'segredo');
    expect(saved.toString(), isNot(contains('segredo')));
    await vault.forget();
    expect(await vault.read(), isNull);

    final web = SecureUfmgCredentialVault(android: false);
    expect(web.isSupported, isFalse);
    await web.save(username: 'aluno', password: 'segredo');
    expect(await web.read(), isNull);
    await web.forget();
    expect(SecureUfmgCredentialVault().isSupported, isTrue);
  });

  test('an incomplete entry is treated as no saved password', () async {
    FlutterSecureStorage.setMockInitialValues({
      'ufmg_device_username': 'aluno',
    });
    expect(await SecureUfmgCredentialVault(android: true).read(), isNull);
    FlutterSecureStorage.setMockInitialValues({
      'ufmg_device_username': '',
      'ufmg_device_password': 'segredo',
    });
    expect(await SecureUfmgCredentialVault(android: true).read(), isNull);
    FlutterSecureStorage.setMockInitialValues({
      'ufmg_device_username': 'aluno',
      'ufmg_device_password': '',
    });
    expect(await SecureUfmgCredentialVault(android: true).read(), isNull);
  });

  test('silent reconnect logs in once with the saved password', () async {
    final vault = _Vault(
      const UfmgSavedCredential(username: 'aluno', password: 'segredo'),
    );
    final gateway = _Gateway();
    final logger = _Logger();
    expect(
      await silentUfmgReconnect(vault: vault, gateway: gateway, logger: logger),
      isTrue,
    );
    expect(gateway.logins, [('aluno', 'segredo')]);
    expect(logger.events.single.$1, 'ufmg_silent_reconnect_finished');
    expect(logger.events.toString(), isNot(contains('segredo')));
  });

  test('the bound reconnector uses the process-wide vault', () async {
    final previous = ufmgCredentialVault;
    addTearDown(() => ufmgCredentialVault = previous);
    ufmgCredentialVault = _Vault(
      const UfmgSavedCredential(username: 'aluno', password: 'segredo'),
    );
    final gateway = _Gateway();
    expect(await silentUfmgReconnector(gateway, _Logger())(), isTrue);
    expect(gateway.logins, [('aluno', 'segredo')]);
  });

  test('silent reconnect never runs without opt-in or support', () async {
    final gateway = _Gateway();
    expect(
      await silentUfmgReconnect(
        vault: _Vault(null),
        gateway: gateway,
        logger: _Logger(),
      ),
      isFalse,
    );
    expect(
      await silentUfmgReconnect(
        vault: _Vault(
          const UfmgSavedCredential(username: 'a', password: 'b'),
          supported: false,
        ),
        gateway: gateway,
        logger: _Logger(),
      ),
      isFalse,
    );
    final logger = _Logger();
    expect(
      await silentUfmgReconnect(
        vault: _Vault(null, readFails: true),
        gateway: gateway,
        logger: logger,
      ),
      isFalse,
    );
    expect(logger.events.single.$2['reason'], 'vault_failed');
    expect(gateway.logins, isEmpty);
  });

  test('a rejected password is forgotten; other failures keep it', () async {
    final rejected = _Vault(
      const UfmgSavedCredential(username: 'a', password: 'b'),
    );
    expect(
      await silentUfmgReconnect(
        vault: rejected,
        gateway: _Gateway(error: PythonBackendError.ufmgCredentialsInvalid),
        logger: _Logger(),
      ),
      isFalse,
    );
    expect(rejected.forgotten, isTrue);

    final offline = _Vault(
      const UfmgSavedCredential(username: 'a', password: 'b'),
    );
    expect(
      await silentUfmgReconnect(
        vault: offline,
        gateway: _Gateway(error: PythonBackendError.unavailable),
        logger: _Logger(failing: true),
      ),
      isFalse,
    );
    expect(offline.forgotten, isFalse);

    expect(
      await silentUfmgReconnect(
        vault: offline,
        gateway: _Gateway(connected: false),
        logger: _Logger(),
      ),
      isFalse,
    );
  });
}

final class _Vault implements UfmgCredentialVault {
  _Vault(this.saved, {this.supported = true, this.readFails = false});

  final UfmgSavedCredential? saved;
  final bool supported;
  final bool readFails;
  bool forgotten = false;

  @override
  bool get isSupported => supported;

  @override
  Future<UfmgSavedCredential?> read() async {
    if (readFails) throw StateError('keystore');
    return saved;
  }

  @override
  Future<void> save({
    required String username,
    required String password,
  }) async {}

  @override
  Future<void> forget() async => forgotten = true;
}

final class _Gateway implements BackendUFMGSessionGateway {
  _Gateway({this.error, this.connected = true});

  final PythonBackendError? error;
  final bool connected;
  final logins = <(String, String)>[];

  @override
  Future<PythonUFMGSessionStatus> connectUFMG({
    required String username,
    required String password,
  }) async {
    logins.add((username, password));
    if (error case final code?) throw PythonBackendException(code);
    return PythonUFMGSessionStatus(
      connected: connected,
      reauthenticationRequired: false,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Logger implements AppLogger {
  _Logger({this.failing = false});

  final bool failing;
  final events = <(String, Map<String, Object>)>[];

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async {
    if (failing) throw StateError('log');
    events.add((name, parameters ?? const {}));
  }

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async {}
}
