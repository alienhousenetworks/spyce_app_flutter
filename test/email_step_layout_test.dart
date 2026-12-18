import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/features/auth/auth_controller.dart';
import 'package:spyce/features/auth/widgets/email_step.dart';

void main() {
  testWidgets('Title, helper and submit stay visible with keyboard open', (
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
            turnstileRequired: false,
            loading: false,
            error: null,
            message: null,
            initialEmail: '',
            onBack: () {},
            onSwitchMode: () {},
            onSendOtp: (_, _) async => true,
            onGoogle: (_) async => true,
            keyboardVisible: true,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(TextField).first);
    await tester.pumpAndSettle();

    final titleRect = tester.getRect(find.text('Welcome back'));
    final subtitleRect = tester.getRect(
      find.text('Sign in with an email code or Google.'),
    );
    final hintRect = tester.getRect(
      find.text("We'll send a 6-digit code to this email."),
    );
    final submitRect = tester.getRect(find.text('Get OTP'));

    expect(titleRect.top, greaterThanOrEqualTo(0));
    expect(titleRect.bottom, lessThan(subtitleRect.top));
    expect(hintRect.top, greaterThanOrEqualTo(subtitleRect.bottom));
    expect(hintRect.bottom, lessThan(submitRect.top));
    final exception = tester.takeException();
    expect(exception, isNull, reason: '$exception');
  });
}
