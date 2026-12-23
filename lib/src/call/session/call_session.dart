import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

import '../../constants/api_endpoints.dart';
import '../../constants/signaling.dart';
import '../../data/calls/calls_model.dart';
import '../../data/calls/calls_repository.dart';
import '../../enums/call_state.dart';
import '../../enums/signaling_status.dart';
import '../../models/call_options.dart';
import '../../models/ws_message.dart';
import '../call_webrtc_service.dart';
import '../call_websocket_service.dart';
import '../ws_event.dart';

part 'incoming_call.dart';
part 'outbound_call.dart';

/// Returns ICE servers with fresh TURN credentials.
typedef IceServersProvider = Future<List<Map<String, dynamic>>> Function();

/// One call in progress: its state, and the actions a user can take on it.
///
/// [OutboundCall] and [IncomingCall] add the steps of each direction; this
/// class owns what both share. Audio and video live in [CallWebrtcService],
/// the WebSocket in [CallWebSocketService].
abstract class CallSession {
  /// An incoming call. Apps only need this to answer or reject a call from a
  /// push, before `FiretellClient` exists.
  ///
  /// [iceServersProvider] is asked for fresh servers before media is opened;
  /// [iceServers] is used if it fails. [fallbackTokenProvider] returns the
  /// agent JWT, used to reconnect once the `call_token` has expired.
  factory CallSession({
    required List<Map<String, dynamic>> iceServers,
    IceServersProvider? iceServersProvider,
    String? Function()? fallbackTokenProvider,
    CallOptions options,
  }) = IncomingCall;

  CallSession._({
    required this.iceServers,
    this.iceServersProvider,
    this.fallbackTokenProvider,
    CallOptions options = const CallOptions(),
  })  : to = options.to,
        from = options.from,
        fromName = options.fromName,
        fromAvatar = options.fromAvatar,
        isVideo = options.isVideo,
        isTransfer = options.isTransfer,
        transferReason = options.transferReason;

  // ─── State ─────────────────────────────────────────────────────────

  /// Call identifier assigned by the server.
  String? callId;

  /// Destination number or extension.
  final String to;

  /// Caller number.
  String from;

  /// Caller display name.
  String fromName;

  /// Caller avatar URL.
  String? fromAvatar;

  /// Whether this is a video call.
  bool isVideo;

  /// Whether this call was transferred.
  bool isTransfer;

  /// Reason for transfer.
  String? transferReason;

  /// Whether the call is in progress, from dialing or answering until it ends.
  bool active = false;

  /// Whether the local microphone is muted.
  bool isMuted = false;

  /// Whether audio plays on the loudspeaker rather than the earpiece.
  bool isSpeakerOn = false;

  /// Whether the local camera is turned off.
  bool isCameraOff = false;

  /// The caller's SDP offer, needed to [accept] the call.
  RTCSessionDescription? remoteDescription;

  /// ICE servers used for the peer connection.
  List<Map<String, dynamic>> iceServers;
  final IceServersProvider? iceServersProvider;
  final String? Function()? fallbackTokenProvider;

  /// Current call state.
  CallState get callState => _state;

  /// Whether the call is currently on hold.
  bool get isHold => _state == CallState.onHold;

  /// Whether the signaling WebSocket is currently reconnecting.
  bool get isReconnecting => _webSocket.isReconnecting;

  /// Local media stream (microphone / camera).
  MediaStream? get localStream => _webrtc.localStream;

  /// Remote media stream (other party's audio / video).
  MediaStream? get remoteStream => _webrtc.remoteStream;

  CallState _state = CallState.none;
  bool _isDestroyed = false;
  bool _isMediaConnected = false;

  late final CallWebrtcService _webrtc = CallWebrtcService(
    onConnected: () {
      _isMediaConnected = true;
      _onMediaConnected();
    },
    onFailed: () => _fail('Media connection failed'),
  );
  late final CallWebSocketService _webSocket = CallWebSocketService(
    readCallId: () => callId,
    readFallbackToken: () => fallbackTokenProvider?.call(),
    canReconnect: () =>
        callId != null &&
        _state != CallState.ended &&
        _state != CallState.error,
    onMessage: _handleMessage,
    onConnectionError: () => _emit(CallState.error, reason: 'WebSocket error'),
    onClosed: () {
      if (active) destroy(sendHangup: false);
    },
    onReconnectFailed: () => _end('Signaling connection lost'),
  );

  // ─── Events ────────────────────────────────────────────────────────

  final _stateController = StreamController<
      ({
        CallState state,
        String? reason,
        Map<String, dynamic>? data,
      })>.broadcast();
  final _muteController = StreamController<bool>.broadcast();
  final _cameraController = StreamController<bool>.broadcast();
  final _speakerController = StreamController<bool>.broadcast();

  /// Call state changes.
  Stream<({CallState state, String? reason, Map<String, dynamic>? data})>
      get onStateChange => _stateController.stream;

  /// Local media stream changes (null when released).
  Stream<MediaStream?> get onLocalStream => _webrtc.onLocalStream;

  /// Remote media stream changes (null when released).
  Stream<MediaStream?> get onRemoteStream => _webrtc.onRemoteStream;

