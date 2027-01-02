import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:video_player/video_player.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:uuid/uuid.dart';

import '../../core/config/env.dart';
import '../../core/network/api_exception.dart';
import '../../core/notifications/confession_notes_notifier.dart';
import '../../core/notifications/dm_banner_host.dart';
import '../../core/notifications/local_push.dart';
import '../../core/presence/presence_service.dart';
import '../../core/storage/chat_local_store.dart';
import '../../core/utils/screen_guard.dart';
import '../../core/theme/spyce_colors.dart';
import '../../core/utils/chat_display_name.dart';
import '../../core/utils/chat_message_merge.dart';
import '../../shared/widgets/match_animation_overlay.dart';
import '../../core/utils/media_url.dart';
import '../premium/subscription_provider.dart';
import '../../core/utils/presence_labels.dart';
import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import '../../shared/widgets/image_crop_page.dart';
import '../../shared/widgets/media_user_id_watermark.dart';
import '../../shared/widgets/spyce_loaders.dart';
import '../../shared/widgets/spyce_widgets.dart';
import '../auth/auth_controller.dart';
import '../call/call_controller.dart';
import '../confessions/confession_notes_inbox.dart';
import '../confessions/confession_themes.dart';
import '../premium/subscription_paywall.dart';

/// Increment to silently refresh the Chat tab (new matches + conversations).
final chatListRefreshProvider = StateProvider<int>((ref) => 0);

/// True when any conversation has unread incoming messages (drives navbar dot).
final hasUnreadChatProvider = StateProvider<bool>((ref) => false);

/// Emitted whenever the user leaves/unmatches a chat so Discover immediately
/// clears local session match/like state for that peer and refreshes the feed.
final unmatchedPeerEventProvider =
    StateProvider<({String? userId, String? username, int seq})?>((ref) => null);

/// The server tells the sender when a photo or video could not be delivered.
final mediaFailureProvider =
    StateProvider<
      ({String conversationId, String? messageId, String? clientId, String text})?
    >((ref) => null);

/// Increment whenever a confession is deleted so open chat threads immediately
/// collapse its confession reply banner to "Replied to a confession".
final confessionDeletedRefreshProvider = StateProvider<int>((ref) => 0);

