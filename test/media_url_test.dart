import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/core/utils/media_url.dart';
import 'package:spyce/data/models/user_models.dart';

void main() {
  group('isUnreachablePrivateMediaUrl', () {
    test('flags internal container and RFC1918 private IPs', () {
      expect(
        isUnreachablePrivateMediaUrl(
          'http://10.88.0.2:9000/dating-app-bucket/chat/abc/vid.mp4?AWSAccessKeyId=minioadmin',
        ),
        isTrue,
      );
      expect(isUnreachablePrivateMediaUrl('http://127.0.0.1:9000/a.jpg'), isTrue);
      expect(isUnreachablePrivateMediaUrl('http://localhost:9000/a.jpg'), isTrue);
      expect(isUnreachablePrivateMediaUrl('http://minio:9000/a.jpg'), isTrue);
      expect(isUnreachablePrivateMediaUrl('http://192.168.1.5:9000/a.jpg'), isTrue);
      expect(isUnreachablePrivateMediaUrl('http://172.17.0.2:9000/a.jpg'), isTrue);
      expect(isUnreachablePrivateMediaUrl('http://169.254.169.254/a.jpg'), isTrue);
    });

    test('allows public HTTPS URLs and local file paths', () {
      expect(
        isUnreachablePrivateMediaUrl('https://api01.spycenow.com/media/chat/a.jpg'),
        isFalse,
      );
      expect(
        isUnreachablePrivateMediaUrl('https://cdn.spycenow.com/chat/a.mp4'),
        isFalse,
      );
      expect(
        isUnreachablePrivateMediaUrl('http://172.32.0.1/public.jpg'),
        isFalse,
      );
      expect(
        isUnreachablePrivateMediaUrl('/data/user/0/com.spyce/cache/photo.jpg'),
        isFalse,
      );
      expect(isUnreachablePrivateMediaUrl(null), isFalse);
    });
  });

  group('resolveChatMediaUrl', () {
    test('upgrades cleartext HTTP on spycenow.com to HTTPS', () {
      expect(
        resolveChatMediaUrl('http://api01.spycenow.com/media/chat/p.jpg'),
        'https://api01.spycenow.com/media/chat/p.jpg',
      );
    });

    test('resolves server-relative /media paths and preserves local device paths', () {
      expect(
        resolveChatMediaUrl('/media/chat/p.jpg'),
        'https://api01.spycenow.com/media/chat/p.jpg',
      );
      expect(
        resolveChatMediaUrl('/data/user/0/com.spyce/cache/photo.jpg'),
        '/data/user/0/com.spyce/cache/photo.jpg',
      );
    });
  });
}
