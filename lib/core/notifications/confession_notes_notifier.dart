import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/repositories/api_repositories.dart';
import 'local_push.dart';
import 'push_payload.dart';

/// SharedPreferences key toggled in Notification Settings ("Confessions & Social").
const kConfessionAlertsPrefKey = 'notif_confession_alerts';

/// Live count of pending incoming confession note requests.
final incomingConfessionNotesCountProvider = StateProvider<int>((ref) => 0);

/// Watches incoming confession note requests while the app is open, updates
/// [incomingConfessionNotesCountProvider], and displays a local notification
/// whenever a new note request arrives.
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
      const Duration(seconds: 30),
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

  /// Sync count manually (e.g. when ConfessionsPage loads or after accepting/rejecting).
  void syncCount(int count) {
    final safe = count < 0 ? 0 : count;
    _lastCount = safe;
    _ref.read(incomingConfessionNotesCountProvider.notifier).state = safe;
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
      final count = await _ref
          .read(socialRepositoryProvider)
          .countConfessionRequests();
      final prev = _lastCount;
      _lastCount = count;
      _ref.read(incomingConfessionNotesCountProvider.notifier).state = count;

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
      // Ignore transient poll errors; next tick will retry.
    } finally {
      _inFlight = false;
    }
  }
}
