/// Shared helpers and validation rules for the Discovery bio title.
///
/// The title is stored at the start of the existing `bio` string separated by
/// a blank line (`<title>\n\n<body>`) so it works immediately without a
/// backend schema migration.
class BioTitle {
  BioTitle._();

  static const String placeholder = 'One line or word that makes them tap';
  static const int minChars = 3;
  static const int maxChars = 40;
  static const int maxWords = 5;

  static int wordCount(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return 0;
    return trimmed.split(RegExp(r'\s+')).length;
  }

  /// Returns an error message when invalid, or `null` when valid.
  static String? validate(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return 'Bio title is required.';
    if (trimmed.length < minChars) {
      return 'Bio title must be at least $minChars characters (${trimmed.length}/$minChars).';
    }
    if (trimmed.length > maxChars) {
      return 'Bio title must be at most $maxChars characters (${trimmed.length}/$maxChars).';
    }
    final words = wordCount(trimmed);
    if (words > maxWords) {
      return 'Bio title must be at most $maxWords words ($words/$maxWords).';
    }
    return null;
  }

  /// Combines [title] and [body] into a single `bio` string for storage.
  static String combine(String title, String body) {
    final t = title.trim();
    final b = body.trim();
    if (t.isEmpty) return b;
    if (b.isEmpty) return t;
    return '$t\n\n$b';
  }

  /// Splits a stored `bio` string into `(title, body)`.
  ///
  /// For legacy bios without a blank-line separator, returns `(null, raw)`.
  static ({String? title, String body}) split(String? raw) {
    final text = (raw ?? '').trim();
    if (text.isEmpty) return (title: null, body: '');

    final idx = text.indexOf('\n\n');
    if (idx > 0) {
      final first = text.substring(0, idx).trim();
      final rest = text.substring(idx + 2).trim();
      if (first.isNotEmpty &&
          rest.isNotEmpty &&
          first.length <= maxChars &&
          wordCount(first) <= maxWords) {
        return (title: first, body: rest);
      }
    }
    return (title: null, body: text);
  }
}
