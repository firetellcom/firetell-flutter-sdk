part of 'call_session.dart';

/// A call we place: it is created on the server, rings the callee, and is
/// active once they answer.
class OutboundCall extends CallSession {
  OutboundCall({
    required this.callsRepository,
    required super.iceServerManager,
    super.fallbackTokenProvider,
    super.callInformation,
  }) : super._();

  final CallsRepository callsRepository;

  final StreamController<bool> _ringbackController =
      StreamController<bool>.broadcast();
  bool _isRingbackNeeded = false;

  /// Whether the app should play its own ringback tone while the callee rings
  /// (true = play, false = stop). It starts with the current value.
  ///
  /// It turns false, and closes, once the network sends its own waiting sound,
  /// the callee answers or the call ends.
  Stream<bool> get onRingback => Stream<bool>.multi((
        MultiStreamController<bool> listener,
      ) {
        listener.add(_isRingbackNeeded);
        listener
            .addStream(_ringbackController.stream)
            .whenComplete(listener.close);
      });

  /// Dials. Completes once the offer is sent, throws if any step fails.
  Future<void> start(MakeCallPayload payload) async {
    final Duration stepTimeout = SignalingConfig.outboundStepTimeout;
    _callState = CallState.initiated;

    try {
      // 1. Microphone and peer connection
      final List<Map<String, dynamic>> iceServers =
          await _iceServerManager.ensureFresh();
      await _webrtc.open(iceServers: iceServers, video: isVideo);

      // 2. Local SDP offer, with its ICE candidates
      final RTCSessionDescription offer =
          await _webrtc.createOffer().timeout(stepTimeout);
      if (_isDestroyed) throw StateError('Call ended while dialing');

      // 3. Create the call on the server
      final MakeCallResponse createdCall =
          await callsRepository.makeCall(payload);
      if (_isDestroyed) throw StateError('Call ended while dialing');
      callId = createdCall.callId;

      // 4. Open the call WebSocket
      await _webSocket
          .connect(wsUrl: createdCall.wsUrl, callToken: createdCall.callToken)
          .timeout(stepTimeout);

      // 5. Send the offer: the callee's phone starts ringing
      _webSocket.send(WsEvents.callOffer, <String, dynamic>{'sdp': offer.sdp});
      _isRingbackNeeded = true;
      _ringbackController.add(true);
    } catch (_) {
      unawaited(cancelOutboundCall());
      rethrow;
    }
  }

  /// Drops a call that failed before the callee was rung, so no hangup is
  /// sent. Once it rings, use [hangup].
  Future<void> cancelOutboundCall() => destroy(sendHangup: false);

  // ─── Server events ─────────────────────────────────────────────────

  @override
  void _handleMessage(WsEventMessage serverMessage) {
    switch (serverMessage.event) {
      case WsEvents.callSdp:
        _onSdp(serverMessage);
      case WsEvents.callAnswered:
        _onAnswered(serverMessage);
      default:
        super._handleMessage(serverMessage);
    }
  }

  /// `call.sdp`: while the callee's phone rings, the network sends its own
  /// waiting sound. It is applied as provisional (`pranswer`), so the real
  /// answer still works.
  Future<void> _onSdp(WsEventMessage serverMessage) async {
    if (_isAnswered) return; // already talking, no more waiting sound

    try {
      final RTCSessionDescription earlyMedia = RTCSessionDescription(
          serverMessage.data?['sdp'] as String, 'pranswer');
      await _webrtc.setRemoteDescription(earlyMedia);
      _stopRingback();
    } catch (_) {}
  }

  /// `call.answered`: the callee picked up.
  Future<void> _onAnswered(WsEventMessage serverMessage) async {
    if (_isAnswered) return; // already handled

    final RTCSessionDescription answer =
        RTCSessionDescription(serverMessage.data?['sdp'] as String?, 'answer');
    _stopRingback();
    _changeState(CallState.answered, data: serverMessage.data);

    try {
      await _webrtc.setRemoteDescription(answer);
      _activateIfReady();
    } catch (e) {
      _finish(
        CallState.error,
        reason: 'Failed to apply the answer',
        sendHangup: true,
      );
    }
  }

  // ─── Ringback ──────────────────────────────────────────────────────

  void _stopRingback() {
    if (_ringbackController.isClosed) return;
    _isRingbackNeeded = false;
    _ringbackController
      ..add(false)
      ..close();
  }

  @override
  void _closeMedia() {
    _stopRingback();
    super._closeMedia();
  }
}
