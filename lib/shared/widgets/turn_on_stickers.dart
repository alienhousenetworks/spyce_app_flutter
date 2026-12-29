import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/theme/spyce_colors.dart';
import '../../core/utils/media_url.dart';
import '../../data/models/user_models.dart';

/// Category definition for grouping turn-ons in onboarding and profile edit.
class _TurnOnCategory {
  const _TurnOnCategory({
    required this.name,
    required this.icon,
    required this.accent,
    required this.members,
  });

  final String name;
  final IconData icon;
  final Color accent;
  final List<String> members;
}

const _turnOnCategories = <_TurnOnCategory>[
  _TurnOnCategory(
    name: 'Intimate',
    icon: Icons.whatshot_rounded,
    accent: Color(0xFFFF5A36),
    members: [
      'Boss Energy',
      'Mystery Mode',
      'Teasing',
      'Whispering',
      'Chemistry First',
      'Cosplay',
      'Spanking',
      'Late nights',
      'Slow Burn',
    ],
  ),
  _TurnOnCategory(
    name: 'Romantic',
    icon: Icons.favorite_rounded,
    accent: Color(0xFFFF6B9D),
    members: [
      'Eye contact',
      'Kissing',
      'Cuddles',
      'Love notes',
      'Date night',
    ],
  ),
  _TurnOnCategory(
    name: 'Personality',
    icon: Icons.explore_rounded,
    accent: Color(0xFF4ECDC4),
    members: [
      'Adventure Buddy',
      'Foodie',
      'Sense of Humor',
      'Animal Lover',
      'Coffee',
      'Big Brain',
      'Empathy',
      'Fitness',
      'Deep Talks',
    ],
  ),
  _TurnOnCategory(
    name: 'Aesthetic',
    icon: Icons.camera_alt_rounded,
    accent: Color(0xFFB388FF),
    members: [
      'Film Camera Energy',
      'Vintage Soul',
      'Artistic Mind',
      'Dark Academia',
      'Soft Girl-Boy',
      'Music Taste',
    ],
  ),
];

/// Turn-ons hidden from the picker (and excluded from "Other").
bool _isHiddenTurnOn(String name) {
  final n = _norm(name);
  return n == 'confidence' ||
      n == 'intelligence' ||
      n == 'travel' ||
      n == 'cooking';
}

String _norm(String label) => label
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'[_-]+'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ');

/// Local bundled SVG assets for turn-ons designed so far.
String? _localSvgForTurnOn(String name) {
  final n = _norm(name);
  // Intimate
  if (n.contains('boss energy') || n == 'boss') {
    return 'assets/icons/turn_ons/Boss energy.svg';
  }
  if (n.contains('mysterious') || n.contains('mystery')) {
    return 'assets/icons/turn_ons/mysterious mode.svg';
  }
  if (n.contains('teas')) return 'assets/icons/turn_ons/teasing.svg';
  if (n.contains('whisper')) return 'assets/icons/turn_ons/whispering.svg';
  if (n.contains('chemistry')) {
    return 'assets/icons/turn_ons/chemistry first.svg';
  }
  if (n.contains('slow burn')) {
    return 'assets/icons/turn_ons/slow burn.svg';
  }
  // Romantic
  if (n.contains('eye contact')) return 'assets/icons/turn_ons/eye_contact.svg';
  if (n.contains('cuddle')) return 'assets/icons/turn_ons/cuddles.svg';
  if (n.contains('kiss')) return 'assets/icons/turn_ons/kissing.svg';
  if (n.contains('love note')) return 'assets/icons/turn_ons/love_notes.svg';
  if (n.contains('date night')) return 'assets/icons/turn_ons/date night.svg';
  // Lifestyle
  if (n.contains('adventure')) {
    return 'assets/icons/turn_ons/Adventure Buddy.svg';
  }
  if (n.contains('foodie')) return 'assets/icons/turn_ons/Foodie.svg';
  if (n.contains('humor') || n.contains('make me laugh')) {
    return 'assets/icons/turn_ons/Make me laugh humor.svg';
  }
  if (n.contains('animal lover')) {
    return 'assets/icons/turn_ons/Animal Lover.svg';
  }
  if (n.contains('coffee')) {
    return 'assets/icons/turn_ons/Coffee & Conversations.svg';
  }
  if (n.contains('big brain')) {
    return 'assets/icons/turn_ons/Big Brain.svg';
  }
  // Aesthetic
  if (n.contains('film camera')) {
    return 'assets/icons/turn_ons/film camera energy.svg';
  }
  if (n.contains('vintage')) {
    return 'assets/icons/turn_ons/vintage soul.svg';
  }
  if (n.contains('artistic')) {
    return 'assets/icons/turn_ons/artistic mind.svg';
  }
  if (n.contains('dark academia')) {
    return 'assets/icons/turn_ons/dark academia.svg';
  }
  if (n.contains('soft girl') || n.contains('soft boy')) {
    return 'assets/icons/turn_ons/soft girl - boy.svg';
  }
  return null;
}

