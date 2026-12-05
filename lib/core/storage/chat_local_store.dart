import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/user_models.dart';
import '../utils/chat_message_merge.dart';

/// Device-local chat cache with WhatsApp-style **vanish after 48 hours**.
///
/// - Load previous messages from device storage first (no DB wait).
/// - Persist after network sync / send.
/// - Auto-purge messages older than [vanishAfter].
class ChatLocalStore {
  ChatLocalStore._();
  static final instance = ChatLocalStore._();

  /// Vanish mode ON by default — messages older than this are dropped locally.
  static const vanishAfter = Duration(hours: 48);
  static const vanishModeDefault = true;

  static const _prefix = 'chat_msgs_v1_';
  static const _vanishKey = 'chat_vanish_mode';
  static const _confessionNotesKey = 'chat_confession_notes_v1';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  String _key(String conversationId) => '$_prefix$conversationId';

  Future<bool> isVanishModeOn() async {
    final p = await _prefs;
    return p.getBool(_vanishKey) ?? vanishModeDefault;
  }

  Future<void> setVanishMode(bool on) async {
    final p = await _prefs;
    await p.setBool(_vanishKey, on);
  }

  /// Instant local load (filtered by vanish window when enabled).
  Future<List<ChatMessage>> load(String conversationId, {String? myId}) async {
    final p = await _prefs;
    final raw = p.getString(_key(conversationId));
    if (raw == null || raw.isEmpty) return [];

    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      final vanish = await isVanishModeOn();
      final cutoff = DateTime.now().subtract(vanishAfter);
      final out = <ChatMessage>[];
      for (final item in list) {
        if (item is! Map) continue;
        final m = ChatMessage.fromJson(
          Map<String, dynamic>.from(item),
          myId: myId,
        );
        if (vanish && m.createdAt != null && m.createdAt!.isBefore(cutoff)) {
          continue;
        }
        out.add(m);
      }
      final deduped = await attachConfessionContexts(
        conversationId,
        dedupeChatMessages(out),
      );
      deduped.sort((a, b) {
        final aT = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bT = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return aT.compareTo(bT);
      });
      // If we dropped any expired or duplicate entries, rewrite clean cache
      if (deduped.length != list.length) {
        await save(conversationId, deduped);
      }
      return deduped;
    } catch (_) {
      return [];
    }
  }

  /// Replace full conversation cache (applies vanish filter + ID dedupe).
  Future<void> save(String conversationId, List<ChatMessage> messages) async {
    final vanish = await isVanishModeOn();
    final cutoff = DateTime.now().subtract(vanishAfter);
    final kept = dedupeChatMessages(messages).where((m) {
      if (!vanish) return true;
      if (m.createdAt == null) return true;
      return !m.createdAt!.isBefore(cutoff);
    }).toList();

    final encoded = jsonEncode(kept.map(_toMap).toList());
    final p = await _prefs;
    await p.setString(_key(conversationId), encoded);
  }

  /// Merge server list with local.
  /// Server is source of truth for persisted ids (one-time media soft-deleted
  /// server-side must drop out of local cache). Keep only optimistic locals.
  Future<List<ChatMessage>> mergeAndSave({
    required String conversationId,
    required List<ChatMessage> local,
    required List<ChatMessage> remote,
    String? myId,
  }) async {
    final byId = <String, ChatMessage>{};
    // Optimistic / failed sends that never hit the server yet
    for (final m in local) {
      final id = m.id;
      if (id.startsWith('local-') || id.startsWith('temp')) {
        byId[id] = m;
      }
    }
    for (final m in remote) {
      byId[m.id] = m;
      // Drop matching optimistic row if server returned real id via client_message_id
      if (m.clientMessageId != null && m.clientMessageId!.isNotEmpty) {
        byId.remove(m.clientMessageId);
      }
    }
    final merged = await attachConfessionContexts(
      conversationId,
      byId.values.toList(),
    )
      ..sort((a, b) {
        final aT = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bT = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return aT.compareTo(bT);
      });
    await save(conversationId, merged);
    return load(conversationId, myId: myId);
  }

  /// Remember which confession a note replied to so the Instagram-style banner
  /// appears in chat immediately even if the server message payload omits it.
  Future<void> saveConfessionNoteContext({
    String? conversationId,
    required String noteText,
    required ConfessionReplyContext context,
  }) async {
    final normalized = noteText.trim();
    if (normalized.isEmpty) return;
    final p = await _prefs;
    final list = _readNoteContextList(p);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cutoffMs = nowMs - const Duration(days: 7).inMilliseconds;
    list.removeWhere((e) {
      final savedAt = (e['saved_at_ms'] as num?)?.toInt() ?? 0;
      if (savedAt < cutoffMs) return true;
      final sameConv =
          (e['conversation_id']?.toString() ?? '') == (conversationId ?? '');
      final sameText = (e['note_text']?.toString() ?? '') == normalized;
      return sameConv && sameText;
    });
    list.add({
      if (conversationId != null && conversationId.isNotEmpty)
        'conversation_id': conversationId,
      'note_text': normalized,
      'saved_at_ms': nowMs,
      'context': context.toJson(),
    });
    await p.setString(_confessionNotesKey, jsonEncode(list));
  }

  /// Attach any locally remembered [ConfessionReplyContext] onto matching
  /// messages that didn't already carry confession metadata from the server.
  Future<List<ChatMessage>> attachConfessionContexts(
    String conversationId,
    List<ChatMessage> messages,
  ) async {
    if (messages.isEmpty) return messages;
    final p = await _prefs;
    final list = _readNoteContextList(p);
    if (list.isEmpty) return messages;

    var changed = false;
    final out = <ChatMessage>[];
    for (final m in messages) {
      if (m.confessionReply != null || m.text.trim().isEmpty) {
        out.add(m);
        continue;
      }
      final norm = m.text.trim();
      Map<String, dynamic>? matched;
      for (final entry in list.reversed) {
        if ((entry['note_text']?.toString() ?? '') != norm) continue;
        final conv = entry['conversation_id']?.toString() ?? '';
        if (conv.isNotEmpty && conv == conversationId) {
          matched = entry;
          break;
        }
        if (conv.isEmpty && m.isMe) {
          matched = entry;
          entry['conversation_id'] = conversationId;
          changed = true;
          break;
        }
      }
      if (matched != null && matched['context'] is Map) {
        final ctx = ConfessionReplyContext.tryFromJson({
          'confession_reply': matched['context'],
        });
        if (ctx != null) {
          out.add(m.copyWith(confessionReply: ctx));
          continue;
        }
      }
      out.add(m);
    }
    if (changed) {
      await p.setString(_confessionNotesKey, jsonEncode(list));
    }
    return out;
  }

  List<Map<String, dynamic>> _readNoteContextList(SharedPreferences p) {
    final raw = p.getString(_confessionNotesKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> append(String conversationId, ChatMessage message) async {
    final existing = await load(conversationId);
    final without = existing.where((m) => m.id != message.id).toList();
    without.add(message);
    await save(conversationId, without);
  }

  Future<void> clearConversation(String conversationId) async {
    final p = await _prefs;
    await p.remove(_key(conversationId));
  }

  Map<String, dynamic> _toMap(ChatMessage m) => {
        'id': m.id,
        'conversation': m.conversationId,
        'conversation_id': m.conversationId,
        'sender_id': m.senderId,
        'text': m.text,
        'content': {
          'text': m.text,
          if (m.mediaUrl != null) 'url': m.mediaUrl,
          if (m.replyTo != null) 'reply_to': m.replyTo!.toJson(),
          if (m.confessionReply != null)
            'confession_reply': m.confessionReply!.toJson(),
        },
        'message_type': m.messageType,
        if (m.mediaUrl != null) 'media_url': m.mediaUrl,
        if (m.replyTo != null) 'reply_to': m.replyTo!.toJson(),
        if (m.confessionReply != null)
          'confession_reply': m.confessionReply!.toJson(),
        if (m.createdAt != null) 'created_at': m.createdAt!.toIso8601String(),
        'is_me': m.isMe,
        if (m.clientMessageId != null) 'client_message_id': m.clientMessageId,
        'is_seen': m.isSeen,
        if (m.deliveredAt != null)
          'delivered_at': m.deliveredAt!.toIso8601String(),
        'is_deleted': m.isDeleted,
      };
}
