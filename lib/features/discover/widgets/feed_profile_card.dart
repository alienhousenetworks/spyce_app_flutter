import 'dart:async';
import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/theme/feed_backgrounds.dart';
import '../../../core/theme/spyce_colors.dart';
import '../../../core/utils/bio_title.dart';
import '../../../core/utils/profile_age.dart';
import '../../../core/utils/distance_display.dart';
import '../../../core/utils/media_url.dart';
import '../../../core/utils/presence_labels.dart';
import '../../../data/models/user_models.dart';
import 'discovery_page_physics.dart';
import 'feed_swipe_zones.dart';
import '../../../shared/widgets/media_user_id_watermark.dart';
import '../../../shared/widgets/feed_vignette.dart';
import '../../../shared/widgets/spyce_widgets.dart';
import '../../../shared/widgets/turn_on_stickers.dart';
import '../../auth/auth_controller.dart';

enum FeedLikeFeedback { liked, alreadyLiked }

/// Horizontal multi-page feed card matching SPYCE design screenshots:
/// Hero · Photos (if any) · Details + hot takes · Turn-ons (stickers)
class FeedProfileCard extends ConsumerStatefulWidget {
  const FeedProfileCard({
    super.key,
    required this.profile,
    required this.onLike,
    this.onMessage,
    this.onPass,
    this.liked = false,
    this.messaged = false,
    this.showLikeButton = true,
    this.inProfileFeed = false,
    this.showNextProfileHint = true,
  });

  final FeedProfile profile;
  final Future<FeedLikeFeedback?> Function() onLike;

  /// Shown beside like when gender+sexuality DM matrix allows messaging.
  final VoidCallback? onMessage;
  final VoidCallback? onPass;
  final bool liked;
  final bool messaged;
  final bool showLikeButton;

  /// True inside Discover, where up / down swipes open other profiles. The
  /// side lanes then belong to the feed and the middle scrolls the page.
  final bool inProfileFeed;

  /// When false (e.g. peer profile view), enables swipe zones without showing
  /// the "Swipe up for next profile" hint.
  final bool showNextProfileHint;

  @override
  ConsumerState<FeedProfileCard> createState() => _FeedProfileCardState();
}

class _FeedProfileCardState extends ConsumerState<FeedProfileCard> {
  late final PageController _pageCtrl;
  int _page = 0;
  int _photoIdx = 0;

  static const _hintPrefsKey = 'discover_next_profile_hint_count';
  static const _hintMaxTimes = 3;
  bool _hintVisible = false;
  bool _hintAsked = false;
  Timer? _hintTimer;

  @override
  void initState() {
    super.initState();
    _pageCtrl = PageController();
  }

