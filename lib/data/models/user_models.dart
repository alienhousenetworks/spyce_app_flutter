import '../../core/config/env.dart';
import '../../core/utils/chat_display_name.dart';
import '../../core/utils/language_labels.dart';
import '../../core/utils/num_parse.dart';
import '../../core/utils/presence_labels.dart';
import '../../core/utils/profile_age.dart';

double? _parseDouble(dynamic v) => parseDouble(v);

int? _parseInt(dynamic v) => parseInt(v);

/// http(s), app-relative /media, or a local file. Not an R2 object key.
bool _isLoadableMediaRef(String raw) {
  if (raw.isEmpty || raw == 'null' || raw == 'None') return false;
  return raw.startsWith('http://') ||
      raw.startsWith('https://') ||
      raw.startsWith('/') ||
      raw.startsWith('file:');
}

/// Turn relative `/media/...` paths into absolute API URLs and upgrade
/// cleartext HTTP on our own API domain to HTTPS.
/// Leaves external http(s), local device paths, and storage keys as-is.
String? resolveChatMediaUrl(String? url) {
  if (url == null) return null;
  final u = url.trim();
  if (u.isEmpty) return null;
  if (u.startsWith('http://') || u.startsWith('https://')) {
    final apiUri = Uri.tryParse(Env.apiBaseUrl);
    if (u.startsWith('http://') &&
        (u.contains('spycenow.com') ||
            (apiUri != null && apiUri.host.isNotEmpty && u.contains(apiUri.host)))) {
      return u.replaceFirst('http://', 'https://');
    }
    return u;
  }
  if (u.startsWith('file://')) {
    return u;
  }
  // Server-relative media only (not device paths like /data/user/0/...)
  if (u.startsWith('/media') ||
      u.startsWith('/static') ||
      u.startsWith('/api')) {
    return '${Env.apiBaseUrl}$u';
  }
  return u;
}

class AuthUser {
  const AuthUser({
    required this.id,
    this.email,
    this.username,
    this.firstName,
    this.isNew = false,
  });

  final String id;
  final String? email;
  final String? username;
  final String? firstName;
  final bool isNew;

  /// Prefer profile username for watermarks / display (never raw id).
  String? get displayUsername {
    final u = username?.trim().replaceFirst(RegExp(r'^@+'), '');
    if (u != null && u.isNotEmpty) return u;
    final n = firstName?.trim();
    if (n != null && n.isNotEmpty) return n;
    return null;
  }

  AuthUser copyWith({
    String? id,
    String? email,
    String? username,
    String? firstName,
    bool? isNew,
  }) {
    return AuthUser(
      id: id ?? this.id,
      email: email ?? this.email,
      username: username ?? this.username,
      firstName: firstName ?? this.firstName,
      isNew: isNew ?? this.isNew,
    );
  }

  factory AuthUser.fromJson(Map<String, dynamic> json) {
    // Username may nest under profile when API merges objects
    final profile = json['profile'] is Map
        ? Map<String, dynamic>.from(json['profile'] as Map)
        : null;
    return AuthUser(
      id: (json['id'] ?? json['user_id'] ?? '').toString(),
      email: json['email']?.toString(),
      username: (json['username'] ?? profile?['username'])?.toString(),
      firstName:
          (json['first_name'] ??
                  json['name'] ??
                  profile?['first_name'] ??
                  profile?['name'])
              ?.toString(),
      // Backend verify payload uses is_new_user; older clients used is_new
      isNew: json['is_new_user'] == true || json['is_new'] == true,
    );
  }
}

class AuthSession {
  const AuthSession({
    required this.userId,
    required this.onboardingComplete,
    this.isIdentityVerified = false,
    this.isEmailVerified = false,
  });

  final String userId;
  final bool onboardingComplete;
  final bool isIdentityVerified;
  final bool isEmailVerified;

  factory AuthSession.fromJson(Map<String, dynamic> json) {
    return AuthSession(
      userId: (json['user_id'] ?? json['id'] ?? '').toString(),
      onboardingComplete:
          json['onboarding_complete'] == true ||
          json['is_discoverable'] == true,
      isIdentityVerified: json['is_identity_verified'] == true,
      isEmailVerified: json['is_email_verified'] == true,
    );
  }
}

/// City typeahead row from GET /geo/autocomplete/
/// (profile cities + GeoNames world catalog).
class CitySuggestion {
  const CitySuggestion({
    required this.city,
    this.state,
    this.country,
    this.displayName,
    this.profileCount = 0,
    this.source,
    this.lat,
    this.lon,
  });

  final String city;
  final String? state;
  final String? country;
  final String? displayName;
  final int profileCount;
  final String? source;

  /// GeoNames / resolved center for nearby feed fallback.
  final double? lat;
  final double? lon;

  /// "Mumbai, Maharashtra, IN"
  String get label {
    final d = displayName?.trim();
    if (d != null && d.isNotEmpty) return d;
    final parts = <String>[
      city,
      if (state != null && state!.isNotEmpty) state!,
      if (country != null && country!.isNotEmpty) country!,
    ];
    return parts.join(', ');
  }

  factory CitySuggestion.fromJson(Map<String, dynamic> json) {
    double? asD(dynamic v) {
      if (v is num) return v.toDouble();
      return double.tryParse(v?.toString() ?? '');
    }

    return CitySuggestion(
      city: (json['city'] ?? '').toString().trim(),
      state: json['state']?.toString().trim(),
      country: json['country']?.toString().trim(),
      displayName: json['display_name']?.toString().trim(),
      profileCount: (json['profile_count'] as num?)?.toInt() ?? 0,
      source: json['source']?.toString(),
      lat: asD(json['lat'] ?? json['latitude']),
      lon: asD(json['lon'] ?? json['lng'] ?? json['longitude']),
    );
  }
}

class ProfileImage {
  const ProfileImage({
    required this.id,
    required this.imageUrl,
    this.order = 0,
  });

  final String id;
  final String imageUrl;
  final int order;

  factory ProfileImage.fromJson(Map<String, dynamic> json) {
    // storage_path is an object key (users/...), not a URL. Using it as
    // imageUrl makes CachedNetworkImage fail and hides the admin avatar
    // behind a black box.
    String raw = '';
    for (final key in ['image_url', 'url', 'image']) {
      final value = json[key];
      if (value is Map) continue;
      final s = (value ?? '').toString().trim();
      if (_isLoadableMediaRef(s)) {
        raw = s;
        break;
      }
    }
    return ProfileImage(
      id: (json['id'] ?? '').toString(),
      imageUrl: raw,
      order: (json['order'] as num?)?.toInt() ?? 0,
    );
  }

  ProfileImage copyWith({String? id, String? imageUrl, int? order}) {
    return ProfileImage(
      id: id ?? this.id,
      imageUrl: imageUrl ?? this.imageUrl,
      order: order ?? this.order,
    );
  }
}

class HotTake {
  const HotTake({required this.label, required this.text});

  final String label;
  final String text;
}

class FeedProfile {
  const FeedProfile({
    required this.id,
    this.userId,
    this.username,
    this.firstName,
    this.age,
    this.hideAge = false,
    this.bio,
    this.city,
    this.state,
    this.country,
    this.distanceKm,
    this.gender,
    this.sexuality,
    this.pronouns,
    this.height,
    this.intent,
    this.images = const [],
    this.avatarUrl,
    this.photoStatus,
    this.layoutId,
    this.bgId,
    this.bgVariantId,
    this.isOnline = false,
    this.lastSeen,
    this.lastActiveAt,
    this.isBoosted = false,
    this.canDirectMessage = false,
    this.canSeeIncomingLikes = false,
    this.turnOns = const [],
    this.turnOnItems = const [],
    this.interests = const [],
    this.languages = const [],
    this.hotTakes = const [],
    this.moods = const [],
    this.favouriteTrack,
    this.isLiked = false,
    this.isFallbackLiked = false,
  });

  final String id;
  final String? userId;
  final String? username;
  final String? firstName;
  final int? age;
  final bool hideAge;
  final String? bio;
  final String? city;
  final String? state;
  final String? country;
  final double? distanceKm;
  final String? gender;
  final String? sexuality;
  final String? pronouns;
  final String? height;
  final String? intent;
  final List<ProfileImage> images;

  /// Admin gender+sexuality avatar pool URL (`avatar_detail.image`).
  final String? avatarUrl;

  /// Backend: `CUSTOM` = user uploads, `AVATAR` = admin pool.
  final String? photoStatus;
  final String? layoutId;
  final String? bgId;
  final String? bgVariantId;
  final bool isOnline;

  /// Human label from API (`Online`, `Last seen recently`, …).
  final String? lastSeen;

  /// Optional raw timestamp if API sends `last_active`.
  final DateTime? lastActiveAt;
  final bool isBoosted;
  final bool canDirectMessage;
  final bool canSeeIncomingLikes;

  /// Display names (legacy / chips). Prefer [turnOnItems] for stickers.
  final List<String> turnOns;

  /// Full turn-on stickers from API (`id`, `name`, `image_url`).
  final List<TurnOnItem> turnOnItems;
  final List<String> interests;
  final List<String> languages;
  final List<HotTake> hotTakes;
  final List<String> moods;
  final String? favouriteTrack;

  /// Viewer already liked this profile within LIKE_TTL (backend ~36h).
  final bool isLiked;

  /// Profile returned as liked fallback when organic feed is exhausted.
  final bool isFallbackLiked;

  FeedProfile copyWith({
    List<String>? languages,
    bool? isLiked,
    bool? isFallbackLiked,
  }) {
    return FeedProfile(
      id: id,
      userId: userId,
      username: username,
      firstName: firstName,
      age: age,
      hideAge: hideAge,
      bio: bio,
      city: city,
      state: state,
      country: country,
      distanceKm: distanceKm,
      gender: gender,
      sexuality: sexuality,
      pronouns: pronouns,
      height: height,
      intent: intent,
      images: images,
      avatarUrl: avatarUrl,
      photoStatus: photoStatus,
      layoutId: layoutId,
      bgId: bgId,
      bgVariantId: bgVariantId,
      isOnline: isOnline,
      lastSeen: lastSeen,
      lastActiveAt: lastActiveAt,
      isBoosted: isBoosted,
      canDirectMessage: canDirectMessage,
      canSeeIncomingLikes: canSeeIncomingLikes,
      turnOns: turnOns,
      turnOnItems: turnOnItems,
      interests: interests,
      languages: languages ?? this.languages,
      hotTakes: hotTakes,
      moods: moods,
      favouriteTrack: favouriteTrack,
      isLiked: isLiked ?? this.isLiked,
      isFallbackLiked: isFallbackLiked ?? this.isFallbackLiked,
    );
  }

  /// True when user has uploaded profile photos.
  /// Slot 1 (lowest order) is the main/profile picture — not a separate field.
  /// Prefer non-empty `images` over photo_status so stale AVATAR never hides uploads.
  bool get hasUserPhotos {
    return images.any((i) => i.imageUrl.isNotEmpty);
  }

  bool get isUsingAdminAvatar =>
      !hasUserPhotos && avatarUrl != null && avatarUrl!.isNotEmpty;

  /// Display image for feed/cards:
  /// 1) user-uploaded images (`images[]`) when present / CUSTOM
  /// 2) else admin pool `avatar_detail.image` (gender + sexuality)
  /// 3) any non-empty image URL as last resort
  String? get heroImageUrl {
    if (hasUserPhotos) {
      final u = images.first.imageUrl.trim();
      if (u.isNotEmpty) return u;
    }
    if (avatarUrl != null && avatarUrl!.trim().isNotEmpty) {
      return avatarUrl!.trim();
    }
    for (final img in images) {
      final u = img.imageUrl.trim();
      if (u.isNotEmpty) return u;
    }
    return null;
  }

  /// Gallery page only for real uploads (admin pool is a single hero image).
  List<ProfileImage> get galleryImages => hasUserPhotos ? images : const [];

  /// Always prefer username on profile cards, even when a display name is set.
  /// Falls back to first name only if username is missing.
  String get displayName {
    if (username != null && username!.trim().isNotEmpty) {
      return username!.trim();
    }
    if (firstName != null && firstName!.trim().isNotEmpty) {
      return firstName!.trim();
    }
    return 'Someone';
  }

  String get shortName => displayName;

  /// City, state, country (no distance). Empty when none set.
  String get locationSummary {
    final parts = <String>[
      if (city != null && city!.trim().isNotEmpty) city!.trim(),
      if (state != null && state!.trim().isNotEmpty) state!.trim(),
      if (country != null && country!.trim().isNotEmpty) country!.trim(),
    ];
    return parts.join(', ');
  }

