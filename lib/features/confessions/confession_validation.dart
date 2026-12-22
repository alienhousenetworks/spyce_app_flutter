import 'package:characters/characters.dart';
import 'package:flutter/material.dart';

import '../../core/theme/spyce_colors.dart';
import 'confession_constants.dart';

int confessionCharacterCount(String text) =>
    text.replaceAll(RegExp(r'\s+'), '').characters.length;

bool hasMinimumConfessionText(String text) =>
    confessionCharacterCount(text) >= kMinConfessionLength &&
    text.trim().isNotEmpty;

class ConfessionMinimumCounter extends StatelessWidget {
  const ConfessionMinimumCounter({super.key, required this.characterCount});

  final int characterCount;

  @override
  Widget build(BuildContext context) {
    return Text(
      '$characterCount/$kMinConfessionLength minimum',
      style: TextStyle(
        color: characterCount >= kMinConfessionLength
            ? SpyceColors.teal
            : SpyceColors.dark200,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}
