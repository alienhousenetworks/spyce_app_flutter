import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../data/repositories/api_repositories.dart';
import '../../features/auth/auth_controller.dart';
import '../../features/chat/chat_page.dart';
import '../../shared/widgets/spyce_widgets.dart';
import '../router/app_router.dart';
import '../storage/chat_local_store.dart';
import '../theme/spyce_colors.dart';
import 'notification_prefs.dart';

/// Tracks the conversationId currently open in [ChatThreadPage], or null when
/// the user is not inside any chat thread. Used to suppress DM pop-ups for the
/// chat the user is already reading.
final activeChatConversationIdProvider = StateProvider<String?>((ref) => null);

/// Data shown inside the foreground in-app DM pop-up banner.
class InAppDmAlert {
  const InAppDmAlert({
    required this.id,
    required this.conversationId,
    required this.senderName,
    required this.messagePreview,
    this.senderImage,
    this.senderUserId,
  });

  final String id;
  final String conversationId;
  final String senderName;
  final String messagePreview;
  final String? senderImage;
  final String? senderUserId;

  InAppDmAlert copyWith({
    String? senderName,
    String? senderImage,
    String? messagePreview,
  }) {
    return InAppDmAlert(
      id: id,
      conversationId: conversationId,
      senderName: senderName ?? this.senderName,
      messagePreview: messagePreview ?? this.messagePreview,
      senderImage: senderImage ?? this.senderImage,
      senderUserId: senderUserId,
    );
  }
}

/// Currently visible foreground DM banner (null when hidden).
final inAppDmBannerProvider = StateProvider<InAppDmAlert?>((ref) => null);

/// Lightweight foreground watcher that polls conversations while the app is
/// open so the WhatsApp-style DM pop-up banner still appears even if FCM is
/// delayed or suppressed while the user is online.
final incomingDmWatcherProvider = Provider<IncomingDmWatcher>((ref) {
  final watcher = IncomingDmWatcher(ref);
  ref.onDispose(watcher.stop);
  return watcher;
});

class IncomingDmWatcher with WidgetsBindingObserver {
  IncomingDmWatcher(this._ref);

  final Ref _ref;
  Timer? _timer;
  bool _started = false;
  bool _inFlight = false;
  bool _seeded = false;
  String? _ownerId;
  final Map<String, String> _lastSigByConv = {};
  final Map<String, int> _fcmNotifiedAtMs = {};

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_poll());
    _timer = Timer.periodic(
      const Duration(seconds: 6),
      (_) => unawaited(_poll()),
    );
  }

  void stop() {
    if (!_started) return;
    _started = false;
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
  }

  /// Called by [PushNotificationService] when an FCM foreground DM banner was
  /// just shown for [conversationId], so the watcher won't duplicate it.
  void markNotified(String conversationId) {
    if (conversationId.isEmpty) return;
    _fcmNotifiedAtMs[conversationId] = DateTime.now().millisecondsSinceEpoch;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_poll());
    }
  }

  Future<void> _poll() async {
    if (_inFlight) return;
    final life = WidgetsBinding.instance.lifecycleState;
    if (life != null && life != AppLifecycleState.resumed) return;
    final auth = _ref.read(authControllerProvider);
    if (!auth.isLoggedIn) return;
    final myId = auth.user?.id;
    if (_ownerId != myId) {
      _ownerId = myId;
      _seeded = false;
      _lastSigByConv.clear();
      _fcmNotifiedAtMs.clear();
    }

    _inFlight = true;
    try {
      final convos = await _ref.read(chatRepositoryProvider).getConversations();
      final activeConvId = _ref.read(activeChatConversationIdProvider);
      final nowMs = DateTime.now().millisecondsSinceEpoch;

      if (!_seeded) {
        for (final c in convos) {
          _lastSigByConv[c.id] = _sig(c.lastMessage, c.updatedAt);
        }
        _seeded = true;
        return;
      }

      for (final c in convos) {
        final sig = _sig(c.lastMessage, c.updatedAt);
        final prevSig = _lastSigByConv[c.id];
        _lastSigByConv[c.id] = sig;
        if (prevSig == sig) continue;

        final preview = (c.lastMessage ?? '').trim();
        if (preview.isEmpty) continue;
        if (ChatLocalStore.isConfessionAcceptedPlaceholder(preview)) continue;

        // Refresh chat list badge whenever any conversation updates.
        _ref.read(chatListRefreshProvider.notifier).state++;

        // Don't pop a banner for our own outgoing message.
        if (myId != null &&
            myId.isNotEmpty &&
            c.lastMessageSenderId == myId) {
          continue;
        }
        // Don't pop a banner if the user is already inside this chat.
        if (activeConvId != null && activeConvId == c.id) {
          continue;
        }
        // Skip if FCM already showed the banner for this chat within 10s.
        final fcmAt = _fcmNotifiedAtMs[c.id] ?? 0;
        if (nowMs - fcmAt < 10000) continue;

        if (!await messageAlertsEnabled()) break;
        final senderName = c.displayUsername;
        debugPrint(
          '[DM-BANNER] Watcher detected new DM convId=${c.id} from=$senderName',
        );
        _ref.read(inAppDmBannerProvider.notifier).state = InAppDmAlert(
          id: '${c.id}_$nowMs',
          conversationId: c.id,
          senderName: senderName.isEmpty ? 'New message' : senderName,
          messagePreview: preview,
          senderImage: c.peerImage,
          senderUserId: c.peerUserId,
        );
        break;
      }
    } catch (_) {
      // Transient network errors are ignored; next tick retries.
    } finally {
      _inFlight = false;
    }
  }

  String _sig(String? msg, DateTime? ts) =>
      '${msg?.trim() ?? ''}|${ts?.millisecondsSinceEpoch ?? 0}';
}

