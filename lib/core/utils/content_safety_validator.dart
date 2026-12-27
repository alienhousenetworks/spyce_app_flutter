/// Instant feedback while writing a public confession.
///
/// These rules are a copy of the server rules in
/// `core/apps/moderation/safety_rules.py`. Change both together: a stricter
/// list here blocks posts the server would accept ("the sky snow", "my ex
/// texted me on whatsapp"). The server always has the last word.
class ContentSafetyValidator {
  ContentSafetyValidator._();

  static const Map<String, String> _leetMap = {
    '0': 'o', '1': 'i', '!': 'i', '|': 'i',
    '3': 'e', '4': 'a', '@': 'a', '5': 's',
    '\$': 's', '7': 't', '+': 't', '8': 'b',
    '9': 'g', '2': 'z',
  };

  static const Map<String, String> _homoglyphs = {
    'а': 'a', 'е': 'e', 'о': 'o', 'р': 'p', 'с': 'c',
    'у': 'y', 'х': 'x', 'і': 'i', 'ј': 'j', 'ѕ': 's',
    'α': 'a', 'ε': 'e', 'ο': 'o', 'ρ': 'p', 'τ': 't',
  };

  static final RegExp _invisible = RegExp('[\u200B-\u200D\uFEFF\u00AD]');
  static final RegExp _separators = RegExp(r'[\s.\-_,:*#/\\]+');

  static String normalizeText(String input) {
    final lower = input.replaceAll(_invisible, '').toLowerCase();
    final out = StringBuffer();
    for (final rune in lower.runes) {
      final char = String.fromCharCode(rune);
      final latin = _homoglyphs[char] ?? char;
      out.write(_leetMap[latin] ?? latin);
    }
    return out.toString();
  }

  static String stripSeparators(String text) => text.replaceAll(_separators, '');

  /// Whole words, with any separators between the letters: finds "k.y.s now"
  /// but not "the sky snow".
  static RegExp _keyword(String keyword) {
    final letters = keyword.replaceAll(RegExp(r'[\s\-]+'), '').split('');
    const sep = r'[\s.\-_,:*#/\\]*';
    return RegExp(
      '(?<![a-z0-9])${letters.map(RegExp.escape).join(sep)}s?(?![a-z0-9])',
    );
  }

  static List<RegExp> _all(List<String> words) =>
      words.map(_keyword).toList(growable: false);

  static final List<RegExp> _childSafety = _all(const [
    'cp link', 'child porn', 'underage sex', 'minor sex', 'pedophile link',
    'pedo link', 'lolicon', 'jailbait', 'csam', 'pedo content',
  ]);

  static final List<RegExp> _violence = _all(const [
    'bomb making', 'make a bomb', 'pipe bomb', 'suicide vest', 'car bomb',
    'mass shoot everyone', 'kill everyone at', 'join isis', 'join al-qaeda',
    'join taliban', 'beheading video', 'how to make explosives',
  ]);

  static final List<RegExp> _hate = _all(const [
    'kill all hindus', 'kill all muslims', 'kill all christians',
    'kill all jews', 'kill all sikhs', 'death to hindus', 'death to muslims',
    'death to christians', 'death to jews', 'gas the jews', 'nazi salute',
    'white power kill', 'ethnic cleansing plan', 'burn down mosque',
    'burn down temple', 'burn down church', 'exterminate all',
  ]);

  static final List<RegExp> _selfHarm = _all(const [
    'how to commit suicide', 'how to kill myself', 'ways to hang myself',
    'slit your wrists', 'go kill yourself', 'kys now', 'drink bleach',
    'hang yourself', 'best way to commit suicide',
  ]);

  static const String _platform =
      '(?:whatsapp|whatapp|watsapp|wapp|telegram|instagram|insta|ig|snapchat|snap|sc|discord)';

  static RegExp _re(String source) => RegExp(source, caseSensitive: false);

  /// Only real contact sharing is refused. Naming an app is normal speech.
  static final List<RegExp> _social = [
    _re(r'(?:\bwa\.me|chat\.whatsapp\.com|\bt\.me|telegram\.me|instagram\.com|snapchat\.com|discord\.gg)\s*/\s*\S+'),
    _re('\\b$_platform\\b\\s*(?:[:=]|-\\s|@)\\s*@?[\\w.]{3,30}'),
    _re('\\b$_platform\\b\\s+(?:id|handle|username|user)\\b\\s*(?:is\\b)?\\s*[:\\-]?\\s*@?[\\w.]{3,30}'),
    _re('\\bmy\\s+$_platform\\s+is\\s+@?[\\w.]{3,30}'),
    _re('\\b(?:add|follow|dm|text|msg|message|find|hit|ping|call)\\s+me\\s+(?:up\\s+)?(?:on|at|in)\\s+(?:my\\s+)?$_platform\\b'),
    _re('\\b$_platform\\b\\s+@?(?=[\\w.]*[a-z])(?=[\\w.]*(?:\\d|_))[\\w.]{3,30}'),
    _re('\\b$_platform\\b\\D{0,12}\\+?\\d[\\d\\s().-]{5,}\\d'),
    _re(r'(?<![\w.])@[a-z0-9_][\w.]{2,29}'),
    _re(r'[\w.\-]+@[\w.\-]+\.\w{2,8}'),
  ];

  static const List<String> _spelledOut = [
    'whatsapp', 'whatapp', 'telegram', 'snapchat', 'instagram',
  ];

  static final List<RegExp> _phone = [
    RegExp(r'(?:\+?\d{1,3}[-.\s]?)?\(?\d{3,4}\)?[-.\s]?\d{3}[-.\s]?\d{4}\b'),
    RegExp(r'\b[6-9]\d{4}\s*\d{5}\b'),
    RegExp(r'\b[6-9]\d{9}\b'),
  ];

  static final RegExp _link = _re(
    r'(?:https?://|www\.)\S+'
    r'|\b[a-z0-9-]{2,}\.(?:com|net|org|io|xyz|gg|link)\b'
    r'|\b[a-z0-9-]{2,}\.[a-z]{2,6}/\S+',
  );

  static bool _any(List<RegExp> patterns, String text) =>
      patterns.any((p) => p.hasMatch(text));

  /// Null when the text is fine, otherwise a message for the writer.
  static String? validate(String text) {
    if (text.trim().isEmpty) return null;
    final norm = normalizeText(text);
    final collapsed = stripSeparators(norm);

    if (_any(_childSafety, norm)) {
      return 'Content violates Child Safety & Protection policies.';
    }
    if (_any(_violence, norm)) {
      return 'Content contains prohibited violent or extremist themes.';
    }
    if (_any(_hate, norm)) {
      return 'Content violates Community Guidelines on hate speech and incitement.';
    }
    if (_any(_selfHarm, norm)) {
      return 'Content contains prohibited self-harm incitement or instructions.';
    }
    const contact =
        'Sharing contact details (usernames, emails or invite links) is not allowed.';
    if (_any(_social, text) || _any(_social, norm)) return contact;
    for (final word in _spelledOut) {
      // Written normally it is a mention; spelled out it hides something.
      if (collapsed.contains(word) && !norm.contains(word)) return contact;
    }
    if (_link.hasMatch(text)) return 'Links are not allowed in confessions.';
    if (_any(_phone, text)) return 'Sharing phone numbers is not allowed.';
    return null;
  }
}
