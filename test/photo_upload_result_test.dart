import 'package:flutter_test/flutter_test.dart';

import 'photo_upload_result_checks.dart';

void main() {
  for (final entry in uploadChecks.entries) {
    test(entry.key, entry.value);
  }
}
