import '../config/env.dart';

/// Normalize API media URLs so CachedNetworkImage can load them on device.
///
/// Handles relative proxy paths (`/media/profile/...`), missing hosts,
/// Docker internal hosts (minio:9000), and ensures HTTPS.
String? resolveMediaUrl(String? raw) {
  if (raw == null) return null;
  var url = raw.trim();
  if (url.isEmpty || url == 'null' || url == 'None') return null;

  // Extract root host from apiBaseUrl (e.g. 'https://api01.spycenow.com' from 'https://api01.spycenow.com/api/v1')
  final apiUri = Uri.tryParse(Env.apiBaseUrl);
  final hostRoot = apiUri != null && apiUri.hasScheme && apiUri.host.isNotEmpty
      ? '${apiUri.scheme}://${apiUri.host}${apiUri.hasPort ? ':${apiUri.port}' : ''}'
      : Env.apiBaseUrl.replaceAll(RegExp(r'/api/v1/?$'), '').replaceAll(RegExp(r'/+$'), '');

  // Rewrite internal WireGuard / private IP endpoints to public MinIO host
  if (url.contains('10.88.0.2:9000') || url.contains('10.88.0.1:9000')) {
    url = url.replaceAll('10.88.0.2:9000', '109.122.56.132:9000')
             .replaceAll('10.88.0.1:9000', '109.122.56.132:9000');
  }

  // Rewrite internal Docker endpoints if the API returns them.
  // Phones cannot resolve minio / fastapi_ws, so CachedNetworkImage fails
  // and the card stays a black placeholder.
  final internal = url.contains('minio:9000') ||
      url.contains('localhost:9000') ||
      url.contains('://fastapi_ws') ||
      url.contains('://fastapi:') ||
      url.contains('://backend:');
  if (internal) {
    final parsed = Uri.tryParse(url);
    if (parsed != null) {
      final query = parsed.hasQuery ? '?${parsed.query}' : '';
      return '$hostRoot${parsed.path}$query';
    }
  }

  // Already absolute http/https
  if (url.startsWith('http://') || url.startsWith('https://')) {
    // Force HTTPS on production spycenow domains to avoid cleartext HTTP blocks
    if (url.startsWith('http://') &&
        (url.contains('spycenow.com') ||
            (apiUri != null && url.contains(apiUri.host)))) {
      return url.replaceFirst('http://', 'https://');
    }
    return url;
  }

  // Root-relative API path (/media/..., /api/...). Leave device files alone.
  if (url.startsWith('/')) {
    if (url.startsWith('/data/') ||
        url.startsWith('/storage/') ||
        url.startsWith('/var/') ||
        url.startsWith('/private/')) {
      return url;
    }
    return '$hostRoot$url';
  }

  // Relative storage path or media path (e.g. users/... or media/...)
  if (url.startsWith('media/')) {
    return '$hostRoot/$url';
  }

  // Raw storage key: fallback to /media/ path on host root
  if (url.startsWith('users/') ||
      url.startsWith('temp/') ||
      url.startsWith('avatars/') ||
      url.startsWith('turn_ons/')) {
    return '$hostRoot/media/$url';
  }

  return '$hostRoot/$url';
}

/// Returns `true` when [raw] is an HTTP(S) URL pointing at a private/internal
/// network host (e.g. Podman/Docker MinIO `10.88.0.2:9000`, `localhost`,
/// `minio`) that mobile devices on the internet cannot reach.
bool isUnreachablePrivateMediaUrl(String? raw) {
  if (raw == null) return false;
  final u = raw.trim();
  if (!u.startsWith('http://') && !u.startsWith('https://')) return false;
  final uri = Uri.tryParse(u);
  if (uri == null || uri.host.isEmpty) return false;
  final host = uri.host.toLowerCase();

  if (host == 'localhost' ||
      host == '::1' ||
      host == '0.0.0.0' ||
      host == 'minio' ||
      host == 'fastapi' ||
      host == 'fastapi_ws' ||
      host == 'backend') {
    return true;
  }

  final parts = host.split('.');
  if (parts.length == 4) {
    final octets = parts.map(int.tryParse).toList();
    if (octets.every((o) => o != null && o >= 0 && o <= 255)) {
      final a = octets[0]!;
      final b = octets[1]!;
      if (a == 10) return true; // 10.0.0.0/8 (Podman/WireGuard/private)
      if (a == 127) return true; // 127.0.0.0/8 (loopback)
      if (a == 169 && b == 254) return true; // 169.254.0.0/16 (link-local)
      if (a == 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12
      if (a == 192 && b == 168) return true; // 192.168.0.0/16
    }
  }
  return false;
}


