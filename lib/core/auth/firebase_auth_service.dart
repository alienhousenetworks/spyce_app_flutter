import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';

import '../config/firebase_options.dart';

class FirebaseSession {
  const FirebaseSession({required this.idToken, required this.email});

  final String idToken;
  final String email;
}

/// Firebase Auth (Google Sign-In) → Backend `/auth/firebase-login/`.
class FirebaseAuthService {
  FirebaseAuthService._();

  static bool _ready = false;

  static Future<void> ensureInitialized() async {
    if (_ready) return;
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
    }
    try {
      await GoogleSignIn.instance.initialize(
        serverClientId: DefaultFirebaseOptions.webClientId,
      );
    } catch (e) {
      debugPrint('[AUTH] GoogleSignIn.initialize: $e');
    }
    _ready = true;
  }

  static Future<FirebaseSession?> signInWithGoogle() async {
    await ensureInitialized();
    try {
      // Clear previous cached session so Credential Manager presents a clean account prompt
      try {
        await GoogleSignIn.instance.signOut();
      } catch (_) {}

      GoogleSignInAccount? account;
      if (GoogleSignIn.instance.supportsAuthenticate()) {
        account = await GoogleSignIn.instance.authenticate(
          scopeHint: const ['email', 'profile'],
        );
      } else {
        account = await GoogleSignIn.instance
            .attemptLightweightAuthentication();
      }
      if (account == null) {
        debugPrint('ℹ️ [FirebaseAuthService] Google Sign-In returned null account (user dismissed/unavailable).');
        return null;
      }
      return await _exchangeGoogleAccount(account);
    } on GoogleSignInException catch (e) {
      debugPrint('🔴 [FirebaseAuthService] GoogleSignInException: code=${e.code}, description=${e.description}');
      if (e.code == GoogleSignInExceptionCode.canceled) return null;
      rethrow;
    } catch (e, stack) {
      debugPrint('🔴 [FirebaseAuthService] signInWithGoogle error: $e\n$stack');
      rethrow;
    }
  }

  /// Apple's own sheet (iPhone only). Null when the user closed it.
  static Future<FirebaseSession?> signInWithApple() async {
    await ensureInitialized();
    final provider = AppleAuthProvider()
      ..addScope('email')
      ..addScope('name');
    try {
      final userCred = await FirebaseAuth.instance.signInWithProvider(provider);
      final token = await userCred.user?.getIdToken();
      if (token == null || token.isEmpty) {
        throw StateError('Firebase did not return an ID token.');
      }
      return FirebaseSession(
        idToken: token,
        email: (userCred.user?.email ?? '').trim(),
      );
    } on FirebaseAuthException catch (e) {
      debugPrint('[AUTH] Apple sign-in: ${e.code} ${e.message}');
      if (e.code == 'canceled' ||
          e.code == 'web-context-canceled' ||
          e.code == 'web-context-cancelled') {
        return null;
      }
      rethrow;
    }
  }

  static Future<FirebaseSession> _exchangeGoogleAccount(
    GoogleSignInAccount account,
  ) async {
    final auth = account.authentication;
    final googleIdToken = auth.idToken;
    if (googleIdToken == null || googleIdToken.isEmpty) {
      debugPrint('🔴 [FirebaseAuthService] Google did not return an ID token. Verify Web Client ID: ${DefaultFirebaseOptions.webClientId}');
      throw StateError('Google did not return an ID token. Please check Google Sign-In configuration.');
    }
    // google_sign_in 7+ only exposes idToken on authentication; Firebase
    // accepts a Google credential with just the OpenID ID token.
    final credential = GoogleAuthProvider.credential(idToken: googleIdToken);
    final userCred = await FirebaseAuth.instance.signInWithCredential(
      credential,
    );
    final firebaseToken = await userCred.user?.getIdToken();
    if (firebaseToken == null || firebaseToken.isEmpty) {
      throw StateError('Firebase did not return an ID token.');
    }
    final email = (userCred.user?.email ?? account.email).trim();
    return FirebaseSession(idToken: firebaseToken, email: email);
  }

  static Future<void> signOut() async {
    try {
      await FirebaseAuth.instance.signOut();
    } catch (e) {
      debugPrint('[AUTH] Firebase signOut failed: $e');
    }
    try {
      await GoogleSignIn.instance.signOut();
    } catch (e) {
      debugPrint('[AUTH] Google signOut failed: $e');
    }
  }
}
