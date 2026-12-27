import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/firebase_auth_service.dart';
import '../../core/captcha/captcha_service.dart';
import '../../core/network/api_exception.dart';
import '../../core/notifications/confession_notes_notifier.dart';
import '../../core/notifications/dm_banner_host.dart';
import '../../core/notifications/push_notification_service.dart';
import '../../core/notifications/push_payload.dart';
import '../../core/presence/presence_service.dart';
import '../../core/utils/onboarding.dart';
import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import '../call/call_controller.dart';
import '../premium/subscription_provider.dart';

/// High-level auth UI steps.
enum AuthStep {
  /// Choose Sign in or Sign up.
  welcome,

  /// Enter email to receive an OTP (or continue with Google).
  email,

  /// Enter OTP for email verification.
  otp,
}

enum AuthMode { signIn, signUp }

/// Only the fields that should affect GoRouter redirects.
/// Watching this (not full [AuthState]) prevents router remount on keystrokes.
typedef AuthNavSnapshot = ({
  bool bootstrapped,
  bool isLoggedIn,
  bool onboardingComplete,
});

class AuthState {
  const AuthState({
    this.step = AuthStep.welcome,
    this.mode = AuthMode.signIn,
    this.turnstileRequired = false,
    this.email = '',
    this.user,
    this.loading = false,
    this.error,
    this.message,
    this.bootstrapped = false,
    this.onboardingComplete,
  });

  final AuthStep step;
  final AuthMode mode;
  /// True when the server uses Cloudflare Turnstile, so the UI must show the
  /// widget. reCAPTCHA Enterprise runs invisibly and needs no widget.
  final bool turnstileRequired;
  final String email;
  final AuthUser? user;
  final bool loading;
  final String? error;
  final String? message;
  final bool bootstrapped;
  final bool? onboardingComplete;

  bool get isLoggedIn => user != null;

  AuthNavSnapshot get navSnapshot => (
    bootstrapped: bootstrapped,
    isLoggedIn: isLoggedIn,
    onboardingComplete: onboardingComplete == true,
  );

  AuthState copyWith({
    AuthStep? step,
    AuthMode? mode,
    bool? turnstileRequired,
    String? email,
    AuthUser? user,
    bool clearUser = false,
    bool? loading,
    String? error,
    bool clearError = false,
    String? message,
    bool clearMessage = false,
    bool? bootstrapped,
    bool? onboardingComplete,
    bool clearOnboarding = false,
  }) {
    return AuthState(
      step: step ?? this.step,
      mode: mode ?? this.mode,
      turnstileRequired: turnstileRequired ?? this.turnstileRequired,
      email: email ?? this.email,
      user: clearUser ? null : (user ?? this.user),
      loading: loading ?? this.loading,
      error: clearError ? null : (error ?? this.error),
      message: clearMessage ? null : (message ?? this.message),
      bootstrapped: bootstrapped ?? this.bootstrapped,
      onboardingComplete: clearOnboarding
          ? null
          : (onboardingComplete ?? this.onboardingComplete),
    );
  }
}

class AuthController extends StateNotifier<AuthState> {
  AuthController(this._ref) : super(const AuthState());

  final Ref _ref;

  AuthRepository get _auth => _ref.read(authRepositoryProvider);
  ProfileRepository get _profile => _ref.read(profileRepositoryProvider);

  void chooseSignIn() {
    state = state.copyWith(
      mode: AuthMode.signIn,
      step: AuthStep.email,
      clearError: true,
      clearMessage: true,
    );
    unawaited(loadCaptchaConfig());
  }

  void chooseSignUp() {
    state = state.copyWith(
      mode: AuthMode.signUp,
      step: AuthStep.email,
      clearError: true,
      clearMessage: true,
    );
    unawaited(loadCaptchaConfig());
  }

  /// Pull CAPTCHA settings (active flag, provider, public site keys) from
  /// `/auth/captcha-config/` so the app follows the server's configuration
  /// instead of build-time defaults.
  Future<void> loadCaptchaConfig() async {
    await CaptchaService.instance.ensureLoaded();
    if (!mounted) return;
    final cfg = CaptchaService.instance.config;
    final turnstile = cfg.useTurnstile;
    if (turnstile != state.turnstileRequired) {
      state = state.copyWith(turnstileRequired: turnstile);
    }
  }

