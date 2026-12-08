import '../../data/models/user_models.dart';

ConfessionReplyContext? _mergeConfessionReply(
  ConfessionReplyContext? existing,
  ConfessionReplyContext? incoming,
) {
  if (existing == null) return incoming;
  if (incoming == null) return existing;
  if (existing.isDeleted || incoming.isDeleted) {
    final base = incoming.confessionId.isNotEmpty ? incoming : existing;
    return base.markDeleted();
  }
  return incoming.confessionText.trim().isNotEmpty ? incoming : existing;
}

CallLogData? _mergeCallLog(CallLogData? existing, CallLogData? incoming) {
  if (existing == null) return incoming;
  if (incoming == null) return existing;
  final callId = incoming.callId.isNotEmpty ? incoming.callId : existing.callId;
  final durationSec = incoming.durationSec > existing.durationSec
      ? incoming.durationSec
      : existing.durationSec;
  final status = durationSec > 0
      ? 'completed'
      : (incoming.status.isNotEmpty ? incoming.status : existing.status);
  return CallLogData(
    callId: callId,
    kind: incoming.kind.isNotEmpty ? incoming.kind : existing.kind,
    status: status,
    durationSec: durationSec,
    callerId: incoming.callerId ?? existing.callerId,
    endedAt: incoming.endedAt ?? existing.endedAt,
  );
}

/// Merge two copies of the same chat message (e.g. WebSocket echo + HTTP
/// response) without duplicating or regressing delivery/read/deleted state.
ChatMessage mergeChatMessage(ChatMessage existing, ChatMessage incoming) {
  final incomingIsLocal =
      incoming.id.isEmpty || incoming.id.startsWith('local-');
  final existingIsLocal =
      existing.id.isEmpty || existing.id.startsWith('local-');
  final id = !incomingIsLocal
      ? incoming.id
      : (!existingIsLocal
            ? existing.id
            : (incoming.id.isNotEmpty ? incoming.id : existing.id));
  final conversationId = incoming.conversationId.isNotEmpty
      ? incoming.conversationId
      : existing.conversationId;
  final senderId = incoming.senderId.isNotEmpty
      ? incoming.senderId
      : existing.senderId;
  final text = incoming.text.isNotEmpty ? incoming.text : existing.text;
  final messageType =
      incoming.messageType.isNotEmpty && incoming.messageType != 'text'
      ? incoming.messageType
      : (existing.messageType.isNotEmpty
            ? existing.messageType
            : incoming.messageType);
  final localStatus =
      existing.localStatus == ChatSendStatus.sent ||
          incoming.localStatus == ChatSendStatus.sent
      ? ChatSendStatus.sent
      : incoming.localStatus;

  return ChatMessage(
    id: id,
    conversationId: conversationId,
    senderId: senderId,
    text: text,
    messageType: messageType,
    mediaUrl: incoming.mediaUrl ?? existing.mediaUrl,
    createdAt: incoming.createdAt ?? existing.createdAt,
    isMe: !incomingIsLocal ? incoming.isMe : (existing.isMe || incoming.isMe),
    clientMessageId: incoming.clientMessageId ?? existing.clientMessageId,
    isSeen: existing.isSeen || incoming.isSeen,
    deliveredAt: incoming.deliveredAt ?? existing.deliveredAt,
    isDeleted: existing.isDeleted || incoming.isDeleted,
    localStatus: localStatus,
    replyTo: incoming.replyTo ?? existing.replyTo,
    confessionReply: _mergeConfessionReply(
      existing.confessionReply,
      incoming.confessionReply,
    ),
    callLog: _mergeCallLog(existing.callLog, incoming.callLog),
  );
}

/// Collapse duplicate messages sharing the same non-empty server/local ID or
/// call history `callId` while preserving chronological list order.
List<ChatMessage> dedupeChatMessages(List<ChatMessage> list) {
  final out = <ChatMessage>[];
  final indexById = <String, int>{};
  final indexByCallId = <String, int>{};

  for (final m in list) {
    final callId = m.callLog?.callId ?? '';
    int? existingIdx;
    if (m.id.isNotEmpty && indexById.containsKey(m.id)) {
      existingIdx = indexById[m.id];
    } else if (callId.isNotEmpty && indexByCallId.containsKey(callId)) {
      existingIdx = indexByCallId[callId];
    }

    if (existingIdx != null) {
      final merged = mergeChatMessage(out[existingIdx], m);
      out[existingIdx] = merged;
      if (merged.id.isNotEmpty) indexById[merged.id] = existingIdx;
      if (m.id.isNotEmpty) indexById[m.id] = existingIdx;
      final mergedCallId = merged.callLog?.callId ?? '';
      if (mergedCallId.isNotEmpty) indexByCallId[mergedCallId] = existingIdx;
    } else {
      final idx = out.length;
      out.add(m);
      if (m.id.isNotEmpty) indexById[m.id] = idx;
      if (callId.isNotEmpty) indexByCallId[callId] = idx;
    }
  }
  return out;
}

