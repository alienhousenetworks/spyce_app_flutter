import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:spyce/core/storage/chat_local_store.dart';
import 'package:spyce/core/utils/chat_message_merge.dart';
import 'package:spyce/data/models/user_models.dart';

void main() {
  group('chat_message_merge', () {
    ChatMessage msg({
      required String id,
      String text = 'hyy',
      bool isMe = true,
      bool isSeen = false,
      DateTime? deliveredAt,
      DateTime? createdAt,
      ChatSendStatus localStatus = ChatSendStatus.sent,
      String messageType = 'text',
      String? mediaUrl,
      String? clientMessageId,
    }) {
      return ChatMessage(
        id: id,
        conversationId: 'conv-1',
        senderId: isMe ? 'me' : 'peer',
        text: text,
        messageType: messageType,
        mediaUrl: mediaUrl,
        createdAt: createdAt ?? DateTime(2026, 12, 4, 10, 32),
        isMe: isMe,
        clientMessageId: clientMessageId,
        isSeen: isSeen,
        deliveredAt: deliveredAt,
        localStatus: localStatus,
      );
    }

    test('WS echo before HTTP response does not duplicate message', () {
      final optimistic = msg(
        id: 'local-1000',
        text: 'hyy',
        localStatus: ChatSendStatus.sending,
      );
      var list = [optimistic];

      // 1. WebSocket delivers server message first.
      final wsEcho = msg(
        id: 'srv-1',
        clientMessageId: 'local-1000',
        text: 'hyy',
        deliveredAt: DateTime(2026, 12, 4, 10, 32, 1),
      );
      list = upsertIncomingWsMessage(list, wsEcho);
      expect(list.length, 1);
      expect(list.single.id, 'srv-1');

      // 2. HTTP POST /messages/ resolves slightly later with the same ID.
      final httpConfirmed = msg(
        id: 'srv-1',
        text: 'hyy',
        deliveredAt: DateTime(2026, 12, 4, 10, 32, 2),
      );
      list = reconcileSentMessage(
        list,
        optimisticId: optimistic.id,
        confirmed: httpConfirmed,
      );

      expect(list.length, 1);
      expect(list.single.id, 'srv-1');
      expect(list.single.deliveryStatus, ChatDeliveryStatus.delivered);
    });

    test('HTTP response before WS echo does not duplicate message', () {
      final optimistic = msg(
        id: 'local-1000',
        text: 'hyy',
        localStatus: ChatSendStatus.sending,
      );
      var list = [optimistic];

      // 1. HTTP resolves first.
      final httpConfirmed = msg(
        id: 'srv-1',
        text: 'hyy',
        deliveredAt: DateTime(2026, 12, 4, 10, 32, 1),
      );
      list = reconcileSentMessage(
        list,
        optimisticId: optimistic.id,
        confirmed: httpConfirmed,
      );
      expect(list.length, 1);
      expect(list.single.id, 'srv-1');

      // 2. WS echo arrives afterwards with the same ID.
      final wsEcho = msg(id: 'srv-1', text: 'hyy');
      list = upsertIncomingWsMessage(list, wsEcho);

      expect(list.length, 1);
      expect(list.single.id, 'srv-1');
      expect(list.single.deliveryStatus, ChatDeliveryStatus.delivered);
    });

    test('read receipt arriving before HTTP response is not regressed', () {
      final optimistic = msg(
        id: 'local-1000',
        text: 'hyy',
        localStatus: ChatSendStatus.sending,
      );
      var list = [optimistic];

      // 1. WS delivers message.
      list = upsertIncomingWsMessage(
        list,
        msg(id: 'srv-1', text: 'hyy', clientMessageId: 'local-1000'),
      );

      // 2. Peer sees it immediately; WS delivers message_update.
      list = applyMessageSeenUpdate(list, messageId: 'srv-1', isSeen: true);
      expect(list.single.isSeen, isTrue);

      // 3. HTTP response finally arrives with isSeen: false.
      list = reconcileSentMessage(
        list,
        optimisticId: optimistic.id,
        confirmed: msg(
          id: 'srv-1',
          text: 'hyy',
          isSeen: false,
          deliveredAt: DateTime(2026, 12, 4, 10, 32, 1),
        ),
      );

      expect(list.length, 1);
      expect(list.single.isSeen, isTrue);
      expect(list.single.deliveryStatus, ChatDeliveryStatus.read);
    });

    test('two intentionally identical messages keep both distinct server IDs', () {
      final opt1 = msg(
        id: 'local-1',
        text: 'hyy',
        localStatus: ChatSendStatus.sending,
      );
      var list = [opt1];
      list = upsertIncomingWsMessage(list, msg(id: 'srv-1', text: 'hyy'));
      list = reconcileSentMessage(
        list,
        optimisticId: opt1.id,
        confirmed: msg(id: 'srv-1', text: 'hyy'),
      );

      final opt2 = msg(
        id: 'local-2',
        text: 'hyy',
        localStatus: ChatSendStatus.sending,
      );
      list = [...list, opt2];
      list = upsertIncomingWsMessage(list, msg(id: 'srv-2', text: 'hyy'));
      list = reconcileSentMessage(
        list,
        optimisticId: opt2.id,
        confirmed: msg(id: 'srv-2', text: 'hyy'),
      );

      expect(list.length, 2);
      expect(list.map((m) => m.id).toList(), ['srv-1', 'srv-2']);
    });

    test('optimistic media message is replaced by WS media echo', () {
      final optMedia = msg(
        id: 'local-media-1000',
        text: '📷 Sending photo…',
        messageType: 'image',
        mediaUrl: '/local/path.jpg',
        localStatus: ChatSendStatus.sending,
      );
      final wsMedia = msg(
        id: 'srv-media-1',
        text: '📷 Photo',
        messageType: 'image',
        mediaUrl: 'https://cdn.example.com/photo.jpg',
        deliveredAt: DateTime(2026, 12, 4, 10, 32),
      );

      final list = upsertIncomingWsMessage([optMedia], wsMedia);
      expect(list.length, 1);
      expect(list.single.id, 'srv-media-1');
      expect(list.single.mediaUrl, 'https://cdn.example.com/photo.jpg');
    });

    test('dedupeChatMessages collapses cached duplicates and keeps seen flag', () {
      final corrupted = [
        msg(id: 'srv-1', text: 'hyy', isSeen: false),
        msg(
          id: 'srv-1',
          text: 'hyy',
          isSeen: true,
          deliveredAt: DateTime(2026, 12, 4, 10, 32),
        ),
        msg(id: 'srv-2', text: 'yo', isMe: false),
      ];

      final cleaned = dedupeChatMessages(corrupted);
      expect(cleaned.length, 2);
      expect(cleaned.first.id, 'srv-1');
      expect(cleaned.first.isSeen, isTrue);
      expect(cleaned.last.id, 'srv-2');
    });

    test('soft-deleting an opened one-time photo marks it seen (blue ticks)', () {
      final photo = msg(
        id: 'srv-photo-1',
        text: '📷 Photo',
        messageType: 'image',
        mediaUrl: 'https://cdn.spycenow.com/chat/p.jpg',
        deliveredAt: DateTime(2026, 12, 4, 15, 30),
        isSeen: false,
      );

      final updated = applyMessageUpdate(
        [photo],
        messageId: 'srv-photo-1',
        isDeleted: true,
      );

      expect(updated.single.isDeleted, isTrue);
      expect(updated.single.isSeen, isTrue);
      expect(updated.single.deliveryStatus, ChatDeliveryStatus.read);
    });

    test('ChatMessage.fromJson marks opened media or seen_at as read, but not expired media', () {
      final opened = ChatMessage.fromJson({
        'id': 'p-1',
        'conversation': 'conv-1',
        'sender_id': 'me',
        'message_type': 'image',
        'content': {'text': '[Media Deleted]'},
        'is_deleted': true,
        'is_seen': false,
      }, myId: 'me');
      expect(opened.isSeen, isTrue);
      expect(opened.deliveryStatus, ChatDeliveryStatus.read);

      final seenViaTimestamp = ChatMessage.fromJson({
        'id': 'p-2',
        'conversation': 'conv-1',
        'sender_id': 'me',
        'message_type': 'image',
        'content': {'text': '📷 Photo'},
        'seen_at': '2026-12-04T10:00:00Z',
      }, myId: 'me');
      expect(seenViaTimestamp.isSeen, isTrue);
      expect(seenViaTimestamp.deliveryStatus, ChatDeliveryStatus.read);

      final expired = ChatMessage.fromJson({
        'id': 'p-3',
        'conversation': 'conv-1',
        'sender_id': 'me',
        'message_type': 'image',
        'content': {'text': '[Message Expired]'},
        'is_deleted': true,
        'is_seen': false,
      }, myId: 'me');
      expect(expired.isSeen, isFalse);
    });

    test('parses and preserves replyTo metadata across WS/HTTP merge', () {
      final parsed = ChatMessage.fromJson({
        'id': 'srv-reply-1',
        'conversation': 'conv-1',
        'sender_id': 'me',
        'message_type': 'text',
        'content': {
          'text': 'See you at 7!',
          'reply_to': {
            'id': 'srv-orig-1',
            'sender_id': 'peer',
            'sender_name': '@varad_22',
            'text': 'Are we meeting tonight?',
            'message_type': 'text',
          },
        },
      }, myId: 'me');

      expect(parsed.replyTo, isNotNull);
      expect(parsed.replyTo!.messageId, 'srv-orig-1');
      expect(parsed.replyTo!.senderName, '@varad_22');
      expect(parsed.replyTo!.previewText, 'Are we meeting tonight?');

      // WS echo missing reply_to preserves optimistic replyTo when merged
      final optimistic = ChatMessage(
        id: 'local-100',
        conversationId: 'conv-1',
        senderId: 'me',
        text: 'See you at 7!',
        isMe: true,
        localStatus: ChatSendStatus.sending,
        replyTo: parsed.replyTo,
      );
      final wsWithoutReply = msg(
        id: 'srv-reply-1',
        text: 'See you at 7!',
        clientMessageId: 'local-100',
      );
      final merged = upsertIncomingWsMessage([optimistic], wsWithoutReply);
      expect(merged.single.id, 'srv-reply-1');
      expect(merged.single.replyTo?.messageId, 'srv-orig-1');
      expect(merged.single.replyTo?.previewText, 'Are we meeting tonight?');
    });

    test('ChatLocalStore keeps opened photo/video banners permanently across reloads and vanish cutoff', () async {
      SharedPreferences.setMockInitialValues({});
      final store = ChatLocalStore.instance;
      const convId = 'conv-media-opened';

      final oldOpenedPhoto = ChatMessage(
        id: 'srv-photo-99',
        conversationId: convId,
        senderId: 'me',
        text: '📷 Photo',
        messageType: 'image',
        mediaUrl: 'https://cdn.spycenow.com/chat/photo.jpg',
        createdAt: DateTime.now().subtract(const Duration(days: 5)),
        isMe: true,
        isDeleted: true,
        isSeen: true,
      );
      final serverDeletedVideo = ChatMessage(
        id: 'srv-video-100',
        conversationId: convId,
        senderId: 'peer',
        text: '🎥 Video',
        messageType: 'video',
        mediaUrl: 'https://cdn.spycenow.com/chat/vid.mp4',
        createdAt: DateTime.now().subtract(const Duration(hours: 1)),
        isMe: false,
        isSeen: true,
      );

      // Server stops returning both after viewing; local merge must keep both as opened banners
      final merged = await store.mergeAndSave(
        conversationId: convId,
        local: [oldOpenedPhoto, serverDeletedVideo],
        remote: const [],
        myId: 'me',
      );

      expect(merged.length, 2);
      expect(merged.first.id, 'srv-photo-99');
      expect(merged.first.isDeleted, isTrue);
      expect(merged.first.mediaUrl, isNull);
      expect(merged.last.id, 'srv-video-100');
      expect(merged.last.isDeleted, isTrue);
      expect(merged.last.isSeen, isTrue);
      expect(merged.last.mediaUrl, isNull);
    });

    test('ChatLocalStore preserves sending/failed localStatus without faking a single tick', () async {
      SharedPreferences.setMockInitialValues({});
      final store = ChatLocalStore.instance;
      const convId = 'conv-video-sending';

      final sendingVideo = ChatMessage(
        id: 'local-media-123',
        conversationId: convId,
        senderId: 'me',
        text: '🎥 Processing video…',
        messageType: 'video',
        mediaUrl: '/tmp/vid.mp4',
        createdAt: DateTime.now(),
        isMe: true,
        localStatus: ChatSendStatus.sending,
      );

      await store.save(convId, [sendingVideo]);
      final reloaded = await store.load(convId, myId: 'me');
      expect(reloaded.single.localStatus, ChatSendStatus.sending);
      expect(reloaded.single.deliveryStatus, ChatDeliveryStatus.sending);
    });

    test('CallLogData formats duration and parses both JSON and fallback text', () {
      const voice = CallLogData(
        callId: 'call-42',
        kind: 'voice',
        status: 'completed',
        durationSec: 135,
      );
      expect(voice.formattedDuration, '2 min 15 sec');
      expect(voice.summaryText, '📞 Voice call · 2 min 15 sec');

      final fromJson = ChatMessage.fromJson({
        'id': 'srv-call-1',
        'conversation': 'conv-1',
        'sender_id': 'me',
        'message_type': 'text',
        'content': {
          'text': voice.summaryText,
          'call_log': voice.toJson(),
        },
      }, myId: 'me');
      expect(fromJson.isCallLog, isTrue);
      expect(fromJson.callLog?.callId, 'call-42');
      expect(fromJson.callLog?.durationSec, 135);

      // Even if a server strips content.call_log, fallback text still parses.
      final fromFallback = ChatMessage.fromJson({
        'id': 'srv-call-2',
        'conversation': 'conv-1',
        'sender_id': 'peer',
        'message_type': 'text',
        'content': {'text': '📹 Video call · 1h 5m 10s'},
      }, myId: 'me');
      expect(fromFallback.isCallLog, isTrue);
      expect(fromFallback.callLog?.isVideo, isTrue);
      expect(fromFallback.callLog?.durationSec, 3910);
    });

    test('call history logs dedupe by callId and remain in chat forever past 48h vanish cutoff', () async {
      SharedPreferences.setMockInitialValues({});
      final store = ChatLocalStore.instance;
      const convId = 'conv-call-forever';

      const oldCallLog = CallLogData(
        callId: 'call-old-1',
        kind: 'voice',
        status: 'completed',
        durationSec: 84,
      );
      final oldCallMsg = ChatMessage(
        id: 'srv-call-old',
        conversationId: convId,
        senderId: 'me',
        text: oldCallLog.summaryText,
        createdAt: DateTime.now().subtract(const Duration(days: 10)),
        isMe: true,
        isSeen: true,
        callLog: oldCallLog,
      );

      const newCallLog = CallLogData(
        callId: 'call-new-2',
        kind: 'video',
        status: 'completed',
        durationSec: 45,
      );
      final localNewCall = ChatMessage(
        id: 'local-call-call-new-2',
        conversationId: convId,
        senderId: 'me',
        text: newCallLog.summaryText,
        createdAt: DateTime.now(),
        isMe: true,
        isSeen: true,
        callLog: newCallLog,
      );
      final serverNewCall = ChatMessage(
        id: 'srv-call-new-2',
        conversationId: convId,
        senderId: 'me',
        text: newCallLog.summaryText,
        createdAt: DateTime.now(),
        isMe: true,
        isSeen: true,
        callLog: newCallLog,
      );

      // WS echo replaces local placeholder cleanly without duplicating.
      final wsMerged = upsertIncomingWsMessage([localNewCall], serverNewCall);
      expect(wsMerged.length, 1);
      expect(wsMerged.single.id, 'srv-call-new-2');

      // Server drops the 10-day-old call past vanish window; local merge must
      // keep the old call forever while deduping the new one.
      final merged = await store.mergeAndSave(
        conversationId: convId,
        local: [oldCallMsg, localNewCall],
        remote: [serverNewCall],
        myId: 'me',
      );

      expect(merged.length, 2);
      expect(merged.first.id, 'srv-call-old');
      expect(merged.first.callLog?.formattedDuration, '1 min 24 sec');
      expect(merged.last.id, 'srv-call-new-2');
      expect(merged.last.callLog?.isVideo, isTrue);
    });
  });
}
