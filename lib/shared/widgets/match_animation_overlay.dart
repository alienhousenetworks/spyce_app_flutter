import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/router/app_router.dart';
import '../../data/repositories/api_repositories.dart';

/// Tracks matches that have already shown the overlay so each match plays once.
final Set<String> _shownMatchKeys = <String>{};
bool _matchOverlayVisible = false;

/// Plays the continuous "New Match" animation on the root [Overlay]:
/// 1) 0–900 ms: left character glides in from left/above, right from right/below
///    with [Curves.easeOutCubic] on a solid `#0A0000` background.
/// 2) 900–1100 ms: 200 ms hold.
/// 3) 1100–1500 ms: "New Match!", `@username`, and `#D83A14` "Say Hi" fade in.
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
  final matchKey = _buildMatchKey(
    conversationId: resolvedConvId,
    peerUserId: peerUserId,
    username: username,
  );
  if (_matchOverlayVisible) return;
  if (matchKey != null && !_shownMatchKeys.add(matchKey)) return;

  _matchOverlayVisible = true;
  late final OverlayEntry entry;
  var removed = false;
  void removeEntry() {
    if (removed) return;
    removed = true;
    _matchOverlayVisible = false;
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

String? _buildMatchKey({
  String? conversationId,
  String? peerUserId,
  String? username,
}) {
  final cid = conversationId?.trim();
  if (cid != null && cid.isNotEmpty) return 'conv:$cid';
  final uid = peerUserId?.trim();
  if (uid != null && uid.isNotEmpty) return 'uid:$uid';
  final uname = username
      ?.trim()
      .replaceFirst(RegExp(r'^@+'), '')
      .toLowerCase();
  if (uname != null && uname.isNotEmpty) return 'user:$uname';
  return null;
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

  static const Color backgroundColor = Color(0xFF0A0000);
  static const Color sayHiOrange = Color(0xFFD83A14);
  static const String leftCharacterAsset =
      'assets/animations/match/match_left.png';
  static const String rightCharacterAsset =
      'assets/animations/match/match_right.png';

  /// Total duration: 1600 ms glide + 300 ms hold + 700 ms fade-in = 2600 ms.
  static const Duration totalDuration = Duration(milliseconds: 2600);

  @override
  ConsumerState<_MatchAnimationOverlay> createState() =>
      _MatchAnimationOverlayState();
}

class _MatchAnimationOverlayState extends ConsumerState<_MatchAnimationOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<Offset> _leftSlide;
  late final Animation<Offset> _rightSlide;
  late final Animation<double> _contentFade;

  bool _started = false;
  bool _dismissing = false;
  bool _openingChat = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: _MatchAnimationOverlay.totalDuration,
    );

    // 0–1600 ms: both characters glide in slowly together.
    final glideCurve = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.0, 1600 / 2600, curve: Curves.easeOutCubic),
    );
    _leftSlide = Tween<Offset>(
      begin: const Offset(-0.62, -0.09),
      end: Offset.zero,
    ).animate(glideCurve);
    _rightSlide = Tween<Offset>(
      begin: const Offset(0.62, 0.09),
      end: Offset.zero,
    ).animate(glideCurve);

    // 1600–1900 ms: 300 ms hold.
    // 1900–2600 ms: text and "Say Hi" button fade in gently.
    _contentFade = CurvedAnimation(
      parent: _controller,
      curve: const Interval(1900 / 2600, 1.0, curve: Curves.easeOut),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_started) {
      _started = true;
      unawaited(_precacheAndPlay());
    }
  }

  Future<void> _precacheAndPlay() async {
    try {
      await Future.wait([
        precacheImage(
          const AssetImage(_MatchAnimationOverlay.leftCharacterAsset),
          context,
        ),
        precacheImage(
          const AssetImage(_MatchAnimationOverlay.rightCharacterAsset),
          context,
        ),
      ]);
    } catch (_) {
      // Continue playing even if precache fails.
    }
    if (!mounted || _dismissing) return;
    await _controller.forward();
  }

  Future<void> _dismiss() async {
    if (_dismissing) return;
    _dismissing = true;
    widget.onFinished();
  }

  String _cleanUsername() {
    return (widget.username ?? '').trim().replaceFirst(RegExp(r'^@+'), '');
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
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cleanName = _cleanUsername();
    final handle = cleanName.isNotEmpty ? '@$cleanName' : '';

    return Positioned.fill(
      child: Material(
        color: _MatchAnimationOverlay.backgroundColor,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Left character gliding in from off-screen left & slightly above.
            SlideTransition(
              position: _leftSlide,
              child: Image.asset(
                _MatchAnimationOverlay.leftCharacterAsset,
                fit: BoxFit.cover,
                width: double.infinity,
                height: double.infinity,
                gaplessPlayback: true,
                filterQuality: FilterQuality.high,
              ),
            ),
            // Right character gliding in from off-screen right & slightly below.
            SlideTransition(
              position: _rightSlide,
              child: Image.asset(
                _MatchAnimationOverlay.rightCharacterAsset,
                fit: BoxFit.cover,
                width: double.infinity,
                height: double.infinity,
                gaplessPlayback: true,
                filterQuality: FilterQuality.high,
              ),
            ),
            // Text, close button, and "Say Hi" button fade in at 1100–1500 ms.
            FadeTransition(
              opacity: _contentFade,
              child: SafeArea(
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
                            backgroundColor: _MatchAnimationOverlay.sayHiOrange,
                            disabledBackgroundColor: _MatchAnimationOverlay
                                .sayHiOrange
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
            ),
          ],
        ),
      ),
    );
  }
}