  /// CAPTCHA fields for an auth request.
  ///
  /// * CAPTCHA off on the server → empty map.
  /// * reCAPTCHA Enterprise → a fresh token is minted here (invisible to the
  ///   user). Tokens are single-use and short-lived, so mint right before
  ///   each request.
  /// * Turnstile → uses [turnstileToken] from the on-screen widget.
  ///
  /// [action] must be what the backend expects: `login` or `signup`.
  Future<({Map<String, String> fields, String? error})> _captchaFields(
    String action, {
    String? turnstileToken,
  }) async {
    await loadCaptchaConfig();
    final cfg = CaptchaService.instance.config;
    if (!cfg.active) return (fields: const <String, String>{}, error: null);

    if (cfg.useRecaptcha) {
      final res = await CaptchaService.instance.executeForAuth(action: action);
      final token = res.token;
      if (res.error != null || token == null || token.isEmpty) {
        debugPrint('🔴 [AuthController] reCAPTCHA: ${res.error}');
        return (
          fields: const <String, String>{},
          error: 'Security check failed. Please try again.',
        );
      }
      return (
        fields: <String, String>{
          'captcha_token': token,
          if (res.platform != null) 'captcha_platform': res.platform!,
          if (res.siteKey != null && res.siteKey!.isNotEmpty)
            'captcha_site_key': res.siteKey!,
          'captcha_action': res.action ?? action,
        },
        error: null,
      );
    }

    if (cfg.useTurnstile) {
      final t = turnstileToken?.trim() ?? '';
      if (t.isEmpty) {
        return (
          fields: const <String, String>{},
          error: 'Please complete the captcha verification.',
        );
      }
      return (
        fields: <String, String>{'captcha_token': t, 'captcha_action': action},
        error: null,
      );
    }

    // Server requires CAPTCHA but this build has no site key for it.
    return (
      fields: const <String, String>{},
      error: 'Security check is not available on this device. '
          'Please update the app or use Google sign-in.',
    );
  }

  void goBackToWelcome() {
    state = state.copyWith(
      step: AuthStep.welcome,
      email: '',
      clearError: true,
      clearMessage: true,
    );
  }

  /// Flip between sign-in and sign-up while staying on the email step.
  void switchMode() {
    state = state.copyWith(
      mode: state.mode == AuthMode.signIn ? AuthMode.signUp : AuthMode.signIn,
      clearError: true,
      clearMessage: true,
    );
  }

  void goBackToEmail() {
    state = state.copyWith(
      step: AuthStep.email,
      clearError: true,
      clearMessage: true,
    );
  }

  /// Commit email only when sending OTP / verifying — not on every keystroke.
  void setEmail(String email) {
    state = state.copyWith(email: email.trim(), clearError: true);
  }

  /// `/users/me/` has no username — merge from `/profile/me/` for watermarks.
  Future<AuthUser> _withProfileIdentity(AuthUser user) async {
    try {
      final profile = await _profile.getMyProfile();
      final uname = profile.username?.trim();
      final fname = (profile.firstName ?? profile.name)?.trim();
      if ((uname == null || uname.isEmpty) &&
          (fname == null || fname.isEmpty) &&
          (user.username == null || user.username!.isEmpty) &&
          (user.firstName == null || user.firstName!.isEmpty)) {
        return user;
      }
      return user.copyWith(
        username: (uname != null && uname.isNotEmpty) ? uname : user.username,
        firstName: (fname != null && fname.isNotEmpty) ? fname : user.firstName,
      );
    } catch (_) {
      return user;
    }
  }

  /// Refresh viewer username from profile (e.g. after onboarding).
  Future<void> refreshViewerIdentity({String? username}) async {
    final current = state.user;
    if (current == null) return;
    if (username != null && username.trim().isNotEmpty) {
      state = state.copyWith(user: current.copyWith(username: username.trim()));
      return;
    }
    final enriched = await _withProfileIdentity(current);
    state = state.copyWith(user: enriched);
  }

