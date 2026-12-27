import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/network/api_exception.dart';
import '../../core/theme/spyce_colors.dart';
import '../../core/utils/content_safety_validator.dart';
import 'confession_constants.dart';
import 'confession_formatter.dart';
import 'confession_themes.dart';
import 'confession_validation.dart';

class ConfessionComposeResult {
  const ConfessionComposeResult({
    required this.text,
    required this.stylePreset,
    required this.bgTheme,
    this.moodTag,
  });

  final String text;
  final String stylePreset;
  final String bgTheme;
  final String? moodTag;
}

/// Creative Confession Studio Launcher
class ConfessionComposeSheet {
  static Future<ConfessionComposeResult?> show(
    BuildContext context, {
    required Future<bool> Function(ConfessionComposeResult result) onSubmit,
  }) {
    return Navigator.of(context).push<ConfessionComposeResult>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => ConfessionComposePage(onSubmit: onSubmit),
      ),
    );
  }
}

/// Full-screen Creative Confession Studio
class ConfessionComposePage extends StatefulWidget {
  const ConfessionComposePage({
    super.key,
    required this.onSubmit,
    this.initialStyle = ConfessionStyleType.standard,
    this.initialTheme = 'OBSIDIAN',
  });

  final Future<bool> Function(ConfessionComposeResult result) onSubmit;
  final ConfessionStyleType initialStyle;
  final String initialTheme;

  @override
  State<ConfessionComposePage> createState() => _ConfessionComposePageState();
}

class _ConfessionComposePageState extends State<ConfessionComposePage> {
  late final TextEditingController _textCtrl;
  late final FocusNode _focusNode;

  late ConfessionStyleType _selectedStyle;
  late ConfessionThemeConfig _selectedTheme;
  String? _selectedMood;
  bool _showPreview = false;
  bool _isSubmitting = false;
  String? _submitError;

  int get _characterCount => confessionCharacterCount(_textCtrl.text);
  bool get _canPost =>
      hasMinimumConfessionText(_textCtrl.text) &&
      _characterCount <= kMaxConfessionLength &&
      !_isSubmitting;

  final List<String> _moodOptions = [
    'DARK_SECRET',
    'REGRET',
    'LONELY',
    'TABOO',
    'FANTASY',
    'CURIOUS',
    'HAPPY',
    'ANXIOUS',
    'GUILT',
    'GRATEFUL',
  ];

  @override
  void initState() {
    super.initState();
    _selectedStyle = widget.initialStyle;
    _selectedTheme = ConfessionThemeConfig.fromId(widget.initialTheme);
    _textCtrl = TextEditingController();
    _focusNode = FocusNode();
  }

