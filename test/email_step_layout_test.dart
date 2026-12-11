import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/features/auth/auth_controller.dart';
import 'package:spyce/features/auth/widgets/email_step.dart';

void main() {
  testWidgets('OTP selector and helper stay visible with keyboard open', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          resizeToAvoidBottomInset: true,
          body: EmailStep(
            mode: AuthMode.signIn,
            method: AuthMethod.otp,
            loading: false,
            error: null,
            message: null,
            initialEmail: '',
            onBack: () {},
            onSwitchMode: () {},
            onSwitchMethod: (_) {},
            onSendOtp: (_, _) async => true,
            onPasswordAuth: (_, _, _) async => true,
            onForgotPassword: () {},
            onGoogle: () async => true,
            keyboardVisible: true,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(TextField).first);
    await tester.pumpAndSettle();

    final selectorRect = tester.getRect(
      find.byKey(const ValueKey('auth-method-selector')),
    );
    final titleRect = tester.getRect(find.text('Welcome back'));
    final subtitleRect = tester.getRect(
      find.text('Sign in with OTP, password, or Google.'),
    );
    final hintRect = tester.getRect(
      find.text("We'll send a 6-digit code to this email."),
    );
    final submitRect = tester.getRect(find.text('Get OTP'));

    expect(selectorRect.top, greaterThanOrEqualTo(0));
    expect(titleRect.top, greaterThanOrEqualTo(0));
    expect(titleRect.bottom, lessThan(subtitleRect.top));
    expect(subtitleRect.bottom, lessThan(selectorRect.top));
    expect(selectorRect.bottom, lessThan(submitRect.top));
    expect(hintRect.top, greaterThanOrEqualTo(selectorRect.bottom));
    expect(hintRect.bottom, lessThan(submitRect.top));
    final exception = tester.takeException();
    expect(exception, isNull, reason: '$exception');
  });
}
