import 'dart:async';

/// Resolve a synchronous upload or wait for its asynchronous job. Never upload
/// the file again while polling, or substitute an unrelated existing photo.
Future<Map<String, dynamic>?> waitForPhotoUpload({
  required Map<String, dynamic> initial,
  required Future<Map<String, dynamic>> Function(String) fetchStatus,
  required bool Function() isActive,
  Future<void> Function(Duration)? delay,
  int maxAttempts = 30,
}) async {
  final pause = delay ?? (duration) => Future<void>.delayed(duration);
  var result = initial;
  final jobId = (initial['job_id'] ?? '').toString().trim();
  for (var attempt = 0; ; attempt++) {
    if (!isActive()) return null;
    final status = (result['status'] ?? '').toString().toLowerCase();
    if (status == 'failed' || status == 'error') {
      throw StateError(
        (result['error'] ?? 'Photo processing failed.').toString(),
      );
    }
    final id = (result['id'] ?? '').toString().trim();
    final url = (result['image_url'] ?? result['url'] ?? '').toString().trim();
    if ((status == 'ok' || status == 'success' || status.isEmpty) &&
        id.isNotEmpty &&
        url.isNotEmpty) {
      return result;
    }
    if (jobId.isEmpty) {
      throw StateError(
        'The upload response did not include a photo or job ID.',
      );
    }
    if (attempt >= maxAttempts) {
      throw TimeoutException(
        'Photo is still processing. Check your photos before uploading again.',
      );
    }
    await pause(Duration(milliseconds: attempt == 0 ? 600 : 1200));
    if (!isActive()) return null;
    try {
      result = await fetchStatus(jobId);
    } catch (_) {
      // A transient status-request failure does not mean the upload failed.
      // Keep the last known result and retry within the same bounded wait.
    }
  }
}
