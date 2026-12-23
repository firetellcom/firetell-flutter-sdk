import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

import '../constants/api_endpoints.dart';
import '../enums/call_state.dart';
import '../enums/signaling_status.dart';
import '../models/call_options.dart';
import '../models/ws_message.dart';
import 'call_media.dart';
import 'call_signaling.dart';

/// Returns ICE servers with fresh TURN credentials.
typedef IceServersProvider = Future<List<Map<String, dynamic>>> Function();

/// One call in progress: its state, and the actions a user can take on it.
///
/// Audio and video live in [CallMedia], the WebSocket in [CallSignaling];
/// this class connects the two and reports to the app.
class Call {
  /// Created by `FiretellClient`, not by apps.
  ///
  /// [iceServersProvider] is asked for fresh servers before media is opened;
  /// [iceServers] is used if it fails. [fallbackTokenProvider] returns the
  /// agent JWT, used to reconnect once the `call_token` has expired.
  Call({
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
  bool get isReconnecting => _signaling.isReconnecting;

  /// Local media stream (microphone / camera).
  MediaStream? get localStream => _media.localStream;

  /// Remote media stream (other party's audio / video).
  MediaStream? get remoteStream => _media.remoteStream;

  CallState _state = CallState.none;
  bool _isDestroyed = false;
  bool _isOutbound = false;
  bool _hasRemoteAnswered = false;
  bool _isMediaConnected = false;

  /// Outbound only: the last SDP received before the callee answered.
  RTCSessionDescription? _earlyDescription;

  bool get _isAwaitingAnswer => _isOutbound && !_hasRemoteAnswered;

  late final CallMedia _media = CallMedia(
    onConnected: () {
      _isMediaConnected = true;
      _activateIfReady();
    },
    onFailed: () => _fail('Media connection failed'),
  );
  late final CallSignaling _signaling = CallSignaling(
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
  Stream<MediaStream?> get onLocalStream => _media.onLocalStream;

  /// Remote media stream changes (null when released).
  Stream<MediaStream?> get onRemoteStream => _media.onRemoteStream;

  /// Microphone changes (true = muted).
  Stream<bool> get onMuteChange => _muteController.stream;

  /// Camera changes (true = camera off).
  Stream<bool> get onCameraChange => _cameraController.stream;

  /// Loudspeaker changes (true = on).
  Stream<bool> get onSpeakerChange => _speakerController.stream;

  /// ICE connection state changes.
  Stream<String> get onMediaState => _media.onIceState;

  /// WebSocket reconnect status. After [SignalingStatus.failed] the call ends.
  Stream<({SignalingStatus status, int attempt, int? closeCode})>
      get onSignaling => _signaling.onStatus;

  // ─── Call setup ────────────────────────────────────────────────────

  /// Opens the microphone and returns the full SDP offer of an outbound call.
  Future<RTCSessionDescription> prepareOffer() async {
    active = true;
    _isOutbound = true;
    _state = CallState.initiated;
    await _openMedia();
    return _media.createOffer();
  }

  /// Connects this call's WebSocket and authenticates with [callToken].
  ///
  /// It is kept alive and reconnected automatically; see [onSignaling].
  Future<void> connectSignaling(String wsUrl, String callToken) =>
      _signaling.connect(wsUrl, callToken);

  /// Sends an event over this call's WebSocket, or queues it (up to 50) while
  /// reconnecting.
  void sendWsEvent(String event, [Map<String, dynamic>? data]) =>
      _signaling.send(event, data);

  /// Answers an incoming call.
  Future<void> accept() async {
    final RTCSessionDescription? offer = remoteDescription;
    if (callId == null) throw StateError('callId is missing');
    if (offer == null) throw StateError('remoteDescription is missing');

    try {
      isVideo = isVideo || _offersVideo(offer);
      await _openMedia();
      await _media.setRemoteDescription(offer);
      final RTCSessionDescription answer = await _media.createAnswer();
      _signaling.send('call.answer', {'sdp': answer.sdp});
      active = true;
      _state = CallState.answered;
    } catch (_) {
      _state = CallState.error;
      destroy(sendHangup: false);
      rethrow;
    }
  }

  // ─── Ending ────────────────────────────────────────────────────────

  /// Rejects an incoming call over the WebSocket.
  Future<void> reject() async {
    if (callId != null) _signaling.send('call.reject');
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

  /// Cancels an outbound call that failed before the callee was rung.
  ///
  /// Used by the SDK while dialing. Apps end a call with [hangup].
  Future<void> cancelOutboundCall() => destroy(sendHangup: false);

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

    _signaling.send('call.transfer', {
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

    if (sendHangup && active && callId != null) _signaling.send('call.hangup');
    active = false;
    _signaling.close();
    _closeMedia();
    if (_state != CallState.ended && _state != CallState.error) {
      _changeState(CallState.ended, reason: 'Local Hangup');
    }

    _stateController.close();
    _muteController.close();
    _cameraController.close();
    _speakerController.close();
    _media.dispose();
    _signaling.dispose();
  }

  // ─── In-call controls ──────────────────────────────────────────────

  Future<void> mute() async => _setMuted(true);
  Future<void> unmute() async => _setMuted(false);
  Future<void> toggleMute() async => _setMuted(!isMuted);

  void _setMuted(bool muted) {
    _requireActive(muted ? 'mute' : 'unmute');
    _media.setMicrophoneEnabled(!muted);
    isMuted = muted;
    _signaling.send('call.mute', {'muted': muted});
    _muteController.add(muted);
  }

  /// Stops sending video.
  Future<void> muteVideo() async => _setCameraOff(true);

  /// Resumes sending video.
  Future<void> unmuteVideo() async => _setCameraOff(false);
  Future<void> toggleCamera() async => _setCameraOff(!isCameraOff);

  void _setCameraOff(bool off) {
    if (localStream == null) return;
    _media.setCameraEnabled(!off);
    isCameraOff = off;
    _signaling.send('call.camera', {'muted': off});
    _cameraController.add(off);
  }

  /// Switches between front and back camera.
  Future<void> switchCamera() => _media.switchCamera();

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
    _signaling.send('call.dtmf', {'digit': digit, 'duration': duration});
  }

  /// Puts the call on hold.
  Future<void> onhold() => _renegotiate(
        'call.hold',
        TransceiverDirection.SendOnly,
        CallState.onHold,
      );

  /// Resumes a held call.
  Future<void> unhold() async {
    if (!isHold) throw StateError('Call is not on hold');
    await _renegotiate(
      'call.unhold',
      TransceiverDirection.SendRecv,
      CallState.active,
    );
  }

  Future<void> _renegotiate(
    String event,
    TransceiverDirection direction,
    CallState nextState,
  ) async {
    if (callId == null || !_media.isOpen) return;
    final RTCSessionDescription offer = await _media.renegotiate(direction);
    _signaling.send(event, {'sdp': offer.sdp});
    _changeState(nextState);
  }

  void _requireActive(String action) {
    if (!active) throw StateError('Cannot $action: call is not active');
  }

  // ─── Server events ─────────────────────────────────────────────────

  void _handleMessage(WsEventMessage message) {
    final Map<String, dynamic>? data = message.data;
    final RTCSessionDescription? description = message.sessionDescription;
    if (description != null && message.event != 'call.answered') {
      _applyRemoteDescription(description);
    }

    switch (message.event) {
      case 'call.offer':
        remoteDescription = description ?? remoteDescription;
        _updateCaller(data ?? const {}, description);
        _changeState(CallState.ringing, data: data);
      case 'call.answered':
        _handleAnswered(description, data);
      case 'call.held':
        _changeState(CallState.onHold, data: data);
      case 'call.unheld':
        _changeState(CallState.active, data: data);
      case 'call.state':
        final Object? serverState = data?['state'];
        final CallState state =
            serverState == null ? _state : CallState.fromServer('$serverState');
        final bool isTooEarly = state == CallState.active &&
            _isOutbound &&
            !(_hasRemoteAnswered && _isMediaConnected);
        _changeState(isTooEarly ? CallState.answered : state, data: data);
      case 'call.camera':
        // The other party turned their camera on or off
        final bool enabled = data?['enabled'] != false;
        _emit(_state, data: {'event': 'camera', 'enabled': enabled});
      case 'call.ended' ||
            'call.rejected' ||
            'call.canceled' ||
            'call.transferred':
        _end(data?['reason'] as String? ?? message.event, data: data);
      case 'session.error':
        developer.log('Call: session.error: $data', name: 'FiretellSDK');
        _fail(
          data?['message'] as String? ?? 'Session error',
          sendHangup: false,
        );
    }
  }

  Future<void> _applyRemoteDescription(RTCSessionDescription received) async {
    RTCSessionDescription description = received;
    if (_isAwaitingAnswer && received.type != 'offer') {
      // Early media: provisional, or the real answer would be ignored later
      description = RTCSessionDescription(received.sdp, 'pranswer');
      _earlyDescription = description;
    }
    try {
      await _media.setRemoteDescription(description);
    } catch (e) {
      developer.log('Call: remote SDP refused: $e', name: 'FiretellSDK');
    }
  }

  Future<void> _handleAnswered(
    RTCSessionDescription? description,
    Map<String, dynamic>? data,
  ) async {
    if (!_isAwaitingAnswer) {
      if (description != null) unawaited(_applyRemoteDescription(description));
      if (_isOutbound) return; // repeated answer
      active = true;
      _state = CallState.active;
      _emit(CallState.answered, data: data);
      return;
    }

    _hasRemoteAnswered = true;
    _changeState(CallState.answered, data: data);

    // Without its own SDP, the answer confirms the early media
    final String? answer = description?.sdp ?? _earlyDescription?.sdp;
    try {
      if (answer != null) {
        await _media
            .setRemoteDescription(RTCSessionDescription(answer, 'answer'));
      }
      _activateIfReady();
    } catch (e) {
      developer.log('Call: answer refused: $e', name: 'FiretellSDK');
      _fail('Failed to apply the answer');
    }
  }

  /// An outbound call is active once it is answered and audio can flow.
  void _activateIfReady() {
    if (_hasRemoteAnswered &&
        _isMediaConnected &&
        _state == CallState.answered) {
      _changeState(CallState.active);
    }
  }

  void _updateCaller(
    Map<String, dynamic> data,
    RTCSessionDescription? offer,
  ) {
    final Object? caller = data['from'];
    final Object? number = caller is Map ? caller['number'] : caller;
    from = number?.toString() ?? from;
    fromName = data['from_name']?.toString() ?? fromName;
    fromAvatar = data['from_avatar']?.toString() ?? fromAvatar;
    transferReason = data['transfer_reason']?.toString() ?? transferReason;
    if (data['is_transfer'] != null) isTransfer = data['is_transfer'] == true;
    isVideo = data['is_video'] != null
        ? data['is_video'] == true
        : isVideo || (offer != null && _offersVideo(offer));
  }

  bool _offersVideo(RTCSessionDescription offer) =>
      RegExp('m=video [1-9]').hasMatch(offer.sdp ?? '');

  // ─── Helpers ───────────────────────────────────────────────────────

  Future<void> _openMedia() async {
    try {
      final List<Map<String, dynamic>>? servers =
          await iceServersProvider?.call();
      if (servers != null && servers.isNotEmpty) iceServers = servers;
    } catch (e) {
      developer.log(
        'Call: failed to resolve ICE servers, using cached: $e',
        name: 'FiretellSDK',
      );
    }
    _closeMedia();
    await _media.open(iceServers: iceServers, video: isVideo);
  }

  void _closeMedia() {
    isMuted = false;
    isCameraOff = false;
    _isMediaConnected = false;
    if (isSpeakerOn) {
      isSpeakerOn = false;
      Helper.setSpeakerphoneOn(false).catchError((Object _) {});
    }
    _media.close();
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