  /// Microphone changes (true = muted).
  Stream<bool> get onMuteChange => _muteController.stream;

  /// Camera changes (true = camera off).
  Stream<bool> get onCameraChange => _cameraController.stream;

  /// Loudspeaker changes (true = on).
  Stream<bool> get onSpeakerChange => _speakerController.stream;

  /// ICE connection state changes.
  Stream<String> get onMediaState => _webrtc.onIceState;

  /// WebSocket reconnect status. After [SignalingStatus.failed] the call ends.
  Stream<({SignalingStatus status, int attempt, int? closeCode})>
      get onSignaling => _webSocket.onStatus;

  // ─── Call setup ────────────────────────────────────────────────────

  /// Connects this call's WebSocket and authenticates with [callToken].
  ///
  /// It is kept alive and reconnected automatically; see [onSignaling].
  Future<void> connectSignaling(String wsUrl, String callToken) =>
      _webSocket.connect(wsUrl, callToken);

  /// Sends an event over this call's WebSocket, or queues it (up to 50) while
  /// reconnecting.
  void sendWsEvent(String event, [Map<String, dynamic>? data]) =>
      _webSocket.send(event, data);

  /// Answers an incoming call. Throws a [StateError] on an outbound one.
  Future<void> accept();

  // ─── Ending ────────────────────────────────────────────────────────

  /// Rejects an incoming call over the WebSocket.
  Future<void> reject() async {
    if (callId != null) _webSocket.send(WsEvents.callReject);
    destroy(sendHangup: false);
  }

