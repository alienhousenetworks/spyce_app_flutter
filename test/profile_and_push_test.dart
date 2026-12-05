import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/core/notifications/push_payload.dart';
import 'package:spyce/data/models/user_models.dart';

void main() {
  group('FeedProfile displayName username priority', () {
    test('always prefers username even when firstName is set', () {
      final p = FeedProfile.fromJson({
        'id': 'u-1',
        'username': 'eshita_dev',
        'first_name': 'Eshita',
        'age': 24,
      });
      expect(p.displayName, 'eshita_dev');
      expect(p.shortName, 'eshita_dev');
    });

    test('reads username from feed envelope in mapFeedItem', () {
      final p = FeedProfile.mapFeedItem({
        'id': 'u-2',
        'username': 'kiyoko7',
        'profile_card': {'first_name': 'Kiyoko', 'age': 22},
      });
      expect(p.displayName, 'kiyoko7');
    });

    test('falls back to firstName only when username is missing', () {
      final p = FeedProfile.fromJson({
        'id': 'u-3',
        'first_name': 'Eshita',
      });
      expect(p.displayName, 'Eshita');
    });
  });

  group('PushPayload confession note notifications', () {
    test('recognizes confession note types and routes to notes inbox', () {
      for (final type in [
        'CONFESSION_NOTE',
        'CONFESSION_REQUEST',
        'CONFESSION_CHAT_REQUEST',
        'CHAT_REQUEST',
      ]) {
        final payload = PushPayload.fromMap({'type': type});
        expect(payload.isConfessionNote, isTrue);
        expect(payload.title, 'New Confession Note');
        expect(payload.body, 'Someone sent a note on your confession');
        expect(payload.navigationPath, '/app/confessions/notes');
      }
    });
  });
}