bool _matchesMember(String optionName, String memberName) {
  final a = _norm(optionName);
  final b = _norm(memberName);
  if (a == b) return true;
  if (b == 'cuddles' && a.contains('cuddle')) return true;
  if (b == 'kissing' && a.contains('kiss')) return true;
  if (b == 'artistic mind' && (a == 'artistic min' || a.contains('artistic'))) {
    return true;
  }
  return false;
}

/// Sticker tile: bundled SVG (when available) → R2 illustration → rough icon badge.
class TurnOnStickerCard extends StatelessWidget {
  const TurnOnStickerCard({
    super.key,
    required this.item,
    this.selected = false,
    this.onTap,
    this.compact = false,
    this.cardColor,
    this.unavailable = false,
  });

  final TurnOnItem item;
  final bool selected;
  final VoidCallback? onTap;
  final bool compact;
  final Color? cardColor;
  final bool unavailable;

  @override
  Widget build(BuildContext context) {
    final localSvg = _localSvgForTurnOn(item.name);
    final resolved = resolveMediaUrl(item.imageUrl);
    final radius = compact ? 14.0 : 18.0;
    final darkCard = cardColor != null && cardColor!.computeLuminance() < 0.35;

    Widget artwork;
    if (localSvg != null) {
      artwork = Center(
        child: SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.contain,
            child: SizedBox(
              width: 112,
              height: 112,
              child: SvgPicture.asset(
                localSvg,
                fit: BoxFit.contain,
              ),
            ),
          ),
        ),
      );
    } else if (resolved != null && resolved.isNotEmpty) {
      artwork = CachedNetworkImage(
        imageUrl: resolved,
        fit: BoxFit.contain,
        fadeInDuration: const Duration(milliseconds: 180),
        placeholder: (_, _) => const Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: SpyceColors.dark500,
            ),
          ),
        ),
        errorWidget: (_, _, _) => _FallbackIcon(
          name: item.name,
          onDark: darkCard,
        ),
      );
    } else {
      artwork = _FallbackIcon(name: item.name, onDark: darkCard);
    }

    final card = AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        decoration: BoxDecoration(
          color: cardColor ?? SpyceColors.paper,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(
            color: selected
                ? SpyceColors.feedFlame
                : (darkCard
                    ? const Color(0xFF615A56)
                    : Colors.black.withValues(alpha: 0.08)),
            width: selected ? 2.5 : 1,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: selected ? 0.28 : 0.18),
              blurRadius: selected ? 14 : 10,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  compact ? 6 : 8,
                  compact ? 6 : 8,
                  compact ? 6 : 8,
                  compact ? 34 : 42,
                ),
                child: artwork,
              ),
            ),
            Positioned(
              left: compact ? 8 : 12,
              right: compact ? 8 : 12,
              bottom: compact ? 8 : 10,
              child: Container(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 8 : 12,
                  vertical: compact ? 5 : 7,
                ),
                decoration: BoxDecoration(
                  color: selected ? SpyceColors.feedFlame : Colors.black87,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  item.name,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.dmSans(
                    color: Colors.white,
                    fontSize: compact ? 11 : 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
            if (selected)
              Positioned(
                top: 8,
                right: 8,
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: const BoxDecoration(
                    color: SpyceColors.feedFlame,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.check, size: 14, color: Colors.white),
                ),
              ),
          ],
        ),
      );

    if (onTap == null) return card;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(radius),
        child: card,
      ),
    );
  }
}