  factory FeedProfile.fromJson(Map<String, dynamic> json) {
    final theme = json['theme'] is Map
        ? Map<String, dynamic>.from(json['theme'] as Map)
        : <String, dynamic>{};

    final images = <ProfileImage>[];
    final imagesRaw = json['images'];
    if (imagesRaw is List) {
      for (final item in imagesRaw) {
        if (item is Map) {
          final img = ProfileImage.fromJson(Map<String, dynamic>.from(item));
          if (img.imageUrl.isNotEmpty) images.add(img);
        }
      }
      // Slot 1 (lowest order) = main profile photo
      images.sort((a, b) => a.order.compareTo(b.order));
    }

    // Admin avatar pool (gender + sexuality) — avatar_detail.image
    final avatarDetail = json['avatar_detail'] ?? json['avatar'];
    String? avatarUrl;
    if (avatarDetail is Map) {
      avatarUrl =
          (avatarDetail['image'] ??
                  avatarDetail['image_url'] ??
                  avatarDetail['url'])
              ?.toString();
    }
    avatarUrl ??=
        (json['avatar_url'] ??
                json['pool_avatar_url'] ??
                json['default_avatar_url'] ??
                json['placeholder_image_url'])
            ?.toString();

    final photoStatus = (json['photo_status'] ?? json['photoStatus'])
        ?.toString();

    final turnOnItems = TurnOnItem.listFrom(
      json['turn_ons_detail'] ?? json['turn_ons'] ?? json['turnOns'],
    );
    final turnOns = turnOnItems.isNotEmpty
        ? turnOnItems.map((t) => t.name).toList()
        : _stringList(
            json['turn_ons'] ?? json['turn_ons_detail'] ?? json['turnOns'],
          );
    final interests = _stringList(
      json['interests'] ?? json['into'] ?? json['hobbies'],
    );
    // Keep raw values (names and/or LanguageOption UUIDs).
    // Discover / profile load the language catalog then call LanguageLabels.resolveAll.
    final languages = _stringList(
      json['languages_detail'] ?? json['languages'],
    );

    // Prefer detail list (name objects); fall back to ids/names list.
    // Hide when backend marks mood TTL inactive (has_active_mood=false).
    var moods = _moodLabels(json);
    if (json['has_active_mood'] == false) {
      moods = const [];
    }
    final hotTakes = _parseHotTakes(json['hottakes'] ?? json['hot_takes']);

    final gender = _label(json['gender'] ?? json['gender_detail']);
    final sexuality = _label(json['sexuality'] ?? json['sexuality_detail']);

    final hideAge = json['hide_age'] == true || json['hideAge'] == true;
    return FeedProfile(
      id: (json['id'] ?? json['user_id'] ?? '').toString(),
      userId: (json['user_id'] ?? json['id'])?.toString(),
      username: json['username']?.toString(),
      firstName: (json['first_name'] ?? json['name'])?.toString(),
      age: hideAge ? null : (json['age'] as num?)?.toInt(),
      hideAge: hideAge,
      bio: json['bio']?.toString(),
      city: json['city']?.toString(),
      state: json['state']?.toString(),
      country: json['country']?.toString(),
      distanceKm: _parseDouble(json['distance_km'] ?? json['distance']),
      gender: gender,
      sexuality: sexuality,
      pronouns:
          json['pronouns']?.toString() ??
          (gender?.toLowerCase() == 'female'
              ? 'she/her'
              : gender?.toLowerCase() == 'male'
              ? 'he/him'
              : null),
      height:
          json['height']?.toString() ??
          (json['height_cm'] != null ? "${json['height_cm']} cm" : null),
      intent: _label(json['intent'] ?? json['intent_detail']),
      images: images,
      avatarUrl: avatarUrl,
      photoStatus: photoStatus,
      layoutId: (json['layout_id'] ?? theme['layout_id'])?.toString(),
      bgId: (json['bg_id'] ?? theme['bg_id'])?.toString(),
      bgVariantId: (json['bg_variant_id'] ?? theme['bg_variant_id'])
          ?.toString(),
      isOnline: json['is_online'] == true,
      lastSeen: json['last_seen']?.toString(),
      lastActiveAt: PresenceLabels.parseLastActive(
        json['last_active'] ?? json['last_active_at'],
      ),
      isBoosted: json['is_boosted'] == true,
      canDirectMessage: json['can_direct_message'] == true,
      canSeeIncomingLikes:
          json['can_see_incoming_likes'] == true ||
          json['can_view_likes'] == true,
      turnOns: turnOns,
      turnOnItems: turnOnItems,
      interests: interests,
      languages: languages,
      hotTakes: hotTakes,
      moods: moods,
      favouriteTrack:
          (json['favourite_track'] ??
                  json['favorite_track'] ??
                  json['spotify_track'])
              ?.toString(),
      isLiked: _truthy(json['is_liked']) || _truthy(json['already_liked']),
      isFallbackLiked: _truthy(json['is_fallback_liked']),
    );
  }

  static FeedProfile mapFeedItem(dynamic raw) {
    if (raw is! Map) return const FeedProfile(id: '');
    final r = Map<String, dynamic>.from(raw);
    final profile = r['profile_card'] ?? r['profile'] ?? r;
    final map = profile is Map
        ? Map<String, dynamic>.from(profile)
        : <String, dynamic>{};
    map['id'] = r['id'] ?? map['user_id'] ?? map['id'];
    map['user_id'] = r['id'] ?? map['user_id'] ?? map['id'];
    map['username'] ??= r['username'];
    map['can_direct_message'] =
        r['can_direct_message'] ?? map['can_direct_message'];
    map['is_boosted'] = r['is_boosted'] ?? map['is_boosted'];
    // Presence may live on envelope or profile_card
    map['is_online'] = map['is_online'] ?? r['is_online'];
    map['last_seen'] = map['last_seen'] ?? r['last_seen'];
    map['last_active'] =
        map['last_active'] ?? r['last_active'] ?? map['last_active_at'];
    // Distance often set on feed envelope after cache merge
    map['distance_km'] =
        map['distance_km'] ?? r['distance_km'] ?? r['distance'];
    if (r['theme'] != null) map['theme'] = r['theme'];
    // Images / avatar may sit on envelope when profile_card is sparse
    map['images'] ??= r['images'];
    map['avatar_detail'] ??= r['avatar_detail'];
    map['avatar'] ??= r['avatar'];
    map['avatar_url'] ??= r['avatar_url'];
    map['photo_status'] ??= r['photo_status'] ?? r['photoStatus'];
    map['current_moods'] ??= r['current_moods'];
    map['current_moods_detail'] ??= r['current_moods_detail'];
    map['moods'] ??= r['moods'];
    map['has_active_mood'] ??= r['has_active_mood'];
    // Liked state follows the 36h TTL flag — not "shown because feed was empty"
    map['is_liked'] = _truthy(map['is_liked']) || _truthy(r['is_liked']);
    map['is_fallback_liked'] =
        _truthy(r['is_fallback_liked']) || _truthy(map['is_fallback_liked']);
    return FeedProfile.fromJson(map);
  }

  static String? _label(dynamic v) {
    if (v == null) return null;
    if (v is Map) return (v['name'] ?? v['label'] ?? v['title'])?.toString();
    return v.toString();
  }

  static bool _truthy(dynamic v) {
    if (v == true || v == 1) return true;
    if (v is num && v != 0) return true;
    if (v is String) {
      final s = v.toLowerCase().trim();
      return s == 'true' || s == '1' || s == 'yes';
    }
    return false;
  }

  static final _uuidRe = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  static List<String> _stringList(dynamic raw) {
    if (raw is! List) return const [];
    final out = <String>[];
    for (final t in raw) {
      if (t is Map) {
        final s = (t['name'] ?? t['label'] ?? t['title'] ?? t['id'] ?? '')
            .toString();
        if (s.isNotEmpty) out.add(s);
      } else {
        final s = t.toString();
        if (s.isNotEmpty) out.add(s);
      }
    }
    return out;
  }

  static List<String> _moodLabels(Map<String, dynamic> json) {
    final merged = <String>[];
    for (final key in ['current_moods_detail', 'current_moods', 'moods']) {
      for (final s in _stringList(json[key])) {
        final t = s.trim();
        if (t.isEmpty || _uuidRe.hasMatch(t)) continue;
        if (!merged.contains(t)) merged.add(t);
      }
    }
    return merged;
  }

  /// Plain hot-take strings for editors (max 3).
  static List<String> parseHotTakeTexts(dynamic raw) {
    return _parseHotTakes(raw).map((t) => t.text).take(3).toList();
  }

  /// Backend `hottakes`: list of 0–3 non-empty strings (or map/object forms).
  static List<HotTake> _parseHotTakes(dynamic raw) {
    if (raw == null) return const [];
    final out = <HotTake>[];

    void addTake(String text, {String? label, int? index}) {
      final t = text.trim();
      if (t.isEmpty) return;
      final n = (index ?? out.length) + 1;
      out.add(
        HotTake(
          label: (label != null && label.trim().isNotEmpty)
              ? label.trim()
              : 'Hot take #$n',
          text: t,
        ),
      );
    }

    if (raw is String && raw.trim().isNotEmpty) {
      addTake(raw, index: 0);
    } else if (raw is Map) {
      // Prefer ordered values if keys look numeric; else each entry.
      final entries = raw.entries.toList();
      var i = 0;
      for (final e in entries) {
        final v = e.value;
        if (v is String) {
          addTake(v, label: 'Hot take #${i + 1}', index: i);
        } else if (v != null && v.toString().trim().isNotEmpty) {
          addTake(v.toString(), label: e.key.toString(), index: i);
        }
        i++;
        if (out.length >= 3) break;
      }
    } else if (raw is List) {
      for (var i = 0; i < raw.length && out.length < 3; i++) {
        final item = raw[i];
        if (item is Map) {
          final text =
              (item['text'] ??
                      item['answer'] ??
                      item['value'] ??
                      item['content'] ??
                      item['take'] ??
                      '')
                  .toString();
          final label =
              (item['label'] ??
                      item['title'] ??
                      item['prompt'] ??
                      'Hot take #${i + 1}')
                  .toString();
          addTake(text, label: label, index: i);
        } else if (item != null) {
          addTake(item.toString(), index: i);
        }
      }
    }

    // Hard cap: backend allows max 3
    if (out.length > 3) return out.sublist(0, 3);
    return out;
  }
}

class FeedResponse {
  const FeedResponse({
    required this.results,
    this.nextCursor,
    this.emptyReason,
    this.profileIncomplete = false,
    this.message,
    this.missingFields = const [],
    this.locationContext,
  });

  final List<FeedProfile> results;
  final int? nextCursor;
  final String? emptyReason;
  final bool profileIncomplete;
  final String? message;
  final List<String> missingFields;

  /// City search polish: exact | nearby | empty
  final Map<String, dynamic>? locationContext;

  String? get locationMessage => locationContext?['message']?.toString();

  factory FeedResponse.fromJson(Map<String, dynamic> json) {
    final resultsRaw = json['results'] ?? json['data'] ?? [];
    final results = <FeedProfile>[];
    if (resultsRaw is List) {
      for (final item in resultsRaw) {
        final p = FeedProfile.mapFeedItem(item);
        if (p.id.isNotEmpty) results.add(p);
      }
    }
    final next = json['next_cursor'];
    Map<String, dynamic>? locCtx;
    final rawLoc = json['location_context'];
    if (rawLoc is Map) {
      locCtx = Map<String, dynamic>.from(rawLoc);
    }
    final rawMissing = json['missing_fields'];
    final missingList = <String>[];
    if (rawMissing is List) {
      for (final m in rawMissing) {
        if (m != null && m.toString().isNotEmpty) {
          missingList.add(m.toString());
        }
      }
    }
    return FeedResponse(
      results: results,
      nextCursor: next == null ? null : int.tryParse(next.toString()),
      emptyReason: json['empty_reason']?.toString(),
      profileIncomplete: json['profile_incomplete'] == true,
      message: json['message']?.toString(),
      missingFields: missingList,
      locationContext: locCtx,
    );
  }
}

/// Catalog option (genders, turn-ons, …). Turn-ons may include R2 sticker URL.
class CatalogOption {
  const CatalogOption({
    required this.id,
    required this.name,
    this.emoji,
    this.imageUrl,
  });

  final String id;
  final String name;
  final String? emoji;

  /// CDN/R2 sticker for turn-ons (`image_url` from GET /turn_ons/).
  final String? imageUrl;

  factory CatalogOption.fromJson(Map<String, dynamic> json) {
    final imageUrl = (json['image_url'] ?? json['image'] ?? json['sticker_url'])
        ?.toString();
    return CatalogOption(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? json['label'] ?? json['title'] ?? '').toString(),
      emoji: json['emoji']?.toString(),
      imageUrl: (imageUrl != null && imageUrl.isNotEmpty) ? imageUrl : null,
    );
  }

  TurnOnItem toTurnOnItem() =>
      TurnOnItem(id: id, name: name, imageUrl: imageUrl);
}

/// Single turn-on sticker: id + display name + optional R2 image.
class TurnOnItem {
  const TurnOnItem({required this.id, required this.name, this.imageUrl});

  final String id;
  final String name;
  final String? imageUrl;

  factory TurnOnItem.fromJson(dynamic raw) {
    if (raw is Map) {
      final m = Map<String, dynamic>.from(raw);
      final name = (m['name'] ?? m['label'] ?? m['title'] ?? '').toString();
      final id = (m['id'] ?? name).toString();
      final imageUrl = (m['image_url'] ?? m['image'] ?? m['sticker_url'])
          ?.toString();
      return TurnOnItem(
        id: id,
        name: name.isNotEmpty ? name : id,
        imageUrl: (imageUrl != null && imageUrl.isNotEmpty) ? imageUrl : null,
      );
    }
    final s = raw.toString();
    return TurnOnItem(id: s, name: s);
  }

  static List<TurnOnItem> listFrom(dynamic raw) {
    if (raw is! List) return const [];
    final out = <TurnOnItem>[];
    final seen = <String>{};
    for (final t in raw) {
      final item = TurnOnItem.fromJson(t);
      if (item.name.isEmpty && item.id.isEmpty) continue;
      final key = item.id.isNotEmpty ? item.id : item.name;
      if (seen.add(key)) out.add(item);
    }
    return out;
  }
}

// ── Discovery theme (from GET/PATCH /theme/*) ─────────────────

/// Current user theme selection from API.
class DiscoveryTheme {
  const DiscoveryTheme({
    this.layoutId,
    this.bgId,
    this.bgVariantId,
    this.colorToken,
    this.assignedAt,
  });

  final String? layoutId;
  final String? bgId;
  final String? bgVariantId;
  final String? colorToken;
  final String? assignedAt;

  factory DiscoveryTheme.fromJson(Map<String, dynamic> json) {
    return DiscoveryTheme(
      layoutId: json['layout_id']?.toString(),
      bgId: json['bg_id']?.toString(),
      bgVariantId: json['bg_variant_id']?.toString(),
      colorToken: json['color_token']?.toString(),
      assignedAt: json['assigned_at']?.toString(),
    );
  }

  Map<String, dynamic> toPatch({
    String? layoutId,
    String? bgId,
    String? bgVariantId,
  }) {
    final map = <String, dynamic>{};
    if (layoutId != null) map['layout_id'] = layoutId;
    if (bgId != null) map['bg_id'] = bgId;
    if (bgVariantId != null) map['bg_variant_id'] = bgVariantId;
    return map;
  }
}

class ThemeLayoutOption {
  const ThemeLayoutOption({
    required this.layoutId,
    required this.name,
    this.description,
    this.minAppVersion,
  });

  final String layoutId;
  final String name;
  final String? description;
  final String? minAppVersion;

