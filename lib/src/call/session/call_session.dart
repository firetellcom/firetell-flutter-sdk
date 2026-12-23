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
import '../../models/call_information.dart';
import '../../models/ws_message.dart';
import '../call_webrtc_service.dart';
import '../call_websocket_service.dart';
import '../ice_server_manager.dart';
import '../ws_event.dart';

part 'incoming_call.dart';
part 'outbound_call.dart';

/// One call in progress: its state, and the actions a user can take on it.
///
/// [OutboundCall] and [IncomingCall] add the steps of each direction; this
/// class owns what both share. Audio and video live in [CallWebrtcService],
/// the WebSocket in [CallWebSocketService].
abstract class CallSession {
  /// An incoming call. Apps only need this to answer or reject a call from a
  /// push, before `FiretellClient` exists.
  ///
  /// [iceServers] usually come from `IceServerCache`. [fallbackTokenProvider]
  /// returns the agent JWT, used to reconnect once the `call_token` has
  /// expired.
  factory CallSession({
    required List<Map<String, dynamic>> iceServers,
    String? Function()? fallbackTokenProvider,
    CallInformation callInformation = const CallInformation(),
  }) =>
      IncomingCall(
        iceServerManager: IceServerManager.fixed(iceServers),
        fallbackTokenProvider: fallbackTokenProvider,
        callInformation: callInformation,
      );

  CallSession._({
    required IceServerManager iceServerManager,
    this.fallbackTokenProvider,
    CallInformation callInformation = const CallInformation(),
  })  : _iceServerManager = iceServerManager,
        to = callInformation.to,
        from = callInformation.from,
        fromName = callInformation.fromName,
        fromAvatar = callInformation.fromAvatar,
        isVideo = callInformation.isVideo,
        isTransfer = callInformation.isTransfer,
        transferReason = callInformation.transferReason;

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
  bool get active => _callState != CallState.none && !_isOver;

  /// Whether the local microphone is muted.
  bool isMuted = false;

  /// Whether audio plays on the loudspeaker rather than the earpiece.
  bool isSpeakerOn = false;

  /// Whether the local camera is turned off.
  bool isCameraOff = false;

  /// The caller's SDP offer, needed to [accept] the call.
  RTCSessionDescription? remoteDescription;

  final IceServerManager _iceServerManager;
  final String? Function()? fallbackTokenProvider;

  /// Current call state.
  CallState get callState => _callState;

  /// Whether the call is currently on hold.
  bool get isHold => _callState == CallState.onHold;

  /// Whether the signaling WebSocket is currently reconnecting.
  bool get isReconnecting => _webSocket.isReconnecting;

  /// Local media stream (microphone / camera).
  MediaStream? get localStream => _webrtc.localStream;

  /// Remote media stream (other party's audio / video).
  MediaStream? get remoteStream => _webrtc.remoteStream;

  CallState _callState = CallState.none;

  bool get _isOver => switch (_callState) {
        CallState.ended || CallState.error || CallState.cancel => true,
        _ => false,
      };

  bool get _isAnswered => switch (_callState) {
        CallState.answered || CallState.active || CallState.onHold => true,
        _ => false,
      };

  bool _isDestroyed = false;
  bool _isMediaConnected = false;

  late final CallWebrtcService _webrtc = CallWebrtcService(
    onConnected: () {
      _isMediaConnected = true;
      _activateIfReady();
    },
    onFailed: () => _fail('Media connection failed'),
  );
  late final CallWebSocketService _webSocket = CallWebSocketService(
    readCallId: () => callId,
    readFallbackToken: () => fallbackTokenProvider?.call(),
    canReconnect: () => callId != null && !_isOver,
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
  final _ringbackController = StreamController<bool>.broadcast();
  bool _isRingbackNeeded = false;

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

  /// Whether the app should play its own ringback tone while the callee rings
  /// (true = play, false = stop). It starts with the current value.
  ///
  /// It turns false once the network sends its own waiting sound, the callee
  /// answers or the call ends.
  /// Always false for an incoming call.
  Stream<bool> get onRingback => Stream<bool>.multi((
        MultiStreamController<bool> listener,
      ) {
        listener.add(_isRingbackNeeded);
        listener
            .addStream(_ringbackController.stream)
            .whenComplete(listener.close);
      });

  /// ICE connection state changes.
  Stream<String> get onMediaState => _webrtc.onIceState;

  /// WebSocket reconnect status. After [SignalingStatus.failed] the call ends.
  Stream<({SignalingStatus status, int attempt, int? closeCode})>
      get onSignaling => _webSocket.onStatus;

  // ─── Call setup ────────────────────────────────────────────────────

  /// Connects this call's WebSocket and authenticates with [callToken].
  ///
  /// It is kept alive and reconnected automatically; see [onSignaling].
  Future<void> connectSignaling({
    required String wsUrl,
    required String callToken,
  }) =>
      _webSocket.connect(wsUrl: wsUrl, callToken: callToken);

  /// Sends an event over this call's WebSocket, or queues it (up to 50) while
  /// reconnecting.
  void sendWsEvent(String event, [Map<String, dynamic>? data]) =>
      _webSocket.send(event, data);

  /// Answers an incoming call. Throws a [StateError] on an outbound one.
  Future<void> accept() async =>
      throw StateError('Only an incoming call can be accepted');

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
    _closeMedia();
    _changeState(CallState.ended, reason: 'Transferred');
  }

