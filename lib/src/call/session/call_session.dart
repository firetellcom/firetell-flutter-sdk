import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart' show ValueNotifier;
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
import '../ws_events.dart';

part 'incoming_call.dart';
part 'outbound_call.dart';

/// What an [OutboundCall] and an [IncomingCall] have in common: the state,
/// hanging up, the in-call controls and the server events of a call in
/// progress. How a call starts is in the class of its direction.
///
/// Audio and video live in [CallWebrtcService], the WebSocket in
/// [CallWebSocketService].
abstract class CallSession {
  CallSession._({
    required IceServerManager iceServerManager,
    this.fallbackTokenProvider,
    CallInformation callInformation = const CallInformation(),
  })  : _iceServerManager = iceServerManager,
        to = callInformation.to,
        from = callInformation.from,
        fromName = callInformation.fromName,
        fromAvatar = callInformation.fromAvatar,
        isVideo = callInformation.isVideo;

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

  /// Whether the call is in progress, from dialing or answering until it ends.
  bool get active => _callState != CallState.none && !_isOver;

  /// Whether the local microphone is muted.
  bool isMuted = false;

  /// Whether audio plays on the loudspeaker rather than the earpiece.
  bool isSpeakerOn = false;

  /// Whether the local camera is turned off.
  bool isCameraOff = false;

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
    onFailed: () => _finish(
      CallState.error,
      reason: 'Media connection failed',
      sendHangup: true,
    ),
  );
  late final CallWebSocketService _webSocket = CallWebSocketService(
    readCallId: () => callId,
    readFallbackToken: () => fallbackTokenProvider?.call(),
    canReconnect: () => callId != null && !_isOver,
    onMessage: _handleMessage,
    onClosed: () {
      if (active) destroy(sendHangup: false);
    },
    onReconnectFailed: () =>
        _finish(CallState.ended, reason: 'Signaling connection lost'),
  );

  // ─── Events ────────────────────────────────────────────────────────

  final StreamController<
          ({CallState state, String? reason, Map<String, dynamic>? data})>
      _stateController = StreamController<
          ({
            CallState state,
            String? reason,
            Map<String, dynamic>? data
          })>.broadcast();
  final StreamController<bool> _muteController =
      StreamController<bool>.broadcast();
  final StreamController<bool> _cameraController =
      StreamController<bool>.broadcast();
  final StreamController<bool> _speakerController =
      StreamController<bool>.broadcast();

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

  // ─── Signaling ─────────────────────────────────────────────────────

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

  // ─── Ending ────────────────────────────────────────────────────────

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

    _webSocket.send(WsEvents.callTransfer, <String, dynamic>{
      'target': target,
      if (reason != null) 'reason': reason,
    });
    _closeMedia();
    _changeState(CallState.ended, reason: 'Transferred');
  }

  /// Releases the microphone, connections and streams. Safe to call twice.
  Future<void> destroy({bool sendHangup = true}) async => _finish(
        CallState.ended,
        reason: 'Local Hangup',
        sendHangup: sendHangup,
      );

  /// Every call ends here, whoever ends it.
  void _finish(
    CallState state, {
    String? reason,
    Map<String, dynamic>? data,
    bool sendHangup = false,
  }) {
    if (_isDestroyed) return;
    _isDestroyed = true;

    if (sendHangup && active && callId != null) {
      _webSocket.send(WsEvents.callHangup);
    }
    _changeState(state, reason: reason, data: data);
    _closeMedia();
    _webrtc.dispose();
    _webSocket.dispose();
    _stateController.close();
    _muteController.close();
    _cameraController.close();
    _speakerController.close();
  }

  void _closeMedia() {
    if (isSpeakerOn) setSpeakerphoneOn(false).ignore();
    _webrtc.close();
  }

  // ─── In-call controls ──────────────────────────────────────────────

  Future<void> mute() async => _setMuted(true);
  Future<void> unmute() async => _setMuted(false);
  Future<void> toggleMute() async => _setMuted(!isMuted);

  void _setMuted(bool muted) {
    _requireActive(muted ? 'mute' : 'unmute');
    _webrtc.setMicrophoneEnabled(!muted);
    isMuted = muted;
    _webSocket.send(WsEvents.callMute, <String, dynamic>{'muted': muted});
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
    _webSocket.send(WsEvents.callCamera, <String, dynamic>{'muted': off});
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
    _webSocket.send(WsEvents.callDtmf,
        <String, dynamic>{'digit': digit, 'duration': duration});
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
    _webSocket.send(event, <String, dynamic>{'sdp': offer.sdp});
    _changeState(nextState);
  }

  void _requireActive(String action) {
    if (!active) throw StateError('Cannot $action: call is not active');
  }

  // ─── Server events ─────────────────────────────────────────────────

  /// The events both directions share. Each direction adds its own.
  void _handleMessage(WsEventMessage serverMessage) {
    final Map<String, dynamic>? data = serverMessage.data;
    switch (serverMessage.event) {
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
        _notifyApp(_callState,
            data: <String, dynamic>{'event': 'camera', 'enabled': enabled});
      case WsEvents.callEnded ||
            WsEvents.callRejected ||
            WsEvents.callCanceled ||
            WsEvents.callTransferred:
        _finish(
          CallState.ended,
          reason: data?['reason'] as String? ?? serverMessage.event,
          data: data,
        );
      case WsEvents.sessionError:
        _finish(
          CallState.error,
          reason: data?['message'] as String? ?? 'Session error',
        );
    }
  }

  /// Gives the SDP of a message, if any, to WebRTC: `{sdp: {type, sdp}}` or
  /// `{type, sdp}`. Without a type it is an answer.
  Future<void> _applyRemoteDescription(WsEventMessage serverMessage) async {
    final Object? sdp = serverMessage.data?['sdp'];
    final Map<dynamic, dynamic>? source = sdp is Map ? sdp : serverMessage.data;
    final Object? text = source?['sdp'];
    if (text is! String) return;
    try {
      await _webrtc.setRemoteDescription(
        RTCSessionDescription(text, source?['type'] as String? ?? 'answer'),
      );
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
        _finish(state, reason: data?['reason'] as String?, data: data);
      case CallState.initiated || CallState.trying || CallState.ringing
          when _isAnswered:
        return; // arrived late
      case CallState.active || CallState.onHold when !_isAnswered:
        return; // only accept() or `call.answered` answers a call
      case CallState.active when !_isMediaConnected:
        return; // no audio yet
      default:
        _changeState(state, data: data);
    }
  }

  // ─── State changes ─────────────────────────────────────────────────

  /// An answered call becomes active once audio can flow.
  void _activateIfReady() {
    if (_isMediaConnected && _callState == CallState.answered) {
      _changeState(CallState.active);
    }
  }

  void _changeState(
    CallState state, {
    String? reason,
    Map<String, dynamic>? data,
  }) {
    if (_isOver) return;
    _callState = state;
    _notifyApp(state, reason: reason, data: data);
  }

  void _notifyApp(CallState state,
      {String? reason, Map<String, dynamic>? data}) {
    if (_stateController.isClosed) return;
    _stateController.add((state: state, reason: reason, data: data));
  }
}
