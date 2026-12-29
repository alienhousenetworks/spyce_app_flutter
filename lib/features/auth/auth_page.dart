import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../../core/theme/onboarding_theme.dart';
import 'auth_controller.dart';
import 'widgets/email_step.dart';
import 'widgets/otp_step.dart';
import 'widgets/welcome_step.dart';

class AuthPage extends ConsumerWidget {
  const AuthPage({super.key});

  void _navigateToNext(BuildContext context, WidgetRef ref) {
    final latest = ref.read(authControllerProvider);
    if (latest.onboardingComplete == true) {
      context.go('/app/discover');
    } else {
      context.go('/onboarding');
    }
  }

  Future<bool> _completeFirebase(
    BuildContext context,
    WidgetRef ref,
    AuthController ctrl, {
    String? turnstileToken,
    bool apple = false,
  }) async {
    final ok = apple
        ? await ctrl.signInWithApple(turnstileToken: turnstileToken)
        : await ctrl.signInWithGoogle(turnstileToken: turnstileToken);
    if (!context.mounted || !ok) return false;
    _navigateToNext(context, ref);
    return true;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    final AuthStep step = ref.watch(
      authControllerProvider.select((s) => s.step),
    );
    final loading = ref.watch(authControllerProvider.select((s) => s.loading));
    final error = ref.watch(authControllerProvider.select((s) => s.error));
    final message = ref.watch(authControllerProvider.select((s) => s.message));
    final mode = ref.watch(authControllerProvider.select((s) => s.mode));
    final turnstileRequired = ref.watch(
      authControllerProvider.select((s) => s.turnstileRequired),
    );
    final email = ref.watch(authControllerProvider.select((s) => s.email));
    final ctrl = ref.read(authControllerProvider.notifier);

    return Scaffold(
      resizeToAvoidBottomInset: true,
      backgroundColor: OnboardingColors.bgDark,
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 240),
              child: SvgPicture.asset(
                step == AuthStep.welcome
                    ? 'assets/backgrounds/OnboardingWelcomeBg.svg'
                    : 'assets/backgrounds/OnboardingFlowBg.svg',
                key: ValueKey(step == AuthStep.welcome),
                width: double.infinity,
                height: double.infinity,
                fit: BoxFit.cover,
                alignment: Alignment.center,
              ),
            ),
          ),
          SafeArea(
            child: SizedBox.expand(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 240),
                switchInCurve: Curves.easeOutCubic,
                child: switch (step) {
                  AuthStep.welcome => WelcomeStep(
                    key: const ValueKey('welcome'),
                    loading: loading,
                    error: error,
                    onSignIn: ctrl.chooseSignIn,
                    onSignUp: ctrl.chooseSignUp,
                    onGoogle: () => _completeFirebase(context, ref, ctrl),
                    onApple: () =>
                        _completeFirebase(context, ref, ctrl, apple: true),
                  ),
                  AuthStep.email => EmailStep(
                    key: const ValueKey('email'),
                    mode: mode,
                    turnstileRequired: turnstileRequired,
                    loading: loading,
                    error: error,
                    message: message,
                    initialEmail: email,
                    onBack: ctrl.goBackToWelcome,
                    onSwitchMode: ctrl.switchMode,
                    onSendOtp: (value, turnstileToken) =>
                        ctrl.requestOtp(value, turnstileToken: turnstileToken),
                    onGoogle: (turnstileToken) => _completeFirebase(
                      context,
                      ref,
                      ctrl,
                      turnstileToken: turnstileToken,
                    ),
                    onApple: (turnstileToken) => _completeFirebase(
                      context,
                      ref,
                      ctrl,
                      turnstileToken: turnstileToken,
                      apple: true,
                    ),
                    keyboardVisible: keyboardVisible,
                  ),
                  AuthStep.otp => OtpStep(
                    key: const ValueKey('otp'),
                    email: email,
                    mode: mode,
                    turnstileRequired: turnstileRequired,
                    loading: loading,
                    error: error,
                    message: message,
                    onBack: ctrl.goBackToEmail,
                    onResend: (turnstileToken) =>
                        ctrl.resendOtp(turnstileToken: turnstileToken),
                    onVerify: (otp) async {
                      final ok = await ctrl.verifyOtp(otp);
                      if (!context.mounted || !ok) return;
                      _navigateToNext(context, ref);
                    },
                  ),
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}
