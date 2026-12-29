import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Scrollable page inside a vertical pager of profiles.
///
/// - Left and right lanes: an up / down swipe always goes to the pager, so it
///   opens the next or previous profile.
/// - Middle: the swipe scrolls this page while there is content left in that
///   direction. At the end the scroll stops, and one more swipe goes to the
///   pager. A page without extra content never holds the swipe back.
class FeedSwipeZones extends StatefulWidget {
  const FeedSwipeZones({
    super.key,
    required this.children,
    this.padding,
    this.onReachedEnd,
  });

  final List<Widget> children;
  final EdgeInsetsGeometry? padding;

  /// The last content is visible, so the next swipe up leaves this profile.
  final VoidCallback? onReachedEnd;

  /// Width of each side lane, as a part of the page width.
  static const sideLane = 0.2;

  @override
  State<FeedSwipeZones> createState() => _FeedSwipeZonesState();
}

class _FeedSwipeZonesState extends State<FeedSwipeZones> {
  /// A few hidden pixels are only padding, not something to scroll to.
  static const _edge = 4.0;

  final _ctrl = ScrollController();
  ScrollHoldController? _hold;
  Drag? _drag;
  bool _atStart = true;
  bool _atEnd = true;
  bool _endReported = false;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_checkEnd);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _checkEnd();
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _checkEnd() {
    if (!_ctrl.hasClients) return;
    final atStart = !_canScroll(1);
    final atEnd = !_canScroll(-1);
    if (atStart != _atStart || atEnd != _atEnd) {
      setState(() {
        _atStart = atStart;
        _atEnd = atEnd;
      });
    }
    if (atEnd && !_endReported) {
      _endReported = true;
      widget.onReachedEnd?.call();
    }
  }

  /// Screen readers scroll by action instead of by touch.
  void _scrollBy(double pages) {
    if (!_ctrl.hasClients) return;
    final position = _ctrl.position;
    unawaited(
      position.animateTo(
        (position.pixels + pages * position.viewportDimension).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      ),
    );
  }

  bool _isMiddle(Offset local) {
    final width = context.size?.width ?? 0;
    final lane = width * FeedSwipeZones.sideLane;
    return local.dx >= lane && local.dx <= width - lane;
  }

  /// [fingerDelta] below zero means the finger moves up.
  bool _canScroll(double fingerDelta) {
    if (!_ctrl.hasClients) return false;
    final position = _ctrl.position;
    return fingerDelta < 0
        ? position.extentAfter > _edge
        : position.extentBefore > _edge;
  }

  void _cancel() {
    _hold?.cancel();
    _drag?.cancel();
  }

  @override
  Widget build(BuildContext context) {
    final settings = MediaQuery.maybeGestureSettingsOf(context);
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        _MiddleDragRecognizer:
            GestureRecognizerFactoryWithHandlers<_MiddleDragRecognizer>(
              () => _MiddleDragRecognizer(
                isMiddle: _isMiddle,
                canScroll: _canScroll,
              ),
              (recognizer) => recognizer
                ..gestureSettings = settings
                ..onDown = (_) {
                  if (_ctrl.hasClients) {
                    _hold = _ctrl.position.hold(() => _hold = null);
                  }
                }
                ..onStart = (details) {
                  if (_ctrl.hasClients) {
                    _drag = _ctrl.position.drag(details, () => _drag = null);
                  }
                }
                ..onUpdate = ((details) => _drag?.update(details))
                ..onEnd = ((details) => _drag?.end(details))
                ..onCancel = _cancel,
            ),
      },
      child: Semantics(
        container: true,
        onScrollUp: _atEnd ? null : () => _scrollBy(0.8),
        onScrollDown: _atStart ? null : () => _scrollBy(-0.8),
        child: ListView(
          controller: _ctrl,
          primary: false,
          // Drags arrive through the recognizer above.
          physics: const NeverScrollableScrollPhysics(
            parent: ClampingScrollPhysics(),
          ),
          padding: widget.padding,
          children: widget.children,
        ),
      ),
    );
  }
}

/// Takes a vertical drag only in the middle, and only when the page can move
/// that way. Everything else is left to the pager around it.
class _MiddleDragRecognizer extends VerticalDragGestureRecognizer {
  _MiddleDragRecognizer({required this.isMiddle, required this.canScroll});

  final bool Function(Offset local) isMiddle;
  final bool Function(double fingerDelta) canScroll;

  @override
  bool isPointerAllowed(PointerEvent event) =>
      isMiddle(event.localPosition) && super.isPointerAllowed(event);

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) =>
      super.hasSufficientGlobalDistanceToAccept(
        pointerDeviceKind,
        deviceTouchSlop,
      ) &&
      canScroll(globalDistanceMoved);
}

/// "Swipe up for next profile", shown for a moment. Never blocks touches.
class NextProfileHint extends StatelessWidget {
  const NextProfileHint({super.key, required this.visible});

  final bool visible;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ExcludeSemantics(
        excluding: !visible,
        child: AnimatedOpacity(
          opacity: visible ? 1 : 0,
          duration: const Duration(milliseconds: 250),
          child: Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(20),
              ),
              child: const Padding(
                padding: EdgeInsets.fromLTRB(10, 6, 14, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.keyboard_arrow_up_rounded,
                      size: 20,
                      color: Colors.white,
                    ),
                    SizedBox(width: 4),
                    Text(
                      'Swipe up for next profile',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