  factory ThemeLayoutOption.fromJson(Map<String, dynamic> json) {
    return ThemeLayoutOption(
      layoutId: (json['layout_id'] ?? json['id'] ?? '').toString(),
      name: (json['name'] ?? json['layout_id'] ?? '').toString(),
      description: json['description']?.toString(),
      minAppVersion: json['min_app_version']?.toString(),
    );
  }
}

class ThemeVariantOption {
  const ThemeVariantOption({
    required this.bgVariantId,
    required this.name,
    this.colorToken,
    this.minAppVersion,
  });

  final String bgVariantId;
  final String name;
  final String? colorToken;
  final String? minAppVersion;

  factory ThemeVariantOption.fromJson(Map<String, dynamic> json) {
    return ThemeVariantOption(
      bgVariantId: (json['bg_variant_id'] ?? json['id'] ?? '').toString(),
      name: (json['name'] ?? json['bg_variant_id'] ?? '').toString(),
      colorToken: json['color_token']?.toString(),
      minAppVersion: json['min_app_version']?.toString(),
    );
  }
}

class ThemeBackgroundOption {
  const ThemeBackgroundOption({
    required this.bgId,
    required this.name,
    this.description,
    this.minAppVersion,
    this.variants = const [],
  });

  final String bgId;
  final String name;
  final String? description;
  final String? minAppVersion;
  final List<ThemeVariantOption> variants;

  factory ThemeBackgroundOption.fromJson(Map<String, dynamic> json) {
    final variantsRaw = json['variants'];
    final variants = <ThemeVariantOption>[];
    if (variantsRaw is List) {
      for (final v in variantsRaw) {
        if (v is Map) {
          variants.add(
            ThemeVariantOption.fromJson(Map<String, dynamic>.from(v)),
          );
        }
      }
    }
    return ThemeBackgroundOption(
      bgId: (json['bg_id'] ?? json['id'] ?? '').toString(),
      name: (json['name'] ?? json['bg_id'] ?? '').toString(),
      description: json['description']?.toString(),
      minAppVersion: json['min_app_version']?.toString(),
      variants: variants,
    );
  }
}

/// Payload from GET /theme/options/
class ThemeOptions {
  const ThemeOptions({
    this.layouts = const [],
    this.backgrounds = const [],
    this.appVersion,
  });

  final List<ThemeLayoutOption> layouts;
  final List<ThemeBackgroundOption> backgrounds;
  final String? appVersion;