/// Temporary (auto-dismissing) subscription prompt banner.
/// Uses an inline button inside [SnackBar.content] instead of [SnackBar.action]
/// because Material 3 keeps snackbars with a [SnackBarAction] pinned on screen
/// indefinitely.
void _showSubscriptionSnackBar(BuildContext context) {
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      backgroundColor: SpyceColors.dark800,
      duration: const Duration(seconds: 3),
      behavior: SnackBarBehavior.floating,
      dismissDirection: DismissDirection.horizontal,
      content: Row(
        children: [
          const Expanded(
            child: Text(
              'You need a subscription to use this feature.',
              style: TextStyle(color: SpyceColors.white),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: () {
              messenger.hideCurrentSnackBar();
              context.push('/app/premium');
            },
            style: TextButton.styleFrom(
              foregroundColor: SpyceColors.flameSoft,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text(
              'Upgrade',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Chat tab: WhatsApp-style horizontal matches on top + conversation list.
class ConversationsPage extends ConsumerStatefulWidget {
  const ConversationsPage({super.key});

  @override
  ConsumerState<ConversationsPage> createState() => _ConversationsPageState();
}

class _ConversationsPageState extends ConsumerState<ConversationsPage>
    with WidgetsBindingObserver {
  List<ConversationItem> items = [];
  List<MatchItem> matches = [];
  List<IncomingLike> likes = [];
  int likesCount = 0;
  bool likesPremium = false;
  bool loading = true;
  bool _subscriptionRequired = false;
  SubscriptionStatus? _paywallStatus;

  /// True only for gender+sexuality combos allowed to see incoming likes.
  bool canSeeLikes = false;

  /// Admin matrix: clear faces + open full profile + like back to match.
  bool canViewFullLikeProfiles = false;
  bool canLikeBackIncoming = false;

  /// Newest message known on this phone, shown until the server catches up.
  final Map<String, ({String text, DateTime at})> _localPreview = {};
  Timer? _pollTimer;
  Timer? _refreshDebounce;
  DateTime? _lastLoadAt;
  DateTime? _lastSlowLoadAt;
  bool _loadInFlight = false;
  UserProfile? _me;
  WebSocketChannel? _notifyWs;
  StreamSubscription<dynamic>? _notifySub;
  Timer? _notifyReconnect;
  bool _notifyConnecting = false;
  bool _chatsDisposed = false;
  final Set<String> _typingConvIds = {};
  final Map<String, Timer> _typingTimers = {};

  Future<void> _rememberLocalPreview(String conversationId) async {
    final myId = ref.read(authControllerProvider).user?.id;
    final msgs = await ChatLocalStore.instance.load(conversationId, myId: myId);
    if (msgs.isEmpty) return;
    final last = msgs.last;
    final at = last.createdAt;
    if (at == null) return;
    final text = last.isMedia
        ? (last.isVideo ? '🎥 Video' : '📷 Photo')
        : last.text;
    if (text.isEmpty) return;
    _localPreview[conversationId] = (text: text, at: at);
  }

  List<ConversationItem> _applyLocalPreview(List<ConversationItem> list) {
    return list.map((c) {
      final p = _localPreview[c.id];
      if (p == null) return c;
      final serverAt = c.updatedAt;
      if (serverAt != null && !serverAt.isBefore(p.at)) return c;
      return c.copyWith(lastMessage: p.text, updatedAt: p.at);
    }).toList();
  }

  Future<List<ConversationItem>> _replaceConfessionPlaceholderPreviews(
    List<ConversationItem> list,
  ) async {
    final out = <ConversationItem>[];
    // Read once up-front: the awaits below may outlive this widget.
    final myId = mounted ? ref.read(authControllerProvider).user?.id : null;
    for (final c in list) {
      if (ChatLocalStore.isConfessionAcceptedPlaceholder(c.lastMessage)) {
        final note = await ChatLocalStore.instance.getNotePreviewForConversation(
          c.id,
          myId: myId,
          bindUnbound: true,
        );
        out.add(c.copyWith(lastMessage: note ?? ''));
      } else {
        out.add(c);
      }
    }
    return out;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
    _connectNotifyWs();
    unawaited(LocalPush.clearAllMessages());
    // The notification socket reports new messages, so with a working socket
    // this is only a safety net. Nothing is polled in the background.
    _pollTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (!mounted) return;
      final life = WidgetsBinding.instance.lifecycleState;
      if (life != null && life != AppLifecycleState.resumed) return;
      final last = _lastLoadAt;
      if (_notifyWs != null &&
          last != null &&
          DateTime.now().difference(last) < const Duration(minutes: 2)) {
        return;
      }
      _load(silent: true);
    });
  }

  @override
  void dispose() {
    _chatsDisposed = true;
    _pollTimer?.cancel();
    _refreshDebounce?.cancel();
    _notifyReconnect?.cancel();
    for (final t in _typingTimers.values) {
      t.cancel();
    }
    _typingTimers.clear();
    unawaited(_notifySub?.cancel());
    try {
      _notifyWs?.sink.close();
    } catch (_) {}
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _connectNotifyWs() async {
    if (_chatsDisposed || _notifyWs != null || _notifyConnecting) return;
    _notifyConnecting = true;
    try {
      final ticket = await ref.read(authRepositoryProvider).getWsTicket();
      if (_chatsDisposed || ticket == null || ticket.isEmpty) {
        _scheduleNotifyReconnect();
        return;
      }
      final url = Env.notificationsWs(ticket);
      final channel = WebSocketChannel.connect(Uri.parse(url));
      _notifyWs = channel;
      await channel.ready.timeout(const Duration(seconds: 10));
      if (_chatsDisposed) {
        channel.sink.close();
        return;
      }
      await _notifySub?.cancel();
      _notifySub = channel.stream.listen(
        _onNotifyWsFrame,
        onError: (_) => _scheduleNotifyReconnect(),
        onDone: _scheduleNotifyReconnect,
      );
    } catch (_) {
      _scheduleNotifyReconnect();
    } finally {
      _notifyConnecting = false;
    }
  }

  void _scheduleNotifyReconnect() {
    final oldSub = _notifySub;
    final oldWs = _notifyWs;
    _notifySub = null;
    _notifyWs = null;
    unawaited(oldSub?.cancel());
    try {
      oldWs?.sink.close();
    } catch (_) {}
    if (_chatsDisposed) return;
    _notifyReconnect?.cancel();
    _notifyReconnect = Timer(const Duration(seconds: 5), () {
      if (!_chatsDisposed && _notifyWs == null) {
        unawaited(_connectNotifyWs());
      }
    });
  }

  void _onNotifyWsFrame(dynamic raw) {
    if (!mounted || raw is! String) return;
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      data = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }
    final type = data['type']?.toString();
    final inner = data['data'] is Map
        ? Map<String, dynamic>.from(data['data'] as Map)
        : data;
    final convId = (inner['conversation_id'] ?? data['conversation_id'])
        ?.toString()
        .trim();
    if (convId == null || convId.isEmpty) return;

    if (type == 'typing') {
      final senderId = (inner['user_id'] ?? data['user_id'])?.toString();
      final myId = ref.read(authControllerProvider).user?.id;
      if (senderId != null && myId != null && senderId == myId) return;
      final status = (inner['status'] ?? data['status'])
          ?.toString()
          .toLowerCase();
      _setConvTyping(convId, status == 'start');
    } else if (type == 'new_message') {
      _setConvTyping(convId, false);
      _refreshSoon();
    } else if (type == 'media_rejected' || type == 'media_failed') {
      ref.read(mediaFailureProvider.notifier).state = (
        conversationId: convId,
        messageId: inner['message_id']?.toString(),
        clientId: inner['client_message_id']?.toString(),
        text:
            inner['message']?.toString() ??
            'This could not be sent. Please try again.',
      );
    }
  }

  /// Several messages in a row lead to one refresh.
  void _refreshSoon() {
    if (_refreshDebounce?.isActive ?? false) return;
    _refreshDebounce = Timer(const Duration(milliseconds: 800), () {
      if (mounted) _load(silent: true);
    });
  }

  void _setConvTyping(String convId, bool isTyping) {
    _typingTimers.remove(convId)?.cancel();
    if (isTyping) {
      final changed = _typingConvIds.add(convId);
      if (changed && mounted) setState(() {});
      _typingTimers[convId] = Timer(const Duration(seconds: 5), () {
        _typingTimers.remove(convId);
        if (_typingConvIds.remove(convId) && mounted) setState(() {});
      });
    } else {
      if (_typingConvIds.remove(convId) && mounted) setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _load(silent: true);
    }
  }

  Future<void> _load({bool silent = false}) async {
    if (silent && _loadInFlight) return;
    _loadInFlight = true;
    _lastLoadAt = DateTime.now();
    try {
      await _loadInbox(silent: silent);
    } finally {
      _loadInFlight = false;
    }
  }

  Future<void> _loadInbox({required bool silent}) async {
    if (!silent) setState(() => loading = true);
    final inboxCache = ChatLocalStore.instance;
    if (items.isEmpty) {
      final cachedConversations = await inboxCache.loadConversations();
      if (mounted && items.isEmpty && cachedConversations.isNotEmpty) {
        setState(() {
          items = cachedConversations;
          loading = false;
        });
      }
    }
    if (!mounted) return;
    try {
      final chat = ref.read(chatRepositoryProvider);
      final match = ref.read(matchRepositoryProvider);
      final feed = ref.read(feedRepositoryProvider);
      final profile = ref.read(profileRepositoryProvider);

      // Own profile and received likes change rarely.
      final slowAt = _lastSlowLoadAt;
      final loadSlow =
          !silent ||
          _me == null ||
          slowAt == null ||
          DateTime.now().difference(slowAt) > const Duration(minutes: 2);

      ApiException? subError;
      final results = await Future.wait([
        chat.getConversations().catchError((Object e) {
          debugPrint('[Chats] getConversations failed: $e');
          if (e is ApiException && e.isSubscriptionRequired) {
            subError = e;
          }
          // A temporary network error is not evidence that the user has no
          // chats. Keep the last server-backed inbox snapshot visible.
          return items;
        }),
        match.getMatches().catchError((Object e) {
          debugPrint('[Chats] getMatches failed: $e');
          return matches;
        }),
        if (loadSlow)
          profile
              .getMyProfile()
              .then<UserProfile?>((p) => p)
              .catchError((_) => _me),
      ]);

      if (subError != null) {
        if (!mounted) return;
        setState(() {
          _subscriptionRequired = true;
          _paywallStatus = SubscriptionStatus(
            hasAccess: false,
            requiresSubscription: true,
            price: subError!.data?['price'] as num?,
            currency: subError!.data?['currency']?.toString(),
            durationDays:
                (subError!.data?['subscription_duration_days'] as num?)
                    ?.toInt(),
          );
          loading = false;
        });
        return;
      }

      if (!mounted) return;
      var convos = results[0] as List<ConversationItem>;
      ref.read(peerPresenceProvider.notifier).updateFromConversations(convos);
      final m = [...(results[1] as List<MatchItem>)]
        ..sort((a, b) {
          final at = a.matchedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bt = b.matchedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bt.compareTo(at);
        });
      if (loadSlow) {
        _me = results[2] as UserProfile?;
        _lastSlowLoadAt = DateTime.now();
      }
      final me = _me;

      // Merge match photos into chats by user id (fast path)
      if (convos.isNotEmpty && m.isNotEmpty) {
        final byUser = <String, MatchItem>{};
        for (final match in m) {
          if (match.userId != null) byUser[match.userId!] = match;
        }
        convos = convos.map((c) {
          final match = c.peerUserId != null ? byUser[c.peerUserId!] : null;
          if (match == null) return c;
          return c.copyWith(
            peerUsername: c.peerUsername ?? match.username,
            peerName: c.peerName ?? match.displayName,
            peerImage: (c.peerImage == null || c.peerImage!.isEmpty)
                ? match.imageUrl
                : c.peerImage,
          );
        }).toList();
      }

      // Enrich missing avatars from public profile (uploaded OR admin pool)
      convos = await _enrichConversationAvatars(convos, profile);
      if (!mounted) return;
      convos = await _replaceConfessionPlaceholderPreviews(convos);
      if (!mounted) return;
      convos = _applyLocalPreview(convos);
      final myId = ref.read(authControllerProvider).user?.id;
      convos = await _fixUnreadCounts(convos, myId);
      if (!mounted) return;
      ref.read(hasUnreadChatProvider.notifier).state =
          convos.any((c) => c.unreadCount > 0);
      await inboxCache.saveConversations(convos);

      // Permission: profile gender+sexuality flag AND /received/ API flag.
      // Button is hidden for combos that cannot see incoming likes.
      // Without a fresh answer everything stays as it was.
      var seeLikes = me?.canSeeIncomingLikes ?? canSeeLikes;
      if (me != null) unawaited(LocalPush.setCanSeeIncomingLikes(seeLikes));
      var incoming = likes;
      var count = likesCount;
      var premium = likesPremium;
      var viewFull = canViewFullLikeProfiles;
      var likeBack = canLikeBackIncoming;
      try {
        if (loadSlow) {
        final likesRes = await feed.getIncomingLikes();
        seeLikes = likesRes.canSee;
        if (seeLikes) {
          incoming = likesRes.users;
          count = likesRes.count;
          premium = likesRes.isPremium;
          viewFull =
              likesRes.canViewFullProfiles || incoming.any((u) => !u.blurred);
          likeBack = likesRes.canLikeBack || viewFull;
        }
        }
      } catch (_) {
        // Keep profile flag if list fetch fails (still show button)
      }

      if (!mounted) return;
      setState(() {
        _subscriptionRequired = false;
        _paywallStatus = null;
        items = convos;
        matches = m;
        likes = incoming;
        likesCount = count > 0 ? count : incoming.length;
        likesPremium = premium;
        canSeeLikes = seeLikes;
        canViewFullLikeProfiles = viewFull;
        canLikeBackIncoming = likeBack;
        loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        loading = false;
      });
    }
  }

  /// The server sends the unread count. A chat that was opened after its last
  /// message is read, even if the server has not caught up yet.
  Future<List<ConversationItem>> _fixUnreadCounts(
    List<ConversationItem> convos,
    String? myId,
  ) async {
    final lastOpened = await ChatLocalStore.instance.getLastOpenedMap();
    return [
      for (final c in convos)
        if (c.unreadCount > 0 &&
            lastOpened[c.id] != null &&
            !(c.updatedAt?.toUtc().isAfter(lastOpened[c.id]!) ?? false))
          c.copyWith(unreadCount: 0)
        else if (c.unreadCount == 0 &&
            (c.lastMessage?.trim().isNotEmpty ?? false) &&
            (c.lastMessageSenderId?.isNotEmpty ?? false) &&
            c.lastMessageSenderId != myId &&
            c.lastMessageIsSeen == false &&
            (lastOpened[c.id] == null ||
                (c.updatedAt?.toUtc().isAfter(lastOpened[c.id]!) ?? false)))
          c.copyWith(unreadCount: 1)
        else
          c,
    ];
  }

  /// Load profile card for peers missing images → user photo or admin avatar pool.
  Future<List<ConversationItem>> _enrichConversationAvatars(
    List<ConversationItem> convos,
    ProfileRepository profileRepo,
  ) async {
    final need = convos
        .where(
          (c) =>
              (c.peerImage == null || c.peerImage!.isEmpty) &&
              c.peerUserId != null &&
              c.peerUserId!.isNotEmpty,
        )
        .take(12)
        .toList();
    if (need.isEmpty) return convos;

    final futures = need.map((c) async {
      try {
        final p = await profileRepo.getProfile(c.peerUserId!);
        return MapEntry(c.peerUserId!, p);
      } catch (_) {
        return null;
      }
    });
    final results = await Future.wait(futures);
    final byId = <String, UserProfile>{};
    for (final e in results) {
      if (e != null) byId[e.key] = e.value;
    }
    if (byId.isEmpty) return convos;

    return convos.map((c) {
      final p = c.peerUserId != null ? byId[c.peerUserId!] : null;
      if (p == null) return c;
      return c.copyWith(
        peerUsername: c.peerUsername ?? p.username,
        peerName: c.peerName ?? p.displayName,
        peerImage: (c.peerImage == null || c.peerImage!.isEmpty)
            ? p.displayImageUrl
            : c.peerImage,
      );
    }).toList();
  }

  void _openMatch(MatchItem m) {
    showModalBottomSheet(
      context: context,
      backgroundColor: SpyceColors.dark800,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              NetworkAvatar(
                url: m.imageUrl,
                name: displayChatName(m.shortOrName),
                size: 88,
              ),
              const SizedBox(height: 12),
              Text(
                displayChatName(m.displayName),
                style: GoogleFonts.cookie(
                  fontSize: 28,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (m.isOnline)
                const Text(
                  'Online',
                  style: TextStyle(color: SpyceColors.teal, fontSize: 13),
                ),
              const SizedBox(height: 8),
              const Text(
                'You matched! Say hi — first message starts the conversation.',
                textAlign: TextAlign.center,
                style: TextStyle(color: SpyceColors.dark100),
              ),
              const SizedBox(height: 20),
              SpycePrimaryButton(
                label: 'Message',
                icon: Icons.chat_bubble_outline,
                onPressed: () {
                  Navigator.pop(ctx);
                  if (m.conversationId != null) {
                    context
                        .push(
                          '/app/chat/${m.conversationId}',
                          extra: {
                            'title': displayChatName(m.displayName),
                            'peerUserId': m.userId,
                            'peerImage': m.imageUrl,
                          },
                        )
                        .then((_) async {
                          await _rememberLocalPreview(m.conversationId!);
                          if (!mounted) return;
                          setState(() => items = _applyLocalPreview(items));
                          _load(silent: true);
                        });
                  } else {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Conversation opens after first message'),
                      ),
                    );
                  }
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _likeBackIncoming(IncomingLike l) async {
    if (l.id.isEmpty || l.id.startsWith('stub_')) return;
    try {
      final res = await ref.read(feedRepositoryProvider).like(l.id);
      if (!mounted) return;
      final status = (res['status'] ?? res['result'] ?? '')
          .toString()
          .toLowerCase();
      final isMatch =
          status == 'match' ||
          res['is_match'] == true ||
          res['matched'] == true ||
          res['match'] != null;
      if (isMatch) {
        showMatchAnimation(
          context,
          username: l.username,
          peerUserId: l.id,
          peerImage: l.imageUrl,
          matchResponse: res,
        );
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            isMatch
                ? "It's a Match with ${displayChatName(l.username, fallback: 'them')}!"
                : 'Liked ${displayChatName(l.username, fallback: 'them')} back',
          ),
        ),
      );
      setState(() {
        likes = likes.where((x) => x.id != l.id).toList();
        likesCount = likes.length;
      });
      await _load();
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.isSubscriptionRequired) {
        _showSubscriptionSnackBar(context);
      } else {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.fullDetail)));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        SnackBar(
          content: Text('Could not like back. ${ApiException.describe(e)}'),
        ),
      );
    }
  }

  void _openIncomingLikeProfile(IncomingLike l) {
    if (l.id.isEmpty || l.id.startsWith('stub_') || l.blurred) return;
    Navigator.of(context).pop(); // close likes sheet
    context
        .push(
          '/app/user/${l.id}',
          extra: {
            'title': l.username,
            'image': l.imageUrl,
            'allowLikeBack': canLikeBackIncoming || l.canLikeBack,
            'from_incoming_like': true,
          },
        )
        .then((matched) {
          if (matched == true && mounted) _load();
        });
  }

  void _showIncomingLikes() {
    unawaited(LocalPush.clearLikes());
    showModalBottomSheet(
      context: context,
      backgroundColor: SpyceColors.dark800,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        final list = likes;
        final n = likesCount > 0 ? likesCount : list.length;
        final fullAccess =
            canViewFullLikeProfiles || list.any((u) => !u.blurred);
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.55,
          minChildSize: 0.35,
          maxChildSize: 0.9,
          builder: (_, scrollCtrl) {
            return Column(
              children: [
                const SizedBox(height: 12),
                Text(
                  'Who liked you',
                  style: GoogleFonts.cookie(
                    fontSize: 26,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Text(
                    n == 0
                        ? 'No new likes yet — keep swiping.'
                        : fullAccess
                        ? '$n liked you · open profile · like back to match'
                        : '$n people liked you',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: SpyceColors.dark100,
                      fontSize: 12,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: n == 0
                      ? const Center(
                          child: Text(
                            'When someone likes you, they show up here.',
                            style: TextStyle(color: SpyceColors.dark200),
                          ),
                        )
                      : GridView.builder(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.all(16),
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 2,
                                mainAxisSpacing: 12,
                                crossAxisSpacing: 12,
                                childAspectRatio: 0.78,
                              ),
                          itemCount: list.isNotEmpty
                              ? list.length
                              : n.clamp(0, 12),
                          itemBuilder: (_, i) {
                            final l = i < list.length
                                ? list[i]
                                : IncomingLike(id: 'stub_$i', blurred: true);
                            return Material(
                              color: SpyceColors.dark700,
                              borderRadius: BorderRadius.circular(16),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: l.blurred
                                    ? null
                                    : () => _openIncomingLikeProfile(l),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    if (l.imageUrl != null &&
                                        l.imageUrl!.isNotEmpty)
                                      ImageFiltered(
                                        imageFilter: l.blurred
                                            ? ImageFilter.blur(
                                                sigmaX: 14,
                                                sigmaY: 14,
                                              )
                                            : ImageFilter.blur(
                                                sigmaX: 0,
                                                sigmaY: 0,
                                              ),
                                        child: CachedNetworkImage(
                                          imageUrl:
                                              resolveMediaUrl(l.imageUrl) ??
                                              l.imageUrl!,
                                          fit: BoxFit.cover,
                                          errorWidget: (_, _, _) =>
                                              const ColoredBox(
                                                color: SpyceColors.dark600,
                                              ),
                                        ),
                                      )
                                    else
                                      Container(
                                        decoration: BoxDecoration(
                                          gradient: LinearGradient(
                                            colors: [
                                              SpyceColors.pink.withValues(
                                                alpha: 0.35,
                                              ),
                                              SpyceColors.dark600,
                                            ],
                                            begin: Alignment.topLeft,
                                            end: Alignment.bottomRight,
                                          ),
                                        ),
                                      ),
                                    if (l.blurred)
                                      const Center(
                                        child: Icon(
                                          Icons.lock_outline,
                                          color: Colors.white70,
                                          size: 32,
                                        ),
                                      ),
                                    Positioned(
                                      left: 0,
                                      right: 0,
                                      bottom: 0,
                                      child: Container(
                                        padding: const EdgeInsets.fromLTRB(
                                          8,
                                          28,
                                          8,
                                          8,
                                        ),
                                        decoration: BoxDecoration(
                                          gradient: LinearGradient(
                                            begin: Alignment.topCenter,
                                            end: Alignment.bottomCenter,
                                            colors: [
                                              Colors.transparent,
                                              Colors.black.withValues(
                                                alpha: 0.75,
                                              ),
                                            ],
                                          ),
                                        ),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              l.blurred
                                                  ? 'Liked you'
                                                  : displayChatName(
                                                      l.username,
                                                      fallback: 'Someone',
                                                    ),
                                              textAlign: TextAlign.center,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontWeight: FontWeight.w700,
                                                fontSize: 13,
                                              ),
                                            ),
                                            if (!l.blurred &&
                                                (canLikeBackIncoming ||
                                                    l.canLikeBack)) ...[
                                              const SizedBox(height: 6),
                                              SizedBox(
                                                height: 32,
                                                child: FilledButton.tonal(
                                                  style: FilledButton.styleFrom(
                                                    backgroundColor: SpyceColors
                                                        .pink
                                                        .withValues(alpha: 0.9),
                                                    foregroundColor:
                                                        Colors.white,
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 10,
                                                        ),
                                                    textStyle: const TextStyle(
                                                      fontSize: 12,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                                  ),
                                                  onPressed: () =>
                                                      _likeBackIncoming(l),
                                                  child: const Text(
                                                    'Like back',
                                                  ),
                                                ),
                                              ),
                                            ] else if (!l.blurred) ...[
                                              const SizedBox(height: 4),
                                              Text(
                                                'Tap for full profile',
                                                style: TextStyle(
                                                  color: Colors.white
                                                      .withValues(alpha: 0.7),
                                                  fontSize: 10,
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  String _formatWhatsAppTime(DateTime? dt) {
    if (dt == null) return '';
    final local = dt.toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final date = DateTime(local.year, local.month, local.day);
    if (date == today) return DateFormat.jm().format(local);
    if (today.difference(date).inDays == 1) return 'Yesterday';
    return DateFormat.MMMd().format(local);
  }

  Future<void> _openConfessionNotes() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const ConfessionNotesInboxPage()));
    if (!mounted) return;
    unawaited(
      ref
          .read(confessionNotesWatcherProvider)
          .refresh(notifyIfIncreased: false),
    );
    unawaited(_load(silent: true));
  }

  String? _normHandle(String? raw) {
    if (raw == null) return null;
    final clean = raw.trim().replaceFirst(RegExp(r'^@+'), '').toLowerCase();
    return clean.isEmpty ? null : clean;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(chatListRefreshProvider, (prev, next) {
      if (prev != next && mounted) {
        _load(silent: true);
      }
    });
    ref.listen<int>(callLogRevisionProvider, (prev, next) {
      if (prev != next && mounted) {
        unawaited(() async {
          for (final c in items) {
            await _rememberLocalPreview(c.id);
          }
          if (!mounted) return;
          setState(() => items = _applyLocalPreview(items));
          _load(silent: true);
        }());
      }
    });

    if (_subscriptionRequired) {
      return SubscriptionPaywall(
        status: _paywallStatus,
        allowClose: false,
        subtitle: 'You need a subscription to use chat and messaging.',
      );
    }

    final confessionNotesCount = ref.watch(
      incomingConfessionNotesCountProvider,
    );
    final presenceMap = ref.watch(peerPresenceProvider);

    // Split conversations into:
    // 1) Normal chat list: conversations where a chat has already been initiated.
    // 2) New Matches & Requests: ONLY brand-new matches (no messages yet),
    //    pending like/chat requests, and pending confession notes.
    final activeChats = items
        .where((c) => c.lastMessage?.trim().isNotEmpty == true)
        .toList();
    final chattedUserIds = <String>{
      for (final c in activeChats)
        if (c.peerUserId != null && c.peerUserId!.isNotEmpty) c.peerUserId!,
    };
    final chattedConversationIds = <String>{
      for (final c in activeChats)
        if (c.id.isNotEmpty) c.id,
    };
    final chattedUsernames = <String>{
      for (final c in activeChats)
        if (_normHandle(c.peerUsername) != null) _normHandle(c.peerUsername)!,
    };

    bool isAlreadyChatted(MatchItem m) {
      if (m.userId != null &&
          m.userId!.isNotEmpty &&
          chattedUserIds.contains(m.userId)) {
        return true;
      }
      if (m.conversationId != null &&
          m.conversationId!.isNotEmpty &&
          chattedConversationIds.contains(m.conversationId)) {
        return true;
      }
      final u = _normHandle(m.username);
      if (u != null && chattedUsernames.contains(u)) {
        return true;
      }
      return false;
    }

    final matchUserIds = <String>{
      for (final m in matches)
        if (m.userId != null && m.userId!.isNotEmpty) m.userId!,
    };
    final matchConvIds = <String>{
      for (final m in matches)
        if (m.conversationId != null && m.conversationId!.isNotEmpty)
          m.conversationId!,
    };
    final extraUnchatted = <MatchItem>[
      for (final c in items)
        if ((c.lastMessage?.trim().isEmpty ?? true) &&
            c.peerUserId != null &&
            c.peerUserId!.isNotEmpty &&
            !matchUserIds.contains(c.peerUserId) &&
            !matchConvIds.contains(c.id))
          MatchItem(
            id: c.id,
            userId: c.peerUserId,
            username: c.peerUsername,
            firstName: c.peerName,
            imageUrl: c.peerImage,
            matchedAt: c.updatedAt,
            conversationId: c.id,
            isOnline: c.isOnline,
          ),
    ];
    final allMatches = [...extraUnchatted, ...matches];
    final upcomingMatches = allMatches
        .where((m) => !isAlreadyChatted(m))
        .toList();
    final hasLikesTile = canSeeLikes && likesCount > 0;
    final hasNotesTile = confessionNotesCount > 0;
    final totalUpcomingCount =
        upcomingMatches.length +
        (hasLikesTile ? likesCount : 0) +
        (hasNotesTile ? confessionNotesCount : 0);
    final hasUpcomingSection =
        !loading && (upcomingMatches.isNotEmpty || hasLikesTile || hasNotesTile);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SpycePageHeader(
          title: 'Chats',
          actions: [
            if (canSeeLikes)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Material(
                  color: SpyceColors.chatFlameDim,
                  borderRadius: BorderRadius.circular(22),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(22),
                    onTap: _showIncomingLikes,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.favorite_rounded,
                            size: 16,
                            color: SpyceColors.chatFlame,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            likesCount > 0 ? 'Likes $likesCount' : 'Likes',
                            style: GoogleFonts.dmSans(
                              color: SpyceColors.chatFlame,
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            SpyceHeaderButton(
              icon: Icons.refresh_rounded,
              tooltip: 'Refresh chats & matches',
              onPressed: () => _load(silent: false),
            ),
          ],
        ),

        // Upper section: Upcoming new matches & pending chat/like requests
        if (hasUpcomingSection) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
            child: Row(
              children: [
                Text(
                  'New Matches & Requests',
                  style: GoogleFonts.dmSans(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: SpyceColors.dark100,
                    letterSpacing: 0.2,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: SpyceColors.chatFlameDim,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '$totalUpcomingCount',
                    style: GoogleFonts.dmSans(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: SpyceColors.chatFlame,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 112,
            child: ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              scrollDirection: Axis.horizontal,
              itemCount:
                  upcomingMatches.length +
                  (hasLikesTile ? 1 : 0) +
                  (hasNotesTile ? 1 : 0),
              separatorBuilder: (_, _) => const SizedBox(width: 14),
              itemBuilder: (context, i) {
                var offset = 0;
                if (hasLikesTile) {
                  if (i == offset) {
                    return GestureDetector(
                      onTap: _showIncomingLikes,
                      child: SizedBox(
                        width: 72,
                        child: Column(
                          children: [
                            Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Container(
                                  width: 60,
                                  height: 60,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(
                                      colors: [
                                        SpyceColors.chatFlame.withValues(
                                          alpha: 0.9,
                                        ),
                                        SpyceColors.gold.withValues(alpha: 0.8),
                                      ],
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.favorite_rounded,
                                    color: Colors.white,
                                    size: 26,
                                  ),
                                ),
                                Positioned(
                                  right: -2,
                                  bottom: -2,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: SpyceColors.chatFlame,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                        color: SpyceColors.dark950,
                                        width: 2,
                                      ),
                                    ),
                                    child: Text(
                                      '$likesCount',
                                      style: const TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w800,
                                        color: SpyceColors.white,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Accept',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GoogleFonts.dmSans(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: SpyceColors.chatFlame,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }
                  offset++;
                }

                if (hasNotesTile) {
                  if (i == offset) {
                    return GestureDetector(
                      onTap: _openConfessionNotes,
                      child: SizedBox(
                        width: 72,
                        child: Column(
                          children: [
                            Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Container(
                                  width: 60,
                                  height: 60,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(
                                      colors: [
                                        SpyceColors.teal.withValues(
                                          alpha: 0.9,
                                        ),
                                        SpyceColors.chatFlame.withValues(
                                          alpha: 0.85,
                                        ),
                                      ],
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.mail_outline_rounded,
                                    color: Colors.white,
                                    size: 26,
                                  ),
                                ),
                                Positioned(
                                  right: -2,
                                  bottom: -2,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: SpyceColors.chatFlame,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                        color: SpyceColors.dark950,
                                        width: 2,
                                      ),
                                    ),
                                    child: Text(
                                      confessionNotesCount > 99
                                          ? '99+'
                                          : '$confessionNotesCount',
                                      style: const TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w800,
                                        color: SpyceColors.white,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Notes',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GoogleFonts.dmSans(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: SpyceColors.teal,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }
                  offset++;
                }

                final m = upcomingMatches[i - offset];
                return GestureDetector(
                  onTap: () => _openMatch(m),
                  child: SizedBox(
                    width: 72,
                    child: Column(
                      children: [
                        Stack(
                          clipBehavior: Clip.none,
                          children: [
                            NetworkAvatar(
                              url: m.imageUrl,
                              name: displayChatName(m.shortOrName),
                              size: 60,
                              online: m.isOnline,
                              ring: true,
                            ),
                            Positioned(
                              right: -2,
                              bottom: -2,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: SpyceColors.chatFlame,
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: SpyceColors.dark950,
                                    width: 1.5,
                                  ),
                                ),
                                child: const Text(
                                  'NEW',
                                  style: TextStyle(
                                    fontSize: 8.5,
                                    fontWeight: FontWeight.w800,
                                    color: SpyceColors.white,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          displayChatName(m.shortOrName),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.dmSans(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: SpyceColors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          Divider(
            height: 1,
            color: SpyceColors.dark700.withValues(alpha: 0.7),
          ),
        ],

        // WhatsApp-style conversation list (initiated chats only)
        Expanded(
          child: loading
              ? const SpyceChatLoader()
              : activeChats.isEmpty
              ? EmptyState(
                  icon: Icons.chat_bubble_outline,
                  title: 'No chats yet',
                  subtitle: hasUpcomingSection
                      ? 'Tap a new match or request above to start a conversation.'
                      : 'Match with someone on Discover to start a conversation.',
                )
              : RefreshIndicator(
                  color: SpyceColors.chatFlame,
                  onRefresh: _load,
                  child: ListView.separated(
                    padding: const EdgeInsets.only(top: 4, bottom: 24),
                    itemCount: activeChats.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      indent: 82,
                      endIndent: 16,
                      color: SpyceColors.dark700.withValues(alpha: 0.55),
                    ),
                    itemBuilder: (context, i) {
                      final c = activeChats[i];
                      final time = _formatWhatsAppTime(c.updatedAt);
                      final displayName = c.displayUsername;
                      final hasMsg = c.lastMessage?.isNotEmpty == true;
                      return InkWell(
                        onTap: () async {
                          final nowUtc = DateTime.now().toUtc();
                          final msgUtc = c.updatedAt?.toUtc();
                          final openedAt =
                              (msgUtc != null && msgUtc.isAfter(nowUtc))
                              ? msgUtc
                              : nowUtc;
                          unawaited(
                            ChatLocalStore.instance.markConversationOpened(
                              c.id,
                              at: openedAt,
                            ),
                          );
                          if (c.unreadCount > 0 && mounted) {
                            final updated = items
                                .map(
                                  (x) => x.id == c.id
                                      ? x.copyWith(unreadCount: 0)
                                      : x,
                                )
                                .toList();
                            setState(() {
                              items = updated;
                            });
                            ref.read(hasUnreadChatProvider.notifier).state =
                                updated.any((x) => x.unreadCount > 0);
                          }
                          await context.push(
                            '/app/chat/${c.id}',
                            extra: {
                              'title': displayName,
                              'peerUserId': c.peerUserId,
                              'peerImage': c.peerImage,
                              'isOnline': c.isOnline,
                              'lastSeen': c.lastSeen,
                            },
                          );

                          if (!mounted) return;
                          final returnNow = DateTime.now().toUtc();
                          final returnAt =
                              (msgUtc != null && msgUtc.isAfter(returnNow))
                              ? msgUtc
                              : returnNow;
                          await ChatLocalStore.instance.markConversationOpened(
                            c.id,
                            at: returnAt,
                          );
                          await _rememberLocalPreview(c.id);
                          if (!mounted) return;
                          setState(() => items = _applyLocalPreview(items));
                          _load(silent: true);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 11,
                          ),
                          child: Row(
                            children: [
                              GestureDetector(
                                onTap: () {
                                  final id = c.peerUserId;
                                  if (id == null || id.isEmpty) return;
                                  context.push(
                                    '/app/user/$id',
                                    extra: {
                                      'title': displayName,
                                      'image': c.peerImage,
                                      'fromChat': true,
                                    },
                                  );
                                },
                                child: NetworkAvatar(
                                  url: c.peerImage,
                                  name: displayName,
                                  size: 54,
                                  online:
                                      (c.peerUserId != null
                                          ? presenceMap[c.peerUserId!]?.isOnline
                                          : null) ??
                                      c.isOnline,
                                  ring: c.unreadCount > 0,
                                ),
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            displayName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: GoogleFonts.outfit(
                                              fontWeight: FontWeight.w700,
                                              fontSize: 16,
                                              color: SpyceColors.white,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          time,
                                          style: TextStyle(
                                            color: c.unreadCount > 0
                                                ? SpyceColors.chatFlame
                                                : SpyceColors.dark200,
                                            fontSize: 12,
                                            fontWeight: c.unreadCount > 0
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: _typingConvIds.contains(c.id)
                                              ? const _InlineTypingIndicator()
                                              : Text(
                                                  hasMsg
                                                      ? c.lastMessage!
                                                      : 'New match · Tap to say hi',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: c.unreadCount > 0
                                                        ? SpyceColors.white
                                                        : hasMsg
                                                        ? SpyceColors.dark100
                                                        : SpyceColors.chatFlame,
                                                    fontSize: 13.5,
                                                    fontWeight:
                                                        c.unreadCount > 0
                                                        ? FontWeight.w600
                                                        : FontWeight.w400,
                                                  ),
                                                ),
                                        ),
                                        if (c.unreadCount > 0) ...[
                                          const SizedBox(width: 8),
                                          Container(
                                            constraints: const BoxConstraints(
                                              minWidth: 22,
                                              minHeight: 22,
                                            ),
                                            alignment: Alignment.center,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: SpyceColors.chatFlame,
                                              borderRadius:
                                                  BorderRadius.circular(11),
                                            ),
                                            child: Text(
                                              c.unreadCount > 99
                                                  ? '99+'
                                                  : '${c.unreadCount}',
                                              textAlign: TextAlign.center,
                                              style: const TextStyle(
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w700,
                                                color: SpyceColors.white,
                                                height: 1.1,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }
}

class ChatThreadPage extends ConsumerStatefulWidget {
  const ChatThreadPage({
    super.key,
    required this.conversationId,
    this.title,
    this.peerUserId,
    this.peerImage,
    this.isOnline = false,
    this.lastSeen,
  });

  final String conversationId;
  final String? title;
  final String? peerUserId;
  final String? peerImage;
  final bool isOnline;
  final String? lastSeen;

  @override
  ConsumerState<ChatThreadPage> createState() => _ChatThreadPageState();
}

class _ChatThreadPageState extends ConsumerState<ChatThreadPage>
    with WidgetsBindingObserver {
  final _textCtrl = TextEditingController();
  final _inputFocus = FocusNode();
  final _scrollCtrl = ScrollController();
  final _picker = ImagePicker();
  List<ChatMessage> messages = [];
  bool loading = true;
  bool _loadFailed = false;
  bool uploadingMedia = false;

  /// Set when the chat was closed (blocked, unmatched) while it is open.
  bool _chatClosed = false;

  /// Messages go out one after the other so they arrive in the same order.
  Future<void> _sendQueue = Future<void>.value();

  /// Local ids that are being sent right now.
  final Set<String> _inFlight = {};
  bool _syncing = false;
  bool _wsWasConnected = false;
  ChatMessage? _replyingTo;
  String? _highlightedMessageId;
  Timer? _highlightTimer;
  Timer? _confessionExpiryTimer;
  ConversationItem? _resolvedConversation;
  final Map<String, GlobalKey> _messageKeys = {};
  final Set<String> _markedSeen = {};
  late bool _isOnline;
  String? _lastSeen;
  bool _myProfilePaused = false;
  bool _peerTyping = false;
  Timer? _peerTypingTimer;
  Timer? _myTypingStopTimer;
  DateTime? _lastTypingSentAt;
  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _wsHeartbeat;
  Timer? _wsReconnect;
  bool _disposed = false;
  StateController<String?>? _activeChatCtrl;

  String get _peerTitle {
    final supplied = widget.title?.trim();
    if (supplied != null &&
        supplied.isNotEmpty &&
        supplied.toLowerCase() != 'chat') {
      return supplied;
    }
    return _resolvedConversation?.displayUsername ?? 'Chat';
  }

  String? get _peerImage {
    final supplied = widget.peerImage?.trim();
    if (supplied != null && supplied.isNotEmpty) return supplied;
    return _resolvedConversation?.peerImage;
  }

  String? get _peerUserId =>
      widget.peerUserId ?? _resolvedConversation?.peerUserId;

  @override
  void initState() {
    super.initState();
    _activeChatCtrl = ref.read(activeChatConversationIdProvider.notifier);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed) {
        _activeChatCtrl?.state = widget.conversationId;
        final banner = ref.read(inAppDmBannerProvider);
        if (banner?.conversationId == widget.conversationId) {
          ref.read(inAppDmBannerProvider.notifier).state = null;
        }
        unawaited(LocalPush.clearMessagesForConversation(widget.conversationId));
      }
    });
    WidgetsBinding.instance.addObserver(this);
    _isOnline = widget.isOnline;
    _lastSeen = widget.lastSeen;
    _load();
    _checkMyPauseStatus();
    _refreshPeerPresence();
    _connectChatWs();
    _confessionExpiryTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && messages.any((m) => m.confessionReply != null)) {
        setState(() {});
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || _disposed) return;
    unawaited(_syncMessages());
    if (_ws == null) unawaited(_connectChatWs());
  }

  /// Fetch what arrived while the socket was not connected.
  Future<void> _syncMessages() async {
    if (_syncing || _disposed || loading) return;
    _syncing = true;
    try {
      final myId = ref.read(authControllerProvider).user?.id;
      final remote = await ref
          .read(chatRepositoryProvider)
          .getMessages(widget.conversationId, myId: myId);
      if (!mounted) return;
      final merged = await ChatLocalStore.instance.mergeAndSave(
        conversationId: widget.conversationId,
        local: messages,
        remote: remote,
        myId: myId,
      );
      if (!mounted) return;
      final before = messages.length;
      final atBottom = _isNearBottom;
      setState(() => messages = _keepNewer(merged));
      if (merged.length > before && atBottom) _jumpBottom();
      _markThreadOpened(merged);
      unawaited(_markIncomingSeen(merged));
    } catch (_) {
      // The next reconnect or a pull down tries again.
    } finally {
      _syncing = false;
    }
  }

  /// [merged] was built from a moment ago: keep what arrived since then.
  List<ChatMessage> _keepNewer(List<ChatMessage> merged) {
    final ids = {for (final m in merged) m.id};
    final clientIds = {
      for (final m in merged)
        if (m.clientMessageId != null) m.clientMessageId!,
    };
    final cutoff = DateTime.now().subtract(const Duration(minutes: 1));
    final extra = messages.where(
      (m) =>
          m.id.isNotEmpty &&
          !ids.contains(m.id) &&
          !clientIds.contains(m.id) &&
          (m.id.startsWith('local-') ||
              (m.createdAt?.isAfter(cutoff) ?? false)) &&
          !m.id.startsWith('local-confession-note-') &&
          !m.isCallLog,
    );
    if (extra.isEmpty) return merged;
    return [...merged, ...extra];
  }

  bool _wsConnecting = false;
  int _wsReconnectAttempt = 0;

  Future<void> _connectChatWs() async {
    if (_disposed || _ws != null || _wsConnecting) return;
    _wsConnecting = true;
    try {
      final ticket = await ref.read(authRepositoryProvider).getWsTicket();
      if (_disposed) return;
      if (ticket == null || ticket.isEmpty) {
        if (kDebugMode) debugPrint('[ChatWS] empty ticket — scheduling reconnect');
        _scheduleWsReconnect();
        return;
      }
      final url = Env.chatWs(widget.conversationId, ticket);
      final channel = WebSocketChannel.connect(Uri.parse(url));
      _ws = channel;
      await channel.ready.timeout(const Duration(seconds: 10));
      if (_disposed) {
        channel.sink.close();
        return;
      }
      _wsReconnectAttempt = 0;
      if (kDebugMode) debugPrint('[ChatWS] connected conv=${widget.conversationId}');
      await _wsSub?.cancel();
      _wsSub = channel.stream.listen(
        _onWsFrame,
        onError: (Object e) {
          if (kDebugMode) debugPrint('[ChatWS] stream error: $e');
          _scheduleWsReconnect();
        },
        onDone: () {
          if (kDebugMode) debugPrint('[ChatWS] closed code=${channel.closeCode} reason=${channel.closeReason}');
          _scheduleWsReconnect();
        },
      );
      if (_wsWasConnected) unawaited(_syncMessages());
      _wsWasConnected = true;
      _wsHeartbeat?.cancel();
      _wsHeartbeat = Timer.periodic(const Duration(seconds: 25), (_) {
        try {
          _ws?.sink.add(jsonEncode({'type': 'heartbeat'}));
        } catch (_) {}
      });
    } catch (e) {
      if (kDebugMode) debugPrint('[ChatWS] connect failed: $e');
      _scheduleWsReconnect();
    } finally {
      _wsConnecting = false;
    }
  }

  void _scheduleWsReconnect() {
    final oldSub = _wsSub;
    final oldWs = _ws;
    _wsSub = null;
    _ws = null;
    unawaited(oldSub?.cancel());
    try {
      oldWs?.sink.close();
    } catch (_) {}
    _wsHeartbeat?.cancel();
    _wsHeartbeat = null;
    if (_disposed) return;
    _wsReconnect?.cancel();
    final delaySec = (2 << _wsReconnectAttempt).clamp(2, 30);
    if (_wsReconnectAttempt < 4) _wsReconnectAttempt += 1;
    _wsReconnect = Timer(Duration(seconds: delaySec), () {
      if (!_disposed && _ws == null) {
        unawaited(_connectChatWs());
      }
    });
  }

  void _onWsFrame(dynamic raw) {
    if (!mounted || raw is! String) return;
    if (kDebugMode) debugPrint('[ChatDebug][WS][raw] $raw');
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      data = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }

    final type = data['type']?.toString();
    if (type == 'message') {
      final myId = ref.read(authControllerProvider).user?.id;
      final incoming = ChatMessage.fromJson(data, myId: myId);
      _debugLogMessage('WS', incoming, myId);
      if (incoming.id.isEmpty) return;

      if (ChatLocalStore.isConfessionAcceptedPlaceholder(incoming.text)) {
        unawaited(() async {
          final resolved = await ChatLocalStore.instance
              .attachConfessionContexts(
                widget.conversationId,
                [incoming],
                myId: myId,
              );
          if (!mounted || resolved.isEmpty) return;
          final msg = resolved.first;
          final hadSameId = messages.any((m) => m.id == msg.id);
          setState(() {
            messages = upsertIncomingWsMessage(messages, msg);
          });
          unawaited(
            ChatLocalStore.instance.save(widget.conversationId, messages),
          );
          _markThreadOpened(messages);
          if (!hadSameId) _jumpBottom(onlyIfNear: true);
        }());
        return;
      }

      final hadSameId = messages.any((m) => m.id == incoming.id);
      setState(() {
        if (!incoming.isMe) {
          _peerTyping = false;
          _peerTypingTimer?.cancel();
        }
        messages = upsertIncomingWsMessage(messages, incoming);
      });
      unawaited(ChatLocalStore.instance.save(widget.conversationId, messages));
      _markThreadOpened(messages);
      if (!hadSameId) {
        _jumpBottom(onlyIfNear: !incoming.isMe);
      }
      if (!incoming.isMe && !incoming.isMedia) {
        unawaited(_markIncomingSeen([incoming]));
      }
    } else if (type == 'message_update' || type == 'message_deleted') {
      final msgId = (data['message_id'] ?? data['id'])?.toString();
      if (msgId == null || msgId.isEmpty) return;
      final rawSeen = data['is_seen'] ?? data['seen'];
      final bool? isSeen = rawSeen is bool
          ? rawSeen
          : (data['seen_at'] != null || data['read_at'] != null ? true : null);
      final bool? isDeleted =
          (type == 'message_deleted' || data['is_deleted'] == true)
          ? true
          : (data['is_deleted'] is bool ? data['is_deleted'] as bool : null);
      if (isSeen == null && isDeleted == null) return;
      final next = applyMessageUpdate(
        messages,
        messageId: msgId,
        isSeen: isSeen,
        isDeleted: isDeleted,
      );
      if (identical(next, messages)) return;
      setState(() {
        messages = next;
      });
      unawaited(ChatLocalStore.instance.save(widget.conversationId, messages));
    } else if (type == 'messages_read') {
      final myId = ref.read(authControllerProvider).user?.id;
      if (data['reader_id']?.toString() == myId) return;
      final ids = data['message_ids'];
      if (ids is! List) return;
      var next = messages;
      for (final id in ids) {
        next = applyMessageSeenUpdate(
          next,
          messageId: id.toString(),
          isSeen: true,
        );
      }
      if (identical(next, messages)) return;
      setState(() => messages = next);
      unawaited(ChatLocalStore.instance.save(widget.conversationId, messages));
    } else if (type == 'partner_left' || type == 'conversation_restricted') {
      setState(() {
        _chatClosed = true;
        _peerTyping = false;
      });
      ref.read(chatListRefreshProvider.notifier).state++;
    } else if (type == 'typing') {
      final senderId = data['user_id']?.toString();
      final myId = ref.read(authControllerProvider).user?.id;
      if (kDebugMode) {
        debugPrint('[Typing][RX] status=${data['status']} sender=$senderId me=$myId');
      }
      if (senderId != null && myId != null && senderId == myId) return;
      final status = data['status']?.toString().toLowerCase();
      _peerTypingTimer?.cancel();
      if (status == 'start') {
        if (!_peerTyping) {
          final shouldScroll = _isNearBottom;
          setState(() => _peerTyping = true);
          if (shouldScroll) {
            _jumpBottom();
            // Follow the AnimatedSize expansion so the last message stays
            // clearly visible above the typing bubble.
            Future.delayed(const Duration(milliseconds: 240), () {
              if (!_disposed && mounted && _peerTyping && _isNearBottom) {
                _jumpBottom();
              }
            });
          }
        }
        _peerTypingTimer = Timer(const Duration(seconds: 5), () {
          if (mounted && _peerTyping) {
            setState(() => _peerTyping = false);
          }
        });
      } else if (status == 'stop' && _peerTyping) {
        setState(() => _peerTyping = false);
      }
    }
  }

  void _emitTyping(String status) {
    final ws = _ws;
    if (ws == null) {
      if (kDebugMode) debugPrint('[Typing][TX] skipped status=$status (ws is null)');
      return;
    }
    try {
      ws.sink.add(jsonEncode({'type': 'typing', 'status': status}));
      if (kDebugMode) debugPrint('[Typing][TX] sent status=$status');
    } catch (e) {
      if (kDebugMode) debugPrint('[Typing][TX] failed status=$status err=$e');
    }
  }

  void _onComposerChanged(String value) {
    if (_myProfilePaused) return;
    final hasText = value.trim().isNotEmpty;
    if (!hasText) {
      _myTypingStopTimer?.cancel();
      _myTypingStopTimer = null;
      _emitTyping('stop');
      _lastTypingSentAt = null;
      return;
    }
    final now = DateTime.now();
    if (_lastTypingSentAt == null ||
        now.difference(_lastTypingSentAt!) >
            const Duration(milliseconds: 2500)) {
      _lastTypingSentAt = now;
      _emitTyping('start');
    }
    _myTypingStopTimer?.cancel();
    _myTypingStopTimer = Timer(const Duration(seconds: 3), () {
      _lastTypingSentAt = null;
      _emitTyping('stop');
    });
  }

  /// Re-fetch conversation list presence for this peer (fresh online/last_seen).
  Future<void> _refreshPeerPresence() async {
    try {
      final list = await ref.read(chatRepositoryProvider).getConversations();
      if (!mounted) return;
      ref.read(peerPresenceProvider.notifier).updateFromConversations(list);
      ConversationItem? match;
      for (final conversation in list) {
        if (conversation.id == widget.conversationId) {
          match = conversation;
          break;
        }
      }
      final peerId = widget.peerUserId;
      if (match == null && peerId != null && peerId.isNotEmpty) {
        for (final conversation in list) {
          if (conversation.peerUserId == peerId) {
            match = conversation;
            break;
          }
        }
      }
      if (match == null || !mounted) return;
      final resolved = match;
      setState(() {
        _resolvedConversation = resolved;
        _isOnline = resolved.isOnline;
        _lastSeen = resolved.lastSeen ?? _lastSeen;
      });
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    if (_activeChatCtrl?.state == widget.conversationId) {
      _activeChatCtrl?.state = null;
    }
    _highlightTimer?.cancel();
    _confessionExpiryTimer?.cancel();
    _peerTypingTimer?.cancel();
    _myTypingStopTimer?.cancel();
    if (_lastTypingSentAt != null) {
      _emitTyping('stop');
    }
    _wsHeartbeat?.cancel();
    _wsReconnect?.cancel();
    _wsSub?.cancel();
    try {
      _ws?.sink.close();
    } catch (_) {}
    _ws = null;
    _textCtrl.dispose();
    _inputFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final myId = ref.read(authControllerProvider).user?.id;
    final store = ChatLocalStore.instance;

    // 1) Show the locally cached history immediately while the server loads.
    // A message still marked "sending" here was cut off when the app closed:
    // show it as failed so it can be sent again.
    final cached = [
      for (final m in await store.load(widget.conversationId, myId: myId))
        m.localStatus == ChatSendStatus.sending && !_inFlight.contains(m.id)
            ? m.copyWith(localStatus: ChatSendStatus.failed)
            : m,
    ];
    if (mounted && cached.isNotEmpty) {
      for (final message in cached) {
        _debugLogMessage('CACHE', message, myId);
      }
      setState(() {
        messages = cached;
        loading = false;
      });
      _jumpBottom();
    }

    // 2) Soft-sync with server for newer messages (like WhatsApp)
    try {
      final remote = await ref
          .read(chatRepositoryProvider)
          .getMessages(widget.conversationId, myId: myId);
      final merged = await store.mergeAndSave(
        conversationId: widget.conversationId,
        local: messages.isNotEmpty ? messages : cached,
        remote: remote,
        myId: myId,
      );
      if (!mounted) return;
      for (final message in merged) {
        _debugLogMessage('MERGED', message, myId);
      }
      setState(() {
        messages = _keepNewer(merged);
        loading = false;
        _loadFailed = false;
      });
      _jumpBottom();
      _markThreadOpened(merged);
      _markIncomingSeen(merged);
      unawaited(_verifyActiveConfessionReplies(merged));
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.isSubscriptionRequired) {
        _showSubscriptionSnackBar(context);
      }
      setState(() {
        loading = false;
        _loadFailed = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        loading = false;
        _loadFailed = true;
      });
    }
  }

  void _debugLogMessage(String source, ChatMessage message, String? myId) {
    if (!kDebugMode) return;
    debugPrint(
      '[ChatDebug][$source] id=${message.id} sender_id=${message.senderId} '
      'is_me=${message.isMe} '
      'current_user_id=${myId ?? "unknown"} '
      'type=${message.confessionReply != null ? "confession_reply" : message.messageType} '
      'conversation_id=${message.conversationId} '
      'created_at=${message.createdAt?.toIso8601String()}',
    );
  }

  /// Pull newly recorded call history logs from device storage right after a
  /// call ends so the call card appears in chat immediately.
  Future<void> _refreshLocalCallLogs() async {
    final myId = ref.read(authControllerProvider).user?.id;
    final stored = await ChatLocalStore.instance.load(
      widget.conversationId,
      myId: myId,
    );
    if (!mounted) return;
    final prevLen = messages.length;
    final merged = dedupeChatMessages([...messages, ...stored])
      ..sort((a, b) {
        final aT = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bT = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return aT.compareTo(bT);
      });
    setState(() {
      messages = merged;
      loading = false;
    });
    if (merged.length > prevLen) {
      _jumpBottom();
    }
  }

  /// Re-check locally recorded deleted confessions and collapse any matching
  /// active banners immediately (used when a confession is deleted while a
  /// chat thread is already open).
  Future<void> _reapplyDeletedConfessions() async {
    if (!mounted || messages.isEmpty) return;
    final store = ChatLocalStore.instance;
    final myId = ref.read(authControllerProvider).user?.id;
    final deletedIds = await store.getDeletedConfessionIds();
    final reloaded = await store.load(widget.conversationId, myId: myId);
    final deletedMsgIds = <String>{
      for (final m in reloaded)
        if (m.confessionReply?.isDeleted == true && m.id.isNotEmpty) m.id,
    };
    if (!mounted) return;
    var changed = false;
    final next = messages.map((m) {
      final r = m.confessionReply;
      if (r == null || r.isDeleted) return m;
      final hitByConfessionId =
          r.confessionId.isNotEmpty &&
          deletedIds.contains(r.confessionId.trim());
      final hitByMsg = deletedMsgIds.contains(m.id);
      if (!hitByConfessionId && !hitByMsg) return m;
      changed = true;
      return m.copyWith(confessionReply: r.markDeleted());
    }).toList();
    if (changed) {
      setState(() => messages = next);
      unawaited(store.save(widget.conversationId, next));
    }
  }

  /// Close the banner of replies to MY confessions that I deleted elsewhere.
  /// Nothing can be said about somebody else's confession: it is missing from
  /// the feed for many reasons (distance, blocks, filters).
  Future<void> _verifyActiveConfessionReplies(List<ChatMessage> list) async {
    final now = DateTime.now();
    final ids = <String>{
      for (final m in list)
        if (!m.isMe &&
            m.confessionReply != null &&
            !m.confessionReply!.isDeleted &&
            m.confessionReply!.confessionId.trim().isNotEmpty &&
            !m.confessionReply!.isExpiredAt(now, messageCreatedAt: m.createdAt))
          m.confessionReply!.confessionId.trim(),
    };
    if (ids.isEmpty) return;
    try {
      final mine = await ref.read(socialRepositoryProvider).getMine();
      final live = <String>{for (final p in mine) p.id};
      // The list holds the newest 50; older ones cannot be judged.
      if (mine.length >= 50) return;
      final gone = ids.difference(live);
      if (gone.isEmpty) return;
      await ChatLocalStore.instance.markConfessionDeleted(confessionIds: gone);
      await _reapplyDeletedConfessions();
    } catch (_) {
      // Keep the banners when the server cannot be asked.
    }
  }

  void _markThreadOpened(List<ChatMessage> list) {
    var stamp = DateTime.now().toUtc();
    for (final m in list) {
      final t = m.createdAt?.toUtc();
      if (t != null && t.isAfter(stamp)) {
        stamp = t;
      }
    }
    unawaited(
      ChatLocalStore.instance.markConversationOpened(
        widget.conversationId,
        at: stamp,
      ),
    );
  }

  /// Mark unread *text* messages as seen using a single bulk request.
  /// Media is only marked when the user opens it (view-once must not auto-delete).
  Future<void> _markIncomingSeen(List<ChatMessage> list) async {
    final pendingIds = <String>[];
    for (final m in list) {
      if (m.isMe || m.isSeen || m.id.isEmpty || m.id.startsWith('local-')) {
        continue;
      }
      // Never auto-open / auto-delete media
      if (m.isMedia) continue;
      if (_markedSeen.contains(m.id)) continue;
      pendingIds.add(m.id);
    }
    if (pendingIds.isEmpty) return;

    _markedSeen.addAll(pendingIds);
    try {
      await ref
          .read(chatRepositoryProvider)
          .markConversationRead(widget.conversationId);
    } catch (_) {
      _markedSeen.removeAll(pendingIds);
    }
  }

  void _openPeerProfile() {
    final id = _peerUserId;
    if (id == null || id.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Profile unavailable for this chat')),
      );
      return;
    }
    context.push(
      '/app/user/$id',
      extra: {
        'title': _peerTitle,
        'image': _peerImage,
        'fromChat': true,
      },
    );
  }

  bool get _isNearBottom =>
      !_scrollCtrl.hasClients ||
      _scrollCtrl.position.maxScrollExtent - _scrollCtrl.position.pixels < 160;

  /// With [onlyIfNear] somebody reading older messages is not pulled down.
  void _jumpBottom({bool onlyIfNear = false}) {
    if (onlyIfNear && !_isNearBottom) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && _scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
      }
    });
  }

  GlobalKey _keyForMessage(String id) {
    return _messageKeys.putIfAbsent(id, () => GlobalKey());
  }

  void _startReply(ChatMessage m) {
    if (m.id.isEmpty) return;
    setState(() => _replyingTo = m);
    _inputFocus.requestFocus();
  }

  void _cancelReply() {
    if (_replyingTo == null) return;
    setState(() => _replyingTo = null);
  }

  ChatReplyPreview _replyPreviewFromMessage(ChatMessage m) {
    final senderName = m.isMe
        ? (ref.read(viewerUsernameProvider) ?? 'You')
        : _peerTitle;
    final preview = m.isMedia
        ? (m.isVideo ? '🎥 Video' : '📷 Photo')
        : m.text;
    return ChatReplyPreview(
      messageId: m.id,
      senderId: m.senderId,
      senderName: senderName,
      text: preview,
      messageType: m.messageType,
    );
  }

  String _resolveReplySender(ChatReplyPreview reply, String? myId) {
    if (myId != null &&
        myId.isNotEmpty &&
        reply.senderId != null &&
        reply.senderId == myId) {
      return 'You';
    }
    final name = reply.senderName?.trim();
    if (name != null && name.isNotEmpty) return name;
    final match = _findMessageById(reply.messageId);
    if (match != null) {
      return match.isMe ? 'You' : _peerTitle;
    }
    return _peerTitle;
  }

  String _formatPeerHandle(String? raw) {
    return displayChatName(raw, fallback: 'Match');
  }

  String _resolveReplyHeader(
    ChatMessage m,
    ChatReplyPreview reply,
    String? myId,
  ) {
    final targetSender = _resolveReplySender(reply, myId);
    final repliedToMe = targetSender == 'You';
    final peerHandle = _formatPeerHandle(
      repliedToMe ? _peerTitle : (reply.senderName ?? _peerTitle),
    );
    if (m.isMe) {
      return repliedToMe ? 'Replying to yourself' : 'Replying to $peerHandle';
    }
    return repliedToMe ? 'Replied to you' : 'Replied to themselves';
  }

  bool _shouldShowDateHeader(int index) {
    final curr = messages[index].createdAt?.toLocal();
    if (curr == null) return false;
    for (var j = index - 1; j >= 0; j--) {
      final prev = messages[j].createdAt?.toLocal();
      if (prev != null) {
        return curr.year != prev.year ||
            curr.month != prev.month ||
            curr.day != prev.day;
      }
    }
    return true;
  }

  String _formatDayDateHeader(DateTime dt) {
    return DateFormat('EEE, d MMM').format(dt.toLocal()).toUpperCase();
  }

  String _resolveReplyText(ChatReplyPreview reply) {
    if (reply.text.trim().isNotEmpty || reply.messageType != 'text') {
      return reply.previewText;
    }
    final match = _findMessageById(reply.messageId);
    if (match != null) {
      return match.isMedia
          ? (match.isVideo ? '🎥 Video' : '📷 Photo')
          : match.text;
    }
    return reply.previewText;
  }

  ChatMessage? _findMessageById(String id) {
    if (id.isEmpty) return null;
    for (final m in messages) {
      if (m.id == id) return m;
    }
    return null;
  }

  /// Only messages near the screen are built. Scroll towards the wanted one
  /// until it exists.
  Future<bool> _bringIntoView(String messageId) async {
    final target = messages.indexWhere((m) => m.id == messageId);
    if (target < 0 || !_scrollCtrl.hasClients) return false;
    for (var step = 0; step < 40; step++) {
      if (_disposed || !_scrollCtrl.hasClients) return false;
      if (_messageKeys[messageId]?.currentContext != null) return true;
      final firstBuilt = messages.indexWhere(
        (m) => _messageKeys[m.id]?.currentContext != null,
      );
      final pos = _scrollCtrl.position;
      final by = pos.viewportDimension * 0.9;
      final next = (target < firstBuilt ? pos.pixels - by : pos.pixels + by)
          .clamp(pos.minScrollExtent, pos.maxScrollExtent)
          .toDouble();
      if (next == pos.pixels) return false;
      _scrollCtrl.jumpTo(next);
      await WidgetsBinding.instance.endOfFrame;
    }
    return false;
  }

  Future<void> _jumpToMessage(String messageId) async {
    if (messageId.isEmpty) return;
    final found = await _bringIntoView(messageId);
    if (!mounted) return;
    if (!found) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('This message is no longer available.')),
      );
      return;
    }
    final key = _messageKeys[messageId];
    final ctx = key?.currentContext;
    if (ctx != null && ctx.mounted) {
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOut,
        alignment: 0.35,
      );
    }
    _highlightTimer?.cancel();
    setState(() => _highlightedMessageId = messageId);
    _highlightTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted && _highlightedMessageId == messageId) {
        setState(() => _highlightedMessageId = null);
      }
    });
  }

  Future<void> _checkMyPauseStatus() async {
    try {
      final me = await ref.read(profileRepositoryProvider).getMyProfile();
      if (!mounted || _disposed) return;
      if (_myProfilePaused != me.isPaused) {
        setState(() => _myProfilePaused = me.isPaused);
      }
    } catch (_) {}
  }

  Future<void> _send() async {
    if (_myProfilePaused) return;
    final text = _textCtrl.text.trim();
    if (text.isEmpty || _chatClosed) return;
    _myTypingStopTimer?.cancel();
    _myTypingStopTimer = null;
    if (_lastTypingSentAt != null) {
      _lastTypingSentAt = null;
      _emitTyping('stop');
    }
    final myId = ref.read(authControllerProvider).user?.id ?? 'me';
    final clientMessageId = 'local-${const Uuid().v4()}';
    final replyPreview = _replyingTo != null
        ? _replyPreviewFromMessage(_replyingTo!)
        : null;
    final optimistic = ChatMessage(
      id: clientMessageId,
      conversationId: widget.conversationId,
      senderId: myId,
      text: text,
      createdAt: DateTime.now(),
      isMe: true,
      clientMessageId: clientMessageId,
      localStatus: ChatSendStatus.sending,
      replyTo: replyPreview,
    );
    _debugLogMessage('SEND_OPTIMISTIC', optimistic, myId);
    setState(() {
      messages = [...messages, optimistic];
      _replyingTo = null;
      _textCtrl.clear();
    });
    _jumpBottom();
    // Persist optimistic immediately (device-first like WhatsApp)
    _inFlight.add(optimistic.id);
    await ChatLocalStore.instance.append(widget.conversationId, optimistic);
    _enqueue(optimistic);
  }

  void _enqueue(ChatMessage message) {
    _inFlight.add(message.id);
    _sendQueue = _sendQueue
        .then((_) => _disposed ? null : _deliver(message))
        .catchError((_) {})
        .whenComplete(() => _inFlight.remove(message.id));
  }

  /// Send a failed message again. The server knows its client id, so it can
  /// never arrive twice.
  Future<void> _retryMessage(ChatMessage m) async {
    if (_inFlight.contains(m.id) || _chatClosed) return;
    if (m.isMedia) {
      final path = m.mediaUrl;
      if (path == null || !_isLocalMedia(path) || !await File(path).exists()) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'The file is no longer on this phone. Please choose it again.',
            ),
          ),
        );
        return;
      }
      if (!mounted || uploadingMedia) return;
      await _uploadMedia(path, m.messageType, retry: m);
      return;
    }
    final again = m.copyWith(localStatus: ChatSendStatus.sending);
    setState(() {
      messages = [for (final x in messages) x.id == m.id ? again : x];
    });
    _enqueue(again);
  }

  Future<void> _discardMessage(ChatMessage m) async {
    setState(() => messages = messages.where((x) => x.id != m.id).toList());
    await ChatLocalStore.instance.save(widget.conversationId, messages);
  }

  Future<void> _showFailedOptions(ChatMessage m) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: SpyceColors.dark800,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text(
                'This message was not sent.',
                style: TextStyle(color: SpyceColors.dark100),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.refresh, color: SpyceColors.chatFlame),
              title: const Text('Try again'),
              onTap: () => Navigator.pop(ctx, 'retry'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (choice == 'retry') await _retryMessage(m);
    if (choice == 'delete') await _discardMessage(m);
  }

  Future<void> _deliver(ChatMessage optimistic) async {
    final text = optimistic.text;
    final replyPreview = optimistic.replyTo;
    final myId = optimistic.senderId;
    try {
      final sent = await ref
          .read(chatRepositoryProvider)
          .sendMessage(
            widget.conversationId,
            text,
            myId: myId,
            clientMessageId: optimistic.id,
            replyTo: replyPreview,
          );
      _debugLogMessage('POST_RESPONSE', sent, myId);
      if (!mounted) return;
      final confirmed = sent.copyWith(
        isMe: true,
        localStatus: ChatSendStatus.sent,
        deliveredAt: sent.deliveredAt ?? DateTime.now(),
        replyTo: sent.replyTo ?? replyPreview,
      );
      setState(() {
        messages = reconcileSentMessage(
          messages,
          optimisticId: optimistic.id,
          confirmed: confirmed,
        );
      });
      await ChatLocalStore.instance.save(widget.conversationId, messages);
    } catch (e) {
      if (!mounted) return;
      final stillPending = messages.any((m) => m.id == optimistic.id);
      if (!stillPending) return;
      setState(() {
        messages = messages
            .map(
              (m) => m.id == optimistic.id
                  ? m.copyWith(localStatus: ChatSendStatus.failed)
                  : m,
            )
            .toList();
      });
      await ChatLocalStore.instance.save(widget.conversationId, messages);
      if (!mounted) return;
      if (e is ApiException) {
        if (e.isSubscriptionRequired) {
          _showSubscriptionSnackBar(context);
        } else {
          final msg = e.statusCode == 429
              ? 'Sending too fast — wait a moment and try again.'
              : e.message.trim().isNotEmpty
                  ? e.message.trim()
                  : 'Could not send message.';
          final messenger = ScaffoldMessenger.of(context);
          messenger.hideCurrentSnackBar();
          messenger.showSnackBar(
            SnackBar(
              backgroundColor: SpyceColors.dark800,
              duration: const Duration(seconds: 3),
              behavior: SnackBarBehavior.floating,
              dismissDirection: DismissDirection.horizontal,
              content: Text(
                msg,
                style: const TextStyle(color: SpyceColors.white),
              ),
            ),
          );
        }
      }
    }
  }

  Future<bool> _ensureMediaPermission(ImageSource source) async {
    if (source == ImageSource.camera) {
      final status = await Permission.camera.request();
      if (!status.isGranted) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Camera permission is required')),
          );
        }
        return false;
      }
      return true;
    }
    // The system photo picker needs no permission.
    return true;
  }

  Future<void> _pickAndSendMedia() async {
    if (_myProfilePaused) {
      _showPausedSnackBar('send media');
      return;
    }
    if (uploadingMedia || _chatClosed) return;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: SpyceColors.dark800,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(
                Icons.photo_library_outlined,
                color: SpyceColors.chatFlame,
              ),
              title: const Text(
                'Photo from gallery',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () => Navigator.pop(ctx, 'image_gallery'),
            ),
            ListTile(
              leading: const Icon(
                Icons.photo_camera_outlined,
                color: SpyceColors.chatFlame,
              ),
              title: const Text(
                'Take photo',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () => Navigator.pop(ctx, 'image_camera'),
            ),
            ListTile(
              leading: const Icon(
                Icons.videocam_outlined,
                color: SpyceColors.teal,
              ),
              title: const Text(
                'Video from gallery',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () => Navigator.pop(ctx, 'video_gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.videocam, color: SpyceColors.teal),
              title: const Text(
                'Record video',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () => Navigator.pop(ctx, 'video_camera'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;

    final isVideo = choice.startsWith('video');
    final source = choice.endsWith('camera')
        ? ImageSource.camera
        : ImageSource.gallery;
    final allowed = await _ensureMediaPermission(source);
    if (!allowed || !mounted) return;

    XFile? file;
    try {
      if (isVideo) {
        file = await _picker.pickVideo(
          source: source,
          maxDuration: const Duration(minutes: 2),
        );
      } else {
        file = await _picker.pickImage(
          source: source,
          imageQuality: 90,
          maxWidth: 1600,
          maxHeight: 2000,
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(
          SnackBar(
            content: Text(
              source == ImageSource.camera
                  ? 'Could not open the camera.'
                  : 'Could not open your photos.',
            ),
          ),
        );
      }
      return;
    }
    if (file == null || !mounted) return;

    const maxVideoBytes = 15 * 1024 * 1024;
    if (isVideo) {
      final sizeBytes = await File(file.path).length();
      if (sizeBytes > maxVideoBytes) {
        final sizeMb = (sizeBytes / (1024 * 1024)).toStringAsFixed(1);
        if (mounted) {
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: SpyceColors.dark800,
              title: const Text(
                'Video too large',
                style: TextStyle(color: Colors.white),
              ),
              content: Text(
                'This video is $sizeMb MB. Videos must be 15 MB or smaller to send in chat.',
                style: const TextStyle(color: SpyceColors.dark100),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('OK'),
                ),
              ],
            ),
          );
        }
        return;
      }
    }

    var uploadPath = file.path;
    if (!isVideo) {
      final cropped = await showImageCropper(
        context,
        imageFile: File(file.path),
        title: 'Crop photo',
        confirmLabel: 'Send',
        initialAspectRatio: null,
      );
      if (cropped == null || !mounted) return;
      uploadPath = await _compressForUpload(cropped.path);
    }
    await _uploadMedia(
      uploadPath,
      isVideo ? 'view_once_video' : 'view_once',
    );
  }

  Future<String> _compressForUpload(String path) async {
    try {
      final before = await File(path).length();
      final target =
          '${Directory.systemTemp.path}${Platform.pathSeparator}chat_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final out = await FlutterImageCompress.compressAndGetFile(
        path,
        target,
        quality: 70,
        minWidth: 1080,
        minHeight: 1080,
        format: CompressFormat.jpeg,
      );
      if (out == null) return path;
      final after = await File(out.path).length();
      debugPrint(
        '[ChatMedia] compress: ${(before / 1024).round()} KB -> ${(after / 1024).round()} KB',
      );
      return out.path;
    } catch (e) {
      debugPrint('[ChatMedia] compress failed, sending original: $e');
      return path;
    }
  }

  /// Upload one photo or video. The bubble keeps its own id, which the server
  /// sends back, so two uploads at the same time never get mixed up.
  Future<void> _uploadMedia(
    String path,
    String messageType, {
    ChatMessage? retry,
  }) async {
    final isVideo = messageType.contains('video');
    final myId = ref.read(authControllerProvider).user?.id ?? 'me';
    final localId = retry?.id ?? 'local-media-${const Uuid().v4()}';
    final optimistic = ChatMessage(
      id: localId,
      conversationId: widget.conversationId,
      senderId: myId,
      text: isVideo ? '🎥 Video' : '📷 Photo',
      messageType: messageType,
      mediaUrl: path,
      createdAt: retry?.createdAt ?? DateTime.now(),
      isMe: true,
      clientMessageId: localId,
      localStatus: ChatSendStatus.sending,
    );
    _inFlight.add(localId);
    setState(() {
      messages = [...messages.where((m) => m.id != localId), optimistic];
      uploadingMedia = true;
    });
    _jumpBottom();
    await ChatLocalStore.instance.append(widget.conversationId, optimistic);

    try {
      final chat = ref.read(chatRepositoryProvider);
      final res = await chat.uploadMedia(
        widget.conversationId,
        path,
        messageType: messageType,
        clientMessageId: localId,
      );
      // The next file can go out while the server still checks this one.
      if (mounted) setState(() => uploadingMedia = false);
      final messageId = res['message_id']?.toString();

      // Normally the socket brings the finished message and removes the local
      // bubble. Look for it now and then in case the socket is down.
      for (var attempt = 0; attempt < (isVideo ? 20 : 10); attempt++) {
        await Future<void>.delayed(
          Duration(seconds: attempt == 0 ? 2 : 4),
        );
        if (!mounted) return;
        if (!_isStillSending(localId)) {
          _deleteTempUpload(path);
          return;
        }
        if (_ws != null && attempt.isEven) continue;
        try {
          final remote = await chat.getMessages(
            widget.conversationId,
            myId: myId,
          );
          if (!mounted) return;
          final done = remote.where(
            (m) =>
                m.clientMessageId == localId ||
                (messageId != null && m.id == messageId),
          );
          if (done.isNotEmpty) {
            setState(() {
              messages = reconcileSentMessage(
                messages,
                optimisticId: localId,
                confirmed: done.first.copyWith(
                  isMe: true,
                  localStatus: ChatSendStatus.sent,
                ),
              );
            });
            await ChatLocalStore.instance.save(widget.conversationId, messages);
            _deleteTempUpload(path);
            return;
          }
        } catch (_) {}
      }
      _markUploadFailed(localId, 'This could not be sent. Please try again.');
    } catch (e) {
      _markUploadFailed(localId, ApiException.describe(e));
    } finally {
      _inFlight.remove(localId);
      if (mounted) setState(() => uploadingMedia = false);
    }
  }

  bool _isStillSending(String localId) => messages.any(
    (m) => m.id == localId && m.localStatus == ChatSendStatus.sending,
  );

  void _onMediaFailed(
    ({String conversationId, String? messageId, String? clientId, String text})
    failure,
  ) {
    final id = failure.clientId;
    if (id != null) _markUploadFailed(id, failure.text);
  }

  void _markUploadFailed(String localId, String text) {
    if (!mounted || !_isStillSending(localId)) return;
    setState(() {
      messages = [
        for (final m in messages)
          m.id == localId
              ? m.copyWith(localStatus: ChatSendStatus.failed)
              : m,
      ];
    });
    unawaited(ChatLocalStore.instance.save(widget.conversationId, messages));
    _snack(text);
  }

  /// Copies made for the upload; the original stays where it is.
  void _deleteTempUpload(String path) {
    if (!path.startsWith(Directory.systemTemp.path)) return;
    unawaited(File(path).delete().then((_) {}, onError: (_) {}));
  }

  bool _isNetworkMedia(String? url) {
    if (url == null || url.isEmpty) return false;
    return url.startsWith('http://') || url.startsWith('https://');
  }

  bool _isLocalMedia(String? url) {
    if (url == null || url.isEmpty) return false;
    if (_isNetworkMedia(url) || url.startsWith('file://')) return false;
    // Device path (Android/iOS/macOS)
    return url.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(url);
  }

  bool _needsApiAuthHeaders(String url) {
    final uri = Uri.tryParse(url);
    final apiUri = Uri.tryParse(Env.apiBaseUrl);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    final apiHost = apiUri?.host.toLowerCase() ?? '';
    final isOurHost =
        (apiHost.isNotEmpty && host == apiHost) ||
        host.endsWith('spycenow.com');
    if (!isOurHost) return false;
    final q = uri.query.toLowerCase();
    // Presigned AWS/R2/GCS URLs reject requests that also carry Authorization.
    if (q.contains('x-amz-') || q.contains('x-goog-signature=')) {
      return false;
    }
    return true;
  }

  /// One-time media: open with viewer-username watermark; after close, receiver
  /// marks seen (server deletes file + soft-deletes message) ONLY if the media
  /// actually loaded/played so failed loads don't burn the one-time message.
  Future<void> _openMedia(ChatMessage m) async {
    debugPrint(
      '[ChatMedia] Tap id=${m.id} type=${m.messageType} isMe=${m.isMe} '
      'status=${m.localStatus} deleted=${m.isDeleted} rawUrl=${m.mediaUrl}',
    );
    if (m.isDeleted) return;
    if (m.isMe) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('One-time media cannot be viewed after sending'),
          ),
        );
      }
      return;
    }
    if (m.localStatus == ChatSendStatus.sending) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Still uploading…')));
      }
      return;
    }

    var target = m;
    var url = resolveChatMediaUrl(target.mediaUrl) ?? target.mediaUrl;
    // If mediaUrl is missing on this message, do one quick refresh to fetch it.
    if ((url == null || url.isEmpty) && !target.id.startsWith('local-')) {
      try {
        final myId = ref.read(authControllerProvider).user?.id;
        final remote = await ref
            .read(chatRepositoryProvider)
            .getMessages(widget.conversationId, myId: myId);
        for (final rm in remote) {
          if (rm.id == target.id &&
              rm.mediaUrl != null &&
              rm.mediaUrl!.isNotEmpty) {
            target = rm;
            url = resolveChatMediaUrl(rm.mediaUrl) ?? rm.mediaUrl;
            break;
          }
        }
      } catch (_) {}
    }

    if (!mounted) return;
    if (url == null || url.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Not available yet. Pull down to refresh.'),
        ),
      );
      return;
    }

    final resolvedUrl = url;
    final stampName = ref.read(viewerUsernameProvider);
    final token = await ref.read(tokenStorageProvider).getAccessToken();
    final bearerHeaders = (token != null && token.isNotEmpty)
        ? <String, String>{'Authorization': 'Bearer $token'}
        : const <String, String>{};
    final preferAuth =
        !_isLocalMedia(resolvedUrl) && _needsApiAuthHeaders(resolvedUrl);
    var didView = false;

    if (!mounted) return;
    await ScreenGuard.block();
    if (!mounted) {
      await ScreenGuard.allow();
      return;
    }
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      barrierDismissible: true,
      builder: (ctx) => _OneTimeMediaDialog(
        url: resolvedUrl,
        isVideo: target.isVideo,
        isLocal: _isLocalMedia(resolvedUrl),
        authHeaders: bearerHeaders,
        preferAuthHeaders: preferAuth,
        viewerUsername: stampName,
        onViewed: () => didView = true,
      ),
    ).whenComplete(ScreenGuard.allow);

    // Receiver only: mark opened after close ONLY when media actually loaded/played.
    if (didView && !target.isMe && !target.id.startsWith('local-')) {
      await _consumeOneTimeMedia(target);
    }
  }

  Future<void> _consumeOneTimeMedia(ChatMessage m) async {
    // Keep the bubble in chat as "🔒 Photo opened" / "🔒 Video opened" forever.
    if (mounted) {
      setState(() {
        messages = messages
            .map(
              (x) => x.id == m.id
                  ? x.copyWith(
                      isDeleted: true,
                      isSeen: true,
                      clearMediaUrl: true,
                    )
                  : x,
            )
            .toList();
      });
      await ChatLocalStore.instance.save(widget.conversationId, messages);
    }
    // The server deletes the file on this call, so do not give up at once.
    final chat = ref.read(chatRepositoryProvider);
    _markedSeen.add(m.id);
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        await chat.markSeen(m.id);
        return;
      } catch (e) {
        if (e is ApiException && e.statusCode == 404) return; // already gone
        await Future<void>.delayed(Duration(seconds: 2 << attempt));
      }
    }
  }

  void _showPausedSnackBar(String action) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            'Your profile is paused. Resume it in Settings → Account Control to $action.',
          ),
        ),
      );
  }

  Future<void> _startCall(CallKind kind) async {
    if (_myProfilePaused) {
      _showPausedSnackBar('make calls');
      return;
    }
    final access = ref.read(subscriptionAccessProvider);
    final hasPremium = access.canMakeCalls
        ? true
        : (await ref.read(subscriptionAccessProvider.notifier).refresh())
              .canMakeCalls;
    if (!hasPremium) {
      if (!mounted) return;
      _snack('SPYCE Premium is required for voice and video calls.');
      context.push('/app/premium');
      return;
    }
    if (!mounted) return;
    final peerId = _peerUserId;
    if (peerId == null || peerId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('You cannot call this person right now.'),
        ),
      );
      return;
    }
    await ref
        .read(callControllerProvider.notifier)
        .startCall(
          peerUserId: peerId,
          kind: kind,
          peerName: _peerTitle,
          conversationId: widget.conversationId,
        );
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// After a block the chat is closed anyway; this only clears the inbox.
  Future<void> _leaveQuietly(ChatRepository chat) async {
    try {
      await chat.leaveConversation(widget.conversationId);
    } catch (_) {}
  }

  void _closeAfterLeaving(String? peerId) {
    if (!mounted) return;
    final prevSeq = ref.read(unmatchedPeerEventProvider)?.seq ?? 0;
    ref.read(unmatchedPeerEventProvider.notifier).state = (
      userId: peerId,
      username: _peerTitle,
      seq: prevSeq + 1,
    );
    ref.read(chatListRefreshProvider.notifier).state++;
    context.pop();
  }

  Future<({String reason, String details})?> _askReportReason({
    required String title,
    required String submitLabel,
  }) => showDialog<({String reason, String details})>(
    context: context,
    builder: (_) => _ReportDialog(title: title, submitLabel: submitLabel),
  );

  Future<void> _onMenu(String value) async {
    if (!mounted) return;
    final peerId = _peerUserId;
    final mod = ref.read(moderationRepositoryProvider);
    final chat = ref.read(chatRepositoryProvider);

    switch (value) {
      case 'leave':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Leave chat?'),
            content: const Text(
              'You will unmatch and this chat will be removed from your inbox.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text(
                  'Leave',
                  style: TextStyle(color: SpyceColors.pink),
                ),
              ),
            ],
          ),
        );
        if (ok != true) return;
        try {
          await chat.leaveConversation(widget.conversationId);
        } catch (e) {
          _snack('Could not leave the chat. ${ApiException.describe(e)}');
          return;
        }
        _closeAfterLeaving(peerId);
      case 'block':
        if (peerId == null) return;
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Block user?'),
            content: const Text(
              'They won’t be able to message or find you. You can unblock later in Settings.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text(
                  'Block',
                  style: TextStyle(color: SpyceColors.pink),
                ),
              ),
            ],
          ),
        );
        if (ok != true) return;
        try {
          await mod.blockUser(peerId);
        } catch (e) {
          _snack('Could not block. ${ApiException.describe(e)}');
          return;
        }
        await _leaveQuietly(chat);
        _snack('User blocked');
        _closeAfterLeaving(peerId);
      case 'report':
        if (peerId == null) return;
        final report = await _askReportReason(
          title: 'Report user',
          submitLabel: 'Submit',
        );
        if (report == null) return;
        try {
          await mod.reportUser(
            reportedUserId: peerId,
            reason: report.reason,
            description: report.details,
            targetType: 'USER_PROFILE',
            targetId: peerId,
          );
          _snack('Report submitted. Thank you.');
        } catch (e) {
          _snack('Report could not be sent. ${ApiException.describe(e)}');
        }
      case 'report_block':
        if (peerId == null) return;
        final report = await _askReportReason(
          title: 'Report and block',
          submitLabel: 'Report & block',
        );
        if (report == null) return;
        final bool reported;
        try {
          reported = await mod.reportAndBlock(
            reportedUserId: peerId,
            reason: report.reason,
            description: report.details,
          );
        } catch (e) {
          _snack('Could not block. ${ApiException.describe(e)}');
          return;
        }
        await _leaveQuietly(chat);
        _snack(
          reported
              ? 'Reported and blocked'
              : 'Blocked. The report could not be sent.',
        );
        _closeAfterLeaving(peerId);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(confessionDeletedRefreshProvider, (prev, next) {
      if (prev != next && mounted) {
        unawaited(_reapplyDeletedConfessions());
      }
    });
    ref.listen<int>(callLogRevisionProvider, (prev, next) {
      if (prev != next && mounted) {
        unawaited(_refreshLocalCallLogs());
      }
    });
    final sharedPresence = _peerUserId != null
        ? ref.watch(peerPresenceProvider)[_peerUserId!]
        : null;
    final headerOnline = sharedPresence?.isOnline ?? _isOnline;
    final headerLastSeen = sharedPresence != null
        ? (sharedPresence.isOnline
              ? 'Online'
              : (sharedPresence.lastSeen ?? _lastSeen))
        : _lastSeen;
    ref.listen(mediaFailureProvider, (prev, next) {
      if (next != null && next.conversationId == widget.conversationId) {
        _onMediaFailed(next);
      }
    });
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: GestureDetector(
          onTap: _openPeerProfile,
          behavior: HitTestBehavior.opaque,
          child: Row(
            children: [
              Stack(
                children: [
                  NetworkAvatar(
                    url: _peerImage,
                    name: _peerTitle,
                    size: 36,
                  ),
                  if (headerOnline)
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: Container(
                        width: 11,
                        height: 11,
                        decoration: BoxDecoration(
                          color: SpyceColors.online,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: SpyceColors.dark900,
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            displayChatName(_peerTitle, fallback: 'Chat'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: GoogleFonts.outfit(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        const Icon(
                          Icons.chevron_right_rounded,
                          size: 20,
                          color: Colors.white70,
                        ),
                      ],
                    ),
                    const SizedBox(height: 1),
                    Text(
                      PresenceLabels.display(
                        isOnline: headerOnline,
                        lastSeenLabel: headerLastSeen,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.dmSans(
                        color: headerOnline
                            ? SpyceColors.onlineSoft
                            : SpyceColors.dark200,
                        fontSize: 12,
                        fontWeight: headerOnline
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new, size: 18),
          onPressed: () => context.pop(),
        ),
        actions: [
          IconButton(
            tooltip: _myProfilePaused ? 'Profile paused' : 'Voice call',
            onPressed: () => _startCall(CallKind.voice),
            icon: Icon(
              Icons.call_outlined,
              color: _myProfilePaused ? SpyceColors.dark300 : null,
            ),
          ),
          IconButton(
            tooltip: _myProfilePaused ? 'Profile paused' : 'Video call',
            onPressed: () => _startCall(CallKind.video),
            icon: Icon(
              Icons.videocam_outlined,
              color: _myProfilePaused ? SpyceColors.dark300 : null,
            ),
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            color: SpyceColors.dark800,
            onSelected: _onMenu,
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: 'leave',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.logout, size: 20),
                  title: Text('Leave chat'),
                ),
              ),
              PopupMenuItem(
                value: 'block',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.block, size: 20),
                  title: Text('Block user'),
                ),
              ),
              PopupMenuItem(
                value: 'report',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.flag_outlined, size: 20),
                  title: Text('Report'),
                ),
              ),
              PopupMenuItem(
                value: 'report_block',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.gpp_bad_outlined, size: 20),
                  title: Text('Report & block'),
                ),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: loading
                ? const SpyceChatLoader(message: 'Loading conversation…')
                : _loadFailed && messages.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Could not load this chat.',
                          style: TextStyle(color: SpyceColors.dark100),
                        ),
                        TextButton(
                          onPressed: () {
                            setState(() => loading = true);
                            _load();
                          },
                          child: const Text('Try again'),
                        ),
                      ],
                    ),
                  )
                : RefreshIndicator(
                  onRefresh: _syncMessages,
                  child: messages.isEmpty
                      ? ListView(
                          controller: _scrollCtrl,
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.symmetric(horizontal: 28),
                          children: [
                            const SizedBox(height: 140),
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 56,
                                  height: 56,
                                  decoration: BoxDecoration(
                                    color: SpyceColors.chatFlame.withValues(
                                      alpha: 0.12,
                                    ),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: SpyceColors.chatFlame.withValues(
                                        alpha: 0.3,
                                      ),
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.chat_bubble_outline_rounded,
                                    color: SpyceColors.chatFlame,
                                    size: 26,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  'No messages yet',
                                  textAlign: TextAlign.center,
                                  style: GoogleFonts.dmSans(
                                    color: SpyceColors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  'Send a message to start or continue the conversation.',
                                  textAlign: TextAlign.center,
                                  style: GoogleFonts.dmSans(
                                    color: SpyceColors.dark100,
                                    fontSize: 13,
                                    height: 1.4,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        )
                      : ListView.builder(
                    controller: _scrollCtrl,
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: EdgeInsets.fromLTRB(
                      16,
                      12,
                      16,
                      _peerTyping ? 18 : 12,
                    ),
                    itemCount: messages.length,
                    itemBuilder: (context, i) {
                      final m = messages[i];
                      final myId = ref.read(authControllerProvider).user?.id;
                      final reply = m.replyTo;
                      final showDate = _shouldShowDateHeader(i);
                      final Widget bubble = m.isCallLog
                          ? _CallHistoryBubble(
                              key: _keyForMessage(m.id),
                              message: m,
                            )
                          : _SwipeToReply(
                              key: _keyForMessage(m.id),
                              onReply: () => _startReply(m),
                              child: _MessageBubble(
                                message: m,
                                highlighted: _highlightedMessageId == m.id,
                                replyHeader: reply != null
                                    ? _resolveReplyHeader(m, reply, myId)
                                    : null,
                                replyText: reply != null
                                    ? _resolveReplyText(reply)
                                    : null,
                                onTapReply: reply != null
                                    ? () => _jumpToMessage(reply.messageId)
                                    : null,
                                onOpenMedia: () => _openMedia(m),
                                onTapFailed: () => _showFailedOptions(m),
                              ),
                            );
                      final rowKey = ValueKey('chat-message-${m.id}');
                      if (!showDate) {
                        return KeyedSubtree(key: rowKey, child: bubble);
                      }
                      return KeyedSubtree(
                        key: rowKey,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              child: Center(
                                child: Text(
                                  _formatDayDateHeader(m.createdAt!),
                                  style: GoogleFonts.dmSans(
                                    color: SpyceColors.dark100,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 0.4,
                                  ),
                                ),
                              ),
                            ),
                            bubble,
                          ],
                        ),
                      );
                    },
                  ),
                ),
          ),
          SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedSize(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.bottomLeft,
                  child: _peerTyping
                      ? Container(
                          width: double.infinity,
                          color: SpyceColors.dark950,
                          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: _TypingIndicatorBubble(
                              avatarUrl: _peerImage,
                              name: _peerTitle,
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOut,
                  child: _replyingTo == null
                      ? const SizedBox.shrink()
                      : _ReplyPreviewBar(
                          senderName: _replyingTo!.isMe
                              ? 'Replying to yourself'
                              : 'Replying to ${_formatPeerHandle(_peerTitle)}',
                          previewText: _replyingTo!.isMedia
                              ? (_replyingTo!.isVideo
                                    ? '🎥 Video'
                                    : '📷 Photo')
                              : _replyingTo!.text,
                          onCancel: _cancelReply,
                        ),
                ),
                if (_chatClosed)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text(
                      'This chat is closed. You can no longer send messages.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: SpyceColors.dark100),
                    ),
                  )
                else if (_myProfilePaused)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0B0F17),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: const Color(0xFF615A56),
                        width: 1.0,
                      ),
                    ),
                    child: const Row(
                      children: [
                        Icon(
                          Icons.pause_circle_outline_rounded,
                          color: SpyceColors.chatFlame,
                          size: 20,
                        ),
                        SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Your profile is paused. Resume it in Settings → Account Control to send messages or make calls.',
                            style: TextStyle(
                              color: Colors.white70,
                              fontSize: 13,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: 'Send photo or video',
                          onPressed: uploadingMedia ? null : _pickAndSendMedia,
                          icon: const Icon(
                            Icons.attach_file_rounded,
                            color: SpyceColors.chatFlame,
                          ),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _textCtrl,
                            focusNode: _inputFocus,
                            style: const TextStyle(color: SpyceColors.white),
                            minLines: 1,
                            maxLines: 4,
                            decoration: const InputDecoration(
                              hintText: 'Message…',
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                            ),
                            onChanged: _onComposerChanged,
                            onSubmitted: (_) => _send(),
                          ),
                        ),
                        const SizedBox(width: 4),
                        IconButton.filled(
                          onPressed: _send,
                          style: IconButton.styleFrom(
                            backgroundColor: SpyceColors.chatFlame,
                            foregroundColor: SpyceColors.white,
                          ),
                          icon: const Icon(Icons.send_rounded),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// WhatsApp-style swipe-right gesture wrapper that drags a bubble right,
/// reveals a reply icon, triggers haptic feedback past threshold, and snaps back.
class _SwipeToReply extends StatefulWidget {
  const _SwipeToReply({
    super.key,
    required this.onReply,
    required this.child,
  });

  final VoidCallback onReply;
  final Widget child;

  @override
  State<_SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<_SwipeToReply>
    with SingleTickerProviderStateMixin {
  static const double _triggerDx = 48.0;
  static const double _maxDx = 72.0;

  double _dx = 0;
  bool _triggered = false;
  late final AnimationController _snapCtrl;
  Animation<double>? _snapAnim;

  @override
  void initState() {
    super.initState();
    _snapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    )..addListener(() {
        if (_snapAnim != null) {
          setState(() => _dx = _snapAnim!.value);
        }
      });
  }

  @override
  void dispose() {
    _snapCtrl.dispose();
    super.dispose();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (_snapCtrl.isAnimating) _snapCtrl.stop();
    final next = (_dx + details.delta.dx).clamp(0.0, _maxDx);
    if (next == _dx) return;
    if (!_triggered && next >= _triggerDx) {
      _triggered = true;
      HapticFeedback.mediumImpact();
    }
    setState(() => _dx = next);
  }

  void _snapBack({required bool fireReply}) {
    final shouldReply = fireReply && _triggered;
    _triggered = false;
    final start = _dx;
    if (start > 0) {
      _snapAnim = Tween<double>(
        begin: start,
        end: 0,
      ).animate(CurvedAnimation(parent: _snapCtrl, curve: Curves.easeOutCubic));
      _snapCtrl.forward(from: 0);
    }
    if (shouldReply) {
      widget.onReply();
    }
  }

  @override
  Widget build(BuildContext context) {
    final progress = (_dx / _triggerDx).clamp(0.0, 1.0);
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragUpdate: _onDragUpdate,
      onHorizontalDragEnd: (_) => _snapBack(fireReply: true),
      onHorizontalDragCancel: () => _snapBack(fireReply: false),
      child: Stack(
        alignment: Alignment.centerLeft,
        children: [
          if (_dx > 4)
            Positioned(
              left: 4,
              child: Opacity(
                opacity: progress,
                child: Transform.scale(
                  scale: 0.65 + (0.35 * progress),
                  child: Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: progress >= 1.0
                          ? SpyceColors.chatFlame.withValues(alpha: 0.22)
                          : SpyceColors.dark700,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.reply_rounded,
                      size: 18,
                      color: progress >= 1.0
                          ? SpyceColors.chatFlame
                          : SpyceColors.white,
                    ),
                  ),
                ),
              ),
            ),
          Transform.translate(
            offset: Offset(_dx, 0),
            child: widget.child,
          ),
        ],
      ),
    );
  }
}

/// WhatsApp-style reply banner shown above the chat input bar.
class _ReplyPreviewBar extends StatelessWidget {
  const _ReplyPreviewBar({
    required this.senderName,
    required this.previewText,
    required this.onCancel,
  });

  final String senderName;
  final String previewText;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
      decoration: BoxDecoration(
        color: SpyceColors.dark800,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: SpyceColors.dark600),
      ),
      child: Row(
        children: [
          Container(
            width: 3.5,
            height: 36,
            decoration: BoxDecoration(
              color: SpyceColors.chatFlame,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  displayChatName(senderName),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.dmSans(
                    color: SpyceColors.chatFlame,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  previewText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.dmSans(
                    color: SpyceColors.dark100,
                    fontSize: 12.5,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: onCancel,
            tooltip: 'Cancel reply',
            visualDensity: VisualDensity.compact,
            icon: const Icon(
              Icons.close_rounded,
              size: 18,
              color: SpyceColors.dark100,
            ),
          ),
        ],
      ),
    );
  }
}

/// Permanent in-chat call history bubble showing call type, direction, and
/// spoken duration (or missed / declined / cancelled status).
class _CallHistoryBubble extends StatelessWidget {
  const _CallHistoryBubble({super.key, required this.message});

  final ChatMessage message;

  @override
  Widget build(BuildContext context) {
    final m = message;
    final log = m.callLog;
    final isVideo = log?.isVideo ?? false;
    final isCompleted = log != null && log.isCompleted && log.durationSec > 0;
    final isMissedLike = !isCompleted;
    final isOutgoing = m.isMe;

    final String title;
    if (!isOutgoing &&
        isMissedLike &&
        (log == null || log.isMissed || log.isCancelled)) {
      title = isVideo ? 'Missed video call' : 'Missed voice call';
    } else {
      title = isVideo ? 'Video call' : 'Voice call';
    }

    final String subtitle;
    if (log != null && log.isCompleted && log.durationSec > 0) {
      subtitle = log.formattedDuration;
    } else if (log?.isDeclined == true) {
      subtitle = 'Declined';
    } else if (isOutgoing && log?.isCancelled == true) {
      subtitle = 'Cancelled';
    } else if (isOutgoing) {
      subtitle = 'No answer';
    } else {
      subtitle = 'Missed';
    }

    final IconData mainIcon;
    if (isMissedLike && !isOutgoing && !isVideo) {
      mainIcon = Icons.phone_missed_rounded;
    } else if (isVideo) {
      mainIcon = Icons.videocam_rounded;
    } else {
      mainIcon = Icons.call_rounded;
    }

    final IconData dirIcon = isOutgoing
        ? Icons.call_made_rounded
        : (isMissedLike
              ? Icons.call_missed_rounded
              : Icons.call_received_rounded);

    final Color accentColor = isMissedLike
        ? SpyceColors.error
        : SpyceColors.onlineSoft;
    final Color borderColor = isMissedLike
        ? SpyceColors.error.withValues(alpha: 0.32)
        : (isOutgoing
              ? SpyceColors.chatFlame.withValues(alpha: 0.42)
              : Colors.white.withValues(alpha: 0.1));

    final time = m.createdAt != null
        ? DateFormat.jm().format(m.createdAt!.toLocal())
        : '';

    return Align(
      alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.72,
        ),
        child: Column(
          crossAxisAlignment: isOutgoing
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: SpyceColors.dark700,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: borderColor, width: 1),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: accentColor.withValues(alpha: 0.16),
                    ),
                    child: Icon(mainIcon, color: accentColor, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.dmSans(
                            color: SpyceColors.white,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            height: 1.25,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(dirIcon, size: 13.5, color: accentColor),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.dmSans(
                                  color: isMissedLike
                                      ? SpyceColors.error.withValues(alpha: 0.9)
                                      : SpyceColors.dark100,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (time.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 3, left: 4, right: 4),
                child: Text(
                  time,
                  style: const TextStyle(
                    color: SpyceColors.dark200,
                    fontSize: 10,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Bubble with media support, quoted reply preview, + WhatsApp-style ticks.
/// Media never shows a thumbnail — only a distinct photo/video icon.
class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.onOpenMedia,
    required this.onTapFailed,
    this.highlighted = false,
    this.replyHeader,
    this.replyText,
    this.onTapReply,
  });

  final ChatMessage message;
  final VoidCallback onOpenMedia;
  final VoidCallback onTapFailed;
  final bool highlighted;
  final String? replyHeader;
  final String? replyText;
  final VoidCallback? onTapReply;

  @override
  Widget build(BuildContext context) {
    final m = message;
    final time = m.createdAt != null
        ? DateFormat.jm().format(m.createdAt!.toLocal())
        : '';
    final maxW = MediaQuery.of(context).size.width * 0.75;
    final isMediaIcon = m.isMedia && !m.isDeleted;
    final hasReply =
        m.replyTo != null && (replyText?.trim().isNotEmpty ?? false);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOut,
      padding: highlighted
          ? const EdgeInsets.symmetric(horizontal: 6, vertical: 4)
          : EdgeInsets.zero,
      decoration: BoxDecoration(
        color: highlighted
            ? SpyceColors.chatFlame.withValues(alpha: 0.16)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Align(
        alignment: m.isMe ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          margin: const EdgeInsets.only(bottom: 10),
          constraints: BoxConstraints(maxWidth: maxW),
          child: Column(
            crossAxisAlignment: m.isMe
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            children: [
              if (m.confessionReply != null)
                _ConfessionReplyBanner(
                  reply: m.confessionReply!,
                  isMe: m.isMe,
                  messageCreatedAt: m.createdAt,
                ),
              if (hasReply) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 5, left: 2, right: 2),
                  child: Text(
                    replyHeader ?? (m.isMe ? 'Replying' : 'Replied to you'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: GoogleFonts.dmSans(
                      color: SpyceColors.dark100,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: onTapReply,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 5),
                    child: IntrinsicHeight(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (!m.isMe) ...[
                            Container(
                              width: 3,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                            const SizedBox(width: 8),
                          ],
                          Flexible(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: SpyceColors.dark700.withValues(
                                  alpha: 0.72,
                                ),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                replyText!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: GoogleFonts.dmSans(
                                  color: Colors.white.withValues(alpha: 0.75),
                                  fontSize: 13,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ),
                          if (m.isMe) ...[
                            const SizedBox(width: 8),
                            Container(
                              width: 3,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ],
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: m.isMe && m.localStatus == ChatSendStatus.failed
                    ? onTapFailed
                    : (isMediaIcon ? onOpenMedia : null),
                child: Container(
                  padding: isMediaIcon
                      ? const EdgeInsets.symmetric(horizontal: 14, vertical: 10)
                      : const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: BoxDecoration(
                    color: m.isMe ? SpyceColors.chatFlame : SpyceColors.dark700,
                    borderRadius: BorderRadius.circular(22),
                  ),
                  child: _buildBody(context),
                ),
              ),
              if (m.isMe && m.localStatus == ChatSendStatus.failed)
                GestureDetector(
                  onTap: onTapFailed,
                  child: const Padding(
                    padding: EdgeInsets.only(top: 4, left: 4, right: 4),
                    child: Text(
                      'Not sent. Tap to try again.',
                      style: TextStyle(color: SpyceColors.error, fontSize: 11.5),
                    ),
                  ),
                )
              else if (time.isNotEmpty || m.isMe)
                Padding(
                  padding: const EdgeInsets.only(top: 3, left: 4, right: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (time.isNotEmpty)
                        Text(
                          time,
                          style: const TextStyle(
                            color: SpyceColors.dark200,
                            fontSize: 10,
                          ),
                        ),
                      if (m.isMe) ...[
                        const SizedBox(width: 4),
                        _DeliveryTicks(status: m.deliveryStatus),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final m = message;

    // Opened / vanished (receiver or after server soft-delete)
    if (m.isDeleted && m.isMedia) {
      return Text(
        m.text == '[Message Expired]'
            ? (m.isVideo ? '🔒 Video expired' : '🔒 Photo expired')
            : (m.isVideo ? '🔒 Video opened' : '🔒 Photo opened'),
        style: GoogleFonts.dmSans(
          color: SpyceColors.white.withValues(alpha: 0.7),
          fontStyle: FontStyle.italic,
          height: 1.35,
        ),
      );
    }

    // Icon-only one-time media (photo ≠ video icons)
    if (m.isMedia) {
      final sending = m.localStatus == ChatSendStatus.sending;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.black.withValues(alpha: 0.28),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.55),
                  width: 1.2,
                ),
              ),
              child: sending
                  ? const Padding(
                      padding: EdgeInsets.all(10),
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(
                      m.isVideo ? Icons.videocam_rounded : Icons.image_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    m.isVideo ? 'Video' : 'Photo',
                    style: GoogleFonts.dmSans(
                      color: SpyceColors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                      height: 1.2,
                    ),
                  ),
                  Text(
                    sending
                        ? 'Uploading…'
                        : m.localStatus == ChatSendStatus.failed
                        ? 'Not sent'
                        : (m.isMe
                              ? 'Sent · one-time'
                              : 'Tap once to view'),
                    style: GoogleFonts.dmSans(
                      color: SpyceColors.white.withValues(alpha: 0.8),
                      fontSize: 11,
                      height: 1.2,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
    }

    return Text(
      m.text,
      style: GoogleFonts.dmSans(color: SpyceColors.white, height: 1.35),
    );
  }
}

/// Fullscreen one-time media viewer with viewer-username watermark only.
class _OneTimeMediaDialog extends StatefulWidget {
  const _OneTimeMediaDialog({
    required this.url,
    required this.isVideo,
    required this.isLocal,
    required this.onViewed,
    this.authHeaders = const {},
    this.preferAuthHeaders = false,
    this.viewerUsername,
  });

  final String url;
  final bool isVideo;
  final bool isLocal;
  final VoidCallback onViewed;
  final Map<String, String> authHeaders;
  final bool preferAuthHeaders;
  final String? viewerUsername;

  @override
  State<_OneTimeMediaDialog> createState() => _OneTimeMediaDialogState();
}

class _OneTimeMediaDialogState extends State<_OneTimeMediaDialog> {
  late bool _useAuth;

  @override
  void initState() {
    super.initState();
    _useAuth = widget.preferAuthHeaders && widget.authHeaders.isNotEmpty;
  }

  Map<String, String> get _activeHeaders =>
      _useAuth ? widget.authHeaders : const <String, String>{};

  Widget _buildLoadError({
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    return Padding(
      padding: const EdgeInsets.all(28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: Colors.white54, size: 52),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: GoogleFonts.dmSans(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: GoogleFonts.dmSans(
              color: Colors.white70,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final unreachable =
        !widget.isLocal && isUnreachablePrivateMediaUrl(widget.url);
    final headers = _activeHeaders;
    return Dialog(
      backgroundColor: Colors.black,
      insetPadding: const EdgeInsets.all(12),
      child: Stack(
        children: [
          Positioned.fill(
            child: MediaUserIdWatermark(
              username: widget.viewerUsername,
              child: Center(
                child: unreachable
                    ? _buildLoadError(
                        icon: Icons.cloud_off_rounded,
                        title: widget.isVideo
                            ? 'Unable to play video'
                            : 'Unable to load photo',
                        subtitle:
                            'The media server returned an unreachable address. Your one-time ${widget.isVideo ? 'video' : 'photo'} was not deleted — please try again later.',
                      )
                    : widget.isVideo
                    ? _VideoOneTimeBody(
                        key: ValueKey('vid_$_useAuth'),
                        url: widget.url,
                        isLocal: widget.isLocal,
                        authHeaders: headers,
                        alternateHeaders: widget.authHeaders.isEmpty
                            ? null
                            : (_useAuth
                                  ? const <String, String>{}
                                  : widget.authHeaders),
                        onViewed: widget.onViewed,
                      )
                    : InteractiveViewer(
                        child: widget.isLocal
                            ? Image.file(
                                File(widget.url),
                                fit: BoxFit.contain,
                                frameBuilder: (ctx, child, frame, _) {
                                  if (frame != null) widget.onViewed();
                                  return child;
                                },
                                errorBuilder: (_, _, _) => _buildLoadError(
                                  icon: Icons.broken_image_outlined,
                                  title: 'Unable to load photo',
                                  subtitle:
                                      'This local photo could not be opened.',
                                ),
                              )
                            : _OneTimePhoto(
                                url: widget.url,
                                headerSets: [
                                  headers,
                                  if (widget.authHeaders.isNotEmpty)
                                    _useAuth
                                        ? const <String, String>{}
                                        : widget.authHeaders,
                                ],
                                onViewed: widget.onViewed,
                                error: _buildLoadError(
                                  icon: Icons.broken_image_outlined,
                                  title: 'Unable to load photo',
                                  subtitle:
                                      'Could not fetch this photo right now. It was not deleted. Close and try again.',
                                ),
                              ),
                      ),
              ),
            ),
          ),
          Positioned(
            top: 8,
            left: 12,
            child: Text(
              widget.isVideo ? 'One-time video' : 'One-time photo',
              style: GoogleFonts.dmSans(
                color: Colors.white70,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Positioned(
            top: 0,
            right: 0,
            child: IconButton(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close, color: Colors.white),
              tooltip: 'Close',
            ),
          ),
        ],
      ),
    );
  }
}

/// Loads a one-time photo into memory only. An image cache would leave a copy
/// on the phone after the photo was "deleted".
class _OneTimePhoto extends StatefulWidget {
  const _OneTimePhoto({
    required this.url,
    required this.headerSets,
    required this.onViewed,
    required this.error,
  });

  final String url;
  final List<Map<String, String>> headerSets;
  final VoidCallback onViewed;
  final Widget error;

  @override
  State<_OneTimePhoto> createState() => _OneTimePhotoState();
}

class _OneTimePhotoState extends State<_OneTimePhoto> {
  late final Future<Uint8List> _bytes = _download();

  Future<Uint8List> _download() async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 60),
      ),
    );
    Object? last;
    for (final headers in widget.headerSets) {
      try {
        final res = await dio.get<List<int>>(
          widget.url,
          options: Options(responseType: ResponseType.bytes, headers: headers),
        );
        final data = res.data;
        if (data != null && data.isNotEmpty) return Uint8List.fromList(data);
      } catch (e) {
        last = e;
      }
    }
    throw last ?? Exception('empty photo');
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: _bytes,
    builder: (context, snap) {
      if (snap.hasError) return widget.error;
      if (!snap.hasData) {
        return const SizedBox(
          height: 240,
          child: Center(
            child: CircularProgressIndicator(color: SpyceColors.chatFlame),
          ),
        );
      }
      return Image.memory(
        snap.data!,
        fit: BoxFit.contain,
        frameBuilder: (_, child, frame, _) {
          if (frame != null) widget.onViewed();
          return child;
        },
        errorBuilder: (_, _, _) => widget.error,
      );
    },
  );
}

class _ReportDialog extends StatefulWidget {
  const _ReportDialog({required this.title, required this.submitLabel});

  final String title;
  final String submitLabel;

  @override
  State<_ReportDialog> createState() => _ReportDialogState();
}

class _ReportDialogState extends State<_ReportDialog> {
  static const _reasons = {
    'SPAM': 'Spam',
    'HARASSMENT': 'Harassment',
    'INAPPROPRIATE_CONTENT': 'Inappropriate',
    'FAKE_PROFILE': 'Fake profile',
    'UNDERAGE_CSE': 'Underage sexual exploitation',
    'OTHER': 'Other',
  };

  final _details = TextEditingController();
  String _reason = 'SPAM';

  @override
  void dispose() {
    _details.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<String>(
            initialValue: _reason,
            isExpanded: true,
            items: [
              for (final r in _reasons.entries)
                DropdownMenuItem(value: r.key, child: Text(r.value)),
            ],
            onChanged: (v) => setState(() => _reason = v ?? 'SPAM'),
            decoration: const InputDecoration(labelText: 'Reason'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _details,
            maxLines: 3,
            maxLength: 500,
            decoration: const InputDecoration(labelText: 'Details (optional)'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context, (
          reason: _reason,
          details: _details.text.trim(),
        )),
        child: Text(widget.submitLabel),
      ),
    ],
  );
}

/// In-app video player inside the one-time dialog (never leaves the app).
class _VideoOneTimeBody extends StatefulWidget {
  const _VideoOneTimeBody({
    super.key,
    required this.url,
    required this.isLocal,
    required this.onViewed,
    this.authHeaders = const {},
    this.alternateHeaders,
  });

  final String url;
  final bool isLocal;
  final VoidCallback onViewed;
  final Map<String, String> authHeaders;
  final Map<String, String>? alternateHeaders;

  @override
  State<_VideoOneTimeBody> createState() => _VideoOneTimeBodyState();
}

class _VideoOneTimeBodyState extends State<_VideoOneTimeBody> {
  VideoPlayerController? _controller;
  File? _tempFile;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _initPlayer();
  }

  String _guessVideoExt(String url) {
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    for (final ext in const ['.mp4', '.mov', '.webm', '.3gp', '.mkv', '.m4v']) {
      if (path.endsWith(ext)) return ext;
    }
    return '.mp4';
  }

  Future<VideoPlayerController?> _tryInitController(
    VideoPlayerController ctrl,
    String label,
  ) async {
    try {
      await ctrl.initialize();
      return ctrl;
    } catch (e) {
      debugPrint(
        '[ChatMedia] Video init failed ($label) url=${widget.url} err=$e',
      );
      try {
        await ctrl.dispose();
      } catch (_) {}
      return null;
    }
  }

  Future<File?> _downloadToTemp(List<Map<String, String>> headerSets) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 90),
        followRedirects: true,
        maxRedirects: 5,
      ),
    );
    final ext = _guessVideoExt(widget.url);
    for (var i = 0; i < headerSets.length; i++) {
      final headers = headerSets[i];
      final file = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}spyce_vid_${DateTime.now().millisecondsSinceEpoch}_$i$ext',
      );
      try {
        await dio.download(
          widget.url,
          file.path,
          options: Options(
            headers: headers.isEmpty ? null : headers,
          ),
        );
        if (await file.exists() && await file.length() > 0) {
          return file;
        }
        if (await file.exists()) await file.delete();
      } catch (e) {
        debugPrint(
          '[ChatMedia] Video temp download failed (attempt=$i auth=${headers.isNotEmpty}) url=${widget.url} err=$e',
        );
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
    return null;
  }

  Future<void> _cleanupTempFile() async {
    final f = _tempFile;
    _tempFile = null;
    if (f != null) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  Future<void> _initPlayer() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    final oldCtrl = _controller;
    _controller = null;
    if (oldCtrl != null) {
      try {
        await oldCtrl.dispose();
      } catch (_) {}
    }
    await _cleanupTempFile();

    VideoPlayerController? ready;
    try {
      if (widget.isLocal) {
        ready = await _tryInitController(
          VideoPlayerController.file(File(widget.url)),
          'local',
        );
      } else {
        final uri = Uri.parse(widget.url);
        final headerSets = <Map<String, String>>[
          widget.authHeaders,
          if (widget.alternateHeaders != null) widget.alternateHeaders!,
        ];

        // 1) Try direct streaming with primary, then alternate auth headers.
        for (var i = 0; i < headerSets.length && ready == null; i++) {
          if (!mounted) return;
          final headers = headerSets[i];
          ready = await _tryInitController(
            VideoPlayerController.networkUrl(uri, httpHeaders: headers),
            'network#$i auth=${headers.isNotEmpty}',
          );
        }

        // 2) Fallback: download to a temporary file and play locally to bypass
        // ExoPlayer HTTP redirect / Range / Content-Type / auth-header quirks.
        if (ready == null && mounted) {
          final downloaded = await _downloadToTemp(headerSets);
          if (!mounted) {
            if (downloaded != null) {
              try {
                if (await downloaded.exists()) await downloaded.delete();
              } catch (_) {}
            }
            return;
          }
          if (downloaded != null) {
            _tempFile = downloaded;
            ready = await _tryInitController(
              VideoPlayerController.file(downloaded),
              'downloaded-temp',
            );
            if (ready == null) {
              await _cleanupTempFile();
            }
          }
        }
      }

      if (!mounted) {
        if (ready != null) {
          try {
            await ready.dispose();
          } catch (_) {}
        }
        await _cleanupTempFile();
        return;
      }

      if (ready != null) {
        _controller = ready;
        await ready.setLooping(true);
        await ready.play();
        widget.onViewed();
        if (mounted) {
          setState(() => _loading = false);
        }
      } else {
        setState(() {
          _loading = false;
          _error = 'Unable to play video. Please try again.';
        });
      }
    } catch (e) {
      debugPrint('[ChatMedia] Video playback unexpected error: $e');
      await _cleanupTempFile();
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Unable to play video. Please try again.';
        });
      }
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    final f = _tempFile;
    _tempFile = null;
    if (f != null) {
      unawaited(
        f.exists().then<void>((exists) async {
          if (exists) await f.delete();
        }).catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() {
      if (c.value.isPlaying) {
        c.pause();
      } else {
        c.play();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        height: 240,
        child: Center(
          child: CircularProgressIndicator(color: SpyceColors.chatFlame),
        ),
      );
    }
    final ctrl = _controller;
    if (_error != null || ctrl == null || !ctrl.value.isInitialized) {
      return Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.videocam_off_outlined, color: Colors.white54, size: 52),
            const SizedBox(height: 14),
            Text(
              'Unable to play video',
              textAlign: TextAlign.center,
              style: GoogleFonts.dmSans(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _error ?? 'Could not load video.',
              textAlign: TextAlign.center,
              style: GoogleFonts.dmSans(color: Colors.white70, fontSize: 13),
            ),
            const SizedBox(height: 16),
            TextButton.icon(
              onPressed: _initPlayer,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Retry'),
              style: TextButton.styleFrom(
                foregroundColor: SpyceColors.chatFlame,
              ),
            ),
          ],
        ),
      );
    }

    return GestureDetector(
      onTap: _togglePlay,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: AspectRatio(
              aspectRatio: ctrl.value.aspectRatio > 0 ? ctrl.value.aspectRatio : 16 / 9,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  VideoPlayer(ctrl),
                  if (!ctrl.value.isPlaying)
                    Container(
                      decoration: const BoxDecoration(
                        color: Colors.black54,
                        shape: BoxShape.circle,
                      ),
                      padding: const EdgeInsets.all(12),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 40,
                      ),
                    ),
                ],
              ),
            ),
          ),
          VideoProgressIndicator(
            ctrl,
            allowScrubbing: true,
            colors: const VideoProgressColors(
              playedColor: SpyceColors.chatFlame,
              bufferedColor: Colors.white30,
              backgroundColor: Colors.white12,
            ),
          ),
        ],
      ),
    );
  }
}

/// Instagram-story-style banner above a confession note message in chat:
/// - While active (< 24h): shows "Replied to your/their confession" + a compact
///   themed confession preview card with a vertical connector bar.
/// - After 24h (expired/deleted): hides the preview card and shows only
///   "Replied to a confession".
class _ConfessionReplyBanner extends StatelessWidget {
  const _ConfessionReplyBanner({
    required this.reply,
    required this.isMe,
    this.messageCreatedAt,
  });

  final ConfessionReplyContext reply;
  final bool isMe;
  final DateTime? messageCreatedAt;

  @override
  Widget build(BuildContext context) {
    final showCard =
        !reply.isExpiredAt(
          DateTime.now(),
          messageCreatedAt: messageCreatedAt,
        ) &&
        reply.confessionText.trim().isNotEmpty;
    final align = isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start;

    if (!showCard) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 4, left: 2, right: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.nightlight_outlined,
              size: 12,
              color: SpyceColors.dark100.withValues(alpha: 0.85),
            ),
            const SizedBox(width: 4),
            Text(
              'Replied to a confession',
              style: GoogleFonts.dmSans(
                color: SpyceColors.dark100,
                fontSize: 11.5,
                fontStyle: FontStyle.italic,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      );
    }

    final theme = ConfessionThemeConfig.obsidian;
    final label = isMe
        ? 'Replied to their confession'
        : 'Replied to your confession';
    final bar = Container(
      width: 3,
      decoration: BoxDecoration(
        color: SpyceColors.chatFlame.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(2),
      ),
    );
    final card = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 210),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          gradient: theme.gradient,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: theme.borderColor.withValues(alpha: 0.9),
            width: 0.9,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.nightlight_round,
                  size: 11,
                  color: theme.accentColor,
                ),
                const SizedBox(width: 4),
                Text(
                  'Confession',
                  style: GoogleFonts.cookie(
                    color: theme.accentColor,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              reply.confessionText,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.dmSans(
                color: theme.textColor,
                fontSize: 12.5,
                height: 1.35,
              ),
            ),
          ],
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: align,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 5, left: 2, right: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.nightlight_round,
                  size: 11.5,
                  color: SpyceColors.chatFlame,
                ),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: GoogleFonts.dmSans(
                    color: SpyceColors.dark100,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          IntrinsicHeight(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: isMe
                  ? [card, const SizedBox(width: 8), bar]
                  : [bar, const SizedBox(width: 8), card],
            ),
          ),
        ],
      ),
    );
  }
}

