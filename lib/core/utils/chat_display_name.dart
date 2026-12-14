/// Removes a handle prefix for chat labels without changing the stored username.
String displayChatName(String? name, {String fallback = 'User'}) {
  final clean = (name ?? '').trim().replaceFirst(RegExp(r'^@+'), '');
  return clean.isEmpty ? fallback : clean;
}
