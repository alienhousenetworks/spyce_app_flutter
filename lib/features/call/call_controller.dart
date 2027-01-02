import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/config/env.dart';
import '../../core/notifications/incoming_call_kit.dart';
import '../../core/notifications/push_payload.dart';
import '../../core/storage/chat_local_store.dart';
import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import '../auth/auth_controller.dart';
import '../premium/subscription_provider.dart';

bool get _isAndroid =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
bool get _isIOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// Mirrors frontend CallManager hybrid strategy:
/// 1) Start STUN-only (host / srflx / IPv6) to maximize P2P (~80% target)
/// 2) After delayed_turn_ms from backend (default 3500), inject CoTURN if not connected
/// 3) ICE restart after TURN inject so relay candidates gather
enum CallKind { voice, video }

enum CallPhase {
  idle,
  connecting,
  ringing,
  incoming,
  active,
  ending,
  failed,
}

class CallDiagnostics {
  const CallDiagnostics({
    this.iceState = 'new',
    this.connectionState = 'new',
    this.gatheringState = 'new',
    this.localCandidates = 0,
    this.remoteCandidates = 0,
    this.inboundAudioBytes = 0,
    this.inboundVideoBytes = 0,
    this.selectedLocalType,
    this.selectedRemoteType,
    this.lastSignal,
  });

  final String iceState;
  final String connectionState;
  final String gatheringState;
  final int localCandidates;
  final int remoteCandidates;
  final int inboundAudioBytes;
  final int inboundVideoBytes;
  final String? selectedLocalType;
  final String? selectedRemoteType;
  final String? lastSignal;

  bool get hasInboundMedia =>
      inboundAudioBytes > 0 || inboundVideoBytes > 0;

  String get pathLabel {
    final local = selectedLocalType ?? '';
    final remote = selectedRemoteType ?? '';
    if (local == 'relay' || remote == 'relay') return 'TURN relay';
    if (local.isNotEmpty || remote.isNotEmpty) {
      return 'P2P ${local.isEmpty ? '?' : local}↔${remote.isEmpty ? '?' : remote}';
    }
    return 'no selected pair';
  }

  CallDiagnostics copyWith({
    String? iceState,
    String? connectionState,
    String? gatheringState,
    int? localCandidates,
    int? remoteCandidates,
    int? inboundAudioBytes,
    int? inboundVideoBytes,
    String? selectedLocalType,
    String? selectedRemoteType,
    String? lastSignal,
  }) {
    return CallDiagnostics(
      iceState: iceState ?? this.iceState,
      connectionState: connectionState ?? this.connectionState,
      gatheringState: gatheringState ?? this.gatheringState,
      localCandidates: localCandidates ?? this.localCandidates,
      remoteCandidates: remoteCandidates ?? this.remoteCandidates,
      inboundAudioBytes: inboundAudioBytes ?? this.inboundAudioBytes,
      inboundVideoBytes: inboundVideoBytes ?? this.inboundVideoBytes,
      selectedLocalType: selectedLocalType ?? this.selectedLocalType,
      selectedRemoteType: selectedRemoteType ?? this.selectedRemoteType,
      lastSignal: lastSignal ?? this.lastSignal,
    );
  }
}

class CallUiState {
  const CallUiState({
    this.phase = CallPhase.idle,
    this.kind = CallKind.voice,
    this.callId,
    this.conversationId,
    this.peerId,
    this.peerName,
    this.muted = false,
    this.cameraOn = true,
    this.speakerOn = false,
    this.durationSec = 0,
    this.isP2p,
    this.statusText,
    this.error,
    this.renderersReady = false,
    this.diagnostics = const CallDiagnostics(),
    this.showDiagnostics = false,
  });

  final CallPhase phase;
  final CallKind kind;
  final String? callId;
  final String? conversationId;
  final String? peerId;
  final String? peerName;
  final bool muted;
  final bool cameraOn;
  final bool speakerOn;
  final int durationSec;
  final bool? isP2p;
  final String? statusText;
  final String? error;
  final bool renderersReady;
  final CallDiagnostics diagnostics;
  final bool showDiagnostics;

  bool get isLive =>
      phase == CallPhase.active ||
      phase == CallPhase.ringing ||
      phase == CallPhase.incoming ||
      phase == CallPhase.connecting;

  CallUiState copyWith({
    CallPhase? phase,
    CallKind? kind,
    String? callId,
    String? conversationId,
    String? peerId,
    String? peerName,
    bool? muted,
    bool? cameraOn,
    bool? speakerOn,
    int? durationSec,
    bool? isP2p,
    String? statusText,
    String? error,
    bool clearError = false,
    bool? renderersReady,
    CallDiagnostics? diagnostics,
    bool? showDiagnostics,
  }) {
    return CallUiState(
      phase: phase ?? this.phase,
      kind: kind ?? this.kind,
      callId: callId ?? this.callId,
      conversationId: conversationId ?? this.conversationId,
      peerId: peerId ?? this.peerId,
      peerName: peerName ?? this.peerName,
      muted: muted ?? this.muted,
      cameraOn: cameraOn ?? this.cameraOn,
      speakerOn: speakerOn ?? this.speakerOn,
      durationSec: durationSec ?? this.durationSec,
      isP2p: isP2p ?? this.isP2p,
      statusText: statusText ?? this.statusText,
      error: clearError ? null : (error ?? this.error),
      renderersReady: renderersReady ?? this.renderersReady,
      diagnostics: diagnostics ?? this.diagnostics,
      showDiagnostics: showDiagnostics ?? this.showDiagnostics,
    );
  }
}

class CallController extends StateNotifier<CallUiState> {
  CallController(this._ref) : super(const CallUiState());

  final Ref _ref;

  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  final localRenderer = RTCVideoRenderer();
  final remoteRenderer = RTCVideoRenderer();

  bool _isInitiator = false;
  bool _turnEscalated = false;
  bool _mediaConnectedSent = false;
  bool _renderersReady = false;
  bool _acceptInFlight = false;
  bool _peerReady = false;
  bool _offerSent = false;
  bool _listening = false;
  bool _hasInboundMedia = false;
  bool _metricsSubmitted = false;
  bool _callLogRecorded = false;
  bool _networkProfileSent = false;
  bool _creatingOffer = false;
  int _delayedTurnMs = 3500;
  int _setupGeneration = 0;
  int _iceRestartCount = 0;
  int _localCandidateCount = 0;
  int _remoteCandidateCount = 0;
  final _localCandidateTypes = <String, int>{};
  final _remoteCandidateTypes = <String, int>{};
  /// Matches backend RING_TIMEOUT_SECONDS — auto hang-up if no answer.
  static const ringTimeout = Duration(seconds: 90); // 1.5 minutes
  Timer? _turnTimer;
  Timer? _heartbeat;
  Timer? _reconnectTimer;
  Timer? _durationTimer;
  Timer? _failedDismissTimer;
  Timer? _ringTimer;
  Timer? _mediaWatchdog;
  Future<void>? _connectingFuture;
  Future<void>? _teardownFuture;
  int _wsConnectGen = 0;
  String? _listeningUserId;
  DateTime? _lastWsReceivedAt;
  int _reconnectAttempts = 0;
  final _pendingRemoteCandidates = <RTCIceCandidate>[];
  final _pendingLocalCandidates = <Map<String, dynamic>>[];
  final _pendingEnds = <String, String>{};

  /// Outgoing calls that were cancelled before the server told us their id.
  /// They are ended as soon as that id arrives.
  final _abandonedCallees = <String>[];
  bool _initiateSent = false;
  int _callAttempt = 0;
  Timer? _recoveryTimer;
  Timer? _recoveryGiveUp;
  Timer? _connectionTimeout;
  Map<String, dynamic>? _pendingOffer;
  DateTime? _connectedAt;
  DateTime? _callStartedAt;
  DateTime? _negotiationStartedAt;
  DateTime? _iceConnectedAt;
  String _lastIceState = 'new';
  Future<void> _signalChain = Future<void>.value();

  CallRepository get _calls => _ref.read(callRepositoryProvider);
  AuthRepository get _auth => _ref.read(authRepositoryProvider);

  bool get _isSocketStale {
    if (_ws == null) return true;
    final last = _lastWsReceivedAt;
    if (last == null) return true;
    return DateTime.now().difference(last) > const Duration(seconds: 60);
  }

  /// Keep call signaling socket open so we can receive [call.incoming].
  Future<void> startListening({bool forceReconnect = false}) async {
    final uid = _ref.read(authControllerProvider).user?.id;
    if (uid == null || uid.isEmpty) {
      debugPrint('[CALL] startListening skipped (not signed in)');
      return;
    }
    final userChanged = _listeningUserId != null && _listeningUserId != uid;
    if (userChanged) {
      _isFemaleUser = null;
      _pendingEnds.clear();
      _abandonedCallees.clear();
    }
    _listening = true;
    _listeningUserId = uid;
    if (_isFemaleUser == null) {
      unawaited(_warmCallGender());
    }
    final mustReconnect = forceReconnect || userChanged || _ws == null;
    if (!mustReconnect) return;
    try {
      await _connectSignaling(forceReconnect: forceReconnect || userChanged);
      debugPrint('[CALL] listening for incoming calls (uid=$uid)');
    } catch (e) {
      debugPrint('[CALL] startListening failed: $e');
      _scheduleReconnect();
    }
  }

  /// Called on app resume or before outgoing calls to verify the socket is alive.
  Future<void> ensureListening({bool forceReconnect = false}) async {
    final uid = _ref.read(authControllerProvider).user?.id;
    if (uid == null || uid.isEmpty) return;
    // Never tear down an already-live call's socket on app resume.
    final shouldForce =
        !state.isLive && (forceReconnect || _isSocketStale);
    await startListening(forceReconnect: shouldForce);
  }

  /// Close signaling socket (e.g. on logout) so stale accounts don't stay bound.
  Future<void> stopListening() async {
    // Logout / session expiry: end any live or ringing call first so the
    // overlay, WebRTC peer and camera/mic don't keep running.
    if (state.phase != CallPhase.idle || _pc != null || _localStream != null) {
      try {
        await hangup(reason: 'logout', silent: true);
      } catch (_) {
        await _teardownMedia();
        state = const CallUiState().copyWith(renderersReady: _renderersReady);
      }
    }
    _wsConnectGen++;
    _listening = false;
    _pendingEnds.clear();
    _abandonedCallees.clear();
    _listeningUserId = null;
    _isFemaleUser = null;
    _reconnectAttempts = 0;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeSignalingSocket();
    debugPrint('[CALL] stopped listening for incoming calls');
  }

