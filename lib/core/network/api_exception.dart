class ApiException implements Exception {
  ApiException({
    required this.message,
    this.statusCode,
    this.data,
    this.code,
  });

  final String message;
  final int? statusCode;
  final Map<String, dynamic>? data;
  final String? code;

  bool get isUnauthorized => statusCode == 401;
  bool get isForbidden => statusCode == 403;
  bool get isRateLimited => statusCode == 429;
  bool get isSubscriptionRequired =>
      statusCode == 402 ||
      code == 'subscription_required' ||
      data?['requires_subscription'] == true ||
      data?['code'] == 'subscription_required' ||
      (statusCode == 403 &&
          message.toLowerCase().contains('subscription'));

  /// Full server response for debugging / testing (status + body).
  String get fullDetail {
    final buf = StringBuffer(message);
    if (statusCode != null) buf.write(' [HTTP $statusCode]');
    if (code != null && code!.isNotEmpty) buf.write(' code=$code');
    if (data != null && data!.isNotEmpty) {
      try {
        buf.write('\n${data.toString()}');
      } catch (_) {}
    }
    return buf.toString();
  }

  /// Text for the person using the app: no codes and no raw server data.
  String get userMessage => message;

  /// Turn any caught error into text for the screen.
  static String describe(Object error) {
    if (error is ApiException) return error.message;
    return 'Something went wrong. Please try again.';
  }

  @override
  String toString() => 'ApiException($statusCode): $message';
}
