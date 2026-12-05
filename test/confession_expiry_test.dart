import 'package:flutter_test/flutter_test.dart';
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
  });
}
