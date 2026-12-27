import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Blocks screenshots and screen recording while a one-time photo or video is
/// open. Android only: iOS has no such switch.
class ScreenGuard {
  ScreenGuard._();

  static const _channel = MethodChannel('com.spycenow.spyce/screen');

  static Future<void> block() => _set(true);
  static Future<void> allow() => _set(false);

  static Future<void> _set(bool secure) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('setSecure', secure);
    } catch (e) {
      debugPrint('[SCREEN] setSecure failed: $e');
    }
  }
}
