import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../../core/theme/spyce_colors.dart';
import '../../../core/utils/bio_title.dart';
import '../../../data/models/user_models.dart';
import '../../../data/repositories/api_repositories.dart';

/// Checks whether the signed-in user is missing the newly required
/// Bio Title or Hot Take. If either is missing, shows a non-dismissible
/// dialog prompting only for the missing field(s).
///
/// Easy to remove later once existing accounts have completed both fields.
Future<void> showMissingProfileFieldsDialogIfNeeded(
  BuildContext context,
  WidgetRef ref,
) async {
  UserProfile profile;
  try {
    profile = await ref.read(profileRepositoryProvider).getMyProfile();
  } catch (_) {
    return;
  }

  final bioParts = BioTitle.split(profile.bio);
  final missingTitle = bioParts.title == null || bioParts.title!.trim().isEmpty;
  final existingHotTakes = FeedProfile.parseHotTakeTexts(profile.hottakes);
  final missingHotTake = existingHotTakes.isEmpty;

  if (!missingTitle && !missingHotTake) return;
  if (!context.mounted) return;

  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _MissingProfileFieldsDialog(
      missingTitle: missingTitle,
      missingHotTake: missingHotTake,
      existingBioBody: bioParts.body,
      ref: ref,
    ),
  );
}

class _MissingProfileFieldsDialog extends StatefulWidget {
  const _MissingProfileFieldsDialog({
    required this.missingTitle,
    required this.missingHotTake,
    required this.existingBioBody,
    required this.ref,
  });

  final bool missingTitle;
  final bool missingHotTake;
  final String existingBioBody;
  final WidgetRef ref;

  @override
  State<_MissingProfileFieldsDialog> createState() =>
      _MissingProfileFieldsDialogState();
}

class _MissingProfileFieldsDialogState
    extends State<_MissingProfileFieldsDialog> {
  final _titleCtrl = TextEditingController();
  final _hotTakeCtrl = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _hotTakeCtrl.dispose();
    super.dispose();
  }

  bool get _canSave {
    if (_saving) return false;
    if (widget.missingTitle && BioTitle.validate(_titleCtrl.text) != null) {
      return false;
    }
    if (widget.missingHotTake && _hotTakeCtrl.text.trim().isEmpty) {
      return false;
    }
    return true;
  }

  Future<void> _save() async {
    if (!_canSave) return;
    setState(() {
      _saving = true;
      _error = null;
    });

    final payload = <String, dynamic>{};
    if (widget.missingTitle) {
      payload['bio'] = BioTitle.combine(
        _titleCtrl.text,
        widget.existingBioBody,
      );
    }
    if (widget.missingHotTake) {
      payload['hottakes'] = [_hotTakeCtrl.text.trim()];
    }

    try {
      await widget.ref.read(profileRepositoryProvider).updateMyProfile(payload);
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not save right now. Please try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final titleText = _titleCtrl.text.trim();
    final titleWords = BioTitle.wordCount(titleText);
    final titleErr = widget.missingTitle ? BioTitle.validate(titleText) : null;
    final hotTakeLen = _hotTakeCtrl.text.trim().length;

    final subtitle = widget.missingTitle && widget.missingHotTake
        ? 'Add a quick bio title and 1 hot take to keep using SPYCE.'
        : widget.missingTitle
            ? 'Add a quick bio title so your profile stands out on Discover.'
            : 'Add 1 hot take to keep using SPYCE.';

    return PopScope(
      canPop: false,
      child: AlertDialog(
        backgroundColor: const Color(0xFF0B0F17),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: const BorderSide(color: Color(0xFF615A56), width: 1.1),
        ),
        title: Text(
          'Quick profile update',
          style: GoogleFonts.grandstander(
            color: SpyceColors.white,
            fontSize: 22,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                subtitle,
                style: GoogleFonts.dmSans(
                  color: Colors.white70,
                  fontSize: 13.5,
                  height: 1.35,
                ),
              ),
              if (widget.missingTitle) ...[
                const SizedBox(height: 16),
                Text(
                  'Bio title',
                  style: GoogleFonts.dmSans(
                    color: SpyceColors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF0B0F17),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0xFF615A56),
                      width: 1.0,
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: _titleCtrl,
                        maxLines: 1,
                        maxLength: BioTitle.maxChars,
                        maxLengthEnforcement: MaxLengthEnforcement.enforced,
                        inputFormatters: [
                          LengthLimitingTextInputFormatter(BioTitle.maxChars),
                        ],
                        onChanged: (_) => setState(() {}),
                        style: GoogleFonts.gamjaFlower(
                          color: SpyceColors.white,
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          counterText: '',
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          filled: false,
                          contentPadding: EdgeInsets.zero,
                          hintText: BioTitle.placeholder,
                          hintStyle: GoogleFonts.gamjaFlower(
                            color: Colors.white.withValues(alpha: 0.45),
                            fontSize: 18,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '$titleWords/${BioTitle.maxWords} words · ${titleText.length}/${BioTitle.maxChars}',
                        style: GoogleFonts.dmSans(
                          color: titleErr == null
                              ? Colors.white60
                              : SpyceColors.feedFlameSoft,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                if (titleText.isNotEmpty && titleErr != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    titleErr,
                    style: GoogleFonts.dmSans(
                      color: SpyceColors.feedFlameSoft,
                      fontSize: 11.5,
                    ),
                  ),
                ],
              ],
              if (widget.missingHotTake) ...[
                const SizedBox(height: 16),
                Text(
                  'Hot take',
                  style: GoogleFonts.dmSans(
                    color: SpyceColors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF0B0F17),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0xFF615A56),
                      width: 1.0,
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      TextField(
                        controller: _hotTakeCtrl,
                        maxLines: 3,
                        maxLength: 140,
                        maxLengthEnforcement: MaxLengthEnforcement.enforced,
                        inputFormatters: [
                          LengthLimitingTextInputFormatter(140),
                        ],
                        onChanged: (_) => setState(() {}),
                        style: GoogleFonts.dmSans(
                          color: SpyceColors.white,
                          fontSize: 15,
                          height: 1.35,
                        ),
                        decoration: InputDecoration(
                          isDense: true,
                          counterText: '',
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          filled: false,
                          contentPadding: EdgeInsets.zero,
                          hintText: 'e.g. Pineapple belongs on pizza',
                          hintStyle: GoogleFonts.dmSans(
                            color: Colors.white.withValues(alpha: 0.42),
                            fontSize: 14,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '$hotTakeLen / 140',
                        style: GoogleFonts.dmSans(
                          color: Colors.white60,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: GoogleFonts.dmSans(
                    color: SpyceColors.feedFlameSoft,
                    fontSize: 12.5,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: _canSave ? _save : null,
              style: ElevatedButton.styleFrom(
                backgroundColor: SpyceColors.flame,
                disabledBackgroundColor: Colors.white12,
                foregroundColor: SpyceColors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                padding: const EdgeInsets.symmetric(vertical: 13),
              ),
              child: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Text(
                      'Save & continue',
                      style: GoogleFonts.dmSans(
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
