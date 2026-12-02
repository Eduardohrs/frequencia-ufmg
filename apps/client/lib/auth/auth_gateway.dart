import 'auth_user.dart';

abstract interface class AuthGateway {
  AuthUser? get currentUser;

  Stream<AuthUser?> get authStateChanges;

  Future<void> signInWithGoogle();

  Future<void> signOut();

  /// Permanently deletes the sign-in identity. May ask the person to confirm
  /// their Google account again when the last sign-in is not recent.
  Future<void> deleteAccount();
}
