import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/features/call/call_controller.dart';

class _TestController extends CallController {
  _TestController(super.ref);

  void ring(CallKind kind) {
    state = CallUiState(
      phase: CallPhase.ringing,
      callId: 'current',
      kind: kind,
    );
  }

  CallPhase get phase => state.phase;
  String? get error => state.error;

  void receive(String type, String id, [Map<String, dynamic>? extra]) {
    handleSignalingMessage(
      jsonEncode({'type': type, 'call_id': id, ...?extra}),
    );
  }
}

void main() {
  final provider = Provider((ref) => _TestController(ref));
  testWidgets('a duplicate acceptance cannot extend the media timeout', (
    tester,
  ) async {
    final container = ProviderContainer();
    final controller = container.read(provider);
    controller.ring(CallKind.voice);
    controller.receive('call.accepted', 'current');
    await tester.pump(const Duration(seconds: 30));
    controller.receive('call.accepted', 'current');
    await tester.pump(const Duration(seconds: 5));
    expect(controller.phase, CallPhase.failed);
    controller.dispose();
    container.dispose();
  });

  testWidgets('a declined call tells the caller', (tester) async {
    final container = ProviderContainer();
    final controller = container.read(provider);
    controller.ring(CallKind.voice);
    controller.receive('call.ended', 'current', {'reason': 'rejected'});
    await tester.pump(const Duration(seconds: 1));
    expect(controller.phase, CallPhase.failed);
    expect(controller.error, 'Call declined');
    await tester.pump(const Duration(seconds: 6));
    expect(controller.phase, CallPhase.idle);
    controller.dispose();
    container.dispose();
  });

  for (final kind in CallKind.values) {
    testWidgets('$kind ignores old events and ends on remote hangup', (
      tester,
    ) async {
      final container = ProviderContainer();
      final controller = container.read(provider);
      controller.ring(kind);
      controller.receive('call.accepted', 'old');
      expect(controller.phase, CallPhase.ringing);
      controller.receive('call.accepted', 'current');
      controller.receive('call.ended', 'old');
      expect(controller.phase, CallPhase.connecting);
      controller.receive('call.ended', 'current');
      controller.receive('call.ended', 'current');
      controller.receive('call.accepted', 'current');
      await tester.pump(const Duration(seconds: 40));
      expect(controller.phase, CallPhase.idle);
      controller.dispose();
      container.dispose();
    });
  }
}
