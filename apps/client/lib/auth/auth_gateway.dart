import 'auth_user.dart';

abstract interface class AuthGateway {
  AuthUser? get currentUser;

  Stream<AuthUser?> get authStateChanges;

  Future<void> signInWithGoogle();

  Future<void> signOut();

  /// Asks the person to confirm their Google account again, so that a
  /// [deleteAccount] right after it is not refused for an old sign-in.
  /// Throws [IdentityNotConfirmed] when they close the prompt.
  Future<void> confirmIdentity();

  /// Permanently deletes the sign-in identity. May ask the person to confirm
  /// their Google account again when the last sign-in is not recent.
  Future<void> deleteAccount();
}

/// The person closed the account confirmation; nothing was changed.
final class IdentityNotConfirmed implements Exception {}
