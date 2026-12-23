part of 'call_session.dart';

/// A call we place: it is created on the server, rings the callee, and is
/// active once they answer.
class OutboundCall extends CallSession {
  OutboundCall({
    required this.callsRepository,
    required super.iceServers,
    super.iceServersProvider,
    super.fallbackTokenProvider,
    super.options,
  }) : super._();

  final CallsRepository callsRepository;

  bool _hasRemoteAnswered = false;

  /// The last SDP received before the callee answered.
  RTCSessionDescription? _earlyDescription;

  /// Dials. Completes once the offer is sent, throws if any step fails.
  ///
  /// [onCreated] runs as soon as the server has given the call its [callId].
  Future<void> start(
    MakeCallPayload payload, {
    required void Function() onCreated,
  }) async {
    final Duration stepTimeout = SignalingConfig.outboundStepTimeout;
    active = true;
    _state = CallState.initiated;

    try {
      // 1. Microphone and peer connection
      await _openMedia().timeout(stepTimeout);

      // 2. Local SDP offer, with its ICE candidates
      final RTCSessionDescription offer =
          await _webrtc.createOffer().timeout(stepTimeout);

      // 3. Create the call on the server
      final MakeCallResponse createdCall =
          await callsRepository.makeCall(payload).timeout(stepTimeout);
      callId = createdCall.callId;
      onCreated();

      // 4. Open the call WebSocket
      await connectSignaling(createdCall.wsUrl, createdCall.callToken)
          .timeout(stepTimeout);

      // 5. Send the offer: the callee's phone starts ringing
      _webSocket.send(WsEvents.callOffer, {'sdp': offer.sdp});
    } catch (_) {
      unawaited(cancelOutboundCall());
      rethrow;
    }
  }

  /// Drops a call that failed before the callee was rung, so no hangup is
  /// sent. Once it rings, use [hangup].
  Future<void> cancelOutboundCall() => destroy(sendHangup: false);

  @override
  Future<void> accept() async =>
      throw StateError('An outbound call cannot be accepted');

  // ─── Server events ─────────────────────────────────────────────────

  /// We are the one who offers.
  @override
  void _onOffer(
    RTCSessionDescription? description,
    Map<String, dynamic>? data,
  ) {}

  /// The callee picked up.
  @override
  Future<void> _onAnswered(
    RTCSessionDescription? description,
    Map<String, dynamic>? data,
  ) async {
    if (_hasRemoteAnswered) {
      // Repeated answer
      if (description != null) await _applyRemoteDescription(description);
      return;
    }

    _hasRemoteAnswered = true;
    _changeState(CallState.answered, data: data);

    // Without its own SDP, the answer confirms the early media
    final String? answer = description?.sdp ?? _earlyDescription?.sdp;
    try {
      if (answer != null) {
        await _webrtc
            .setRemoteDescription(RTCSessionDescription(answer, 'answer'));
      }
      _activateIfReady();
    } catch (e) {
      developer.log('CallSession: answer refused: $e', name: 'FiretellSDK');
      _fail('Failed to apply the answer');
    }
  }

  /// Until the callee answers, an SDP is early media: it is applied as
  /// provisional, or the real answer would be ignored later.
  @override
  Future<void> _applyRemoteDescription(RTCSessionDescription description) {
    if (_hasRemoteAnswered || description.type == 'offer') {
      return super._applyRemoteDescription(description);
    }
    final RTCSessionDescription earlyDescription =
        RTCSessionDescription(description.sdp, 'pranswer');
    _earlyDescription = earlyDescription;
    return super._applyRemoteDescription(earlyDescription);
  }

  // ─── Becoming active ───────────────────────────────────────────────

  /// The callee has answered and audio can flow.
  @override
  bool get _canBeActive => _hasRemoteAnswered && _isMediaConnected;

  @override
  void _onMediaConnected() => _activateIfReady();

  void _activateIfReady() {
    if (_canBeActive && _state == CallState.answered) {
      _changeState(CallState.active);
    }
  }
}
