/// Parsed FCM / CallKit extra map used for deep links.
class PushPayload {
  const PushPayload({
    required this.type,
    this.route,
    this.conversationId,
    this.callId,
    this.callerId,
    this.callerName,
    this.callType,
    this.peerUserId,
    this.peerName,
    this.peerImage,
    this.raw = const {},
  });

  final String type;
  final String? route;
  final String? conversationId;
  final String? callId;
  final String? callerId;
  final String? callerName;
  final String? callType;
  final String? peerUserId;
  final String? peerName;
  final String? peerImage;
  final Map<String, String> raw;

  bool get isCallEnded =>
      type == 'CALL_ENDED' ||
      type == 'CALL.ENDED' ||
      type == 'CALL_CANCELLED' ||
      type == 'CALL_CANCELED' ||
      type == 'MISSED_CALL' ||
      type == 'CALL_REJECTED';

  bool get isIncomingCall {
    if (isCallEnded) return false;
    if (type == 'INCOMING_CALL' ||
        type == 'CALL_INCOMING' ||
        type == 'CALL.INCOMING' ||
        type == 'INCOMING_VOICE_CALL' ||
        type == 'INCOMING_VIDEO_CALL' ||
        type == 'VOICE_CALL' ||
        type == 'VIDEO_CALL' ||
        type == 'CALL_INVITE') {
      return true;
    }
    return (callId != null && callId!.isNotEmpty) &&
        ((callType != null && callType!.isNotEmpty) ||
            (callerId != null && callerId!.isNotEmpty));
  }

  bool get isDirectMessage {
    if (isIncomingCall || isCallEnded || isConfessionNote) return false;
    if (type == 'NEW_MESSAGE' ||
        type == 'MESSAGE' ||
        type == 'DM' ||
        type == 'DIRECT_MESSAGE' ||
        type == 'CHAT_MESSAGE' ||
        type == 'CHAT.MESSAGE' ||
        type == 'MESSAGE_NEW' ||
        type == 'INCOMING_MESSAGE') {
      return true;
    }
    return type != 'NEW_MATCH' &&
        type != 'NEW_LIKE' &&
        type != 'LIKE' &&
        type != 'INCOMING_LIKE' &&
        conversationId != null &&
        conversationId!.isNotEmpty;
  }

  bool get isConfessionNote =>
      (raw['source'] ?? raw['message_source'] ?? '').toLowerCase() ==
          'confession_note' ||
      type == 'CONFESSION_NOTE' ||
      type == 'CONFESSION_REQUEST' ||
      type == 'CONFESSION_CHAT_REQUEST' ||
      type == 'CONFESSION_NOTE_REQUEST' ||
      type == 'NEW_CONFESSION_NOTE' ||
      type == 'NOTE_REQUEST' ||
      type == 'CHAT_REQUEST';

  bool get isVideo => (callType ?? '').toUpperCase().contains('VIDEO');

  String get title {
    final v = (raw['title'] ?? '').trim();
    if (v.isNotEmpty) return v;
    if (isConfessionNote) return 'New Confession Note';
    return switch (type) {
      'NEW_MATCH' => 'New Match!',
      'NEW_LIKE' || 'LIKE' || 'INCOMING_LIKE' => 'New Like!',
      'NEW_MESSAGE' => peerName ?? 'New message',
      'INCOMING_CALL' => 'Incoming call',
      'PROFILE_VERIFIED' => 'Profile verified',
      _ => 'SPYCE',
    };
  }

  String get body {
    final v =
        (raw['body'] ??
                raw['message_preview'] ??
                raw['message'] ??
                raw['text'] ??
                '')
            .trim();
    if (v.isNotEmpty) return v;
    if (isConfessionNote) return 'Someone sent a note on your confession';
    return switch (type) {
      'NEW_MATCH' => peerName == null
          ? 'You have a new match'
          : 'You matched with $peerName',
      'NEW_LIKE' || 'LIKE' || 'INCOMING_LIKE' => peerName == null
          ? 'Someone liked your profile'
          : '$peerName liked your profile',
      'NEW_MESSAGE' => 'Sent you a new message',
      'INCOMING_CALL' => '${callerName ?? 'Someone'} is calling you',
      'PROFILE_VERIFIED' => 'Your face verification is complete',
      _ => 'Open SPYCE',
    };
  }

  factory PushPayload.fromMap(Map<dynamic, dynamic>? data) {
    final map = <String, String>{};
    (data ?? {}).forEach((key, value) {
      if (key == null || value == null) return;
      map[key.toString()] = value.toString();
    });
    final type = (map['type'] ?? map['event_type'] ?? map['event'] ?? '')
        .trim()
        .toUpperCase();
    final callId = map['call_id'] ?? map['call_session_id'] ?? map['session_id'];
    final callerId = map['caller_id'] ?? map['from_user_id'] ?? map['sender_id'];
    final callerName =
        map['caller_name'] ??
        map['caller_username'] ??
        map['sender_name'] ??
        map['name'] ??
        map['peer_name'] ??
        map['username'];
    return PushPayload(
      type: type,
      route: map['route'],
      conversationId: map['conversation_id'] ?? map['conversation'],
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      callType: map['call_type'] ?? map['kind'],
      peerUserId: map['peer_user_id'] ?? map['sender_id'] ?? callerId,
      peerName: map['peer_name'] ?? map['name'] ?? callerName,
      peerImage:
          map['sender_image'] ??
          map['peer_image'] ??
          map['avatar'] ??
          map['image_url'] ??
          map['photo_url'],
      raw: map,
    );
  }

  String get navigationPath {
    if (route != null && route!.startsWith('/')) return route!;
    if (conversationId != null && conversationId!.isNotEmpty) {
      return '/app/chat/$conversationId';
    }
    if (isConfessionNote) {
      return '/app/confessions/notes';
    }
    if (type == 'NEW_MATCH' ||
        type == 'NEW_MESSAGE' ||
        type == 'NEW_LIKE' ||
        type == 'LIKE' ||
        type == 'INCOMING_LIKE') {
      return '/app/chat';
    }
    if (type == 'PROFILE_VERIFIED') return '/app/settings/verification';
    return '/app/discover';
  }
}

/// Holds a tap/CallKit intent until splash + auth finish.
class PendingPush {
  PendingPush._();
  static PushPayload? _payload;

  static PushPayload? get payload => _payload;
  static set payload(PushPayload? value) {
    _payload = value;
    acceptCall = false;
  }

  /// The call was already accepted on the lock screen.
  static bool acceptCall = false;
}
