import 'dart:async';

import 'package:frequencia_ufmg/data/ufmg_credential_vault.dart';

/// Widget tests run with an Android target platform but without the secure
/// storage plugin; keep the optional device password off unless a test opts in.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  ufmgCredentialVault = SecureUfmgCredentialVault(android: false);
  await testMain();
}
