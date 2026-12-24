part of 'call_session.dart';

/// A call placed to us: it receives the caller's SDP offer, rings, and is
/// then accepted or rejected.
class IncomingCall extends CallSession {
  IncomingCall({
    required super.iceServerManager,
    super.fallbackTokenProvider,
    super.callInformation,
  }) : super._();

  /// A ringing call is not in progress until it is accepted.
  @override
  bool get active => _isAnswered;

  @override
  Future<void> accept() async {
    final RTCSessionDescription? offer = remoteDescription;
    if (callId == null) throw StateError('callId is missing');
    if (offer == null) throw StateError('remoteDescription is missing');

    try {
      // 1. Microphone and peer connection
      isVideo = isVideo || _offersVideo(offer);
      final List<Map<String, dynamic>> iceServers =
          await _iceServerManager.ensureFresh();
      _closeMedia();
      await _webrtc.open(iceServers: iceServers, video: isVideo);

      // 2. Local SDP answer to the caller's offer
      await _webrtc.setRemoteDescription(offer);
      final RTCSessionDescription answer = await _webrtc.createAnswer();

      // 3. Send the answer: both sides can talk
      _webSocket.send(WsEvents.callAnswer, {'sdp': answer.sdp});
      _callState = CallState.answered;
    } catch (_) {
      _callState = CallState.error;
      destroy(sendHangup: false);
      rethrow;
    }
  }

  // ─── Server events ─────────────────────────────────────────────────

  @override
  void _handleMessage(WsEventMessage serverMessage) {
    switch (serverMessage.event) {
      case WsEvents.callOffer:
        _onOffer(serverMessage);
      case WsEvents.callAnswered:
        _onAnswered(serverMessage);
      default:
        super._handleMessage(serverMessage);
    }
  }

  /// Only [accept] answers the call, whatever the server reports.
  @override
  void _onServerState(WsEventMessage serverMessage) {
    final CallState state =
        CallState.fromServer('${serverMessage.data?['state']}');
    final bool needsAnswer =
        state == CallState.active || state == CallState.onHold;
    if (needsAnswer && !_isAnswered) return;
    super._onServerState(serverMessage);
  }

  /// The caller's offer arrived: the call rings, unless it is already answered
  /// and the offer only renegotiates it.
  void _onOffer(WsEventMessage serverMessage) {
    final Map<String, dynamic> data = serverMessage.data ?? const {};
    final RTCSessionDescription? offer = _readDescription(serverMessage);
    remoteDescription = offer ?? remoteDescription;

    // Who is calling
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

    if (_isAnswered) {
      _applyRemoteDescription(serverMessage);
    } else {
      _changeState(CallState.ringing, data: serverMessage.data);
    }
  }

  /// The server confirmed our answer.
  Future<void> _onAnswered(WsEventMessage serverMessage) async {
    unawaited(_applyRemoteDescription(serverMessage));
    _callState = CallState.active;
    _notifyApp(CallState.answered, data: serverMessage.data);
  }

  bool _offersVideo(RTCSessionDescription offer) =>
      RegExp('m=video [1-9]').hasMatch(offer.sdp ?? '');
}