  @override
  void dispose() {
    _textCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onStyleChanged(ConfessionStyleType newStyle) {
    setState(() {
      _selectedStyle = newStyle;
      if (_textCtrl.text.isEmpty) {
        if (newStyle == ConfessionStyleType.darkSecret) {
          _selectedMood = 'DARK_SECRET';
        } else if (newStyle == ConfessionStyleType.midnight) {
          _selectedMood = 'LONELY';
        }
      }
    });
  }

  void _insertText(String snippet) {
    final text = _textCtrl.text;
    final selection = _textCtrl.selection;

    if (selection.start >= 0 && selection.end >= 0) {
      final newText = text.replaceRange(selection.start, selection.end, snippet);
      _textCtrl.value = TextEditingValue(
        text: newText,
        selection: TextSelection.collapsed(
          offset: selection.start + snippet.length,
        ),
      );
      setState(() => _submitError = null);
    } else {
      _textCtrl.value = TextEditingValue(
        text: text + snippet,
        selection: TextSelection.collapsed(
          offset: (text + snippet).length,
        ),
      );
      setState(() => _submitError = null);
    }
  }

  void _insertNextNumber() {
    final text = _textCtrl.text;
    final lines = text.split('\n');
    int highestNumber = 0;

    for (final l in lines) {
      final match = RegExp(r'^(\d+)[\.\)]').firstMatch(l.trim());
      if (match != null) {
        final val = int.tryParse(match.group(1)!) ?? 0;
        if (val > highestNumber) highestNumber = val;
      }
    }

    final next = highestNumber + 1;
    final prefix = text.isEmpty || text.endsWith('\n') ? '' : '\n';
    _insertText('$prefix$next. ');
  }

  void _openDividerSelector() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: SpyceColors.dark900,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.auto_awesome,
                      color: SpyceColors.pinkSoft,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Insert Creative Divider',
                      style: GoogleFonts.cookie(
                        fontSize: 23,
                        fontWeight: FontWeight.w700,
                        color: SpyceColors.white,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                for (final d in ConfessionDividerPreset.all)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        Navigator.pop(ctx);
                        final prefix =
                            _textCtrl.text.endsWith('\n') ? '' : '\n';
                        _insertText('$prefix${d.pattern}');
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: SpyceColors.dark800,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: SpyceColors.dark600),
                        ),
                        child: Row(
                          children: [
                            Icon(d.icon, size: 18, color: SpyceColors.pinkSoft),
                            const SizedBox(width: 12),
                            Text(
                              d.name,
                              style: GoogleFonts.dmSans(
                                color: SpyceColors.white,
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              ),
                            ),
                            const Spacer(),
                            Text(
                              d.pattern.trim(),
                              style: TextStyle(
                                color: SpyceColors.pinkSoft.withValues(alpha: 0.9),
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _insertQuote() {
    final selection = _textCtrl.selection;
    if (selection.isValid && !selection.isCollapsed) {
      final selected = _textCtrl.text.substring(selection.start, selection.end);
      _insertText('“$selected”');
    } else {
      _insertText('“ ”');
    }
  }

  Future<void> _submit() async {
    final text = _textCtrl.text;
    if (!hasMinimumConfessionText(text)) {
      setState(
        () => _submitError =
            'Write at least $kMinConfessionLength characters.',
      );
      return;
    }
    if (_characterCount > kMaxConfessionLength) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Maximum 2,000 characters allowed')),
      );
      return;
    }

    final safetyError = ContentSafetyValidator.validate(text);
    if (safetyError != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(safetyError),
          backgroundColor: SpyceColors.error,
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 4),
        ),
      );
      return;
    }

