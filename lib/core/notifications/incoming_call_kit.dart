import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_callkit_incoming/entities/android_params.dart';
import 'package:flutter_callkit_incoming/entities/call_event.dart';
import 'package:flutter_callkit_incoming/entities/call_kit_params.dart';
import 'package:flutter_callkit_incoming/entities/ios_params.dart';
import 'package:flutter_callkit_incoming/entities/notification_params.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../data/repositories/api_repositories.dart';
import '../../features/call/call_controller.dart';
import '../network/api_client.dart';
import '../storage/token_storage.dart';
import 'push_payload.dart';
import 'push_router.dart';

/// Native incoming-call UI (iOS CallKit + Android ConnectionService /
/// full-screen intent) so a killed or backgrounded app can still ring.
class IncomingCallKit {
  IncomingCallKit._();
  static final IncomingCallKit instance = IncomingCallKit._();

  WidgetRef? _ref;
  bool _listening = false;
  static bool _backgroundListening = false;

  void bind(WidgetRef ref) {
    _ref = ref;
    _listen();
  }

  /// The app is closed and only the push handler runs: a decline must still
  /// reach the server, otherwise the caller hears it ring until the end.
  void listenForDeclineInBackground() {
    if (_backgroundListening || _ref != null) return;
    _backgroundListening = true;
    FlutterCallkitIncoming.onEvent.listen((CallEvent? event) {
      if (event?.event != Event.actionCallDecline) return;
      final callId = _payloadOf(event!).callId;
      if (callId != null) unawaited(_endOverHttp(callId, 'rejected'));
    });
  }

  static Future<void> _endOverHttp(String callId, String reason) async {
    try {
      await CallRepository(
        ApiClient(tokenStorage: TokenStorage()),
      ).endCall(callId, reason: reason);
    } catch (e) {
      debugPrint('[CALLKIT] decline could not be sent: $e');
    }
  }

  static PushPayload _payloadOf(CallEvent event) {
    final body = event.body is Map
        ? Map<dynamic, dynamic>.from(event.body as Map)
        : <dynamic, dynamic>{};
    return PushPayload.fromMap(
      body['extra'] is Map
          ? Map<dynamic, dynamic>.from(body['extra'] as Map)
          : body,
    );
  }

  void _listen() {
    if (_listening) return;
    _listening = true;
    FlutterCallkitIncoming.onEvent.listen((CallEvent? event) {
      if (event == null) return;
      final payload = _payloadOf(event);
      final ref = _ref;
      switch (event.event) {
        case Event.actionCallAccept:
          if (ref != null) {
            unawaited(handlePushPayload(ref, payload, acceptCall: true));
          } else {
            PendingPush.payload = payload;
            PendingPush.acceptCall = true;
          }
        case Event.actionCallDecline:
        case Event.actionCallTimeout:
        case Event.actionCallEnded:
          final callState = ref?.read(callControllerProvider);
          // Closing the ring screen of an old call also fires "ended": never
          // hang up a different call because of it.
          final isCurrent =
              callState != null &&
              callState.isLive &&
              (payload.callId == null || payload.callId == callState.callId);
          if (ref != null && isCurrent) {
            unawaited(
              ref.read(callControllerProvider.notifier).hangup(
                    reason: event.event == Event.actionCallTimeout
                        ? 'no_answer'
                        : callState.phase == CallPhase.incoming
                        ? 'rejected'
                        : 'ended_by_user',
                    silent: true,
                  ),
            );
          } else if (payload.callId != null &&
              event.event == Event.actionCallDecline) {
            unawaited(_endOverHttp(payload.callId!, 'rejected'));
          }
          if (callState?.isLive != true || isCurrent) {
            unawaited(FlutterCallkitIncoming.endAllCalls());
          }
        case Event.actionCallIncoming:
        case Event.actionCallStart:
        case Event.actionCallCallback:
        case Event.actionCallToggleHold:
        case Event.actionCallToggleMute:
        case Event.actionCallToggleDmtf:
        case Event.actionCallToggleGroup:
        case Event.actionCallToggleAudioSession:
        case Event.actionDidUpdateDevicePushTokenVoip:
        case Event.actionCallCustom:
        case Event.actionCallConnected:
          break;
      }
    });
  }

  Future<void> showIncoming(PushPayload payload) async {
    final callId = payload.callId;
    if (callId == null || callId.isEmpty) return;
    final uuid = _asUuid(callId);
    final params = CallKitParams(
      id: uuid,
      nameCaller: payload.callerName ?? 'Incoming call',
      appName: 'SPYCE',
      type: payload.isVideo ? 1 : 0,
      textAccept: 'Accept',
      textDecline: 'Decline',
      duration: 90000,
      extra: {
        'type': 'INCOMING_CALL',
        'call_id': callId,
        'caller_id': payload.callerId ?? '',
        'caller_name': payload.callerName ?? '',
        'call_type': payload.callType ?? 'VOICE',
      },
      missedCallNotification: const NotificationParams(
        showNotification: true,
        isShowCallback: false,
        subtitle: 'Missed call',
      ),
      android: const AndroidParams(
        isCustomNotification: true,
        isShowLogo: true,
        incomingCallNotificationChannelName: 'Incoming calls',
        missedCallNotificationChannelName: 'Missed calls',
        isShowFullLockedScreen: true,
        isImportant: true,
        isShowCallID: false,
      ),
      ios: const IOSParams(
        handleType: 'generic',
        supportsVideo: true,
        audioSessionMode: 'voiceChat',
      ),
    );
    await FlutterCallkitIncoming.showCallkitIncoming(params);
  }

  Future<void> end(String? callId) async {
    try {
      if (callId != null && callId.isNotEmpty) {
        await FlutterCallkitIncoming.endCall(_asUuid(callId));
      }
      // Always clear any orphaned native CallKit / ConnectionService session
      // left behind after a force-close or mismatched UUID.
      await FlutterCallkitIncoming.endAllCalls();
    } catch (e) {
      debugPrint('[CALLKIT] end error: $e');
    }
  }

  /// Resume a call the OS already accepted while Flutter was launching.
  Future<PushPayload?> activeAcceptedCall() async {
    try {
      final calls = await FlutterCallkitIncoming.activeCalls();
      if (calls is! List || calls.isEmpty) return null;
      final first = calls.first;
      if (first is! Map) {
        await FlutterCallkitIncoming.endAllCalls();
        return null;
      }
      // Ignore stale/unaccepted OS call entries left over from a previous
      // force-closed session so reopening the app does not show stuck UI.
      if (first['isAccepted'] != true) {
        await FlutterCallkitIncoming.endAllCalls();
        return null;
      }
      final extra = first['extra'] is Map
          ? Map<dynamic, dynamic>.from(first['extra'] as Map)
          : first;
      return PushPayload.fromMap(extra);
    } catch (e) {
      debugPrint('[CALLKIT] activeCalls failed: $e');
      return null;
    }
  }

  String _asUuid(String callId) {
    final uuidRe = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    );
    if (uuidRe.hasMatch(callId)) return callId;
    return const Uuid().v5(
      '6ba7b811-9dad-11d1-80b4-00c04fd430c8',
      'spyce-call-$callId',
    );
  }
}
