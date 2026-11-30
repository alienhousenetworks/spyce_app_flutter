# BUG-001: onboarding photo upload

## Confirmed client-side cause

Both onboarding and Profile call `ProfileRepository.uploadImage`, which can
return either a completed image or `{status: processing, job_id: ...}`. The
Profile screen polls the job. Onboarding previously threw its “still processing”
error immediately for that valid asynchronous response. This explains why a
worker could save the photo while onboarding reported failure.

Onboarding now waits for the same job's terminal result using
`waitForPhotoUpload`. It keeps the upload indicator active, tolerates transient
status-request errors, surfaces worker failure, stops on disposal, and limits
polling to 30 requests (600 ms initially, then 1,200 ms between requests).
Network request timeouts are additional to those delays. Unknown jobs or an
existing photo count are not accepted as proof this upload completed. Only a
saved image ID and URL are added to the onboarding photo list. No second upload
is submitted by the polling helper.

The profile-screen upload flow and backend are unchanged by this patch. The
separate backend storage-existence fix remains necessary where deployed.

## Verification

Nine dependency-free checks cover synchronous completion, delayed completion,
worker failure, network recovery, bounded polling, unknown jobs, missing job
IDs, disposal, and incomplete success responses. They can run with:

```
dart run test/photo_upload_result_checks.dart
```

In a configured Flutter environment, the same scenarios are registered with:

```
flutter test test/photo_upload_result_test.dart
flutter analyze
```

Local checks ran with Dart 3.14.1. The helper and checks passed standalone Dart
analysis. Full Flutter analysis, widget execution, APK build, and phone testing
were not available locally. Those remain required integration checks.

## QA retest (new APK required)

1. Build this branch against the same test backend with its storage fix.
2. Use a fresh onboarding test account. Complete identity details, then select
   a valid profile photo in the bio/photo step.
3. With asynchronous uploads enabled on the test backend, confirm the upload
   request returns a job ID and the app polls upload-status with that same ID.
4. Confirm the spinner stays visible until completion and the photo appears
   with its server ID. Continue onboarding and verify it remains on the profile.
5. Repeat with a second photo. Check each appears once and deletion uses the
   actual server ID. Check worker rejection displays its failure message.
6. Recheck normal Profile uploads. Test a temporary network interruption and
   navigating away during processing. A timed-out job may still complete; check
   the profile before retrying so a second upload is not mistaken for recovery.

Do not mark BUG-001 resolved solely from the local helper checks. QA must
confirm the rebuilt APK completes the onboarding flow.