/// Insert or merge an incoming WebSocket `type == 'message'` frame into the
/// active message list.
List<ChatMessage> upsertIncomingWsMessage(
  List<ChatMessage> current,
  ChatMessage incoming,
) {
  if (incoming.id.isEmpty) return current;

  final updated = [...current];
  final existingIdx = updated.indexWhere((m) => m.id == incoming.id);
  if (existingIdx >= 0) {
    updated[existingIdx] = mergeChatMessage(updated[existingIdx], incoming);
    return dedupeChatMessages(updated);
  }

  // Match an existing local call log placeholder by callId (works for both
  // caller and callee when the caller's server call-log message arrives).
  final incomingCallId = incoming.callLog?.callId ?? '';
  if (incomingCallId.isNotEmpty) {
    final callIdx = updated.indexWhere(
      (m) => m.callLog?.callId == incomingCallId,
    );
    if (callIdx >= 0) {
      updated[callIdx] = mergeChatMessage(updated[callIdx], incoming);
      return dedupeChatMessages(updated);
    }
  } else if (incoming.isCallLog) {
    // Fallback if server stripped call_id: match local call log with same text
    // created within 60 seconds.
    final callIdx = updated.indexWhere(
      (m) =>
          m.id.startsWith('local-call-') &&
          m.isCallLog &&
          m.text == incoming.text &&
          (m.createdAt == null ||
              incoming.createdAt == null ||
              m.createdAt!.difference(incoming.createdAt!).inSeconds.abs() <=
                  60),
    );
    if (callIdx >= 0) {
      updated[callIdx] = mergeChatMessage(updated[callIdx], incoming);
      return dedupeChatMessages(updated);
    }
  }

  if (incoming.isMe) {
    int matchIdx = -1;

    // 1. Prefer explicit client_message_id match when available.
    if (incoming.clientMessageId != null &&
        incoming.clientMessageId!.isNotEmpty) {
      matchIdx = updated.indexWhere((m) => m.id == incoming.clientMessageId);
    }

    // 2. Match optimistic text message (prefer in-flight sending rows).
    if (matchIdx < 0 && !incoming.isMedia) {
      matchIdx = updated.indexWhere(
        (m) =>
            m.id.startsWith('local-') &&
            !m.isMedia &&
            m.text == incoming.text &&
            m.localStatus == ChatSendStatus.sending,
      );
      if (matchIdx < 0) {
        matchIdx = updated.indexWhere(
          (m) =>
              m.id.startsWith('local-') && !m.isMedia && m.text == incoming.text,
        );
      }
    }

    // 3. Match optimistic media upload of the same kind (photo/video).
    if (matchIdx < 0 && incoming.isMedia) {
      matchIdx = updated.indexWhere(
        (m) =>
            m.id.startsWith('local-media-') && m.isVideo == incoming.isVideo,
      );
    }

    if (matchIdx >= 0) {
      updated[matchIdx] = incoming.copyWith(
        isMe: true,
        localStatus: ChatSendStatus.sent,
        deliveredAt: incoming.deliveredAt ?? updated[matchIdx].deliveredAt,
        replyTo: incoming.replyTo ?? updated[matchIdx].replyTo,
        confessionReply: _mergeConfessionReply(
          updated[matchIdx].confessionReply,
          incoming.confessionReply,
        ),
      );
      return dedupeChatMessages(updated);
    }
  }

  updated.add(incoming);
  return dedupeChatMessages(updated);
}

/// Reconcile the HTTP response of `POST /messages/` against the active message
/// list, handling the case where the WebSocket echo already replaced the
/// optimistic `local-...` bubble before the HTTP response arrived.
List<ChatMessage> reconcileSentMessage(
  List<ChatMessage> current, {
  required String optimisticId,
  required ChatMessage confirmed,
}) {
  final updated = [...current];
  final serverIdx = confirmed.id.isNotEmpty
      ? updated.indexWhere((m) => m.id == confirmed.id)
      : -1;
  final optimisticIdx = updated.indexWhere((m) => m.id == optimisticId);

  if (serverIdx >= 0) {
    // WebSocket already inserted/replaced this server message; merge in-place
    // so read/delivery flags are preserved and no duplicate is appended.
    updated[serverIdx] = mergeChatMessage(updated[serverIdx], confirmed);
    if (optimisticIdx >= 0 && optimisticIdx != serverIdx) {
      updated.removeAt(optimisticIdx);
    }
  } else if (optimisticIdx >= 0) {
    // HTTP won the race; replace the optimistic bubble in-place.
    updated[optimisticIdx] = confirmed;
  } else {
    updated.add(confirmed);
  }

  return dedupeChatMessages(updated);
}

/// Apply a WebSocket `message_update` / `message_deleted` event cleanly across
/// any matching message ID and ensure no duplicates remain.
///
/// For one-time media soft-deleted after viewing (`isDeleted == true`), also
/// marks `isSeen = true` so the sender gets blue ticks alongside "Photo opened".
List<ChatMessage> applyMessageUpdate(
  List<ChatMessage> current, {
  required String messageId,
  bool? isSeen,
  bool? isDeleted,
}) {
  if (messageId.isEmpty || (isSeen == null && isDeleted == null)) {
    return current;
  }
  var changed = false;
  final updated = current.map((m) {
    if (m.id != messageId) return m;
    final nextDeleted = isDeleted == null ? m.isDeleted : (m.isDeleted || isDeleted);
    final mediaOpened = m.isMedia && isDeleted == true;
    final nextSeen = isSeen != null
        ? (m.isSeen || isSeen)
        : (mediaOpened ? true : m.isSeen);
    if (nextSeen == m.isSeen && nextDeleted == m.isDeleted) return m;
    changed = true;
    return m.copyWith(isSeen: nextSeen, isDeleted: nextDeleted);
  }).toList();
  if (!changed) return current;
  return dedupeChatMessages(updated);
}

/// Apply a WebSocket `message_update` (e.g. `is_seen`) cleanly across any
/// matching message ID and ensure no duplicates remain.
List<ChatMessage> applyMessageSeenUpdate(
  List<ChatMessage> current, {
  required String messageId,
  required bool isSeen,
}) {
  return applyMessageUpdate(current, messageId: messageId, isSeen: isSeen);
}
