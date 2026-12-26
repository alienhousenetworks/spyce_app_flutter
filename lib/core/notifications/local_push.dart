import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'push_payload.dart';
import 'push_router.dart';

const androidDefaultChannelId = 'spyce_default';
const androidCallChannelId = 'spyce_incoming_calls';

const _messagesGroupKey = 'spyce_group_messages';
const _likesGroupKey = 'spyce_group_likes';
const _messagesSummaryId = 10001;
const _likesSummaryId = 10002;
const _likeIndividualIdBase = 20000;
const _maxIndividualLikes = 3;

const _msgStatePrefsKey = 'spyce_notif_msg_state_v1';
const _likeCountPrefsKey = 'spyce_notif_like_count_v1';
const _canSeeLikesPrefsKey = 'spyce_notif_can_see_likes_v1';

/// Android tray notifications. FCM does not display a system notification while
/// the app is in the foreground; this helper does. Also used from the FCM
/// background isolate for data-only pushes so messages and likes can be grouped.
class LocalPush {
  LocalPush._();

  static final _plugin = FlutterLocalNotificationsPlugin();
  static bool _ready = false;

  static Future<void> ensureInitialized() async {
    if (_ready || kIsWeb) return;
    const androidInit = AndroidInitializationSettings(
      '@drawable/ic_stat_spyce',
    );
    await _plugin.initialize(
      const InitializationSettings(
        android: androidInit,
        iOS: DarwinInitializationSettings(),
      ),
      onDidReceiveNotificationResponse: _onTap,
    );

    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    await android?.createNotificationChannel(
      const AndroidNotificationChannel(
        androidCallChannelId,
        'Incoming calls',
        description: 'Full-screen incoming SPYCE calls',
        importance: Importance.max,
        playSound: true,
        enableVibration: true,
      ),
    );
    await android?.createNotificationChannel(
      const AndroidNotificationChannel(
        androidDefaultChannelId,
        'SPYCE',
        description: 'Matches, messages, and account alerts',
        importance: Importance.high,
        playSound: true,
        enableVibration: true,
      ),
    );
    _ready = true;
  }

  static Future<bool> requestPermission() async {
    if (kIsWeb) return false;
    await ensureInitialized();
    var granted = false;
    try {
      final android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      granted = await android?.requestNotificationsPermission() ?? false;
    } catch (_) {}
    try {
      final status = await Permission.notification.request();
      granted = granted || status.isGranted || status.isLimited;
    } catch (_) {}
    return granted;
  }

