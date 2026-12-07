import 'dart:async';
import 'package:flutter/foundation.dart';
import 'firebase_rest_client.dart';

export 'firebase_rest_client.dart' show AuthException;

/// Minimal view of a signed-in user, decoupled from any specific backend.
class AuthUser {
  final bool isAnonymous;
  final String? email;
  const AuthUser({required this.isAnonymous, this.email});
}

/// Small injectable interface over the Firebase Auth backend so [AuthService]
/// can be unit-tested without network or disk I/O.
abstract class AuthBackend {
  AuthUser? get currentUser;
  Stream<AuthUser?> authStateChanges();
  Future<void> init() async {}
  Future<void> signInWithEmailAndPassword(String email, String password);
  Future<String> getValidIdToken({bool forceRefresh = false}) async => '';
  Future<void> signOut();
}

class AuthService extends ChangeNotifier {
  static final AuthService instance = AuthService._(FirebaseRestAuthBackend());

  final AuthBackend _backend;
  StreamSubscription<AuthUser?>? _sub;
  bool _ready = false;

  AuthService._(this._backend);

  @visibleForTesting
  Duration signInTimeout = const Duration(seconds: 15);

  @visibleForTesting
  AuthService.forTesting(this._backend);

  AuthUser? get _user => _ready ? _backend.currentUser : null;

  /// True only for a real (non-anonymous) account.
  bool get isSignedIn {
    final user = _user;
    return user != null && !user.isAnonymous;
  }

  String? get email => _user?.email;

  Future<void> init() async {
    await _sub?.cancel();
    await _backend.init();
    _sub = _backend.authStateChanges().listen((_) => notifyListeners());
    _ready = true;
    // Anonymous sessions left over from older builds are no longer authorized.
    if (_backend.currentUser?.isAnonymous ?? false) {
      debugPrint('AuthService: Signing out leftover anonymous session.');
      await _backend.signOut();
    }
    notifyListeners();
  }

  Future<String> getValidIdToken({bool forceRefresh = false}) =>
      _backend.getValidIdToken(forceRefresh: forceRefresh);

  /// Returns null on success, otherwise a short user-facing message.
  Future<String?> signIn(String email, String password) async {
    try {
      await _backend
          .signInWithEmailAndPassword(email.trim(), password)
          .timeout(signInTimeout);
      notifyListeners();
      return null;
    } on TimeoutException {
      debugPrint('AuthService: Sign-in timed out.');
      return 'Sign-in timed out. Check your internet connection.';
    } on AuthException catch (e) {
      debugPrint('AuthService: Sign-in failed (${e.code}).');
      return messageForCode(e.code);
    } catch (e) {
      debugPrint('AuthService: Sign-in failed: ${e.runtimeType}');
      return 'Sign-in failed.';
    }
  }

  Future<void> signOut() async {
    await _backend.signOut();
    notifyListeners();
  }

  @visibleForTesting
  static String messageForCode(String code) {
    switch (code) {
      case 'invalid-credential':
      case 'wrong-password':
      case 'user-not-found':
      case 'invalid-email':
        return 'Incorrect email or password.';
      case 'too-many-requests':
        return 'Too many attempts. Try again later.';
      case 'network-request-failed':
        return 'No internet connection.';
      case 'user-disabled':
        return 'This account has been disabled.';
      case 'session-expired':
        return 'Session expired. Please sign in again.';
      default:
        return 'Sign-in failed ($code).';
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}
