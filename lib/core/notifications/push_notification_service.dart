import 'dart:async';
import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/api_repositories.dart';
import '../../features/call/call_controller.dart';
import '../../features/chat/chat_page.dart';
import '../config/firebase_options.dart';
import 'confession_notes_notifier.dart';
import 'dm_banner_host.dart';
import 'incoming_call_kit.dart';
import 'local_push.dart';
import 'notification_prefs.dart';
import 'push_payload.dart';
import 'push_router.dart';

/// Must be a top-level function. Wakes a killed Android process for calls
/// and shows a tray notification when FCM is data-only.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kReleaseMode) debugPrint = (String? message, {int? wrapWidth}) {};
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
  final wantsAlert = await alertsEnabledFor(payload);
  if (payload.isIncomingCall) {
    if (wantsAlert) {
      await IncomingCallKit.instance.showIncoming(payload);
      IncomingCallKit.instance.listenForDeclineInBackground();
    }
    return;
  }
  PendingPush.payload = payload;
  // Data-only FCM (no notification block) never hits the system tray.
  if (message.notification == null && wantsAlert) {
    try {
      await LocalPush.show(
        payload: payload,
        title: message.notification?.title,
        body: message.notification?.body,
      );
    } catch (e) {
      debugPrint('[FCM] background LocalPush.show failed: $e');
    }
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

      // The app shows its own banner while it is open; a system banner on
      // top of it would show every message twice on iPhone.
      await messaging.setForegroundNotificationPresentationOptions(
        alert: false,
        badge: true,
        sound: false,
      );

      messaging.onTokenRefresh.listen((newToken) {
        debugPrint('[FCM] Token refreshed');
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
        PendingPush.acceptCall = true;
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
      final callState = _ref.read(callControllerProvider);
      if (callState.isLive &&
          (payload.callId == null ||
              payload.callId!.isEmpty ||
              payload.callId == callState.callId)) {
        await _ref
            .read(callControllerProvider.notifier)
            .hangup(reason: 'remote_end', silent: true, notifyPeer: false);
      }
      return;
    }
    if (payload.isIncomingCall) {
      final resumed =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      if (!resumed && await alertsEnabledFor(payload)) {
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
    if (payload.type == 'NEW_MATCH' || payload.isDirectMessage) {
      _ref.read(chatListRefreshProvider.notifier).state++;
    }
    // Data refreshes above always run; visible alerts honour the user's
    // per-category toggles in Notification Settings.
    if (!await alertsEnabledFor(payload)) return;
    if (payload.isDirectMessage) {
      final convId = payload.conversationId?.trim() ?? '';
      final activeConvId = _ref.read(activeChatConversationIdProvider);
      debugPrint(
        '[DM-BANNER] FCM foreground DM convId=$convId active=$activeConvId '
        'life=${WidgetsBinding.instance.lifecycleState} type=${payload.type}',
      );
      // Suppress pop-up & tray alert if the user is already inside this chat.
      if (convId.isNotEmpty && activeConvId == convId) {
        return;
      }
      final life = WidgetsBinding.instance.lifecycleState;
      final inForeground = life == null || life == AppLifecycleState.resumed;
      if (inForeground) {
        final senderName =
            (message.notification?.title ?? payload.peerName ?? payload.title)
                .trim();
        final preview = (message.notification?.body ?? payload.body).trim();
        final alertId =
            '${convId}_${DateTime.now().millisecondsSinceEpoch}';
        final initialAlert = InAppDmAlert(
          id: alertId,
          conversationId: convId,
          senderName: senderName.isEmpty ? 'New message' : senderName,
          messagePreview: preview.isEmpty ? 'Sent you a new message' : preview,
          senderImage: payload.peerImage,
          senderUserId: payload.peerUserId,
        );
        _ref.read(incomingDmWatcherProvider).markNotified(convId);
        _ref.read(inAppDmBannerProvider.notifier).state = initialAlert;
        if (initialAlert.senderImage == null ||
            initialAlert.senderImage!.isEmpty) {
          unawaited(_enrichDmBannerAvatar(initialAlert));
        }
        return;
      }
    }
    // Android does not auto-display FCM while the app is open.
    await LocalPush.show(
      payload: payload,
      title: message.notification?.title,
      body: message.notification?.body,
    );
  }

  /// If the FCM payload didn't include `sender_image`, look up the peer's
  /// avatar from conversations so the in-app DM banner shows their photo.
  Future<void> _enrichDmBannerAvatar(InAppDmAlert alert) async {
    if (alert.conversationId.isEmpty &&
        (alert.senderUserId == null || alert.senderUserId!.isEmpty)) {
      return;
    }
    try {
      final convos = await _ref.read(chatRepositoryProvider).getConversations();
      for (final c in convos) {
        final matchesConv =
            alert.conversationId.isNotEmpty && c.id == alert.conversationId;
        final matchesPeer =
            alert.senderUserId != null &&
            alert.senderUserId!.isNotEmpty &&
            c.peerUserId == alert.senderUserId;
        if (matchesConv || matchesPeer) {
          final current = _ref.read(inAppDmBannerProvider);
          if (current?.id != alert.id) return;
          final img = c.peerImage;
          final name = (c.peerUsername != null && c.peerUsername!.isNotEmpty)
              ? '@${c.peerUsername}'
              : c.peerName;
          _ref.read(inAppDmBannerProvider.notifier).state = current!.copyWith(
            senderImage: (img != null && img.isNotEmpty) ? img : null,
            senderName:
                (current.senderName == 'New message' &&
                    name != null &&
                    name.isNotEmpty)
                ? name
                : null,
          );
          return;
        }
      }
    } catch (_) {}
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

  /// This device's current FCM token, or null if unavailable (web/offline).
  /// Sent on logout so the backend deactivates this device and stops
  /// delivering the previous user's pushes to it.
  Future<String?> currentToken() async {
    if (kIsWeb) return null;
    try {
      return await FirebaseMessaging.instance
          .getToken()
          .timeout(const Duration(seconds: 3));
    } catch (e) {
      debugPrint('[FCM] Could not read token for logout: $e');
      return null;
    }
  }

  /// Forget the "already registered" state so the next sign-in re-registers
  /// this device for the new user.
  void markSignedOut() {
    _tokenSynced = false;
  }

  /// Fetch FCM Token and register with Django backend.
  Future<void> syncTokenWithBackend() async {
    try {
      final messaging = FirebaseMessaging.instance;
      final token = await messaging.getToken();
      if (token != null && token.isNotEmpty) {
        debugPrint('[FCM] Device token received');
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
