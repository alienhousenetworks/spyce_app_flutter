import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import 'local_push.dart';
import 'push_payload.dart';

const kConfessionAlertsPrefKey = 'notif_confession_alerts';
const _kReceivedConfessionNotesById = 'received_confession_notes_by_id_v1';
const _kSeenConfessionNoteRequestIds = 'seen_confession_note_request_ids_v1';

final incomingConfessionNotesCountProvider = StateProvider<int>((ref) => 0);

/// Cumulative unmatched-user note count for each confession.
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
  final Set<String> _seenRequestIds = {};

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_restoreCounts());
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

  void syncCount(int count) {
    final safe = count < 0 ? 0 : count;
    _lastCount = safe;
    _ref.read(incomingConfessionNotesCountProvider.notifier).state = safe;
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final counts = _ref.read(receivedConfessionNotesByIdProvider);
      await prefs.setString(_kReceivedConfessionNotesById, jsonEncode(counts));
      await prefs.setStringList(
        _kSeenConfessionNoteRequestIds,
        _seenRequestIds.toList(),
      );
    } catch (_) {}
  }

  Future<void> _restoreCounts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final countsRaw = prefs.getString(_kReceivedConfessionNotesById);
      if (countsRaw != null && countsRaw.isNotEmpty) {
        final decoded = jsonDecode(countsRaw);
        if (decoded is Map) {
          final counts = <String, int>{};
          decoded.forEach((key, value) {
            final id = key.toString().trim();
            final count = value is num
                ? value.toInt()
                : int.tryParse(value?.toString() ?? '') ?? 0;
            if (id.isNotEmpty && count > 0) counts[id] = count;
          });
          _ref.read(receivedConfessionNotesByIdProvider.notifier).state = counts;
        }
      }
      _seenRequestIds
        ..clear()
        ..addAll(prefs.getStringList(_kSeenConfessionNoteRequestIds) ?? const []);
    } catch (_) {}
  }

  /// Count each incoming request exactly once. Matched-user direct chat notes
  /// never pass through this unmatched-note request endpoint.
  Future<void> syncRequests(List<ConfessionNoteRequest> requests) async {
    final counts =
        Map<String, int>.from(_ref.read(receivedConfessionNotesByIdProvider));
    var changed = false;

    for (final request in requests) {
      final requestId = request.id.trim();
      final confessionId = request.confessionId.trim();
      if (requestId.isEmpty || confessionId.isEmpty) continue;
      if (!_seenRequestIds.add(requestId)) continue;
      counts[confessionId] = (counts[confessionId] ?? 0) + 1;
      changed = true;
    }

    if (changed) {
      _ref.read(receivedConfessionNotesByIdProvider.notifier).state = counts;
    }
    _lastCount = requests.length;
    _ref.read(incomingConfessionNotesCountProvider.notifier).state =
        requests.length;
    await _persist();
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
      final requests = await _ref
          .read(socialRepositoryProvider)
          .listConfessionRequests();
      final count = requests.length;
      final prev = _lastCount;

      await syncRequests(requests);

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