  /// Explains the swipe at the end of a page, only the first few times.
  Future<void> _showNextHint() async {
    if (!widget.inProfileFeed || !widget.showNextProfileHint || _hintAsked) {
      return;
    }
    _hintAsked = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final shown = prefs.getInt(_hintPrefsKey) ?? 0;
      if (shown >= _hintMaxTimes || !mounted) return;
      await prefs.setInt(_hintPrefsKey, shown + 1);
    } catch (_) {
      return;
    }
    if (!mounted) return;
    setState(() => _hintVisible = true);
    _hintTimer = Timer(const Duration(milliseconds: 2500), () {
      if (mounted) setState(() => _hintVisible = false);
    });
  }

  @override
  void dispose() {
    _hintTimer?.cancel();
    _pageCtrl.dispose();
    super.dispose();
  }

  List<_FeedPage> get _pages {
    final p = widget.profile;
    // Photos page only when user uploaded real photos (not admin pool avatar)
    final pages = <_FeedPage>[
      _FeedPage.hero,
      if (p.hasUserPhotos && p.galleryImages.isNotEmpty) _FeedPage.photos,
      _FeedPage.details,
      _FeedPage.turnOns,
    ];
    return pages;
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    // Anti-leak: stamp the *viewer username* only (never user id / @badge).
    // Username is loaded from profile into auth ( /users/me has no username ).
    final viewerUsername = ref.watch(viewerUsernameProvider);
    final accent = SpyceColors.accentForVariant(p.bgVariantId);
    final bgAsset = FeedBackgrounds.resolve(
      bgId: p.bgId,
      bgVariantId: p.bgVariantId,
      layoutId: p.layoutId,
      seed: p.id.hashCode,
    );
    final pages = _pages;

    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(28),
        child: FeedSvgBackground(
          assetPath: bgAsset,
          accent: accent,
          child: Stack(
            children: [
              // Vignette sits behind the card content (details, like button, dots)
              const Positioned.fill(
                child: RepaintBoundary(child: FeedVignette(height: 130)),
              ),
              Positioned.fill(
                child: PageView.builder(
                  controller: _pageCtrl,
                  physics: const _FastHorizontalPagePhysics(),
                  dragStartBehavior: DragStartBehavior.down,
                  itemCount: pages.length,
                  onPageChanged: (i) => setState(() => _page = i),
                  itemBuilder: (context, index) {
                    return RepaintBoundary(
                      child: switch (pages[index]) {
                        _FeedPage.hero => _HeroPage(
                          profile: p,
                          liked: widget.liked,
                          messaged: widget.messaged,
                          showLikeButton: widget.showLikeButton,
                          onLike: widget.onLike,
                          onMessage: widget.onMessage,
                          viewerUsername: viewerUsername,
                        ),
                        _FeedPage.photos => _PhotosPage(
                          images: p.galleryImages,
                          selected: _photoIdx,
                          onSelect: (i) => setState(() => _photoIdx = i),
                          username: viewerUsername,
                          intent: p.intent,
                        ),
                        _FeedPage.details => _DetailsPage(
                          profile: p,
                          inProfileFeed: widget.inProfileFeed,
                          onReachedEnd: _showNextHint,
                        ),
                        _FeedPage.turnOns => _TurnOnsPage(
                          profile: p,
                          inProfileFeed: widget.inProfileFeed,
                          onReachedEnd: _showNextHint,
                        ),
                      },
                    );
                  },
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 14,
                child: IgnorePointer(
                  child: _PageDots(count: pages.length, index: _page),
                ),
              ),
              if (widget.inProfileFeed && widget.showNextProfileHint)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 32,
                  child: NextProfileHint(visible: _hintVisible),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _FeedPage { hero, photos, details, turnOns }

/// Snappier horizontal paging so a light flick moves smoothly between
/// Hero, Photos, Details, and Turn-ons slides.
class _FastHorizontalPagePhysics extends DiscoveryPageScrollPhysics {
  const _FastHorizontalPagePhysics({super.parent})
    : super(stiffness: 520, dampingRatio: 1.0);

  @override
  _FastHorizontalPagePhysics applyTo(ScrollPhysics? ancestor) {
    return _FastHorizontalPagePhysics(parent: buildParent(ancestor));
  }

  @override
  double get minFlingVelocity => 120.0;

  @override
  double get dragStartDistanceMotionThreshold => 4.0;
}

/// Current mood pills for the feed hero (first page).
class _MoodChips extends StatelessWidget {
  const _MoodChips({required this.moods});

  final List<String> moods;

  @override
  Widget build(BuildContext context) {
    final shown = moods.where((m) => m.trim().isNotEmpty).take(3).toList();
    if (shown.isEmpty) return const SizedBox.shrink();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'Current mood',
          style: GoogleFonts.dmSans(
            color: SpyceColors.white.withValues(alpha: 0.75),
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.4,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final mood in shown)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: SpyceColors.feedFlame.withValues(alpha: 0.32),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: SpyceColors.feedFlameSoft.withValues(alpha: 0.65),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('✨', style: TextStyle(fontSize: 12)),
                    const SizedBox(width: 4),
                    Text(
                      mood,
                      style: GoogleFonts.dmSans(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// Details and turn-ons content: with swipe zones in the feed, a plain list on
/// a single profile, where the whole width scrolls.
Widget _pageList({
  required bool inProfileFeed,
  required VoidCallback onReachedEnd,
  required List<Widget> children,
}) {
  const padding = EdgeInsets.fromLTRB(20, 28, 20, 44);
  return inProfileFeed
      ? FeedSwipeZones(
          padding: padding,
          onReachedEnd: onReachedEnd,
          children: children,
        )
      : ListView(padding: padding, children: children);
}

class _PageDots extends StatelessWidget {
  const _PageDots({required this.count, required this.index});

  final int count;
  final int index;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(count, (i) {
        final on = i == index;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          width: on ? 18 : 7,
          height: 7,
          margin: const EdgeInsets.symmetric(horizontal: 3),
          decoration: BoxDecoration(
            color: on
                ? SpyceColors.white
                : SpyceColors.white.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(8),
          ),
        );
      }),
    );
  }
}

// ── Page 1: Hero ─────────────────────────────────────────────

class _HeroPage extends StatefulWidget {
  const _HeroPage({
    required this.profile,
    required this.liked,
    this.messaged = false,
    required this.showLikeButton,
    required this.onLike,
    this.onMessage,
    this.viewerUsername,
  });

  final FeedProfile profile;
  final bool liked;
  final bool messaged;
  final bool showLikeButton;
  final Future<FeedLikeFeedback?> Function() onLike;
  final VoidCallback? onMessage;

  /// Logged-in viewer username for anti-leak watermark (not the profile owner).
  final String? viewerUsername;

  @override
  State<_HeroPage> createState() => _HeroPageState();
}

class _HeroPageState extends State<_HeroPage>
    with SingleTickerProviderStateMixin {
  final ScrollController _scrollCtrl = ScrollController();
  late final AnimationController _bioCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
    reverseDuration: const Duration(milliseconds: 420),
  );
  late final Animation<double> _bioAnim = CurvedAnimation(
    parent: _bioCtrl,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInOutCubic,
  );
  bool _bioExpanded = false;
  FeedLikeFeedback? _likeFeedback;
  Timer? _likeFeedbackTimer;
  bool _likePending = false;
  int _likeRequestGeneration = 0;

  void _setBioExpanded(bool expanded) {
    if (_bioExpanded == expanded) return;
    setState(() => _bioExpanded = expanded);
    if (expanded) {
      _bioCtrl.forward();
    } else {
      _bioCtrl.reverse();
    }
  }

  @override
  void didUpdateWidget(covariant _HeroPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profile.id != widget.profile.id) {
      _likeFeedbackTimer?.cancel();
      _likeFeedback = null;
      _likePending = false;
      _likeRequestGeneration++;
      _bioExpanded = false;
      _bioCtrl.value = 0;
      if (_scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
    }
  }

  Future<void> _handleLike() async {
    if (_likePending) return;
    _likePending = true;
    final generation = ++_likeRequestGeneration;
    _likeFeedbackTimer?.cancel();
    setState(() => _likeFeedback = null);
    try {
      final feedback = await widget.onLike();
      if (!mounted || generation != _likeRequestGeneration || feedback == null) {
        return;
      }
      setState(() => _likeFeedback = feedback);
      _likeFeedbackTimer = Timer(const Duration(milliseconds: 2500), () {
        if (mounted) setState(() => _likeFeedback = null);
      });
    } finally {
      if (generation == _likeRequestGeneration) _likePending = false;
    }
  }

  @override
  void dispose() {
    _likeFeedbackTimer?.cancel();
    _bioCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  Widget _buildUpperDetails({
    required BuildContext context,
    required FeedProfile p,
    required String? hero,
    required bool hasBio,
    required String? bioTitleText,
    required String? genderLabel,
    required String? distanceLabel,
    required String? sexualityLabel,
    required double photoW,
    required double h,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(height: hasBio ? 16 : 28),
        Container(
          width: photoW,
          height: h,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
          ),
          child: Stack(
            fit: StackFit.expand,
            alignment: Alignment.center,
            children: [
              if (hero != null && hero.isNotEmpty)
                MediaUserIdWatermark(
                  username: widget.viewerUsername,
                  child: CachedNetworkImage(
                    imageUrl: hero,
                    fit: BoxFit.cover,
                    alignment: Alignment.topCenter,
                    width: photoW,
                    height: h,
                    memCacheWidth:
                        (photoW * MediaQuery.devicePixelRatioOf(context))
                            .round()
                            .clamp(200, 1600),
                    fadeInDuration: const Duration(milliseconds: 150),
                    placeholder: (_, _) => const Center(
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: SpyceColors.feedFlameSoft,
                        ),
                      ),
                    ),
                    errorWidget: (_, _, _) =>
                        _AvatarPlaceholder(name: p.shortName),
                  ),
                )
              else
                _AvatarPlaceholder(name: p.shortName),
            ],
          ),
        ),
        SizedBox(height: hasBio ? 12 : 16),
        Builder(
          builder: (context) {
            final nameText = p.displayName.trim();
            final ageText = (formatAge(p.age, hideAge: p.hideAge) ?? '').trim();
            final baseSize = hasBio ? 28.0 : 32.0;
            final ageSize = hasBio ? 36.0 : 40.0;
            final baseStyle = GoogleFonts.grandstander(
              fontSize: baseSize,
              fontWeight: FontWeight.w700,
              color: SpyceColors.white,
              height: 1.1,
            );
            return Text.rich(
              TextSpan(
                style: baseStyle,
                children: [
                  if (nameText.isNotEmpty) TextSpan(text: nameText),
                  if (nameText.isNotEmpty && ageText.isNotEmpty)
                    const TextSpan(text: ' , '),
                  if (ageText.isNotEmpty)
                    TextSpan(
                      text: ageText,
                      style: baseStyle.copyWith(fontSize: ageSize),
                    ),
                ],
              ),
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            );
          },
        ),
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            if (genderLabel != null && genderLabel.isNotEmpty)
              _HeroMetaPill(text: genderLabel),
            if (distanceLabel != null && distanceLabel.isNotEmpty)
              _HeroMetaPill(text: distanceLabel.replaceFirst('~', '').trim()),
            if (sexualityLabel != null && sexualityLabel.isNotEmpty)
              _HeroMetaPill(text: sexualityLabel),
          ],
        ),
        const SizedBox(height: 8),
        _PresenceStatusChip(
          isOnline: p.isOnline,
          lastSeen: p.lastSeen,
          lastActiveAt: p.lastActiveAt,
        ),
        if (bioTitleText != null) ...[
          const SizedBox(height: 12),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: hasBio ? () => _setBioExpanded(true) : null,
            child: _GlassBox(
              radius: 26,
              padding: const EdgeInsets.symmetric(
                horizontal: 20,
                vertical: 9,
              ),
              child: Text(
                bioTitleText,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.gamjaFlower(
                  color: SpyceColors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.2,
                ),
              ),
            ),
          ),
        ],
        if (hasBio) ...[
          const SizedBox(height: 4),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _setBioExpanded(true),
            child: const Padding(
              padding: EdgeInsets.all(6),
              child: Icon(
                Icons.keyboard_arrow_up_rounded,
                color: SpyceColors.white,
                size: 34,
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildExpandedBio({
    required FeedProfile p,
    required String? bioTitleText,
    required String bioBody,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 52),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _setBioExpanded(false),
            child: _GlassBox(
              radius: 26,
              padding: const EdgeInsets.fromLTRB(22, 22, 22, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (bioTitleText != null) ...[
                    Text(
                      bioTitleText,
                      textAlign: TextAlign.center,
                      style: GoogleFonts.gamjaFlower(
                        color: SpyceColors.white,
                        fontSize: 30,
                        fontWeight: FontWeight.w700,
                        height: 1.15,
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 280),
                    child: SingleChildScrollView(
                      physics: const BouncingScrollPhysics(),
                      child: Text(
                        bioBody,
                        textAlign: TextAlign.center,
                        style: GoogleFonts.gamjaFlower(
                          color: SpyceColors.white,
                          fontSize: 22,
                          height: 1.38,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _setBioExpanded(false),
            child: const Padding(
              padding: EdgeInsets.all(6),
              child: Icon(
                Icons.keyboard_arrow_down_rounded,
                color: SpyceColors.white,
                size: 36,
              ),
            ),
          ),
          if (p.moods.isNotEmpty) ...[
            const SizedBox(height: 8),
            _MoodChips(moods: p.moods),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    final hero = resolveMediaUrl(p.heroImageUrl);
    final size = MediaQuery.sizeOf(context);
    final bioParts = BioTitle.split(p.bio);
    final hasBio = bioParts.body.isNotEmpty;
    final bioTitleText = bioParts.title ?? (hasBio ? 'About me' : null);
    final distanceLabel = generalizedDistanceLabel(p.distanceKm);
    final genderLabel = p.gender?.trim();
    final sexualityLabel = p.sexuality?.trim();
    final photoW = size.width * 0.56;
    final h = photoW * 1.15;

    return Stack(
      children: [
        // This page does not scroll: a swipe anywhere opens the next profile.
        Positioned.fill(
          child: LayoutBuilder(
            builder: (context, constraints) {
              return SingleChildScrollView(
                controller: _scrollCtrl,
                physics: const NeverScrollableScrollPhysics(),
                primary: false,
                padding: EdgeInsets.fromLTRB(
                  20,
                  10,
                  20,
                  _likeFeedback != null ? 132 : 108,
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: (constraints.maxHeight - 106).clamp(
                      0.0,
                      double.infinity,
                    ),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AnimatedBuilder(
                        animation: _bioAnim,
                        builder: (context, _) {
                          final t = _bioAnim.value;
                          final upperScale = 1.0 - (0.14 * t);
                          final upperOffsetY = -28.0 * t;
                          final upperOpacity = (1.0 - (t * 1.15)).clamp(0.0, 1.0);
                          final upperMatrix = Matrix4.identity()
                            ..setEntry(3, 2, 0.0012)
                            ..translateByDouble(0.0, upperOffsetY, 0.0, 1.0)
                            ..scaleByDouble(upperScale, upperScale, 1.0, 1.0)
                            ..rotateX(0.09 * t);

                          final bioScale = 0.78 + (0.22 * t);
                          final bioOffsetY = 46.0 * (1.0 - t);
                          final bioOpacity = ((t - 0.05) / 0.95).clamp(0.0, 1.0);
                          final bioMatrix = Matrix4.identity()
                            ..setEntry(3, 2, 0.0012)
                            ..translateByDouble(0.0, bioOffsetY, 0.0, 1.0)
                            ..scaleByDouble(bioScale, bioScale, 1.0, 1.0)
                            ..rotateX(-0.08 * (1.0 - t));

                          return Stack(
                            alignment: Alignment.topCenter,
                            children: [
                              IgnorePointer(
                                ignoring: _bioExpanded && hasBio,
                                child: Opacity(
                                  opacity: hasBio ? upperOpacity : 1.0,
                                  child: Transform(
                                    alignment: Alignment.center,
                                    transform: hasBio
                                        ? upperMatrix
                                        : Matrix4.identity(),
                                    child: _buildUpperDetails(
                                      context: context,
                                      p: p,
                                      hero: hero,
                                      hasBio: hasBio,
                                      bioTitleText: bioTitleText,
                                      genderLabel: genderLabel,
                                      distanceLabel: distanceLabel,
                                      sexualityLabel: sexualityLabel,
                                      photoW: photoW,
                                      h: h,
                                    ),
                                  ),
                                ),
                              ),
                              if (hasBio && t > 0.001)
                                IgnorePointer(
                                  ignoring: !_bioExpanded,
                                  child: Opacity(
                                    opacity: bioOpacity,
                                    child: Transform(
                                      alignment: Alignment.center,
                                      transform: bioMatrix,
                                      child: _buildExpandedBio(
                                        p: p,
                                        bioTitleText: bioTitleText,
                                        bioBody: bioParts.body,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        // Pinned action footer: sits below short bios, overlaps cleanly over long bios.
        if (widget.showLikeButton ||
            (p.canDirectMessage && widget.onMessage != null))
          Positioned(
            left: 20,
            right: 20,
            bottom: 26,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  child: widget.showLikeButton && _likeFeedback != null
                      ? Padding(
                          key: ValueKey(_likeFeedback),
                          padding: const EdgeInsets.only(bottom: 8),
                          child: IgnorePointer(
                            child: _LikeFeedbackPill(feedback: _likeFeedback!),
                          ),
                        )
                      : const SizedBox.shrink(key: ValueKey('no-pill')),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    // Keep the available message action independent of liking.
                    if (p.canDirectMessage && widget.onMessage != null) ...[
                      _ChatButton(
                        messaged: widget.messaged,
                        onTap: widget.onMessage!,
                      ),
                      if (widget.showLikeButton) const SizedBox(width: 20),
                    ],
                    if (widget.showLikeButton)
                      _LikeButton(
                        liked: widget.liked,
                        onTap: _handleLike,
                      ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _HeroMetaPill extends StatelessWidget {
  const _HeroMetaPill({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return _GlassBox(
      radius: 22,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      child: Text(
        text,
        style: GoogleFonts.grandstander(
          color: SpyceColors.white,
          fontSize: 13.5,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

/// Frosted dark glass surface matching the Figma Glass spec:
/// Light 0° / 25%, Refraction 70, Depth 30, Dispersion 20, Frost 16, Splay 20.
/// Fill: `#0B0F17`, Border: `#615A56`.
class _GlassBox extends StatelessWidget {
  const _GlassBox({
    required this.child,
    this.radius = 24,
    this.padding = const EdgeInsets.all(16),
    this.width,
  });

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(radius);
    return RepaintBoundary(
      child: Container(
        width: width,
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.26),
              blurRadius: 14,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: borderRadius,
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
            child: Container(
              padding: padding,
              decoration: BoxDecoration(
                borderRadius: borderRadius,
                color: Colors.black.withValues(alpha: 0.68),
                border: Border.all(
                  color: const Color(0xFF615A56),
                  width: 1.2,
                ),
              ),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

class _LikeFeedbackPill extends StatelessWidget {
  const _LikeFeedbackPill({required this.feedback});

  final FeedLikeFeedback feedback;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: SpyceColors.feedFlame.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: SpyceColors.feedFlameSoft.withValues(alpha: 0.6),
        ),
      ),
      child: Text(
        feedback == FeedLikeFeedback.liked ? 'Liked' : 'Already liked',
        style: GoogleFonts.dmSans(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}

/// Expandable bio that never blows past the hero layout.
/// Short bios stay compact; long ones clamp then expand in-place.
// ignore: unused_element
class _HeroBioBlock extends StatefulWidget {
  // ignore: unused_element_parameter
  const _HeroBioBlock({super.key, required this.bio});

  final String bio;

  @override
  State<_HeroBioBlock> createState() => _HeroBioBlockState();
}

class _HeroBioBlockState extends State<_HeroBioBlock> {
  static const int _collapsedLines = 3;
  static const double _maxExpandedHeight = 220;
  bool _bioExpanded = false;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final bioStyle = GoogleFonts.dmSans(
          color: SpyceColors.white.withValues(alpha: 0.92),
          fontSize: 14,
          height: 1.35,
          fontStyle: FontStyle.italic,
        );
        final textPainter = TextPainter(
          text: TextSpan(text: widget.bio, style: bioStyle),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: _collapsedLines,
          ellipsis: '\u2026',
        )..layout(maxWidth: constraints.maxWidth - 36);
        final overflows = textPainter.didExceedMaxLines;

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _bioExpanded = !_bioExpanded),
          child: AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withValues(alpha: 0.48),
                    Colors.black.withValues(alpha: 0.34),
                  ],
                ),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.22),
                  width: 1.0,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.28),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxHeight: _maxExpandedHeight,
                    ),
                    child: SingleChildScrollView(
                      physics: _bioExpanded
                          ? const BouncingScrollPhysics()
                          : const NeverScrollableScrollPhysics(),
                      child: Text(
                        widget.bio,
                        textAlign: TextAlign.center,
                        maxLines: _bioExpanded ? null : _collapsedLines,
                        overflow: _bioExpanded
                            ? TextOverflow.visible
                            : TextOverflow.ellipsis,
                        style: bioStyle,
                      ),
                    ),
                  ),
                  if (overflows) ...[
                    const SizedBox(height: 6),
                    Text(
                      _bioExpanded ? 'Show less' : 'Show more',
                      style: GoogleFonts.dmSans(
                        color: SpyceColors.feedFlameSoft,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.2,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PresenceStatusChip extends StatelessWidget {
  const _PresenceStatusChip({
    required this.isOnline,
    this.lastSeen,
    this.lastActiveAt,
  });

  final bool isOnline;
  final String? lastSeen;
  final DateTime? lastActiveAt;

  @override
  Widget build(BuildContext context) {
    final label = PresenceLabels.display(
      isOnline: isOnline,
      lastSeenLabel: lastSeen,
      lastActiveAt: lastActiveAt,
    );
    final online = isOnline || label.toLowerCase() == 'online';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: online
              ? SpyceColors.online.withValues(alpha: 0.55)
              : Colors.white24,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: online
                  ? SpyceColors.online
                  : SpyceColors.white.withValues(alpha: 0.45),
              boxShadow: online
                  ? [
                      BoxShadow(
                        color: SpyceColors.online.withValues(alpha: 0.55),
                        blurRadius: 6,
                      ),
                    ]
                  : null,
            ),
          ),
          const SizedBox(width: 7),
          Text(
            label,
            style: GoogleFonts.dmSans(
              color: online
                  ? SpyceColors.onlineSoft
                  : SpyceColors.white.withValues(alpha: 0.88),
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _LikeButton extends StatefulWidget {
  const _LikeButton({required this.liked, required this.onTap});

  final bool liked;
  final VoidCallback onTap;

  @override
  State<_LikeButton> createState() => _LikeButtonState();
}

class _LikeButtonState extends State<_LikeButton>
    with SingleTickerProviderStateMixin {
  static const List<String> _frames = [
    'assets/animations/like/l1.png',
    'assets/animations/like/l2.png',
    'assets/animations/like/l3.png',
    'assets/animations/like/l4.png',
  ];

  late final AnimationController _controller;
  bool _precached = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 520),
    );
    if (widget.liked) {
      _controller.value = 1.0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_precached) {
      _precached = true;
      for (final path in _frames) {
        precacheImage(AssetImage(path), context);
      }
    }
  }

  @override
  void didUpdateWidget(covariant _LikeButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.liked && widget.liked) {
      if (!_controller.isAnimating && _controller.value < 1.0) {
        _controller.forward(from: 0);
      }
    } else if (oldWidget.liked && !widget.liked) {
      _controller.reset();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (!widget.liked) {
      _controller.forward(from: 0);
    }
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      key: const ValueKey('feed-like-button'),
      behavior: HitTestBehavior.translucent,
      onTap: _handleTap,
      child: AnimatedScale(
        scale: widget.liked ? 1.08 : 1.0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutBack,
        child: SizedBox(
          width: 82,
          height: 82,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: -5,
                bottom: -1,
                width: 92,
                height: 126,
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, _) {
                    final frameIndex = widget.liked && _controller.isCompleted
                        ? _frames.length - 1
                        : (_controller.value * (_frames.length - 1))
                            .ceil()
                            .clamp(0, _frames.length - 1);
                    return Image.asset(
                      _frames[frameIndex],
                      width: 92,
                      height: 126,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      filterQuality: FilterQuality.high,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatButton extends StatelessWidget {
  const _ChatButton({required this.messaged, required this.onTap});

  final bool messaged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: onTap,
      child: AnimatedScale(
        scale: messaged ? 1.08 : 1.0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutBack,
        child: SizedBox(
          width: 82,
          height: 82,
          child: Transform.scale(
            scale: 1.38,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: SvgPicture.asset(
                messaged
                    ? 'assets/icons/chat_active.svg'
                    : 'assets/icons/chat_default.svg',
                key: ValueKey(messaged),
                width: 82,
                height: 82,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ignore: unused_element
class _RoundAction extends StatelessWidget {
  const _RoundAction({
    required this.icon,
    required this.onTap,
    // ignore: unused_element_parameter
    this.filled = false,
  });

  final IconData icon;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 68,
        height: 68,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color: SpyceColors.paperInk.withValues(alpha: 0.85),
            width: 1.5,
          ),
          color: filled
              ? SpyceColors.feedFlame.withValues(alpha: 0.35)
              : Colors.black.withValues(alpha: 0.25),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.3),
              blurRadius: 12,
            ),
          ],
        ),
        child: Icon(icon, color: SpyceColors.paperInk, size: 30),
      ),
    );
  }
}

class _AvatarPlaceholder extends StatelessWidget {
  const _AvatarPlaceholder({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: SpyceColors.dark600,
      alignment: Alignment.center,
      child: Text(
        name.isNotEmpty ? name[0].toUpperCase() : '?',
        style: GoogleFonts.playfairDisplay(
          fontSize: 72,
          color: SpyceColors.feedFlameSoft,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

// ── Page 2: Photos (+ intent when this is the second swipe page) ─

class _PhotosPage extends StatelessWidget {
  const _PhotosPage({
    required this.images,
    required this.selected,
    required this.onSelect,
    this.username,
    this.intent,
  });

  final List<ProfileImage> images;
  final int selected;
  final ValueChanged<int> onSelect;
  final String? username;
  final String? intent;

  @override
  Widget build(BuildContext context) {
    final current = images[selected.clamp(0, images.length - 1)];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 38),
      child: Column(
        children: [
          Expanded(
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.4),
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: MediaUserIdWatermark(
                username: username,
                child: CachedNetworkImage(
                  imageUrl:
                      resolveMediaUrl(current.imageUrl) ?? current.imageUrl,
                  fit: BoxFit.cover,
                  width: double.infinity,
                  height: double.infinity,
                  placeholder: (_, _) =>
                      const ColoredBox(color: SpyceColors.dark700),
                  errorWidget: (_, _, _) =>
                      const ColoredBox(color: SpyceColors.dark600),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            height: 72,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: images.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (context, i) {
                final on = i == selected;
                return GestureDetector(
                  onTap: () => onSelect(i),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    width: 72,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: on ? SpyceColors.white : Colors.transparent,
                        width: 2.5,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    // Thumbnails: no watermark (keep overlays only on main media)
                    child: CachedNetworkImage(
                      imageUrl:
                          resolveMediaUrl(images[i].imageUrl) ??
                          images[i].imageUrl,
                      fit: BoxFit.cover,
                      width: 72,
                      height: 72,
                      errorWidget: (_, _, _) =>
                          const ColoredBox(color: SpyceColors.dark600),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Tap a thumbnail to toggle',
            style: TextStyle(
              color: SpyceColors.white.withValues(alpha: 0.55),
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Second-last page: Details + hot takes ────────────────────

class _DetailsPage extends StatelessWidget {
  const _DetailsPage({
    required this.profile,
    required this.inProfileFeed,
    required this.onReachedEnd,
  });

  final FeedProfile profile;
  final bool inProfileFeed;
  final VoidCallback onReachedEnd;

  @override
  Widget build(BuildContext context) {
    final p = profile;
    // Cap at 3 (backend max); empty = no hot-take section
    final hotTakes = p.hotTakes.take(3).toList();

    return _pageList(
      inProfileFeed: inProfileFeed,
      onReachedEnd: onReachedEnd,
      children: [
        // Top row: Gender (pronouns) + Sexuality
        _GenderOrientationBox(
          gender: p.gender ?? 'Someone',
          pronouns: p.pronouns,
          orientation: p.sexuality,
        ),
        const SizedBox(height: 12),
        // 2-column row: Lives in + Intent
        if (p.locationSummary.isNotEmpty ||
            (p.intent != null && p.intent!.trim().isNotEmpty)) ...[
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (p.locationSummary.isNotEmpty)
                  Expanded(
                    child: _LocationBox(
                      location: p.locationSummary,
                      distance: generalizedDistanceLabel(p.distanceKm),
                    ),
                  ),
                if (p.locationSummary.isNotEmpty &&
                    p.intent != null &&
                    p.intent!.trim().isNotEmpty)
                  const SizedBox(width: 12),
                if (p.intent != null && p.intent!.trim().isNotEmpty)
                  Expanded(
                    child: _IntentBox(intent: p.intent!.trim()),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (p.languages.isNotEmpty) ...[
          _LanguagesBox(languages: p.languages),
          const SizedBox(height: 12),
        ],
        if (p.moods.where((m) => m.trim().isNotEmpty).isNotEmpty) ...[
          const SizedBox(height: 12),
          _CreamCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Current mood',
                  style: GoogleFonts.dmSans(
                    fontWeight: FontWeight.w800,
                    fontSize: 16,
                    color: SpyceColors.white,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final mood in p.moods.take(3))
                      if (mood.trim().isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: SpyceColors.feedFlame.withValues(
                              alpha: 0.22,
                            ),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: SpyceColors.feedFlameSoft.withValues(
                                alpha: 0.45,
                              ),
                            ),
                          ),
                          child: Text(
                            '✨ $mood',
                            style: GoogleFonts.dmSans(
                              color: SpyceColors.white,
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                  ],
                ),
              ],
            ),
          ),
        ],
        // Hot takes on second-last page (not on turn-ons page)
        if (hotTakes.isNotEmpty) ...[
          const SizedBox(height: 12),
          _CreamCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text('🌶', style: TextStyle(fontSize: 16)),
                    const SizedBox(width: 8),
                    Text(
                      hotTakes.length == 1 ? 'Hot take' : 'Hot takes',
                      style: GoogleFonts.dmSans(
                        fontWeight: FontWeight.w800,
                        fontSize: 16,
                        color: SpyceColors.white,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: SpyceColors.feedFlame.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${hotTakes.length}/3',
                        style: GoogleFonts.dmSans(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: SpyceColors.feedFlame,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < hotTakes.length; i++) ...[
                  if (i > 0) ...[
                    const SizedBox(height: 10),
                    Divider(
                      height: 1,
                      color: Colors.white.withValues(alpha: 0.14),
                    ),
                    const SizedBox(height: 10),
                  ],
                  _HotTakeTile(
                    index: i + 1,
                    total: hotTakes.length,
                    take: hotTakes[i],
                  ),
                ],
              ],
            ),
          ),
        ],

        if (p.interests.isNotEmpty) ...[
          const SizedBox(height: 12),
          _CreamCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Into',
                  style: GoogleFonts.dmSans(
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                    color: SpyceColors.white,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: p.interests
                      .map(
                        (i) => Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: const Color(0xFF615A56),
                            ),
                          ),
                          child: Text(
                            i,
                            style: const TextStyle(
                              color: SpyceColors.white,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      )
                      .toList(),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

// ── Last page: Turn-on stickers only ─────────────────────────

class _TurnOnsPage extends StatelessWidget {
  const _TurnOnsPage({
    required this.profile,
    required this.inProfileFeed,
    required this.onReachedEnd,
  });

  final FeedProfile profile;
  final bool inProfileFeed;
  final VoidCallback onReachedEnd;

  @override
  Widget build(BuildContext context) {
    final p = profile;
    // Prefer structured stickers (id + name + image_url from R2)
    final stickerItems = p.turnOnItems.isNotEmpty
        ? p.turnOnItems
        : p.turnOns.map((n) => TurnOnItem(id: n, name: n)).toList();

    return _pageList(
      inProfileFeed: inProfileFeed,
      onReachedEnd: onReachedEnd,
      children: [
        _WhiteBox(
          radius: 28,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Turn ons',
                style: GoogleFonts.dmSans(
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                  color: SpyceColors.white,
                ),
              ),
              if (stickerItems.isEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  'No turn-ons listed yet.',
                  style: GoogleFonts.dmSans(
                    fontSize: 14,
                    fontStyle: FontStyle.italic,
                    color: SpyceColors.white.withValues(alpha: 0.72),
                  ),
                ),
              ] else ...[
                const SizedBox(height: 8),
                Text(
                  stickerItems.take(3).map((t) => t.name).join(' · '),
                  style: GoogleFonts.dmSans(
                    fontSize: 14,
                    fontStyle: FontStyle.italic,
                    color: SpyceColors.white.withValues(alpha: 0.85),
                    height: 1.4,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ],
          ),
        ),
        if (stickerItems.isNotEmpty) ...[
          const SizedBox(height: 16),
          TurnOnStickerGrid(
            items: stickerItems,
            maxItems: 8,
            cardColor: const Color(0xFF0B0F17).withValues(alpha: 0.76),
          ),
        ],
      ],
    );
  }
}

class _HotTakeTile extends StatelessWidget {
  const _HotTakeTile({
    required this.index,
    required this.total,
    required this.take,
  });

  final int index;
  final int total;
  final HotTake take;

  @override
  Widget build(BuildContext context) {
    final title = total == 1
        ? (take.label.startsWith('Hot take') ? 'Hot take' : take.label)
        : (take.label.startsWith('Hot take') ? 'Hot take #$index' : take.label);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: GoogleFonts.dmSans(
            fontWeight: FontWeight.w700,
            fontSize: 13,
            color: SpyceColors.feedFlameSoft,
            letterSpacing: 0.2,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          '"${take.text}"',
          style: GoogleFonts.dmSans(
            fontSize: 16,
            fontStyle: FontStyle.italic,
            color: SpyceColors.white,
            height: 1.35,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

class _CreamCard extends StatelessWidget {
  const _CreamCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return _GlassBox(
      width: double.infinity,
      radius: 22,
      padding: const EdgeInsets.all(16),
      child: child,
    );
  }
}

/// "Intent" glass box matching the redesigned details slide.
class _IntentBox extends StatelessWidget {
  const _IntentBox({required this.intent});

  final String intent;

  @override
  Widget build(BuildContext context) {
    return _GlassBox(
      radius: 22,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.max,
        children: [
          Row(
            children: [
              Image.asset(
                'assets/icons/intent_icon.png',
                width: 30,
                height: 30,
                fit: BoxFit.contain,
              ),
              const SizedBox(width: 8),
              Text(
                'Intent',
                style: GoogleFonts.dmSans(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: SpyceColors.white,
                ),
              ),
            ],
          ),
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  intent,
                  textAlign: TextAlign.center,
                  style: GoogleFonts.dmSans(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: SpyceColors.white,
                    height: 1.25,
                  ),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Rounded dark glass box shared by the details and turn-ons slides.
class _WhiteBox extends StatelessWidget {
  const _WhiteBox({required this.child, this.radius = 24});

  final Widget child;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return _GlassBox(
      width: double.infinity,
      radius: radius,
      padding: const EdgeInsets.all(16),
      child: child,
    );
  }
}

/// Top box: gender (+ pronouns) on the left, orientation on the right.
class _GenderOrientationBox extends StatelessWidget {
  const _GenderOrientationBox({
    required this.gender,
    this.pronouns,
    this.orientation,
  });

  final String gender;
  final String? pronouns;
  final String? orientation;

  @override
  Widget build(BuildContext context) {
    final hasPronouns = pronouns != null && pronouns!.trim().isNotEmpty;
    final hasOrientation =
        orientation != null && orientation!.trim().isNotEmpty;

    return _WhiteBox(
      radius: 26,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  gender,
                  style: GoogleFonts.grandstander(
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                    color: SpyceColors.white,
                  ),
                ),
                if (hasPronouns)
                  Text(
                    '( ${pronouns!.trim()} )',
                    style: GoogleFonts.dmSans(
                      fontSize: 13,
                      color: SpyceColors.white.withValues(alpha: 0.72),
                    ),
                  ),
              ],
            ),
          ),
          if (hasOrientation)
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  orientation!.trim(),
                  style: GoogleFonts.grandstander(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: SpyceColors.white,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// "Lives in" box with pin icon, place and distance.
class _LocationBox extends StatelessWidget {
  const _LocationBox({required this.location, this.distance});

  final String location;
  final String? distance;

  @override
  Widget build(BuildContext context) {
    return _WhiteBox(
      radius: 22,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.location_on, size: 20, color: SpyceColors.white),
              const SizedBox(width: 6),
              Text(
                'Lives in',
                style: GoogleFonts.dmSans(
                  fontSize: 13,
                  color: SpyceColors.white.withValues(alpha: 0.72),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            location,
            style: GoogleFonts.dmSans(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: SpyceColors.white,
            ),
          ),
          if (distance != null) ...[
            const SizedBox(height: 8),
            Text(
              distance!.replaceFirst('~', '').trim(),
              style: GoogleFonts.grandstander(
                fontSize: 13,
                color: SpyceColors.white.withValues(alpha: 0.78),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// "I Speak" box with rounded language pills.
class _LanguagesBox extends StatelessWidget {
  const _LanguagesBox({required this.languages});

  final List<String> languages;

  @override
  Widget build(BuildContext context) {
    final shown = languages.take(4).toList();
    final extra = languages.length - shown.length;

    return _WhiteBox(
      radius: 22,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'I Speak',
            style: GoogleFonts.dmSans(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: SpyceColors.white,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final lang in shown)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: const Color(0xFF615A56),
                    ),
                  ),
                  child: Text(
                    lang,
                    style: GoogleFonts.dmSans(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: SpyceColors.white,
                    ),
                  ),
                ),
            ],
          ),
          if (extra > 0) ...[
            const SizedBox(height: 8),
            Text(
              '+$extra more',
              style: GoogleFonts.dmSans(
                fontSize: 12,
                color: SpyceColors.white.withValues(alpha: 0.7),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