  /// Caches whether the signed-in user is allowed to see who liked them so
  /// background/killed like notifications enforce the same privacy rule.
  static Future<void> setCanSeeIncomingLikes(bool allowed) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_canSeeLikesPrefsKey, allowed);
    } catch (_) {}
  }

  static bool _isLikeType(PushPayload payload) {
    final t = payload.type.toUpperCase();
    return t == 'NEW_LIKE' || t == 'LIKE' || t == 'INCOMING_LIKE';
  }

  static bool _isMatchType(PushPayload payload) {
    final t = payload.type.toUpperCase();
    return t == 'NEW_MATCH' || t == 'MATCH';
  }

  static Future<void> show({
    required PushPayload payload,
    String? title,
    String? body,
  }) async {
    if (kIsWeb) return;
    if (payload.isIncomingCall) return;
    await ensureInitialized();

    if (_isLikeType(payload)) {
      await _showGroupedLike(payload: payload, title: title, body: body);
      return;
    }

    if (payload.isDirectMessage &&
        payload.conversationId != null &&
        payload.conversationId!.trim().isNotEmpty) {
      await _showGroupedMessage(payload: payload, title: title, body: body);
      return;
    }

    // Matches and all other alerts stay ungrouped with their own notification.
    final resolvedTitle = (title ?? payload.title).trim();
    final resolvedBody = (body ?? payload.body).trim();
    if (resolvedTitle.isEmpty && resolvedBody.isEmpty) return;

    final notifId = _isMatchType(payload)
        ? ('match_${DateTime.now().microsecondsSinceEpoch}'.hashCode &
              0x7fffffff)
        : _idFor(payload);
    await _showWithFallback(
      id: notifId,
      title: resolvedTitle.isEmpty ? 'SPYCE' : resolvedTitle,
      body: resolvedBody,
      payload: jsonEncode(payload.raw),
    );
  }

  static Future<void> _showGroupedMessage({
    required PushPayload payload,
    String? title,
    String? body,
  }) async {
    final convId = payload.conversationId!.trim();
    final resolvedTitle = (title ?? payload.title).trim();
    final resolvedBody = (body ?? payload.body).trim();
    final notifTitle = resolvedTitle.isEmpty ? 'New message' : resolvedTitle;
    final notifBody = resolvedBody.isEmpty ? 'Sent you a message' : resolvedBody;

    final prefs = await SharedPreferences.getInstance();
    final state = _readMessageState(prefs);
    final prev = state[convId];
    final prevCount = prev is Map ? ((prev['count'] as num?)?.toInt() ?? 0) : 0;
    state[convId] = {
      'title': notifTitle,
      'body': notifBody,
      'count': prevCount + 1,
    };
    await prefs.setString(_msgStatePrefsKey, jsonEncode(state));

    // One notification per conversation — same ID updates the latest text.
    final convNotifId = _messageIdFor(convId);
    await _showWithFallback(
      id: convNotifId,
      title: notifTitle,
      body: notifBody,
      payload: jsonEncode(payload.raw),
      groupKey: _messagesGroupKey,
    );

    await _updateMessageSummary(state);
  }

  static Future<void> _updateMessageSummary(
    Map<String, dynamic> state,
  ) async {
    final chatCount = state.length;
    if (chatCount <= 1) {
      try {
        await _plugin.cancel(_messagesSummaryId);
      } catch (_) {}
      return;
    }

    var totalMessages = 0;
    final lines = <String>[];
    for (final entry in state.values) {
      if (entry is! Map) continue;
      final c = (entry['count'] as num?)?.toInt() ?? 1;
      totalMessages += c;
      final t = (entry['title'] ?? 'Chat').toString();
      final b = (entry['body'] ?? '').toString();
      lines.add(b.isEmpty ? t : '$t: $b');
    }

    final summaryText = '$totalMessages messages from $chatCount chats';
    final android = AndroidNotificationDetails(
      androidDefaultChannelId,
      'SPYCE',
      channelDescription: 'Matches, messages, and account alerts',
      importance: Importance.high,
      priority: Priority.high,
      icon: 'ic_stat_spyce',
      color: const Color(0xFFD83A14),
      groupKey: _messagesGroupKey,
      setAsGroupSummary: true,
      groupAlertBehavior: GroupAlertBehavior.children,
      styleInformation: InboxStyleInformation(
        lines,
        contentTitle: summaryText,
        summaryText: summaryText,
      ),
    );
    await _plugin.show(
      _messagesSummaryId,
      'SPYCE',
      summaryText,
      NotificationDetails(android: android),
      payload: jsonEncode({'type': 'NEW_MESSAGE', 'route': '/app/chat'}),
    );
  }

  static Future<void> _showGroupedLike({
    required PushPayload payload,
    String? title,
    String? body,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final canSeeLikes = prefs.getBool(_canSeeLikesPrefsKey) ?? false;
    final nextCount = (prefs.getInt(_likeCountPrefsKey) ?? 0) + 1;
    await prefs.setInt(_likeCountPrefsKey, nextCount);

    // Privacy: never reveal names or photos when the user isn't allowed to see
    // who liked them.
    final resolvedTitle = canSeeLikes
        ? ((title ?? payload.title).trim().isEmpty
              ? 'New Like!'
              : (title ?? payload.title).trim())
        : 'New Like';
    final resolvedBody = canSeeLikes
        ? ((body ?? payload.body).trim().isEmpty
              ? 'Someone liked your profile'
              : (body ?? payload.body).trim())
        : 'You have a new like';

    final tapPayload = jsonEncode(
      canSeeLikes
          ? payload.raw
          : {'type': 'NEW_LIKE', 'route': '/app/chat'},
    );

    if (nextCount <= _maxIndividualLikes) {
      await _showWithFallback(
        id: _likeIndividualIdBase + nextCount,
        title: resolvedTitle,
        body: resolvedBody,
        payload: tapPayload,
        groupKey: _likesGroupKey,
        includeLargeIcon: canSeeLikes,
      );
      if (nextCount >= 2) {
        final summary = '$nextCount new likes';
        await _showLikeSummary(summary, tapPayload);
      }
      return;
    }

    // 4th+ like: collapse all individual like notifications into one summary.
    for (var i = 1; i <= _maxIndividualLikes; i++) {
      try {
        await _plugin.cancel(_likeIndividualIdBase + i);
      } catch (_) {}
    }
    await _showLikeSummary('$nextCount new likes', tapPayload);
  }

  static Future<void> _showLikeSummary(String summary, String payload) async {
    final android = AndroidNotificationDetails(
      androidDefaultChannelId,
      'SPYCE',
      channelDescription: 'Matches, messages, and account alerts',
      importance: Importance.high,
      priority: Priority.high,
      icon: 'ic_stat_spyce',
      color: const Color(0xFFD83A14),
      groupKey: _likesGroupKey,
      setAsGroupSummary: true,
      groupAlertBehavior: GroupAlertBehavior.children,
      styleInformation: InboxStyleInformation(
        const [],
        contentTitle: summary,
        summaryText: summary,
      ),
    );
    await _plugin.show(
      _likesSummaryId,
      summary,
      'Open SPYCE to see your likes',
      NotificationDetails(android: android),
      payload: payload,
    );
  }

  /// Clears grouped message notifications for one conversation when opened.
  static Future<void> clearMessagesForConversation(
    String conversationId,
  ) async {
    if (kIsWeb || conversationId.trim().isEmpty) return;
    await ensureInitialized();
    final convId = conversationId.trim();
    try {
      await _plugin.cancel(_messageIdFor(convId));
      final prefs = await SharedPreferences.getInstance();
      final state = _readMessageState(prefs);
      if (state.remove(convId) != null) {
        await prefs.setString(_msgStatePrefsKey, jsonEncode(state));
        await _updateMessageSummary(state);
      }
    } catch (_) {}
  }

  /// Clears all grouped message notifications when the user opens the Chat list.
  static Future<void> clearAllMessages() async {
    if (kIsWeb) return;
    await ensureInitialized();
    try {
      final prefs = await SharedPreferences.getInstance();
      final state = _readMessageState(prefs);
      for (final convId in state.keys) {
        await _plugin.cancel(_messageIdFor(convId));
      }
      await _plugin.cancel(_messagesSummaryId);
      await prefs.remove(_msgStatePrefsKey);
    } catch (_) {}
  }

  /// Clears grouped like notifications and resets the counter when Likes opens.
  static Future<void> clearLikes() async {
    if (kIsWeb) return;
    await ensureInitialized();
    try {
      for (var i = 1; i <= _maxIndividualLikes; i++) {
        await _plugin.cancel(_likeIndividualIdBase + i);
      }
      await _plugin.cancel(_likesSummaryId);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_likeCountPrefsKey, 0);
    } catch (_) {}
  }

  static Map<String, dynamic> _readMessageState(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(_msgStatePrefsKey);
      if (raw == null || raw.isEmpty) return <String, dynamic>{};
      final decoded = jsonDecode(raw);
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  static Future<void> _showWithFallback({
    required int id,
    required String title,
    required String body,
    required String payload,
    String? groupKey,
    bool includeLargeIcon = true,
  }) async {
    final android = AndroidNotificationDetails(
      androidDefaultChannelId,
      'SPYCE',
      channelDescription: 'Matches, messages, and account alerts',
      importance: Importance.high,
      priority: Priority.high,
      icon: 'ic_stat_spyce',
      largeIcon: includeLargeIcon
          ? const DrawableResourceAndroidBitmap('ic_launcher_foreground')
          : null,
      color: const Color(0xFFD83A14),
      playSound: true,
      enableVibration: true,
      groupKey: groupKey,
      groupAlertBehavior: GroupAlertBehavior.all,
    );
    try {
      await _plugin.show(
        id,
        title,
        body,
        NotificationDetails(android: android),
        payload: payload,
      );
    } catch (e) {
      debugPrint(
        '[FCM] LocalPush.show with largeIcon failed, retrying without: $e',
      );
      final fallbackAndroid = AndroidNotificationDetails(
        androidDefaultChannelId,
        'SPYCE',
        channelDescription: 'Matches, messages, and account alerts',
        importance: Importance.high,
        priority: Priority.high,
        icon: 'ic_stat_spyce',
        color: const Color(0xFFD83A14),
        playSound: true,
        enableVibration: true,
        groupKey: groupKey,
        groupAlertBehavior: GroupAlertBehavior.all,
      );
      await _plugin.show(
        id,
        title,
        body,
        NotificationDetails(android: fallbackAndroid),
        payload: payload,
      );
    }
  }

  static int _messageIdFor(String conversationId) =>
      ('msg_$conversationId'.hashCode & 0x7fffffff);

  static int _idFor(PushPayload payload) {
    final key =
        payload.conversationId ??
        payload.callId ??
        (payload.type.isEmpty
            ? DateTime.now().millisecondsSinceEpoch.toString()
            : payload.type);
    return key.hashCode & 0x7fffffff;
  }

  static void _onTap(NotificationResponse resp) {
    final raw = resp.payload;
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      final map = decoded is Map ? decoded : <String, dynamic>{};
      final payload = PushPayload.fromMap(map);
      PendingPush.payload = payload;
      PushBridge.dispatch?.call(payload);
    } catch (e) {
      debugPrint('[FCM] local notification tap parse failed: $e');
    }
  }
}
