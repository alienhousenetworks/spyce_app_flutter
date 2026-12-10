import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import 'local_push.dart';
import 'push_payload.dart';

/// SharedPreferences key toggled in Notification Settings ("Confessions & Social").
const kConfessionAlertsPrefKey = 'notif_confession_alerts';
const _kReceivedConfessionNotesById = 'received_confession_notes_by_id_v1';

/// Live count of pending incoming confession note requests.
final incomingConfessionNotesCountProvider = StateProvider<int>((ref) => 0);

/// Received-note count grouped by confession ID.
///
/// This is cumulative for each confession while the app is in use. Opening,
/// accepting, or rejecting a note must not erase the card's received count.
final receivedConfessionNotesByIdProvider =
    StateProvider<Map<String, int>>((ref) => const {});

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
    unawaited(_restoreReceivedCounts());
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

  /// Sync the global pending badge only. Per-confession received counts stay
  /// cumulative and are intentionally not cleared by viewing or accepting.
  void syncCount(int count) {
    final safe = count < 0 ? 0 : count;
    _lastCount = safe;
    _ref.read(incomingConfessionNotesCountProvider.notifier).state = safe;
  }

  void syncRequests(List<ConfessionNoteRequest> requests) {
    final observed = <String, int>{};
    for (final request in requests) {
      final confessionId = request.confessionId.trim();
      if (confessionId.isEmpty) continue;
      observed[confessionId] = (observed[confessionId] ?? 0) + 1;
    }

    final existing =
        Map<String, int>.from(_ref.read(receivedConfessionNotesByIdProvider));
    for (final entry in observed.entries) {
      if ((existing[entry.key] ?? 0) < entry.value) {
        existing[entry.key] = entry.value;
      }
    }

    _lastCount = requests.length;
    _ref.read(incomingConfessionNotesCountProvider.notifier).state =
        requests.length;
    _ref.read(receivedConfessionNotesByIdProvider.notifier).state = existing;
    unawaited(_persistReceivedCounts(existing));
  }

  Future<void> refresh({bool notifyIfIncreased = true}) =>
      _poll(notifyIfIncreased: notifyIfIncreased);

  Future<void> _restoreReceivedCounts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kReceivedConfessionNotesById);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final restored = <String, int>{};
      decoded.forEach((key, value) {
        final count = value is num
            ? value.toInt()
            : int.tryParse(value?.toString() ?? '') ?? 0;
        final id = key.toString().trim();
        if (id.isNotEmpty && count > 0) restored[id] = count;
      });
      _ref.read(receivedConfessionNotesByIdProvider.notifier).state = restored;
    } catch (_) {}
  }

  Future<void> _persistReceivedCounts(Map<String, int> counts) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kReceivedConfessionNotesById, jsonEncode(counts));
    } catch (_) {}
  }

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
      final requests = await _ref
          .read(socialRepositoryProvider)
          .listConfessionRequests();
      final count = requests.length;
      final prev = _lastCount;

      syncRequests(requests);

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