  /// Resolve whether the user already finished first-time signup.
  /// The last two sign-up steps are not part of the server's profile flag, so
  /// closing the app before them used to skip them for good.
  Future<({bool face, bool consent})> missingFinalSteps() async {
    var face = false;
    var consent = false;
    await Future.wait([
      () async {
        try {
          final cfg = await _ref.read(verificationRepositoryProvider).getConfig();
          face = cfg.faceVerification && !cfg.verified;
        } catch (_) {
          // Unknown (offline): do not send somebody back for this.
        }
      }(),
      () async {
        try {
          consent = (await _auth.getDpdpConsent())['has_consented'] != true;
        } catch (_) {}
      }(),
    ]);
    return (face: face, consent: consent);
  }

  Future<bool> _resolveOnboardingComplete({
    bool? sessionFlag,
    bool? verifyFlag,
    UserProfile? profile,
    bool isNewUser = false,
  }) async {
    final done = await _profileComplete(
      sessionFlag: sessionFlag,
      verifyFlag: verifyFlag,
      profile: profile,
      isNewUser: isNewUser,
    );
    if (!done) return false;
    // Asked once per account and phone; remembered when complete.
    if (await _auth.getCachedOnboardingComplete() == true) return true;
    final missing = await missingFinalSteps();
    final complete = !missing.face && !missing.consent;
    await _auth.cacheOnboardingComplete(complete);
    return complete;
  }

  Future<bool> _profileComplete({
    bool? sessionFlag,
    bool? verifyFlag,
    UserProfile? profile,
    bool isNewUser = false,
  }) async {
    if (isNewUser) return false;
    if (verifyFlag == true || sessionFlag == true) return true;
    if (isProfileOnboarded(profile)) return true;

    UserProfile? p = profile;
    if (p == null) {
      try {
        p = await _profile.getMyProfile();
      } catch (_) {
        p = null;
      }
    }
    if (isProfileOnboarded(p)) return true;

    if (verifyFlag == false || sessionFlag == false) {
      return isProfileOnboarded(p);
    }
    return false;
  }

  Future<bool> _handleAuthSuccess(Map<String, dynamic> data) async {
    final isNewUser = data['is_new_user'] == true || data['is_new'] == true;
    final verifyOnboarding = data['onboarding_complete'] is bool
        ? data['onboarding_complete'] as bool
        : null;

    var user =
        await _getMeWithRetry().catchError((Object _) => null) ??
        AuthUser(
          id: data['user_id']?.toString() ?? '',
          email: state.email,
          isNew: isNewUser,
        );
    user = user.copyWith(isNew: isNewUser);

    bool? sessionFlag;
    UserProfile? profile;
    try {
      final session = await _auth.getSession();
      sessionFlag = session?.onboardingComplete;
    } catch (_) {}
    try {
      profile = await _profile.getMyProfile();
      user = user.copyWith(
        username: (profile.username?.trim().isNotEmpty == true)
            ? profile.username!.trim()
            : user.username,
        firstName:
            ((profile.firstName ?? profile.name)?.trim().isNotEmpty == true)
            ? (profile.firstName ?? profile.name)!.trim()
            : user.firstName,
      );
    } catch (_) {
      user = await _withProfileIdentity(user);
    }

    final onboarding = await _resolveOnboardingComplete(
      sessionFlag: sessionFlag,
      verifyFlag: verifyOnboarding,
      profile: profile,
      isNewUser: isNewUser,
    );

    _ref.read(sessionExpiredProvider.notifier).state = false;

    state = state.copyWith(
      loading: false,
      user: user,
      onboardingComplete: onboarding,
      clearError: true,
    );

    // Register/sync FCM push notification token with backend
    try {
      _ref.read(pushNotificationServiceProvider).initialize();
    } catch (_) {}

    return true;
  }