/// Rough placeholder badge for turn-ons that don't have a custom SVG yet.
class _FallbackIcon extends StatelessWidget {
  const _FallbackIcon({required this.name, this.onDark = false});
  final String name;
  final bool onDark;

  @override
  Widget build(BuildContext context) {
    final badgeBg = onDark
        ? SpyceColors.feedFlame.withValues(alpha: 0.18)
        : SpyceColors.feedFlame.withValues(alpha: 0.12);
    final iconColor = onDark ? Colors.white : SpyceColors.feedFlame;
    final borderColor = onDark
        ? const Color(0xFF615A56)
        : SpyceColors.feedFlame.withValues(alpha: 0.28);

    return Center(
      child: Container(
        width: 82,
        height: 82,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: badgeBg,
          border: Border.all(color: borderColor, width: 1.4),
        ),
        child: Icon(
          _iconFor(name),
          size: 40,
          color: iconColor,
        ),
      ),
    );
  }

  static IconData _iconFor(String label) {
    final l = _norm(label);
    if (l.contains('boss')) return Icons.workspace_premium_rounded;
    if (l.contains('mystery')) return Icons.visibility_off_rounded;
    if (l.contains('teas')) return Icons.mood_rounded;
    if (l.contains('whisper')) return Icons.hearing_rounded;
    if (l.contains('chemistry')) return Icons.bolt_rounded;
    if (l.contains('eye contact')) return Icons.remove_red_eye_rounded;
    if (l.contains('kiss')) return Icons.favorite_rounded;
    if (l.contains('cuddle')) return Icons.nightlight_round;
    if (l.contains('love note')) return Icons.mark_email_read_rounded;
    if (l.contains('date night')) return Icons.wine_bar_rounded;
    if (l.contains('confiden')) return Icons.auto_awesome_rounded;
    if (l.contains('intel')) return Icons.psychology_rounded;
    if (l.contains('adventure')) return Icons.terrain_rounded;
    if (l.contains('food') || l.contains('cook')) return Icons.restaurant_rounded;
    if (l.contains('humor') || l.contains('wit')) {
      return Icons.sentiment_very_satisfied_rounded;
    }
    if (l.contains('animal') || l.contains('pet')) return Icons.pets_rounded;
    if (l.contains('coffee')) return Icons.coffee_rounded;
    if (l.contains('film') || l.contains('camera')) {
      return Icons.photo_camera_rounded;
    }
    if (l.contains('vintage')) return Icons.album_rounded;
    if (l.contains('artistic')) return Icons.palette_rounded;
    if (l.contains('music')) return Icons.music_note_rounded;
    if (l.contains('travel')) return Icons.flight_rounded;
    if (l.contains('read') || l.contains('book') || l.contains('talk')) {
      return Icons.menu_book_rounded;
    }
    if (l.contains('gym') || l.contains('fit')) return Icons.fitness_center_rounded;
    if (l.contains('empath')) return Icons.volunteer_activism_rounded;
    if (l.contains('cosplay') || l.contains('costume')) {
      return Icons.theater_comedy_rounded;
    }
    if (l.contains('spank')) return Icons.back_hand_outlined;
    if (l.contains('night')) return Icons.nights_stay_rounded;
    return Icons.local_fire_department_outlined;
  }
}

/// 2-column sticker grid used on feed turn-ons page & peer profile.
class TurnOnStickerGrid extends StatelessWidget {
  const TurnOnStickerGrid({
    super.key,
    required this.items,
    this.maxItems = 8,
    this.shrinkWrap = true,
    this.physics = const NeverScrollableScrollPhysics(),
    this.aspectRatio = 1.05,
    this.cardColor,
  });

