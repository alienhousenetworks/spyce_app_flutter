// Dependency-free checks: runnable with `dart run test/photo_upload_result_checks.dart`.
import 'dart:async';

import '../lib/core/utils/photo_upload_result.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

const ready = {'status': 'ok', 'id': 'saved-photo', 'image_url': '/photo.webp'};
const pending = {'status': 'processing', 'job_id': 'upload-job'};
Future<void> noDelay(Duration _) async {}

Future<void> failsWith<T>(Future<dynamic> work) async {
  try {
    await work;
  } catch (error) {
    if (error is T) return;
    rethrow;
  }
  throw StateError('Expected $T');
}

final uploadChecks = <String, Future<void> Function()>{
  'synchronous success does not poll': () async {
    final result = await waitForPhotoUpload(
      initial: ready,
      isActive: () => true,
      fetchStatus: (_) async => throw StateError('must not poll'),
    );
    check(result?['id'] == 'saved-photo', 'Expected saved photo');
  },
  'onboarding waits through processing for the same job': () async {
    var calls = 0;
    final result = await waitForPhotoUpload(
      initial: pending,
      isActive: () => true,
      delay: noDelay,
      fetchStatus: (id) async {
        check(id == 'upload-job', 'Wrong job ID');
        return ++calls == 3 ? ready : pending;
      },
    );
    check(
      calls == 3 && result?['id'] == 'saved-photo',
      'Stopped before processing completed',
    );
  },
  'worker failure preserves its error': () async {
    try {
      await waitForPhotoUpload(
        initial: pending,
        isActive: () => true,
        delay: noDelay,
        fetchStatus: (_) async => {
          'status': 'failed',
          'error': 'Image rejected',
        },
      );
    } on StateError catch (error) {
      check(error.message == 'Image rejected', 'Lost worker failure');
      return;
    }
    throw StateError('Expected worker rejection');
  },
  'temporary polling failure can recover': () async {
    var calls = 0;
    final result = await waitForPhotoUpload(
      initial: pending,
      isActive: () => true,
      delay: noDelay,
      fetchStatus: (_) async {
        if (++calls == 1) throw Exception('network interruption');
        return ready;
      },
    );
    check(calls == 2 && result?['id'] == 'saved-photo', 'Did not recover');
  },
  'processing has a bounded wait': () async {
    var calls = 0;
    await failsWith<TimeoutException>(
      waitForPhotoUpload(
        initial: pending,
        isActive: () => true,
        delay: noDelay,
        maxAttempts: 3,
        fetchStatus: (_) async {
          calls++;
          return pending;
        },
      ),
    );
    check(calls == 3, 'Polling exceeded limit');
  },
  'unknown job does not accept existing photo count as success': () async {
    await failsWith<TimeoutException>(
      waitForPhotoUpload(
        initial: pending,
        isActive: () => true,
        delay: noDelay,
        maxAttempts: 2,
        fetchStatus: (_) async => {'status': 'unknown', 'active_photos': 5},
      ),
    );
  },
  'missing job and image are rejected': () async {
    await failsWith<StateError>(
      waitForPhotoUpload(
        initial: {'status': 'processing'},
        isActive: () => true,
        fetchStatus: (_) async => ready,
      ),
    );
  },
  'disposal stops before another network call': () async {
    var active = true;
    var calls = 0;
    final result = await waitForPhotoUpload(
      initial: pending,
      isActive: () => active,
      delay: (_) async {
        active = false;
      },
      fetchStatus: (_) async {
        calls++;
        return ready;
      },
    );
    check(result == null && calls == 0, 'Work continued after disposal');
  },
  'success without saved image data is not a completed photo': () async {
    await failsWith<TimeoutException>(
      waitForPhotoUpload(
        initial: pending,
        isActive: () => true,
        delay: noDelay,
        maxAttempts: 2,
        fetchStatus: (_) async => {'status': 'ok'},
      ),
    );
  },
};

Future<void> main() async {
  for (final entry in uploadChecks.entries) {
    await entry.value();
    print('PASS: ${entry.key}');
  }
}