class _DeliveryTicks extends StatelessWidget {
  const _DeliveryTicks({required this.status});

  final ChatDeliveryStatus status;

  @override
  Widget build(BuildContext context) {
    switch (status) {
      case ChatDeliveryStatus.sending:
        return const SizedBox(
          width: 12,
          height: 12,
          child: CircularProgressIndicator(
            strokeWidth: 1.5,
            color: SpyceColors.dark200,
          ),
        );
      case ChatDeliveryStatus.failed:
        return const Icon(
          Icons.error_outline,
          size: 14,
          color: SpyceColors.warning,
        );
      case ChatDeliveryStatus.read:
        return const Text(
          '✓✓',
          style: TextStyle(
            color: SpyceColors.teal,
            fontSize: 12,
            fontWeight: FontWeight.w700,
            height: 1,
          ),
        );
      case ChatDeliveryStatus.delivered:
        return const Text(
          '✓✓',
          style: TextStyle(color: SpyceColors.dark200, fontSize: 12, height: 1),
        );
      case ChatDeliveryStatus.sent:
        return const Text(
          '✓',
          style: TextStyle(color: SpyceColors.dark200, fontSize: 12, height: 1),
        );
      case ChatDeliveryStatus.none:
        return const SizedBox.shrink();
    }
  }
}