  final List<TurnOnItem> items;
  final int maxItems;
  final bool shrinkWrap;
  final ScrollPhysics? physics;
  final double aspectRatio;
  final Color? cardColor;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final shown = items.take(maxItems).toList();
    return GridView.builder(
      shrinkWrap: shrinkWrap,
      physics: physics,
      itemCount: shown.length,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: aspectRatio,
      ),
      itemBuilder: (context, i) =>
          TurnOnStickerCard(item: shown[i], cardColor: cardColor),
    );
  }
}

/// Categorized multi-select sticker picker used in BOTH onboarding and profile edit.
class TurnOnStickerPicker extends StatelessWidget {
  const TurnOnStickerPicker({
    super.key,
    required this.options,
    required this.selectedIds,
    required this.onChanged,
  });

  final List<CatalogOption> options;
  final Set<String> selectedIds;
  final ValueChanged<Set<String>> onChanged;

  @override
  Widget build(BuildContext context) {
    final usedOptionIds = <String>{};
    final sections = <Widget>[];

    for (final cat in _turnOnCategories) {
      final entries = <({TurnOnItem item, String? optionId})>[];
      for (final member in cat.members) {
        final match = options.where(
          (o) => !usedOptionIds.contains(o.id) && _matchesMember(o.name, member),
        );
        if (match.isNotEmpty) {
          final opt = match.first;
          usedOptionIds.add(opt.id);
          entries.add((item: opt.toTurnOnItem(), optionId: opt.id));
        } else {
          entries.add((
            item: TurnOnItem(id: 'preview_$member', name: member),
            optionId: null,
          ));
        }
      }
      sections.add(_buildCategorySection(cat.name, cat.icon, cat.accent, entries));
    }

    // Any remaining backend options go into the "Other" category.
    final otherEntries = options
        .where((o) => !usedOptionIds.contains(o.id) && !_isHiddenTurnOn(o.name))
        .map((o) => (item: o.toTurnOnItem(), optionId: o.id as String?))
        .toList();
    if (otherEntries.isNotEmpty) {
      sections.add(
        _buildCategorySection(
          'Other',
          Icons.auto_awesome_rounded,
          SpyceColors.feedFlameSoft,
          otherEntries,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < sections.length; i++) ...[
          if (i > 0) const SizedBox(height: 22),
          sections[i],
        ],
      ],
    );
  }

  Widget _buildCategorySection(
    String title,
    IconData icon,
    Color accent,
    List<({TurnOnItem item, String? optionId})> entries,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Premium category header badge
        Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xFF0B0F17),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: accent.withValues(alpha: 0.45),
              width: 1.0,
            ),
            boxShadow: [
              BoxShadow(
                color: accent.withValues(alpha: 0.18),
                blurRadius: 10,
                spreadRadius: 0.5,
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      accent.withValues(alpha: 0.9),
                      accent.withValues(alpha: 0.45),
                    ],
                  ),
                ),
                child: Icon(icon, size: 14, color: Colors.white),
              ),
              const SizedBox(width: 8),
              Text(
                title,
                style: GoogleFonts.grandstander(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: entries.length,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            childAspectRatio: 1.0,
          ),
          itemBuilder: (context, i) {
            final e = entries[i];
            final optId = e.optionId;
            final on = optId != null && selectedIds.contains(optId);
            return TurnOnStickerCard(
              item: e.item,
              selected: on,
              compact: true,
              unavailable: false,
              onTap: () {
                if (optId == null) {
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      SnackBar(
                        content: Text(
                          '"${e.item.name}" is waiting to be added to the backend catalog so it can save.',
                        ),
                      ),
                    );
                  return;
                }
                final next = {...selectedIds};
                if (on) {
                  next.remove(optId);
                } else {
                  next.add(optId);
                }
                onChanged(next);
              },
            );
          },
        ),
      ],
    );
  }
}