  factory ThemeOptions.fromJson(Map<String, dynamic> json) {
    final layouts = <ThemeLayoutOption>[];
    final layoutsRaw = json['layouts'];
    if (layoutsRaw is List) {
      for (final item in layoutsRaw) {
        if (item is Map) {
          layouts.add(
            ThemeLayoutOption.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }

    final backgrounds = <ThemeBackgroundOption>[];
    final bgRaw = json['backgrounds'];
    if (bgRaw is List) {
      for (final item in bgRaw) {
        if (item is Map) {
          backgrounds.add(
            ThemeBackgroundOption.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }

    return ThemeOptions(
      layouts: layouts,
      backgrounds: backgrounds,
      appVersion: json['app_version']?.toString(),
    );
  }
}

class MatchItem {
  const MatchItem({
    required this.id,
    this.userId,
    this.username,
    this.firstName,
    this.imageUrl,
    this.matchedAt,
    this.conversationId,
    this.isOnline = false,
  });

  final String id;
  final String? userId;
  final String? username;
  final String? firstName;
  final String? imageUrl;
  final DateTime? matchedAt;
  final String? conversationId;
  final bool isOnline;

  String get displayName {
    if (username != null && username!.isNotEmpty) return '@$username';
    if (firstName != null && firstName!.isNotEmpty) return firstName!;
    return 'Match';
  }

  String get shortOrName {
    if (username != null && username!.isNotEmpty) return username!;
    if (firstName != null && firstName!.isNotEmpty) return firstName!;
    return 'M';
  }

  factory MatchItem.fromJson(Map<String, dynamic> json) {
    final other =
        json['other_user'] ??
        json['matched_user'] ??
        json['profile'] ??
        json['profile_card'] ??
        json['user'] ??
        json;
    final o = other is Map
        ? Map<String, dynamic>.from(other)
        : <String, dynamic>{};
    // Prefer uploaded photos; fall back to admin avatar pool
    final photoStatus = (o['photo_status'] ?? json['photo_status'])?.toString();
    final images = o['images'] ?? json['images'];
    String? imageUrl;
    final hasCustom =
        photoStatus == null || photoStatus.toUpperCase() != 'AVATAR';
    if (hasCustom &&
        images is List &&
        images.isNotEmpty &&
        images.first is Map) {
      final raw = (images.first['image_url'] ?? images.first['url'])
          ?.toString();
      if (raw != null && _isLoadableMediaRef(raw.trim())) {
        imageUrl = raw.trim();
      }
    }
    if (imageUrl == null || imageUrl.isEmpty) {
      final avatar = o['avatar_detail'] ?? o['avatar'] ?? json['avatar_detail'];
      if (avatar is Map) {
        imageUrl = (avatar['image'] ?? avatar['image_url'] ?? avatar['url'])
            ?.toString();
      }
    }
    imageUrl ??=
        (o['image_url'] ?? o['avatar_url'] ?? o['photo'] ?? json['image_url'])
            ?.toString();
    if (imageUrl != null && !_isLoadableMediaRef(imageUrl.trim())) {
      imageUrl = null;
    } else {
      imageUrl = imageUrl?.trim();
    }
    DateTime? matchedAt;
    final rawDate = json['matched_at'] ?? json['created_at'];
    if (rawDate != null) matchedAt = DateTime.tryParse(rawDate.toString());

    return MatchItem(
      id: (json['id'] ?? json['match_id'] ?? '').toString(),
      userId: (o['id'] ?? o['user_id'] ?? json['user_id'])?.toString(),
      username: o['username']?.toString(),
      firstName: o['first_name']?.toString(),
      imageUrl: imageUrl,
      matchedAt: matchedAt,
      conversationId: (json['conversation_id'] ?? json['conversation'])
          ?.toString(),
      isOnline: o['is_online'] == true || json['is_online'] == true,
    );
  }
}

class ConversationItem {
  const ConversationItem({
    required this.id,
    this.peerName,
    this.peerUsername,
    this.peerImage,
    this.lastMessage,
    this.updatedAt,
    this.unreadCount = 0,
    this.peerUserId,
    this.isOnline = false,
    this.lastSeen,
    this.lastMessageSenderId,
    this.lastMessageIsSeen,
    this.hasOtherUserLeft = false,
  });

  final String id;

  /// Raw display label for list; prefix formatting is applied by the UI.
  final String? peerName;
  final String? peerUsername;
  final String? peerImage;
  final String? lastMessage;
  final DateTime? updatedAt;
  final int unreadCount;
  final String? peerUserId;
  final bool isOnline;
  final String? lastSeen;
  final String? lastMessageSenderId;
  final bool? lastMessageIsSeen;
  final bool hasOtherUserLeft;

  /// Chat list label, without the handle marker.
  String get displayUsername {
    final u = peerUsername?.trim();
    if (u != null && u.isNotEmpty) {
      return displayChatName(u);
    }
    final n = peerName?.trim();
    if (n != null && n.isNotEmpty && n.toLowerCase() != 'chat') {
      return displayChatName(n);
    }
    if (peerUserId != null && peerUserId!.isNotEmpty) {
      final short = peerUserId!.length > 8
          ? peerUserId!.substring(0, 8)
          : peerUserId!;
      return displayChatName(short);
    }
    return 'User';
  }

  ConversationItem copyWith({
    String? peerName,
    String? peerUsername,
    String? peerImage,
    String? lastMessage,
    DateTime? updatedAt,
    int? unreadCount,
    String? peerUserId,
    bool? isOnline,
    String? lastSeen,
    String? lastMessageSenderId,
    bool? lastMessageIsSeen,
    bool? hasOtherUserLeft,
  }) {
    return ConversationItem(
      id: id,
      peerName: peerName ?? this.peerName,
      peerUsername: peerUsername ?? this.peerUsername,
      peerImage: peerImage ?? this.peerImage,
      lastMessage: lastMessage ?? this.lastMessage,
      updatedAt: updatedAt ?? this.updatedAt,
      unreadCount: unreadCount ?? this.unreadCount,
      peerUserId: peerUserId ?? this.peerUserId,
      isOnline: isOnline ?? this.isOnline,
      lastSeen: lastSeen ?? this.lastSeen,
      lastMessageSenderId: lastMessageSenderId ?? this.lastMessageSenderId,
      lastMessageIsSeen: lastMessageIsSeen ?? this.lastMessageIsSeen,
      hasOtherUserLeft: hasOtherUserLeft ?? this.hasOtherUserLeft,
    );
  }

  /// Backend shape: `{ id, other_user: { id, username, is_online }, last_message, ... }`
  factory ConversationItem.fromJson(Map<String, dynamic> json) {
    // Primary: other_user from ConversationSerializer
    final otherRaw = json['other_user'] ?? json['peer'] ?? json['profile'];
    Map<String, dynamic>? other;
    if (otherRaw is Map) {
      other = Map<String, dynamic>.from(otherRaw);
    }

    String? peerUserId;
    String? peerUsername;
    String? peerName;
    String? peerImage;
    var isOnline = false;
    String? lastSeen;

    if (other != null) {
      peerUserId = (other['id'] ?? other['user_id'])?.toString();
      peerUsername = other['username']?.toString();
      peerName =
          (other['username'] ??
                  other['first_name'] ??
                  other['name'] ??
                  other['display_name'])
              ?.toString();
      isOnline = other['is_online'] == true;
      lastSeen = other['last_seen']?.toString();

      // Nested profile_card / profile on other_user (if present)
      final nested = other['profile_card'] ?? other['profile'];
      final nestMap = nested is Map ? Map<String, dynamic>.from(nested) : other;

      peerImage = resolveDisplayImageUrl(
        images: nestMap['images'] is List ? nestMap['images'] as List : null,
        avatarDetail: nestMap['avatar_detail'] is Map
            ? Map<String, dynamic>.from(nestMap['avatar_detail'] as Map)
            : (other['avatar_detail'] is Map
                  ? Map<String, dynamic>.from(other['avatar_detail'] as Map)
                  : null),
        photoStatus: (nestMap['photo_status'] ?? other['photo_status'])
            ?.toString(),
        avatarUrl: (nestMap['avatar_url'] ?? other['avatar_url'])?.toString(),
        imageUrl: (other['image_url'] ?? other['photo'])?.toString(),
      );

      if (peerUsername == null || peerUsername.isEmpty) {
        peerUsername = nestMap['username']?.toString();
      }
    }

    // Legacy participants[] shape
    final participants = json['participants'];
    if ((peerUserId == null || peerUserId.isEmpty) &&
        participants is List &&
        participants.isNotEmpty) {
      Map? peer;
      for (final p in participants) {
        if (p is Map && p['is_me'] != true) {
          peer = p;
          break;
        }
      }
      peer ??= participants.first is Map ? participants.first as Map : null;
      if (peer != null) {
        peerUserId = (peer['id'] ?? peer['user_id'])?.toString();
        peerUsername ??= peer['username']?.toString();
        peerName ??= (peer['username'] ?? peer['first_name'] ?? peer['name'])
            ?.toString();
        peerImage ??= resolveDisplayImageUrl(
          images: peer['images'] is List ? peer['images'] as List : null,
          avatarDetail: peer['avatar_detail'] is Map
              ? Map<String, dynamic>.from(peer['avatar_detail'] as Map)
              : null,
          photoStatus: peer['photo_status']?.toString(),
          imageUrl: peer['image_url']?.toString(),
        );
      }
    }

    peerName ??= json['peer_name']?.toString();
    peerImage ??= json['peer_image']?.toString();

    final last = json['last_message'];
    String? lastText;
    String? lastSenderId;
    bool? lastIsSeen;
    if (last is Map) {
      final type = last['message_type']?.toString().toLowerCase();
      final content = last['content'];
      if (type == 'image' || type == 'view_once') {
        lastText = '📷 Photo';
      } else if (type == 'video' || type == 'view_once_video') {
        lastText = '🎥 Video';
      } else if (content is Map) {
        lastText = content['text']?.toString();
        if (lastText == null || lastText.trim().isEmpty) {
          final cl = CallLogData.tryFromJson(
            Map<String, dynamic>.from(last),
            contentMap: Map<String, dynamic>.from(content),
          );
          if (cl != null) lastText = cl.summaryText;
        }
      } else {
        lastText = last['text']?.toString() ?? last['content']?.toString();
      }
      final sender = last['sender'];
      lastSenderId =
          (sender is Map ? sender['id'] : last['sender_id'] ?? sender)
              ?.toString();
      if (last.containsKey('is_seen') ||
          last.containsKey('seen') ||
          last.containsKey('seen_at') ||
          last.containsKey('read_at')) {
        lastIsSeen =
            last['is_seen'] == true ||
            last['seen'] == true ||
            last['seen_at'] != null ||
            last['read_at'] != null;
      }
    } else if (last is String) {
      lastText = last;
    }

    DateTime? updatedAt;
    final raw =
        json['updated_at'] ??
        json['last_message_at'] ??
        (last is Map ? last['created_at'] : null) ??
        json['created_at'];
    if (raw != null) updatedAt = DateTime.tryParse(raw.toString());

    final rawUnread =
        json['unread_count'] ??
        json['unread_messages_count'] ??
        json['unread'];
    final unreadCount = rawUnread is num
        ? rawUnread.toInt()
        : int.tryParse(rawUnread?.toString() ?? '') ?? 0;

    final hasOtherUserLeft =
        json['has_other_user_left'] == true ||
        json['other_user_left'] == true ||
        json['is_closed'] == true ||
        (lastText?.trim().toLowerCase() == 'left the chat.');

    return ConversationItem(
      id: (json['id'] ?? '').toString(),
      peerName: peerName,
      peerUsername: peerUsername,
      peerImage: peerImage,
      lastMessage: lastText,
      updatedAt: updatedAt,
      unreadCount: unreadCount,
      peerUserId: peerUserId,
      isOnline: isOnline,
      lastSeen: lastSeen,
      lastMessageSenderId: lastSenderId,
      lastMessageIsSeen: lastIsSeen,
      hasOtherUserLeft: hasOtherUserLeft,
    );
  }
}

class ChatReplyPreview {
  const ChatReplyPreview({
    required this.messageId,
    required this.text,
    this.senderId,
    this.senderName,
    this.messageType = 'text',
  });

  final String messageId;
  final String text;
  final String? senderId;
  final String? senderName;
  final String messageType;

  String get previewText {
    final mt = messageType.toLowerCase();
    if (mt.contains('video')) return '🎥 Video';
    if (mt.contains('image') || mt.contains('view_once')) return '📷 Photo';
    if (mt == 'audio') return '🎵 Audio';
    final t = text.trim();
    return t.isNotEmpty ? t : 'Message';
  }

  Map<String, dynamic> toJson() => {
    'id': messageId,
    'text': text,
    'message_type': messageType,
    if (senderId != null && senderId!.isNotEmpty) 'sender_id': senderId,
    if (senderName != null && senderName!.isNotEmpty) 'sender_name': senderName,
  };

  static ChatReplyPreview? tryFromJson(dynamic raw) {
    if (raw == null) return null;
    if (raw is String) {
      final id = raw.trim();
      if (id.isEmpty) return null;
      return ChatReplyPreview(messageId: id, text: '');
    }
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final id = (map['id'] ?? map['message_id'] ?? '').toString().trim();
    final content = map['content'];
    String text = (map['text'] ?? '').toString();
    if (text.isEmpty && content is Map) {
      text = (content['text'] ?? '').toString();
    } else if (text.isEmpty && content is String) {
      text = content;
    }
    final mt = (map['message_type'] ?? 'text').toString().toLowerCase();
    if (id.isEmpty && text.trim().isEmpty && mt == 'text') return null;
    final sender = map['sender'];
    final senderId =
        (sender is Map ? sender['id'] : map['sender_id'] ?? sender)?.toString();
    final senderName =
        (map['sender_name'] ??
                (sender is Map
                    ? (sender['username'] ?? sender['first_name'] ?? sender['name'])
                    : null))
            ?.toString();
    return ChatReplyPreview(
      messageId: id,
      text: text,
      senderId: senderId,
      senderName: senderName,
      messageType: mt,
    );
  }
}

class ConfessionReplyContext {
  const ConfessionReplyContext({
    required this.confessionId,
    required this.confessionText,
    this.confessionCreatedAt,
    this.confessionExpiresAt,
    this.bgTheme,
    this.isDeleted = false,
  });

  final String confessionId;
  final String confessionText;
  final DateTime? confessionCreatedAt;
  final DateTime? confessionExpiresAt;
  final String? bgTheme;
  final bool isDeleted;

  static const Duration vanishAfter = Duration(hours: 24);

  /// True once the referenced confession is deleted or past 24 hours.
  /// Falls back to [messageCreatedAt] when the confession timestamps are absent
  /// (a confession always existed at or before the note replying to it).
  bool isExpiredAt(DateTime now, {DateTime? messageCreatedAt}) {
    if (isDeleted) return true;
    final nowUtc = now.toUtc();
    if (confessionExpiresAt != null) {
      return !nowUtc.isBefore(confessionExpiresAt!.toUtc());
    }
    final ts = confessionCreatedAt ?? messageCreatedAt;
    if (ts != null) {
      return nowUtc.difference(ts.toUtc()) >= vanishAfter;
    }
    return false;
  }

  bool get isExpired => isExpiredAt(DateTime.now());

  ConfessionReplyContext copyWith({
    String? confessionId,
    String? confessionText,
    DateTime? confessionCreatedAt,
    DateTime? confessionExpiresAt,
    String? bgTheme,
    bool? isDeleted,
  }) {
    return ConfessionReplyContext(
      confessionId: confessionId ?? this.confessionId,
      confessionText: confessionText ?? this.confessionText,
      confessionCreatedAt: confessionCreatedAt ?? this.confessionCreatedAt,
      confessionExpiresAt: confessionExpiresAt ?? this.confessionExpiresAt,
      bgTheme: bgTheme ?? this.bgTheme,
      isDeleted: isDeleted ?? this.isDeleted,
    );
  }

  /// Collapse to a deleted/unavailable confession so chat hides the preview
  /// card and shows only "Replied to a confession".
  ConfessionReplyContext markDeleted() =>
      copyWith(confessionText: '', isDeleted: true);

  Map<String, dynamic> toJson() => {
    'confession_id': confessionId,
    'confession_text': confessionText,
    if (confessionCreatedAt != null)
      'confession_created_at': confessionCreatedAt!.toUtc().toIso8601String(),
    if (confessionExpiresAt != null)
      'confession_expires_at': confessionExpiresAt!.toUtc().toIso8601String(),
    if (bgTheme != null && bgTheme!.isNotEmpty) 'bg_theme': bgTheme,
    'is_deleted': isDeleted,
  };

  static ConfessionReplyContext? tryFromJson(
    Map<String, dynamic> json, {
    Map<String, dynamic>? contentMap,
  }) {
    final nested =
        (contentMap != null
            ? (contentMap['confession_reply'] ??
                  contentMap['confession'] ??
                  contentMap['confession_context'])
            : null) ??
        json['confession_reply'] ??
        json['confession'] ??
        json['confession_context'];

    if (nested is Map) {
      final map = Map<String, dynamic>.from(nested);
      final id = (map['confession_id'] ?? map['id'] ?? '').toString().trim();
      final text = (map['confession_text'] ?? map['text'] ?? '')
          .toString()
          .trim();
      final deleted =
          map['is_deleted'] == true ||
          map['deleted'] == true ||
          map['is_expired'] == true ||
          map['expired'] == true;
      final createdAt = _tryParseDate(
        map['confession_created_at'] ?? map['created_at'],
      );
      final expiresAt = _tryParseDate(
        map['confession_expires_at'] ?? map['expires_at'],
      );
      final bgTheme = (map['bg_theme'] ?? map['theme'])?.toString();
      if (id.isEmpty && text.isEmpty && !deleted) return null;
      return ConfessionReplyContext(
        confessionId: id,
        confessionText: text,
        confessionCreatedAt: createdAt,
        confessionExpiresAt: expiresAt,
        bgTheme: bgTheme,
        isDeleted: deleted,
      );
    }

    // Also support flat fields on content or top-level message JSON.
    final src = contentMap ?? json;
    final flatId =
        (src['confession_id'] ?? json['confession_id'])?.toString().trim() ??
        '';
    final flatText =
        (src['confession_text'] ?? json['confession_text'])
            ?.toString()
            .trim() ??
        '';
    final flatDeleted =
        src['confession_deleted'] == true ||
        src['confession_expired'] == true ||
        json['confession_deleted'] == true ||
        json['confession_expired'] == true;
    final msgType = (json['message_type'] ?? '').toString().toLowerCase();
    final isConfessionMsg =
        msgType == 'confession_note' ||
        msgType == 'confession_reply' ||
        flatId.isNotEmpty ||
        flatText.isNotEmpty ||
        flatDeleted;
    if (!isConfessionMsg) return null;

    return ConfessionReplyContext(
      confessionId: flatId,
      confessionText: flatText,
      confessionCreatedAt: _tryParseDate(
        src['confession_created_at'] ?? json['confession_created_at'],
      ),
      confessionExpiresAt: _tryParseDate(
        src['confession_expires_at'] ?? json['confession_expires_at'],
      ),
      bgTheme:
          (src['confession_bg_theme'] ?? json['confession_bg_theme'])
              ?.toString(),
      isDeleted: flatDeleted,
    );
  }

  static DateTime? _tryParseDate(dynamic raw) {
    if (raw == null) return null;
    return DateTime.tryParse(raw.toString());
  }
}

/// Structured call history metadata stored on a permanent chat log entry.
class CallLogData {
  const CallLogData({
    required this.callId,
    required this.kind,
    required this.status,
    this.durationSec = 0,
    this.callerId,
    this.endedAt,
  });

  final String callId;

  /// `'voice'` or `'video'`
  final String kind;

  /// `'completed'`, `'missed'`, `'declined'`, or `'cancelled'`
  final String status;

  /// Time spoken in seconds (0 if the call was not answered).
  final int durationSec;
  final String? callerId;
  final DateTime? endedAt;

  bool get isVideo => kind == 'video';
  bool get isCompleted => status == 'completed' || durationSec > 0;
  bool get isMissed => status == 'missed';
  bool get isDeclined => status == 'declined';
  bool get isCancelled => status == 'cancelled';

  String get formattedDuration {
    if (durationSec <= 0) return '';
    final h = durationSec ~/ 3600;
    final m = (durationSec % 3600) ~/ 60;
    final s = durationSec % 60;
    if (h > 0) {
      if (s > 0) return '${h}h ${m}m ${s}s';
      if (m > 0) return '${h}h ${m}m';
      return '${h}h';
    }
    if (m > 0) {
      return s > 0 ? '$m min $s sec' : '$m min';
    }
    return '$s sec';
  }

  /// Human-readable summary used as fallback text and inbox preview.
  String get summaryText {
    final emoji = isVideo ? '📹' : '📞';
    final label = isVideo ? 'Video call' : 'Voice call';
    final kindLower = isVideo ? 'video' : 'voice';
    if (isCompleted && durationSec > 0) {
      return '$emoji $label · $formattedDuration';
    }
    switch (status) {
      case 'declined':
        return '$emoji Declined $kindLower call';
      case 'cancelled':
        return '$emoji Cancelled $kindLower call';
      default:
        return '$emoji Missed $kindLower call';
    }
  }

  Map<String, dynamic> toJson() => {
    'call_id': callId,
    'kind': kind,
    'status': status,
    'duration_sec': durationSec,
    if (callerId != null && callerId!.isNotEmpty) 'caller_id': callerId,
    if (endedAt != null) 'ended_at': endedAt!.toUtc().toIso8601String(),
  };

  static CallLogData? tryFromJson(
    Map<String, dynamic> json, {
    Map<String, dynamic>? contentMap,
    String? fallbackText,
  }) {
    final raw = contentMap?['call_log'] ?? json['call_log'];
    if (raw is Map) {
      final m = Map<String, dynamic>.from(raw);
      final rawKind = (m['kind'] ?? m['call_type'] ?? 'voice')
          .toString()
          .toLowerCase();
      final kind = rawKind.contains('video') ? 'video' : 'voice';
      final duration = (m['duration_sec'] is num)
          ? (m['duration_sec'] as num).toInt()
          : int.tryParse((m['duration_sec'] ?? '').toString()) ?? 0;
      final rawStatus = (m['status'] ?? (duration > 0 ? 'completed' : 'missed'))
          .toString()
          .toLowerCase();
      final status =
          (rawStatus == 'completed' ||
              rawStatus == 'missed' ||
              rawStatus == 'declined' ||
              rawStatus == 'cancelled')
          ? rawStatus
          : (duration > 0 ? 'completed' : 'missed');
      return CallLogData(
        callId: (m['call_id'] ?? json['call_id'] ?? '').toString(),
        kind: kind,
        status: status,
        durationSec: duration < 0 ? 0 : duration,
        callerId: m['caller_id']?.toString(),
        endedAt: m['ended_at'] != null
            ? DateTime.tryParse(m['ended_at'].toString())
            : null,
      );
    }

    final msgType = (json['message_type'] ?? '').toString().toLowerCase();
    if (msgType == 'call') {
      final src = contentMap ?? json;
      final rawKind = (src['kind'] ?? src['call_type'] ?? 'voice')
          .toString()
          .toLowerCase();
      final duration = (src['duration_sec'] is num)
          ? (src['duration_sec'] as num).toInt()
          : int.tryParse((src['duration_sec'] ?? '').toString()) ?? 0;
      return CallLogData(
        callId: (src['call_id'] ?? json['id'] ?? '').toString(),
        kind: rawKind.contains('video') ? 'video' : 'voice',
        status: (src['status'] ?? (duration > 0 ? 'completed' : 'missed'))
            .toString()
            .toLowerCase(),
        durationSec: duration < 0 ? 0 : duration,
        callerId: src['caller_id']?.toString(),
        endedAt: src['ended_at'] != null
            ? DateTime.tryParse(src['ended_at'].toString())
            : null,
      );
    }

    if (fallbackText != null && fallbackText.isNotEmpty) {
      return _tryParseFallbackText(fallbackText);
    }
    return null;
  }

  static CallLogData? _tryParseFallbackText(String raw) {
    final t = raw.trim();
    if (!t.startsWith('📞 ') && !t.startsWith('📹 ')) return null;
    final isVideo = t.startsWith('📹 ');
    final kind = isVideo ? 'video' : 'voice';
    final lower = t.toLowerCase();
    if (lower.contains('missed')) {
      return CallLogData(callId: '', kind: kind, status: 'missed');
    }
    if (lower.contains('declined')) {
      return CallLogData(callId: '', kind: kind, status: 'declined');
    }
    if (lower.contains('cancelled')) {
      return CallLogData(callId: '', kind: kind, status: 'cancelled');
    }
    final sepIdx = t.indexOf('·');
    if (sepIdx > 0) {
      final durPart = t.substring(sepIdx + 1).trim();
      final sec = _parseFormattedDuration(durPart);
      if (sec > 0) {
        return CallLogData(
          callId: '',
          kind: kind,
          status: 'completed',
          durationSec: sec,
        );
      }
    }
    return null;
  }

  static int _parseFormattedDuration(String s) {
    var total = 0;
    final hMatch = RegExp(r'(\d+)\s*h\b').firstMatch(s);
    if (hMatch != null) total += int.parse(hMatch.group(1)!) * 3600;
    final mMatch = RegExp(r'(\d+)\s*(?:min|m)\b').firstMatch(s);
    if (mMatch != null) total += int.parse(mMatch.group(1)!) * 60;
    final sMatch = RegExp(r'(\d+)\s*(?:sec|s)\b').firstMatch(s);
    if (sMatch != null) total += int.parse(sMatch.group(1)!);
    return total;
  }
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.conversationId,
    required this.senderId,
    required this.text,
    this.messageType = 'text',
    this.mediaUrl,
    this.createdAt,
    this.isMe = false,
    this.clientMessageId,
    this.isSeen = false,
    this.deliveredAt,
    this.isDeleted = false,
    this.localStatus = ChatSendStatus.sent,
    this.replyTo,
    this.confessionReply,
    this.callLog,
  });

  final String id;
  final String conversationId;
  final String senderId;
  final String text;
  final String messageType;

  /// Presigned / absolute media URL for image/video messages.
  final String? mediaUrl;
  final DateTime? createdAt;
  final bool isMe;
  final String? clientMessageId;
  final bool isSeen;
  final DateTime? deliveredAt;
  final bool isDeleted;

  /// Client-side send pipeline for optimistic UI (sending → sent).
  final ChatSendStatus localStatus;

  /// Optional quoted message metadata when replying to a specific message.
  final ChatReplyPreview? replyTo;

  /// Optional confession metadata when this message originated as a confession note.
  final ConfessionReplyContext? confessionReply;

  /// Optional structured call history metadata (persists forever in chat).
  final CallLogData? callLog;

  bool get isCallLog => callLog != null || messageType == 'call';

  bool get isMedia =>
      messageType == 'image' ||
      messageType == 'video' ||
      messageType == 'view_once' ||
      messageType == 'view_once_video' ||
      messageType == 'audio';

  bool get isVideo =>
      messageType == 'video' || messageType == 'view_once_video';

  bool get isImage => messageType == 'image' || messageType == 'view_once';

  /// Tick state for own messages: sending / sent / delivered / read.
  ChatDeliveryStatus get deliveryStatus {
    if (!isMe) return ChatDeliveryStatus.none;
    if (localStatus == ChatSendStatus.sending) {
      return ChatDeliveryStatus.sending;
    }
    if (localStatus == ChatSendStatus.failed) {
      return ChatDeliveryStatus.failed;
    }
    if (isSeen) return ChatDeliveryStatus.read;
    if (deliveredAt != null) return ChatDeliveryStatus.delivered;
    return ChatDeliveryStatus.sent;
  }

  factory ChatMessage.fromJson(Map<String, dynamic> json, {String? myId}) {
    final content = json['content'];
    final contentMap = content is Map
        ? Map<String, dynamic>.from(content)
        : null;
    String text = '';
    String? mediaUrl;
    if (content is Map) {
      text = (content['text'] ?? '').toString();
      mediaUrl =
          (content['url'] ??
                  content['media_url'] ??
                  content['image_url'] ??
                  content['video_url'] ??
                  content['file_url'] ??
                  content['attachment_url'] ??
                  content['src'] ??
                  (content['media'] is String ? content['media'] : null))
              ?.toString();
      if (text.isEmpty && mediaUrl != null) {
        final mt = (json['message_type'] ?? 'text').toString().toLowerCase();
        if (mt.contains('video')) {
          text = '🎥 Video';
        } else if (mt.contains('image') || mt.contains('view_once')) {
          text = '📷 Photo';
        } else if (mt == 'audio') {
          text = '🎵 Audio';
        }
      }
    } else if (content is String) {
      text = content;
    } else {
      text = (json['text'] ?? '').toString();
    }
    mediaUrl ??=
        (json['media_url'] ??
                json['url'] ??
                json['image_url'] ??
                json['video_url'] ??
                json['file_url'] ??
                (json['media'] is String ? json['media'] : null))
            ?.toString();
    if (mediaUrl != null && mediaUrl.isEmpty) mediaUrl = null;
    mediaUrl = resolveChatMediaUrl(mediaUrl);

    final sender = json['sender'];
    final senderId =
        (sender is Map ? sender['id'] : json['sender_id'] ?? sender)
            ?.toString() ??
        '';

    DateTime? createdAt;
    final raw = json['created_at'];
    if (raw != null) createdAt = DateTime.tryParse(raw.toString());

    DateTime? deliveredAt;
    final dRaw = json['delivered_at'];
    if (dRaw != null) deliveredAt = DateTime.tryParse(dRaw.toString());

    // The current viewer's sender ID is authoritative. `is_me` may have been
    // cached or serialized for the other participant (for example over WS).
    final hasViewerAndSender = myId != null && myId.isNotEmpty && senderId.isNotEmpty;
    final isMe = hasViewerAndSender
        ? senderId == myId
        : json['is_me'] == true;

    final messageType = (json['message_type'] ?? 'text')
        .toString()
        .toLowerCase();
    final isMediaType =
        messageType == 'image' ||
        messageType == 'video' ||
        messageType == 'view_once' ||
        messageType == 'view_once_video' ||
        messageType == 'audio';

    final isDeleted =
        json['is_deleted'] == true ||
        text == '[Media Deleted]' ||
        text == '[Message Expired]';

    final isSeen =
        json['is_seen'] == true ||
        json['seen'] == true ||
        json['seen_at'] != null ||
        json['read_at'] != null ||
        (isMediaType && isDeleted && text != '[Message Expired]');

    final rawReply =
        (contentMap != null ? contentMap['reply_to'] : null) ??
        json['reply_to'] ??
        json['reply_to_message'] ??
        json['replied_message'];
    final replyTo = ChatReplyPreview.tryFromJson(rawReply);
    final confessionReply = ConfessionReplyContext.tryFromJson(
      json,
      contentMap: contentMap,
    );
    final callLog = CallLogData.tryFromJson(
      json,
      contentMap: contentMap,
      fallbackText: text,
    );
    final effectiveText =
        text.isEmpty && callLog != null ? callLog.summaryText : text;

    final rawLocalStatus = json['local_status']?.toString().toLowerCase();
    final localStatus = rawLocalStatus == 'sending'
        ? ChatSendStatus.sending
        : rawLocalStatus == 'failed'
        ? ChatSendStatus.failed
        : ChatSendStatus.sent;

    return ChatMessage(
      id: (json['id'] ?? json['message_id'] ?? json['client_message_id'] ?? '')
          .toString(),
      conversationId: (json['conversation'] ?? json['conversation_id'] ?? '')
          .toString(),
      senderId: senderId,
      text: effectiveText,
      messageType: messageType,
      mediaUrl: mediaUrl,
      createdAt: createdAt,
      isMe: isMe,
      clientMessageId: (json['client_message_id'] ??
              contentMap?['client_message_id'])
          ?.toString(),
      isSeen: isSeen,
      deliveredAt: deliveredAt,
      isDeleted: isDeleted,
      localStatus: localStatus,
      replyTo: replyTo,
      confessionReply: confessionReply,
      callLog: callLog,
    );
  }

  ChatMessage copyWith({
    bool? isMe,
    String? senderId,
    bool? isSeen,
    DateTime? deliveredAt,
    ChatSendStatus? localStatus,
    String? text,
    String? mediaUrl,
    bool clearMediaUrl = false,
    String? id,
    bool? isDeleted,
    String? messageType,
    ChatReplyPreview? replyTo,
    ConfessionReplyContext? confessionReply,
    CallLogData? callLog,
  }) => ChatMessage(
    id: id ?? this.id,
    conversationId: conversationId,
    senderId: senderId ?? this.senderId,
    text: text ?? this.text,
    messageType: messageType ?? this.messageType,
    mediaUrl: clearMediaUrl ? null : (mediaUrl ?? this.mediaUrl),
    createdAt: createdAt,
    isMe: isMe ?? this.isMe,
    clientMessageId: clientMessageId,
    isSeen: isSeen ?? this.isSeen,
    deliveredAt: deliveredAt ?? this.deliveredAt,
    isDeleted: isDeleted ?? this.isDeleted,
    localStatus: localStatus ?? this.localStatus,
    replyTo: replyTo ?? this.replyTo,
    confessionReply: confessionReply ?? this.confessionReply,
    callLog: callLog ?? this.callLog,
  );
}

enum ChatSendStatus { sending, sent, failed }

enum ChatDeliveryStatus { none, sending, sent, delivered, read, failed }

class SubscriptionStatus {
  const SubscriptionStatus({
    this.hasAccess = true,
    this.hasActiveSubscription = false,
    this.isPremium = false,
    this.requiresSubscription = false,
    this.isTrial = false,
    this.trialDaysRemaining,
    this.expiresAt,
    this.price,
    this.currency,
    this.durationDays,
    this.planName,
    this.entitlements,
  });

  final bool hasAccess;
  final bool hasActiveSubscription;
  final bool isPremium;
  final bool requiresSubscription;
  final bool isTrial;
  final int? trialDaysRemaining;
  final DateTime? expiresAt;
  final num? price;
  final String? currency;
  final int? durationDays;
  final String? planName;
  final UserEntitlements? entitlements;

  factory SubscriptionStatus.fromJson(Map<String, dynamic> json) {
    final isFree = json['is_free'] == true;
    final isFreeTier =
        isFree ||
        json['is_free_tier'] == true ||
        json['plan_code']?.toString().toLowerCase() == 'free';
    final hasActiveSubscription = json['has_active_subscription'] == true;
    final hasAccess =
        isFree ||
        hasActiveSubscription ||
        json['has_access'] == true ||
        json['is_active'] == true ||
        json['subscribed'] == true ||
        (json['status']?.toString().toLowerCase() == 'active') ||
        (json['trial_days_remaining'] != null &&
            (json['trial_days_remaining'] as num) > 0);
    final entitlements =
        json['entitlements'] != null &&
            json['entitlements'] is Map<String, dynamic>
        ? UserEntitlements.fromJson(
            json['entitlements'] as Map<String, dynamic>,
          )
        : null;
    final isPremium =
        hasActiveSubscription ||
        (entitlements?.isPremium == true) ||
        json['is_premium'] == true ||
        (!isFreeTier &&
            (json['is_active'] == true ||
                json['subscribed'] == true ||
                json['status']?.toString().toLowerCase() == 'active'));
    final rawExpiry =
        json['subscription_expires_at'] ?? json['expires_at'];
    final expiresAt = rawExpiry != null
        ? DateTime.tryParse(rawExpiry.toString())
        : null;

    return SubscriptionStatus(
      hasAccess: hasAccess,
      hasActiveSubscription: hasActiveSubscription,
      isPremium: isPremium,
      requiresSubscription:
          !isFree &&
          !hasActiveSubscription &&
          (json['requires_subscription'] == true ||
              json['code'] == 'subscription_required'),
      isTrial:
          json['is_trial'] == true ||
          (json['trial_days_remaining'] != null &&
              (json['trial_days_remaining'] as num) > 0),
      trialDaysRemaining: (json['trial_days_remaining'] as num?)?.toInt(),
      expiresAt: expiresAt,
      price: json['price'] is num
          ? (json['price'] as num)
          : (num.tryParse(json['price']?.toString() ?? '')),
      currency: json['currency']?.toString(),
      durationDays: (json['subscription_duration_days'] as num?)?.toInt(),
      planName: (json['plan_name'] ?? entitlements?.planName)?.toString(),
      entitlements: entitlements,
    );
  }
}

class SubscriptionTierPlan {
  const SubscriptionTierPlan({
    required this.id,
    required this.name,
    required this.planCode,
    this.tierLevel = 1,
    this.isFreeTier = false,
    this.badgeLabel,
    this.durationDays = 30,
    this.priceDisplay,
    this.googleProductId,
    this.appleProductId,
    this.description,
    this.dailyLikesLimit = 50,
    this.dailySuperLikesLimit = 2,
    this.dailyRewindsLimit = 5,
    this.dailyConfessionPostsLimit = 5,
    this.dailyConversationRequestsLimit = 10,
    this.inChatAudioMinutesPerDay = 120,
    this.inChatVideoMinutesPerDay = 60,
    this.canSeeWhoLiked = false,
    this.canHideAge = false,
    this.canHideDistance = false,
    this.canUseIncognito = false,
    this.canBrowseTeleport = false,
    this.canPriorityLikes = false,
    this.canReadReceipts = false,
  });

  final String id;
  final String name;
  final String planCode;
  final int tierLevel;
  final bool isFreeTier;
  final String? badgeLabel;
  final int durationDays;
  final num? priceDisplay;
  final String? googleProductId;
  final String? appleProductId;
  final String? description;
  final int dailyLikesLimit;
  final int dailySuperLikesLimit;
  final int dailyRewindsLimit;
  final int dailyConfessionPostsLimit;
  final int dailyConversationRequestsLimit;
  final int inChatAudioMinutesPerDay;
  final int inChatVideoMinutesPerDay;
  final bool canSeeWhoLiked;
  final bool canHideAge;
  final bool canHideDistance;
  final bool canUseIncognito;
  final bool canBrowseTeleport;
  final bool canPriorityLikes;
  final bool canReadReceipts;

  factory SubscriptionTierPlan.fromJson(Map<String, dynamic> json) {
    return SubscriptionTierPlan(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? 'Premium',
      planCode: json['plan_code']?.toString() ?? 'premium',
      tierLevel: (json['tier_level'] as num?)?.toInt() ?? 1,
      isFreeTier: json['is_free_tier'] == true,
      badgeLabel: json['badge_label']?.toString(),
      durationDays: (json['duration_days'] as num?)?.toInt() ?? 30,
      priceDisplay: json['price_display'] is num
          ? (json['price_display'] as num)
          : num.tryParse(json['price_display']?.toString() ?? ''),
      googleProductId: json['google_product_id']?.toString(),
      appleProductId: json['apple_product_id']?.toString(),
      description: json['description']?.toString(),
      dailyLikesLimit: (json['daily_likes_limit'] as num?)?.toInt() ?? 50,
      dailySuperLikesLimit:
          (json['daily_super_likes_limit'] as num?)?.toInt() ?? 2,
      dailyRewindsLimit: (json['daily_rewinds_limit'] as num?)?.toInt() ?? 5,
      dailyConfessionPostsLimit:
          (json['daily_confession_posts_limit'] as num?)?.toInt() ?? 5,
      dailyConversationRequestsLimit:
          (json['daily_conversation_requests_limit'] as num?)?.toInt() ?? 10,
      inChatAudioMinutesPerDay:
          (json['in_chat_audio_minutes_per_day'] as num?)?.toInt() ?? 120,
      inChatVideoMinutesPerDay:
          (json['in_chat_video_minutes_per_day'] as num?)?.toInt() ?? 60,
      canSeeWhoLiked: json['can_see_who_liked'] == true,
      canHideAge: json['can_hide_age'] == true,
      canHideDistance: json['can_hide_distance'] == true,
      canUseIncognito: json['can_use_incognito'] == true,
      canBrowseTeleport: json['can_browse_teleport'] == true,
      canPriorityLikes: json['can_priority_likes'] == true,
      canReadReceipts: json['can_read_receipts'] == true,
    );
  }
}

class UserEntitlements {
  const UserEntitlements({
    this.tierLevel = 0,
    this.planName = 'Basic Free',
    this.planCode = 'free',
    this.badgeLabel,
    this.isPremium = false,
    this.isFreeTier = true,
    this.canSeeWhoLiked = false,
    this.canHideAge = false,
    this.canHideDistance = false,
    this.canUseIncognito = false,
    this.canBrowseTeleport = false,
    this.canPriorityLikes = false,
    this.canReadReceipts = false,
    this.dailyLikesLimit = 25,
    this.dailyLikesRemaining = 25,
    this.dailyLikesUsed = 0,
    this.likesUnlimited = false,
    this.dailySuperLikesRemaining = 0,
    this.dailyRewindsRemaining = 0,
    this.dailyConfessionsRemaining = 5,
    this.dailyRequestsRemaining = 10,
    this.inChatAudioMinutes = 0,
    this.inChatVideoMinutes = 0,
    this.resetsInSeconds = 86400,
  });

  final int tierLevel;
  final String planName;
  final String planCode;
  final String? badgeLabel;
  final bool isPremium;
  final bool isFreeTier;
  final bool canSeeWhoLiked;
  final bool canHideAge;
  final bool canHideDistance;
  final bool canUseIncognito;
  final bool canBrowseTeleport;
  final bool canPriorityLikes;
  final bool canReadReceipts;
  final int dailyLikesLimit;
  final int dailyLikesRemaining;
  final int dailyLikesUsed;
  final bool likesUnlimited;
  final int dailySuperLikesRemaining;
  final int dailyRewindsRemaining;
  final int dailyConfessionsRemaining;
  final int dailyRequestsRemaining;
  final int inChatAudioMinutes;
  final int inChatVideoMinutes;
  final int resetsInSeconds;

  factory UserEntitlements.fromJson(Map<String, dynamic> json) {
    final features = (json['features'] as Map<String, dynamic>?) ?? {};
    final quotas = (json['quotas'] as Map<String, dynamic>?) ?? {};

    final likesQuota = (quotas['daily_likes'] as Map<String, dynamic>?) ?? {};
    final superLikesQuota =
        (quotas['daily_super_likes'] as Map<String, dynamic>?) ?? {};
    final rewindsQuota =
        (quotas['daily_rewinds'] as Map<String, dynamic>?) ?? {};
    final confessionsQuota =
        (quotas['daily_confessions'] as Map<String, dynamic>?) ?? {};
    final requestsQuota =
        (quotas['daily_conversation_requests'] as Map<String, dynamic>?) ?? {};
    final audioQuota =
        (quotas['in_chat_audio_minutes'] as Map<String, dynamic>?) ?? {};
    final videoQuota =
        (quotas['in_chat_video_minutes'] as Map<String, dynamic>?) ?? {};

    return UserEntitlements(
      tierLevel: (json['tier_level'] as num?)?.toInt() ?? 0,
      planName: json['plan_name']?.toString() ?? 'Basic Free',
      planCode: json['plan_code']?.toString() ?? 'free',
      badgeLabel: json['badge_label']?.toString(),
      isPremium: json['is_premium'] == true,
      isFreeTier: json['is_free_tier'] == true,
      canSeeWhoLiked: features['can_see_who_liked'] == true,
      canHideAge: features['can_hide_age'] == true,
      canHideDistance: features['can_hide_distance'] == true,
      canUseIncognito: features['can_use_incognito'] == true,
      canBrowseTeleport: features['can_browse_teleport'] == true,
      canPriorityLikes: features['can_priority_likes'] == true,
      canReadReceipts: features['can_read_receipts'] == true,
      dailyLikesLimit: (likesQuota['limit'] as num?)?.toInt() ?? 25,
      dailyLikesRemaining: (likesQuota['remaining'] as num?)?.toInt() ?? 25,
      dailyLikesUsed: (likesQuota['used'] as num?)?.toInt() ?? 0,
      likesUnlimited: likesQuota['is_unlimited'] == true,
      dailySuperLikesRemaining:
          (superLikesQuota['remaining'] as num?)?.toInt() ?? 0,
      dailyRewindsRemaining: (rewindsQuota['remaining'] as num?)?.toInt() ?? 0,
      dailyConfessionsRemaining:
          (confessionsQuota['remaining'] as num?)?.toInt() ?? 5,
      dailyRequestsRemaining:
          (requestsQuota['remaining'] as num?)?.toInt() ?? 10,
      inChatAudioMinutes: (audioQuota['limit'] as num?)?.toInt() ?? 0,
      inChatVideoMinutes: (videoQuota['limit'] as num?)?.toInt() ?? 0,
      resetsInSeconds: (json['resets_in_seconds'] as num?)?.toInt() ?? 86400,
    );
  }
}

/// Nested original confession shown inside a Tumblr-style plain repost.
class OriginalConfessionMeta {
  const OriginalConfessionMeta({
    required this.id,
    required this.text,
    this.moodTag,
    this.stylePreset,
    this.bgTheme,
    this.gender,
    this.sexuality,
    this.age,
    this.hideAge = false,
    this.createdAt,
  });

  final String id;
  final String text;
  final String? moodTag;
  final String? stylePreset;
  final String? bgTheme;
  final String? gender;
  final String? sexuality;
  final int? age;
  final bool hideAge;
  final DateTime? createdAt;

  String get anonMeta {
    final parts = <String?>[
      if (gender != null && gender!.isNotEmpty) gender!,
      if (sexuality != null && sexuality!.isNotEmpty) sexuality!,
      formatAge(age, hideAge: hideAge),
    ];
    final meta = joinVisibleProfileParts(parts);
    return meta.isEmpty ? 'Anonymous' : meta;
  }

  factory OriginalConfessionMeta.fromJson(Map<String, dynamic> json) {
    DateTime? createdAt;
    final raw = json['created_at'];
    if (raw != null) createdAt = DateTime.tryParse(raw.toString());
    return OriginalConfessionMeta(
      id: (json['id'] ?? '').toString(),
      text: (json['text'] ?? json['content'] ?? '').toString(),
      moodTag: (json['mood_tag'] ?? json['mood'])?.toString(),
      stylePreset: (json['style_preset'] ?? json['style'])?.toString(),
      bgTheme: (json['bg_theme'] ?? json['theme'])?.toString(),
      gender:
          (json['user_gender'] ??
                  (json['gender'] is Map
                      ? json['gender']['name']
                      : json['gender']))
              ?.toString(),
      sexuality:
          (json['user_sexuality'] ??
                  (json['sexuality'] is Map
                      ? json['sexuality']['name']
                      : json['sexuality']))
              ?.toString(),
      age: json['hide_age'] == true
          ? null
          : ((json['user_age'] as num?)?.toInt() ??
                (json['age'] as num?)?.toInt()),
      hideAge: json['hide_age'] == true,
      createdAt: createdAt,
    );
  }
}

class ConfessionSenderMeta {
  const ConfessionSenderMeta({
    this.gender,
    this.sexuality,
    this.age,
    this.hideAge = false,
  });

  final String? gender;
  final String? sexuality;
  final int? age;
  final bool hideAge;
}

/// Incoming anonymous note on one of the author's confessions.
class ConfessionNoteRequest {
  const ConfessionNoteRequest({
    required this.id,
    required this.senderMeta,
    required this.confessionId,
    required this.confessionText,
    required this.message,
    required this.status,
    this.createdAt,
    this.expiresAt,
    this.confessionCreatedAt,
    this.confessionExpiresAt,
    this.confessionBgTheme,
  });

  final String id;
  final ConfessionSenderMeta senderMeta;
  final String confessionId;
  final String confessionText;
  final String message;
  final String status;
  final DateTime? createdAt;
  final DateTime? expiresAt;
  final DateTime? confessionCreatedAt;
  final DateTime? confessionExpiresAt;
  final String? confessionBgTheme;

  bool get isPending => status == 'PENDING';

  bool get isAccepted => status == 'ACCEPTED';

  bool get isRejected => status == 'REJECTED';

  String? get gender => senderMeta.gender;

  String? get sexuality => senderMeta.sexuality;

  int? get age => senderMeta.age;

  String get anonMeta {
    final parts = <String?>[
      if (gender != null && gender!.isNotEmpty) gender!,
      if (sexuality != null && sexuality!.isNotEmpty) sexuality!,
      formatAge(age, hideAge: senderMeta.hideAge),
    ];
    final meta = joinVisibleProfileParts(parts);
    return meta.isEmpty ? 'Anonymous' : meta;
  }

  factory ConfessionNoteRequest.fromJson(Map<String, dynamic> json) {
    DateTime? createdAt;
    final cRaw = json['created_at'];
    if (cRaw != null) createdAt = DateTime.tryParse(cRaw.toString());

    DateTime? expiresAt;
    final eRaw = json['expires_at'];
    if (eRaw != null) expiresAt = DateTime.tryParse(eRaw.toString());

    String confessionId = '';
    String confessionText = (json['confession_text'] ?? '').toString();
    DateTime? confessionCreatedAt;
    DateTime? confessionExpiresAt;
    String? confessionBgTheme;
    final conf = json['confession'];
    if (conf is Map) {
      confessionId = (conf['id'] ?? '').toString();
      final t = conf['text']?.toString();
      if (t != null && t.isNotEmpty) confessionText = t;
      if (conf['created_at'] != null) {
        confessionCreatedAt = DateTime.tryParse(conf['created_at'].toString());
      }
      if (conf['expires_at'] != null) {
        confessionExpiresAt = DateTime.tryParse(conf['expires_at'].toString());
      }
      confessionBgTheme = (conf['bg_theme'] ?? conf['theme'])?.toString();
    } else {
      confessionId = (json['confession_id'] ?? json['confession'] ?? '')
          .toString();
    }
    confessionCreatedAt ??= json['confession_created_at'] != null
        ? DateTime.tryParse(json['confession_created_at'].toString())
        : null;
    confessionExpiresAt ??= json['confession_expires_at'] != null
        ? DateTime.tryParse(json['confession_expires_at'].toString())
        : null;
    confessionBgTheme ??= json['confession_bg_theme']?.toString();

    final senderJson = json['sender_meta'] is Map
        ? Map<String, dynamic>.from(json['sender_meta'] as Map)
        : <String, dynamic>{};
    final senderMeta = ConfessionSenderMeta(
      gender: senderJson['gender']?.toString(),
      sexuality: senderJson['sexuality']?.toString(),
      age: senderJson['hide_age'] == true
          ? null
          : (senderJson['age'] as num?)?.toInt(),
      hideAge: senderJson['hide_age'] == true,
    );

    return ConfessionNoteRequest(
      id: (json['id'] ?? '').toString(),
      senderMeta: senderMeta,
      confessionId: confessionId,
      confessionText: confessionText,
      message: (json['message'] ?? '').toString(),
      status: (json['status'] ?? 'PENDING').toString().toUpperCase(),
      createdAt: createdAt,
      expiresAt: expiresAt,
      confessionCreatedAt: confessionCreatedAt,
      confessionExpiresAt: confessionExpiresAt,
      confessionBgTheme: confessionBgTheme,
    );
  }
}

class ConfessionPost {
  const ConfessionPost({
    required this.id,
    required this.text,
    this.moodTag,
    this.stylePreset,
    this.bgTheme,
    this.relateCount = 0,
    this.commentCount = 0,
    this.repostCount = 0,
    this.createdAt,
    this.expiresAt,
    this.hasRelated = false,
    this.distanceKm,
    this.gender,
    this.sexuality,
    this.age,
    this.hideAge = false,
    this.hasRequestedChat = false,
    this.canRequestChat = false,
    this.isAuthor = false,
    this.isRepost = false,
    this.parentId,
    this.original,
    this.hasReposted = false,
    this.isDeleted = false,
    this.authorId,
  });

  final String id;
  final String text;
  final String? moodTag;
  final String? stylePreset;
  final String? bgTheme;
  final int relateCount;
  final int commentCount;
  final int repostCount;
  final DateTime? createdAt;
  final DateTime? expiresAt;
  final bool hasRelated;
  final double? distanceKm;
  final String? gender;
  final String? sexuality;
  final int? age;
  final bool hideAge;
  final bool hasRequestedChat;

  /// Mutual preferred genders — may send "message me first" note.
  final bool canRequestChat;

  /// True when current user wrote this confession (from API `is_author`).
  final bool isAuthor;

  /// Tumblr-style plain repost of another confession.
  final bool isRepost;
  final String? parentId;
  final OriginalConfessionMeta? original;

  /// Viewer already reposted this root original.
  final bool hasReposted;

  /// Soft-deleted or deactivated on the server.
  final bool isDeleted;
  final String? authorId;

  bool get isPoetry => (effectiveStylePreset).toUpperCase() == 'POETRY';

  bool get isNumbered => (effectiveStylePreset).toUpperCase() == 'NUMBERED';

  bool get isLetter => (effectiveStylePreset).toUpperCase() == 'LETTER';

  bool get isDarkSecret =>
      (effectiveStylePreset).toUpperCase() == 'DARK_SECRET';

  bool get isMidnight => (effectiveStylePreset).toUpperCase() == 'MIDNIGHT';

  String get effectiveStylePreset =>
      (isRepost &&
          original?.stylePreset != null &&
          original!.stylePreset!.isNotEmpty)
      ? original!.stylePreset!
      : (stylePreset ?? 'STANDARD');

  String get effectiveBgTheme =>
      (isRepost && original?.bgTheme != null && original!.bgTheme!.isNotEmpty)
      ? original!.bgTheme!
      : (bgTheme ?? 'OBSIDIAN');

  String get anonMeta {
    final parts = <String?>[
      if (gender != null && gender!.isNotEmpty) gender!,
      if (sexuality != null && sexuality!.isNotEmpty) sexuality!,
      formatAge(age, hideAge: hideAge),
    ];
    final meta = joinVisibleProfileParts(parts);
    return meta.isEmpty ? 'Anonymous' : meta;
  }

  static const Duration vanishAfter = Duration(hours: 24);

  /// True once the confession has passed its server `expires_at` timestamp
  /// or 24 hours from its creation time.
  bool isExpiredAt(DateTime now) {
    final nowUtc = now.toUtc();
    if (expiresAt != null) {
      return !nowUtc.isBefore(expiresAt!.toUtc());
    }
    final ts = (isRepost && original?.createdAt != null)
        ? original!.createdAt
        : createdAt;
    if (ts == null) return false;
    return nowUtc.difference(ts.toUtc()) >= vanishAfter;
  }

  bool get isExpired => isExpiredAt(DateTime.now());

  /// Body text preferred for display (nested original when present).
  String get displayText =>
      (isRepost && original != null && original!.text.isNotEmpty)
      ? original!.text
      : text;

  factory ConfessionPost.fromJson(Map<String, dynamic> json) {
    DateTime? createdAt;
    final raw = json['created_at'];
    if (raw != null) createdAt = DateTime.tryParse(raw.toString());

    DateTime? expiresAt;
    final expRaw = json['expires_at'];
    if (expRaw != null) expiresAt = DateTime.tryParse(expRaw.toString());

    final author =
        json['author_meta'] ?? json['anonymous_meta'] ?? json['user_meta'];
    String? gender;
    String? sexuality;
    int? age;
    if (author is Map) {
      gender =
          (author['gender'] is Map
                  ? author['gender']['name']
                  : author['gender'])
              ?.toString();
      sexuality =
          (author['sexuality'] is Map
                  ? author['sexuality']['name']
                  : author['sexuality'])
              ?.toString();
      age = author['hide_age'] == true
          ? null
          : (author['age'] as num?)?.toInt();
    } else {
      gender =
          (json['user_gender'] ??
                  (json['gender'] is Map
                      ? json['gender']['name']
                      : json['gender']))
              ?.toString();
      sexuality =
          (json['user_sexuality'] ??
                  (json['sexuality'] is Map
                      ? json['sexuality']['name']
                      : json['sexuality']))
              ?.toString();
      age = json['hide_age'] == true
          ? null
          : ((json['user_age'] as num?)?.toInt() ??
                (json['age'] as num?)?.toInt());
    }

    OriginalConfessionMeta? original;
    final origRaw = json['original'];
    if (origRaw is Map) {
      original = OriginalConfessionMeta.fromJson(
        Map<String, dynamic>.from(origRaw),
      );
    }

    final parentId = json['parent_id']?.toString();
    final isRepost =
        json['is_repost'] == true ||
        (parentId != null && parentId.isNotEmpty && parentId != 'null');
    final rawStatus =
        (json['confession_status'] ?? json['status'])?.toString().toLowerCase();
    final isHiddenByStatus =
        rawStatus == 'under_review' ||
        rawStatus == 'removed' ||
        rawStatus == 'deleted' ||
        rawStatus == 'hidden';
    final isHiddenForUser =
        json['hidden_for_you'] == true || json['globally_hidden'] == true;

    return ConfessionPost(
      id: (json['id'] ?? '').toString(),
      text: (json['text'] ?? json['content'] ?? '').toString(),
      moodTag: (json['mood_tag'] ?? json['mood'])?.toString(),
      stylePreset: (json['style_preset'] ?? json['style'])?.toString(),
      bgTheme: (json['bg_theme'] ?? json['theme'])?.toString(),
      relateCount:
          (json['relate_count'] as num?)?.toInt() ??
          (json['relates'] as num?)?.toInt() ??
          0,
      commentCount:
          (json['comment_count'] as num?)?.toInt() ??
          (json['whispers_count'] as num?)?.toInt() ??
          0,
      repostCount: (json['repost_count'] as num?)?.toInt() ?? 0,
      createdAt: createdAt,
      expiresAt: expiresAt,
      hasRelated: json['has_related'] == true || json['related'] == true,
      distanceKm: (json['distance_km'] as num?)?.toDouble(),
      gender: gender,
      sexuality: sexuality,
      age: age,
      hideAge: json['hide_age'] == true ||
          (author is Map && author['hide_age'] == true),
      hasRequestedChat: json['has_requested_chat'] == true,
      canRequestChat: json['can_request_chat'] == true,
      isAuthor: json['is_author'] == true || json['is_mine'] == true,
      isRepost: isRepost,
      parentId: parentId,
      original: original,
      hasReposted: json['has_reposted'] == true,
      isDeleted:
          json['is_deleted'] == true ||
          json['is_active'] == false ||
          isHiddenByStatus ||
          isHiddenForUser,
      authorId: (json['user_id'] ?? json['author_id'])?.toString(),
    );
  }

  ConfessionPost copyWith({
    String? moodTag,
    int? relateCount,
    int? repostCount,
    bool? hasRelated,
    bool? hasRequestedChat,
    bool? canRequestChat,
    bool? isAuthor,
    bool? isRepost,
    String? parentId,
    OriginalConfessionMeta? original,
    bool? hasReposted,
    String? stylePreset,
    String? bgTheme,
    bool? hideAge,
    bool? isDeleted,
  }) {
    return ConfessionPost(
      id: id,
      text: text,
      moodTag: moodTag ?? this.moodTag,
      stylePreset: stylePreset ?? this.stylePreset,
      bgTheme: bgTheme ?? this.bgTheme,
      relateCount: relateCount ?? this.relateCount,
      commentCount: commentCount,
      repostCount: repostCount ?? this.repostCount,
      createdAt: createdAt,
      expiresAt: expiresAt,
      hasRelated: hasRelated ?? this.hasRelated,
      distanceKm: distanceKm,
      gender: gender,
      sexuality: sexuality,
      age: age,
      hideAge: hideAge ?? this.hideAge,
      authorId: this.authorId,
      hasRequestedChat: hasRequestedChat ?? this.hasRequestedChat,
      canRequestChat: canRequestChat ?? this.canRequestChat,
      isAuthor: isAuthor ?? this.isAuthor,
      isRepost: isRepost ?? this.isRepost,
      parentId: parentId ?? this.parentId,
      original: original ?? this.original,
      hasReposted: hasReposted ?? this.hasReposted,
      isDeleted: isDeleted ?? this.isDeleted,
    );
  }
}

class UserProfile {
  const UserProfile({
    required this.id,
    this.username,
    this.name,
    this.firstName,
    this.bio,
    this.age,
    this.dateOfBirth,
    this.city,
    this.state,
    this.country,
    this.latitude,
    this.longitude,
    this.genderId,
    this.genderLabel,
    this.sexualityId,
    this.sexualityLabel,
    this.intentId,
    this.intentLabel,
    this.preferredGenderIds = const [],
    this.turnOnIds = const [],
    this.turnOnLabels = const [],
    this.turnOnItems = const [],
    this.languageIds = const [],
    this.languageLabels = const [],
    this.hottakes,
    this.agePreferenceMin,
    this.agePreferenceMax,
    this.distancePreferenceKm,
    this.discoveryRadiusType,
    this.isPaused = false,
    this.isHidden = false,
    this.hideAge = false,
    this.hideOnlineStatus = false,
    this.hideDistance = false,
    this.privacyPassExpiresAt,
    this.isDiscoverable = false,
    this.hasAcceptedUgcEula = false,
    this.images = const [],
    this.layoutId,
    this.bgId,
    this.bgVariantId,
    this.canSeeIncomingLikes = false,
    this.avatarUrl,
    this.photoStatus,
    this.moods = const [],
    this.isOnline = false,
    this.lastSeen,
    this.raw = const {},
  });

  final String id;
  final String? username;
  final String? name;
  final String? firstName;
  final String? bio;
  final int? age;
  final String? dateOfBirth;
  final String? city;
  final String? state;
  final String? country;
  final double? latitude;
  final double? longitude;
  final String? genderId;
  final String? genderLabel;
  final String? sexualityId;
  final String? sexualityLabel;
  final String? intentId;
  final String? intentLabel;
  final List<String> preferredGenderIds;
  final List<String> turnOnIds;
  final List<String> turnOnLabels;

  /// Stickers with optional R2 `image_url` from turn_ons_detail.
  final List<TurnOnItem> turnOnItems;
  final List<String> languageIds;
  final List<String> languageLabels;
  final dynamic hottakes;
  final int? agePreferenceMin;
  final int? agePreferenceMax;

  /// null / 0 = Anywhere (worldwide). 1–1000 = max radius in km.
  final int? distancePreferenceKm;

  /// GLOBAL | DISTANCE | CITY | STATE | COUNTRY — default GLOBAL (Anywhere).
  final String? discoveryRadiusType;
  final bool isPaused;
  final bool isHidden;
  final bool hideAge;
  final bool hideOnlineStatus;
  final bool hideDistance;
  final bool isDiscoverable;
  final bool hasAcceptedUgcEula;
  final List<ProfileImage> images;
  final String? layoutId;
  final String? bgId;
  final String? bgVariantId;
  final bool canSeeIncomingLikes;
  final DateTime? privacyPassExpiresAt;
  final String? avatarUrl;

  bool get hasActivePrivacyPass =>
      privacyPassExpiresAt != null &&
      privacyPassExpiresAt!.isAfter(DateTime.now());

  String? get privacyPassRemainingLabel {
    if (!hasActivePrivacyPass) return null;
    final diff = privacyPassExpiresAt!.difference(DateTime.now());
    if (diff.inHours >= 1) {
      final mins = diff.inMinutes % 60;
      return mins > 0 ? '${diff.inHours}h ${mins}m left' : '${diff.inHours}h left';
    }
    return '${diff.inMinutes.clamp(1, 59)}m left';
  }
  final String? photoStatus;

  /// Active mood labels (empty when TTL expired).
  final List<String> moods;
  final bool isOnline;
  final String? lastSeen;
  final Map<String, dynamic> raw;

  /// Returns list of missing mandatory fields required to appear in the Discover feed.
  List<String> get missingFields {
    final list = <String>[];
    if (username == null || username!.trim().isEmpty) {
      list.add('Username');
    }
    if ((dateOfBirth == null || dateOfBirth!.trim().isEmpty) && age == null) {
      list.add('Date of Birth / Age (18+)');
    }
    if (genderId == null || genderId!.trim().isEmpty) {
      list.add('Gender');
    }
    if (sexualityId == null || sexualityId!.trim().isEmpty) {
      list.add('Sexuality');
    }
    if (preferredGenderIds.isEmpty) {
      list.add('Preferred Genders (Looking for)');
    }
    final bioText = bio?.trim() ?? '';
    if (bioText.length < 20) {
      list.add(
        bioText.isEmpty
            ? 'Bio (at least 20 characters)'
            : 'Bio (${bioText.length}/20 chars)',
      );
    }
    if (raw['is_identity_verified'] == false) {
      list.add('Face Verification');
    }
    if (isPaused) {
      list.add('Profile is paused (unpause in Profile → Discovery Settings)');
    }
    if (isHidden) {
      list.add(
        'Profile is hidden (turn off Incognito Mode in Profile → Discovery Settings)',
      );
    }
    return list;
  }

  bool get isProfileComplete => missingFields.isEmpty;

  String get displayName => username ?? name ?? firstName ?? 'you';

  /// User's optional real name (`name` or `first_name`), never falling back to `username`.
  String? get optionalName {
    final n = name?.trim();
    if (n != null && n.isNotEmpty) return n;
    final f = firstName?.trim();
    if (f != null && f.isNotEmpty) return f;
    return null;
  }

  /// Hot takes for peer/feed-style display (max 3).
  List<HotTake> get hotTakeList {
    return FeedProfile._parseHotTakes(hottakes).take(3).toList();
  }

  /// Map to FeedProfile so peer UI can reuse feed layout pieces.
  FeedProfile toFeedProfile({
    bool? onlineOverride,
    String? lastSeenOverride,
  }) {
    final effectiveOnline = (onlineOverride ?? isOnline) && !hideOnlineStatus;
    final effectiveLastSeen = hideOnlineStatus
        ? null
        : (effectiveOnline ? 'Online' : (lastSeenOverride ?? lastSeen));
    return FeedProfile(
      id: id,
      userId: id,
      username: username,
      firstName: firstName ?? name,
      age: hideAge ? null : age,
      hideAge: hideAge,
      bio: bio,
      city: city,
      state: state,
      country: country,
      gender: genderLabel,
      sexuality: sexualityLabel,
      intent: intentLabel,
      images: images,
      avatarUrl: avatarUrl,
      photoStatus: photoStatus,
      layoutId: layoutId,
      bgId: bgId,
      bgVariantId: bgVariantId,
      isOnline: effectiveOnline,
      lastSeen: effectiveLastSeen,
      turnOns: turnOnLabels.isNotEmpty ? turnOnLabels : turnOnIds,
      turnOnItems: turnOnItems.isNotEmpty
          ? turnOnItems
          : (turnOnLabels.isNotEmpty
                ? [
                    for (var i = 0; i < turnOnLabels.length; i++)
                      TurnOnItem(
                        id: i < turnOnIds.length
                            ? turnOnIds[i]
                            : turnOnLabels[i],
                        name: turnOnLabels[i],
                      ),
                  ]
                : [for (final id in turnOnIds) TurnOnItem(id: id, name: id)]),
      languages: languageLabels.isNotEmpty ? languageLabels : languageIds,
      hotTakes: hotTakeList,
      moods: moods,
      canSeeIncomingLikes: canSeeIncomingLikes,
    );
  }

  String get locationSummary {
    final parts = <String>[
      if (city != null && city!.isNotEmpty) city!,
      if (state != null && state!.isNotEmpty) state!,
      if (country != null && country!.isNotEmpty) country!,
    ];
    if (parts.isNotEmpty) return parts.join(', ');
    if (latitude != null && longitude != null) {
      return '${latitude!.toStringAsFixed(4)}, ${longitude!.toStringAsFixed(4)}';
    }
    return '—';
  }

  /// True when user has uploaded photos. First ordered image is the main/profile pic.
  bool get hasUserPhotos {
    return images.any((i) => i.imageUrl.isNotEmpty);
  }

  /// Profile discovery: no radius cap (worldwide). Default when unset.
  bool get isDiscoveryAnywhere {
    final rad = (discoveryRadiusType ?? 'GLOBAL').toUpperCase();
    if (rad == 'GLOBAL') return true;
    final d = distancePreferenceKm;
    return d == null || d <= 0;
  }

  /// Effective max km for feed (null = unlimited Anywhere).
  int? get effectiveDistanceKm {
    if (isDiscoveryAnywhere) return null;
    final d = distancePreferenceKm;
    if (d == null || d <= 0) return null;
    return d.clamp(1, 1000);
  }

  /// UI label for profile / filters.
  String get discoveryDistanceLabel {
    if (isDiscoveryAnywhere) return 'Anywhere · Worldwide';
    final d = effectiveDistanceKm;
    if (d == null) return 'Anywhere · Worldwide';
    if (d >= 1000) return 'Up to 1000 km';
    return 'Up to $d km';
  }

  /// Profile / list display: first photo (main) else admin pool avatar.
  String? get displayImageUrl {
    // resolveMediaUrl applied at widget layer; return first non-empty URL
    if (hasUserPhotos) {
      final u = images.first.imageUrl.trim();
      if (u.isNotEmpty) return u;
    }
    if (avatarUrl != null && avatarUrl!.isNotEmpty) return avatarUrl;
    for (final img in images) {
      final u = img.imageUrl.trim();
      if (u.isNotEmpty) return u;
    }
    return null;
  }

  factory UserProfile.fromJson(Map<String, dynamic> json) {
    final images = <ProfileImage>[];
    final rawImgs = json['images'];
    if (rawImgs is List) {
      for (final i in rawImgs) {
        if (i is Map) {
          final map = Map<String, dynamic>.from(i);
          // Skip soft-deleted when API includes inactive rows
          if (map['is_active'] == false) continue;
          final img = ProfileImage.fromJson(map);
          if (img.id.isNotEmpty || img.imageUrl.isNotEmpty) {
            images.add(img);
          }
        }
      }
      images.sort((a, b) => a.order.compareTo(b.order));
    }

    final themeMap = json['theme'] is Map
        ? Map<String, dynamic>.from(json['theme'] as Map)
        : <String, dynamic>{};

    List<String> stringListForProfile(dynamic raw) {
      if (raw is! List) return const [];
      final out = <String>[];
      for (final t in raw) {
        if (t is Map) {
          final s = (t['name'] ?? t['label'] ?? t['id'] ?? '').toString();
          if (s.isNotEmpty) out.add(s);
        } else {
          final s = t.toString();
          if (s.isNotEmpty) out.add(s);
        }
      }
      return out;
    }

    String? idOf(dynamic v) {
      if (v == null) return null;
      if (v is Map) return (v['id'] ?? '').toString();
      return v.toString();
    }

    String? labelOf(dynamic v) {
      if (v == null) return null;
      final raw = v is Map
          ? (v['name'] ?? v['label'])?.toString()
          : v.toString();
      if (raw == null || raw.trim().isEmpty) return null;
      return raw;
    }

    List<String> idList(dynamic v) {
      if (v is! List) return const [];
      return v
          .map((e) => e is Map ? (e['id'] ?? '').toString() : e.toString())
          .where((s) => s.isNotEmpty)
          .toList();
    }

    List<String> labelList(dynamic v) {
      if (v is! List) return const [];
      return v
          .map(
            (e) => e is Map
                ? (e['name'] ?? e['label'] ?? '').toString()
                : e.toString(),
          )
          .where((s) => s.isNotEmpty)
          .toList();
    }

    return UserProfile(
      id: (json['id'] ?? json['user_id'] ?? '').toString(),
      username: json['username']?.toString(),
      name: json['name']?.toString(),
      firstName: json['first_name']?.toString(),
      bio: json['bio']?.toString(),
      age: _parseInt(json['age']),
      dateOfBirth: json['date_of_birth']?.toString(),
      city: json['city']?.toString(),
      state: json['state']?.toString(),
      country: json['country']?.toString(),
      // API may return lat/lon as string → never cast as num
      latitude: _parseDouble(json['latitude']),
      longitude: _parseDouble(json['longitude']),
      genderId: idOf(json['gender']),
      genderLabel: labelOf(json['gender_detail'] ?? json['gender']),
      sexualityId: idOf(json['sexuality']),
      sexualityLabel: labelOf(json['sexuality_detail'] ?? json['sexuality']),
      intentId: () {
        final rawId = idOf(json['intent'])?.trim();
        if (rawId != null && rawId.isNotEmpty) return rawId;
        final detailId = idOf(json['intent_detail'])?.trim();
        return (detailId != null && detailId.isNotEmpty) ? detailId : null;
      }(),
      intentLabel: labelOf(json['intent_detail'] ?? json['intent']),
      preferredGenderIds: idList(
        json['preferred_genders'] ?? json['preferred_genders_detail'],
      ),
      turnOnIds: idList(json['turn_ons'] ?? json['turn_ons_detail']),
      turnOnLabels: labelList(json['turn_ons_detail'] ?? json['turn_ons']),
      turnOnItems: TurnOnItem.listFrom(
        json['turn_ons_detail'] ?? json['turn_ons'],
      ),
      languageIds: idList(json['languages'] ?? json['languages_detail']),
      // Prefer display names when available; UUIDs resolved after catalog load
      languageLabels: () {
        final raw = json['languages_detail'] ?? json['languages'] ?? const [];
        final resolved = LanguageLabels.resolveAll(raw);
        if (resolved.isNotEmpty) return resolved;
        // Fallback: keep raw tokens so UI can re-resolve after catalog loads
        return stringListForProfile(raw);
      }(),
      hottakes: json['hottakes'],
      agePreferenceMin: (json['age_preference_min'] as num?)?.toInt(),
      agePreferenceMax: (json['age_preference_max'] as num?)?.toInt(),
      distancePreferenceKm: (json['distance_preference_km'] as num?)?.toInt(),
      discoveryRadiusType: json['discovery_radius_type']?.toString(),
      isPaused: json['is_paused'] == true,
      isHidden: json['is_hidden'] == true,
      hideAge: json['hide_age'] == true,
      hideOnlineStatus: json['hide_online_status'] == true,
      hideDistance: json['hide_distance'] == true,
      privacyPassExpiresAt: json['privacy_pass_expires_at'] != null
          ? DateTime.tryParse(json['privacy_pass_expires_at'].toString())
          : null,
      isDiscoverable: json['is_discoverable'] == true,
      hasAcceptedUgcEula: json['has_accepted_ugc_eula'] == true,
      images: images,
      layoutId: (json['layout_id'] ?? themeMap['layout_id'])?.toString(),
      bgId: (json['bg_id'] ?? themeMap['bg_id'])?.toString(),
      bgVariantId: (json['bg_variant_id'] ?? themeMap['bg_variant_id'])
          ?.toString(),
      canSeeIncomingLikes:
          json['can_see_incoming_likes'] == true ||
          json['can_view_likes'] == true,
      avatarUrl: () {
        final ad = json['avatar_detail'] ?? json['avatar'];
        if (ad is Map) {
          return (ad['image'] ?? ad['image_url'] ?? ad['url'])?.toString();
        }
        return json['avatar_url']?.toString();
      }(),
      photoStatus: json['photo_status']?.toString(),
      moods: () {
        if (json['has_active_mood'] == false) return const <String>[];
        return FeedProfile._moodLabels(json);
      }(),
      isOnline: json['is_online'] == true,
      lastSeen: json['last_seen']?.toString(),
      raw: Map<String, dynamic>.from(json),
    );
  }

  UserProfile copyWith({
    String? genderId,
    String? genderLabel,
    String? sexualityId,
    String? sexualityLabel,
    String? intentId,
    String? intentLabel,
    String? layoutId,
    String? bgId,
    String? bgVariantId,
    List<String>? languageIds,
    List<String>? languageLabels,
    List<ProfileImage>? images,
    String? photoStatus,
    String? avatarUrl,
    String? city,
    String? state,
    String? country,
    double? latitude,
    double? longitude,
    List<String>? moods,
    bool? isOnline,
    String? lastSeen,
    bool? isPaused,
    bool? isHidden,
    bool? hideAge,
    bool clearLayoutId = false,
    bool clearBgId = false,
    bool clearBgVariantId = false,
  }) {
    return UserProfile(
      id: id,
      username: username,
      name: name,
      firstName: firstName,
      bio: bio,
      age: age,
      dateOfBirth: dateOfBirth,
      city: city ?? this.city,
      state: state ?? this.state,
      country: country ?? this.country,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
      genderId: genderId ?? this.genderId,
      genderLabel: genderLabel ?? this.genderLabel,
      sexualityId: sexualityId ?? this.sexualityId,
      sexualityLabel: sexualityLabel ?? this.sexualityLabel,
      intentId: intentId ?? this.intentId,
      intentLabel: intentLabel ?? this.intentLabel,
      preferredGenderIds: preferredGenderIds,
      turnOnIds: turnOnIds,
      turnOnLabels: turnOnLabels,
      turnOnItems: turnOnItems,
      languageIds: languageIds ?? this.languageIds,
      languageLabels: languageLabels ?? this.languageLabels,
      hottakes: hottakes,
      agePreferenceMin: agePreferenceMin,
      agePreferenceMax: agePreferenceMax,
      distancePreferenceKm: distancePreferenceKm,
      discoveryRadiusType: discoveryRadiusType,
      isPaused: isPaused ?? this.isPaused,
      isHidden: isHidden ?? this.isHidden,
      hideAge: hideAge ?? this.hideAge,
      hideOnlineStatus: hideOnlineStatus,
      hideDistance: hideDistance,
      isDiscoverable: isDiscoverable,
      images: images ?? this.images,
      layoutId: clearLayoutId ? null : (layoutId ?? this.layoutId),
      bgId: clearBgId ? null : (bgId ?? this.bgId),
      bgVariantId: clearBgVariantId ? null : (bgVariantId ?? this.bgVariantId),
      canSeeIncomingLikes: canSeeIncomingLikes,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      photoStatus: photoStatus ?? this.photoStatus,
      moods: moods ?? this.moods,
      isOnline: isOnline ?? this.isOnline,
      lastSeen: lastSeen ?? this.lastSeen,
      raw: raw,
    );
  }
}

/// Shared display image resolver for any profile-like map from the API.
/// First ordered uploaded image wins (main profile photo); else admin avatar.
String? resolveDisplayImageUrl({
  List<dynamic>? images,
  Map<String, dynamic>? avatarDetail,
  String? avatarUrl,
  String? photoStatus,
  String? imageUrl,
}) {
  // Prefer real uploads even if photo_status is stale AVATAR
  if (images != null) {
    for (final item in images) {
      if (item is Map) {
        final u = (item['image_url'] ?? item['url'] ?? item['image'])
            ?.toString();
        if (u != null && _isLoadableMediaRef(u.trim())) return u.trim();
      }
    }
  }
  if (avatarDetail != null) {
    final u =
        (avatarDetail['image'] ??
                avatarDetail['image_url'] ??
                avatarDetail['url'])
            ?.toString();
    if (u != null && _isLoadableMediaRef(u.trim())) return u.trim();
  }
  if (avatarUrl != null && _isLoadableMediaRef(avatarUrl.trim())) {
    return avatarUrl.trim();
  }
  if (imageUrl != null && _isLoadableMediaRef(imageUrl.trim())) {
    return imageUrl.trim();
  }
  return null;
}

class IncomingLike {
  const IncomingLike({
    required this.id,
    this.username,
    this.imageUrl,
    this.age,
    this.blurred = true,
    this.canLikeBack = true,
  });

  final String id;
  final String? username;
  final String? imageUrl;
  final int? age;
  final bool blurred;

  /// Admin-permitted combos can like back to match (always true when unblurred).
  final bool canLikeBack;

  factory IncomingLike.fromJson(Map<String, dynamic> json) {
    // DiscoveryUserSerializer uses profile_card; older payloads may use profile.
    final profile =
        (json['profile_card'] is Map
            ? Map<String, dynamic>.from(json['profile_card'] as Map)
            : null) ??
        (json['profile'] is Map
            ? Map<String, dynamic>.from(json['profile'] as Map)
            : null);
    final imageUrl = resolveDisplayImageUrl(
      images: (json['images'] ?? profile?['images']) is List
          ? (json['images'] ?? profile?['images']) as List
          : null,
      avatarDetail: (json['avatar_detail'] ?? profile?['avatar_detail']) is Map
          ? Map<String, dynamic>.from(
              (json['avatar_detail'] ?? profile?['avatar_detail']) as Map,
            )
          : null,
      photoStatus: (json['photo_status'] ?? profile?['photo_status'])
          ?.toString(),
      avatarUrl: (json['avatar_url'] ?? profile?['avatar_url'])?.toString(),
      imageUrl: (json['image_url'] ?? profile?['image_url'])?.toString(),
    );
    final name =
        (json['username'] ??
                profile?['username'] ??
                json['name'] ??
                profile?['name'])
            ?.toString();
    // Trust server blurred flag; only fall back to stub detection when omitted.
    final hasBlurKey =
        json.containsKey('blurred') || json.containsKey('is_blurred');
    final explicitBlur = json['blurred'] == true || json['is_blurred'] == true;
    final looksLikeStub =
        (name == null || name.isEmpty) &&
        (imageUrl == null || imageUrl.isEmpty);
    final blurred = hasBlurKey ? explicitBlur : looksLikeStub;
    return IncomingLike(
      id:
          (json['id'] ??
                  json['user_id'] ??
                  profile?['id'] ??
                  profile?['user_id'] ??
                  '')
              .toString(),
      username: name,
      imageUrl: imageUrl,
      age: (json['age'] as num?)?.toInt() ?? (profile?['age'] as num?)?.toInt(),
      blurred: blurred,
      canLikeBack: json['can_like_back'] != false && !blurred,
    );
  }
}

/// Result of GET /interaction/received/ for Chat → Likes.
class IncomingLikesResult {
  const IncomingLikesResult({
    this.canSee = false,
    this.count = 0,
    this.isPremium = false,
    this.canViewFullProfiles = false,
    this.canLikeBack = false,
    this.users = const [],
  });

  final bool canSee;
  final int count;
  final bool isPremium;

  /// True when admin gender+sexuality matrix allows clear faces + full profile.
  final bool canViewFullProfiles;
  final bool canLikeBack;
  final List<IncomingLike> users;
}