  Future<void> _closeSignalingSocket() async {
    _heartbeat?.cancel();
    _heartbeat = null;
    _lastWsReceivedAt = null;
    final sub = _wsSub;
    _wsSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    final ws = _ws;
    _ws = null;
    if (ws != null) {
      try {
        await ws.sink.close();
      } catch (_) {}
    }
  }

  void _scheduleReconnect() {
    if (!_listening) return;
    final uid = _ref.read(authControllerProvider).user?.id;
    if (uid == null || uid.isEmpty) return;
    if (_reconnectTimer?.isActive ?? false) return;
    const delays = [2, 4, 8, 15];
    final sec = delays[_reconnectAttempts.clamp(0, delays.length - 1)];
    _reconnectAttempts++;
    debugPrint('[CALL][WS] scheduling reconnect in ${sec}s (attempt=$_reconnectAttempts)');
    _reconnectTimer = Timer(Duration(seconds: sec), () {
      _reconnectTimer = null;
      if (!_listening || _ws != null) return;
      unawaited(
        _connectSignaling().catchError((Object e) {
          debugPrint('[CALL][WS] reconnect failed: $e');
          _scheduleReconnect();
        }),
      );
    });
  }

  Future<void> ensureRenderers() async {
    if (_renderersReady) {
      state = state.copyWith(renderersReady: true);
      return;
    }
    try {
      await localRenderer.initialize();
      await remoteRenderer.initialize();
      _renderersReady = true;
      state = state.copyWith(renderersReady: true);
    } catch (e) {
      debugPrint('[CALL] renderer init failed: $e');
      rethrow;
    }
  }

  Future<bool> _permissions(CallKind kind) async {
    final mic = await Permission.microphone.request();
    if (!mic.isGranted && !mic.isLimited) return false;
    if (kind == CallKind.video) {
      final cam = await Permission.camera.request();
      if (!cam.isGranted && !cam.isLimited) return false;
    }
    return true;
  }

  /// Cached gender check so female users always have free call access
  /// (including instant incoming rings over WebSocket).
  bool? _isFemaleUser;

  static bool isFemaleGender(String? label) {
    final g = (label ?? '').trim().toLowerCase();
    return g == 'female' || g == 'woman';
  }

  /// True if the current user can make/receive voice & video calls:
  /// either active SPYCE Premium or female gender (free calling).
  Future<bool> hasCallAccess() async {
    if (_ref.read(subscriptionAccessProvider).canMakeCalls) return true;
    if (_isFemaleUser == true) return true;
    try {
      final me = await _ref.read(profileRepositoryProvider).getMyProfile();
      _isFemaleUser = isFemaleGender(me.genderLabel);
      if (_isFemaleUser == true) return true;
    } catch (_) {}
    final refreshed = await _ref
        .read(subscriptionAccessProvider.notifier)
        .refresh();
    return refreshed.canMakeCalls;
  }

  Future<void> _warmCallGender() async {
    try {
      final me = await _ref.read(profileRepositoryProvider).getMyProfile();
      _isFemaleUser = isFemaleGender(me.genderLabel);
    } catch (_) {}
  }

  /// Outbound call from chat.
  Future<void> startCall({
    required String peerUserId,
    required CallKind kind,
    String? peerName,
    String? conversationId,
  }) async {
    if (state.isLive) return;
    if (!await hasCallAccess()) {
      _showFailed('SPYCE Premium is required for voice and video calls.');
      return;
    }
    final attempt = ++_callAttempt;
    _failedDismissTimer?.cancel();
    final pendingTeardown = _teardownFuture;
    if (pendingTeardown != null) {
      await pendingTeardown;
    }
    final ok = await _permissions(kind);
    if (!ok) {
      _showFailed(
        'Microphone${kind == CallKind.video ? '/camera' : ''} permission required',
      );
      return;
    }

    try {
      await ensureRenderers();
    } catch (e) {
      debugPrint('[CALL] video surface failed: $e');
      _showFailed('Could not start the call. Please try again.');
      return;
    }
    // The permission question can stay open for a while: another call may
    // have come in, or this one was replaced.
    if (attempt != _callAttempt || state.isLive) return;

    // Clear any orphaned native CallKit/telecom session from a prior crash
    // before acquiring audio focus and camera/mic for the new call.
    await IncomingCallKit.instance.end(null);
    _isInitiator = true;
    _initiateSent = false;
    _acceptInFlight = false;
    _metricsSubmitted = false;
    _callLogRecorded = false;
    _callStartedAt = DateTime.now();
    _negotiationStartedAt = null;
    final defaultSpeaker = await _defaultSpeakerFor(kind);
    await _configureNativeAudio(preferSpeaker: defaultSpeaker);
    state = state.copyWith(
      phase: CallPhase.connecting,
      kind: kind,
      conversationId: conversationId,
      peerId: peerUserId,
      peerName: peerName,
      speakerOn: defaultSpeaker,
      statusText: 'Connecting…',
      clearError: true,
    );

    try {
      await _connectSignaling(forceReconnect: _isSocketStale);
      // Cancelled while connecting: do not ring the other phone.
      if (attempt != _callAttempt || state.phase != CallPhase.connecting) {
        return;
      }
      // Join the signaling room before ICE gathering so early candidates
      // are not discarded ("no room") on the server.
      debugPrint(
        '[CALL][WS] send initiate callee_id=$peerUserId type=${kind == CallKind.video ? 'VIDEO' : 'VOICE'}',
      );
      _initiateSent = _wsSend({
        'action': 'initiate',
        'callee_id': peerUserId,
        'call_type': kind == CallKind.video ? 'VIDEO' : 'VOICE',
      });
      if (!_initiateSent) throw Exception('call signaling not connected');
      await _setupPeer(isInitiator: true, kind: kind);
      if (attempt != _callAttempt) return;
      // Do not overwrite a server error or already-accepted call with a fake
      // "Ringing…" status. Wait for server `call.ringing` to flip to Ringing,
      // or stay on "Calling…" until `call.ringing` arrives.
      if (state.phase == CallPhase.failed || state.error != null) {
        return;
      }
      if (_negotiationStartedAt == null && state.phase == CallPhase.connecting) {
        state = state.copyWith(
          phase: CallPhase.ringing,
          statusText: state.callId != null ? 'Ringing…' : 'Calling…',
        );
        _startRingTimeout();
      }
    } catch (e, st) {
      debugPrint('[CALL] start failed: $e\n$st');
      if (attempt != _callAttempt || !state.isLive) return;
      final message = _startFailureText(e);
      await hangup(reason: 'cancelled', silent: true);
      if (mounted && state.phase == CallPhase.idle) _showFailed(message);
    }
  }

  static String _startFailureText(Object e) {
    final text = e.toString();
    if (text.contains('Camera/mic unavailable')) {
      return 'Your microphone or camera is not available. '
          'Close other apps that use it and try again.';
    }
    return 'Could not connect the call. Check your internet and try again.';
  }

  /// FCM / CallKit woke the process — show the in-app incoming overlay.
  Future<void> presentIncomingFromPush({
    required String callId,
    String? peerId,
    String? peerName,
    CallKind kind = CallKind.voice,
    String? conversationId,
  }) async {
    if (state.isLive && state.callId == callId) return;
    if (state.isLive && state.phase != CallPhase.incoming) {
      debugPrint('[CALL] ignore push incoming while busy');
      return;
    }
    if (!await hasCallAccess()) {
      debugPrint('[CALL] ignore incoming push (no call access)');
      await IncomingCallKit.instance.end(callId);
      return;
    }
    _isInitiator = false;
    _callLogRecorded = false;
    state = state.copyWith(
      phase: CallPhase.incoming,
      callId: callId,
      conversationId: conversationId,
      peerId: peerId,
      peerName: peerName ?? 'Incoming',
      kind: kind,
      statusText:
          'Incoming ${kind == CallKind.video ? 'video' : 'voice'} call',
      clearError: true,
    );
    _startRingTimeout();
    unawaited(startListening());
  }

  /// User accepted from the native CallKit / full-screen notification.
  Future<void> acceptIncomingFromPush({
    required String callId,
    String? peerId,
    String? peerName,
    CallKind kind = CallKind.voice,
    String? conversationId,
  }) async {
    await presentIncomingFromPush(
      callId: callId,
      peerId: peerId,
      peerName: peerName,
      kind: kind,
      conversationId: conversationId,
    );
    await acceptIncoming();
  }

  /// Accept inbound call — must not wipe UI on partial failure (felt like a crash).
  Future<void> acceptIncoming() async {
    if (_acceptInFlight) return;
    final callId = state.callId;
    if (callId == null || callId.isEmpty) {
      _showFailed('This call is no longer available.');
      return;
    }
    if (!await hasCallAccess()) {
      _showFailed('SPYCE Premium is required to answer calls.');
      await hangup();
      return;
    }
    _cancelRingTimeout();
    _acceptInFlight = true;
    final kind = state.kind;

    final ok = await _permissions(kind);
    if (!ok) {
      _acceptInFlight = false;
      state = state.copyWith(
        phase: CallPhase.incoming,
        error: 'Microphone${kind == CallKind.video ? '/camera' : ''} permission denied',
      );
      return;
    }

    try {
      await ensureRenderers();
    } catch (e) {
      _acceptInFlight = false;
      state = state.copyWith(
        phase: CallPhase.incoming,
        error: 'Could not open the call. Please try again.',
      );
      return;
    }

    _isInitiator = false;
    _metricsSubmitted = false;
    _callStartedAt = DateTime.now();
    final defaultSpeaker = await _defaultSpeakerFor(kind);
    await _configureNativeAudio(preferSpeaker: defaultSpeaker);
    if (state.callId != callId || !_acceptInFlight) return;
    state = state.copyWith(
      phase: CallPhase.connecting,
      speakerOn: defaultSpeaker,
      statusText: 'Connecting…',
      clearError: true,
    );

    try {
      await _connectSignaling();
      if (state.callId != callId || !_acceptInFlight) return;
      _negotiationStartedAt = DateTime.now();
      _armConnectionTimeout(callId);
      // Accept first so the server adds this socket to call_<id> before ICE.
      _wsSend({'action': 'accept', 'call_id': callId});
      await _setupPeer(isInitiator: false, kind: kind);
      // Hung up / superseded while setting up — nothing left to do.
      if (_pc == null || !_peerReady || state.callId != callId) return;
      _flushLocalCandidates();
      state = state.copyWith(statusText: 'Connecting…');

      // Process offer that may have arrived early
      if (_pendingOffer != null) {
        final offer = _pendingOffer!;
        _pendingOffer = null;
        await _handleSignal(offer);
      }
    } catch (e, st) {
      debugPrint('[CALL] accept failed: $e\n$st');
      if (state.callId == callId) {
        final message = _startFailureText(e);
        // Tell the caller too, otherwise their phone keeps ringing.
        await hangup(reason: 'rejected', silent: true);
        // Stay on failed screen (not idle) so it does not look like a crash
        if (mounted && state.phase == CallPhase.idle) _showFailed(message);
      }
    } finally {
      _acceptInFlight = false;
    }
  }

