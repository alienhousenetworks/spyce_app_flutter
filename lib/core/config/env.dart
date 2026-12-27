import 'package:package_info_plus/package_info_plus.dart';

/// SPYCE environment / API configuration.
class Env {
  Env._();

  static const String appName = 'SPYCE';
  /// Real version and build of the installed app; filled in by [loadAppInfo].
  static String appVersion = '0.0.0';
  static String appBuild = '0';

  static Future<void> loadAppInfo() async {
    try {
      final info = await PackageInfo.fromPlatform();
      appVersion = info.version;
      appBuild = info.buildNumber;
    } catch (_) {
      // Keep the defaults; the server then treats the version as unknown.
    }
  }

  /// Production test API (same host as web client).
  static const String apiBaseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'https://api01.spycenow.com',
  );

  static const String apiV1 = '$apiBaseUrl/api/v1';

  /// Public legal pages (also hosted on the API origin for store listings).
  static const String legalBaseUrl = String.fromEnvironment(
    'LEGAL_BASE_URL',
    defaultValue: apiBaseUrl,
  );
  static String get privacyPolicyUrl => '$legalBaseUrl/legal/privacy/';
  static String get termsOfServiceUrl => '$legalBaseUrl/legal/terms/';
  static String get communityGuidelinesUrl =>
      '$legalBaseUrl/legal/community-guidelines/';
  static const String legalEmail = 'legal@spycenow.com';
  static const String safetyEmail = 'safety@spycenow.com';
  static const String dpdpConsentVersion = '1.0';

  /// FastAPI discovery feed (and future high-scale HTTP endpoints).
  static const String apiV2 = '$apiBaseUrl/api/v2';

  /// Absolute URL for discover feed — always FastAPI v2 (not Django v1).
  static String get feedUrl => '$apiV2/feed';

  static const String wsBase = String.fromEnvironment(
    'WS_BASE_URL',
    defaultValue: 'wss://api01.spycenow.com/ws',
  );

  /// Leave empty / YOUR_* until credentials are ready (next 2 weeks).
  static const String sentryDsn = String.fromEnvironment(
    'SENTRY_DSN',
    defaultValue: '',
  );

  /// Cloudflare Turnstile site key (public). Empty = captcha UI off;
  /// backend also bypasses when TURNSTILE_SECRET_KEY is unset.
  /// Pass at build: `--dart-define=TURNSTILE_SITE_KEY=0x...`
  static const String turnstileSiteKey = String.fromEnvironment(
    'TURNSTILE_SITE_KEY',
    defaultValue: '',
  );

  /// "Continue with Apple" on iPhone. Switch on with
  /// `--dart-define=APPLE_SIGN_IN=true` once the Apple provider is enabled in
  /// Firebase and the App ID has the "Sign in with Apple" capability.
  static const bool appleSignIn = bool.fromEnvironment('APPLE_SIGN_IN');

  /// reCAPTCHA Enterprise configuration
  static const bool captchaVerificationActive = bool.fromEnvironment(
    'CAPTCHA_VERIFICATION_ACTIVE',
    defaultValue: false,
  );

  static const String recaptchaAndroidSiteKey = String.fromEnvironment(
    'RECAPTCHA_ANDROID_SITE_KEY',
    defaultValue: '',
  );

  static const String recaptchaIosSiteKey = String.fromEnvironment(
    'RECAPTCHA_IOS_SITE_KEY',
    defaultValue: '',
  );

  static const String recaptchaAction = String.fromEnvironment(
    'RECAPTCHA_ACTION',
    defaultValue: 'login',
  );

  /// Origin used by the Turnstile WebView. Must be an allowed hostname in
  /// the Turnstile widget settings (e.g. testapi.spycenow.com or spycenow.com).
  static const String turnstileBaseUrl = String.fromEnvironment(
    'TURNSTILE_BASE_URL',
    defaultValue: 'https://api01.spycenow.com',
  );

  /// Whether the Flutter auth screens should require a Turnstile token.
  static bool get turnstileEnabled => turnstileSiteKey.trim().isNotEmpty;

  /// Optional QA hint on the OTP screen. Empty in production builds.
  /// Pass `--dart-define=MAGIC_OTP=123456` when backend USE_TEST_OTP is on.
  static const String magicOtp = String.fromEnvironment(
    'MAGIC_OTP',
    defaultValue: '',
  );

  static bool get showMagicOtpHint => magicOtp.trim().isNotEmpty;

  static String chatWs(String conversationId, String ticket) =>
      '$wsBase/chat/$conversationId/?ticket=$ticket';

  static String notificationsWs(String ticket) =>
      '$wsBase/notifications/?ticket=$ticket';

  static String callWs(String ticket) => '$wsBase/call/?ticket=$ticket';

  /// Enable SSL Certificate SHA-256 Pinning in production.
  /// Controlled via `--dart-define=ENABLE_SSL_PINNING=true`
  static const bool enableSslPinning = bool.fromEnvironment(
    'ENABLE_SSL_PINNING',
    defaultValue: false,
  );

  /// SHA-256 Certificate Fingerprints (comma separated).
  /// Allows dynamic fingerprint injection so domain changes will not break client pinning.
  static const String sslFingerprintsRaw = String.fromEnvironment(
    'SSL_FINGERPRINTS',
    defaultValue: '',
  );

  static List<String> get sslFingerprints {
    if (sslFingerprintsRaw.isEmpty) return const [];
    return sslFingerprintsRaw
        .split(',')
        .map((e) => e.trim().replaceAll(':', '').toLowerCase())
        .toList();
  }

  // ── Cognito (public IDs only) for native Amplify Face Liveness ───────────
  // Prefer GET /verification/status/ from backend .env; dart-defines override.
  // NEVER put REKOGNITION secret access keys here.

  static const String cognitoRegion = String.fromEnvironment(
    'COGNITO_REGION',
    defaultValue: 'ap-south-1',
  );

  /// Production Identity Pool (public). Override with --dart-define if needed.
  static const String cognitoIdentityPoolId = String.fromEnvironment(
    'COGNITO_IDENTITY_POOL_ID',
    defaultValue: 'ap-south-1:9a695b63-71b0-41fc-9e43-35d1d0393df3',
  );

  static const String cognitoUserPoolId = String.fromEnvironment(
    'COGNITO_USER_POOL_ID',
    defaultValue: '',
  );

  static const String cognitoAppClientId = String.fromEnvironment(
    'COGNITO_APP_CLIENT_ID',
    defaultValue: '',
  );

  /// Optional hosted React page (only if FACE_LIVENESS_CLIENT_MODE=webview).
  static const String faceLivenessWebUrl = String.fromEnvironment(
    'FACE_LIVENESS_WEB_URL',
    defaultValue: '',
  );

  /// native (default, Amplify SDK in-app) | webview (optional React host)
  static const String faceLivenessClientMode = String.fromEnvironment(
    'FACE_LIVENESS_CLIENT_MODE',
    defaultValue: 'native',
  );
}
