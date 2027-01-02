import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/router/app_router.dart';
import '../../data/repositories/api_repositories.dart';

/// Plays the full-screen PNG frame sequence (`assets/animations/match/m1.png`
/// through `m6.png`) on the root [Overlay], then stops on the final match
/// screen (matching `m7.png`) with a top-right close (`×`) button and a
/// "Send Message →" button that opens the matched user's chat.
void showMatchAnimation(
  BuildContext context, {
  String? username,
  String? peerUserId,
  String? peerImage,
  String? conversationId,
  Map<String, dynamic>? matchResponse,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;

  final resolvedConvId =
      conversationId ?? _extractConversationId(matchResponse);

  late final OverlayEntry entry;
  var removed = false;
  void removeEntry() {
    if (removed) return;
    removed = true;
    entry.remove();
  }

  entry = OverlayEntry(
    builder: (_) => _MatchAnimationOverlay(
      username: username,
      peerUserId: peerUserId,
      peerImage: peerImage,
      conversationId: resolvedConvId,
      onFinished: removeEntry,
    ),
  );
  overlay.insert(entry);
}

String? _extractConversationId(Map<String, dynamic>? res) {
  if (res == null) return null;
  final direct = res['conversation_id']?.toString().trim();
  if (direct != null && direct.isNotEmpty) return direct;
  final matchObj = res['match'];
  if (matchObj is Map) {
    final nested = matchObj['conversation_id']?.toString().trim();
    if (nested != null && nested.isNotEmpty) return nested;
  }
  return null;
}

class _MatchAnimationOverlay extends ConsumerStatefulWidget {
  const _MatchAnimationOverlay({
    required this.onFinished,
    this.username,
    this.peerUserId,
    this.peerImage,
    this.conversationId,
  });

  final VoidCallback onFinished;
  final String? username;
  final String? peerUserId;
  final String? peerImage;
  final String? conversationId;

  static const Color matchOrange = Color(0xFFD83A14);
  static const String finalBgAsset = 'assets/animations/match/m_characters.png';

  static const List<String> introFrames = [
    'assets/animations/match/m1.png',
    'assets/animations/match/m2.png',
    'assets/animations/match/m3.png',
    'assets/animations/match/m4.png',
    'assets/animations/match/m5.png',
  ];

  // Steady, seamless build-up (m1-m5), then smoothly reveal the final screen.
  static const List<int> frameDurationsMs = [520, 520, 560, 600, 720];

  @override
  ConsumerState<_MatchAnimationOverlay> createState() =>
      _MatchAnimationOverlayState();
}

class _MatchAnimationOverlayState
    extends ConsumerState<_MatchAnimationOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fadeCtrl;
  int _frameIndex = 0;
  bool _showFinalScreen = false;
  bool _started = false;
  bool _dismissing = false;
  bool _openingChat = false;

  @override
  void initState() {
    super.initState();
    _fadeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 0,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      unawaited(_runSequence());
    }
  }

  Future<void> _runSequence() async {
    try {
      await Future.wait([
        for (final path in _MatchAnimationOverlay.introFrames)
          precacheImage(AssetImage(path), context),
        precacheImage(
          const AssetImage(_MatchAnimationOverlay.finalBgAsset),
          context,
        ),
      ]);
    } catch (_) {
      // Continue even if a frame precache fails.
    }
    if (!mounted || _dismissing) return;

    await _fadeCtrl.forward();

    for (var i = 0; i < _MatchAnimationOverlay.introFrames.length; i++) {
      if (!mounted || _dismissing) return;
      if (_frameIndex != i) {
        setState(() => _frameIndex = i);
      }
      await Future<void>.delayed(
        Duration(milliseconds: _MatchAnimationOverlay.frameDurationsMs[i]),
      );
    }

    if (!mounted || _dismissing) return;
    setState(() => _showFinalScreen = true);
  }

  Future<void> _dismiss() async {
    if (_dismissing) return;
    _dismissing = true;
    if (mounted) {
      await _fadeCtrl.reverse();
    }
    widget.onFinished();
  }

  String _cleanUsername() {
    final raw = (widget.username ?? '').trim().replaceFirst(RegExp(r'^@+'), '');
    return raw;
  }

  Future<String?> _resolveConversationId() async {
    final direct = widget.conversationId?.trim();
    if (direct != null && direct.isNotEmpty) return direct;

    final uid = widget.peerUserId?.trim();
    final uname = _cleanUsername().toLowerCase();

    try {
      final matches = await ref.read(matchRepositoryProvider).getMatches();
      for (final m in matches) {
        final cid = m.conversationId?.trim();
        if (cid == null || cid.isEmpty) continue;
        final idHit = uid != null && uid.isNotEmpty && m.userId == uid;
        final nameHit =
            uname.isNotEmpty &&
            (m.username ?? '')
                    .trim()
                    .replaceFirst(RegExp(r'^@+'), '')
                    .toLowerCase() ==
                uname;
        if (idHit || nameHit) return cid;
      }
    } catch (_) {}

    try {
      final convos = await ref.read(chatRepositoryProvider).getConversations();
      for (final c in convos) {
        if (c.id.trim().isEmpty) continue;
        final idHit = uid != null && uid.isNotEmpty && c.peerUserId == uid;
        final nameHit =
            uname.isNotEmpty &&
            (c.peerUsername ?? '')
                    .trim()
                    .replaceFirst(RegExp(r'^@+'), '')
                    .toLowerCase() ==
                uname;
        if (idHit || nameHit) return c.id.trim();
      }
    } catch (_) {}

    return null;
  }

  Future<void> _openMatchedChat() async {
    if (_openingChat || _dismissing) return;
    setState(() => _openingChat = true);

    final convId = await _resolveConversationId();
    final cleanName = _cleanUsername();

    await _dismiss();

    final ctx = appRootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    if (convId != null && convId.isNotEmpty) {
      GoRouter.of(ctx).go(
        '/app/chat/$convId',
        extra: {
          'title': cleanName.isNotEmpty ? cleanName : 'Chat',
          'peerUserId': widget.peerUserId,
          'peerImage': widget.peerImage,
        },
      );
    } else {
      GoRouter.of(ctx).go('/app/chat');
    }
  }

  @override
  void dispose() {
    _fadeCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cleanName = _cleanUsername();
    final handle = cleanName.isNotEmpty ? '@$cleanName' : '';

    return Positioned.fill(
      child: FadeTransition(
        opacity: _fadeCtrl,
        child: Material(
          color: const Color(0xFF0A0202),
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 650),
            layoutBuilder: (currentChild, previousChildren) => Stack(
              fit: StackFit.expand,
              children: [
                ...previousChildren,
                ?currentChild,
              ],
            ),
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: CurvedAnimation(
                parent: animation,
                curve: Curves.easeOut,
              ),
              child: child,
            ),
            child: !_showFinalScreen
                ? Stack(
                    key: const ValueKey('match-intro-sequence'),
                    fit: StackFit.expand,
                    children: [
                      for (var i = 0; i <= _frameIndex; i++)
                        TweenAnimationBuilder<double>(
                          key: ValueKey('match-frame-$i'),
                          tween: Tween<double>(
                            begin: i == 0 ? 1.0 : 0.0,
                            end: 1.0,
                          ),
                          duration: Duration(milliseconds: i == 0 ? 0 : 420),
                          curve: Curves.easeOut,
                          builder: (_, value, child) => Opacity(
                            opacity: value,
                            child: child,
                          ),
                          child: Image.asset(
                            _MatchAnimationOverlay.introFrames[i],
                            fit: BoxFit.cover,
                            width: double.infinity,
                            height: double.infinity,
                            gaplessPlayback: true,
                            filterQuality: FilterQuality.high,
                          ),
                        ),
                    ],
                  )
                : Stack(
                    key: const ValueKey('match-final-screen'),
                    fit: StackFit.expand,
                    children: [
                      Image.asset(
                        _MatchAnimationOverlay.finalBgAsset,
                        fit: BoxFit.cover,
                        width: double.infinity,
                        height: double.infinity,
                      ),
                      SafeArea(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 32),
                          child: Column(
                            children: [
                              Align(
                                alignment: Alignment.topRight,
                                child: Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: IconButton(
                                    onPressed: () => unawaited(_dismiss()),
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      color: Colors.white,
                                      size: 28,
                                    ),
                                    tooltip: 'Close',
                                  ),
                                ),
                              ),
                              const SizedBox(height: 36),
                              Text(
                                'New Match!',
                                textAlign: TextAlign.center,
                                style: GoogleFonts.dmSans(
                                  color: Colors.white,
                                  fontSize: 42,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.5,
                                ),
                              ),
                              if (handle.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Text(
                                  handle,
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: GoogleFonts.dmSans(
                                    color: Colors.white.withValues(alpha: 0.92),
                                    fontSize: 22,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ],
                              const Spacer(),
                              SizedBox(
                                width: double.infinity,
                                height: 54,
                                child: ElevatedButton(
                                  onPressed: _openingChat
                                      ? null
                                      : () => unawaited(_openMatchedChat()),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor:
                                        _MatchAnimationOverlay.matchOrange,
                                    disabledBackgroundColor:
                                        _MatchAnimationOverlay.matchOrange
                                            .withValues(alpha: 0.75),
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                  ),
                                  child: _openingChat
                                      ? const SizedBox(
                                          width: 22,
                                          height: 22,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2.4,
                                            color: Colors.white,
                                          ),
                                        )
                                      : Text(
                                          'Say Hi',
                                          style: GoogleFonts.dmSans(
                                            color: Colors.white,
                                            fontSize: 18,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                ),
                              ),
                              const SizedBox(height: 44),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