  void rejectIncoming() {
    unawaited(hangup(reason: 'rejected', silent: true));
  }

  void _armConnectionTimeout(String id) {
    _connectionTimeout?.cancel();
    _connectionTimeout = Timer(const Duration(seconds: 35), () async {
      if (state.callId != id || state.phase != CallPhase.connecting ||
          _hasInboundMedia) {
        return;
      }
      await hangup(reason: 'connection_timeout', silent: true);
      if (mounted && state.phase == CallPhase.idle) {
        _showFailed('Call could not connect. Please try again.');
      }
    });
  }

  /// End call. Keeps signaling socket open for future incoming calls.
  Future<void> hangup({
    String reason = 'ended_by_user',
    bool silent = false,
    bool notifyPeer = true,
  }) async {
    final prevPhase = state.phase;
    final wasLiveCall =
        prevPhase == CallPhase.active ||
        prevPhase == CallPhase.ringing ||
        prevPhase == CallPhase.incoming ||
        prevPhase == CallPhase.connecting;
    final recordPeerId = state.peerId;
    final recordCallId = state.callId;
    final recordConversationId = state.conversationId;
    final recordKind = state.kind;
    final recordWasInitiator = _isInitiator;
    final recordWasConnected = _connectedAt != null || state.durationSec > 0;
    var recordDurationSec = state.durationSec;
    if (_connectedAt != null) {
      final elapsed = DateTime.now().difference(_connectedAt!).inSeconds;
      if (elapsed > recordDurationSec) recordDurationSec = elapsed;
      if (recordDurationSec <= 0) recordDurationSec = 1;
    }
    final shouldRecordLog =
        wasLiveCall &&
        !_callLogRecorded &&
        recordPeerId != null &&
        recordPeerId.isNotEmpty;
    if (shouldRecordLog) {
      _callLogRecorded = true;
    }

    _callAttempt++;
    _failedDismissTimer?.cancel();
    _turnTimer?.cancel();
    _durationTimer?.cancel();
    _mediaWatchdog?.cancel();
    _cancelRecovery();
    _cancelRingTimeout();
    // Uses the running connection, so take it before anything is reset.
    final metrics = _submitCallMetrics(reason);
    _negotiationStartedAt = null;
    _acceptInFlight = false;
    _pendingOffer = null;
    _pendingLocalCandidates.clear();

    final endingCallId = state.callId;
    _connectionTimeout?.cancel();
    if (notifyPeer && endingCallId != null) {
      if (!_wsSend({'action': 'end', 'call_id': endingCallId, 'reason': reason})) {
        _pendingEnds[endingCallId] = reason;
        unawaited(_endOnServer(endingCallId, reason));
      }
    } else if (notifyPeer &&
        recordWasInitiator &&
        _initiateSent &&
        wasLiveCall &&
        recordPeerId != null) {
      // Cancelled before the server gave us the call id.
      _abandonedCallees.add(recordPeerId);
    }
    _initiateSent = false;
    unawaited(IncomingCallKit.instance.end(endingCallId));
    // Reset UI immediately so hangup never feels stuck waiting on HTTP metrics.
    state = const CallUiState().copyWith(renderersReady: _renderersReady);
    _setupGeneration++; // stop a setup that is still running
    await _teardownMedia(after: metrics);
    // Keep call WS alive so next inbound ring works
    if (!silent) {
      debugPrint('[CALL] hangup reason=$reason');
    }
    if (shouldRecordLog) {
      unawaited(
        _recordCallHistory(
          peerId: recordPeerId,
          callId: recordCallId,
          conversationId: recordConversationId,
          kind: recordKind,
          wasInitiator: recordWasInitiator,
          wasConnected: recordWasConnected,
          durationSec: recordDurationSec,
          reason: reason,
        ),
      );
    }
  }

  /// End a call over HTTP when the call socket is not available.
  Future<void> _endOnServer(String callId, String reason) async {
    try {
      await _calls.endCall(callId, reason: reason);
      _pendingEnds.remove(callId);
    } catch (e) {
      debugPrint('[CALL] end over HTTP failed: $e');
    }
  }

  Future<void> _recordCallHistory({
    required String peerId,
    required String? callId,
    required String? conversationId,
    required CallKind kind,
    required bool wasInitiator,
    required bool wasConnected,
    required int durationSec,
    required String reason,
  }) async {
    try {
      final chat = _ref.read(chatRepositoryProvider);
      var convId = conversationId?.trim() ?? '';
      if (convId.isEmpty) {
        try {
          final convos = await chat.getConversations();
          for (final c in convos) {
            if (c.peerUserId == peerId && c.id.isNotEmpty) {
              convId = c.id;
              break;
            }
          }
        } catch (e) {
          debugPrint('[CALL] resolve conversation for call log failed: $e');
        }
      }
      if (convId.isEmpty) return;

      final myId = _ref.read(authControllerProvider).user?.id ?? '';
      final now = DateTime.now().toUtc();
      final effectiveCallId = (callId != null && callId.isNotEmpty)
          ? callId
          : 'call-${now.millisecondsSinceEpoch}';

      final String status;
      final int spokenSec;
      if (wasConnected && durationSec > 0) {
        status = 'completed';
        spokenSec = durationSec;
      } else {
        spokenSec = 0;
        if (reason == 'no_answer') {
          status = 'missed';
        } else if (reason == 'rejected') {
          status = 'declined';
        } else if (wasInitiator) {
          status = reason == 'remote_end' ? 'declined' : 'cancelled';
        } else {
          status = reason == 'ended_by_user' ? 'declined' : 'missed';
        }
      }

      final callLog = CallLogData(
        callId: effectiveCallId,
        kind: kind == CallKind.video ? 'video' : 'voice',
        status: status,
        durationSec: spokenSec,
        callerId: wasInitiator ? myId : peerId,
        endedAt: now,
      );

      final localId = 'local-call-$effectiveCallId';
      final localMsg = ChatMessage(
        id: localId,
        conversationId: convId,
        senderId: wasInitiator ? myId : peerId,
        text: callLog.summaryText,
        messageType: 'text',
        createdAt: now,
        isMe: wasInitiator,
        isSeen: true,
        localStatus: ChatSendStatus.sent,
        callLog: callLog,
      );

      // Save immediately to device storage so it appears right away and stays
      // in chat forever (exempt from the 48h vanish filter).
      await ChatLocalStore.instance.append(convId, localMsg);
      _ref.read(callLogRevisionProvider.notifier).state++;

      // Caller posts the canonical call-history message to the backend so both
      // peers receive one synced entry without duplicates.
      if (wasInitiator) {
        try {
          final sent = await chat.sendMessage(
            convId,
            callLog.summaryText,
            myId: myId.isEmpty ? null : myId,
            callLog: callLog,
          );
          final confirmed = sent.callLog != null
              ? sent
              : sent.copyWith(callLog: callLog);
          await ChatLocalStore.instance.append(convId, confirmed);
          _ref.read(callLogRevisionProvider.notifier).state++;
        } catch (e) {
          debugPrint('[CALL] sync call history to server failed: $e');
        }
      }
    } catch (e) {
      debugPrint('[CALL] recordCallHistory failed: $e');
    }
  }

  void dismissFailed() {
    _failedDismissTimer?.cancel();
    state = const CallUiState().copyWith(renderersReady: _renderersReady);
  }

  void _cancelRingTimeout() {
    _ringTimer?.cancel();
    _ringTimer = null;
  }

  /// Auto hang-up if peer never answers within 1.5 minutes.
  void _startRingTimeout({Duration? duration}) {
    _cancelRingTimeout();
    final d = duration ?? ringTimeout;
    _ringTimer = Timer(d, () {
      _ringTimer = null;
      if (state.phase != CallPhase.ringing &&
          state.phase != CallPhase.incoming) {
        return;
      }
      final wasIncoming = state.phase == CallPhase.incoming;
      debugPrint('[CALL] ring timeout (1.5 min) — no answer');
      unawaited(() async {
        await hangup(reason: 'no_answer', silent: true);
        _showFailed(
          wasIncoming ? 'Missed call' : 'No answer',
        );
      }());
    });
  }

  void _showFailed(String message) {
    state = state.copyWith(
      phase: CallPhase.failed,
      error: message,
      statusText: 'Call failed',
    );
    // Auto-dismiss failed UI after a few seconds (user can still read error)
    _failedDismissTimer?.cancel();
    _failedDismissTimer = Timer(const Duration(seconds: 5), () {
      if (state.phase == CallPhase.failed) {
        state = const CallUiState().copyWith(renderersReady: _renderersReady);
      }
    });
  }

  Future<void> toggleMute() async {
    final next = !state.muted;
    _localStream?.getAudioTracks().forEach((t) => t.enabled = !next);
    state = state.copyWith(muted: next);
  }

  Future<void> toggleCamera() async {
    final next = !state.cameraOn;
    _localStream?.getVideoTracks().forEach((t) => t.enabled = next);
    state = state.copyWith(cameraOn: next);
  }

  Future<void> toggleSpeaker() async {
    final next = !state.speakerOn;
    try {
      await Helper.setSpeakerphoneOn(next);
    } catch (e) {
      debugPrint('[CALL] setSpeakerphoneOn failed: $e');
    }
    state = state.copyWith(speakerOn: next);
  }

  void toggleDiagnostics() {
    state = state.copyWith(showDiagnostics: !state.showDiagnostics);
  }

  // ── Signaling ──────────────────────────────────────────────

  Future<void> _connectSignaling({bool forceReconnect = false}) {
    if (!forceReconnect && _ws != null) return Future<void>.value();
    final inFlight = _connectingFuture;
    if (inFlight != null && !forceReconnect) return inFlight;

    final future = _doConnectSignaling(forceReconnect: forceReconnect);
    _connectingFuture = future;
    return future.whenComplete(() {
      if (identical(_connectingFuture, future)) {
        _connectingFuture = null;
      }
    });
  }