  /// getMe() with a couple of retries; null = no / rejected session.
  /// Throws only when the backend stayed unreachable.
  Future<AuthUser?> _getMeWithRetry() async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(milliseconds: 600 * attempt));
      }
      try {
        return await _auth.getMe();
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? StateError('getMe failed');
  }

  Future<void> bootstrap() async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      AuthUser? user;
      try {
        user = await _getMeWithRetry();
      } catch (_) {
        // Offline / server unreachable: keep a valid session instead of
        // kicking the user to /auth. Tokens are still stored; requests will
        // succeed once the network is back.
        final cached = await _auth.getCachedMe();
        if (cached != null) {
          final cachedOnboarding = await _auth.getCachedOnboardingComplete();
          state = state.copyWith(
            user: cached,
            onboardingComplete: cachedOnboarding ?? true,
            loading: false,
            bootstrapped: true,
          );
          return;
        }
        if (await _auth.hasSession()) {
          // Signed in, but the server cannot be reached and nothing is stored
          // yet: say so on the start screen instead of asking to log in again.
          state = state.copyWith(
            loading: false,
            error: 'No connection. Check your internet and try again.',
          );
          return;
        }
        user = null;
      }
      if (user != null) {
        bool? sessionFlag;
        UserProfile? profile;
        await Future.wait([
          () async {
            try {
              final session = await _auth.getSession();
              sessionFlag = session?.onboardingComplete;
            } catch (_) {}
          }(),
          () async {
            try {
              profile = await _profile.getMyProfile();
            } catch (_) {}
          }(),
        ]);

        final onboarding = await _resolveOnboardingComplete(
          sessionFlag: sessionFlag,
          profile: profile,
        );

        final enriched = profile != null
            ? user.copyWith(
                username: (profile!.username?.trim().isNotEmpty == true)
                    ? profile!.username!.trim()
                    : user.username,
                firstName:
                    ((profile!.firstName ?? profile!.name)?.trim().isNotEmpty ==
                        true)
                    ? (profile!.firstName ?? profile!.name)!.trim()
                    : user.firstName,
              )
            : user;
        state = state.copyWith(
          user: enriched,
          onboardingComplete: onboarding,
          loading: false,
          bootstrapped: true,
        );

        // Initialize and sync push notification token
        try {
          _ref.read(pushNotificationServiceProvider).initialize();
        } catch (_) {}
      } else {
        state = state.copyWith(
          clearUser: true,
          loading: false,
          bootstrapped: true,
          clearOnboarding: true,
        );
      }
    } catch (_) {
      state = state.copyWith(
        clearUser: true,
        loading: false,
        bootstrapped: true,
      );
    }
  }

  Future<bool> requestOtp(String email, {String? turnstileToken}) async {
    final trimmed = email.trim();
    if (trimmed.isEmpty || !trimmed.contains('@')) {
      state = state.copyWith(error: 'Enter a valid email address.');
      return false;
    }
    state = state.copyWith(
      email: trimmed,
      loading: true,
      clearError: true,
      clearMessage: true,
    );
    try {
      final intent = state.mode == AuthMode.signUp ? 'signup' : 'login';
      final captcha = await _captchaFields(intent, turnstileToken: turnstileToken);
      if (captcha.error != null) {
        state = state.copyWith(loading: false, error: captcha.error);
        return false;
      }
      final data = await _auth.requestOtp(
        trimmed,
        intent: intent,
        captcha: captcha.fields,
      );
      if (data['error'] != null) {
        state = state.copyWith(loading: false, error: data['error'].toString());
        return false;
      }
      state = state.copyWith(
        loading: false,
        step: AuthStep.otp,
        message: data['message']?.toString() ?? 'OTP sent to $trimmed',
      );
      return true;
    } on ApiException catch (e) {
      debugPrint('🔴 [AuthController] requestOtp ApiException: ${e.fullDetail}');
      state = state.copyWith(loading: false, error: e.message);
      return false;
    } catch (e, stack) {
      debugPrint('🔴 [AuthController] requestOtp error: $e\n$stack');
      state = state.copyWith(
        loading: false,
        error: 'Could not send OTP: ${ApiException.describe(e)}',
      );
      return false;
    }
  }

  Future<bool> verifyOtp(String otp) async {
    final code = otp.trim();
    if (code.length < 4) {
      state = state.copyWith(error: 'Enter the 6-digit code.');
      return false;
    }
    state = state.copyWith(loading: true, clearError: true);
    try {
      final result = await _auth.verifyOtp(state.email.trim(), code);
      if (!result.ok) {
        state = state.copyWith(
          loading: false,
          error: result.data['error']?.toString() ?? 'Invalid OTP. Try again.',
        );
        return false;
      }
      return await _handleAuthSuccess(result.data);
    } on ApiException catch (e) {
      debugPrint('🔴 [AuthController] verifyOtp ApiException: ${e.fullDetail}');
      state = state.copyWith(loading: false, error: e.message);
      return false;
    } catch (e, stack) {
      debugPrint('🔴 [AuthController] verifyOtp error: $e\n$stack');
      state = state.copyWith(
        loading: false,
        error: 'Could not verify OTP: ${ApiException.describe(e)}',
      );
      return false;
    }
  }

  /// [turnstileToken]: only used when the server runs Turnstile (the widget
  /// lives on the email step). With reCAPTCHA a token is minted invisibly.
  Future<bool> signInWithGoogle({String? turnstileToken}) => _signInWith(
    FirebaseAuthService.signInWithGoogle,
    name: 'Google',
    turnstileToken: turnstileToken,
  );

  Future<bool> signInWithApple({String? turnstileToken}) => _signInWith(
    FirebaseAuthService.signInWithApple,
    name: 'Apple',
    turnstileToken: turnstileToken,
  );

  Future<bool> _signInWith(
    Future<FirebaseSession?> Function() openSheet, {
    required String name,
    String? turnstileToken,
  }) async {
    state = state.copyWith(loading: true, clearError: true, clearMessage: true);
    try {
      final session = await openSheet();
      if (session == null) {
        state = state.copyWith(loading: false);
        return false;
      }
      if (session.email.isNotEmpty) {
        state = state.copyWith(email: session.email);
      }
      // The backend only checks CAPTCHA when this creates a new account, so a
      // failed mint must not block existing users: send what we have.
      final captcha = await _captchaFields(
        'signup',
        turnstileToken: turnstileToken,
      );
      // Omit intent (pass null) so the backend automatically signs in existing users OR provisions new accounts without 404/409 conflicts.
      return await signInWithFirebaseToken(
        session.idToken,
        intent: null,
        captcha: captcha.fields,
      );
    } on ApiException catch (e) {
      debugPrint('🔴 [AuthController] $name sign-in ApiException: ${e.fullDetail}');
      state = state.copyWith(loading: false, error: e.message);
      return false;
    } catch (e, stack) {
      debugPrint('🔴 [AuthController] $name sign-in error: $e\n$stack');
      state = state.copyWith(
        loading: false,
        error:
            '$name sign-in failed. Try again, or sign in with an email code.',
      );
      return false;
    }
  }

  Future<bool> signInWithFirebaseToken(
    String idToken, {
    String? intent,
    Map<String, String> captcha = const {},
  }) async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      final result = await _auth.firebaseLogin(
        idToken,
        intent: intent,
        captcha: captcha,
      );
      if (!result.ok) {
        if (result.data['requires_otp'] == true) {
          state = state.copyWith(
            loading: false,
            step: AuthStep.otp,
            message: result.data['error']?.toString() ??
                'Email verification required. A code was sent to your email.',
          );
          return false;
        }
        state = state.copyWith(
          loading: false,
          error: result.data['error']?.toString() ?? 'Firebase login failed.',
        );
        return false;
      }
      return await _handleAuthSuccess(result.data);
    } on ApiException catch (e) {
      debugPrint('🔴 [AuthController] signInWithFirebaseToken ApiException: ${e.fullDetail}');
      if (e.data is Map &&
          (e.data as Map)['code'] == 'captcha_failed' &&
          state.turnstileRequired) {
        // New Google / Apple account in Turnstile mode: the widget is on the email step.
        try {
          await FirebaseAuthService.signOut();
        } catch (_) {}
        state = state.copyWith(
          loading: false,
          step: AuthStep.email,
          mode: AuthMode.signUp,
          error: 'Complete the security check below, then tap the sign-in button again.',
        );
        return false;
      }
      if (e.data is Map && (e.data as Map)['requires_otp'] == true) {
        state = state.copyWith(
          loading: false,
          step: AuthStep.otp,
          message: (e.data as Map)['error']?.toString() ??
              'Email verification required. A code was sent to your email.',
        );
        return false;
      }
      state = state.copyWith(loading: false, error: e.message);
      return false;
    } catch (e, stack) {
      debugPrint('🔴 [AuthController] signInWithFirebaseToken error: $e\n$stack');
      state = state.copyWith(
        loading: false,
        error: 'Login failed: ${ApiException.describe(e)}',
      );
      return false;
    }
  }

  Future<void> resendOtp({String? turnstileToken}) async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      final intent = state.mode == AuthMode.signUp ? 'signup' : 'login';
      final captcha = await _captchaFields(intent, turnstileToken: turnstileToken);
      if (captcha.error != null) {
        state = state.copyWith(loading: false, error: captcha.error);
        return;
      }
      final data = await _auth.resendOtp(
        state.email.trim(),
        intent: intent,
        captcha: captcha.fields,
      );
      state = state.copyWith(
        loading: false,
        message: data['message']?.toString() ?? 'OTP resent',
      );
    } on ApiException catch (e) {
      state = state.copyWith(loading: false, error: e.message);
    } catch (_) {
      state = state.copyWith(
        loading: false,
        error: 'Could not resend OTP. Please wait and try again.',
      );
    }
  }

  /// Stop every per-user background service so nothing from this account
  /// (timers, sockets, cached premium flags, GPS, pending deep links) leaks
  /// into the next session on this device.
  Future<void> _teardownSessionServices() async {
    try {
      await _ref.read(callControllerProvider.notifier).stopListening();
    } catch (_) {}
    // Invalidate → onDispose stops timers; next read builds a fresh instance.
    _ref.invalidate(presenceServiceProvider);
    _ref.invalidate(confessionNotesWatcherProvider);
    _ref.invalidate(incomingDmWatcherProvider);
    _ref.invalidate(incomingConfessionNotesCountProvider);
    _ref.invalidate(receivedConfessionNotesByIdProvider);
    _ref.invalidate(subscriptionAccessProvider);
    PendingPush.payload = null;
  }

  /// [sessionExpired]: refresh token already rejected — don't call the
  /// server logout endpoint (it would 401 and re-trigger session expiry).
  Future<void> logout({bool sessionExpired = false}) async {
    await _teardownSessionServices();
    final push = _ref.read(pushNotificationServiceProvider);
    // Pass the FCM token so the backend deactivates this device; otherwise the
    // next person on this phone keeps getting the old user's pushes.
    String? fcmToken;
    try {
      fcmToken = await push.currentToken();
    } catch (_) {}
    try {
      await _auth.logout(fcmToken: fcmToken, sessionExpired: sessionExpired);
    } catch (_) {}
    push.markSignedOut();
    try {
      await FirebaseAuthService.signOut();
    } catch (_) {}
    _ref.read(sessionExpiredProvider.notifier).state = false;
    state = const AuthState(bootstrapped: true);
  }

  /// Sends a 6-digit deletion confirmation code to the user's email.
  Future<void> requestDeleteOtp() async {
    await _auth.requestDeleteOtp();
  }

  /// Deletes the account with the emailed code. The user is signed out
  /// only if the delete succeeds, so a wrong code keeps them logged in.
  Future<Map<String, dynamic>> deleteAccount(String code) async {
    final result = await _auth.deleteAccount(code);
    await _teardownSessionServices();
    try {
      _ref.read(pushNotificationServiceProvider).markSignedOut();
    } catch (_) {}
    try {
      await FirebaseAuthService.signOut();
    } catch (_) {}
    state = const AuthState(bootstrapped: true);
    return result;
  }

  void markOnboardingComplete({String? username}) {
    unawaited(_auth.cacheOnboardingComplete(true));
    final u = state.user;
    state = state.copyWith(
      onboardingComplete: true,
      user: (username != null && username.trim().isNotEmpty && u != null)
          ? u.copyWith(username: username.trim())
          : u,
    );
  }
}

final authControllerProvider = StateNotifierProvider<AuthController, AuthState>(
  (ref) {
    return AuthController(ref);
  },
);

/// Navigation-only slice — router should listen to this, not full auth state.
final authNavProvider = Provider<AuthNavSnapshot>((ref) {
  return ref.watch(authControllerProvider.select((s) => s.navSnapshot));
});

/// Logged-in viewer's username for media watermarks (never UUID).
final viewerUsernameProvider = Provider<String?>((ref) {
  return ref.watch(
    authControllerProvider.select((s) => s.user?.displayUsername),
  );
});
