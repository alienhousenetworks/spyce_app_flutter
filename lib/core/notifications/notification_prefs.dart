import 'package:shared_preferences/shared_preferences.dart';

import 'confession_notes_notifier.dart' show kConfessionAlertsPrefKey;
import 'push_payload.dart';

/// Per-category alert toggles from Settings → Notifications.
///
/// Stored on the device (SharedPreferences, readable from the FCM background
/// isolate too). They control whether SPYCE shows a banner / tray
/// notification / CallKit ring for that category; data refreshes still happen.
const kMatchAlertsPrefKey = 'notif_match_alerts';
const kMessageAlertsPrefKey = 'notif_message_alerts';
const kLikeAlertsPrefKey = 'notif_like_alerts';
const kCallAlertsPrefKey = 'notif_call_alerts';

Future<bool> _enabled(String key) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(key) ?? true;
  } catch (_) {
    return true;
  }
}

Future<bool> messageAlertsEnabled() => _enabled(kMessageAlertsPrefKey);

/// The pref key governing [payload], or null when no toggle applies.
String? alertPrefKeyFor(PushPayload payload) {
  if (payload.isIncomingCall) return kCallAlertsPrefKey;
  if (payload.isConfessionNote) return kConfessionAlertsPrefKey;
  if (payload.isDirectMessage) return kMessageAlertsPrefKey;
  final type = payload.type.toUpperCase();
  if (type == 'NEW_MATCH' || type == 'MATCH') return kMatchAlertsPrefKey;
  if (type == 'NEW_LIKE' || type == 'LIKE' || type == 'INCOMING_LIKE') {
    return kLikeAlertsPrefKey;
  }
  return null;
}

/// Whether the user wants a visible alert for [payload].
Future<bool> alertsEnabledFor(PushPayload payload) async {
  final key = alertPrefKeyFor(payload);
  if (key == null) return true;
  return _enabled(key);
}