/// Premium SPYCE-styled typing indicator bubble shown when the peer is typing.
class _TypingIndicatorBubble extends StatefulWidget {
  const _TypingIndicatorBubble({this.avatarUrl, this.name});

  final String? avatarUrl;
  final String? name;

  @override
  State<_TypingIndicatorBubble> createState() => _TypingIndicatorBubbleState();
}

class _TypingIndicatorBubbleState extends State<_TypingIndicatorBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1350),
  )..repeat();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (widget.avatarUrl != null && widget.avatarUrl!.trim().isNotEmpty) ...[
          NetworkAvatar(
            url: widget.avatarUrl,
            size: 26,
            name: widget.name ?? '?',
          ),
          const SizedBox(width: 8),
        ],
        AnimatedBuilder(
          animation: _ctrl,
          builder: (context, _) {
            final t = _ctrl.value;
            final pulse = 0.85 + 0.15 * math.sin(t * 2 * math.pi);
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF0B0F17),
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(18),
                  topRight: Radius.circular(18),
                  bottomRight: Radius.circular(18),
                  bottomLeft: Radius.circular(6),
                ),
                border: Border.all(
                  color: SpyceColors.chatFlame.withValues(alpha: 0.45),
                  width: 1.0,
                ),
                boxShadow: [
                  BoxShadow(
                    color: SpyceColors.chatFlame.withValues(alpha: 0.22 * pulse),
                    blurRadius: 14,
                    spreadRadius: 0.5,
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Transform.scale(
                    scale: pulse,
                    child: const Text('🔥', style: TextStyle(fontSize: 13)),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'cooking',
                    style: GoogleFonts.dmSans(
                      color: Colors.white.withValues(alpha: 0.85),
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.2,
                    ),
                  ),
                  const SizedBox(width: 7),
                  for (var i = 0; i < 3; i++) ...[
                    if (i > 0) const SizedBox(width: 4),
                    _TypingDot(phase: (t + i * 0.18) % 1.0),
                  ],
                ],
              ),
            );
          },
        ),
      ],
    );
  }
}

