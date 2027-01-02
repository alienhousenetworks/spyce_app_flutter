import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/location/location_bootstrap.dart';
import '../../core/notifications/confession_notes_notifier.dart';
import '../../core/notifications/dm_banner_host.dart';
import '../../core/notifications/push_notification_service.dart';
import '../../core/presence/presence_service.dart';
import '../../core/services/iap_service.dart';
import '../../core/theme/spyce_colors.dart';
import '../auth/auth_controller.dart';
import '../call/call_controller.dart';
import '../chat/chat_page.dart';
import '../confessions/confessions_page.dart';
import '../discover/discover_page.dart';
import '../profile/profile_page.dart';

/// Bottom nav: Discover · Confessions · Chat · Profile
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key, required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell>
    with WidgetsBindingObserver {
  static const _tabStaleAfter = Duration(minutes: 3);
  final Map<int, DateTime> _tabLeftAt = {};
  DateTime? _appPausedAt;
  int? _previousTab;
  DateTime? _lastBackPressAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      // Connect call signaling immediately so incoming calls arrive without
      // waiting on GPS/location dialogs.
      ref.read(callControllerProvider.notifier).startListening();
      _maybeMood();
      // Purchases that were paid but not credited (app closed, no network)
      ref.read(iapServiceProvider).retryUnfinished();
      // Mark this device online while SPYCE is open (periodic + lifecycle)
      ref.read(presenceServiceProvider).start();
      // Watch incoming confession note requests for badge & local notification
      ref.read(confessionNotesWatcherProvider).start();
      // Watch incoming DMs while app is open so the WhatsApp-style banner
      // always appears even if FCM is suppressed while online
      ref.read(incomingDmWatcherProvider).start();
      // Ask for the location once; the app also works without it (App Store
      // rules do not allow locking people out).
      final locOk = await ref
          .read(locationBootstrapProvider)
          .ensureOnFirstOpen();
      if (!locOk && mounted && await _mayAskForLocation() && mounted) {
        _showLocationDialog();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _appPausedAt = DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      ref
          .read(callControllerProvider.notifier)
          .ensureListening(forceReconnect: true);
      ref.read(pushNotificationServiceProvider).ensureTokenSynced();
      final pausedAt = _appPausedAt;
      _appPausedAt = null;
      if (pausedAt != null &&
          DateTime.now().difference(pausedAt) >= _tabStaleAfter) {
        final current = widget.navigationShell.currentIndex;
        _refreshTab(current);
        for (var t = 0; t < 4; t++) {
          if (t != current) _tabLeftAt[t] = pausedAt;
        }
      }
    }
  }

  void _refreshTab(int index) {
    switch (index) {
      case 0:
        ref.read(discoverTabRefreshProvider.notifier).state++;
      case 1:
        ref.read(confessionsTabRefreshProvider.notifier).state++;
      case 2:
        ref.read(chatListRefreshProvider.notifier).state++;
      case 3:
        ref.read(profileTabRefreshProvider.notifier).state++;
    }
  }

  void _switchToTab(int index, {required bool resetBranch}) {
    final current = widget.navigationShell.currentIndex;
    final now = DateTime.now();
    var refreshedByStale = false;
    if (index != current) {
      _tabLeftAt[current] = now;
      final leftAt = _tabLeftAt.remove(index);
      if (leftAt != null && now.difference(leftAt) >= _tabStaleAfter) {
        _refreshTab(index);
        refreshedByStale = true;
      }
    }
    if (index == 2 && !refreshedByStale) {
      ref.read(chatListRefreshProvider.notifier).state++;
    }
    widget.navigationShell.goBranch(
      index,
      initialLocation: resetBranch,
    );
  }

  /// At most once a day, not on every start.
  Future<bool> _mayAskForLocation() async {
    final prefs = await SharedPreferences.getInstance();
    final last = prefs.getInt('location_asked_at') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - last < const Duration(days: 1).inMilliseconds) return false;
    await prefs.setInt('location_asked_at', now);
    return true;
  }

  void _showLocationDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
          backgroundColor: SpyceColors.dark800,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: const Row(
            children: [
              Icon(
                Icons.location_off_rounded,
                color: SpyceColors.pink,
                size: 28,
              ),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Turn on location?',
                  style: TextStyle(
                    color: SpyceColors.white,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          content: const Text(
            'SPYCE uses your location to show nearby people and confessions.\n\nWithout it, nearby results are missing. You can turn it on later in Settings.',
            style: TextStyle(color: SpyceColors.textSecondary, height: 1.45),
          ),
          actions: [
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () async {
                  Navigator.of(ctx).pop();
                  final ok = await ref
                      .read(locationBootstrapProvider)
                      .detectAndSave(force: true);
                  if (!ok && mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Location is still off.'),
                      ),
                    );
                  }
                },
                child: const Text('Turn on'),
              ),
            ),
            SizedBox(
              width: double.infinity,
              child: TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Not now'),
              ),
            ),
          ],
        ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Don't stop presence here if shell rebuilds; provider dispose handles it.
    super.dispose();
  }

  Future<void> _maybeMood() async {
    await Future.delayed(const Duration(milliseconds: 800));
    if (!mounted) return;
    final prefs = await SharedPreferences.getInstance();
    // Per account: a second person on this phone gets their own question.
    final moodKey =
        'last_mood_prompt_time_${ref.read(authControllerProvider).user?.id ?? ''}';
    final lastPromptMs = prefs.getInt(moodKey) ?? 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    // 6 hours cooldown = 6 * 60 * 60 * 1000 = 21,600,000 ms
    if (nowMs - lastPromptMs < 21600000) return;

    final shown = ref.read(_moodPromptedProvider);
    if (shown) return;
    ref.read(_moodPromptedProvider.notifier).state = true;
    await prefs.setInt(moodKey, nowMs);

    if (widget.navigationShell.currentIndex == 0 && mounted) {
      context.push('/app/mood');
    }
  }

  void _onTap(int index) {
    HapticFeedback.selectionClick();
    final current = widget.navigationShell.currentIndex;
    if (index != current) {
      _previousTab = current;
      _lastBackPressAt = null;
    }
    _switchToTab(index, resetBranch: index == current);
  }

  void _handleBackPressed() {
    final now = DateTime.now();
    final isSecondTap =
        _lastBackPressAt != null &&
        now.difference(_lastBackPressAt!) < const Duration(seconds: 3);

    if (isSecondTap) {
      SystemNavigator.pop();
      return;
    }

    final current = widget.navigationShell.currentIndex;
    if (_previousTab != null && _previousTab != current) {
      final prev = _previousTab!;
      _previousTab = null;
      _lastBackPressAt = now;
      _switchToTab(prev, resetBranch: false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('Press back again to exit'),
            duration: Duration(seconds: 2),
          ),
        );
      return;
    }

    _lastBackPressAt = now;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Press back again to exit'),
          duration: Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    // Session expiry is handled app-wide in SpyceApp (main.dart).

    final i = widget.navigationShell.currentIndex;
    final confessionNotesCount = ref.watch(incomingConfessionNotesCountProvider);
    final hasUnreadChat = ref.watch(hasUnreadChatProvider);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleBackPressed();
      },
      child: Scaffold(
      body: widget.navigationShell,
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(
          color: SpyceColors.dark950,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.45),
              blurRadius: 24,
              offset: const Offset(0, -6),
            ),
          ],
        ),
        child: ClipRect(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              decoration: BoxDecoration(
                color: SpyceColors.dark900.withValues(alpha: 0.92),
                border: Border(
                  top: BorderSide(
                    color: SpyceColors.flame.withValues(alpha: 0.18),
                  ),
                ),
              ),
              child: SafeArea(
                top: false,
                child: SizedBox(
                  height: 64,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(6, 6, 6, 4),
                    child: Row(
                      children: [
                        _NavItem(
                          icon: Icons.local_fire_department_outlined,
                          activeIcon: Icons.local_fire_department_rounded,
                          label: 'Discover',
                          selected: i == 0,
                          onTap: () => _onTap(0),
                        ),
                        _NavItem(
                          icon: Icons.nightlight_outlined,
                          activeIcon: Icons.nightlight_round,
                          label: 'Confess',
                          selected: i == 1,
                          badgeCount: confessionNotesCount,
                          onTap: () => _onTap(1),
                        ),
                        _NavItem(
                          asset: 'assets/icons/nav_chat.png',
                          label: 'Chat',
                          selected: i == 2,
                          showDot: hasUnreadChat,
                          onTap: () => _onTap(2),
                        ),
                        _NavItem(
                          icon: Icons.person_outline_rounded,
                          activeIcon: Icons.person_rounded,
                          label: 'Profile',
                          selected: i == 3,
                          onTap: () => _onTap(3),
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
    );
  }
}

final _moodPromptedProvider = StateProvider<bool>((ref) => false);

class _NavItem extends StatelessWidget {
  const _NavItem({
    this.icon,
    this.activeIcon,
    this.asset,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badgeCount = 0,
    this.showDot = false,
  });

  final IconData? icon;
  final IconData? activeIcon;
  final String? asset;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int badgeCount;
  final bool showDot;

  static const _greyscale = ColorFilter.matrix(<double>[
    0.2126,
    0.7152,
    0.0722,
    0,
    0,
    0.2126,
    0.7152,
    0.0722,
    0,
    0,
    0.2126,
    0.7152,
    0.0722,
    0,
    0,
    0,
    0,
    0,
    0.72,
    0,
  ]);

  Widget _glyph(Color color) {
    if (asset != null) {
      final img = Image.asset(
        asset!,
        width: 22,
        height: 22,
        filterQuality: FilterQuality.high,
      );
      if (selected) return img;
      return ColorFiltered(colorFilter: _greyscale, child: img);
    }
    return Icon(selected ? (activeIcon ?? icon) : icon, color: color, size: 22);
  }

  @override
  Widget build(BuildContext context) {
    final color = selected ? SpyceColors.flame : SpyceColors.dark200;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            color: selected ? SpyceColors.flameDim : Colors.transparent,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedScale(
                scale: selected ? 1.08 : 1,
                duration: const Duration(milliseconds: 220),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    _glyph(color),
                    if (badgeCount > 0)
                      Positioned(
                        right: -8,
                        top: -5,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          constraints: const BoxConstraints(
                            minWidth: 16,
                            minHeight: 15,
                          ),
                          decoration: BoxDecoration(
                            color: SpyceColors.flame,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: SpyceColors.dark900,
                              width: 1.5,
                            ),
                          ),
                          child: Text(
                            badgeCount > 99 ? '99+' : '$badgeCount',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: SpyceColors.white,
                              fontSize: 9,
                              fontWeight: FontWeight.w800,
                              height: 1.1,
                            ),
                          ),
                        ),
                      )
                    else if (showDot)
                      Positioned(
                        right: -4,
                        top: -2,
                        child: Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            color: SpyceColors.flame,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: SpyceColors.dark900,
                              width: 1.4,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: SpyceColors.flame.withValues(alpha: 0.65),
                                blurRadius: 6,
                                spreadRadius: 0.5,
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 3),
              Text(
                label,
                style: GoogleFonts.dmSans(
                  color: color,
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
