/// Formats an age for display, returning null when it must not be shown.
String? formatAge(int? age, {bool hideAge = false}) {
  if (hideAge || age == null) return null;
  return '$age';
}

/// Joins visible text segments without leaving empty separators behind.
String joinVisibleProfileParts(
  Iterable<String?> parts, {
  String separator = ' · ',
}) {
  return parts
      .where((part) => part != null && part.trim().isNotEmpty)
      .map((part) => part!.trim())
      .join(separator);
}