  /// Releases the microphone, connections and streams. Safe to call twice.
  Future<void> destroy({bool sendHangup = true}) async {
    if (_isDestroyed) return;
    _isDestroyed = true;

    if (sendHangup) _sendHangup();
    _webSocket.close();
    _closeMedia();
    if (!_isOver) {
      _changeState(CallState.ended, reason: 'Local Hangup');
    }

    _stateController.close();
    _muteController.close();
    _cameraController.close();
    _speakerController.close();
    _ringbackController.close();
    _webrtc.dispose();
    _webSocket.dispose();
  }

  void _sendHangup() {
    if (active && callId != null) _webSocket.send(WsEvents.callHangup);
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

  void _handleMessage(WsEventMessage serverMessage) {
    final Map<String, dynamic>? data = serverMessage.data;
    switch (serverMessage.event) {
      case WsEvents.callOffer:
        _onOffer(serverMessage);
      case WsEvents.callSdp:
        _onSdp(serverMessage);
      case WsEvents.callAnswered:
        _onAnswered(serverMessage);
      case WsEvents.callHeld:
        _applyRemoteDescription(serverMessage);
        _changeState(CallState.onHold, data: data);
      case WsEvents.callUnheld:
        _applyRemoteDescription(serverMessage);
        _changeState(CallState.active, data: data);
      case WsEvents.callState:
        _onServerState(serverMessage);
      case WsEvents.callCamera:
        // The other party turned their camera on or off
        final bool enabled = data?['enabled'] != false;
        _emit(_callState, data: {'event': 'camera', 'enabled': enabled});
      case WsEvents.callEnded ||
            WsEvents.callRejected ||
            WsEvents.callCanceled ||
            WsEvents.callTransferred:
        _end(data?['reason'] as String? ?? serverMessage.event, data: data);
      case WsEvents.sessionError:
        developer.log('CallSession: session.error: $data', name: 'FiretellSDK');
        _fail(
          data?['message'] as String? ?? 'Session error',
          sendHangup: false,
        );
    }
  }

  /// The SDP of a message, if any: `{sdp: {type, sdp}}` or `{type, sdp}`.
  /// Without a type it is an answer.
  RTCSessionDescription? _readDescription(WsEventMessage serverMessage) {
    final Object? sdp = serverMessage.data?['sdp'];
    final Map<dynamic, dynamic>? source = sdp is Map ? sdp : serverMessage.data;
    final Object? text = source?['sdp'];
    if (text is! String) return null;
    return RTCSessionDescription(text, source?['type'] as String? ?? 'answer');
  }

  /// Gives the SDP of a message, if any, to WebRTC.
  Future<void> _applyRemoteDescription(WsEventMessage serverMessage) async {
    final RTCSessionDescription? description = _readDescription(serverMessage);
    if (description == null) return;
    try {
      await _webrtc.setRemoteDescription(description);
    } catch (e) {
      developer.log('CallSession: remote SDP refused: $e', name: 'FiretellSDK');
    }
  }

  /// `call.state`
  void _onServerState(WsEventMessage serverMessage) {
    final Map<String, dynamic>? data = serverMessage.data;
    final CallState state = CallState.fromServer('${data?['state']}');
    switch (state) {
      case CallState.none:
        return; // a state this SDK does not know
      case CallState.ended || CallState.cancel:
        _end(data?['reason'] as String?, state: state, data: data);
      case CallState.initiated || CallState.trying || CallState.ringing
          when _isAnswered:
        return; // arrived late
      case CallState.active when !_canBeActive:
        _changeState(CallState.answered, data: data);
      default:
        _changeState(state, data: data);
    }
  }

  /// `call.offer`: only an incoming call reacts to it.
  void _onOffer(WsEventMessage serverMessage) {}

  /// `call.sdp`: only an outbound call reacts to it.
  Future<void> _onSdp(WsEventMessage serverMessage) async {}

  /// `call.answered`
  Future<void> _onAnswered(WsEventMessage serverMessage);

  /// Runs when media connects. Only an outbound call waits for it.
  void _activateIfReady() {}

  /// Whether the server's `call.state` may already make the call active.
  bool get _canBeActive => true;

  // ─── Helpers ───────────────────────────────────────────────────────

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

  void _end(
    String? reason, {
    CallState state = CallState.ended,
    Map<String, dynamic>? data,
  }) {
    if (!_isOver) _changeState(state, reason: reason, data: data);
    destroy(sendHangup: false);
  }

  void _fail(String reason, {bool sendHangup = true}) {
    if (_isDestroyed) return;
    if (sendHangup) _sendHangup();
    _changeState(CallState.error, reason: reason);
    destroy(sendHangup: false);
  }

  void _changeState(
    CallState state, {
    String? reason,
    Map<String, dynamic>? data,
  }) {
    _callState = state;
    if (_isAnswered || _isOver) _setRingback(false);
    _emit(state, reason: reason, data: data);
  }

  void _setRingback(bool isNeeded) {
    if (_isRingbackNeeded == isNeeded) return;
    _isRingbackNeeded = isNeeded;
    _ringbackController.add(isNeeded);
  }

  void _emit(CallState state, {String? reason, Map<String, dynamic>? data}) {
    if (_stateController.isClosed) return;
    _stateController.add((state: state, reason: reason, data: data));
  }
}
