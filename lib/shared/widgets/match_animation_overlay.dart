import 'dart:async';

import 'package:flutter/material.dart';

/// Plays the full-screen PNG frame sequence (`assets/animations/match/m1.png`
/// through `m7.png`) on the root [Overlay] once, then fades out and removes
/// itself. Tap anywhere to dismiss early.
void showMatchAnimation(BuildContext context) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;

  late final OverlayEntry entry;
  var removed = false;
  void removeEntry() {
    if (removed) return;
    removed = true;
    entry.remove();
  }

  entry = OverlayEntry(
    builder: (_) => _MatchAnimationOverlay(onFinished: removeEntry),
  );
  overlay.insert(entry);
}

class _MatchAnimationOverlay extends StatefulWidget {
  const _MatchAnimationOverlay({required this.onFinished});

  final VoidCallback onFinished;

  static const List<String> frames = [
    'assets/animations/match/m1.png',
    'assets/animations/match/m2.png',
    'assets/animations/match/m3.png',
    'assets/animations/match/m4.png',
    'assets/animations/match/m5.png',
    'assets/animations/match/m6.png',
    'assets/animations/match/m7.png',
  ];

  // Per-frame durations: quick heart pulse (m1-m5), then hold "It's a Match" (m6-m7).
  static const List<int> frameDurationsMs = [
    120,
    120,
    120,
    120,
    140,
    450,
    650,
  ];

  @override
  State<_MatchAnimationOverlay> createState() => _MatchAnimationOverlayState();
}

class _MatchAnimationOverlayState extends State<_MatchAnimationOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fadeCtrl;
  int _frameIndex = 0;
  bool _started = false;
  bool _dismissing = false;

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
        for (final path in _MatchAnimationOverlay.frames)
          precacheImage(AssetImage(path), context),
      ]);
    } catch (_) {
      // Continue even if a frame precache fails.
    }
    if (!mounted || _dismissing) return;

    await _fadeCtrl.forward();

    for (var i = 0; i < _MatchAnimationOverlay.frames.length; i++) {
      if (!mounted || _dismissing) return;
      if (_frameIndex != i) {
        setState(() => _frameIndex = i);
      }
      await Future<void>.delayed(
        Duration(milliseconds: _MatchAnimationOverlay.frameDurationsMs[i]),
      );
    }

    await _dismiss();
  }

  Future<void> _dismiss() async {
    if (_dismissing) return;
    _dismissing = true;
    if (mounted) {
      await _fadeCtrl.reverse();
    }
    widget.onFinished();
  }

  @override
  void dispose() {
    _fadeCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(_dismiss()),
        child: FadeTransition(
          opacity: _fadeCtrl,
          child: ColoredBox(
            color: Colors.black,
            child: Image.asset(
              _MatchAnimationOverlay.frames[_frameIndex],
              fit: BoxFit.cover,
              width: double.infinity,
              height: double.infinity,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
            ),
          ),
        ),
      ),
    );
  }
}