class _TypingDot extends StatelessWidget {
  const _TypingDot({required this.phase});

  final double phase;

  @override
  Widget build(BuildContext context) {
    final wave = math.sin(phase * 2 * math.pi);
    final lift = wave > 0 ? -4.0 * wave : 0.0;
    final opacity = 0.4 + 0.6 * ((wave + 1) / 2);
    return Transform.translate(
      offset: Offset(0, lift),
      child: Container(
        width: 6,
        height: 6,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Color.lerp(
            SpyceColors.chatFlame,
            const Color(0xFFFFB347),
            ((wave + 1) / 2).clamp(0.0, 1.0),
          )!.withValues(alpha: opacity),
          boxShadow: wave > 0.3
              ? [
                  BoxShadow(
                    color: SpyceColors.chatFlame.withValues(alpha: 0.5),
                    blurRadius: 6,
                  ),
                ]
              : null,
        ),
      ),
    );
  }
}

/// Compact animated typing indicator shown in place of the preview text on the
/// main Chats list screen when a peer is typing.
class _InlineTypingIndicator extends StatefulWidget {
  const _InlineTypingIndicator();

  @override
  State<_InlineTypingIndicator> createState() => _InlineTypingIndicatorState();
}

class _InlineTypingIndicatorState extends State<_InlineTypingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1350),
  )..repeat();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        final t = _ctrl.value;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('🔥', style: TextStyle(fontSize: 12)),
            const SizedBox(width: 5),
            Text(
              'cooking',
              style: GoogleFonts.dmSans(
                color: SpyceColors.chatFlame,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 6),
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) const SizedBox(width: 3),
              _TypingDot(phase: (t + i * 0.18) % 1.0),
            ],
          ],
        );
      },
    );
  }
}
