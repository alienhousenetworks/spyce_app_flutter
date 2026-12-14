import 'dart:async';
import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/api_repositories.dart';
import '../../features/chat/chat_page.dart';
import '../config/firebase_options.dart';
import 'confession_notes_notifier.dart';
import 'incoming_call_kit.dart';
import 'local_push.dart';
import 'push_payload.dart';
import 'push_router.dart';

/// Must be a top-level function. Wakes a killed Android process for calls
/// and shows a tray notification when FCM is data-only.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
    }
  } catch (_) {}
  final payload = PushPayload.fromMap({
    ...message.data,
    if (message.notification?.title != null)
      'title': message.notification!.title,
    if (message.notification?.body != null) 'body': message.notification!.body,
  });
  if (kDebugMode && payload.type == 'NEW_MESSAGE') {
    debugPrint(
      '[ChatDebug][PUSH_BACKGROUND] id=not-in-push-payload '
      'sender_id=${payload.callerId ?? "unknown"} '
      'current_user_id=not-in-push-payload type=${payload.type} '
      'conversation_id=${payload.conversationId ?? "unknown"} '
      'created_at=not-in-push-payload raw=${jsonEncode(message.data)}',
    );
  }
  if (payload.isCallEnded) {
    await IncomingCallKit.instance.end(payload.callId);
    return;
  }
  if (payload.isIncomingCall) {
    await IncomingCallKit.instance.showIncoming(payload);
    return;
  }
  PendingPush.payload = payload;
  // Data-only FCM (no notification block) never hits the system tray.
  if (message.notification == null) {
    await LocalPush.show(
      payload: payload,
      title: message.notification?.title,
      body: message.notification?.body,
    );
  }
}

final pushNotificationServiceProvider = Provider<PushNotificationService>((
  ref,
) {
  return PushNotificationService(ref);
});

class PushNotificationService {
  PushNotificationService(this._ref);

  final Ref _ref;
  bool _initialized = false;
  bool _tokenSynced = false;

  AuthRepository get _auth => _ref.read(authRepositoryProvider);

  /// Request permission (if needed) and register this device with the backend.
  /// Token sync is automatic — no manual "sync FCM" step.
  Future<void> initialize() async {
    if (kIsWeb) return;

    try {
      await LocalPush.ensureInitialized();
      final androidGranted = await LocalPush.requestPermission();

      final messaging = FirebaseMessaging.instance;

      final settings = await messaging.requestPermission(
        alert: true,
        announcement: false,
        badge: true,
        carPlay: false,
        criticalAlert: false,
        provisional: false,
        sound: true,
      );

      final fcmOk =
          settings.authorizationStatus == AuthorizationStatus.authorized ||
          settings.authorizationStatus == AuthorizationStatus.provisional;
      debugPrint(
        '[FCM] Notification permission status (android=$androidGranted fcm=$fcmOk).',
      );
      // Always register the FCM token while signed in so data-only incoming
      // call pushes / CallKit still work even if banner permission was deferred.
      await syncTokenWithBackend();

      if (_initialized) return;
      _initialized = true;

      await messaging.setForegroundNotificationPresentationOptions(
        alert: true,
        badge: true,
        sound: true,
      );

      messaging.onTokenRefresh.listen((newToken) {
        debugPrint('[FCM] Token refreshed: $newToken');
        _sendTokenToBackend(newToken);
      });

      FirebaseMessaging.onMessage.listen(_onForeground);
      FirebaseMessaging.onMessageOpenedApp.listen(_onOpened);

      final initial = await messaging.getInitialMessage();
      if (initial != null) {
        await _onOpened(initial);
      }

      final accepted = await IncomingCallKit.instance.activeAcceptedCall();
      if (accepted != null) {
        PendingPush.payload = accepted;
        await PushBridge.dispatch?.call(accepted, acceptCall: true);
      }
    } catch (e) {
      debugPrint('[FCM] Push notification initialization error: $e');
    }
  }

  Future<void> _onForeground(RemoteMessage message) async {
    final payload = PushPayload.fromMap({
      ...message.data,
      if (message.notification?.title != null)
        'title': message.notification!.title,
      if (message.notification?.body != null)
        'body': message.notification!.body,
    });
    if (kDebugMode && payload.type == 'NEW_MESSAGE') {
      debugPrint(
        '[ChatDebug][PUSH] id=not-in-push-payload '
        'sender_id=${payload.callerId ?? "unknown"} '
        'current_user_id=not-in-push-payload type=${payload.type} '
        'conversation_id=${payload.conversationId ?? "unknown"} '
        'created_at=not-in-push-payload raw=${jsonEncode(message.data)}',
      );
    }
    debugPrint('[FCM] foreground type=${payload.type} callId=${payload.callId}');
    if (payload.isCallEnded) {
      await IncomingCallKit.instance.end(payload.callId);
      return;
    }
    if (payload.isIncomingCall) {
      final resumed =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      if (!resumed) {
        await IncomingCallKit.instance.showIncoming(payload);
      }
      await PushBridge.dispatch?.call(payload);
      return;
    }
    if (payload.isConfessionNote) {
      unawaited(
        _ref
            .read(confessionNotesWatcherProvider)
            .refresh(notifyIfIncreased: false),
      );
    }
    if (payload.type == 'NEW_MATCH' || payload.type == 'NEW_MESSAGE') {
      _ref.read(chatListRefreshProvider.notifier).state++;
    }
    // Android does not auto-display FCM while the app is open.
    await LocalPush.show(
      payload: payload,
      title: message.notification?.title,
      body: message.notification?.body,
    );
  }

  Future<void> _onOpened(RemoteMessage message) async {
    final payload = PushPayload.fromMap(message.data);
    if (kDebugMode && payload.type == 'NEW_MESSAGE') {
      debugPrint(
        '[ChatDebug][PUSH_OPENED] id=not-in-push-payload '
        'sender_id=${payload.callerId ?? "unknown"} '
        'current_user_id=not-in-push-payload type=${payload.type} '
        'conversation_id=${payload.conversationId ?? "unknown"} '
        'created_at=not-in-push-payload raw=${jsonEncode(message.data)}',
      );
    }
    debugPrint(
      '[FCM] opened type=${payload.type} route=${payload.navigationPath}',
    );
    PendingPush.payload = payload;
    await PushBridge.dispatch?.call(payload);
  }

  /// Retry token registration if it previously failed (e.g. offline at startup).
  Future<void> ensureTokenSynced() async {
    if (kIsWeb || _tokenSynced) return;
    await syncTokenWithBackend();
  }

  /// Fetch FCM Token and register with Django backend.
  Future<void> syncTokenWithBackend() async {
    try {
      final messaging = FirebaseMessaging.instance;
      final token = await messaging.getToken();
      if (token != null && token.isNotEmpty) {
        debugPrint('[FCM] Device Token: $token');
        await _sendTokenToBackend(token);
      }
    } catch (e) {
      debugPrint('[FCM] Failed to get FCM token: $e');
    }
  }

  Future<void> _sendTokenToBackend(String token) async {
    final deviceType = defaultTargetPlatform == TargetPlatform.iOS
        ? 'IOS'
        : 'ANDROID';
    try {
      final success = await _auth.registerPushToken(
        token,
        deviceType: deviceType,
      );
      if (success) {
        _tokenSynced = true;
        debugPrint('[FCM] Registered FCM token successfully with backend.');
      } else {
        _tokenSynced = false;
        debugPrint('[FCM] Backend rejected or failed FCM token registration.');
      }
    } catch (e) {
      _tokenSynced = false;
      debugPrint('[FCM] Error sending token to backend: $e');
    }
  }
}