/// Sits above the entire app router (inside [MaterialApp.router]'s `builder`)
/// and displays a slide-down pop-up banner whenever a DM arrives while the app
/// is open on another screen.
class DmBannerHost extends ConsumerStatefulWidget {
  const DmBannerHost({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<DmBannerHost> createState() => _DmBannerHostState();
}

class _DmBannerHostState extends ConsumerState<DmBannerHost> {
  Timer? _autoHideTimer;

  @override
  void dispose() {
    _autoHideTimer?.cancel();
    super.dispose();
  }

  void _scheduleHide(String alertId) {
    _autoHideTimer?.cancel();
    _autoHideTimer = Timer(const Duration(milliseconds: 4500), () {
      if (!mounted) return;
      final current = ref.read(inAppDmBannerProvider);
      if (current?.id == alertId) {
        ref.read(inAppDmBannerProvider.notifier).state = null;
      }
    });
  }

  void _dismiss() {
    _autoHideTimer?.cancel();
    ref.read(inAppDmBannerProvider.notifier).state = null;
  }

  void _openChat(InAppDmAlert alert) {
    _dismiss();
    final ctx = appRootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final convId = alert.conversationId.trim();
    if (convId.isEmpty) {
      GoRouter.of(ctx).go('/app/chat');
      return;
    }
    GoRouter.of(ctx).go(
      '/app/chat/$convId',
      extra: {
        'title': alert.senderName,
        'peerUserId': alert.senderUserId,
        'peerImage': alert.senderImage,
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<InAppDmAlert?>(inAppDmBannerProvider, (prev, next) {
      if (next != null && next.id != prev?.id) {
        _scheduleHide(next.id);
      } else if (next == null) {
        _autoHideTimer?.cancel();
      }
    });

    final alert = ref.watch(inAppDmBannerProvider);

    return Stack(
      children: [
        widget.child,
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 260),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, anim) {
                  final slide = Tween<Offset>(
                    begin: const Offset(0, -1.1),
                    end: Offset.zero,
                  ).animate(anim);
                  return SlideTransition(
                    position: slide,
                    child: FadeTransition(opacity: anim, child: child),
                  );
                },
                child: alert == null
                    ? const SizedBox.shrink(key: ValueKey('dm-banner-empty'))
                    : Dismissible(
                        key: ValueKey('dm-banner-${alert.id}'),
                        direction: DismissDirection.up,
                        onDismissed: (_) => _dismiss(),
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(18),
                            onTap: () => _openChat(alert),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 12,
                              ),
                              decoration: BoxDecoration(
                                color: SpyceColors.dark800.withValues(
                                  alpha: 0.96,
                                ),
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(
                                  color: SpyceColors.flame.withValues(
                                    alpha: 0.55,
                                  ),
                                  width: 1.2,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.55),
                                    blurRadius: 20,
                                    offset: const Offset(0, 8),
                                  ),
                                  BoxShadow(
                                    color: SpyceColors.flame.withValues(
                                      alpha: 0.16,
                                    ),
                                    blurRadius: 16,
                                    spreadRadius: 1,
                                  ),
                                ],
                              ),
                              child: Row(
                                children: [
                                  NetworkAvatar(
                                    url: alert.senderImage,
                                    name: alert.senderName,
                                    size: 44,
                                    ring: true,
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          alert.senderName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: GoogleFonts.dmSans(
                                            color: SpyceColors.white,
                                            fontSize: 15,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          alert.messagePreview,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: GoogleFonts.dmSans(
                                            color: SpyceColors.dark100,
                                            fontSize: 13.5,
                                            height: 1.25,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                      minWidth: 28,
                                      minHeight: 28,
                                    ),
                                    onPressed: _dismiss,
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      size: 18,
                                      color: Colors.white54,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
