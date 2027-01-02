import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/bootstrap/app_preload.dart';
import '../../core/network/api_exception.dart';
import '../../core/theme/spyce_colors.dart';
import '../../core/utils/language_labels.dart';
import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import '../../shared/widgets/match_animation_overlay.dart';
import '../../shared/widgets/spyce_loaders.dart';
import '../../shared/widgets/spyce_widgets.dart';
import '../auth/auth_controller.dart';
import '../chat/chat_page.dart';
import '../premium/subscription_paywall.dart';
import 'widgets/feed_profile_card.dart';
import 'widgets/discovery_page_physics.dart';

/// Emitted whenever Profile → Discovery Settings updates age/distance prefs
/// so Discover updates its filter sheet and immediately reloads profiles.
final discoverySettingsSyncProvider = StateProvider<
    ({int minAge, int maxAge, int distanceKm, int seq})?>((ref) => null);

/// Bumped by [AppShell] when returning to Discover after 3+ minutes away
/// so the feed refreshes and resets cards back to their first page.
final discoverTabRefreshProvider = StateProvider<int>((ref) => 0);

class DiscoverPage extends ConsumerStatefulWidget {
  const DiscoverPage({super.key});

  @override
  ConsumerState<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends ConsumerState<DiscoverPage> {
  final _pageCtrl = PageController();
  final _liked = <String>{};
  final _messaged = <String>{};
  final _likedAtMs = <String, int>{};
  final _matchedUserIds = <String>{};
  final _matchedUsernames = <String>{};
  // Short-lived optimistic match cache (only prevents a brand-new match from
  // flickering back before the server commits; expires so unmatches sync cleanly).
  final _sessionMatchedIdsAtMs = <String, int>{};
  final _sessionMatchedUsernamesAtMs = <String, int>{};
  static const _sessionMatchGraceMs = 15000;

  List<FeedProfile> profiles = [];
  bool loading = true;
  bool loadingMore = false;
  int? nextCursor;
  bool hasMore = true;
  String? error;
  String? toast;
  String? locationBanner;
  bool showPaywall = false;
  SubscriptionStatus? paywallStatus;
  UserProfile? _myProfile;
  bool _isProfileIncomplete = false;
  String? _profileIncompleteMessage;
  List<String> _missingFields = [];

  /// True after we auto-relaxed filters to keep showing people.
  bool _varietyMode = false;
  bool _enteringVariety = false;

  /// One thin interstitial page (2 playful lines) before variety profiles.
  bool _showVarietyBridge = false;

  /// PageView index where the bridge sits (profiles after it are offset by 1).
  int _bridgePageIndex = 0;

  /// Human-readable label of the active intent filter (e.g. "New friends")
  /// used to strictly filter pre-bridge feed cards by dating intent.
  String _selectedIntentName = '';

  /// distance 0 = Anywhere (worldwide). 1–1000 = radius km. Default Anywhere.
  Map<String, dynamic> filters = {
    'min_age': 18,
    'max_age': 100,
    'distance': 0,
    'location_mode': 'distance',
    'currently_online': false,
  };

  @override
  void initState() {
    super.initState();
    // Ensure viewer username is available for media watermarks
    // (/users/me has no username — must load from profile).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final name = ref.read(viewerUsernameProvider);
      if (name == null || name.isEmpty) {
        ref.read(authControllerProvider.notifier).refreshViewerIdentity();
      }
    });
    unawaited(_startFeed());
  }

  /// Every full reload gets a number; answers of older reloads are ignored.
  int _loadSeq = 0;
  int _cardResetSeq = 0;
  int _thinPages = 0;
  int _warmingTries = 0;
  int _appendFailures = 0;
  Timer? _retryTimer;

  Future<void> _startFeed() async {
    await Future.wait([
      _restoreLiked(),
      _refreshMatchedUsers(pruneCurrent: false),
      // Before the first request, so the feed is loaded once and not twice.
      _seedFiltersFromProfile(),
    ]);
    if (mounted) await _load(0);
  }

  String? _normalizeUsername(String? raw) {
    if (raw == null) return null;
    final clean = raw.trim().replaceFirst(RegExp(r'^@+'), '').toLowerCase();
    return clean.isEmpty ? null : clean;
  }

  bool _isRecentSessionMatch(Map<String, int> map, String key) {
    final ts = map[key];
    if (ts == null) return false;
    if (DateTime.now().millisecondsSinceEpoch - ts > _sessionMatchGraceMs) {
      map.remove(key);
      return false;
    }
    return true;
  }

  bool _isMatchedProfile(FeedProfile p) {
    if (p.id.isNotEmpty &&
        (_matchedUserIds.contains(p.id) ||
            _isRecentSessionMatch(_sessionMatchedIdsAtMs, p.id))) {
      return true;
    }
    final uid = p.userId;
    if (uid != null &&
        uid.isNotEmpty &&
        (_matchedUserIds.contains(uid) ||
            _isRecentSessionMatch(_sessionMatchedIdsAtMs, uid))) {
      return true;
    }
    final uname = _normalizeUsername(p.username);
    if (uname != null &&
        (_matchedUsernames.contains(uname) ||
            _isRecentSessionMatch(_sessionMatchedUsernamesAtMs, uname))) {
      return true;
    }
    return false;
  }

  void _pruneMatchedProfilesFromList() {
    final filtered = profiles.where((p) => !_isMatchedProfile(p)).toList();
    if (filtered.length == profiles.length) return;
    profiles = filtered;
    if (_showVarietyBridge && _bridgePageIndex > profiles.length) {
      _bridgePageIndex = profiles.length;
    }
  }

  void _rememberMatchedProfile(FeedProfile p) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (p.id.isNotEmpty) {
      _matchedUserIds.add(p.id);
      _sessionMatchedIdsAtMs[p.id] = now;
    }
    final uid = p.userId;
    if (uid != null && uid.isNotEmpty) {
      _matchedUserIds.add(uid);
      _sessionMatchedIdsAtMs[uid] = now;
    }
    final uname = _normalizeUsername(p.username);
    if (uname != null) {
      _matchedUsernames.add(uname);
      _sessionMatchedUsernamesAtMs[uname] = now;
    }
    _pruneMatchedProfilesFromList();
  }

  void _clearUnmatchedPeer(String? userId, String? username) {
    final uid = userId?.trim();
    var messagedChanged = false;
    if (uid != null && uid.isNotEmpty) {
      _matchedUserIds.remove(uid);
      _sessionMatchedIdsAtMs.remove(uid);
      _liked.remove(uid);
      _likedAtMs.remove(uid);
      messagedChanged = _messaged.remove(uid) || messagedChanged;
      for (final p in profiles) {
        if (p.userId == uid || p.id == uid) {
          messagedChanged = _messaged.remove(p.id) || messagedChanged;
        }
      }
    }
    final uname = _normalizeUsername(username);
    if (uname != null) {
      _matchedUsernames.remove(uname);
      _sessionMatchedUsernamesAtMs.remove(uname);
      for (final p in profiles) {
        if (_normalizeUsername(p.username) == uname) {
          messagedChanged = _messaged.remove(p.id) || messagedChanged;
          if (p.userId != null) {
            messagedChanged = _messaged.remove(p.userId!) || messagedChanged;
          }
        }
      }
    }
    if (messagedChanged && mounted) {
      setState(() {});
    }
    unawaited(_persistLiked());
  }

  Future<void> _refreshMatchedUsers({bool pruneCurrent = true}) async {
    List<MatchItem>? matchesRes;
    List<ConversationItem>? convosRes;
    await Future.wait([
      ref
          .read(matchRepositoryProvider)
          .getMatches()
          .then<void>((list) {
            matchesRes = list;
          })
          .catchError((Object _) {}),
      ref
          .read(chatRepositoryProvider)
          .getConversations()
          .then<void>((list) {
            convosRes = list;
          })
          .catchError((Object _) {}),
    ]);
    if (!mounted) return;
    if (matchesRes == null && convosRes == null) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    _sessionMatchedIdsAtMs.removeWhere(
      (_, ts) => now - ts > _sessionMatchGraceMs,
    );
    _sessionMatchedUsernamesAtMs.removeWhere(
      (_, ts) => now - ts > _sessionMatchGraceMs,
    );

    final nextIds = <String>{..._sessionMatchedIdsAtMs.keys};
    final nextUsernames = <String>{..._sessionMatchedUsernamesAtMs.keys};
    for (final m in matchesRes ?? const <MatchItem>[]) {
      if (m.userId != null && m.userId!.isNotEmpty) {
        nextIds.add(m.userId!);
      }
      final u = _normalizeUsername(m.username);
      if (u != null) nextUsernames.add(u);
    }
    for (final c in convosRes ?? const <ConversationItem>[]) {
      // Once the other user leaves/unmatches, the match has ended even if the
      // remaining user hasn't left the closed chat yet — allow rediscovery.
      if (c.hasOtherUserLeft) continue;
      if (c.peerUserId != null && c.peerUserId!.isNotEmpty) {
        nextIds.add(c.peerUserId!);
      }
      final u = _normalizeUsername(c.peerUsername);
      if (u != null) nextUsernames.add(u);
    }

    final droppedIds = _matchedUserIds.difference(nextIds);
    var messagedCleared = false;
    if (droppedIds.isNotEmpty) {
      for (final uid in droppedIds) {
        messagedCleared = _messaged.remove(uid) || messagedCleared;
      }
    }
    _matchedUserIds
      ..clear()
      ..addAll(nextIds);
    _matchedUsernames
      ..clear()
      ..addAll(nextUsernames);
    if (messagedCleared && mounted) {
      setState(() {});
    }

    if (pruneCurrent) {
      final before = profiles.length;
      final remaining = profiles.where((p) => !_isMatchedProfile(p)).toList();
      if (remaining.length != before) {
        setState(() {
          profiles = remaining;
          if (_showVarietyBridge && _bridgePageIndex > profiles.length) {
            _bridgePageIndex = profiles.length;
          }
        });
      }
    }
  }

  String get _likedPrefsKey {
    final uid = ref.read(authControllerProvider).user?.id;
    return (uid != null && uid.isNotEmpty)
        ? 'spyce_liked_${uid}_v3'
        : 'spyce_liked_profile_ids_v3';
  }

  static const _likeTtl = Duration(hours: 36);
  final Set<String> _likingInProgress = {};

  Future<void> _restoreLiked() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // Legacy un-scoped device keys blocked other test accounts on same phone
      await prefs.remove('spyce_liked_profile_ids');
      await prefs.remove('spyce_liked_profile_ids_v2');
      final raw = prefs.getString(_likedPrefsKey);
      if (raw == null || raw.isEmpty || !mounted) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final cutoff = now - _likeTtl.inMilliseconds;
      final restored = <String, int>{};
      decoded.forEach((key, value) {
        final id = key.toString();
        final ts = value is int ? value : int.tryParse('$value') ?? 0;
        if (id.isNotEmpty && ts >= cutoff) restored[id] = ts;
      });
      if (!mounted) return;
      setState(() {
        _likedAtMs
          ..clear()
          ..addAll(restored);
        _liked
          ..clear()
          ..addAll(restored.keys);
      });
    } catch (_) {}
  }

  Future<void> _persistLiked() async {
    try {
      _pruneLiked();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_likedPrefsKey, jsonEncode(_likedAtMs));
    } catch (_) {}
  }

  void _pruneLiked() {
    final cutoff =
        DateTime.now().millisecondsSinceEpoch - _likeTtl.inMilliseconds;
    _likedAtMs.removeWhere((_, ts) => ts < cutoff);
    _liked
      ..clear()
      ..addAll(_likedAtMs.keys);
  }

  void _rememberLiked(FeedProfile p, {int? retryAfterSeconds}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final remainingMs = ((retryAfterSeconds ?? _likeTtl.inSeconds) * 1000)
        .clamp(0, _likeTtl.inMilliseconds)
        .toInt();
    final likedAt = now - (_likeTtl.inMilliseconds - remainingMs);
    void put(String id) {
      if (id.isEmpty) return;
      _liked.add(id);
      _likedAtMs[id] = likedAt;
    }

    put(p.id);
    final uid = p.userId ?? p.id;
    put(uid);
  }

  void _forgetLiked(FeedProfile p) {
    void drop(String? id) {
      if (id == null || id.isEmpty) return;
      _liked.remove(id);
      _likedAtMs.remove(id);
    }

    drop(p.id);
    drop(p.userId);
    final uid = p.userId ?? p.id;
    final i = profiles.indexWhere((x) => x.id == p.id || x.userId == uid);
    if (i >= 0 && profiles[i].isLiked) {
      profiles = [
        ...profiles.sublist(0, i),
        profiles[i].copyWith(isLiked: false),
        ...profiles.sublist(i + 1),
      ];
    }
  }

  /// Seed age prefs from profile only.
  /// Distance always stays **Anywhere** (0) by default on feed — user can
  /// switch to Near me / city in filters; we do not apply profile radius here.
  Future<void> _seedFiltersFromProfile() async {
    try {
      final p =
          ref.read(appPreloadProvider)?.profile ??
          await ref.read(profileRepositoryProvider).getMyProfile();
      if (!mounted) return;
      _myProfile = p;
      final minAge = p.agePreferenceMin ?? 18;
      final maxAge = p.agePreferenceMax ?? 100;
      setState(() {
        filters = {
          ...filters,
          'min_age': minAge,
          'max_age': maxAge,
          // Always Anywhere on first open / reset
          'distance': 0,
          'location_mode': 'distance',
        };
        // Clear any city region so distance mode is Anywhere worldwide
        filters.remove('city');
        filters.remove('state');
        filters.remove('country');
        filters.remove('city_lat');
        filters.remove('city_lon');
      });
    } catch (_) {
      // Keep default Anywhere
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _pageCtrl.dispose();
    super.dispose();
  }

  Future<void> _ensureLanguageCatalog() async {
    if (LanguageLabels.hasCatalog) return;
    try {
      final opts = await ref.read(optionsRepositoryProvider).languages();
      if (opts.isNotEmpty) LanguageLabels.setCatalog(opts);
    } catch (_) {
      // Feed still works; unresolved UUIDs are hidden by LanguageLabels
    }
  }

  List<FeedProfile> _withResolvedLanguages(List<FeedProfile> list) {
    return list
        .map(
          (p) => p.copyWith(languages: LanguageLabels.resolveAll(p.languages)),
        )
        .toList();
  }

  /// Build a relaxed copy of filters for variety mode without overwriting the
  /// user's saved [filters] (so reopening the Filters sheet keeps Near me/km).
  Map<String, dynamic> _relaxedFilters() {
    final relaxed = <String, dynamic>{
      ...filters,
      'distance': 0,
      'location_mode': 'distance',
      'currently_online': false,
      'include_liked': true,
      // Age range stays whatever the user set in filters
    };
    relaxed.remove('city');
    relaxed.remove('state');
    relaxed.remove('country');
    relaxed.remove('city_lat');
    relaxed.remove('city_lon');
    relaxed.remove('intent');
    return relaxed;
  }

  bool get _hasExplicitCityFilter =>
      filters['location_mode'] == 'region' &&
      (filters['city']?.toString().trim().isNotEmpty ?? false);

  /// Enter variety mode once: short 2-line bridge page, then more profiles.
  Future<void> _enterVarietyAndContinue({bool keepProfiles = true}) async {
    if (filters['currently_online'] == true) return;
    if (_hasExplicitCityFilter) return;
    if (_varietyMode || _enteringVariety) return;
    _enteringVariety = true;
    final keep = keepProfiles && profiles.isNotEmpty;
    setState(() {
      _varietyMode = true;
      _showVarietyBridge = true;
      // Bridge sits right after current last profile (or at 0 if starting fresh)
      _bridgePageIndex = keep ? profiles.length : 0;
    });
    try {
      await _load(0, append: keep);
    } finally {
      _enteringVariety = false;
    }
  }

  bool get _showEndLoader => loadingMore || _enteringVariety;

  int get _pageCount {
    var n = profiles.length;
    if (_showVarietyBridge) n += 1;
    if (_showEndLoader) n += 1;
    return n;
  }

  /// Map PageView index → profile index (null = bridge page).
  int? _profileIndexForPage(int pageIndex) {
    if (!_showVarietyBridge) return pageIndex;
    if (pageIndex == _bridgePageIndex) return null;
    if (pageIndex < _bridgePageIndex) return pageIndex;
    return pageIndex - 1;
  }

  void _ingestFeed(FeedResponse res, {required bool append}) {
    if (res.profileIncomplete) {
      _isProfileIncomplete = true;
      _profileIncompleteMessage = res.message;
      _missingFields = res.missingFields;
      loading = false;
      loadingMore = false;
      profiles = [];
      return;
    }
    _isProfileIncomplete = false;
    _missingFields = [];

    final maxDistanceKm = (_varietyMode || filters['location_mode'] == 'region')
        ? 0.0
        : ((filters['distance'] as num?)?.toDouble() ?? 0.0);
    final activeIntentId = _varietyMode
        ? ''
        : (filters['intent']?.toString().trim().toLowerCase() ?? '');
    final activeIntentName = _varietyMode
        ? ''
        : _selectedIntentName.trim().toLowerCase();
    final activeCity = _hasExplicitCityFilter
        ? (filters['city']?.toString().trim().toLowerCase() ?? '')
        : '';
    final activeState = _hasExplicitCityFilter
        ? (filters['state']?.toString().trim().toLowerCase() ?? '')
        : '';
    var resolved = _withResolvedLanguages(res.results)
        .where((p) => !_isMatchedProfile(p))
        .where(
          (p) =>
              maxDistanceKm <= 0 ||
              p.distanceKm == null ||
              p.distanceKm! <= maxDistanceKm,
        )
        .where((p) {
          if (activeCity.isEmpty) return true;
          final pc = p.city?.trim().toLowerCase() ?? '';
          if (pc != activeCity) return false;
          if (activeState.isNotEmpty) {
            final ps = p.state?.trim().toLowerCase() ?? '';
            if (ps.isNotEmpty && ps != activeState) return false;
          }
          return true;
        })
        .where((p) {
          if (activeIntentId.isEmpty && activeIntentName.isEmpty) return true;
          final pi = p.intent?.trim().toLowerCase() ?? '';
          if (pi.isEmpty) return false;
          return (activeIntentName.isNotEmpty && pi == activeIntentName) ||
              (activeIntentId.isNotEmpty && pi == activeIntentId);
        })
        .toList();
    showPaywall = false;
    _pruneLiked();
    // Server like:ts TTL is the source of truth. Do not keep a card liked
    // from stale local prefs after the 36h window.
    for (final p in resolved) {
      if (p.isLiked) {
        _rememberLiked(p);
      } else {
        _forgetLiked(p);
      }
    }
    unawaited(_persistLiked());
    if (!append) {
      profiles = resolved;
    } else {
      final existing = profiles.map((p) => p.id).toSet();
      profiles = [
        ...profiles,
        ...resolved.where((p) => !existing.contains(p.id)),
      ];
    }
    nextCursor = res.nextCursor;
    hasMore = res.nextCursor != null;
    loading = false;
    loadingMore = false;
    locationBanner = _hasExplicitCityFilter ? null : res.locationMessage;
    if (profiles.isEmpty && res.emptyReason != null) {
      error = res.emptyReason == 'warming'
          ? 'We are still looking for people for you. Try again in a moment.'
          : res.emptyReason;
    } else {
      error = null;
    }
  }

  Future<void> _load(
    int cursor, {
    bool append = false,
    bool refresh = false,
  }) async {
    _retryTimer?.cancel();
    if (!append) {
      _loadSeq++;
      _thinPages = 0;
      _appendFailures = 0;
    }
    final seq = _loadSeq;
    if (cursor == 0 &&
        !append &&
        !refresh &&
        filters['currently_online'] != true) {
      final pre = ref.read(appPreloadProvider);
      if (pre?.feed != null) {
        ref.read(appPreloadProvider.notifier).state = null;
        if (pre!.profile != null) _myProfile = pre.profile;
        setState(() => _ingestFeed(pre.feed!, append: false));
        if (!mounted) return;
        if (_isProfileIncomplete) return;
        if (profiles.isEmpty && !_varietyMode && !_enteringVariety) {
          await _enterVarietyAndContinue(keepProfiles: false);
        } else if (!hasMore &&
            profiles.isNotEmpty &&
            !_varietyMode &&
            !_enteringVariety) {
          await _enterVarietyAndContinue(keepProfiles: true);
        }
        return;
      }
    }

    if (cursor == 0 && !append) {
      setState(() {
        loading = true;
        error = null;
      });
    } else {
      setState(() => loadingMore = true);
    }

    try {
      if (!LanguageLabels.hasCatalog) {
        _ensureLanguageCatalog();
      }

      final Future<void>? matchesSync = (cursor == 0 && !append)
          ? _refreshMatchedUsers(pruneCurrent: false)
          : null;
      final activeFilters = {
        ...(_varietyMode ? _relaxedFilters() : filters),
        // Full range picked although the saved preference is narrower.
        'any_age':
            (_myProfile?.agePreferenceMin ?? 18) > 18 ||
            (_myProfile?.agePreferenceMax ?? 100) < 100,
      };
      final res = await ref
          .read(feedRepositoryProvider)
          .getFeed(
            cursor: cursor,
            refresh: refresh || (cursor == 0 && !append),
            filters: activeFilters,
          );
      if (matchesSync != null) {
        await matchesSync;
      }
      if (!mounted || seq != _loadSeq) return;

      if (res.profileIncomplete && _myProfile == null) {
        try {
          _myProfile = await ref.read(profileRepositoryProvider).getMyProfile();
        } catch (_) {}
        if (!mounted || seq != _loadSeq) return;
      }

      final countBefore = append ? profiles.length : 0;
      setState(() => _ingestFeed(res, append: append));
      if (_isProfileIncomplete) return;
      _appendFailures = 0;

      // The server is still building the list: ask again shortly.
      if (profiles.isEmpty &&
          res.emptyReason == 'warming' &&
          _warmingTries < 4) {
        _warmingTries++;
        setState(() => loading = true);
        _retryTimer = Timer(const Duration(seconds: 2), () {
          if (mounted && seq == _loadSeq) unawaited(_load(0));
        });
        return;
      }
      _warmingTries = 0;

      // If pruning matched profiles left too few cards, prefetch immediately
      // so the user doesn't hit a dead swipe at the end of a tiny batch.
      if (hasMore &&
          !loadingMore &&
          nextCursor != null &&
          profiles.length <= 3 &&
          // Pages that bring nobody new must not be fetched without end.
          (_thinPages = profiles.length > countBefore ? 0 : _thinPages + 1) <
              5) {
        unawaited(_load(nextCursor!, append: true));
        return;
      }

      // Empty under current filters → relax once and keep the feed going
      // (unless the user explicitly filtered by a city).
      if (profiles.isEmpty &&
          !_varietyMode &&
          !_enteringVariety &&
          !_hasExplicitCityFilter) {
        await _enterVarietyAndContinue(keepProfiles: false);
        return;
      }
      // Page exhausted → relax once, append more people (don't stop)
      // (unless the user explicitly filtered by a city).
      if (!hasMore &&
          profiles.isNotEmpty &&
          !_varietyMode &&
          !_enteringVariety &&
          !_hasExplicitCityFilter) {
        await _enterVarietyAndContinue(keepProfiles: true);
        return;
      }
    } on ApiException catch (e) {
      if (!mounted || seq != _loadSeq) return;
      if (append && !e.isSubscriptionRequired) {
        _onAppendFailed(cursor, seq);
      } else if (e.isSubscriptionRequired) {
        setState(() {
          showPaywall = true;
          paywallStatus = SubscriptionStatus(
            hasAccess: false,
            requiresSubscription: true,
            price: e.data?['price'] as num?,
            currency: e.data?['currency']?.toString(),
            durationDays: (e.data?['subscription_duration_days'] as num?)
                ?.toInt(),
          );
          loading = false;
          loadingMore = false;
        });
      } else {
        setState(() {
          error = e.message;
          loading = false;
          loadingMore = false;
          profiles = [];
        });
      }
    } catch (_) {
      if (!mounted || seq != _loadSeq) return;
      if (append) {
        _onAppendFailed(cursor, seq);
        return;
      }
      setState(() {
        profiles = [];
        error = 'Could not load profiles. Check your connection and refresh.';
        loading = false;
        loadingMore = false;
        hasMore = false;
      });
    } finally {
      if (mounted &&
          seq == _loadSeq &&
          !(_retryTimer?.isActive ?? false) &&
          (loading || loadingMore)) {
        setState(() {
          loading = false;
          loadingMore = false;
        });
      }
    }
  }

  /// One failed page is not the end of the feed: keep the place, try again.
  void _onAppendFailed(int cursor, int seq) {
    setState(() => loadingMore = false);
    if (_appendFailures >= 3) {
      _showToast('Could not load more people. Tap refresh to try again.');
      return;
    }
    _appendFailures++;
    _retryTimer = Timer(Duration(seconds: 3 * _appendFailures), () {
      if (mounted && seq == _loadSeq && !loadingMore) {
        unawaited(_load(cursor, append: true));
      }
    });
  }

  bool _isLiked(FeedProfile p) {
    if (p.isLiked) return true;
    final cutoff =
        DateTime.now().millisecondsSinceEpoch - _likeTtl.inMilliseconds;
    bool live(String? id) {
      if (id == null || id.isEmpty) return false;
      final ts = _likedAtMs[id];
      if (ts != null) return ts >= cutoff;
      return _liked.contains(id);
    }

    return live(p.id) || live(p.userId);
  }

  Future<void> _message(FeedProfile p) async {
    if (!p.canDirectMessage) {
      _showToast('Messaging not available for this profile');
      return;
    }
    final uid = p.userId ?? p.id;
    if (uid.isEmpty) return;

    final text = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: SpyceColors.dark800,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => _DirectMessageSheet(
        title: 'Message ${p.shortName}',
        subtitle:
            'Direct message (your gender + sexuality can reach theirs). They must accept to chat.',
      ),
    );
    if (text == null || text.isEmpty || !mounted) return;
    try {
      final res = await ref
          .read(feedRepositoryProvider)
          .startConversation(uid, text);
      if (!mounted) return;
      if (res['error'] != null) {
        _showToast(res['error']?.toString() ?? 'Could not send');
        return;
      }
      ref.read(chatListRefreshProvider.notifier).state++;
      setState(() => _messaged.add(p.userId ?? p.id));
      _showToast('Message sent to ${p.shortName}');
    } on ApiException catch (e) {
      if (mounted) _showToast(e.message);
    } catch (_) {
      if (mounted) _showToast('Could not send message');
    }
  }

  /// setState that is safe after the widget was disposed (navigated away
  /// while an async like/purchase was in flight): still applies the local
  /// mutation, but only rebuilds when mounted.
  void _safeSetState(VoidCallback fn) {
    if (mounted) {
      setState(fn);
    } else {
      fn();
    }
  }

  Future<FeedLikeFeedback?> _like(FeedProfile p) async {
    final id = p.id;
    final uid = p.userId ?? p.id;
    if (uid.isEmpty) return null;

    if (_likingInProgress.contains(uid)) return null;
    _likingInProgress.add(uid);

    _safeSetState(() {
      _rememberLiked(p);
      final i = profiles.indexWhere((x) => x.id == id || x.userId == uid);
      if (i >= 0) {
        profiles = [
          ...profiles.sublist(0, i),
          profiles[i].copyWith(isLiked: true),
          ...profiles.sublist(i + 1),
        ];
      }
    });
    unawaited(_persistLiked());

    try {
      final res = await ref.read(feedRepositoryProvider).like(uid);
      final status = res['status']?.toString() ?? '';
      final retryAfter = int.tryParse('${res['retry_after_seconds'] ?? ''}');
      if (status == 'match') {
        _safeSetState(() => _rememberMatchedProfile(p));
        if (mounted) {
          ref.read(chatListRefreshProvider.notifier).state++;
          showMatchAnimation(
            context,
            username: p.username ?? p.shortName,
            peerUserId: uid,
            peerImage: p.heroImageUrl,
            matchResponse: res,
          );
        }
        _showToast("It's a match! 💖");
        return null;
      } else if (status == 'cooldown' || status == 'already_liked') {
        _safeSetState(() => _rememberLiked(p, retryAfterSeconds: retryAfter));
        unawaited(_persistLiked());
        _showToast(
          res['message']?.toString() ?? 'Already liked ${p.shortName}',
        );
        return FeedLikeFeedback.alreadyLiked;
      } else if (status != 'liked') {
        _safeSetState(() => _forgetLiked(p));
        unawaited(_persistLiked());
        _showToast(res['message']?.toString() ?? 'Could not like. Try again.');
      } else {
        _showToast('Liked ${p.shortName}');
        return FeedLikeFeedback.liked;
      }
    } on ApiException catch (e) {
      final status = e.data?['status']?.toString() ?? '';
      final retryAfter = int.tryParse(
        '${e.data?['retry_after_seconds'] ?? ''}',
      );
      final msg = e.message.toLowerCase();
      final isCooldown =
          status == 'cooldown' ||
          status == 'already_liked' ||
          msg.contains('already liked') ||
          msg.contains('cooldown');
      if (e.isSubscriptionRequired) {
        _safeSetState(() => _forgetLiked(p));
        _safeSetState(() => showPaywall = true);
      } else if (isCooldown) {
        _safeSetState(() => _rememberLiked(p, retryAfterSeconds: retryAfter));
        unawaited(_persistLiked());
        _showToast(
          e.data?['message']?.toString() ??
              (e.message == 'Something went wrong'
                  ? 'Already liked ${p.shortName}'
                  : e.message),
        );
        return FeedLikeFeedback.alreadyLiked;
      } else {
        _safeSetState(() => _forgetLiked(p));
        unawaited(_persistLiked());
        _showToast(
          e.message == 'Something went wrong'
              ? 'Could not like. Try again.'
              : e.message,
        );
      }
    } catch (_) {
      _safeSetState(() => _forgetLiked(p));
      unawaited(_persistLiked());
      _showToast('Could not like. Try again.');
    } finally {
      _likingInProgress.remove(uid);
    }
    return null;
  }

  void _showToast(String msg) {
    _safeSetState(() => toast = msg);
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted && toast == msg) setState(() => toast = null);
    });
  }

  /// Called by the paywall after a store purchase was verified server-side.
  Future<void> _onPurchased() async {
    if (!mounted) return;
    setState(() => showPaywall = false);
    await _load(0);
  }

  void _openFilters() async {
    List<CatalogOption> intentOptions = [];
    try {
      intentOptions = await ref.read(optionsRepositoryProvider).intents();
    } catch (_) {}

    if (!mounted) return;

    // Sheet-scoped resources: cancelled / disposed when the sheet closes so a
    // pending city search can't call setModal() on a dismissed sheet.
    var sheetClosed = false;
    final sheetControllers = <TextEditingController>[];
    final sheetTimers = <Timer>[];

    showModalBottomSheet(
      context: context,
      backgroundColor: SpyceColors.dark800,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: BoxConstraints(
        minHeight: MediaQuery.of(context).size.height * 0.88,
        maxHeight: MediaQuery.of(context).size.height * 0.88,
      ),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        var minAge = ((filters['min_age'] as num?)?.toDouble() ?? 18).clamp(
          18.0,
          100.0,
        );
        var maxAge = ((filters['max_age'] as num?)?.toDouble() ?? 100).clamp(
          minAge,
          100.0,
        );
        // 0 = Anywhere; 1–1000 = radius. Default Anywhere.
        var distance = (filters['distance'] as num?)?.toDouble() ?? 0;
        var anywhere = distance <= 0;
        if (!anywhere && distance < 1) distance = 50;
        if (!anywhere) distance = distance.clamp(1.0, 1000.0);
        var online = filters['currently_online'] == true;
        var selectedCity = filters['city']?.toString() ?? '';
        var selectedState = filters['state']?.toString() ?? '';
        var selectedCountry = filters['country']?.toString() ?? '';
        double? selectedCityLat = (filters['city_lat'] as num?)?.toDouble();
        double? selectedCityLon = (filters['city_lon'] as num?)?.toDouble();
        var selectedIntent = filters['intent']?.toString() ?? '';
        var citySuggestions = <CitySuggestion>[];
        var cityLoading = false;
        var showCitySuggest = false;
        Timer? cityDebounce;
        var cityRequestId = 0;

        final cityCtrl = TextEditingController(
          text: selectedCity.isEmpty
              ? ''
              : [
                  selectedCity,
                  if (selectedState.isNotEmpty) selectedState,
                  if (selectedCountry.isNotEmpty) selectedCountry,
                ].join(', '),
        );
        sheetControllers.add(cityCtrl);

        Future<void> runCitySearch(
          String raw,
          void Function(void Function()) setModal,
        ) async {
          if (sheetClosed) return;
          final q = raw.trim();
          // If user is editing free text, strip display "City, State, Country" to first segment for API
          final queryForApi = q.contains(',') ? q.split(',').first.trim() : q;
          if (queryForApi.length < 2) {
            setModal(() {
              citySuggestions = [];
              cityLoading = false;
              showCitySuggest = false;
            });
            return;
          }
          final req = ++cityRequestId;
          setModal(() => cityLoading = true);
          try {
            final list = await ref
                .read(profileRepositoryProvider)
                .autocompleteCity(queryForApi);
            if (sheetClosed || !mounted || req != cityRequestId) return;
            setModal(() {
              citySuggestions = list;
              cityLoading = false;
              showCitySuggest = list.isNotEmpty;
            });
          } catch (_) {
            if (sheetClosed || req != cityRequestId) return;
            setModal(() {
              citySuggestions = [];
              cityLoading = false;
              showCitySuggest = false;
            });
          }
        }

        void onCityTyped(String v, void Function(void Function()) setModal) {
          // Free-type: store first token as city until user picks a suggestion
          final trimmed = v.trim();
          final freeCity = trimmed.contains(',')
              ? trimmed.split(',').first.trim()
              : trimmed;
          setModal(() {
            selectedCity = freeCity;
            // Clear structured region / coords until a suggestion is picked
            selectedState = '';
            selectedCountry = '';
            selectedCityLat = null;
            selectedCityLon = null;
          });
          cityDebounce?.cancel();
          if (freeCity.length < 2) {
            setModal(() {
              citySuggestions = [];
              showCitySuggest = false;
              cityLoading = false;
            });
            return;
          }
          cityDebounce = Timer(const Duration(milliseconds: 280), () {
            if (sheetClosed) return;
            runCitySearch(v, setModal);
          });
          sheetTimers.add(cityDebounce!);
        }

        void pickCity(
          CitySuggestion s,
          void Function(void Function()) setModal,
        ) {
          cityDebounce?.cancel();
          cityCtrl.text = s.label;
          setModal(() {
            selectedCity = s.city;
            selectedState = s.state ?? '';
            selectedCountry = s.country ?? '';
            selectedCityLat = s.lat;
            selectedCityLon = s.lon;
            citySuggestions = [];
            showCitySuggest = false;
            cityLoading = false;
            // Region search is mutually exclusive with distance radius
            anywhere = true;
            distance = 0;
          });
        }

        return StatefulBuilder(
          builder: (context, setModal) {
            final double screenMaxDist = 1000.0;
            final String distLabel = anywhere
                ? 'Distance: Anywhere · Worldwide'
                : (distance >= screenMaxDist
                      ? 'Distance: Up to 1000 km'
                      : 'Distance: Up to ${distance.round()} km');

            return Column(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                    Text(
                      'Discovery Filters',
                      style: GoogleFonts.cookie(
                        fontSize: 28,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Age Range: ${minAge.round()} – ${maxAge.round()} yrs',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        activeTickMarkColor: Colors.transparent,
                        inactiveTickMarkColor: Colors.transparent,
                      ),
                      child: RangeSlider(
                        values: RangeValues(minAge, maxAge),
                        min: 18,
                        max: 100,
                        divisions: 82,
                        labels: RangeLabels(
                          '${minAge.round()}',
                          '${maxAge.round()}',
                        ),
                        activeColor: SpyceColors.flame,
                        onChanged: (v) => setModal(() {
                          minAge = v.start;
                          maxAge = v.end;
                        }),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: SizedBox(
                        height: 18,
                        child: Stack(
                          children: [
                            for (final a in const [18, 30, 40, 50, 60, 70, 80, 90, 100])
                              Align(
                                alignment: Alignment(((a - 18) / 82) * 2 - 1, 0),
                                child: Text(
                                  '$a',
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.45),
                                    fontSize: 11,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      distLabel,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ChoiceChip(
                          label: const Text('Anywhere'),
                          avatar: Icon(
                            Icons.public,
                            size: 16,
                            color: anywhere ? Colors.white : Colors.white70,
                          ),
                          selected: anywhere,
                          showCheckmark: false,
                          selectedColor: SpyceColors.flame,
                          labelStyle: TextStyle(
                            color: anywhere ? Colors.white : Colors.white70,
                            fontWeight: FontWeight.w600,
                          ),
                          onSelected: (_) => setModal(() {
                            anywhere = true;
                            distance = 0;
                          }),
                        ),
                        ChoiceChip(
                          label: const Text('Near me'),
                          avatar: Icon(
                            Icons.near_me_outlined,
                            size: 16,
                            color: !anywhere ? Colors.white : Colors.white70,
                          ),
                          selected: !anywhere,
                          showCheckmark: false,
                          selectedColor: SpyceColors.flame,
                          labelStyle: TextStyle(
                            color: !anywhere ? Colors.white : Colors.white70,
                            fontWeight: FontWeight.w600,
                          ),
                          onSelected: (_) => setModal(() {
                            anywhere = false;
                            if (distance < 1) distance = 50;
                            // Distance mode clears city region filter
                            selectedCity = '';
                            selectedState = '';
                            selectedCountry = '';
                            selectedCityLat = null;
                            selectedCityLon = null;
                            cityCtrl.clear();
                            citySuggestions = [];
                            showCitySuggest = false;
                          }),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      anywhere
                          ? 'No distance limit — show people worldwide (default).'
                          : 'Only people within 1–1000 km of you.',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.45),
                        fontSize: 12,
                      ),
                    ),
                    if (!anywhere) ...[
                      const SizedBox(height: 8),
                      Slider(
                        value: distance.clamp(1.0, screenMaxDist),
                        min: 1,
                        max: screenMaxDist,
                        divisions: 999,
                        activeColor: SpyceColors.flame,
                        label: '${distance.round()} km',
                        onChanged: (v) => setModal(() {
                          anywhere = false;
                          distance = v;
                        }),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            '1 km',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.4),
                              fontSize: 11,
                            ),
                          ),
                          Text(
                            '1000 km',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.4),
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 10),
                    Text(
                      'Filter by City',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Type a city — pick from suggestions (city, state, country)',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.4),
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: cityCtrl,
                      style: const TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        hintText: 'Search city…',
                        hintStyle: TextStyle(
                          color: Colors.white.withValues(alpha: 0.3),
                        ),
                        filled: true,
                        fillColor: Colors.black26,
                        prefixIcon: const Icon(
                          Icons.location_city,
                          color: SpyceColors.flame,
                        ),
                        suffixIcon: cityLoading
                            ? const Padding(
                                padding: EdgeInsets.all(12),
                                child: SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: SpyceColors.flame,
                                  ),
                                ),
                              )
                            : (cityCtrl.text.isNotEmpty
                                  ? IconButton(
                                      icon: const Icon(
                                        Icons.clear,
                                        color: Colors.white54,
                                      ),
                                      onPressed: () {
                                        cityDebounce?.cancel();
                                        cityCtrl.clear();
                                        setModal(() {
                                          selectedCity = '';
                                          selectedState = '';
                                          selectedCountry = '';
                                          selectedCityLat = null;
                                          selectedCityLon = null;
                                          citySuggestions = [];
                                          showCitySuggest = false;
                                          cityLoading = false;
                                        });
                                      },
                                    )
                                  : null),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onChanged: (v) => onCityTyped(v, setModal),
                      onTap: () {
                        if (citySuggestions.isNotEmpty) {
                          setModal(() => showCitySuggest = true);
                        } else if (cityCtrl.text.trim().length >= 2) {
                          runCitySearch(cityCtrl.text, setModal);
                        }
                      },
                    ),
                    if (showCitySuggest && citySuggestions.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Container(
                        constraints: const BoxConstraints(maxHeight: 220),
                        decoration: BoxDecoration(
                          color: SpyceColors.dark900,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.08),
                          ),
                        ),
                        child: ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          itemCount: citySuggestions.length,
                          separatorBuilder: (_, __) => Divider(
                            height: 1,
                            color: Colors.white.withValues(alpha: 0.06),
                          ),
                          itemBuilder: (_, i) {
                            final s = citySuggestions[i];
                            return ListTile(
                              dense: true,
                              leading: const Icon(
                                Icons.place_outlined,
                                color: SpyceColors.flame,
                                size: 20,
                              ),
                              title: Text(
                                s.city,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14,
                                ),
                              ),
                              subtitle: Text(
                                [
                                  if (s.state != null && s.state!.isNotEmpty)
                                    s.state!,
                                  if (s.country != null &&
                                      s.country!.isNotEmpty)
                                    s.country!,
                                ].join(', '),
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.5),
                                  fontSize: 12,
                                ),
                              ),
                              trailing: s.profileCount > 0
                                  ? Text(
                                      '${s.profileCount}',
                                      style: TextStyle(
                                        color: Colors.white.withValues(
                                          alpha: 0.35,
                                        ),
                                        fontSize: 11,
                                      ),
                                    )
                                  : null,
                              onTap: () => pickCity(s, setModal),
                            );
                          },
                        ),
                      ),
                    ] else if (cityLoading) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Searching cities…',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.4),
                          fontSize: 12,
                        ),
                      ),
                    ] else if (cityCtrl.text.trim().length >= 2 &&
                        !cityLoading &&
                        citySuggestions.isEmpty &&
                        showCitySuggest == false &&
                        selectedCity.isNotEmpty &&
                        selectedState.isEmpty) ...[
                      // After a failed search we leave showCitySuggest false; optional quiet hint
                    ],
                    if (selectedCity.isNotEmpty &&
                        (selectedState.isNotEmpty ||
                            selectedCountry.isNotEmpty)) ...[
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Chip(
                          avatar: const Icon(
                            Icons.check_circle,
                            size: 16,
                            color: Colors.white,
                          ),
                          label: Text(
                            [
                              selectedCity,
                              if (selectedState.isNotEmpty) selectedState,
                              if (selectedCountry.isNotEmpty) selectedCountry,
                            ].join(', '),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                          backgroundColor: SpyceColors.flame.withValues(
                            alpha: 0.35,
                          ),
                          side: BorderSide.none,
                          deleteIcon: const Icon(
                            Icons.close,
                            size: 16,
                            color: Colors.white70,
                          ),
                          onDeleted: () {
                            cityCtrl.clear();
                            setModal(() {
                              selectedCity = '';
                              selectedState = '';
                              selectedCountry = '';
                              selectedCityLat = null;
                              selectedCityLon = null;
                            });
                          },
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    if (intentOptions.isNotEmpty) ...[
                      Text(
                        'Filter by Intent',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          ChoiceChip(
                            label: const Text('Any Intent'),
                            selected: selectedIntent.isEmpty,
                            selectedColor: SpyceColors.flame,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            visualDensity: const VisualDensity(
                              horizontal: -1,
                              vertical: -2,
                            ),
                            labelStyle: TextStyle(
                              fontSize: 13,
                              color: selectedIntent.isEmpty
                                  ? Colors.white
                                  : Colors.white70,
                            ),
                            onSelected: (_) =>
                                setModal(() => selectedIntent = ''),
                          ),
                          ...intentOptions.map((opt) {
                            final isSel =
                                selectedIntent == opt.id ||
                                selectedIntent == opt.name;
                            return ChoiceChip(
                              label: Text(opt.name),
                              selected: isSel,
                              selectedColor: SpyceColors.flame,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              visualDensity: const VisualDensity(
                                horizontal: -1,
                                vertical: -2,
                              ),
                              labelStyle: TextStyle(
                                fontSize: 13,
                                color: isSel ? Colors.white : Colors.white70,
                              ),
                              onSelected: (sel) => setModal(() {
                                selectedIntent = sel ? opt.id : '';
                              }),
                            );
                          }),
                        ],
                      ),
                      const SizedBox(height: 18),
                    ],
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      title: const Text(
                        'Currently online only',
                        style: TextStyle(color: Colors.white),
                      ),
                      value: online,
                      onChanged: (v) => setModal(() => online = v),
                    ),
                  ],
                ),
              ),
            ),
            SafeArea(
              top: false,
              bottom: true,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  12,
                  16,
                  16 + MediaQuery.of(context).viewInsets.bottom,
                ),
                child: SizedBox(
                  width: double.infinity,
                  child: SpycePrimaryButton(
                    label: 'Apply Filters',
                    onPressed: () {
                      cityDebounce?.cancel();
                      final hasRegion = selectedCity.trim().isNotEmpty;
                      Navigator.pop(context);
                      setState(() {
                        // User chose filters again — leave variety mode
                        _varietyMode = false;
                        _showVarietyBridge = false;
                        _bridgePageIndex = 0;
                        final pickedIntentOpt = intentOptions
                            .where(
                              (o) =>
                                  o.id == selectedIntent ||
                                  o.name == selectedIntent,
                            )
                            .firstOrNull;
                        _selectedIntentName = selectedIntent.isEmpty
                            ? ''
                            : (pickedIntentOpt?.name ?? selectedIntent);
                        filters = {
                          ...filters,
                          'min_age': minAge.round(),
                          'max_age': maxAge.round(),
                          // Region filter wins over distance (backend normalize)
                          'distance': hasRegion
                              ? 0
                              : (anywhere
                                    ? 0
                                    : distance.round().clamp(1, 1000)),
                          'city': selectedCity.trim(),
                          'state': selectedState.trim(),
                          'country': selectedCountry.trim(),
                          'intent': selectedIntent,
                          'currently_online': online,
                          'location_mode': hasRegion ? 'region' : 'distance',
                          'include_liked': false,
                        };
                        if (hasRegion &&
                            selectedCityLat != null &&
                            selectedCityLon != null) {
                          filters['city_lat'] = selectedCityLat;
                          filters['city_lon'] = selectedCityLon;
                        } else {
                          filters.remove('city_lat');
                          filters.remove('city_lon');
                        }
                      });
                      _load(0);
                    },
                  ),
                ),
              ),
            ),
          ],
        );
          },
        );
      },
    ).whenComplete(() {
      sheetClosed = true;
      for (final t in sheetTimers) {
        t.cancel();
      }
      sheetTimers.clear();
      // Widgets stay mounted during the close animation; dispose afterwards.
      Future<void>.delayed(const Duration(milliseconds: 500), () {
        for (final c in sheetControllers) {
          c.dispose();
        }
        sheetControllers.clear();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(discoverTabRefreshProvider, (prev, next) {
      if (prev != next && mounted) {
        setState(() {
          _varietyMode = false;
          _showVarietyBridge = false;
          _bridgePageIndex = 0;
          _cardResetSeq++;
        });
        if (_pageCtrl.hasClients) {
          _pageCtrl.jumpToPage(0);
        }
        unawaited(_load(0, refresh: true));
      }
    });
    ref.listen<int>(chatListRefreshProvider, (prev, next) {
      if (prev != next && mounted) {
        unawaited(_refreshMatchedUsers(pruneCurrent: true));
      }
    });
    ref.listen<({String? userId, String? username, int seq})?>(
      unmatchedPeerEventProvider,
      (prev, next) {
        if (next != null && next.seq != prev?.seq && mounted) {
          _clearUnmatchedPeer(next.userId, next.username);
          unawaited(_load(0, refresh: true));
        }
      },
    );
    ref.listen<({int minAge, int maxAge, int distanceKm, int seq})?>(
      discoverySettingsSyncProvider,
      (prev, next) {
        if (next == null || next.seq == prev?.seq || !mounted) return;
        setState(() {
          _varietyMode = false;
          _showVarietyBridge = false;
          _bridgePageIndex = 0;
          filters = {
            ...filters,
            'min_age': next.minAge,
            'max_age': next.maxAge,
            'distance': next.distanceKm,
            'location_mode': 'distance',
          };
          filters.remove('city');
          filters.remove('state');
          filters.remove('country');
          filters.remove('city_lat');
          filters.remove('city_lon');
        });
        unawaited(_load(0, refresh: true));
      },
    );

    if (showPaywall) {
      return SubscriptionPaywall(
        status: paywallStatus,
        onPurchased: _onPurchased,
        allowClose: false,
      );
    }

    return Stack(
      children: [
        Column(
          children: [
            SpycePageHeader(
              title: 'spyce',
              accentTitle: true,
              actions: [
                SpyceHeaderButton(
                  icon: Icons.notifications_outlined,
                  tooltip: 'Notifications',
                  onPressed: () => context.push('/app/settings/notifications'),
                ),
                const SizedBox(width: 6),
                SpyceHeaderButton(
                  icon: Icons.tune_rounded,
                  tooltip: 'Filters',
                  onPressed: _openFilters,
                ),
                const SizedBox(width: 6),
                SpyceHeaderButton(
                  icon: Icons.refresh_rounded,
                  tooltip: 'Refresh',
                  onPressed: () {
                    // Refresh = back to the user's own filters.
                    setState(() {
                      _varietyMode = false;
                      _showVarietyBridge = false;
                      _bridgePageIndex = 0;
                    });
                    _load(0);
                  },
                ),
              ],
            ),
            if (locationBanner != null &&
                locationBanner!.isNotEmpty &&
                profiles.isNotEmpty)
              Material(
                color: SpyceColors.feedFlame.withValues(alpha: 0.15),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.place_outlined,
                        color: SpyceColors.feedFlameSoft,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          locationBanner!,
                          style: const TextStyle(
                            color: SpyceColors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => setState(() => locationBanner = null),
                        icon: const Icon(
                          Icons.close,
                          size: 16,
                          color: Colors.white54,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: loading
                  ? const SpyceLoadingView(message: 'Finding your people…')
                  : (_isProfileIncomplete && profiles.isEmpty)
                  ? _ProfileIncompleteView(
                      profile: _myProfile,
                      message: _profileIncompleteMessage,
                      missingFields: _missingFields,
                      onRefresh: () {
                        setState(() {
                          _isProfileIncomplete = false;
                          loading = true;
                        });
                        unawaited(() async {
                          await _seedFiltersFromProfile();
                          if (mounted) await _load(0, refresh: true);
                        }());
                      },
                    )
                  : profiles.isEmpty && !_showVarietyBridge
                  ? _OutOfSpyceView(
                      cityName: filters['city']?.toString().trim(),
                      subtitle: error ?? locationBanner,
                      onEditFilters: _openFilters,
                      onRefresh: () {
                        setState(() {
                          _varietyMode = false;
                          _showVarietyBridge = false;
                          filters.remove('include_liked');
                        });
                        _load(0);
                      },
                    )
                  : Stack(
                      children: [
                        NotificationListener<ScrollNotification>(
                          onNotification: (n) {
                            if (n.depth == 0 &&
                                (n is ScrollStartNotification ||
                                    n is OverscrollNotification)) {
                              debugPrint(
                                '[DiscoverSwipe] ${n.runtimeType} '
                                'pixels=${n.metrics.pixels.toStringAsFixed(1)}/'
                                '${n.metrics.maxScrollExtent.toStringAsFixed(1)} '
                                'pages=$_pageCount',
                              );
                            }
                            return false;
                          },
                          child: PageView.builder(
                            controller: _pageCtrl,
                            scrollDirection: Axis.vertical,
                            // Let a deliberate short swipe move on to the next
                            // profile instead of needing to cross half the screen.
                            // Works on every page of a profile; a long page
                            // scrolls first (see FeedSwipeZones).
                            physics: const _DiscoveryPageScrollPhysics(),
                            dragStartBehavior: DragStartBehavior.down,
                            itemCount: _pageCount,
                            onPageChanged: (i) {
                              final profIdx = _profileIndexForPage(i);
                              debugPrint(
                                '[DiscoverSwipe] onPageChanged index=$i '
                                'profIdx=$profIdx/${profiles.length} '
                                'hasMore=$hasMore loadingMore=$loadingMore',
                              );
                              final nearEnd =
                                  profIdx != null &&
                                  profIdx >= profiles.length - 4;
                              if (hasMore &&
                                  !loadingMore &&
                                  nearEnd &&
                                  nextCursor != null) {
                                _load(nextCursor!, append: true);
                              } else if (!hasMore &&
                                  !_varietyMode &&
                                  !_enteringVariety &&
                                  profiles.isNotEmpty &&
                                  (profIdx == null
                                      ? false
                                      : profIdx >= profiles.length - 2)) {
                                // Near the end of filtered results → relax & keep going
                                _enterVarietyAndContinue(keepProfiles: true);
                              }
                            },
                            itemBuilder: (context, index) {
                              if (_showEndLoader && index == _pageCount - 1) {
                                return const _FeedEndLoadingPage();
                              }
                              final profIdx = _profileIndexForPage(index);
                              if (profIdx == null) {
                                return _VarietyBridgePage(
                                  onEditFilters: _openFilters,
                                  onRefresh: () {
                                    setState(() {
                                      _varietyMode = false;
                                      _showVarietyBridge = false;
                                      filters.remove('include_liked');
                                    });
                                    _load(0);
                                  },
                                );
                              }
                              if (profIdx < 0 || profIdx >= profiles.length) {
                                return const SizedBox.shrink();
                              }
                              final p = profiles[profIdx];
                              return Padding(
                                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                                child: FeedProfileCard(
                                  key: ValueKey(
                                    'feed-card-${p.id}-$_cardResetSeq',
                                  ),
                                  profile: p,
                                  liked: _isLiked(p),
                                  inProfileFeed: true,
                                  messaged:
                                      _messaged.contains(p.id) ||
                                      (p.userId != null &&
                                          _messaged.contains(p.userId)),
                                  onLike: () => _like(p),
                                  onMessage: p.canDirectMessage
                                      ? () => _message(p)
                                      : null,
                                ),
                              );
                            },
                          ),
                        ),

                      ],
                    ),
            ),
          ],
        ),
        if (toast != null)
          Positioned(
            top: 70,
            left: 0,
            right: 0,
            child: Center(child: MatchToast(message: toast!)),
          ),
      ],
    );
  }
}

/// Makes a short vertical flick enough to settle on the next discovery card.
class _DiscoveryPageScrollPhysics extends DiscoveryPageScrollPhysics {
  const _DiscoveryPageScrollPhysics({super.parent});

  @override
  _DiscoveryPageScrollPhysics applyTo(ScrollPhysics? ancestor) {
    return _DiscoveryPageScrollPhysics(parent: buildParent(ancestor));
  }

  @override
  double get minFlingVelocity => 50.0;

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    if ((velocity <= 0.0 && position.pixels <= position.minScrollExtent) ||
        (velocity >= 0.0 && position.pixels >= position.maxScrollExtent)) {
      debugPrint(
        '[DiscoverSwipe] ballistic edge vel=${velocity.toStringAsFixed(1)} '
        'pixels=${position.pixels.toStringAsFixed(1)}/'
        '${position.maxScrollExtent.toStringAsFixed(1)}',
      );
      return super.createBallisticSimulation(position, velocity);
    }

    final tolerance = toleranceFor(position);
    final page = position is PageMetrics
        ? position.page ?? position.pixels / position.viewportDimension
        : position.pixels / position.viewportDimension;
    final double targetPage;
    if (velocity < -(tolerance.velocity * 0.35)) {
      targetPage = page.floorToDouble();
    } else if (velocity > tolerance.velocity * 0.35) {
      targetPage = page.ceilToDouble();
    } else {
      targetPage = page.roundToDouble();
    }

    debugPrint(
      '[DiscoverSwipe] ballistic page=${page.toStringAsFixed(2)} '
      'vel=${velocity.toStringAsFixed(1)} -> target=$targetPage',
    );

    final target = targetPage * position.viewportDimension;
    if (target == position.pixels) return null;
    return ScrollSpringSimulation(
      spring,
      position.pixels,
      target,
      velocity,
      tolerance: tolerance,
    );
  }
}

/// Dedicated profile incomplete / paused warning.
class _ProfileIncompleteView extends ConsumerStatefulWidget {
  const _ProfileIncompleteView({
    this.profile,
    this.message,
    this.missingFields = const [],
    required this.onRefresh,
  });

  final UserProfile? profile;
  final String? message;
  final List<String> missingFields;
  final VoidCallback onRefresh;

  static String _clarifySettingsCopy(String raw) {
    return raw
        .replaceAll(
          RegExp(r'Profile is Paused \(Unpause in settings\)', caseSensitive: false),
          'Profile is paused (unpause in Settings → Account Control)',
        )
        .replaceAll(
          RegExp(r'\(Unpause in settings\)', caseSensitive: false),
          '(unpause in Settings → Account Control)',
        )
        .replaceAll(
          RegExp(r'\(unpause in Profile → Discovery Settings\)', caseSensitive: false),
          '(unpause in Settings → Account Control)',
        )
        .replaceAll(
          RegExp(r'Profile is Hidden \(Unhide in settings\)', caseSensitive: false),
          'Profile is hidden (turn off Incognito Mode in Profile → Discovery Settings)',
        )
        .replaceAll(
          RegExp(r'\(Unhide in settings\)', caseSensitive: false),
          '(turn off Incognito Mode in Profile → Discovery Settings)',
        );
  }

  @override
  ConsumerState<_ProfileIncompleteView> createState() =>
      _ProfileIncompleteViewState();
}

class _ProfileIncompleteViewState extends ConsumerState<_ProfileIncompleteView> {
  bool _resuming = false;

  Future<void> _resumeProfile() async {
    if (_resuming) return;
    setState(() => _resuming = true);
    try {
      await ref
          .read(profileRepositoryProvider)
          .updateMyProfile({'is_paused': false});
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Profile resumed! Loading your feed…')),
      );
      widget.onRefresh();
    } on ApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not resume profile. Check your connection.'),
        ),
      );
    } finally {
      if (mounted) setState(() => _resuming = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rawMissing = widget.missingFields.isNotEmpty
        ? widget.missingFields
        : (widget.profile?.missingFields.isNotEmpty == true
              ? widget.profile!.missingFields
              : [
                  'Username',
                  'Date of Birth / Age (18+)',
                  'Gender',
                  'Sexuality',
                  'Preferred Genders (Looking for)',
                  'Bio (at least 20 characters)',
                ]);
    final missing = rawMissing
        .map(_ProfileIncompleteView._clarifySettingsCopy)
        .toList();
    bool isPausedItem(String s) => s.toLowerCase().contains('paused');
    final isPaused =
        widget.profile?.isPaused == true ||
        missing.any(isPausedItem) ||
        (widget.message?.toLowerCase().contains('paused') ?? false);
    final isOnlyPaused = isPaused && missing.every(isPausedItem);

    final displayMessage = isOnlyPaused
        ? 'Your profile is paused and hidden from Discover. Resume it anytime to start matching again.'
        : (widget.message != null
              ? _ProfileIncompleteView._clarifySettingsCopy(widget.message!)
              : 'Complete your profile setup to unlock the discovery feed and start matching.');

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: SpyceColors.feedFlame.withValues(alpha: 0.15),
                shape: BoxShape.circle,
              ),
              child: Icon(
                isOnlyPaused
                    ? Icons.pause_circle_outline_rounded
                    : Icons.assignment_late_outlined,
                color: SpyceColors.feedFlameSoft,
                size: 40,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              isOnlyPaused ? 'Profile Paused' : 'Profile Incomplete',
              textAlign: TextAlign.center,
              style: GoogleFonts.cookie(
                fontSize: 28,
                fontWeight: FontWeight.w700,
                color: SpyceColors.white,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              displayMessage,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: SpyceColors.white.withValues(alpha: 0.7),
                fontSize: 14,
                height: 1.4,
              ),
            ),
            if (!isOnlyPaused) ...[
              const SizedBox(height: 24),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: SpyceColors.dark900,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.08),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Required Fields (${missing.length} missing):',
                      style: const TextStyle(
                        color: SpyceColors.feedFlameSoft,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 12),
                    for (final item in missing)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.error_outline,
                              color: SpyceColors.gold,
                              size: 18,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                item,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 28),
            if (isOnlyPaused) ...[
              SpycePrimaryButton(
                label: _resuming ? 'Resuming…' : 'Resume Profile',
                loading: _resuming,
                onPressed: _resuming ? null : _resumeProfile,
              ),
              const SizedBox(height: 10),
              TextButton(
                onPressed: () => context.push('/app/settings'),
                child: const Text(
                  'Open Settings',
                  style: TextStyle(color: SpyceColors.dark100),
                ),
              ),
            ] else ...[
              SpycePrimaryButton(
                label: 'Complete Profile',
                onPressed: () {
                  context.go('/app/profile');
                },
              ),
              if (isPaused) ...[
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => context.push('/app/settings'),
                  child: const Text(
                    'Open Settings to Resume',
                    style: TextStyle(color: SpyceColors.feedFlameSoft),
                  ),
                ),
              ],
              const SizedBox(height: 6),
              TextButton(
                onPressed: widget.onRefresh,
                child: const Text(
                  'Check Again / Refresh',
                  style: TextStyle(color: SpyceColors.dark100),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Shown as the last PageView card while more profiles are loading.
class _FeedEndLoadingPage extends StatelessWidget {
  const _FeedEndLoadingPage();

  @override
  Widget build(BuildContext context) {
    return const SpyceLoadingView(message: 'Finding more people…');
  }
}

/// Empty Discover feed state matching the "We're out of the spyce you want..."
/// design.
class _OutOfSpyceView extends StatelessWidget {
  const _OutOfSpyceView({
    this.cityName,
    this.subtitle,
    required this.onEditFilters,
    required this.onRefresh,
  });

  final String? cityName;
  final String? subtitle;
  final VoidCallback onEditFilters;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final hasCity = cityName != null && cityName!.isNotEmpty;
    final titleText = hasCity
        ? 'No one in $cityName yet'
        : 'We’re out of the\nspyce you want...';
    final bodyText =
        subtitle ??
        'Your current search has run out of faces. Expand your preferences to discover more people.';

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Column(
        children: [
          const Spacer(flex: 3),
          ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) => const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color(0xFFEB7930),
                Color(0xFFE6682B),
                Color(0xFFB1380B),
                Color(0xFF781F00),
              ],
              stops: [0.0, 0.38, 0.76, 1.0],
            ).createShader(bounds),
            child: Image.asset(
              'assets/animations/flame/f6.png',
              width: 108,
              height: 148,
              fit: BoxFit.contain,
            ),
          ),
          const SizedBox(height: 28),
          Text(
            titleText,
            textAlign: TextAlign.center,
            style: GoogleFonts.dmSans(
              color: SpyceColors.white,
              fontSize: 30,
              fontWeight: FontWeight.w500,
              height: 1.16,
              letterSpacing: -0.6,
            ),
          ),
          const SizedBox(height: 16),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: Text(
              bodyText,
              textAlign: TextAlign.center,
              style: GoogleFonts.dmSans(
                color: SpyceColors.white.withValues(alpha: 0.6),
                fontSize: 15,
                height: 1.45,
              ),
            ),
          ),
          const Spacer(flex: 4),
          Text(
            'Adjust your distance or preferences',
            textAlign: TextAlign.center,
            style: GoogleFonts.dmSans(
              color: SpyceColors.white.withValues(alpha: 0.6),
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: _OutOfSpyceButton(
                  icon: Icons.tune_rounded,
                  label: 'Edit filters',
                  onTap: onEditFilters,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _OutOfSpyceButton(
                  icon: Icons.sync_rounded,
                  label: 'Refresh profiles',
                  onTap: onRefresh,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _OutOfSpyceButton extends StatelessWidget {
  const _OutOfSpyceButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: SpyceColors.dark950,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          height: 50,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.28),
              width: 1,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 19, color: SpyceColors.white),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.dmSans(
                    color: SpyceColors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Interstitial shown when filtered profiles run out before variety profiles.
class _VarietyBridgePage extends StatelessWidget {
  const _VarietyBridgePage({
    required this.onEditFilters,
    required this.onRefresh,
  });

  final VoidCallback onEditFilters;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    return _OutOfSpyceView(
      onEditFilters: onEditFilters,
      onRefresh: onRefresh,
    );
  }
}

/// Self-contained direct-message bottom sheet that owns and safely disposes
/// its [TextEditingController] only after the close animation completes.
class _DirectMessageSheet extends StatefulWidget {
  const _DirectMessageSheet({
    required this.title,
    required this.subtitle,
  });

  final String title;
  final String subtitle;

  @override
  State<_DirectMessageSheet> createState() => _DirectMessageSheetState();
}

class _DirectMessageSheetState extends State<_DirectMessageSheet> {
  final _ctrl = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.length < 3) {
      setState(() => _error = 'Write at least 3 characters');
      return;
    }
    FocusScope.of(context).unfocus();
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        16,
        20,
        24 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.title,
            style: GoogleFonts.cookie(
              fontSize: 26,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            widget.subtitle,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.55),
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _ctrl,
            maxLines: 4,
            maxLength: 500,
            autofocus: true,
            style: const TextStyle(color: Colors.white),
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            decoration: InputDecoration(
              hintText: 'Say hi (min 3 characters)…',
              errorText: _error,
            ),
          ),
          const SizedBox(height: 12),
          SpycePrimaryButton(
            label: 'Send message',
            icon: Icons.chat_bubble_outline,
            onPressed: _submit,
          ),
        ],
      ),
    );
  }
}