  Future<void> _doConnectSignaling({required bool forceReconnect}) async {
    final gen = ++_wsConnectGen;
    if (forceReconnect) {
      await _closeSignalingSocket();
    } else if (_ws != null) {
      return;
    }

    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    final ticket = await _auth.getWsTicket();
    if (gen != _wsConnectGen) return;
    if (ticket == null || ticket.isEmpty) {
      throw Exception('Could not get WS ticket for calls');
    }
    final url = Env.callWs(ticket);
    // Use native RFC 6455 WebSocket pingInterval on mobile so proxies/NAT
    // keep the signaling socket alive and half-open dead sockets close fast
    // without sending non-standard JSON actions to Django Channels.
    final WebSocketChannel channel = kIsWeb
        ? WebSocketChannel.connect(Uri.parse(url))
        : IOWebSocketChannel.connect(
            Uri.parse(url),
            pingInterval: const Duration(seconds: 20),
          );
    try {
      await channel.ready.timeout(
        const Duration(seconds: 12),
        onTimeout: () => throw Exception('Call signaling connection timeout'),
      );
    } catch (_) {
      try {
        await channel.sink.close();
      } catch (_) {}
      rethrow;
    }

    // If a newer connect/stop superseded this attempt while awaiting `ready`,
    // immediately close this stale channel instead of leaking it.
    if (gen != _wsConnectGen || (!_listening && !state.isLive)) {
      try {
        await channel.sink.close();
      } catch (_) {}
      return;
    }

    // Only mark socket active AFTER channel.ready completes so failed connects
    // never leave a poisoned non-null `_ws` blocking future reconnects.
    await _closeSignalingSocket();
    if (gen != _wsConnectGen) {
      try {
        await channel.sink.close();
      } catch (_) {}
      return;
    }
    _ws = channel;
    _lastWsReceivedAt = DateTime.now();
    _reconnectAttempts = 0;
    _listeningUserId = _ref.read(authControllerProvider).user?.id;
    debugPrint('[CALL][WS] connected (uid=$_listeningUserId)');

    _wsSub = channel.stream.listen(
      handleSignalingMessage,
      onError: (e) {
        debugPrint('[CALL][WS] error $e');
        if (identical(_ws, channel)) {
          _ws = null;
          _wsSub = null;
          _heartbeat?.cancel();
          _heartbeat = null;
        }
        _scheduleReconnect();
      },
      onDone: () {
        debugPrint('[CALL][WS] closed (code=${channel.closeCode})');
        if (identical(_ws, channel)) {
          _ws = null;
          _wsSub = null;
          _heartbeat?.cancel();
          _heartbeat = null;
        }
        if (_listening && state.isLive && state.phase != CallPhase.active) {
          state = state.copyWith(
            statusText: 'Reconnecting…',
          );
        }
        _scheduleReconnect();
      },
      cancelOnError: false,
    );

    for (final entry in _pendingEnds.entries.toList()) {
      if (_wsSend({'action': 'end', 'call_id': entry.key, 'reason': entry.value})) {
        _pendingEnds.remove(entry.key);
      }
    }
    final id = state.callId;
    if (id != null && state.isLive &&
        (_isInitiator || _negotiationStartedAt != null)) {
      // If the socket dropped during acceptance the server may never have
      // received it. The callee can safely repeat accept on the new socket.
      final retryAccept = !_isInitiator && state.phase == CallPhase.connecting;
      _wsSend({'action': retryAccept ? 'accept' : 'reconnect_sync', 'call_id': id});
    }

    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_ws == null) return;
      if (state.phase == CallPhase.active) {
        _wsSend({
          'action': 'heartbeat',
          'ts': DateTime.now().millisecondsSinceEpoch,
        });
      }
    });
  }

  bool _wsSend(Map<String, dynamic> msg) {
    final ws = _ws;
    if (ws == null) {
      debugPrint('[CALL][WS] send dropped (socket not connected): ${msg['action']}');
      _scheduleReconnect();
      return false;
    }
    try {
      ws.sink.add(jsonEncode(msg));
      return true;
    } catch (e) {
      debugPrint('[CALL][WS] send failed: $e');
      if (identical(_ws, ws)) {
        unawaited(_closeSignalingSocket().then((_) => _scheduleReconnect()));
      }
      return false;
    }
  }

  @visibleForTesting
  void handleSignalingMessage(dynamic raw) {
    _lastWsReceivedAt = DateTime.now();
    try {
      final data = jsonDecode(raw as String) as Map<String, dynamic>;
      // call.signal is unwrapped by server to {action, sdp, ...}
      final rawType =
          data['type']?.toString() ??
          data['event']?.toString() ??
          data['action']?.toString() ??
          '';
      final type = rawType.trim().toLowerCase();
      if (type == 'pong' || type == 'heartbeat_ack' || type == 'ping') {
        return;
      }
      final nested = data['data'] is Map
          ? Map<String, dynamic>.from(data['data'] as Map)
          : (data['payload'] is Map
                ? Map<String, dynamic>.from(data['payload'] as Map)
                : null);
      String? pickStr(List<String> keys) {
        for (final k in keys) {
          final v = data[k] ?? nested?[k];
          if (v != null && v.toString().trim().isNotEmpty) {
            return v.toString().trim();
          }
        }
        return null;
      }

      debugPrint(
        '[CALL][WS] recv type=$type call_id=${pickStr(['call_id', 'call_session_id', 'session_id'])} raw=${type == 'call.signal' || type == 'ice' || type == 'offer' || type == 'answer' ? '<signal>' : raw}',
      );

      switch (type) {
        case 'call.ringing':
          final ringCallId = pickStr(['call_id', 'call_session_id', 'session_id']);
          final ringCallee = pickStr(['callee_id']);
          if (ringCallId != null &&
              ringCallee != null &&
              ringCallId != state.callId &&
              _abandonedCallees.remove(ringCallee)) {
            unawaited(_endOnServer(ringCallId, 'cancelled'));
            return;
          }
          if (!state.isLive || !_isInitiator) return;
          if (_negotiationStartedAt == null) {
            state = state.copyWith(
              callId: ringCallId ?? state.callId,
              phase: CallPhase.ringing,
              statusText: 'Ringing…',
            );
            final ringSec = int.tryParse(
              pickStr(['ring_timeout_seconds']) ?? '',
            );
            _startRingTimeout(
              duration: ringSec != null
                  ? Duration(seconds: ringSec)
                  : ringTimeout,
            );
          } else {
            state = state.copyWith(
              callId: ringCallId ?? state.callId,
            );
          }
          _flushLocalCandidates();
        case 'call.incoming':
        case 'incoming_call':
        case 'call_incoming':
        case 'call_invite':
          final ct = (pickStr(['call_type', 'kind']) ?? 'VOICE').toUpperCase();
          final inCallId = pickStr(['call_id', 'call_session_id', 'session_id']);
          final inCallerId = pickStr(['caller_id', 'from_user_id', 'sender_id']);
          final inCallerName = pickStr([
            'caller_name',
            'caller_username',
            'sender_name',
            'name',
            'username',
          ]);
          final inConvId = pickStr(['conversation_id', 'conversation']);
          // Don't interrupt an active call with a second ring
          if (state.isLive && state.phase != CallPhase.incoming) {
            debugPrint('[CALL] ignore incoming while busy');
            return;
          }
          // Only SPYCE Premium subscribers and female users can receive calls.
          if (!_ref.read(subscriptionAccessProvider).canMakeCalls &&
              _isFemaleUser == false) {
            debugPrint('[CALL] ignore WS incoming (no call access)');
            unawaited(IncomingCallKit.instance.end(inCallId));
            return;
          }
          _isInitiator = false;
          _callLogRecorded = false;
          state = state.copyWith(
            phase: CallPhase.incoming,
            callId: inCallId,
            conversationId: inConvId,
            peerId: inCallerId,
            peerName: (inCallerName != null && inCallerName.isNotEmpty)
                ? inCallerName
                : 'Incoming',
            kind: ct.contains('VIDEO') ? CallKind.video : CallKind.voice,
            statusText:
                'Incoming ${ct.contains('VIDEO') ? 'video' : 'voice'} call',
            clearError: true,
          );
          final inRingSec = int.tryParse(
            pickStr(['ring_timeout_seconds']) ?? '',
          );
          _startRingTimeout(
            duration: inRingSec != null
                ? Duration(seconds: inRingSec)
                : ringTimeout,
          );
          // If the app is backgrounded/inactive when WS delivers the ring,
          // also raise the native CallKit/full-screen incoming notification.
          final lifecycle = WidgetsBinding.instance.lifecycleState;
          if (!kIsWeb &&
              lifecycle != AppLifecycleState.resumed &&
              inCallId != null &&
              inCallId.isNotEmpty) {
            unawaited(
              IncomingCallKit.instance.showIncoming(
                PushPayload(
                  type: 'INCOMING_CALL',
                  callId: inCallId,
                  callerId: inCallerId,
                  callerName: inCallerName,
                  callType: ct,
                  conversationId: inConvId,
                ),
              ),
            );
          }
          // Socket should already be open via startListening
          unawaited(_connectSignaling().catchError((e) {
            debugPrint('[CALL] ensure socket on incoming: $e');
          }));
        case 'call.accepted':
          final acceptedId = data['call_id']?.toString() ?? state.callId;
          if (!state.isLive || acceptedId == null ||
              (state.callId != null && acceptedId != state.callId) ||
              state.phase == CallPhase.active) {
            return;
          }
          _cancelRingTimeout();
          _negotiationStartedAt ??= DateTime.now();
          if (_connectionTimeout?.isActive != true) {
            _armConnectionTimeout(acceptedId);
          }
          if (data['glare_merged'] == true) {
            final serverCallerId = data['caller_id']?.toString();
            final myId = _ref.read(authControllerProvider).user?.id;
            if (serverCallerId != null && myId != null) {
              _isInitiator = serverCallerId == myId;
            }
          }
          state = state.copyWith(
            callId: data['call_id']?.toString() ?? state.callId,
            phase: CallPhase.connecting,
            statusText: 'Connecting…',
          );
          _flushLocalCandidates();
          if (_peerReady) {
            _startTurnTimer();
          }
          if (_isInitiator && _peerReady && (!_offerSent || data['resumed'] == true)) {
            unawaited(_createOffer(iceRestart: _offerSent));
          }
        case 'call.connected':
          if (_hasInboundMedia) {
            _onMediaActive();
          } else {
            state = state.copyWith(
              statusText: 'Connecting…',
            );
          }
        case 'call.ended':
          // Only end if this is our current call
          final endedId = data['call_id']?.toString();
          if (state.isLive && (endedId == null || endedId == state.callId)) {
            final reason = data['reason']?.toString() ?? 'remote_end';
            final wasIncoming = state.phase == CallPhase.incoming;
            final wasRinging = state.phase == CallPhase.ringing;
            unawaited(() async {
              await hangup(reason: reason, silent: true, notifyPeer: false);
              final notice = _endedNotice(
                reason,
                wasIncoming: wasIncoming,
                wasRinging: wasRinging,
              );
              if (notice != null && mounted && state.phase == CallPhase.idle) {
                _showFailed(notice);
              }
            }());
          }
        case 'call.signal':
          // Full wrapper (if not unwrapped)
          final inner = data['data'];
          if (inner is Map) {
            _enqueueSignal(Map<String, dynamic>.from(inner));
          } else {
            _enqueueSignal(data);
          }
        case 'error':
          final msg = data['message']?.toString() ?? 'Call error';
          debugPrint('[CALL] server error (phase=${state.phase}): $msg');
          // Ignore idle keepalive/unknown-action errors when no call is active.
          if (state.phase == CallPhase.idle) {
            _abandonedCallees.clear();
            return;
          }
          // If the server rejected an outgoing call (e.g. quota, subscription,
          // peer unavailable), stop ringing and surface the exact reason.
          if (_isInitiator &&
              (state.phase == CallPhase.connecting ||
                  state.phase == CallPhase.ringing)) {
            _initiateSent = false; // nothing is ringing on the server
            unawaited(() async {
              await hangup(reason: 'cancelled', silent: true);
              if (mounted && state.phase == CallPhase.idle) _showFailed(msg);
            }());
          } else if (state.phase == CallPhase.incoming) {
            state = state.copyWith(error: msg, statusText: msg);
          } else if (state.phase == CallPhase.active) {
            state = state.copyWith(error: msg);
          } else {
            _showFailed(msg);
          }
        case 'ice_restart_approved':
          if (_isInitiator && _peerReady) {
            unawaited(_createOffer(iceRestart: true));
          }
        case 'ice_restart_pending':
          // The other phone lost its connection and asks the caller, who
          // makes the offers, for a fresh one.
          debugPrint('[CALL][ICE] restart pending votes=${data['restart_votes']}');
          if (_isInitiator && _peerReady) {
            unawaited(_recoverConnection(force: true));
          }
        case 'signaling_rejected':
          debugPrint('[CALL] signaling rejected ${data['reason']}');
        case 'offer':
        case 'answer':
        case 'ice_candidate':
          _enqueueSignal(data);
        default:
          final action = data['action']?.toString();
          if (action == 'offer' ||
              action == 'answer' ||
              action == 'ice_candidate') {
            _enqueueSignal(data);
          }
      }
    } catch (e, st) {
      debugPrint('[CALL][WS] parse error $e\n$st');
    }
  }

  void _enqueueSignal(Map<String, dynamic> data) {
    _signalChain = _signalChain.then((_) => _handleSignal(data));
  }

  Future<void> _handleSignal(Map<String, dynamic> data) async {
    if (!state.isLive ||
        (data['call_id'] != null && data['call_id'].toString() != state.callId)) {
      return;
    }
    try {
      final action =
          data['action']?.toString() ?? data['signal_type']?.toString();
      final payload = data['payload'] is Map
          ? Map<String, dynamic>.from(data['payload'] as Map)
          : data;

      final isOffer = action == 'offer' ||
          (payload['type']?.toString() == 'offer' && payload['sdp'] != null);
      final isAnswer = action == 'answer' ||
          (payload['type']?.toString() == 'answer' && payload['sdp'] != null);
      final isIce = action == 'ice_candidate' ||
          payload['candidate'] != null ||
          data['candidate'] != null;

      if (isOffer) {
        // Callee may get offer before accept finishes peer setup
        if (_pc == null || !_peerReady) {
          debugPrint('[CALL] queue offer until peer ready');
          _pendingOffer = data;
          return;
        }
        final sdp = (payload['sdp'] ?? data['sdp'])?.toString();
        if (sdp == null || sdp.isEmpty) return;
        final isIceRestart = data['ice_restart'] == true ||
            payload['ice_restart'] == true;
        debugPrint('[CALL] apply remote offer ice_restart=$isIceRestart');

        if (isIceRestart && !_turnEscalated) {
          debugPrint('[CALL][ICE] ICE restart offer received — escalating callee to TURN');
          _turnEscalated = true;
          try {
            final full = await _calls.getIceServers(stunOnly: false);
            final servers = _normalizeIceServers(full.iceServers, stunOnly: false);
            final pcNow = _pc;
            if (pcNow == null) return; // call ended while fetching TURN
            await pcNow.setConfiguration({
              'iceServers': servers,
              'iceTransportPolicy': 'all',
              'sdpSemantics': 'unified-plan',
              'bundlePolicy': 'max-bundle',
              'rtcpMuxPolicy': 'require',
            });
          } catch (e) {
            debugPrint('[CALL][ICE] Callee failed to apply TURN configuration: $e');
          }
        }

        final pc = _pc;
        if (pc == null) return; // call ended during async work above
        await pc.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
        await _flushCandidates();
        if (!identical(_pc, pc)) return;
        final answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
        _flushLocalCandidates();
        _wsSend({
          'action': 'answer',
          'call_id': state.callId,
          'sdp': answer.sdp,
          'type': 'answer',
        });
        state = state.copyWith(
          diagnostics: state.diagnostics.copyWith(lastSignal: 'answer-sent'),
        );
      } else if (isAnswer) {
        if (_pc == null) return;
        final sdp = (payload['sdp'] ?? data['sdp'])?.toString();
        if (sdp == null || sdp.isEmpty) return;
        final sigState = await _pc!.getSignalingState();
        if (sigState != RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
          debugPrint('[CALL] ignore stale/duplicate remote answer in state=$sigState');
          return;
        }
        debugPrint('[CALL] apply remote answer');
        await _pc!.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
        await _flushCandidates();
        state = state.copyWith(
          diagnostics: state.diagnostics.copyWith(lastSignal: 'answer-applied'),
        );
      } else if (isIce) {
        final candidate = _parseRemoteIceCandidate(payload, data);
        if (candidate == null) return;
        _remoteCandidateCount += 1;
        _recordCandidateType(_remoteCandidateTypes, candidate.candidate);
        state = state.copyWith(
          diagnostics: state.diagnostics.copyWith(
            remoteCandidates: _remoteCandidateCount,
            lastSignal: 'ice-in',
          ),
        );
        if (_pc == null) {
          _pendingRemoteCandidates.add(candidate);
          return;
        }
        final remote = await _pc!.getRemoteDescription();
        if (remote == null) {
          _pendingRemoteCandidates.add(candidate);
        } else {
          await _pc!.addCandidate(candidate);
        }
      }
    } catch (e, st) {
      debugPrint('[CALL] signal handling error: $e\n$st');
      // Do not hangup — recoverable ICE glitches should not kill the UI
    }
  }

  RTCIceCandidate? _parseRemoteIceCandidate(
    Map<String, dynamic> payload,
    Map<String, dynamic> data,
  ) {
    final raw = payload['candidate'] ?? data['candidate'];
    if (raw == null) return null;
    String? cand;
    String? mid;
    dynamic mline;
    if (raw is Map) {
      final map = Map<String, dynamic>.from(raw);
      cand = map['candidate']?.toString();
      mid = (map['sdpMid'] ?? payload['sdpMid'] ?? data['sdpMid'])?.toString();
      mline = map['sdpMLineIndex'] ?? payload['sdpMLineIndex'] ?? data['sdpMLineIndex'];
    } else {
      cand = raw.toString();
      mid = (payload['sdpMid'] ?? data['sdpMid'])?.toString();
      mline = payload['sdpMLineIndex'] ?? data['sdpMLineIndex'];
    }
    if (cand == null || cand.isEmpty || cand == 'null') return null;
    return RTCIceCandidate(
      cand,
      mid,
      mline is int ? mline : int.tryParse('$mline'),
    );
  }

  Future<void> _flushCandidates() async {
    if (_pc == null) return;
    for (final c in List<RTCIceCandidate>.from(_pendingRemoteCandidates)) {
      try {
        await _pc!.addCandidate(c);
      } catch (e) {
        debugPrint('[CALL] addCandidate failed: $e');
      }
    }
    _pendingRemoteCandidates.clear();
  }

  // ── WebRTC peer (hybrid P2P-first) ─────────────────────────

  Future<void> _setupPeer({
    required bool isInitiator,
    required CallKind kind,
  }) async {
    // Tear down previous PC/stream if any (prevents double getUserMedia crash)
    await _teardownMedia(keepRenderers: true);

    final generation = ++_setupGeneration;
    _turnEscalated = false;
    _mediaConnectedSent = false;
    _hasInboundMedia = false;
    _connectedAt = null;
    _iceConnectedAt = null;
    _peerReady = false;
    _offerSent = false;
    // The callee sends `accept` before awaiting _setupPeer, so the caller's
    // SDP offer can arrive (and be buffered in _pendingOffer) while we are
    // still in here. Keep it; acceptIncoming() applies it once the peer is
    // ready. Stale offers from earlier calls are cleared by hangup().
    if (isInitiator) _pendingOffer = null;
    _pendingLocalCandidates.clear();
    _localCandidateCount = 0;
    _remoteCandidateCount = 0;
    _localCandidateTypes.clear();
    _remoteCandidateTypes.clear();
    _iceRestartCount = 0;
    _networkProfileSent = false;
    _creatingOffer = false;

    IceConfig ice;
    try {
      // Load both STUN and TURN up front so long-distance / carrier-NAT calls
      // can relay immediately in the initial offer/answer without relying on a
      // mid-call setConfiguration + ICE restart race. WebRTC's ICE agent with
      // iceTransportPolicy='all' still prefers P2P (host/srflx) automatically.
      ice = await _calls.getIceServers(stunOnly: false);
      final hasTurn = _hasTurnServer(ice.iceServers);
      _turnEscalated = hasTurn;
      _delayedTurnMs = hasTurn ? 0 : ice.delayedTurnMs;
      debugPrint(
        '[CALL][ICE] initial getIceServers(stunOnly=false) '
        'servers=${ice.iceServers.length} hasTurn=$hasTurn',
      );
    } catch (_) {
      try {
        ice = await _calls.getIceServers(stunOnly: true);
        _delayedTurnMs = ice.delayedTurnMs;
      } catch (_) {
        ice = IceConfig(
          iceServers: [
            {
              'urls': [
                'stun:stun.l.google.com:19302',
                'stun:stun1.l.google.com:19302',
              ]
            },
          ],
        );
        _delayedTurnMs = 3500;
      }
    }

    if (generation != _setupGeneration) return;

    final config = <String, dynamic>{
      'iceServers':
          _normalizeIceServers(ice.iceServers, stunOnly: !_turnEscalated),
      'iceTransportPolicy':
          ice.iceTransportPolicy == 'relay' ? 'relay' : 'all',
      'iceCandidatePoolSize': ice.iceCandidatePoolSize.clamp(0, 8),
      'sdpSemantics': 'unified-plan',
      'bundlePolicy': 'max-bundle',
      'rtcpMuxPolicy': 'require',
    };

    debugPrint(
      '[CALL][ICE] hybrid PC p2pFirst=${ice.p2pFirst} delayedTurn=${_delayedTurnMs}ms '
      'turnNow=$_turnEscalated servers=${(config['iceServers'] as List).length}',
    );

    final pc = await createPeerConnection(config);
    if (generation != _setupGeneration) {
      // Hung up (or a newer setup started) while creating the PC.
      try {
        await pc.close();
      } catch (_) {}
      try {
        await pc.dispose();
      } catch (_) {}
      return;
    }
    _pc = pc;

    _pc!.onIceCandidate = (RTCIceCandidate c) {
      if (c.candidate == null || c.candidate!.isEmpty) return;
      _localCandidateCount += 1;
      _recordCandidateType(_localCandidateTypes, c.candidate);
      _sendLocalIceCandidate(c);
      state = state.copyWith(
        diagnostics: state.diagnostics.copyWith(
          localCandidates: _localCandidateCount,
        ),
      );
    };

    _pc!.onIceGatheringState = (RTCIceGatheringState s) {
      final name = s.toString().split('.').last;
      debugPrint('[CALL][ICE] gathering=$name');
      state = state.copyWith(
        diagnostics: state.diagnostics.copyWith(gatheringState: name),
      );
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete) {
        unawaited(_maybeSubmitNetworkProfile());
      }
    };

    _pc!.onIceConnectionState = (RTCIceConnectionState s) {
      final name = _iceStateName(s);
      debugPrint('[CALL][ICE] state=$name');
      _reportIceState(name);
      state = state.copyWith(
        diagnostics: state.diagnostics.copyWith(iceState: name),
      );
      if (s == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          s == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        _iceConnectedAt ??= DateTime.now();
        _cancelRecovery();
        state = state.copyWith(
          statusText: _hasInboundMedia
              ? 'Connected'
              : 'Connecting…',
        );
        unawaited(_refreshSelectedPair());
      } else if (s == RTCIceConnectionState.RTCIceConnectionStateFailed ||
          s == RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
        if (!_hasInboundMedia) {
          unawaited(_escalateToTurn());
        } else {
          _connectionLost(
            now: s == RTCIceConnectionState.RTCIceConnectionStateFailed,
          );
        }
      }
    };

    _pc!.onConnectionState = (RTCPeerConnectionState s) {
      final name = s.toString().split('.').last;
      debugPrint('[CALL][PC] connection=$name');
      state = state.copyWith(
        diagnostics: state.diagnostics.copyWith(connectionState: name),
      );
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed &&
          !_hasInboundMedia) {
        unawaited(_escalateToTurn());
      }
    };

    _pc!.onTrack = (RTCTrackEvent e) {
      unawaited(_attachRemoteTrack(e));
    };

    // Local media with progressive fallback (prevents native crash on some devices)
    final stream = await _acquireLocalMedia(kind);
    if (generation != _setupGeneration) {
      // Hung up during getUserMedia: release camera/mic immediately.
      for (final t in stream.getTracks()) {
        try {
          await t.stop();
        } catch (_) {}
      }
      try {
        await stream.dispose();
      } catch (_) {}
      return;
    }
    _localStream = stream;
    try {
      localRenderer.srcObject = _localStream;
    } catch (e) {
      debugPrint('[CALL] localRenderer attach failed: $e');
    }
    for (final track in _localStream!.getTracks()) {
      track.enabled = true;
      await _pc!.addTrack(track, _localStream!);
    }
    try {
      await Helper.setSpeakerphoneOn(state.speakerOn);
    } catch (e) {
      debugPrint('[CALL] setSpeakerphoneOn failed: $e');
    }

    _peerReady = true;
    _startMediaWatchdog();

    // Only start the delayed TURN fallback timer once negotiation has begun
    // (callee immediately on accept; caller after receiving call.accepted).
    if (!isInitiator || _negotiationStartedAt != null) {
      _startTurnTimer();
    }
    // If call.accepted arrived while peer/camera/ICE setup was still running,
    // send the offer now instead of staying stuck on "Connecting…".
    if (isInitiator && _negotiationStartedAt != null && !_offerSent) {
      unawaited(_createOffer());
    }
  }

  void _startTurnTimer() {
    _turnTimer?.cancel();
    if (_turnEscalated || _delayedTurnMs <= 0) return;
    _turnTimer = Timer(Duration(milliseconds: _delayedTurnMs), () {
      if (_hasInboundMedia) {
        debugPrint('[CALL][ICE] media already flowing — skip TURN');
        return;
      }
      if (state.phase == CallPhase.ringing ||
          state.phase == CallPhase.incoming) {
        return;
      }
      unawaited(_escalateToTurn());
    });
  }

  Future<void> _attachRemoteTrack(RTCTrackEvent e) async {
    try {
      e.track.enabled = true;
      if (e.streams.isNotEmpty) {
        _remoteStream = e.streams.first;
      } else {
        _remoteStream ??= await createLocalMediaStream('remote');
        final exists =
            _remoteStream!.getTracks().any((t) => t.id == e.track.id);
        if (!exists) {
          await _remoteStream!.addTrack(e.track);
        }
      }
      remoteRenderer.srcObject = _remoteStream;
      try {
        await Helper.setSpeakerphoneOn(state.speakerOn);
      } catch (_) {}
      debugPrint(
        '[CALL] remote ${e.track.kind} track attached '
        'streams=${e.streams.length} total=${_remoteStream!.getTracks().length}',
      );
    } catch (err) {
      debugPrint('[CALL] onTrack error: $err');
    }
  }

  Future<MediaStream> _acquireLocalMedia(CallKind kind) async {
    final attempts = <Map<String, dynamic>>[
      {
        'audio': true,
        'video': kind == CallKind.video
            ? {
                'facingMode': 'user',
                'width': 640,
                'height': 480,
              }
            : false,
      },
      {
        'audio': true,
        'video': kind == CallKind.video ? true : false,
      },
      {
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
        },
        'video': false,
      },
    ];

    Object? lastErr;
    for (final constraints in attempts) {
      try {
        final stream =
            await navigator.mediaDevices.getUserMedia(constraints);
        // If video call but we fell back to audio-only, mark camera off
        if (kind == CallKind.video && stream.getVideoTracks().isEmpty) {
          state = state.copyWith(
            cameraOn: false,
            statusText: 'Camera unavailable — audio only',
          );
        }
        return stream;
      } catch (e) {
        lastErr = e;
        debugPrint('[CALL] getUserMedia failed ($constraints): $e');
      }
    }
    throw Exception('Camera/mic unavailable: $lastErr');
  }

  // ── Recovery when the network changes during a call ────────

  /// The media path broke in a running call (e.g. Wi-Fi → mobile data).
  void _connectionLost({required bool now}) {
    if (state.phase != CallPhase.active) return;
    state = state.copyWith(statusText: 'Reconnecting…');
    _recoveryGiveUp ??= Timer(const Duration(seconds: 30), () {
      _recoveryGiveUp = null;
      if (state.phase != CallPhase.active) return;
      unawaited(() async {
        await hangup(reason: 'connection_lost', silent: true);
        if (mounted && state.phase == CallPhase.idle) {
          _showFailed('The connection was lost.');
        }
      }());
    });
    if (now) {
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
      unawaited(_recoverConnection());
    } else {
      // "Disconnected" often heals by itself within a moment.
      _recoveryTimer ??= Timer(const Duration(seconds: 3), () {
        _recoveryTimer = null;
        unawaited(_recoverConnection());
      });
    }
  }

  void _cancelRecovery() {
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _recoveryGiveUp?.cancel();
    _recoveryGiveUp = null;
  }

  Future<void> _recoverConnection({bool force = false}) async {
    final callId = state.callId;
    if (callId == null || _pc == null) return;
    if (!force && _recoveryGiveUp == null) return; // healed meanwhile
    try {
      // The socket used the old network as well; a half-open one would
      // swallow the new offer.
      if (!force) await _connectSignaling(forceReconnect: true);
      if (state.callId != callId || !state.isLive) return;
      await _escalateToTurn(recover: true);
    } catch (e) {
      debugPrint('[CALL][ICE] recovery failed: $e');
    }
    if (!force && _recoveryGiveUp != null && state.callId == callId) {
      _recoveryTimer?.cancel();
      _recoveryTimer = Timer(const Duration(seconds: 6), () {
        _recoveryTimer = null;
        unawaited(_recoverConnection());
      });
    }
  }

  static String? _endedNotice(
    String reason, {
    required bool wasIncoming,
    required bool wasRinging,
  }) {
    if (reason == 'no_answer') {
      if (wasIncoming) return 'Missed call';
      if (wasRinging) return 'No answer';
    }
    if (reason == 'rejected' && wasRinging) return 'Call declined';
    if (reason == 'quota_exhausted') {
      return 'The call ended because the call time ran out.';
    }
    return null;
  }

  Future<void> _escalateToTurn({bool recover = false}) async {
    if (_pc == null) return;
    if (_hasInboundMedia && !recover) return;
    if (state.phase == CallPhase.ringing || state.phase == CallPhase.incoming) {
      return;
    }
    if (_turnEscalated) {
      if (_isInitiator) {
        _iceRestartCount += 1;
        await _createOffer(iceRestart: true);
      } else {
        _wsSend({
          'action': 'ice_restart_request',
          'call_id': state.callId,
        });
      }
      return;
    }
    _turnEscalated = true;
    if (!recover) {
      state = state.copyWith(statusText: 'Connecting…', isP2p: false);
    }
    debugPrint('[CALL][ICE] Escalating to TURN (no inbound media yet)');

    try {
      final full = await _calls.getIceServers(stunOnly: false);
      final servers = _normalizeIceServers(full.iceServers, stunOnly: false);
      final pc = _pc;
      if (pc == null) return; // call ended while fetching TURN credentials
      await pc.setConfiguration({
        'iceServers': servers,
        'iceTransportPolicy': 'all',
        'sdpSemantics': 'unified-plan',
        'bundlePolicy': 'max-bundle',
        'rtcpMuxPolicy': 'require',
      });
      // Let both peers apply TURN before the restart offer is sent.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (_pc == null) return;
      _iceRestartCount += 1;
      if (_isInitiator) {
        await _createOffer(iceRestart: true);
      } else {
        _wsSend({
          'action': 'ice_restart_request',
          'call_id': state.callId,
        });
      }
    } catch (e) {
      debugPrint('[CALL][ICE] TURN escalate failed: $e');
    }
  }

  Future<void> _createOffer({bool iceRestart = false}) async {
    final pc = _pc;
    if (pc == null || _creatingOffer) return;
    _creatingOffer = true;
    try {
      if (!iceRestart) {
        final sigState = await pc.getSignalingState();
        if (sigState != RTCSignalingState.RTCSignalingStateStable) {
          debugPrint('[CALL] skip duplicate offer in state=$sigState');
          return;
        }
      }
      final offer = await pc.createOffer(
        iceRestart ? {'iceRestart': true} : <String, dynamic>{},
      );
      await pc.setLocalDescription(offer);
      if (!identical(pc, _pc) || !state.isLive) return;
      // A local offer exists even if the socket drops during this send.
      // The resumed caller must restart ICE from have-local-offer.
      _offerSent = true;
      _wsSend({
        'action': 'offer',
        'call_id': state.callId,
        'sdp': offer.sdp,
        'type': 'offer',
        if (iceRestart) 'ice_restart': true,
      });
    } catch (e, st) {
      debugPrint('[CALL] createOffer failed: $e\n$st');
    } finally {
      _creatingOffer = false;
    }
  }

  Future<void> _refreshSelectedPair() async {
    final snap = await _readRtcStats();
    final relay = snap.localType == 'relay' || snap.remoteType == 'relay';
    state = state.copyWith(
      isP2p: !relay,
      diagnostics: state.diagnostics.copyWith(
        inboundAudioBytes: snap.audioBytes,
        inboundVideoBytes: snap.videoBytes,
        selectedLocalType: snap.localType,
        selectedRemoteType: snap.remoteType,
      ),
    );
  }

  void _sendMediaConnected() {
    if (_mediaConnectedSent || state.callId == null) return;
    if (!_hasInboundMedia) return;
    _mediaConnectedSent = true;
    _wsSend({'action': 'media_connected', 'call_id': state.callId});
  }

  void _onMediaActive() {
    if (!_hasInboundMedia) return;
    _connectionTimeout?.cancel();
    _connectedAt ??= DateTime.now();
    _sendMediaConnected();
    if (state.phase == CallPhase.active) {
      state = state.copyWith(
        statusText: 'Connected',
        clearError: true,
      );
      return;
    }
    state = state.copyWith(
      phase: CallPhase.active,
      statusText: 'Connected',
      clearError: true,
    );
    _durationTimer?.cancel();
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      state = state.copyWith(durationSec: state.durationSec + 1);
    });
  }

  void _sendLocalIceCandidate(RTCIceCandidate c) {
    final payload = <String, dynamic>{
      'action': 'ice_candidate',
      'call_id': state.callId,
      'candidate': {
        'candidate': c.candidate,
        'sdpMid': c.sdpMid,
        'sdpMLineIndex': c.sdpMLineIndex,
      },
    };
    if (!_canSendCandidates) {
      _pendingLocalCandidates.add(payload);
      debugPrint('[CALL][ICE] buffer local candidate until peer joins');
      return;
    }
    final cand = c.candidate ?? '';
    final typ = cand.contains(' typ ')
        ? cand.split(' typ ').last.split(' ').first
        : '?';
    debugPrint('[CALL][ICE] send local $typ mid=${c.sdpMid}');
    _wsSend(payload);
  }

  bool get _canSendCandidates =>
      state.callId?.isNotEmpty == true &&
      (!_isInitiator || _negotiationStartedAt != null);

  void _flushLocalCandidates() {
    if (!_canSendCandidates) return;
    if (_pendingLocalCandidates.isEmpty) return;
    debugPrint(
      '[CALL][ICE] flush ${_pendingLocalCandidates.length} buffered local candidates',
    );
    for (final payload in List<Map<String, dynamic>>.from(_pendingLocalCandidates)) {
      payload['call_id'] = state.callId;
      _wsSend(payload);
    }
    _pendingLocalCandidates.clear();
  }

  static const _audioChannel = MethodChannel('com.spycenow.spyce/audio');

  Future<bool> _hasExternalAudioOutput() async {
    if (!_isAndroid) return false;
    try {
      return await _audioChannel.invokeMethod<bool>('hasExternalAudioOutput') ??
          false;
    } catch (e) {
      debugPrint('[CALL] hasExternalAudioOutput failed: $e');
      return false;
    }
  }

  Future<bool> _defaultSpeakerFor(CallKind kind) async {
    if (kind != CallKind.video) return false;
    return !(await _hasExternalAudioOutput());
  }

  Future<void> _configureNativeAudio({bool preferSpeaker = false}) async {
    try {
      if (_isAndroid) {
        await Helper.setAndroidAudioConfiguration(
          AndroidAudioConfiguration.communication,
        );
      } else if (_isIOS) {
        await Helper.setAppleAudioIOMode(
          AppleAudioIOMode.localAndRemote,
          preferSpeakerOutput: preferSpeaker,
        );
        await Helper.ensureAudioSession();
      }
    } catch (e) {
      debugPrint('[CALL] native audio config failed: $e');
    }
  }

  void _startMediaWatchdog() {
    _mediaWatchdog?.cancel();
    _mediaWatchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_pollMediaStats());
    });
  }

  Future<void> _pollMediaStats() async {
    if (_pc == null) return;
    if (state.phase != CallPhase.connecting &&
        state.phase != CallPhase.active &&
        state.phase != CallPhase.ringing) {
      return;
    }
    final generation = _setupGeneration;
    final snap = await _readRtcStats();
    if (generation != _setupGeneration || !state.isLive) return;
    final hadMedia = _hasInboundMedia;
    if (snap.audioBytes > 0 || snap.videoBytes > 0) {
      _hasInboundMedia = true;
    }
    final relay = snap.localType == 'relay' || snap.remoteType == 'relay';
    state = state.copyWith(
      isP2p: snap.localType == null ? state.isP2p : !relay,
      diagnostics: state.diagnostics.copyWith(
        inboundAudioBytes: snap.audioBytes,
        inboundVideoBytes: snap.videoBytes,
        selectedLocalType: snap.localType ?? state.diagnostics.selectedLocalType,
        selectedRemoteType: snap.remoteType ?? state.diagnostics.selectedRemoteType,
      ),
    );
    if (_hasInboundMedia && !hadMedia) {
      debugPrint(
        '[CALL] inbound media audio=${snap.audioBytes} video=${snap.videoBytes} '
        'pair=${snap.localType}↔${snap.remoteType}',
      );
      _onMediaActive();
    }
    final negStarted = _negotiationStartedAt;
    if (!_hasInboundMedia &&
        !_turnEscalated &&
        state.phase == CallPhase.connecting &&
        negStarted != null &&
        DateTime.now().difference(negStarted).inMilliseconds > _delayedTurnMs) {
      unawaited(_escalateToTurn());
    }
  }

  Future<_RtcStatsSnap> _readRtcStats() async {
    final snap = _RtcStatsSnap();
    try {
      final stats = await _pc?.getStats();
      if (stats == null) return snap;
      final byId = <String, Map<String, dynamic>>{};
      String? localId;
      String? remoteId;
      for (final r in stats) {
        final values = Map<String, dynamic>.from(r.values);
        byId[r.id] = values;
        final type = (values['type'] ?? r.type)?.toString();
        if (type == 'inbound-rtp') {
          final bytes = (values['bytesReceived'] as num?)?.toInt() ?? 0;
          final kind = values['kind']?.toString() ?? values['mediaType']?.toString();
          if (kind == 'audio') snap.audioBytes = bytes;
          if (kind == 'video') snap.videoBytes = bytes;
        }
        if (type == 'candidate-pair') {
          final nominated = values['nominated'] == true;
          final selected = values['selected'] == true;
          final pairState = values['state']?.toString();
          if ((nominated || selected || pairState == 'succeeded') &&
              values['bytesReceived'] != null) {
            localId = values['localCandidateId']?.toString();
            remoteId = values['remoteCandidateId']?.toString();
          }
        }
      }
      if (localId != null && byId[localId] != null) {
        snap.localType = byId[localId]!['candidateType']?.toString();
      }
      if (remoteId != null && byId[remoteId] != null) {
        snap.remoteType = byId[remoteId]!['candidateType']?.toString();
      }
    } catch (e) {
      debugPrint('[CALL] getStats failed: $e');
    }
    return snap;
  }

  String _iceStateName(RTCIceConnectionState s) {
    switch (s) {
      case RTCIceConnectionState.RTCIceConnectionStateNew:
        return 'new';
      case RTCIceConnectionState.RTCIceConnectionStateChecking:
        return 'checking';
      case RTCIceConnectionState.RTCIceConnectionStateConnected:
        return 'connected';
      case RTCIceConnectionState.RTCIceConnectionStateCompleted:
        return 'completed';
      case RTCIceConnectionState.RTCIceConnectionStateFailed:
        return 'failed';
      case RTCIceConnectionState.RTCIceConnectionStateDisconnected:
        return 'disconnected';
      case RTCIceConnectionState.RTCIceConnectionStateClosed:
        return 'closed';
      case RTCIceConnectionState.RTCIceConnectionStateCount:
        return 'count';
    }
  }

  void _reportIceState(String name) {
    if (name == _lastIceState) return;
    final previous = _lastIceState;
    _lastIceState = name;
    final callId = state.callId;
    if (callId == null) return;
    final elapsed = _callStartedAt == null
        ? null
        : DateTime.now().difference(_callStartedAt!).inMilliseconds;
    _wsSend({
      'action': 'ice_state',
      'call_id': callId,
      'state': name,
      'previous_state': previous,
      'elapsed_ms': elapsed,
      'metadata': {
        'turn_escalated': _turnEscalated,
        'inbound_media': _hasInboundMedia,
        'local_candidates': _localCandidateCount,
        'remote_candidates': _remoteCandidateCount,
        'path': state.diagnostics.pathLabel,
      },
    });
    unawaited(
      _calls.submitIceState({
        'call_session_id': callId,
        'state': name,
        'previous_state': previous,
        'elapsed_ms': elapsed,
        'metadata': {
          'turn_escalated': _turnEscalated,
          'inbound_media': _hasInboundMedia,
          'local_candidates': _localCandidateCount,
          'remote_candidates': _remoteCandidateCount,
        },
      }).catchError((_) => <String, dynamic>{}),
    );
  }

  Future<void> _maybeSubmitNetworkProfile() async {
    if (_networkProfileSent) return;
    _networkProfileSent = true;
    try {
      final snap = await _readRtcStats();
      final stats = await _pc?.getStats();
      var host = 0;
      var srflx = 0;
      var relay = 0;
      var ipv6 = 0;
      if (stats != null) {
        for (final r in stats) {
          final values = r.values;
          if ((values['type'] ?? r.type)?.toString() != 'local-candidate') {
            continue;
          }
          final typ = values['candidateType']?.toString();
          if (typ == 'host') host += 1;
          if (typ == 'srflx') srflx += 1;
          if (typ == 'relay') relay += 1;
          final ip = '${values['address'] ?? values['ip'] ?? ''}';
          if (ip.contains(':')) ipv6 += 1;
        }
      }
      await _calls.submitNetworkProfile({
        'ipv4': true,
        'ipv6': ipv6 > 0,
        'has_ipv6': ipv6 > 0,
        'host_candidates': host,
        'srflx_candidates': srflx,
        'relay_candidates': relay,
        'gathering_time': _iceConnectedAt == null || _callStartedAt == null
            ? null
            : _iceConnectedAt!.difference(_callStartedAt!).inMilliseconds,
        'os': defaultTargetPlatform.name,
        'browser': 'flutter',
        'connection_type': 'unknown',
      });
      debugPrint(
        '[CALL] network profile host=$host srflx=$srflx relay=$relay pair=${snap.localType}',
      );
    } catch (e) {
      debugPrint('[CALL] network profile submit failed: $e');
    }
  }

  void _recordCandidateType(Map<String, int> counts, String? candidate) {
    if (candidate == null || candidate.isEmpty) return;
    final m = RegExp(r'\btyp\s+(host|srflx|prflx|relay)\b').firstMatch(candidate);
    if (m != null) {
      final t = m.group(1)!;
      counts[t] = (counts[t] ?? 0) + 1;
    }
  }

  /// Reads the statistics now; sending them does not hold up the caller.
  Future<void> _submitCallMetrics(String reason) async {
    final callId = state.callId;
    if (callId == null || _metricsSubmitted) return;
    // Don't record unanswered/cancelled ringing calls as P2P failures.
    if (_negotiationStartedAt == null && !_hasInboundMedia) return;
    _metricsSubmitted = true;
    try {
      final snap = await _readRtcStats().timeout(
        const Duration(seconds: 1),
        onTimeout: _RtcStatsSnap.new,
      );
      final relay = snap.localType == 'relay' || snap.remoteType == 'relay';
      final connectedMs = _connectedAt == null || _callStartedAt == null
          ? null
          : _connectedAt!.difference(_callStartedAt!).inMilliseconds.toDouble();
      final body = <String, dynamic>{
        'call_session_id': callId,
        'p2p_success': _hasInboundMedia && !relay,
        'turn_fallback_occurrence': relay,
        'fallback_used': relay,
        'selected_local_candidate_type': snap.localType,
        'selected_remote_candidate_type': snap.remoteType,
        'connection_type': relay ? 'relay' : (snap.localType ?? 'unknown'),
        'connection_establishment_ms': connectedMs,
        'ice_connected_at_ms': _iceConnectedAt == null || _callStartedAt == null
            ? null
            : _iceConnectedAt!.difference(_callStartedAt!).inMilliseconds.toDouble(),
        'first_media_received_at_ms': connectedMs,
        'ice_restart_count': _iceRestartCount,
        'failure_reason': _hasInboundMedia ? '' : reason,
        'local_candidate_types': Map<String, int>.from(_localCandidateTypes),
        'remote_candidate_types': Map<String, int>.from(_remoteCandidateTypes),
        'caller_network_type': 'unknown',
      };
      unawaited(
        _calls.submitMetrics(body).catchError((Object e) {
          debugPrint('[CALL] metrics submit failed: $e');
          return <String, dynamic>{};
        }),
      );
    } catch (e) {
      debugPrint('[CALL] metrics submit failed: $e');
    }
  }

  bool _hasTurnServer(List<Map<String, dynamic>> raw) {
    for (final s in raw) {
      final urlsRaw = s['urls'] ?? s['url'];
      if (urlsRaw is List) {
        if (urlsRaw.any(
          (e) =>
              e.toString().startsWith('turn:') ||
              e.toString().startsWith('turns:'),
        )) {
          return true;
        }
      } else if (urlsRaw != null) {
        final u = urlsRaw.toString();
        if (u.startsWith('turn:') || u.startsWith('turns:')) return true;
      }
    }
    return false;
  }

  List<Map<String, dynamic>> _normalizeIceServers(
    List<Map<String, dynamic>> raw, {
    required bool stunOnly,
  }) {
    final out = <Map<String, dynamic>>[];
    for (final s in raw) {
      final urlsRaw = s['urls'] ?? s['url'];
      final urls = <String>[];
      if (urlsRaw is List) {
        urls.addAll(urlsRaw.map((e) => e.toString()));
      } else if (urlsRaw != null) {
        urls.add(urlsRaw.toString());
      }
      if (stunOnly) {
        urls.removeWhere(
          (u) => u.startsWith('turn:') || u.startsWith('turns:'),
        );
      }
      if (urls.isEmpty) continue;
      final entry = <String, dynamic>{
        'urls': urls.length == 1 ? urls.first : urls,
      };
      if (s['username'] != null) entry['username'] = s['username'];
      if (s['credential'] != null) entry['credential'] = s['credential'];
      out.add(entry);
    }
    if (out.isEmpty) {
      out.add({
        'urls': [
          'stun:stun.l.google.com:19302',
          'stun:stun1.l.google.com:19302',
        ],
      });
    }
    return out;
  }

  /// [after] lets the call statistics be read before the connection closes.
  Future<void> _teardownMedia({
    bool keepRenderers = false,
    Future<void>? after,
  }) {
    final existing = _teardownFuture;
    if (existing != null) return existing;
    final future = after == null
        ? _doTeardownMedia(keepRenderers: keepRenderers)
        : after.then((_) => _doTeardownMedia(keepRenderers: keepRenderers));
    _teardownFuture = future;
    future.whenComplete(() {
      if (identical(_teardownFuture, future)) {
        _teardownFuture = null;
      }
    });
    return future;
  }

  Future<void> _doTeardownMedia({bool keepRenderers = false}) async {
    // Invalidate any in-flight _setupPeer() so it cannot attach a PC / start
    // camera+mic / timers after this teardown (e.g. hangup mid-setup).
    _setupGeneration++;
    _turnTimer?.cancel();
    _mediaWatchdog?.cancel();
    _peerReady = false;
    _offerSent = false;
    _hasInboundMedia = false;

    final local = _localStream;
    final remote = _remoteStream;
    final pc = _pc;
    _localStream = null;
    _remoteStream = null;
    _pc = null;

    if (pc != null) {
      pc.onIceCandidate = null;
      pc.onIceGatheringState = null;
      pc.onIceConnectionState = null;
      pc.onConnectionState = null;
      pc.onTrack = null;
    }

    if (_renderersReady) {
      try {
        localRenderer.srcObject = null;
      } catch (_) {}
      try {
        remoteRenderer.srcObject = null;
      } catch (_) {}
    }

    if (local != null) {
      try {
        final tracks = local.getTracks();
        for (final t in tracks) {
          try {
            await t.stop().timeout(const Duration(seconds: 2));
          } catch (_) {}
        }
      } catch (_) {}
      try {
        await local.dispose().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    if (remote != null) {
      try {
        await remote.dispose().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    if (pc != null) {
      try {
        await pc.close().timeout(const Duration(seconds: 2));
      } catch (_) {}
      try {
        await pc.dispose().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    _pendingRemoteCandidates.clear();
    _pendingLocalCandidates.clear();
    if (!keepRenderers) {
      // leave renderer instances for reuse
    }
  }

  @override
  void dispose() {
    _connectionTimeout?.cancel();
    _cancelRecovery();
    _listening = false;
    _failedDismissTimer?.cancel();
    _reconnectTimer?.cancel();
    _heartbeat?.cancel();
    _durationTimer?.cancel();
    _turnTimer?.cancel();
    _mediaWatchdog?.cancel();
    _cancelRingTimeout();
    unawaited(_teardownMedia());
    unawaited(_wsSub?.cancel());
    try {
      _ws?.sink.close();
    } catch (_) {}
    _ws = null;
    if (_renderersReady) {
      try {
        localRenderer.dispose();
      } catch (_) {}
      try {
        remoteRenderer.dispose();
      } catch (_) {}
    }
    super.dispose();
  }
}

class _RtcStatsSnap {
  int audioBytes = 0;
  int videoBytes = 0;
  String? localType;
  String? remoteType;
}

/// Incremented whenever a call log entry is saved locally or synced so open
/// chat threads and the conversation list update immediately.
final callLogRevisionProvider = StateProvider<int>((ref) => 0);

final callControllerProvider =
    StateNotifierProvider<CallController, CallUiState>((ref) {
  final ctrl = CallController(ref);
  ref.listen<AuthState>(authControllerProvider, (prev, next) {
    final prevId = prev?.user?.id;
    final nextId = next.user?.id;
    if (nextId == null || nextId.isEmpty) {
      unawaited(ctrl.stopListening());
    } else if (nextId != prevId) {
      unawaited(ctrl.startListening(forceReconnect: true));
    }
  });
  final initialUid = ref.read(authControllerProvider).user?.id;
  if (initialUid != null && initialUid.isNotEmpty) {
    unawaited(ctrl.startListening());
  }
  return ctrl;
});
