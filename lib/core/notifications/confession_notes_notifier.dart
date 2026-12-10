import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import 'local_push.dart';
import 'push_payload.dart';

/// SharedPreferences key toggled in Notification Settings ("Confessions & Social").
const kConfessionAlertsPrefKey = 'notif_confession_alerts';

/// Live count of pending incoming confession note requests.
final incomingConfessionNotesCountProvider = StateProvider<int>((ref) => 0);

/// Pending incoming-note count grouped by confession ID.
///
/// Used by the Mine page to show the exact count for each confession card.
final incomingConfessionNotesByIdProvider =
    StateProvider<Map<String, int>>((ref) => const {});

/// Watches incoming confession note requests while the app is open, updates
/// both the global badge and per-confession counts, and displays a local
/// notification whenever a new note request arrives.
final confessionNotesWatcherProvider = Provider<ConfessionNotesWatcher>((ref) {
  final watcher = ConfessionNotesWatcher(ref);
  ref.onDispose(watcher.stop);
  return watcher;
});

class ConfessionNotesWatcher with WidgetsBindingObserver {
  ConfessionNotesWatcher(this._ref);

  final Ref _ref;
  Timer? _timer;
  bool _started = false;
  bool _inFlight = false;
  int? _lastCount;

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_poll(notifyIfIncreased: false));
    _timer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(_poll(notifyIfIncreased: true)),
    );
  }

  void stop() {
    if (!_started) return;
    _started = false;
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
  }

  /// Sync counts manually (for example after accepting or rejecting a note).
  void syncCount(int count) {
    final safe = count < 0 ? 0 : count;
    _lastCount = safe;
    _ref.read(incomingConfessionNotesCountProvider.notifier).state = safe;
  }

  void syncRequests(List<ConfessionNoteRequest> requests) {
    final counts = <String, int>{};
    for (final request in requests) {
      final confessionId = request.confessionId.trim();
      if (confessionId.isEmpty) continue;
      counts[confessionId] = (counts[confessionId] ?? 0) + 1;
    }

    final count = requests.length;
    _lastCount = count;
    _ref.read(incomingConfessionNotesCountProvider.notifier).state = count;
    _ref.read(incomingConfessionNotesByIdProvider.notifier).state = counts;
  }

  Future<void> refresh({bool notifyIfIncreased = true}) =>
      _poll(notifyIfIncreased: notifyIfIncreased);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_poll(notifyIfIncreased: true));
    }
  }

  Future<void> _poll({required bool notifyIfIncreased}) async {
    if (_inFlight) return;
    _inFlight = true;
    try {
      // The list endpoint is the source of truth for per-confession counts.
      // It avoids stale/null results from a separate aggregate count endpoint.
      final requests = await _ref
          .read(socialRepositoryProvider)
          .listConfessionRequests();
      final count = requests.length;
      final prev = _lastCount;

      final counts = <String, int>{};
      for (final request in requests) {
        final confessionId = request.confessionId.trim();
        if (confessionId.isEmpty) continue;
        counts[confessionId] = (counts[confessionId] ?? 0) + 1;
      }

      _lastCount = count;
      _ref.read(incomingConfessionNotesCountProvider.notifier).state = count;
      _ref.read(incomingConfessionNotesByIdProvider.notifier).state = counts;

      if (notifyIfIncreased && prev != null && count > prev) {
        final prefs = await SharedPreferences.getInstance();
        final alertsEnabled = prefs.getBool(kConfessionAlertsPrefKey) ?? true;
        if (!alertsEnabled) return;

        final added = count - prev;
        await LocalPush.show(
          payload: const PushPayload(
            type: 'CONFESSION_NOTE',
            route: '/app/confessions/notes',
            raw: {
              'type': 'CONFESSION_NOTE',
              'route': '/app/confessions/notes',
            },
          ),
          title: 'New Confession Note',
          body: added == 1
              ? 'Someone sent a note on your confession'
              : 'You have $added new notes on your confessions',
        );
      }
    } catch (_) {
      // Ignore transient poll errors; the next poll will retry.
    } finally {
      _inFlight = false;
    }
  }
}
