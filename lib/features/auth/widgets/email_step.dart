import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../../core/captcha/captcha_service.dart';
import '../../../core/theme/onboarding_theme.dart';
import '../../../core/theme/spyce_colors.dart';
import '../../../shared/widgets/onboarding_widgets.dart';
import '../../../shared/widgets/turnstile_widget.dart';
import '../auth_controller.dart';
import 'social_auth_buttons.dart';

class EmailStep extends StatefulWidget {
  const EmailStep({
    super.key,
    required this.mode,
    required this.turnstileRequired,
    required this.loading,
    required this.error,
    required this.message,
    required this.initialEmail,
    required this.onBack,
    required this.onSwitchMode,
    required this.onSendOtp,
    required this.onGoogle,
    this.onApple,
    this.keyboardVisible = false,
  });

  final AuthMode mode;

  /// Show the Turnstile widget (server uses Turnstile). reCAPTCHA Enterprise
  /// needs no widget: the controller mints its token invisibly.
  final bool turnstileRequired;
  final bool loading;
  final String? error;
  final String? message;
  final String initialEmail;
  final VoidCallback onBack;
  final VoidCallback onSwitchMode;

  /// [turnstileToken] is null unless [turnstileRequired].
  final Future<bool> Function(String email, String? turnstileToken) onSendOtp;
  final Future<bool> Function(String? turnstileToken) onGoogle;
  final Future<bool> Function(String? turnstileToken)? onApple;
  final bool keyboardVisible;

  @override
  State<EmailStep> createState() => _EmailStepState();
}

class _EmailStepState extends State<EmailStep> {
  late final TextEditingController _emailCtrl;
  late final FocusNode _emailFocus;
  String? _captchaToken;
  int _turnstileReset = 0;
  String? _localError;
  bool _googleBusy = false;

  String? get _turnstileSiteKey {
    final key = CaptchaService.instance.config.turnstileSiteKey.trim();
    return key.isEmpty ? null : key;
  }

  @override
  void initState() {
    super.initState();
    _emailCtrl = TextEditingController(text: widget.initialEmail);
    _emailFocus = FocusNode();
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _emailFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    FocusScope.of(context).unfocus();
    if (widget.turnstileRequired &&
        (_captchaToken == null || _captchaToken!.isEmpty)) {
      setState(() => _localError = 'Please complete the captcha verification.');
      return;
    }
    setState(() => _localError = null);

    await widget.onSendOtp(_emailCtrl.text, _captchaToken);
    _resetTurnstile();
  }

  /// Turnstile tokens are single-use: get a fresh one after each request.
  void _resetTurnstile() {
    if (!mounted || !widget.turnstileRequired) return;
    setState(() {
      _captchaToken = null;
      _turnstileReset++;
    });
  }

  Future<void> _handleGoogle() async {
    setState(() {
      _googleBusy = true;
      _localError = null;
    });
    try {
      await widget.onGoogle(_captchaToken);
    } finally {
      if (mounted) setState(() => _googleBusy = false);
      _resetTurnstile();
    }
  }

  Future<void> _handleApple() async {
    if (widget.loading) return;
    try {
      await widget.onApple?.call(_captchaToken);
    } finally {
      _resetTurnstile();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isSignUp = widget.mode == AuthMode.signUp;
    final keyboardVisible = widget.keyboardVisible;
    final showError = _localError ?? widget.error;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(8, keyboardVisible ? 8 : 4, 8, 0),
          child: Align(
            alignment: Alignment.centerLeft,
            child: IconButton(
              onPressed: widget.loading ? null : widget.onBack,
              icon: const Icon(
                Icons.arrow_back_ios_new_rounded,
                color: Colors.white,
                size: 18,
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                isSignUp ? 'Create your account' : 'Welcome back',
                style: GoogleFonts.cookie(
                  fontSize: keyboardVisible ? 32 : 44,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                  height: keyboardVisible ? 1.05 : 1.15,
                  letterSpacing: -0.4,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                isSignUp
                    ? "We'll email you a code. You can also continue with Google."
                    : 'Sign in with an email code or Google.',
                style: GoogleFonts.dmSans(
                  fontSize: keyboardVisible ? 13 : 15,
                  height: keyboardVisible ? 1.2 : 1.4,
                  color: OnboardingColors.textSecondary,
                ),
              ),
              SizedBox(height: keyboardVisible ? 10 : 24),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              24,
              keyboardVisible ? 12 : 8,
              24,
              keyboardVisible ? 8 : 16,
            ),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const OnboardingFieldLabel('Email'),
                OnboardingTextField(
                  controller: _emailCtrl,
                  focusNode: _emailFocus,
                  keyboardType: TextInputType.emailAddress,
                  hintText: 'name@example.com',
                  scrollPadding: const EdgeInsets.only(bottom: 96),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 8),
                Text(
                  "We'll send a 6-digit code to this email.",
                  style: GoogleFonts.dmSans(
                    color: Colors.white.withValues(alpha: 0.88),
                    fontSize: 14,
                    height: 1.35,
                  ),
                ),
                if (widget.turnstileRequired) ...[
                  const SizedBox(height: 16),
                  TurnstileWidget(
                    siteKey: _turnstileSiteKey,
                    resetKey: _turnstileReset,
                    onTokenReceived: (token) {
                      setState(() {
                        _captchaToken = token;
                        _localError = null;
                      });
                    },
                    onExpired: () {
                      setState(() {
                        _captchaToken = null;
                        _localError = 'Captcha expired — please try again.';
                      });
                    },
                    onError: () {
                      setState(() => _captchaToken = null);
                    },
                  ),
                ],
                if (showError != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    showError,
                    style: const TextStyle(
                      color: SpyceColors.error,
                      fontSize: 13,
                    ),
                  ),
                ],
                if (widget.message != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    widget.message!,
                    style: const TextStyle(
                      color: SpyceColors.success,
                      fontSize: 13,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              OnboardingPrimaryButton(
                label: 'Get OTP',
                loading: widget.loading && !_googleBusy,
                onPressed:
                    (_emailCtrl.text.trim().isNotEmpty && !widget.loading)
                    ? _submit
                    : null,
              ),
              if (!keyboardVisible) ...[
                const SizedBox(height: 12),
                const AuthDivider(label: 'or'),
                const SizedBox(height: 12),
                GoogleSignInButton(
                  loading: widget.loading && _googleBusy,
                  onPressed: widget.loading ? null : _handleGoogle,
                ),
                if (showAppleSignIn && widget.onApple != null) ...[
                  const SizedBox(height: 12),
                  AppleSignInButton(
                    onPressed: widget.loading ? null : _handleApple,
                  ),
                ],
                TextButton(
                  onPressed: widget.loading ? null : widget.onSwitchMode,
                  child: Text(
                    isSignUp
                        ? 'Already have an account? Sign in'
                        : 'New to SPYCE? Create an account',
                    style: GoogleFonts.dmSans(
                      color: OnboardingColors.textSecondary,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
