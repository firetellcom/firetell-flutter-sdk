part of 'call_session.dart';

/// A call placed to us: it rings, waits for the caller's SDP offer, and is
/// then accepted or rejected.
class IncomingCall extends CallSession {
  IncomingCall({
    required super.iceServerManager,
    super.fallbackTokenProvider,
    super.callInformation,
  }) : super._();

  /// Completes with the caller's offer, or with null if the call ends first.
  final Completer<RTCSessionDescription?> _callerOffer =
      Completer<RTCSessionDescription?>();

  bool _isAccepted = false;

  /// A ringing call is not in progress until it is accepted.
  @override
  bool get active => _isAnswered;

  /// Starts ringing and opens the call WebSocket to receive the offer.
  Future<void> ring({required String wsUrl, required String callToken}) async {
    _callState = CallState.ringing;
    unawaited(_iceServerManager.ensureFresh()); // so that accept() is fast
    try {
      await _webSocket.connect(wsUrl: wsUrl, callToken: callToken);
    } catch (_) {
      _fail('Could not connect the call', sendHangup: false);
      rethrow;
    }
  }

  /// The user accepts the call. Repeated taps are ignored.
  @override
  Future<void> accept() async {
    if (callId == null) throw StateError('callId is missing');
    if (_isAccepted) return;
    _isAccepted = true;

    try {
      // 1. The caller's offer, which may still be on its way
      final RTCSessionDescription? offer =
          await _callerOffer.future.timeout(SignalingConfig.callerOfferTimeout);
      if (offer == null || _isDestroyed) {
        throw StateError('Call ended before it was accepted');
      }

      // 2. Microphone and peer connection
      isVideo = isVideo || _offersVideo(offer);
      final List<Map<String, dynamic>> iceServers =
          await _iceServerManager.ensureFresh();
      await _webrtc.open(iceServers: iceServers, video: isVideo);

      // 3. Local SDP answer to the caller's offer
      await _webrtc.setRemoteDescription(offer);
      final RTCSessionDescription answer = await _webrtc.createAnswer();

      // 4. Send the answer: the call is active once media connects
      _webSocket.send(WsEvents.callAnswer, {'sdp': answer.sdp});
      _changeState(CallState.answered);
      _activateIfReady();
    } catch (_) {
      if (!_isOver) _callState = CallState.error;
      unawaited(destroy(sendHangup: false));
      rethrow;
    }
  }

  /// Also unblocks an [accept] waiting for an offer that will never come.
  @override
  Future<void> destroy({bool sendHangup = true}) {
    if (!_callerOffer.isCompleted) _callerOffer.complete(null);
    return super.destroy(sendHangup: sendHangup);
  }

  // ─── Server events ─────────────────────────────────────────────────

  @override
  void _handleMessage(WsEventMessage serverMessage) {
    switch (serverMessage.event) {
      case WsEvents.callOffer:
        _onOffer(serverMessage);
      default:
        super._handleMessage(serverMessage);
    }
  }

  /// `call.offer`: who is calling, and the SDP that [accept] answers.
  void _onOffer(WsEventMessage serverMessage) {
    if (_isAnswered) {
      _applyRemoteDescription(serverMessage); // only renegotiates the call
      return;
    }

    final Map<String, dynamic> data = serverMessage.data ?? const {};
    final String? offerSdp = _readDescription(serverMessage)?.sdp;
    if (offerSdp != null && !_callerOffer.isCompleted) {
      final RTCSessionDescription offer =
          RTCSessionDescription(offerSdp, 'offer');
      _callerOffer.complete(offer);
      isVideo = isVideo || _offersVideo(offer);
    }

    final Object? caller = data['from'];
    final Object? number = caller is Map ? caller['number'] : caller;
    from = number?.toString() ?? from;
    fromName = data['from_name']?.toString() ?? fromName;
    fromAvatar = data['from_avatar']?.toString() ?? fromAvatar;
    transferReason = data['transfer_reason']?.toString() ?? transferReason;
    if (data['is_transfer'] != null) isTransfer = data['is_transfer'] == true;
    if (data['is_video'] != null) isVideo = data['is_video'] == true;

    _changeState(CallState.ringing, data: serverMessage.data);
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

  bool _offersVideo(RTCSessionDescription offer) =>
      RegExp('m=video [1-9]').hasMatch(offer.sdp ?? '');
}