  /// Rejects an incoming call over HTTP, without needing the WebSocket.
  ///
  /// Preferred when the app is in the background. [callToken] comes from the
  /// push payload.
  Future<void> rejectViaHttp({
    required String baseUrl,
    required String callToken,
  }) async {
    if (callId == null) return;
    try {
      await http.post(
        Uri.parse('$baseUrl${ApiEndpoints.reject(callId!)}'),
        headers: {
          'Authorization': 'Bearer $callToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({'reason': 'declined'}),
      );
    } catch (_) {
      // Best effort: the call ends locally anyway
    }
    destroy(sendHangup: false);
  }

  /// Hangs up.
  Future<void> hangup() async {
    if (active) destroy();
  }

  /// Hands the call over to [target] and leaves it.
  ///
  /// [target] — extension, agent username, team ID (`te_...`) or SIP account
  /// ID (`si_...`).
  Future<void> transfer(String target, {String? reason}) async {
    _requireActive('transfer');
    if (target.isEmpty) throw ArgumentError('Target is required');
    if (callId == null) return;

    _webSocket.send(WsEvents.callTransfer, {
      'target': target,
      if (reason != null) 'reason': reason,
    });
    active = false;
    _closeMedia();
    _changeState(CallState.ended, reason: 'Transferred');
  }

  /// Releases the microphone, connections and streams. Safe to call twice.
  Future<void> destroy({bool sendHangup = true}) async {
    if (_isDestroyed) return;
    _isDestroyed = true;

    if (sendHangup && active && callId != null) {
      _webSocket.send(WsEvents.callHangup);
    }
    active = false;
    _webSocket.close();
    _closeMedia();
    if (_state != CallState.ended && _state != CallState.error) {
      _changeState(CallState.ended, reason: 'Local Hangup');
    }

    _stateController.close();
    _muteController.close();
    _cameraController.close();
    _speakerController.close();
    _webrtc.dispose();
    _webSocket.dispose();
  }

  // ─── In-call controls ──────────────────────────────────────────────

  Future<void> mute() async => _setMuted(true);
  Future<void> unmute() async => _setMuted(false);
  Future<void> toggleMute() async => _setMuted(!isMuted);

  void _setMuted(bool muted) {
    _requireActive(muted ? 'mute' : 'unmute');
    _webrtc.setMicrophoneEnabled(!muted);
    isMuted = muted;
    _webSocket.send(WsEvents.callMute, {'muted': muted});
    _muteController.add(muted);
  }

  /// Stops sending video.
  Future<void> muteVideo() async => _setCameraOff(true);

  /// Resumes sending video.
  Future<void> unmuteVideo() async => _setCameraOff(false);
  Future<void> toggleCamera() async => _setCameraOff(!isCameraOff);

  void _setCameraOff(bool off) {
    if (localStream == null) return;
    _webrtc.setCameraEnabled(!off);
    isCameraOff = off;
    _webSocket.send(WsEvents.callCamera, {'muted': off});
    _cameraController.add(off);
  }

  /// Switches between front and back camera.
  Future<void> switchCamera() => _webrtc.switchCamera();

  /// Plays audio on the loudspeaker (true) or the earpiece (false).
  Future<void> setSpeakerphoneOn(bool enable) async {
    await Helper.setSpeakerphoneOn(enable);
    isSpeakerOn = enable;
    if (!_speakerController.isClosed) _speakerController.add(enable);
  }

  Future<void> toggleSpeaker() => setSpeakerphoneOn(!isSpeakerOn);

  /// Sends a DTMF tone: `0-9`, `*`, `#`, `A-D`. [duration] in milliseconds.
  void sendDTMF(String digit, {int duration = 250}) {
    _requireActive('send DTMF');
    if (callId == null) return;
    _webSocket.send(WsEvents.callDtmf, {'digit': digit, 'duration': duration});
  }

  /// Puts the call on hold.
  Future<void> onhold() => _renegotiate(
        WsEvents.callHold,
        TransceiverDirection.SendOnly,
        CallState.onHold,
      );

  /// Resumes a held call.
  Future<void> unhold() async {
    if (!isHold) throw StateError('Call is not on hold');
    await _renegotiate(
      WsEvents.callUnhold,
      TransceiverDirection.SendRecv,
      CallState.active,
    );
  }

  Future<void> _renegotiate(
    String event,
    TransceiverDirection direction,
    CallState nextState,
  ) async {
    if (callId == null || !_webrtc.isOpen) return;
    final RTCSessionDescription offer = await _webrtc.renegotiate(direction);
    _webSocket.send(event, {'sdp': offer.sdp});
    _changeState(nextState);
  }

  void _requireActive(String action) {
    if (!active) throw StateError('Cannot $action: call is not active');
  }

  // ─── Server events ─────────────────────────────────────────────────

  void _handleMessage(WsEventMessage message) {
    final Map<String, dynamic>? data = message.data;
    final RTCSessionDescription? description = message.sessionDescription;
    if (description != null && message.event != WsEvents.callAnswered) {
      _applyRemoteDescription(description);
    }

    switch (message.event) {
      case WsEvents.callOffer:
        _onOffer(description, data);
      case WsEvents.callAnswered:
        _onAnswered(description, data);
      case WsEvents.callHeld:
        _changeState(CallState.onHold, data: data);
      case WsEvents.callUnheld:
        _changeState(CallState.active, data: data);
      case WsEvents.callState:
        final Object? serverState = data?['state'];
        final CallState state =
            serverState == null ? _state : CallState.fromServer('$serverState');
        final bool isTooEarly = state == CallState.active && !_canBeActive;
        _changeState(isTooEarly ? CallState.answered : state, data: data);
      case WsEvents.callCamera:
        // The other party turned their camera on or off
        final bool enabled = data?['enabled'] != false;
        _emit(_state, data: {'event': 'camera', 'enabled': enabled});
      case WsEvents.callEnded ||
            WsEvents.callRejected ||
            WsEvents.callCanceled ||
            WsEvents.callTransferred:
        _end(data?['reason'] as String? ?? message.event, data: data);
      case WsEvents.sessionError:
        developer.log('CallSession: session.error: $data', name: 'FiretellSDK');
        _fail(
          data?['message'] as String? ?? 'Session error',
          sendHangup: false,
        );
    }
  }

  /// Applies an SDP that is not the callee's answer.
  Future<void> _applyRemoteDescription(
    RTCSessionDescription description,
  ) async {
    try {
      await _webrtc.setRemoteDescription(description);
    } catch (e) {
      developer.log('CallSession: remote SDP refused: $e', name: 'FiretellSDK');
    }
  }

  /// `call.offer`
  void _onOffer(
    RTCSessionDescription? description,
    Map<String, dynamic>? data,
  );

  /// `call.answered`
  Future<void> _onAnswered(
    RTCSessionDescription? description,
    Map<String, dynamic>? data,
  );

  /// Audio can flow in both directions.
  void _onMediaConnected() {}

  /// Whether the server's `call.state` may already make the call active.
  bool get _canBeActive => true;

  // ─── Helpers ───────────────────────────────────────────────────────

  Future<void> _openMedia() async {
    try {
      final List<Map<String, dynamic>>? servers =
          await iceServersProvider?.call();
      if (servers != null && servers.isNotEmpty) iceServers = servers;
    } catch (e) {
      developer.log(
        'CallSession: failed to resolve ICE servers, using cached: $e',
        name: 'FiretellSDK',
      );
    }
    _closeMedia();
    await _webrtc.open(iceServers: iceServers, video: isVideo);
  }

  void _closeMedia() {
    isMuted = false;
    isCameraOff = false;
    _isMediaConnected = false;
    if (isSpeakerOn) {
      isSpeakerOn = false;
      Helper.setSpeakerphoneOn(false).catchError((Object _) {});
    }
    _webrtc.close();
  }

  void _end(String reason, {Map<String, dynamic>? data}) {
    if (_state != CallState.ended) {
      _changeState(CallState.ended, reason: reason, data: data);
    }
    destroy(sendHangup: false);
  }

  void _fail(String reason, {bool sendHangup = true}) {
    if (_isDestroyed) return;
    _changeState(CallState.error, reason: reason);
    destroy(sendHangup: sendHangup);
  }

  void _changeState(
    CallState state, {
    String? reason,
    Map<String, dynamic>? data,
  }) {
    _state = state;
    _emit(state, reason: reason, data: data);
  }

  void _emit(CallState state, {String? reason, Map<String, dynamic>? data}) {
    if (_stateController.isClosed) return;
    _stateController.add((state: state, reason: reason, data: data));
  }
}
