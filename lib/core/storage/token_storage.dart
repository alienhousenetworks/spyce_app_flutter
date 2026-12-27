import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class TokenStorage {
  TokenStorage({
    FlutterSecureStorage? secure,
    SharedPreferences? prefs,
  })  : _secure = secure ?? const FlutterSecureStorage(),
        _prefs = prefs;

  static const _bundleKey = 'auth_tokens_bundle';
  static const _accessKey = 'access_token';
  static const _refreshKey = 'refresh_token';
  static const _deviceIdKey = 'device_id';

  final FlutterSecureStorage _secure;
  SharedPreferences? _prefs;
  bool _loaded = false;
  String? _cachedAccess;
  String? _cachedRefresh;

  Future<SharedPreferences> get _p async =>
      _prefs ??= await SharedPreferences.getInstance();

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    // iOS keeps keychain entries after the app is deleted. A new install has no
    // device id yet, so tokens found then belong to an earlier install.
    final prefs = await _p;
    if (prefs.getString(_deviceIdKey) == null) {
      await _secure.delete(key: _bundleKey);
      await _secure.delete(key: _accessKey);
      await _secure.delete(key: _refreshKey);
    }
    final raw = await _secure.read(key: _bundleKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        _cachedAccess = map['access'] as String?;
        _cachedRefresh = map['refresh'] as String?;
      } catch (_) {}
    } else {
      // Backward-compatible read for legacy two-key storage
      _cachedAccess = await _secure.read(key: _accessKey);
      _cachedRefresh = await _secure.read(key: _refreshKey);
    }
    _loaded = true;
  }

  Future<String?> getAccessToken() async {
    await _ensureLoaded();
    return _cachedAccess;
  }

  Future<String?> getRefreshToken() async {
    await _ensureLoaded();
    return _cachedRefresh;
  }

  Future<void> saveTokens({
    required String access,
    required String refresh,
  }) async {
    _cachedAccess = access;
    _cachedRefresh = refresh;
    _loaded = true;
    await _secure.write(
      key: _bundleKey,
      value: jsonEncode({'access': access, 'refresh': refresh}),
    );
  }

  Future<void> clearTokens() async {
    _cachedAccess = null;
    _cachedRefresh = null;
    _loaded = true;
    await _secure.delete(key: _bundleKey);
    await _secure.delete(key: _accessKey);
    await _secure.delete(key: _refreshKey);
  }

  Future<String> getOrCreateDeviceId() async {
    final prefs = await _p;
    var id = prefs.getString(_deviceIdKey);
    if (id == null || id.isEmpty) {
      id = 'flutter-${const Uuid().v4()}';
      await prefs.setString(_deviceIdKey, id);
    }
    return id;
  }
}