    final result = ConfessionComposeResult(
      text: text,
      stylePreset: _selectedStyle.code,
      bgTheme: _selectedTheme.id,
      moodTag: _selectedMood,
    );
    setState(() {
      _isSubmitting = true;
      _submitError = null;
    });
    try {
      final submitted = await widget.onSubmit(result);
      if (submitted && mounted) Navigator.pop(context, result);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitError = error is ApiException
            ? error.message
            : 'Could not post confession. Try again.';
      });
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final charCount = _characterCount;

    return Scaffold(
      backgroundColor: SpyceColors.dark950,
      resizeToAvoidBottomInset: true,
      appBar: AppBar(
        backgroundColor: SpyceColors.dark950,
        elevation: 0,
        centerTitle: true,
        leading: IconButton(
          tooltip: 'Close',
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.close, color: SpyceColors.white, size: 22),
        ),
        title: Text(
          'New confession',
          style: GoogleFonts.cookie(
            fontSize: 36,
            fontWeight: FontWeight.w800,
            color: SpyceColors.white,
          ),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: TextButton(
              onPressed: () => setState(() => _showPreview = !_showPreview),
              child: Text(
                _showPreview ? 'Edit' : 'Preview',
                style: GoogleFonts.dmSans(
                  color: SpyceColors.pinkSoft,
                  fontWeight: FontWeight.w700,
                  fontSize: 14,
                ),
              ),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            const SizedBox(height: 4),
            // Style / Category Selector Chips
            SizedBox(
              height: 36,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                children: [
                  for (final s in ConfessionStyleType.values) ...[
                    InkWell(
                      borderRadius: BorderRadius.circular(18),
                      onTap: () => _onStyleChanged(s),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: _selectedStyle == s
                              ? SpyceColors.pinkDim
                              : SpyceColors.dark800,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: _selectedStyle == s
                                ? SpyceColors.pink
                                : SpyceColors.dark600,
                            width: 1,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              s.icon,
                              size: 14,
                              color: _selectedStyle == s
                                  ? SpyceColors.pinkSoft
                                  : SpyceColors.dark200,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              s.label,
                              style: GoogleFonts.cookie(
                                fontSize: 18,
                                fontWeight: _selectedStyle == s
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: _selectedStyle == s
                                    ? SpyceColors.pinkSoft
                                    : SpyceColors.dark100,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),

            const SizedBox(height: 8),
            // Card colour
            SizedBox(
              height: 34,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                children: [
                  for (final t in ConfessionThemeConfig.allThemes)
                    Padding(
                      padding: const EdgeInsets.only(right: 10),
                      child: Tooltip(
                        message: t.name,
                        child: Semantics(
                          button: true,
                          selected: t.id == _selectedTheme.id,
                          label: '${t.name} card colour',
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: () => setState(() => _selectedTheme = t),
                            child: Container(
                              width: 34,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: t.gradient,
                                border: Border.all(
                                  color: t.id == _selectedTheme.id
                                      ? SpyceColors.pink
                                      : t.borderColor,
                                  width: t.id == _selectedTheme.id ? 2 : 1,
                                ),
                              ),
                              child: Icon(
                                t.icon,
                                size: 14,
                                color: t.accentColor,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),

            const SizedBox(height: 10),

            // Main Editor or Live Preview
            Expanded(
              child: _showPreview ? _buildLivePreview() : _buildEditor(),
            ),

            // Creative Toolbar above Keyboard
            Container(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
              decoration: const BoxDecoration(
                color: SpyceColors.dark900,
                border: Border(
                  top: BorderSide(color: SpyceColors.dark600, width: 0.8),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Formatting Tools Row
                  Row(
                    children: [
                      _ToolButton(
                        icon: Icons.format_list_numbered_rounded,
                        label: '+ 1.',
                        tooltip: 'Add Numbered Point',
                        onTap: _insertNextNumber,
                      ),
                      const SizedBox(width: 8),
                      _ToolButton(
                        icon: Icons.auto_awesome,
                        label: 'Divider',
                        tooltip: 'Ornamental Divider',
                        onTap: _openDividerSelector,
                      ),
                      const SizedBox(width: 8),
                      _ToolButton(
                        icon: Icons.format_quote_rounded,
                        label: 'Quote',
                        tooltip: 'Quote Block',
                        onTap: _insertQuote,
                      ),
                      const Spacer(),
                      // Character Counter
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: SpyceColors.dark800,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          '$charCount/2000',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: charCount > kMaxConfessionLength
                                ? Colors.red
                                : (charCount < kMinConfessionLength
                                    ? SpyceColors.dark200
                                    : SpyceColors.teal),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      onPressed: _canPost ? _submit : null,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: SpyceColors.pink,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: _isSubmitting
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(
                              'Post',
                              style: GoogleFonts.cookie(
                                fontSize: 22,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEditor() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 8),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: _selectedTheme.gradient,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: _selectedTheme.borderColor,
          width: 1.2,
        ),
        boxShadow: [
          BoxShadow(
            color: _selectedTheme.glowColor,
            blurRadius: 16,
            spreadRadius: 1,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top metadata inside card
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: _selectedTheme.badgeColor,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _selectedTheme.accentColor.withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _selectedStyle.icon,
                      size: 12,
                      color: _selectedTheme.accentColor,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      _selectedStyle.label,
                      style: GoogleFonts.cookie(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: _selectedTheme.accentColor,
                      ),
                    ),
                  ],
                ),
              ),
              const Spacer(),
              // Mood Dropdown
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: SpyceColors.dark900,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: SpyceColors.dark600),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: _selectedMood,
                    hint: Text(
                      'Mood',
                      style: TextStyle(
                        fontSize: 11,
                        color: SpyceColors.dark200,
                      ),
                    ),
                    isDense: true,
                    dropdownColor: SpyceColors.dark800,
                    icon: const Icon(
                      Icons.arrow_drop_down,
                      size: 16,
                      color: SpyceColors.dark200,
                    ),
                    items: [
                      const DropdownMenuItem(
                        value: null,
                        child: Text(
                          'No Mood',
                          style: TextStyle(fontSize: 12, color: Colors.white70),
                        ),
                      ),
                      for (final m in _moodOptions)
                        DropdownMenuItem(
                          value: m,
                          child: Text(
                            m.replaceAll('_', ' '),
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.white,
                            ),
                          ),
                        ),
                    ],
                    onChanged: (v) => setState(() => _selectedMood = v),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: TextField(
              controller: _textCtrl,
              focusNode: _focusNode,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              style: _selectedStyle == ConfessionStyleType.poetry
                  ? GoogleFonts.cormorantGaramond(
                      fontSize: 19,
                      fontWeight: FontWeight.w600,
                      fontStyle: FontStyle.italic,
                      height: 1.55,
                      color: _selectedTheme.textColor,
                    )
                  : GoogleFonts.dmSans(
                      fontSize: 16,
                      height: 1.55,
                      color: _selectedTheme.textColor,
                    ),
              decoration: InputDecoration(
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                hintText: _selectedStyle.defaultPrompt,
                hintStyle: TextStyle(
                  color: _selectedTheme.metaColor.withValues(alpha: 0.6),
                  fontSize: _selectedStyle == ConfessionStyleType.poetry
                      ? 17
                      : 15,
                ),
                contentPadding: EdgeInsets.zero,
              ),
              onChanged: (_) => setState(() => _submitError = null),
            ),
          ),
          const SizedBox(height: 8),
          ConfessionMinimumCounter(
            characterCount: _characterCount,
          ),
          if (_submitError != null) ...[
            const SizedBox(height: 4),
            Text(
              _submitError!,
              style: const TextStyle(color: SpyceColors.error, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildLivePreview() {
    final text = _textCtrl.text.trim();
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8, left: 2),
            child: Text(
              'LIVE CARD PREVIEW',
              style: GoogleFonts.cookie(
                fontSize: 17,
                fontWeight: FontWeight.w800,
                letterSpacing: 1.1,
                color: SpyceColors.pinkSoft,
              ),
            ),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              gradient: _selectedTheme.gradient,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: _selectedTheme.borderColor,
                width: 1.2,
              ),
              boxShadow: [
                BoxShadow(
                  color: _selectedTheme.glowColor,
                  blurRadius: 18,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 16,
                      backgroundColor: _selectedTheme.badgeColor,
                      child: Icon(
                        _selectedStyle.icon,
                        size: 15,
                        color: _selectedTheme.accentColor,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'You · ${_selectedStyle.label}',
                          style: GoogleFonts.cookie(
                            fontSize: 19,
                            fontWeight: FontWeight.w700,
                            color: SpyceColors.white,
                          ),
                        ),
                        Text(
                          'Just now · anonymous',
                          style: TextStyle(
                            fontSize: 11,
                            color: _selectedTheme.metaColor,
                          ),
                        ),
                      ],
                    ),
                    const Spacer(),
                    if (_selectedMood != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: _selectedTheme.badgeColor,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: _selectedTheme.accentColor
                                .withValues(alpha: 0.3),
                          ),
                        ),
                        child: Text(
                          _selectedMood!.replaceAll('_', ' '),
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: _selectedTheme.accentColor,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                if (text.isEmpty)
                  Text(
                    'Your formatted confession will appear here with styled numbered badges, glowing dividers, and poetic typography…',
                    style: TextStyle(
                      fontStyle: FontStyle.italic,
                      color: _selectedTheme.metaColor,
                      fontSize: 14,
                    ),
                  )
                else
                  ConfessionFormattedBody(
                    text: text,
                    styleType: _selectedStyle,
                    theme: _selectedTheme,
                  ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Icon(
                      Icons.favorite_border_rounded,
                      size: 18,
                      color: _selectedTheme.metaColor,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '0',
                      style: TextStyle(
                        fontSize: 12,
                        color: _selectedTheme.metaColor,
                      ),
                    ),
                    const SizedBox(width: 18),
                    Icon(
                      Icons.repeat_rounded,
                      size: 18,
                      color: _selectedTheme.metaColor,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '0',
                      style: TextStyle(
                        fontSize: 12,
                        color: _selectedTheme.metaColor,
                      ),
                    ),
                    const SizedBox(width: 18),
                    Icon(
                      Icons.mail_outline_rounded,
                      size: 18,
                      color: _selectedTheme.metaColor,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      'Note',
                      style: TextStyle(
                        fontSize: 12,
                        color: _selectedTheme.metaColor,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: SpyceColors.dark800,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: SpyceColors.dark600, width: 0.8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: SpyceColors.pinkSoft),
            const SizedBox(width: 5),
            Text(
              label,
              style: GoogleFonts.cookie(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: SpyceColors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
