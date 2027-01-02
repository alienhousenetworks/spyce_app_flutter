import 'dart:async';
import 'dart:convert';

import '../auth/auth_controller.dart';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';

import '../../core/location/current_coords.dart';
import '../../core/network/api_exception.dart';
import '../../core/notifications/confession_notes_notifier.dart';
import '../../core/storage/chat_local_store.dart';
import '../../core/theme/spyce_colors.dart';
import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import '../../shared/widgets/spyce_loaders.dart';
import '../../shared/widgets/spyce_widgets.dart';
import '../chat/chat_page.dart';
import 'confession_compose_sheet.dart';
import 'confession_constants.dart';
import 'confession_formatter.dart';
import 'confession_notes_inbox.dart';
import 'confession_themes.dart';
import 'confession_validation.dart';

/// Bumped by [AppShell] when returning to Confessions after 3+ minutes away
/// so the screen resets to the main feed and refreshes.
final confessionsTabRefreshProvider = StateProvider<int>((ref) => 0);

/// Tumblr-style anonymous confessions.
/// - Feed: others only — like / plain repost (no quote note) / chat note
/// - Reposts show reposter strip + nested original author meta
/// - "My confessions": stats only (no self-interact)
class ConfessionsPage extends ConsumerStatefulWidget {
  const ConfessionsPage({super.key});

  @override
  ConsumerState<ConfessionsPage> createState() => _ConfessionsPageState();
}

class _ConfessionsPageState extends ConsumerState<ConfessionsPage> {
  List<ConfessionPost> feed = [];
  List<ConfessionPost> mine = [];
  bool loading = true;
  bool showMine = false;
  late final PageController _pageController = PageController();
  String? feedError;
  String? mineError;
  // Unknown until the device or the profile gives a position.
  double? lat;
  double? lon;
  bool _coordsResolved = false;

  Future<void> _resolveCoords() async {
    if (_coordsResolved || !mounted) return;
    final coords =
        await resolveCurrentCoords(ref.read(profileRepositoryProvider));
    if (coords != null) {
      lat = coords.$1;
      lon = coords.$2;
      _coordsResolved = true;
    }
  }
  int _loadSeq = 0;
  int incomingNotes = 0;
  bool _isProfilePaused = false;
  Timer? _expiryTimer;
  Set<String> _deletedIds = {};
  final Set<String> _reportingIds = {};
  final Set<String> _relatingIds = {};
  final Set<String> _repostingIds = {};

  /// Confession ids the user liked (id -> time liked), kept on the phone.
  final Map<String, int> _relatedAtMs = {};
  static const _relatedTtl = Duration(hours: 48);

  /// Confession root ids the user reposted (id -> time reposted), kept on the
  /// phone so a refresh never flips the repost button back to unreposted.
  final Map<String, int> _repostedAtMs = {};
  /// Maps confession/root id -> child repost confession id so tapping repost
  /// again can delete the user's repost on the backend.
  final Map<String, String> _repostChildIds = {};
  /// Confession root ids the user explicitly unreposted, overriding stale
  /// server `user:reposted_roots` cache across refreshes.
  final Map<String, int> _unrepostedAtMs = {};

  String get _relatedPrefsKey {
    final uid = ref.read(authControllerProvider).user?.id;
    return 'confession_related_${uid ?? 'me'}_v1';
  }

  String get _repostedPrefsKey {
    final uid = ref.read(authControllerProvider).user?.id;
    return 'confession_reposted_${uid ?? 'me'}_v1';
  }

  String get _repostChildIdsPrefsKey {
    final uid = ref.read(authControllerProvider).user?.id;
    return 'confession_repost_ids_${uid ?? 'me'}_v1';
  }

  String get _unrepostedPrefsKey {
    final uid = ref.read(authControllerProvider).user?.id;
    return 'confession_unreposted_${uid ?? 'me'}_v1';
  }

