import 'package:geolocator/geolocator.dart';

import '../../data/repositories/api_repositories.dart';

/// Best-effort current coordinates **without prompting** the user:
/// 1. last known device GPS fix (only if location permission is already
///    granted and services are on),
/// 2. otherwise the location saved on the user's profile.
///
/// Returns null when neither is available.
Future<(double, double)?> resolveCurrentCoords(
  ProfileRepository profiles,
) async {
  try {
    final enabled = await Geolocator.isLocationServiceEnabled();
    if (enabled) {
      final perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.always ||
          perm == LocationPermission.whileInUse) {
        final pos = await Geolocator.getLastKnownPosition();
        if (pos != null) {
          return (
            double.parse(pos.latitude.toStringAsFixed(6)),
            double.parse(pos.longitude.toStringAsFixed(6)),
          );
        }
      }
    }
  } catch (_) {
    // Fall through to profile coordinates.
  }

  try {
    final p = await profiles.getMyProfile();
    final lat = p.latitude;
    final lon = p.longitude;
    if (lat != null && lon != null) return (lat, lon);
  } catch (_) {}
  return null;
}
