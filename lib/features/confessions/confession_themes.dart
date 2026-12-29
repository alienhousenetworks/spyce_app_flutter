import 'package:flutter/material.dart';

import '../../core/theme/spyce_colors.dart';

/// Available Writing Styles for Confessions
enum ConfessionStyleType {
  standard,
  numbered,
  poetry,
  letter,
  darkSecret,
  midnight,
}

extension ConfessionStyleTypeExt on ConfessionStyleType {
  String get code {
    switch (this) {
      case ConfessionStyleType.standard:
        return 'STANDARD';
      case ConfessionStyleType.numbered:
        return 'NUMBERED';
      case ConfessionStyleType.poetry:
        return 'POETRY';
      case ConfessionStyleType.letter:
        return 'LETTER';
      case ConfessionStyleType.darkSecret:
        return 'DARK_SECRET';
      case ConfessionStyleType.midnight:
        return 'MIDNIGHT';
    }
  }

  String get label {
    switch (this) {
      case ConfessionStyleType.standard:
        return 'Confession';
      case ConfessionStyleType.numbered:
        return 'Numbered';
      case ConfessionStyleType.poetry:
        return 'Poetry';
      case ConfessionStyleType.letter:
        return 'Letter';
      case ConfessionStyleType.darkSecret:
        return 'Dark Secret';
      case ConfessionStyleType.midnight:
        return '3 AM';
    }
  }

  IconData get icon {
    switch (this) {
      case ConfessionStyleType.standard:
        return Icons.auto_awesome;
      case ConfessionStyleType.numbered:
        return Icons.format_list_numbered_rounded;
      case ConfessionStyleType.poetry:
        return Icons.menu_book_rounded;
      case ConfessionStyleType.letter:
        return Icons.mark_email_unread_outlined;
      case ConfessionStyleType.darkSecret:
        return Icons.lock_outline_rounded;
      case ConfessionStyleType.midnight:
        return Icons.nightlight_round;
    }
  }

  String get defaultPrompt {
    switch (this) {
      case ConfessionStyleType.standard:
        return 'Spill something real that you can\'t say out loud…';
      case ConfessionStyleType.numbered:
        return '1. Things I pretend not to care about:\n2. But actually keep me up at night…';
      case ConfessionStyleType.poetry:
        return 'In the quiet hours of night,\nWhere secrets hide from sight,\nI wonder if you feel this too…';
      case ConfessionStyleType.letter:
        return 'Dear Stranger in the coffee shop,\n\nI never got the courage to say…';
      case ConfessionStyleType.darkSecret:
        return 'I have carried this guilt for so long that nobody knows…';
      case ConfessionStyleType.midnight:
        return 'It is 3:15 AM and my mind is replaying every word you said…';
    }
  }

  static ConfessionStyleType fromCode(String? code) {
    final c = (code ?? '').toUpperCase();
    if (c == 'NUMBERED') return ConfessionStyleType.numbered;
    if (c == 'POETRY') return ConfessionStyleType.poetry;
    if (c == 'LETTER') return ConfessionStyleType.letter;
    if (c == 'DARK_SECRET') return ConfessionStyleType.darkSecret;
    if (c == 'MIDNIGHT') return ConfessionStyleType.midnight;
    return ConfessionStyleType.standard;
  }
}

/// Creative Ornamental Divider Presets
class ConfessionDividerPreset {
  const ConfessionDividerPreset({
    required this.id,
    required this.name,
    required this.pattern,
    required this.icon,
    required this.symbol,
  });

  final String id;
  final String name;
  final String pattern;
  final IconData icon;
  final String symbol;

  static const List<ConfessionDividerPreset> all = [
    ConfessionDividerPreset(
      id: 'starlight',
      name: 'Starlight',
      pattern: '\n─── ✦ ───\n',
      icon: Icons.star_border_rounded,
      symbol: '✦',
    ),
    ConfessionDividerPreset(
      id: 'floral',
      name: 'Vintage Floral',
      pattern: '\n┈┈┈┈ ❦ ┈┈┈┈\n',
      icon: Icons.filter_vintage_outlined,
      symbol: '❦',
    ),
    ConfessionDividerPreset(
      id: 'gem',
      name: 'Obsidian Gem',
      pattern: '\n────── ❖ ──────\n',
      icon: Icons.diamond_outlined,
      symbol: '❖',
    ),
    ConfessionDividerPreset(
      id: 'moon',
      name: 'Midnight Moon',
      pattern: '\n⋯⋯ ☾ ⋯⋯\n',
      icon: Icons.nightlight_outlined,
      symbol: '☾',
    ),
    ConfessionDividerPreset(
      id: 'pulse',
      name: 'Electric Pulse',
      pattern: '\n═════ ⚡ ═════\n',
      icon: Icons.bolt_rounded,
      symbol: '⚡',
    ),
    ConfessionDividerPreset(
      id: 'rule',
      name: 'Sleek Rule',
      pattern: '\n━━━━━━━━━━━━\n',
      icon: Icons.horizontal_rule_rounded,
      symbol: '━',
    ),
  ];
}

/// Colours of a confession card. All cards use [obsidian] (black), also those
/// saved with another `bg_theme` on the server.
class ConfessionThemeConfig {
  const ConfessionThemeConfig({
    required this.id,
    required this.name,
    required this.gradient,
    required this.borderColor,
    required this.accentColor,
    required this.glowColor,
    required this.textColor,
    required this.metaColor,
    required this.badgeColor,
    required this.icon,
  });

  final String id;
  final String name;
  final LinearGradient gradient;
  final Color borderColor;
  final Color accentColor;
  final Color glowColor;
  final Color textColor;
  final Color metaColor;
  final Color badgeColor;
  final IconData icon;

  static final ConfessionThemeConfig obsidian = ConfessionThemeConfig(
    id: 'OBSIDIAN',
    name: 'Obsidian Noir',
    gradient: const LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [Color(0xFF131316), Color(0xFF09090B)],
    ),
    borderColor: const Color(0xFF282830),
    accentColor: SpyceColors.pinkSoft,
    glowColor: SpyceColors.pink.withValues(alpha: 0.15),
    textColor: const Color(0xFFF1F1F3),
    metaColor: const Color(0xFF8E8E93),
    badgeColor: const Color(0xFF1C1C22),
    icon: Icons.dark_mode_outlined,
  );
}