  Future<void> _restoreReposted() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cutoff =
          DateTime.now().millisecondsSinceEpoch - _relatedTtl.inMilliseconds;
      final raw = prefs.getString(_repostedPrefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          _repostedAtMs.clear();
          decoded.forEach((k, v) {
            final ts = v is num ? v.toInt() : int.tryParse('$v') ?? 0;
            if (ts >= cutoff) _repostedAtMs[k.toString()] = ts;
          });
        }
      }
      final rawUn = prefs.getString(_unrepostedPrefsKey);
      if (rawUn != null && rawUn.isNotEmpty) {
        final decodedUn = jsonDecode(rawUn);
        if (decodedUn is Map) {
          _unrepostedAtMs.clear();
          decodedUn.forEach((k, v) {
            final ts = v is num ? v.toInt() : int.tryParse('$v') ?? 0;
            if (ts >= cutoff) _unrepostedAtMs[k.toString()] = ts;
          });
        }
      }
      final rawIds = prefs.getString(_repostChildIdsPrefsKey);
      if (rawIds != null && rawIds.isNotEmpty) {
        final decodedIds = jsonDecode(rawIds);
        if (decodedIds is Map) {
          _repostChildIds.clear();
          decodedIds.forEach((k, v) {
            final id = v?.toString() ?? '';
            if (id.isNotEmpty && _repostedAtMs.containsKey(k.toString())) {
              _repostChildIds[k.toString()] = id;
            }
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _persistReposted() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_repostedPrefsKey, jsonEncode(_repostedAtMs));
      await prefs.setString(_unrepostedPrefsKey, jsonEncode(_unrepostedAtMs));
      await prefs.setString(
        _repostChildIdsPrefsKey,
        jsonEncode(_repostChildIds),
      );
    } catch (_) {}
  }

  Future<void> _restoreRelated() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_relatedPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final cutoff =
          DateTime.now().millisecondsSinceEpoch - _relatedTtl.inMilliseconds;
      _relatedAtMs.clear();
      decoded.forEach((k, v) {
        final ts = v is num ? v.toInt() : int.tryParse('$v') ?? 0;
        if (ts >= cutoff) _relatedAtMs[k.toString()] = ts;
      });
    } catch (_) {}
  }

  Future<void> _persistRelated() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_relatedPrefsKey, jsonEncode(_relatedAtMs));
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    _load();
    _expiryTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _pruneExpired(),
    );
  }

  @override
  void dispose() {
    _expiryTimer?.cancel();
    _pageController.dispose();
    super.dispose();
  }

  void _pruneExpired() {
    if (!mounted) return;
    final activeFeed = feed.where((p) => !p.isExpired).toList();
    final activeMine = mine.where((p) => !p.isExpired).toList();
    if (activeFeed.length != feed.length || activeMine.length != mine.length) {
      setState(() {
        feed = activeFeed;
        mine = activeMine;
      });
    }
  }

  Future<void> _loadIncomingCount() async {
    try {
      final n = await ref
          .read(socialRepositoryProvider)
          .countConfessionRequests();
      if (!mounted) return;
      ref.read(confessionNotesWatcherProvider).syncCount(n);
      if (mounted) setState(() => incomingNotes = n);
    } catch (_) {}
  }

  void _setShowMine(bool value) {
    if (showMine == value &&
        (!_pageController.hasClients ||
            _pageController.page?.round() == (value ? 1 : 0))) {
      return;
    }
    setState(() => showMine = value);
    final targetPage = value ? 1 : 0;
    if (_pageController.hasClients &&
        _pageController.page?.round() != targetPage) {
      _pageController.animateToPage(
        targetPage,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    }
    if (value) unawaited(_load());
  }

  void _onPageChanged(int index) {
    final nextShowMine = index == 1;
    if (showMine == nextShowMine) return;
    setState(() => showMine = nextShowMine);
    if (nextShowMine) unawaited(_load());
  }

  Future<void> _openNotesInbox() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const ConfessionNotesInboxPage()));
    if (mounted) await _loadIncomingCount();
  }

  Future<void> _loadDeletedIds() async {
    _deletedIds = await ChatLocalStore.instance.getDeletedConfessionIds();
  }

  static String _loadErrorText(Object error) =>
      error is ApiException && error.message.trim().isNotEmpty
      ? error.message
      : 'Check your connection and try again.';

  Future<void> _load() async {
    final seq = ++_loadSeq;
    setState(() => loading = feed.isEmpty && mine.isEmpty);
    await _loadDeletedIds();
    if (!mounted) return;
    await _restoreRelated();
    if (!mounted) return;
    await _restoreReposted();
    if (!mounted) return;
    await _resolveCoords();
    if (!mounted) return;
    await Future.wait([
      _loadIncomingCount(),
      _refreshProfilePaused(),
      ref
          .read(confessionNotesWatcherProvider)
          .refresh(notifyIfIncreased: false),
    ]);
    if (!mounted) return;
    final repo = ref.read(socialRepositoryProvider);
    List<ConfessionPost>? feedList;
    List<ConfessionPost>? mineList;
    String? nextFeedError;
    String? nextMineError;
    await Future.wait([
      repo
          .getFeed(lat: lat, lon: lon)
          .then<void>((l) => feedList = l)
          .catchError((Object e) {
            nextFeedError = _loadErrorText(e);
          }),
      repo.getMine().then<void>((l) => mineList = l).catchError((Object e) {
        nextMineError = _loadErrorText(e);
      }),
    ]);
    // A newer refresh is already running: its answer is the one to show.
    if (!mounted || seq != _loadSeq) return;
    try {
      final all = feedList ?? const <ConfessionPost>[];
      // One slot per root original (backend dedupes; client belt-and-suspenders)
      // Drop confessions past 24 hours / expires_at or deleted locally/remotely.
      final unique = _dedupeByRoot(all)
          .where(
            (p) =>
                !p.isExpired &&
                !p.isDeleted &&
                !_deletedIds.contains(p.id) &&
                !_deletedIds.contains(p.parentId ?? '') &&
                !_deletedIds.contains(p.original?.id ?? ''),
          )
          .toList();
      ConfessionPost reconcileRelatedCount(ConfessionPost post) {
        final isRelated =
            post.hasRelated || _relatedAtMs.containsKey(post.id);
        if (!isRelated) return post;
        return post.copyWith(
          hasRelated: true,
          relateCount: post.relateCount > 0 ? post.relateCount : 1,
        );
      }
      ConfessionPost reconcileReposted(ConfessionPost post) {
        final isUnreposted =
            _unrepostedAtMs.containsKey(post.id) ||
            (post.parentId != null &&
                post.parentId!.isNotEmpty &&
                _unrepostedAtMs.containsKey(post.parentId!)) ||
            (post.original != null &&
                post.original!.id.isNotEmpty &&
                _unrepostedAtMs.containsKey(post.original!.id));
        if (isUnreposted) {
          // If the server still reports has_reposted=true (stale cache / counter
          // not decremented on delete), subtract 1 so the count stays accurate
          // without double-decrementing once the backend updates.
          final adjustedCount = post.hasReposted && post.repostCount > 0
              ? post.repostCount - 1
              : post.repostCount;
          return post.copyWith(
            hasReposted: false,
            repostCount: adjustedCount,
          );
        }
        final isReposted =
            post.hasReposted ||
            _repostedAtMs.containsKey(post.id) ||
            (post.parentId != null &&
                post.parentId!.isNotEmpty &&
                _repostedAtMs.containsKey(post.parentId!)) ||
            (post.original != null &&
                post.original!.id.isNotEmpty &&
                _repostedAtMs.containsKey(post.original!.id));
        if (!isReposted) return post;
        return post.copyWith(
          hasReposted: true,
          repostCount: post.repostCount > 0 ? post.repostCount : 1,
        );
      }
      setState(() {
        // After a failed request the old list stays on the screen.
        if (mineList != null) {
          mine = mineList!
              .where(
                (p) =>
                    !p.isRepost &&
                    !p.isExpired &&
                    !p.isDeleted &&
                    !_deletedIds.contains(p.id),
              )
              .map((p) => p.copyWith(isAuthor: true))
              .toList();
        }
        if (feedList != null) {
          // Never show own posts in the interactive public feed
          feed = unique
              .where((p) => !p.isAuthor)
              .map(reconcileRelatedCount)
              .map(reconcileReposted)
              .toList();
        }
        feedError = nextFeedError;
        mineError = nextMineError;
        loading = false;
      });
      final failed = showMine ? nextMineError : nextFeedError;
      final hasOld = showMine ? mine.isNotEmpty : feed.isNotEmpty;
      if (failed != null && hasOld) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not refresh. $failed')));
      }
    } catch (e) {
      debugPrint('[Confessions] could not show the feed: $e');
      if (!mounted) return;
      setState(() {
        feedError = 'Something went wrong. Try again.';
        loading = false;
      });
    }
  }

  /// Collapse original + any number of reposts of the same post into one card.
  /// Prefer the original; else keep the first-seen (usually newest) repost.
  static List<ConfessionPost> _dedupeByRoot(List<ConfessionPost> posts) {
    final firstIndex = <String, int>{};
    final byRoot = <String, ConfessionPost>{};

    String rootKey(ConfessionPost p) {
      if (p.parentId != null &&
          p.parentId!.isNotEmpty &&
          p.parentId != 'null') {
        return p.parentId!;
      }
      if (p.isRepost && p.original != null && p.original!.id.isNotEmpty) {
        return p.original!.id;
      }
      return p.id;
    }

    bool isOriginal(ConfessionPost p) =>
        !p.isRepost && (p.parentId == null || p.parentId!.isEmpty);

    for (var i = 0; i < posts.length; i++) {
      final p = posts[i];
      final key = rootKey(p);
      if (key.isEmpty) continue;
      firstIndex.putIfAbsent(key, () => i);
      final existing = byRoot[key];
      if (existing == null) {
        byRoot[key] = p;
        continue;
      }
      // Prefer original over any repost
      if (!isOriginal(existing) && isOriginal(p)) {
        byRoot[key] = p;
      }
    }

    final keys = byRoot.keys.toList()
      ..sort((a, b) => firstIndex[a]!.compareTo(firstIndex[b]!));
    return [for (final k in keys) byRoot[k]!];
  }

  Future<void> _toggleRelated(ConfessionPost p) async {
    if (p.isAuthor || !_relatingIds.add(p.id)) return;
    final wasRelated = p.hasRelated || _relatedAtMs.containsKey(p.id);
    final previousRelatedAt = _relatedAtMs[p.id];
    final previousCount = p.relateCount;
    final nextRelated = !wasRelated;
    final optimisticCount = wasRelated
        ? (previousCount > 0 ? previousCount - 1 : 0)
        : previousCount + 1;

    // Update the model before awaiting the request so the heart and count
    // respond immediately. Keep Feed and Mine copies in sync by id.
    setState(() {
      if (nextRelated) {
        _relatedAtMs[p.id] = DateTime.now().millisecondsSinceEpoch;
      } else {
        _relatedAtMs.remove(p.id);
      }
      _updateConfessionLike(p.id, nextRelated, optimisticCount);
    });
    unawaited(_persistRelated());

    try {
      final repository = ref.read(socialRepositoryProvider);
      final res = wasRelated
          ? await repository.unrelate(p.id)
          : await repository.relate(p.id);
      debugPrint('[ConfessionRelate] id=${p.id} response=$res');
      if (!mounted) return;

      final rawCount = res['count'];
      final serverCount = rawCount is num
          ? rawCount.toInt()
          : int.tryParse('$rawCount');
      setState(() {
        _updateConfessionLike(
          p.id,
          nextRelated,
          serverCount ?? optimisticCount,
        );
      });
    } catch (e) {
      debugPrint('[ConfessionRelate] failed id=${p.id}: $e');
      if (!mounted) return;
      setState(() {
        if (previousRelatedAt != null) {
          _relatedAtMs[p.id] = previousRelatedAt;
        } else {
          _relatedAtMs.remove(p.id);
        }
        _updateConfessionLike(p.id, wasRelated, previousCount);
      });
      unawaited(_persistRelated());
      final msg = wasRelated
          ? 'Could not unlike. Try again.'
          : 'Could not like. Try again.';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } finally {
      _relatingIds.remove(p.id);
      if (mounted) setState(() {});
    }
  }

  void _updateConfessionLike(String id, bool isRelated, int count) {
    ConfessionPost update(ConfessionPost post) => post.id == id
        ? post.copyWith(hasRelated: isRelated, relateCount: count)
        : post;

    feed = feed.map(update).toList();
    mine = mine.map(update).toList();
  }

  Future<void> _repost(ConfessionPost p) async {
    if (p.isAuthor) return;
    if (p.hasReposted) {
      final keys = <String>[
        p.id,
        if (p.parentId != null && p.parentId!.isNotEmpty) p.parentId!,
        if (p.original != null && p.original!.id.isNotEmpty) p.original!.id,
      ];
      String? childRepostId;
      for (final k in keys) {
        final found = _repostChildIds[k];
        if (found != null && found.isNotEmpty) {
          childRepostId = found;
          break;
        }
      }
      if (!_repostingIds.add(p.id)) return;
      try {
        final repo = ref.read(socialRepositoryProvider);
        if (childRepostId == null) {
          // Reposted on another phone: the server answers with the id of the
          // repost that already exists.
          final res = await repo.repost(p.id);
          childRepostId = res['id']?.toString() ?? '';
        }
        if (childRepostId.isEmpty) {
          throw ApiException(message: 'Could not remove the repost. Try again.');
        }
        try {
          await repo.deleteConfession(childRepostId);
        } on ApiException catch (e) {
          if (e.statusCode != 404) rethrow; // 404 = already gone
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                e is ApiException
                    ? e.message
                    : 'Could not remove the repost. Try again.',
              ),
            ),
          );
        }
        return;
      } finally {
        _repostingIds.remove(p.id);
      }
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      for (final k in keys) {
        _repostedAtMs.remove(k);
        _repostChildIds.remove(k);
        _unrepostedAtMs[k] = nowMs;
      }
      unawaited(_persistReposted());
      if (mounted) {
        setState(() {
          feed = feed.map((e) {
            final sameRoot =
                e.id == p.id ||
                e.parentId == p.id ||
                (p.parentId != null &&
                    (e.id == p.parentId || e.parentId == p.parentId));
            if (!sameRoot && e.id != p.id) return e;
            final nextCount = e.repostCount > 0 ? e.repostCount - 1 : 0;
            return e.copyWith(repostCount: nextCount, hasReposted: false);
          }).toList();
        });
      }
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Repost removed')));
      }
      return;
    }
    if (!_repostingIds.add(p.id)) return;
    try {
      final res = await ref.read(socialRepositoryProvider).repost(p.id);
      final serverCount = (res['parent_repost_count'] as num?)?.toInt();
      final already = res['status'] == 'already_reposted';
      final repostChildId = res['id']?.toString() ?? '';
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      _unrepostedAtMs.remove(p.id);
      _repostedAtMs[p.id] = nowMs;
      if (repostChildId.isNotEmpty) {
        _repostChildIds[p.id] = repostChildId;
      }
      if (p.parentId != null && p.parentId!.isNotEmpty) {
        _unrepostedAtMs.remove(p.parentId!);
        _repostedAtMs[p.parentId!] = nowMs;
        if (repostChildId.isNotEmpty) {
          _repostChildIds[p.parentId!] = repostChildId;
        }
      }
      if (p.original != null && p.original!.id.isNotEmpty) {
        _unrepostedAtMs.remove(p.original!.id);
        _repostedAtMs[p.original!.id] = nowMs;
        if (repostChildId.isNotEmpty) {
          _repostChildIds[p.original!.id] = repostChildId;
        }
      }
      unawaited(_persistReposted());
      if (!mounted) return;
      setState(() {
        feed = feed.map((e) {
          final sameRoot =
              e.id == p.id ||
              e.parentId == p.id ||
              (p.parentId != null &&
                  (e.id == p.parentId || e.parentId == p.parentId));
          if (!sameRoot && e.id != p.id) return e;
          final nextCount =
              serverCount ??
              (already || e.hasReposted ? e.repostCount : e.repostCount + 1);
          return e.copyWith(repostCount: nextCount, hasReposted: true);
        }).toList();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(already ? 'Already reposted' : 'Reposted')),
      );
    } catch (e) {
      if (!mounted) return;
      final msg = e is ApiException ? e.message : 'Could not repost';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } finally {
      _repostingIds.remove(p.id);
    }
  }

  void _removeFromFeed(ConfessionPost p) {
    final hideIds = <String>{
      if (p.id.isNotEmpty) p.id,
      if (p.parentId != null && p.parentId!.isNotEmpty) p.parentId!,
      if (p.original != null && p.original!.id.isNotEmpty) p.original!.id,
    };
    setState(() {
      feed = feed
          .where(
            (x) =>
                !hideIds.contains(x.id) &&
                !hideIds.contains(x.parentId ?? '') &&
                !hideIds.contains(x.original?.id ?? ''),
          )
          .toList();
    });
  }

  /// Report a confession: user must deliberately pick a reason and confirm
  /// before calling `POST /api/v1/social/{id}/report/`.
  Future<void> _reportConfession(ConfessionPost p) async {
    if (p.isAuthor || _reportingIds.contains(p.id)) return;

    const reasons = <({String value, String label})>[
      (value: 'SPAM', label: 'Spam'),
      (value: 'HARASSMENT', label: 'Harassment'),
      (value: 'FAKE_PROFILE', label: 'Fake / misleading'),
      (value: 'INAPPROPRIATE_CONTENT', label: 'Inappropriate content'),
      (value: 'UNDERAGE_CSE', label: 'Underage sexual exploitation'),
      (value: 'OTHER', label: 'Other'),
    ];

    final draft =
        await showModalBottomSheet<({String reason, String description})>(
          context: context,
          isScrollControlled: true,
          backgroundColor: SpyceColors.dark800,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          builder: (_) => _ReportConfessionSheet(reasons: reasons),
        );

    if (draft == null || !mounted) return;
    final reason = draft.reason;
    final description = draft.description;

    final reported = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        var submitting = false;
        String? errorText;
        return StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            backgroundColor: SpyceColors.dark800,
            title: const Text('Report this confession?'),
            content: errorText == null
                ? const Text(
                    'Your report will be reviewed by our team.',
                    style: TextStyle(color: SpyceColors.dark100),
                  )
                : Text(
                    errorText!,
                    style: const TextStyle(color: Colors.redAccent),
                  ),
            actions: [
              TextButton(
                onPressed: submitting
                    ? null
                    : () => Navigator.pop(dialogContext, false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: submitting
                    ? null
                    : () async {
                        setDialogState(() {
                          submitting = true;
                          errorText = null;
                        });
                        if (!_reportingIds.add(p.id)) {
                          setDialogState(() => submitting = false);
                          return;
                        }
                        if (mounted) setState(() {});
                        debugPrint(
                          '[ConfessionReport] Submitting report id=${p.id} reason=$reason',
                        );
                        try {
                          final response = await ref
                              .read(socialRepositoryProvider)
                              .reportConfession(
                                p.id,
                                reason: reason,
                                description: description,
                              );
                          debugPrint(
                            '[ConfessionReport] Success id=${p.id} response=$response',
                          );
                          if (dialogContext.mounted) {
                            Navigator.pop(dialogContext, true);
                          }
                        } on ApiException catch (e) {
                          final code = (e.code ?? e.data?['code'] ?? '')
                              .toString()
                              .toLowerCase();
                          final status = (e.data?['status'] ?? '')
                              .toString()
                              .toLowerCase();
                          if (code == 'already_reported' ||
                              status == 'already_reported') {
                            if (dialogContext.mounted) {
                              Navigator.pop(dialogContext, true);
                            }
                          } else if (dialogContext.mounted) {
                            setDialogState(() {
                              submitting = false;
                              errorText = 'Could not report. Try again.';
                            });
                          }
                        } catch (e) {
                          debugPrint(
                            '[ConfessionReport] Unexpected error id=${p.id}: $e',
                          );
                          if (dialogContext.mounted) {
                            setDialogState(() {
                              submitting = false;
                              errorText = 'Could not report. Try again.';
                            });
                          }
                        } finally {
                          _reportingIds.remove(p.id);
                          if (mounted) setState(() {});
                        }
                      },
                child: submitting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text(
                        'Report',
                        style: TextStyle(color: Colors.redAccent),
                      ),
              ),
            ],
          ),
        );
      },
    );
    if (reported == true && mounted) {
      _removeFromFeed(p);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Reported. We'll review it.")),
      );
    }
  }

  Future<void> _deleteConfession(ConfessionPost p) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: SpyceColors.dark800,
        title: const Text('Delete confession?'),
        content: const Text(
          'This will permanently remove your confession.',
          style: TextStyle(color: SpyceColors.dark100),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'Delete',
              style: TextStyle(color: Colors.redAccent),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    Future<void> markDeletedLocally() async {
      final idsToDelete = <String>[
        if (p.id.isNotEmpty) p.id,
        if (p.parentId != null && p.parentId!.isNotEmpty) p.parentId!,
        if (p.original != null && p.original!.id.isNotEmpty) p.original!.id,
      ];
      _deletedIds.addAll(idsToDelete);
      await ChatLocalStore.instance.markConfessionDeleted(
        confessionIds: idsToDelete,
        confessionText: p.displayText,
      );
      ref.read(confessionDeletedRefreshProvider.notifier).state++;
      if (!mounted) return;
      setState(() {
        mine = mine
            .where(
              (x) =>
                  x.id != p.id && x.parentId != p.id && x.original?.id != p.id,
            )
            .toList();
        feed = feed
            .where(
              (x) =>
                  x.id != p.id && x.parentId != p.id && x.original?.id != p.id,
            )
            .toList();
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Confession deleted')));
    }

    try {
      await ref.read(socialRepositoryProvider).deleteConfession(p.id);
      await markDeletedLocally();
    } on ApiException catch (e) {
      if (e.statusCode == 404) {
        // Already deleted on the backend (stale feed cache returned it).
        await markDeletedLocally();
        return;
      }
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not delete confession. Try again.'),
        ),
      );
    }
  }

  Future<bool> _refreshProfilePaused() async {
    try {
      final me = await ref.read(profileRepositoryProvider).getMyProfile();
      _isProfilePaused = me.isPaused;
      return me.isPaused;
    } catch (_) {
      return _isProfilePaused;
    }
  }

  Future<bool> _blockIfPaused(String action) async {
    final paused = await _refreshProfilePaused();
    if (!paused || !mounted) return paused;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            'Your profile is paused. Resume it in Settings → Account Control to $action.',
          ),
        ),
      );
    return true;
  }

  Future<void> _sendNote(ConfessionPost p) async {
    if (p.isAuthor) return;
    if (await _blockIfPaused('send a note')) return;
    if (!mounted) return;
    if (p.hasRequestedChat) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('You already sent a note')));
      return;
    }
    if (!p.canRequestChat) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Notes only when you both prefer each other\'s gender'),
        ),
      );
      return;
    }
    final noteText = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: SpyceColors.dark800,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => const _SendConfessionNoteSheet(),
    );
    if (noteText == null || noteText.isEmpty || !mounted) return;
    try {
      final myId = ref.read(authControllerProvider).user?.id;
      if (kDebugMode) {
        final authorId = p.isRepost
            ? 'not_in_nested_original_payload'
            : (p.authorId ?? 'not_in_payload');
        debugPrint(
          '[ConfessionReply][SEND] confession_id=${p.id} '
          'confession_author_id=$authorId '
          'selected_record_author_id=${p.authorId ?? 'not_in_payload'} '
          'sender_id=${myId ?? 'unknown'} recipient_id_sent=<none> '
          'is_repost=${p.isRepost} '
          'displayed_original_id=${p.original?.id ?? 'none'}',
        );
      }
      final res = await ref
          .read(socialRepositoryProvider)
          .chatRequest(p.id, noteText);
      final convId = res['conversation_id']?.toString();
      final serverMsg = res['message']?.toString().trim();
      await ChatLocalStore.instance.saveConfessionNoteContext(
        conversationId: convId,
        noteText: noteText,
        fromMe: true,
        ownerId: myId,
        context: ConfessionReplyContext(
          confessionId: p.id,
          confessionText: p.displayText,
          confessionCreatedAt: p.createdAt,
          confessionExpiresAt: p.expiresAt,
          bgTheme: p.effectiveBgTheme,
        ),
      );
      if (convId != null && convId.isNotEmpty) {
        ref.read(chatListRefreshProvider.notifier).state++;
      }
      if (!mounted) return;
      setState(() {
        feed = feed
            .map(
              (e) => e.id == p.id
                  ? e.copyWith(hasRequestedChat: true, canRequestChat: false)
                  : e,
            )
            .toList();
      });
      final confirmation = (serverMsg != null && serverMsg.isNotEmpty)
          ? serverMsg
          : (convId != null && convId.isNotEmpty)
          ? 'Note sent to your chat!'
          : 'Note sent — waiting for their accept';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(confirmation)));
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not send note. Try again.')),
        );
      }
    }
  }

  Future<bool> _promptUgcEulaAcceptance() async {
    final accepted = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: SpyceColors.dark900,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: SpyceColors.dark500,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    const Icon(
                      Icons.security,
                      color: SpyceColors.pink,
                      size: 24,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      'Community Safety & Terms',
                      style: GoogleFonts.cookie(
                        fontSize: 24,
                        fontWeight: FontWeight.w700,
                        color: SpyceColors.white,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                const Text(
                  'To post confessions on SPYCE, you must agree to our Safety Guidelines:\n'
                  '• No harassment, bullying, or hate speech.\n'
                  '• No explicit non-consensual content or personal contact details.\n'
                  '• Violations result in immediate content removal and account bans.',
                  style: TextStyle(
                    color: SpyceColors.dark100,
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 20),
                SpycePrimaryButton(
                  label: 'I Agree & Continue',
                  onPressed: () => Navigator.of(ctx).pop(true),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text(
                    'Cancel',
                    style: TextStyle(color: SpyceColors.dark200),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    return accepted == true;
  }

  Future<void> _compose() async {
    if (await _blockIfPaused('post a confession')) return;
    if (!mounted) return;
    await ConfessionComposeSheet.show(context, onSubmit: _submitComposedConfession);
  }

  Future<bool> _submitComposedConfession(ConfessionComposeResult result) async {
    if (await _blockIfPaused('post a confession')) return false;
    await _resolveCoords();
    if (!mounted) return false;
    try {
      final created = await ref
          .read(socialRepositoryProvider)
          .post(
            text: result.text,
            moodTag: result.moodTag,
            stylePreset: result.stylePreset,
            bgTheme: result.bgTheme,
            lat: lat,
            lon: lon,
          );
      if (!mounted) return false;
      setState(() {
        mine = [
          created.copyWith(
            isAuthor: true,
            moodTag: created.moodTag ?? result.moodTag,
          ),
          ...mine,
        ];
        showMine = true;
      });
      if (_pageController.hasClients) {
        _pageController.jumpToPage(1);
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Confession posted successfully!'),
          backgroundColor: SpyceColors.teal,
        ),
      );
      return true;
    } on ApiException catch (e) {
      if (!mounted) return false;
      // Only the explicit EULA code — other 403s (banned, restricted, rate
      // limited) must surface their own message instead of the EULA prompt.
      if (e.code == 'ugc_eula_required') {
        final accepted = await _promptUgcEulaAcceptance();
        if (!accepted || !mounted) return false;
        final repo = ref.read(socialRepositoryProvider);
        await repo.acceptUgcEula();
        final created = await repo.post(
          text: result.text,
          moodTag: result.moodTag,
          stylePreset: result.stylePreset,
          bgTheme: result.bgTheme,
          lat: lat,
          lon: lon,
          acceptUgcEula: true,
        );
        if (!mounted) return false;
        setState(() {
          mine = [
            created.copyWith(
              isAuthor: true,
              moodTag: created.moodTag ?? result.moodTag,
            ),
            ...mine,
          ];
          showMine = true;
        });
        if (_pageController.hasClients) {
          _pageController.jumpToPage(1);
        }
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Confession posted successfully!'),
            backgroundColor: SpyceColors.teal,
          ),
        );
        return true;
      }
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(confessionsTabRefreshProvider, (prev, next) {
      if (prev != next && mounted) {
        if (showMine) {
          setState(() => showMine = false);
        }
        if (_pageController.hasClients) {
          _pageController.jumpToPage(0);
        }
        unawaited(_load());
        unawaited(_loadIncomingCount());
      }
    });
    return Scaffold(
      backgroundColor: SpyceColors.dark950,
      body: Stack(
        children: [
          Column(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SpycePageHeader(
                    title: 'Confessions',
                    actions: [
                      SpyceHeaderButton(
                        icon: Icons.refresh_rounded,
                        tooltip: 'Refresh',
                        onPressed: _load,
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: _FeedMineToggle(
                      showMine: showMine,
                      onChanged: _setShowMine,
                    ),
                  ),
                ],
              ),

              Expanded(
                child: loading
                    ? const SpyceConfessionLoader()
                    : PageView(
                        controller: _pageController,
                        onPageChanged: _onPageChanged,
                        children: [
                          RefreshIndicator(
                            color: SpyceColors.pink,
                            onRefresh: _load,
                            child: _FeedList(
                              posts: feed,
                              error: feedError,
                              onRetry: _load,
                              reportingIds: _reportingIds,
                              relatingIds: _relatingIds,
                              onRelate: _toggleRelated,
                              onRepost: _repost,
                              onNote: _sendNote,
                              onReport: _reportConfession,
                            ),
                          ),
                          RefreshIndicator(
                            color: SpyceColors.pink,
                            onRefresh: _load,
                            child: _MyConfessionsList(
                              posts: mine,
                              error: mineError,
                              onRetry: _load,
                              onDelete: _deleteConfession,
                            ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
          // Inbox notes (above pen) + compose pen (pen only on feed)
          Positioned(
            right: 18,
            bottom: 18,
            child: SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  // Incoming notes badge — small mail over the pen
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: _openNotesInbox,
                      customBorder: const CircleBorder(),
                      child: Ink(
                        width: 56,
                        height: 56,
                        decoration: BoxDecoration(
                          color: SpyceColors.dark800,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: SpyceColors.teal.withValues(alpha: 0.5),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.35),
                              blurRadius: 10,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Stack(
                          clipBehavior: Clip.none,
                          alignment: Alignment.center,
                          children: [
                            const Icon(
                              Icons.mail_outline_rounded,
                              color: SpyceColors.teal,
                              size: 24,
                            ),
                            if (ref.watch(
                                      incomingConfessionNotesCountProvider,
                                    ) >
                                    0 ||
                                incomingNotes > 0)
                              Positioned(
                                right: 4,
                                top: 4,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: SpyceColors.pink,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: SpyceColors.dark950,
                                      width: 1.5,
                                    ),
                                  ),
                                  child: Builder(
                                    builder: (_) {
                                      final count = ref.watch(
                                        incomingConfessionNotesCountProvider,
                                      );
                                      final shown = count > 0
                                          ? count
                                          : incomingNotes;
                                      return Text(
                                        shown > 99 ? '99+' : '$shown',
                                        style: const TextStyle(
                                          color: SpyceColors.white,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w800,
                                          height: 1.2,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  FloatingActionButton(
                    onPressed: _compose,
                    backgroundColor: SpyceColors.pink,
                    child: const Icon(Icons.edit, color: SpyceColors.white),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FeedMineToggle extends StatelessWidget {
  const _FeedMineToggle({required this.showMine, required this.onChanged});

  final bool showMine;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: SpyceColors.dark800,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: SpyceColors.dark600),
      ),
      child: Row(
        children: [
          Expanded(child: _pill('Feed', !showMine, () => onChanged(false))),
          Expanded(child: _pill('Mine', showMine, () => onChanged(true))),
        ],
      ),
    );
  }

  Widget _pill(String label, bool on, VoidCallback tap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: tap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: on ? SpyceColors.pink : Colors.transparent,
          borderRadius: BorderRadius.circular(24),
        ),
        child: Text(
          label,
          style: GoogleFonts.dmSans(
            color: on ? SpyceColors.white : SpyceColors.dark100,
            fontWeight: on ? FontWeight.w700 : FontWeight.w500,
            fontSize: 15,
          ),
        ),
      ),
    );
  }
}

// ── Public feed (no own posts, full interactions) ────────────

/// Shown instead of "nothing here" when the server could not be reached.
class _LoadFailedList extends StatelessWidget {
  const _LoadFailedList({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        const SizedBox(height: 80),
        EmptyState(
          icon: Icons.cloud_off_outlined,
          title: 'Could not load',
          subtitle: message,
          action: TextButton(
            onPressed: onRetry,
            child: const Text('Try again'),
          ),
        ),
      ],
    );
  }
}

class _FeedList extends StatelessWidget {
  const _FeedList({
    required this.posts,
    required this.error,
    required this.onRetry,
    required this.reportingIds,
    required this.relatingIds,
    required this.onRelate,
    required this.onRepost,
    required this.onNote,
    required this.onReport,
  });

  final List<ConfessionPost> posts;
  final String? error;
  final VoidCallback onRetry;
  final Set<String> reportingIds;
  final Set<String> relatingIds;
  final void Function(ConfessionPost) onRelate;
  final void Function(ConfessionPost) onRepost;
  final void Function(ConfessionPost) onNote;
  final void Function(ConfessionPost) onReport;

  @override
  Widget build(BuildContext context) {
    if (posts.isEmpty && error != null) {
      return _LoadFailedList(message: error!, onRetry: onRetry);
    }
    if (posts.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: const [
          SizedBox(height: 80),
          EmptyState(
            icon: Icons.nightlight_outlined,
            title: 'Quiet feed',
            subtitle: 'No confessions nearby. Write one with the pen.',
          ),
        ],
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 100),
      itemCount: posts.length,
      itemBuilder: (context, i) {
        final p = posts[i];
        final when = p.createdAt != null
            ? DateFormat.MMMd().add_jm().format(p.createdAt!.toLocal())
            : '';
        final isRepost = p.isRepost;
        final original = p.original;
        final headerGender = isRepost && original != null
            ? original.gender
            : p.gender;
        final headerMeta = isRepost && original != null
            ? original.anonMeta
            : p.anonMeta;
        final avatarLetter =
            (headerGender?.isNotEmpty == true ? headerGender![0] : '?')
                .toUpperCase();

        final theme = ConfessionThemeConfig.obsidian;
        final styleType = ConfessionStyleTypeExt.fromCode(
          p.effectiveStylePreset,
        );
        final mood = isRepost && original != null
            ? original.moodTag
            : p.moodTag;

        return Container(
          key: ValueKey('confession-${p.id}'),
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          decoration: BoxDecoration(
            gradient: theme.gradient,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: theme.borderColor, width: 1.0),
            boxShadow: [
              BoxShadow(
                color: theme.glowColor,
                blurRadius: 12,
                spreadRadius: 0.5,
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Tumblr-style strip: who reposted
              if (isRepost) ...[
                Row(
                  children: [
                    Icon(
                      Icons.repeat,
                      size: 14,
                      color: SpyceColors.teal.withValues(alpha: 0.9),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Reposted · ${p.anonMeta}',
                        style: GoogleFonts.dmSans(
                          color: SpyceColors.teal,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      when,
                      style: const TextStyle(
                        color: SpyceColors.dark200,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],

              GestureDetector(
                onTap: () {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text(
                        'Anonymous — profiles unlock only after both accept a note.',
                      ),
                    ),
                  );
                },
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 17,
                      backgroundColor: theme.badgeColor,
                      child: Text(
                        avatarLetter,
                        style: TextStyle(
                          color: theme.accentColor,
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                headerMeta,
                                style: GoogleFonts.dmSans(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14,
                                  color: theme.textColor,
                                ),
                              ),
                              const SizedBox(width: 6),
                              // Style Badge Chip
                              if (styleType != ConfessionStyleType.standard)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: theme.badgeColor,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: theme.accentColor.withValues(
                                        alpha: 0.4,
                                      ),
                                      width: 0.6,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        styleType.icon,
                                        size: 10,
                                        color: theme.accentColor,
                                      ),
                                      const SizedBox(width: 3),
                                      Text(
                                        styleType.label,
                                        style: GoogleFonts.cookie(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w700,
                                          color: theme.accentColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                          Row(
                            children: [
                              if (!isRepost)
                                Text(
                                  when,
                                  style: TextStyle(
                                    color: theme.metaColor,
                                    fontSize: 11,
                                  ),
                                )
                              else if (original?.createdAt != null)
                                Text(
                                  DateFormat.MMMd().add_jm().format(
                                    original!.createdAt!.toLocal(),
                                  ),
                                  style: TextStyle(
                                    color: theme.metaColor,
                                    fontSize: 11,
                                  ),
                                ),
                              if (mood != null && mood.isNotEmpty) ...[
                                Text(
                                  ' · ',
                                  style: TextStyle(
                                    color: theme.metaColor,
                                    fontSize: 11,
                                  ),
                                ),
                                Text(
                                  mood.replaceAll('_', ' '),
                                  style: TextStyle(
                                    color: theme.accentColor,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (reportingIds.contains(p.id))
                      const SizedBox(
                        width: 24,
                        height: 24,
                        child: Padding(
                          padding: EdgeInsets.all(4),
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: SpyceColors.pink,
                          ),
                        ),
                      )
                    else
                      PopupMenuButton<String>(
                        icon: Icon(
                          Icons.more_horiz,
                          size: 20,
                          color: theme.metaColor,
                        ),
                        tooltip: 'More options',
                        color: SpyceColors.dark800,
                        onSelected: (v) {
                          if (v == 'report') onReport(p);
                        },
                        itemBuilder: (context) => const [
                          PopupMenuItem(
                            value: 'report',
                            child: ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(Icons.flag_outlined, size: 20),
                              title: Text('Report confession'),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // Formatted confession body (supports Numbering, Dividers, Poetry, Quotes)
              ConfessionFormattedBody(
                text: p.displayText,
                styleType: styleType,
                theme: theme,
              ),

              const SizedBox(height: 12),

              // Action Buttons
              Row(
                children: [
                  _Action(
                    icon: p.hasRelated ? Icons.favorite : Icons.favorite_border,
                    label: '${p.relateCount}',
                    color: p.hasRelated ? theme.accentColor : theme.metaColor,
                    onTap: relatingIds.contains(p.id)
                        ? null
                        : () => onRelate(p),
                  ),
                  const SizedBox(width: 18),
                  _Action(
                    icon: Icons.repeat,
                    label: '${p.repostCount}',
                    color: p.hasReposted ? SpyceColors.teal : theme.metaColor,
                    onTap: () => onRepost(p),
                  ),
                  const SizedBox(width: 18),
                  // Note only when mutual preferred genders (or already sent)
                  if (p.hasRequestedChat || p.canRequestChat)
                    _Action(
                      icon: p.hasRequestedChat
                          ? Icons.mark_email_read_outlined
                          : Icons.mail_outline,
                      label: p.hasRequestedChat ? 'Sent' : 'Note',
                      color: p.hasRequestedChat
                          ? SpyceColors.teal
                          : theme.metaColor,
                      onTap: p.hasRequestedChat ? null : () => onNote(p),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

// ── Own confessions: stats only, no like/repost/note ─────────

class _MyConfessionsList extends ConsumerWidget {
  const _MyConfessionsList({
    required this.posts,
    required this.error,
    required this.onRetry,
    required this.onDelete,
  });

  final List<ConfessionPost> posts;
  final String? error;
  final VoidCallback onRetry;
  final void Function(ConfessionPost) onDelete;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final noteCounts = ref.watch(receivedConfessionNotesByIdProvider);
    if (posts.isEmpty && error != null) {
      return _LoadFailedList(message: error!, onRetry: onRetry);
    }
    if (posts.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: const [
          SizedBox(height: 80),
          EmptyState(
            icon: Icons.edit_note,
            title: 'No confessions yet',
            subtitle:
                'Posts you write appear here with like & repost counts. You can\'t interact with your own posts.',
          ),
        ],
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 148),
      itemCount: posts.length + 1,
      itemBuilder: (context, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 14),
            child: Text(
              'Stats only — you can\'t like, repost, or note your own confessions.',
              style: GoogleFonts.dmSans(
                color: SpyceColors.dark100,
                fontSize: 13,
                height: 1.35,
              ),
            ),
          );
        }
        final p = posts[i - 1];
        final when = p.createdAt != null
            ? DateFormat.MMMd().add_jm().format(p.createdAt!.toLocal())
            : '';
        final isRepost = p.isRepost;

        final theme = ConfessionThemeConfig.obsidian;
        final styleType = ConfessionStyleTypeExt.fromCode(
          p.effectiveStylePreset,
        );
        final mood =
            (isRepost && p.original != null ? p.original!.moodTag : p.moodTag)
                ?.trim();

        return Container(
          key: ValueKey('confession-${p.id}'),
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            gradient: theme.gradient,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: theme.borderColor, width: 1.0),
            boxShadow: [
              BoxShadow(
                color: theme.glowColor,
                blurRadius: 10,
                spreadRadius: 0.5,
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: isRepost
                                ? SpyceColors.teal.withValues(alpha: 0.2)
                                : theme.badgeColor,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color:
                                  (isRepost
                                          ? SpyceColors.teal
                                          : theme.accentColor)
                                      .withValues(alpha: 0.4),
                              width: 0.6,
                            ),
                          ),
                          child: Text(
                            isRepost
                                ? 'You reposted'
                                : 'Yours · ${styleType.label}',
                            style: TextStyle(
                              color: isRepost
                                  ? SpyceColors.teal
                                  : theme.accentColor,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (mood != null && mood.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: theme.accentColor.withValues(
                                  alpha: 0.35,
                                ),
                                width: 0.6,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.auto_awesome,
                                  size: 11,
                                  color: theme.accentColor,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  mood.replaceAll('_', ' '),
                                  style: TextStyle(
                                    color: theme.accentColor,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    when,
                    style: TextStyle(color: theme.metaColor, fontSize: 11),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    icon: Icon(
                      Icons.delete_outline,
                      size: 18,
                      color: theme.metaColor,
                    ),
                    tooltip: 'Delete confession',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    onPressed: () => onDelete(p),
                  ),
                ],
              ),
              if (isRepost && p.original != null) ...[
                const SizedBox(height: 10),
                Text(
                  'Original · ${p.original!.anonMeta}',
                  style: GoogleFonts.dmSans(
                    color: theme.metaColor,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              // Formatted body
              ConfessionFormattedBody(
                text: p.displayText,
                styleType: styleType,
                theme: theme,
                isCompact: true,
              ),
              const SizedBox(height: 14),
              // Stats row — display only
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: theme.badgeColor,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: theme.borderColor, width: 0.6),
                ),
                child: Row(
                  children: [
                    _Stat(
                      icon: Icons.favorite,
                      label: 'Likes',
                      value: '${p.relateCount}',
                      color: theme.accentColor,
                    ),
                    const SizedBox(width: 20),
                    _Stat(
                      icon: Icons.repeat,
                      label: 'Reposts',
                      value: '${p.repostCount}',
                      color: SpyceColors.teal,
                    ),
                    const SizedBox(width: 20),
                    _Stat(
                      icon: Icons.mail_outline,
                      label: 'Notes',
                      value: '${noteCounts[p.id] ?? 0}',
                      color: SpyceColors.gold,
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
  });

  final IconData icon;
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 6),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              value,
              style: TextStyle(
                color: color,
                fontWeight: FontWeight.w700,
                fontSize: 15,
              ),
            ),
            Text(
              label,
              style: const TextStyle(color: SpyceColors.dark200, fontSize: 10),
            ),
          ],
        ),
      ],
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color = SpyceColors.dark100,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          children: [
            Icon(icon, size: 20, color: color),
            const SizedBox(width: 6),
            Text(label, style: TextStyle(color: color, fontSize: 13)),
          ],
        ),
      ),
    );
  }
}

class _ReportConfessionSheet extends StatefulWidget {
  const _ReportConfessionSheet({required this.reasons});

  final List<({String value, String label})> reasons;

  @override
  State<_ReportConfessionSheet> createState() => _ReportConfessionSheetState();
}

class _ReportConfessionSheetState extends State<_ReportConfessionSheet> {
  final _descCtrl = TextEditingController();
  String? _selectedReason;
  String? _errorText;

  @override
  void dispose() {
    _descCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: SpyceColors.dark500,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
          Text(
            'Report confession',
            style: GoogleFonts.cookie(fontSize: 26, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          const Text(
            'Choose a reason below. Reported confessions are hidden from your feed and reviewed by safety moderators.',
            style: TextStyle(color: SpyceColors.dark100, fontSize: 13),
          ),
          const SizedBox(height: 16),
          Text(
            'Reason *',
            style: GoogleFonts.cookie(fontWeight: FontWeight.w600, fontSize: 20),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: widget.reasons.map((r) {
              final on = _selectedReason == r.value;
              return ChoiceChip(
                label: Text(r.label),
                selected: on,
                onSelected: (_) => setState(() {
                  _selectedReason = r.value;
                  _errorText = null;
                }),
                selectedColor: SpyceColors.pinkDim,
                checkmarkColor: SpyceColors.pink,
                labelStyle: TextStyle(
                  color: on ? SpyceColors.pinkSoft : SpyceColors.white,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
                side: BorderSide(
                  color: on
                      ? SpyceColors.pink.withValues(alpha: 0.5)
                      : SpyceColors.dark400,
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _descCtrl,
            maxLines: 4,
            maxLength: 500,
            onChanged: (_) {
              if (_errorText != null) setState(() => _errorText = null);
            },
            style: const TextStyle(color: SpyceColors.white),
            decoration: InputDecoration(
              labelText: _selectedReason == 'OTHER'
                  ? 'Description *'
                  : 'Description (optional)',
              hintText: 'What is wrong with this confession?',
              errorText: _errorText,
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 12),
          SpycePrimaryButton(
            label: 'Continue',
            onPressed: _selectedReason == null
                ? null
                : () {
                    final desc = _descCtrl.text.trim();
                    if (_selectedReason == 'OTHER' && desc.isEmpty) {
                      setState(
                        () => _errorText =
                            'Please describe the issue for “Other”.',
                      );
                      return;
                    }
                    Navigator.pop(context, (
                      reason: _selectedReason!,
                      description: desc,
                    ));
                  },
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text(
              'Cancel',
              style: TextStyle(color: SpyceColors.dark100),
            ),
          ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SendConfessionNoteSheet extends StatefulWidget {
  const _SendConfessionNoteSheet();

  @override
  State<_SendConfessionNoteSheet> createState() =>
      _SendConfessionNoteSheetState();
}

class _SendConfessionNoteSheetState extends State<_SendConfessionNoteSheet> {
  final _ctrl = TextEditingController();
  String? _errorText;

  int get _characterCount => confessionCharacterCount(_ctrl.text);
  bool get _canSend => hasMinimumConfessionText(_ctrl.text);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        16,
        20,
        20 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Send a note',
            style: GoogleFonts.cookie(fontSize: 26, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          const Text(
            'Only if you both prefer each other\'s gender. If they accept, you can chat. Profiles stay hidden until then.',
            style: TextStyle(color: SpyceColors.dark100, fontSize: 13),
          ),
          const SizedBox(height: 10),
          Text(
            'Write at least $kMinConfessionLength characters.',
            style: TextStyle(color: SpyceColors.dark100, fontSize: 13),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _ctrl,
            maxLines: 4,
            maxLength: 300,
            onChanged: (_) => setState(() => _errorText = null),
            style: const TextStyle(color: SpyceColors.white),
            decoration: InputDecoration(
              hintText: 'Your note…',
              errorText: _errorText,
            ),
          ),
          const SizedBox(height: 8),
          ConfessionMinimumCounter(characterCount: _characterCount),
          const SizedBox(height: 12),
          SpycePrimaryButton(
            label: 'Send request',
            onPressed: _canSend
                ? () {
                    final text = _ctrl.text;
                    if (!hasMinimumConfessionText(text)) {
                      setState(
                        () => _errorText =
                            'Write at least $kMinConfessionLength characters.',
                      );
                      return;
                    }
                    Navigator.pop(context, text);
                  }
                : null,
          ),
        ],
      ),
    );
  }
}
