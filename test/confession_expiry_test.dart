import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:spyce/core/storage/chat_local_store.dart';
import 'package:spyce/core/utils/chat_message_merge.dart';
import 'package:spyce/data/models/user_models.dart';

void main() {
  group('ConfessionPost 24h expiry', () {
    test('expires after 24 hours based on created_at UTC', () {
      final post = ConfessionPost.fromJson({
        'id': 'c-1',
        'text': 'hello',
        'created_at': '2026-12-04T09:48:00Z',
      });

      expect(post.isExpiredAt(DateTime.utc(2026, 12, 5, 9, 47, 59)), isFalse);
      expect(post.isExpiredAt(DateTime.utc(2026, 12, 5, 9, 48, 0)), isTrue);
      expect(post.isExpiredAt(DateTime.utc(2026, 12, 5, 12, 0, 0)), isTrue);
    });

    test('honors explicit expires_at from backend when provided', () {
      final post = ConfessionPost.fromJson({
        'id': 'c-2',
        'text': 'hello',
        'created_at': '2026-12-04T12:00:00Z',
        'expires_at': '2026-12-05T12:00:00Z',
      });

      expect(post.isExpiredAt(DateTime.utc(2026, 12, 5, 11, 59, 59)), isFalse);
      expect(post.isExpiredAt(DateTime.utc(2026, 12, 5, 12, 0, 0)), isTrue);
    });

    test('expires repost when its original confession is older than 24h', () {
      final repost = ConfessionPost.fromJson({
        'id': 'c-repost',
        'text': 'orig text',
        'is_repost': true,
        'parent_id': 'c-orig',
        'created_at': '2026-12-05T08:00:00Z',
        'original': {
          'id': 'c-orig',
          'text': 'orig text',
          'created_at': '2026-12-04T07:00:00Z',
        },
      });

      expect(repost.isExpiredAt(DateTime.utc(2026, 12, 5, 6, 59, 0)), isFalse);
      expect(repost.isExpiredAt(DateTime.utc(2026, 12, 5, 7, 0, 0)), isTrue);
    });

    test('treats hidden_for_you, globally_hidden, under_review, and removed confessions as hidden', () {
      final active = ConfessionPost.fromJson({
        'id': 'c-active',
        'text': 'normal post',
        'status': 'active',
        'hidden_for_you': false,
        'globally_hidden': false,
      });
      final hiddenForYou = ConfessionPost.fromJson({
        'id': 'c-hidden-me',
        'text': 'reported by me',
        'status': 'active',
        'hidden_for_you': true,
      });
      final underReview = ConfessionPost.fromJson({
        'id': 'c-review',
        'text': 'under review',
        'confession_status': 'under_review',
      });
      final removed = ConfessionPost.fromJson({
        'id': 'c-removed',
        'text': 'removed post',
        'status': 'removed',
      });

      expect(active.isDeleted, isFalse);
      expect(hiddenForYou.isDeleted, isTrue);
      expect(underReview.isDeleted, isTrue);
      expect(removed.isDeleted, isTrue);
    });
  });

  group('ConfessionReplyContext in chat messages', () {
    test('parses confession_reply from content and expires after 24h', () {
      final m = ChatMessage.fromJson({
        'id': 'm-1',
        'conversation': 'conv-1',
        'sender_id': 'peer',
        'message_type': 'text',
        'content': {
          'text': 'hii jddjdjsj',
          'confession_reply': {
            'confession_id': 'conf-1',
            'confession_text': 'For testing purpose... it\'s eshita',
            'confession_created_at': '2026-12-04T12:00:00Z',
            'bg_theme': 'OBSIDIAN',
          },
        },
      }, myId: 'me');

      expect(m.confessionReply, isNotNull);
      expect(m.confessionReply!.confessionId, 'conf-1');
      expect(
        m.confessionReply!.confessionText,
        'For testing purpose... it\'s eshita',
      );
      expect(
        m.confessionReply!.isExpiredAt(DateTime.utc(2026, 12, 5, 11, 59, 0)),
        isFalse,
      );
      expect(
        m.confessionReply!.isExpiredAt(DateTime.utc(2026, 12, 5, 12, 0, 0)),
        isTrue,
      );
    });

    test('deleted confession marks ConfessionReplyContext as expired', () {
      final m = ChatMessage.fromJson({
        'id': 'm-2',
        'conversation': 'conv-1',
        'sender_id': 'peer',
        'message_type': 'confession_note',
        'content': {
          'text': 'hii',
          'confession_id': 'conf-2',
          'confession_deleted': true,
        },
      }, myId: 'me');

      expect(m.confessionReply, isNotNull);
      expect(m.confessionReply!.isExpired, isTrue);
    });

    test('falls back to messageCreatedAt when confession timestamps are missing', () {
      const ctx = ConfessionReplyContext(
        confessionId: 'conf-missing-ts',
        confessionText: '1. Confessions section\n2. chat section',
      );
      final sentAt = DateTime.utc(2026, 12, 5, 11, 22);
      expect(
        ctx.isExpiredAt(
          DateTime.utc(2026, 12, 6, 11, 21),
          messageCreatedAt: sentAt,
        ),
        isFalse,
      );
      expect(
        ctx.isExpiredAt(
          DateTime.utc(2026, 12, 6, 11, 22),
          messageCreatedAt: sentAt,
        ),
        isTrue,
      );
    });

    test('markDeleted clears text and mergeChatMessage never un-deletes it', () {
      const active = ConfessionReplyContext(
        confessionId: 'conf-3',
        confessionText: "It's Eshita",
      );
      final deleted = active.markDeleted();
      expect(deleted.isDeleted, isTrue);
      expect(deleted.isExpired, isTrue);
      expect(deleted.confessionText, isEmpty);

      final existingMsg = ChatMessage(
        id: 'm-3',
        conversationId: 'conv-1',
        senderId: 'peer',
        text: 'hi again',
        confessionReply: deleted,
      );
      final staleIncoming = ChatMessage(
        id: 'm-3',
        conversationId: 'conv-1',
        senderId: 'peer',
        text: 'hi again',
        confessionReply: active,
      );

      final merged = mergeChatMessage(existingMsg, staleIncoming);
      expect(merged.confessionReply, isNotNull);
      expect(merged.confessionReply!.isDeleted, isTrue);
      expect(merged.confessionReply!.confessionText, isEmpty);
    });

    test('ChatLocalStore.markConfessionDeleted collapses cached chat messages and note contexts', () async {
      SharedPreferences.setMockInitialValues({});
      final store = ChatLocalStore.instance;
      const convId = 'conv-eshita-arshad';

      await store.saveConfessionNoteContext(
        conversationId: convId,
        noteText: 'hi again I am arshad',
        context: ConfessionReplyContext(
          confessionId: 'conf-99',
          confessionText: "It's Eshita.....",
          confessionCreatedAt: DateTime.now(),
        ),
      );
      await store.mergeAndSave(
        conversationId: convId,
        local: const [],
        remote: [
          ChatMessage(
            id: 'msg-1',
            conversationId: convId,
            senderId: 'arshad',
            text: 'hi again I am arshad',
            createdAt: DateTime.now(),
          ),
        ],
        myId: 'eshita',
      );

      var loaded = await store.load(convId, myId: 'eshita');
      expect(loaded.single.confessionReply, isNotNull);
      expect(loaded.single.confessionReply!.isDeleted, isFalse);
      expect(loaded.single.confessionReply!.confessionText, "It's Eshita.....");

      await store.markConfessionDeleted(
        confessionIds: const ['conf-99'],
        confessionText: "It's Eshita.....",
      );

      loaded = await store.load(convId, myId: 'eshita');
      expect(loaded.single.confessionReply, isNotNull);
      expect(loaded.single.confessionReply!.isDeleted, isTrue);
      expect(loaded.single.confessionReply!.isExpired, isTrue);
      expect(loaded.single.confessionReply!.confessionText, isEmpty);

      // Re-merging remote message without confession_reply keeps deleted state
      final reMerged = await store.mergeAndSave(
        conversationId: convId,
        local: loaded,
        remote: [
          ChatMessage(
            id: 'msg-1',
            conversationId: convId,
            senderId: 'arshad',
            text: 'hi again I am arshad',
            createdAt: DateTime.now(),
          ),
        ],
        myId: 'eshita',
      );
      expect(reMerged.single.confessionReply, isNotNull);
      expect(reMerged.single.confessionReply!.isDeleted, isTrue);
      expect(reMerged.single.confessionReply!.confessionText, isEmpty);
    });

    test('ChatLocalStore collapses already-deleted confession IDs on load', () async {
      SharedPreferences.setMockInitialValues({
        'deleted_confession_ids_v1': ['conf-old-del'],
      });
      final store = ChatLocalStore.instance;
      const convId = 'conv-old';

      await store.save(convId, [
        ChatMessage(
          id: 'msg-old',
          conversationId: convId,
          senderId: 'peer',
          text: 'hello',
          createdAt: DateTime.now(),
          confessionReply: ConfessionReplyContext(
            confessionId: 'conf-old-del',
            confessionText: 'Should be hidden',
            confessionCreatedAt: DateTime.now(),
          ),
        ),
      ]);

      final loaded = await store.load(convId, myId: 'me');
      expect(loaded.single.confessionReply, isNotNull);
      expect(loaded.single.confessionReply!.isDeleted, isTrue);
      expect(loaded.single.confessionReply!.confessionText, isEmpty);
    });

    test('ChatLocalStore.markConfessionDeleted falls back to confessionText when ID is empty', () async {
      SharedPreferences.setMockInitialValues({});
      final store = ChatLocalStore.instance;
      const convId = 'conv-no-id';

      await store.save(convId, [
        ChatMessage(
          id: 'msg-no-id',
          conversationId: convId,
          senderId: 'peer',
          text: 'hey there',
          createdAt: DateTime.now(),
          confessionReply: ConfessionReplyContext(
            confessionId: '',
            confessionText: 'Secret text',
            confessionCreatedAt: DateTime.now(),
          ),
        ),
      ]);

      await store.markConfessionDeleted(
        confessionIds: const ['some-server-id'],
        confessionText: 'Secret text',
      );

      final loaded = await store.load(convId, myId: 'me');
      expect(loaded.single.confessionReply, isNotNull);
      expect(loaded.single.confessionReply!.isDeleted, isTrue);
      expect(loaded.single.confessionReply!.confessionText, isEmpty);
    });
  });
}
