import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/user_models.dart';
import '../utils/chat_message_merge.dart';

/// Device-local chat cache for instant chat history rendering.
///
/// - Load previous messages from device storage first (no DB wait).
/// - Persist after network sync / send.
class ChatLocalStore {
  ChatLocalStore._();
  static final instance = ChatLocalStore._();

  /// Retained for compatibility with older saved preferences. Message history
  /// is no longer expired locally; the server is the source of truth.
  static const vanishAfter = Duration(hours: 48);
  static const vanishModeDefault = false;

  static const _prefix = 'chat_msgs_v1_';
  static const _conversationsKey = 'chat_conversations_v1';
  static const _vanishKey = 'chat_vanish_mode';
  static const _confessionNotesKey = 'chat_confession_notes_v1';
  static const _deletedConfessionsKey = 'deleted_confession_ids_v1';
  static const _lastOpenedKey = 'chat_last_opened_v1';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  /// Read the last inbox snapshot for immediate display while the server loads.
  Future<List<ConversationItem>> loadConversations() async {
    try {
      final raw = (await _prefs).getString(_conversationsKey);
      if (raw == null || raw.isEmpty) return [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((item) => ConversationItem.fromJson(
                Map<String, dynamic>.from(item),
              ))
          .where((conversation) => conversation.id.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Persist the latest server inbox snapshot between section changes and app
  /// updates. A successful server response replaces this cache.
  Future<void> saveConversations(List<ConversationItem> conversations) async {
    final data = conversations.map((conversation) {
      return {
        'id': conversation.id,
        'other_user': {
          'id': conversation.peerUserId,
          'username': conversation.peerUsername,
          'first_name': conversation.peerName,
          'image_url': conversation.peerImage,
          'is_online': conversation.isOnline,
          'last_seen': conversation.lastSeen,
        },
        'last_message': conversation.lastMessage == null
            ? null
            : {
                'content': {'text': conversation.lastMessage},
                'sender_id': conversation.lastMessageSenderId,
                'is_seen': conversation.lastMessageIsSeen,
                'created_at': conversation.updatedAt?.toIso8601String(),
              },
        'updated_at': conversation.updatedAt?.toIso8601String(),
        'unread_count': conversation.unreadCount,
      };
    }).toList();
    await (await _prefs).setString(_conversationsKey, jsonEncode(data));
  }

  /// Purge all locally cached chat messages and confession metadata on logout/delete.
  Future<void> clearAll() async {
    try {
      final p = await _prefs;
      final keys = p.getKeys().where((k) =>
          k.startsWith(_prefix) ||
          k == _conversationsKey ||
          k == _vanishKey ||
          k == _confessionNotesKey ||
          k == _deletedConfessionsKey ||
          k == _lastOpenedKey);
      for (final k in keys) {
        await p.remove(k);
      }
    } catch (_) {}
  }

  String _key(String conversationId) => '$_prefix$conversationId';

  /// Locally recorded deleted confession IDs (shared with ConfessionsPage so
  /// stale server caches never revive deleted confessions or their chat cards).
  Future<Set<String>> getDeletedConfessionIds() async {
    try {
      final p = await _prefs;
      final saved = p.getStringList(_deletedConfessionsKey) ?? const [];
      return saved.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    } catch (_) {
      return {};
    }
  }

  /// Mark a confession as deleted locally and immediately collapse any cached
  /// chat reply banners referencing it to "Replied to a confession".
  Future<void> markConfessionDeleted({
    Iterable<String> confessionIds = const [],
    String? confessionText,
  }) async {
    final ids = confessionIds
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    final normText = confessionText?.trim() ?? '';
    if (ids.isEmpty && normText.isEmpty) return;

    final p = await _prefs;

    // 1) Persist deleted IDs (keep most recent 200)
    if (ids.isNotEmpty) {
      final existing = (p.getStringList(_deletedConfessionsKey) ?? const [])
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final seen = existing.toSet();
      for (final id in ids) {
        if (seen.add(id)) existing.add(id);
      }
      final trimmed = existing.length > 200
          ? existing.sublist(existing.length - 200)
          : existing;
      await p.setStringList(_deletedConfessionsKey, trimmed);
    }

    bool matchesContextMap(Map<String, dynamic> ctx) {
      final ctxId = (ctx['confession_id'] ?? ctx['id'] ?? '').toString().trim();
      final ctxText =
          (ctx['confession_text'] ?? ctx['text'] ?? '').toString().trim();
      if (ctxId.isNotEmpty && ids.contains(ctxId)) return true;
      if (normText.isNotEmpty && ctxText.isNotEmpty && ctxText == normText) {
        return true;
      }
      return false;
    }

    // 2) Update remembered confession-note context entries
    final noteList = _readNoteContextList(p);
    var notesChanged = false;
    for (final entry in noteList) {
      final ctxRaw = entry['context'];
      if (ctxRaw is! Map) continue;
      final ctx = Map<String, dynamic>.from(ctxRaw);
      if (!matchesContextMap(ctx)) continue;
      if (ctx['is_deleted'] != true ||
          (ctx['confession_text']?.toString().isNotEmpty ?? false)) {
        ctx['is_deleted'] = true;
        ctx['confession_text'] = '';
        entry['context'] = ctx;
        notesChanged = true;
      }
    }
    if (notesChanged) {
      await p.setString(_confessionNotesKey, jsonEncode(noteList));
    }

    // 3) Update cached messages across all conversations on this device
    for (final key in p.getKeys()) {
      if (!key.startsWith(_prefix)) continue;
      final raw = p.getString(key);
      if (raw == null || raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! List) continue;
        var convChanged = false;
        for (var i = 0; i < decoded.length; i++) {
          final itemRaw = decoded[i];
          if (itemRaw is! Map) continue;
          final item = Map<String, dynamic>.from(itemRaw);
          var msgChanged = false;

          Map<String, dynamic>? updateCtx(dynamic rawCtx) {
            if (rawCtx is! Map) return null;
            final ctx = Map<String, dynamic>.from(rawCtx);
            if (!matchesContextMap(ctx)) return null;
            if (ctx['is_deleted'] == true &&
                (ctx['confession_text']?.toString().isEmpty ?? true)) {
              return null;
            }
            ctx['is_deleted'] = true;
            ctx['confession_text'] = '';
            return ctx;
          }

          final updatedTop = updateCtx(item['confession_reply']);
          if (updatedTop != null) {
            item['confession_reply'] = updatedTop;
            msgChanged = true;
          }
          if (item['content'] is Map) {
            final content = Map<String, dynamic>.from(item['content'] as Map);
            final updatedNested = updateCtx(content['confession_reply']);
            if (updatedNested != null) {
              content['confession_reply'] = updatedNested;
              item['content'] = content;
              msgChanged = true;
            }
          }
          if (msgChanged) {
            decoded[i] = item;
            convChanged = true;
          }
        }
        if (convChanged) {
          await p.setString(key, jsonEncode(decoded));
        }
      } catch (_) {}
    }
  }

  Future<bool> isVanishModeOn() async {
    final p = await _prefs;
    return p.getBool(_vanishKey) ?? vanishModeDefault;
  }

  Future<void> setVanishMode(bool on) async {
    final p = await _prefs;
    await p.setBool(_vanishKey, on);
  }

  /// Instant local load. The cache does not apply a time-based expiry.
  Future<List<ChatMessage>> load(String conversationId, {String? myId}) async {
    final p = await _prefs;
    final raw = p.getString(_key(conversationId));
    if (raw == null || raw.isEmpty) return [];

    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      final out = <ChatMessage>[];
      for (final item in list) {
        if (item is! Map) continue;
        final m = ChatMessage.fromJson(
          Map<String, dynamic>.from(item),
          myId: myId,
        );
        out.add(m);
      }
      final preAttach = dedupeChatMessages(out);
      final deduped = await attachConfessionContexts(
        conversationId,
        preAttach,
        myId: myId,
      );
      deduped.sort((a, b) {
        final aT = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bT = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return aT.compareTo(bT);
      });
      final confessionChanged =
          deduped.length == preAttach.length &&
          List.generate(
            deduped.length,
            (i) =>
                deduped[i].confessionReply?.isDeleted !=
                preAttach[i].confessionReply?.isDeleted,
          ).any((changed) => changed);
      // If we dropped any expired/duplicate entries or collapsed a deleted confession, rewrite clean cache
      if (deduped.length != list.length || confessionChanged) {
        await save(conversationId, deduped);
      }
      return deduped;
    } catch (_) {
      return [];
    }
  }

  /// Replace full conversation cache (deduplicated by message identity).
  Future<void> save(String conversationId, List<ChatMessage> messages) async {
    final encoded = jsonEncode(dedupeChatMessages(messages).map(_toMap).toList());
    final p = await _prefs;
    await p.setString(_key(conversationId), encoded);
  }

  /// Merge server list with local.
  /// Keeps optimistic local sends and preserves opened one-time media messages
  /// ("Photo opened" / "Video opened") even after the backend soft-deletes and
  /// stops returning them from `GET /messages/`.
  Future<List<ChatMessage>> mergeAndSave({
    required String conversationId,
    required List<ChatMessage> local,
    required List<ChatMessage> remote,
    String? myId,
  }) async {
    final localConfessionById = <String, ConfessionReplyContext>{};
    final localMediaById = <String, ChatMessage>{};
    final localCallLogs = <ChatMessage>[];
    final byId = <String, ChatMessage>{};
    // Optimistic / failed sends that never hit the server yet
    for (final m in local) {
      if (m.confessionReply != null && m.id.isNotEmpty) {
        localConfessionById[m.id] = m.confessionReply!;
      }
      if (m.isCallLog) {
        localCallLogs.add(m);
        continue;
      }
      final id = m.id;
      if (id.startsWith('local-') || id.startsWith('temp')) {
        byId[id] = m;
      } else if (m.isMedia && id.isNotEmpty) {
        localMediaById[id] = m;
      }
    }
    final remoteIds = <String>{};
    final remoteCallIds = <String>{};
    final remoteCallLogs = <ChatMessage>[];
    for (final m in remote) {
      if (m.id.isNotEmpty) remoteIds.add(m.id);
      if (m.isCallLog) {
        remoteCallLogs.add(m);
        final cid = m.callLog?.callId ?? '';
        if (cid.isNotEmpty) remoteCallIds.add(cid);
      }
      final localReply = localConfessionById[m.id];
      final localMedia = localMediaById[m.id];
      var mergedMsg = m;
      if (localMedia != null && localMedia.isDeleted && !mergedMsg.isDeleted) {
        mergedMsg = mergedMsg.copyWith(
          isDeleted: true,
          isSeen: true,
          clearMediaUrl: true,
        );
      }
      if (localReply != null) {
        if (mergedMsg.confessionReply == null) {
          mergedMsg = mergedMsg.copyWith(confessionReply: localReply);
        } else if (localReply.isDeleted && !mergedMsg.confessionReply!.isDeleted) {
          mergedMsg = mergedMsg.copyWith(
            confessionReply: mergedMsg.confessionReply!.markDeleted(),
          );
        }
      }
      byId[m.id] = mergedMsg;
      // Drop matching optimistic row if server returned real id via client_message_id
      if (m.clientMessageId != null && m.clientMessageId!.isNotEmpty) {
        byId.remove(m.clientMessageId);
      }
    }
    // Preserve call history logs permanently — even after the backend drops
    // older messages past the 48h vanish window — while avoiding duplicates
    // when the server already returned the same call.
    for (final lc in localCallLogs) {
      if (lc.id.isNotEmpty && remoteIds.contains(lc.id)) continue;
      final cid = lc.callLog?.callId ?? '';
      if (cid.isNotEmpty && remoteCallIds.contains(cid)) continue;
      final matchedRemoteFallback = remoteCallLogs.any((rm) {
        if (rm.text != lc.text) return false;
        if (rm.createdAt == null || lc.createdAt == null) return false;
        return rm.createdAt!.difference(lc.createdAt!).inSeconds.abs() <= 60;
      });
      if (matchedRemoteFallback) continue;
      if (lc.id.isNotEmpty) {
        byId[lc.id] = lc;
      }
    }
    // Preserve one-time media that was already opened (or dropped server-side
    // after viewing) so "Photo opened" / "Video opened" stays visible in chat.
    for (final entry in localMediaById.entries) {
      if (remoteIds.contains(entry.key)) continue;
      final m = entry.value;
      byId[entry.key] = m.copyWith(
        isDeleted: true,
        isSeen: true,
        clearMediaUrl: true,
        localStatus: ChatSendStatus.sent,
      );
    }
    final merged = await attachConfessionContexts(
      conversationId,
      byId.values.toList(),
      myId: myId,
    )
      ..sort((a, b) {
        final aT = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bT = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return aT.compareTo(bT);
      });
    await save(conversationId, merged);
    return load(conversationId, myId: myId);
  }

  /// Returns true for the legacy backend system placeholder inserted when a
  /// confession chat request is accepted.
  static bool isConfessionAcceptedPlaceholder(String? text) {
    if (text == null) return false;
    final lower = text.trim().toLowerCase();
    return lower.startsWith('your confession chat request was accepted');
  }

  /// Remember which confession a note replied to so the Instagram-style banner
  /// appears in chat immediately even if the server message payload omits it.
  Future<void> saveConfessionNoteContext({
    String? conversationId,
    required String noteText,
    required ConfessionReplyContext context,
    bool? fromMe,
    String? ownerId,
  }) async {
    final normalized = noteText.trim();
    if (normalized.isEmpty) return;
    final p = await _prefs;
    final deletedIds = await getDeletedConfessionIds();
    final effectiveContext =
        !context.isDeleted &&
            context.confessionId.isNotEmpty &&
            deletedIds.contains(context.confessionId)
        ? context.markDeleted()
        : context;
    final list = _readNoteContextList(p);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cutoffMs = nowMs - const Duration(days: 7).inMilliseconds;
    final owner = ownerId?.trim() ?? '';
    list.removeWhere((e) {
      final savedAt = (e['saved_at_ms'] as num?)?.toInt() ?? 0;
      if (savedAt < cutoffMs) return true;
      final sameConv =
          (e['conversation_id']?.toString() ?? '') == (conversationId ?? '');
      final sameText = (e['note_text']?.toString() ?? '') == normalized;
      final sameOwner = (e['owner_id']?.toString() ?? '') == owner;
      return sameConv && sameText && sameOwner;
    });
    list.add({
      if (conversationId != null && conversationId.isNotEmpty)
        'conversation_id': conversationId,
      'note_text': normalized,
      if (fromMe != null) 'from_me': fromMe,
      if (owner.isNotEmpty) 'owner_id': owner,
      'saved_at_ms': nowMs,
      'context': effectiveContext.toJson(),
    });
    await p.setString(_confessionNotesKey, jsonEncode(list));
  }

  bool _entryMatchesOwner(Map<String, dynamic> entry, String? myId) {
    final owner = entry['owner_id']?.toString().trim() ?? '';
    if (owner.isEmpty || myId == null || myId.trim().isEmpty) return true;
    return owner == myId.trim();
  }

  /// Returns the remembered note text for [conversationId] if one was saved
  /// locally (used to replace the accepted-request placeholder in Chats list).
  /// When [bindUnbound] is true (caller verified the conversation has the
  /// confession-accepted placeholder), binds the most recent unbound pending
  /// note for [myId] to [conversationId] so first-time sender notes show up
  /// immediately in both the Chats list and thread.
  Future<String?> getNotePreviewForConversation(
    String conversationId, {
    String? myId,
    bool bindUnbound = false,
  }) async {
    final p = await _prefs;
    final list = _readNoteContextList(p);
    for (final entry in list.reversed) {
      if (!_entryMatchesOwner(entry, myId)) continue;
      final conv = entry['conversation_id']?.toString() ?? '';
      final note = entry['note_text']?.toString().trim() ?? '';
      if (conv == conversationId && note.isNotEmpty) return note;
    }
    if (bindUnbound) {
      for (final entry in list.reversed) {
        if (!_entryMatchesOwner(entry, myId)) continue;
        final conv = entry['conversation_id']?.toString() ?? '';
        final note = entry['note_text']?.toString().trim() ?? '';
        if (conv.isEmpty && note.isNotEmpty) {
          entry['conversation_id'] = conversationId;
          await p.setString(_confessionNotesKey, jsonEncode(list));
          return note;
        }
      }
    }
    return null;
  }

  /// Attach any locally remembered [ConfessionReplyContext] onto matching
  /// messages that didn't already carry confession metadata from the server,
  /// replace (or suppress) the legacy "Your confession chat request was
  /// accepted!" placeholder with the actual note + confession banner,
  /// and collapse any reply referencing a locally deleted confession.
  Future<List<ChatMessage>> attachConfessionContexts(
    String conversationId,
    List<ChatMessage> messages, {
    String? myId,
  }) async {
    final p = await _prefs;
    final list = _readNoteContextList(p);
    final deletedIds = await getDeletedConfessionIds();

    final hasRealConfessionMsg = messages.any(
      (m) =>
          !isConfessionAcceptedPlaceholder(m.text) && m.confessionReply != null,
    );

    var changed = false;
    final out = <ChatMessage>[];
    for (final m in messages) {
      if (isConfessionAcceptedPlaceholder(m.text)) {
        // If the real note + confession banner is already present in this
        // thread, simply hide the system placeholder.
        if (hasRealConfessionMsg) continue;

        Map<String, dynamic>? matched;
        for (final entry in list.reversed) {
          if (!_entryMatchesOwner(entry, myId)) continue;
          final conv = entry['conversation_id']?.toString() ?? '';
          if (conv.isNotEmpty && conv == conversationId) {
            matched = entry;
            break;
          }
        }
        if (matched == null) {
          for (final entry in list.reversed) {
            if (!_entryMatchesOwner(entry, myId)) continue;
            final conv = entry['conversation_id']?.toString() ?? '';
            if (conv.isEmpty) {
              matched = entry;
              entry['conversation_id'] = conversationId;
              changed = true;
              break;
            }
          }
        }
        if (matched != null && matched['context'] is Map) {
          final noteText = (matched['note_text']?.toString() ?? '').trim();
          var ctx = ConfessionReplyContext.tryFromJson({
            'confession_reply': matched['context'],
          });
          if (noteText.isNotEmpty && ctx != null) {
            if (!ctx.isDeleted &&
                ctx.confessionId.isNotEmpty &&
                deletedIds.contains(ctx.confessionId)) {
              ctx = ctx.markDeleted();
              matched['context'] = ctx.toJson();
              changed = true;
            }
            final fromMe = matched['from_me'] is bool
                ? matched['from_me'] as bool
                : null;
            // The accepted-request greeting is authored by the receiver, but
            // the confession note itself was authored by the request sender.
            // Do not carry the greeting's sender ID onto the substituted note.
            final resolvedIsMe = fromMe == true;
            final resolvedSenderId = fromMe == true
                ? (myId?.isNotEmpty == true ? myId! : m.senderId)
                : '';
            out.add(
              m.copyWith(
                text: noteText,
                isMe: resolvedIsMe,
                senderId: resolvedSenderId,
                confessionReply: ctx,
              ),
            );
            continue;
          }
        }
        // No note context available — still hide the generic placeholder text.
        continue;
      }

      final existingReply = m.confessionReply;
      if (existingReply != null) {
        Map<String, dynamic>? noteContext;
        for (final entry in list.reversed) {
          if (!_entryMatchesOwner(entry, myId)) continue;
          if ((entry['note_text']?.toString() ?? '').trim() != m.text.trim()) {
            continue;
          }
          if ((entry['conversation_id']?.toString() ?? '') != conversationId) {
            continue;
          }
          final context = ConfessionReplyContext.tryFromJson({
            'confession_reply': entry['context'],
          });
          if (context?.confessionId == existingReply.confessionId) {
            noteContext = entry;
            break;
          }
        }

        final fromMe = noteContext?['from_me'];
        final repairedMessage = fromMe is bool
            ? m.copyWith(
                isMe: fromMe,
                senderId: fromMe
                    ? (myId?.isNotEmpty == true ? myId! : m.senderId)
                    : (m.senderId == myId ? '' : m.senderId),
              )
            : m;
        if (!existingReply.isDeleted &&
            existingReply.confessionId.isNotEmpty &&
            deletedIds.contains(existingReply.confessionId)) {
          out.add(
            repairedMessage.copyWith(
              confessionReply: existingReply.markDeleted(),
            ),
          );
        } else {
          out.add(repairedMessage);
        }
        continue;
      }
      if (list.isEmpty || m.text.trim().isEmpty) {
        out.add(m);
        continue;
      }
      final norm = m.text.trim();
      Map<String, dynamic>? matched;
      for (final entry in list.reversed) {
        if (!_entryMatchesOwner(entry, myId)) continue;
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
        var ctx = ConfessionReplyContext.tryFromJson({
          'confession_reply': matched['context'],
        });
        if (ctx != null) {
          if (!ctx.isDeleted &&
              ctx.confessionId.isNotEmpty &&
              deletedIds.contains(ctx.confessionId)) {
            ctx = ctx.markDeleted();
            matched['context'] = ctx.toJson();
            changed = true;
          }
          out.add(m.copyWith(confessionReply: ctx));
          continue;
        }
      }
      out.add(m);
    }

    // If a note is already bound to this conversation (e.g. first-time note
    // bound via Chats list preview or direct send) and the server didn't return
    // the note or a placeholder message, synthesize it locally so the sender
    // always sees their sent note + confession banner.
    final nowHasConfessionMsg = out.any((m) => m.confessionReply != null);
    if (!nowHasConfessionMsg) {
      for (final entry in list.reversed) {
        if (!_entryMatchesOwner(entry, myId)) continue;
        final conv = entry['conversation_id']?.toString() ?? '';
        if (conv != conversationId) continue;
        final noteText = (entry['note_text']?.toString() ?? '').trim();
        if (noteText.isEmpty || entry['context'] is! Map) continue;
        var ctx = ConfessionReplyContext.tryFromJson({
          'confession_reply': entry['context'],
        });
        if (ctx == null) continue;
        if (!ctx.isDeleted &&
            ctx.confessionId.isNotEmpty &&
            deletedIds.contains(ctx.confessionId)) {
          ctx = ctx.markDeleted();
          entry['context'] = ctx.toJson();
          changed = true;
        }
        final fromMe = entry['from_me'] is bool
            ? entry['from_me'] as bool
            : true;
        final savedAtMs = (entry['saved_at_ms'] as num?)?.toInt();
        final createdAt = savedAtMs != null
            ? DateTime.fromMillisecondsSinceEpoch(savedAtMs)
            : DateTime.now();
        out.insert(
          0,
          ChatMessage(
            id: 'local-confession-note-${ctx.confessionId}',
            conversationId: conversationId,
            senderId: (fromMe && myId != null && myId.isNotEmpty) ? myId : '',
            text: noteText,
            createdAt: createdAt,
            isMe: fromMe,
            confessionReply: ctx,
            localStatus: ChatSendStatus.sent,
          ),
        );
        break;
      }
    } else {
      // Remove any synthetic local note if a real server message with a
      // confession reply is already present.
      final hasServerConfession = out.any(
        (m) =>
            m.confessionReply != null &&
            !m.id.startsWith('local-confession-note-'),
      );
      if (hasServerConfession) {
        out.removeWhere((m) => m.id.startsWith('local-confession-note-'));
      }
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

  /// Record the timestamp when the user last viewed [conversationId] so the
  /// chat list can accurately compute unread counts even if the backend omits
  /// `unread_count` on `GET /conversations/`.
  Future<void> markConversationOpened(
    String conversationId, {
    DateTime? at,
  }) async {
    if (conversationId.isEmpty) return;
    try {
      final p = await _prefs;
      final map = await getLastOpenedMap();
      map[conversationId] = (at ?? DateTime.now()).toUtc();
      final encoded = map.map((k, v) => MapEntry(k, v.toIso8601String()));
      await p.setString(_lastOpenedKey, jsonEncode(encoded));
    } catch (_) {}
  }

  Future<Map<String, DateTime>> getLastOpenedMap() async {
    try {
      final p = await _prefs;
      final raw = p.getString(_lastOpenedKey);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, DateTime>{};
      decoded.forEach((k, v) {
        final dt = DateTime.tryParse(v.toString());
        if (dt != null) out[k.toString()] = dt.toUtc();
      });
      return out;
    } catch (_) {
      return {};
    }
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
          if (m.callLog != null) 'call_log': m.callLog!.toJson(),
        },
        'message_type': m.messageType,
        if (m.mediaUrl != null) 'media_url': m.mediaUrl,
        if (m.replyTo != null) 'reply_to': m.replyTo!.toJson(),
        if (m.confessionReply != null)
          'confession_reply': m.confessionReply!.toJson(),
        if (m.callLog != null) 'call_log': m.callLog!.toJson(),
        if (m.createdAt != null) 'created_at': m.createdAt!.toIso8601String(),
        'is_me': m.isMe,
        if (m.clientMessageId != null) 'client_message_id': m.clientMessageId,
        'is_seen': m.isSeen,
        if (m.deliveredAt != null)
          'delivered_at': m.deliveredAt!.toIso8601String(),
        'is_deleted': m.isDeleted,
        'local_status': m.localStatus.name,
      };
}
