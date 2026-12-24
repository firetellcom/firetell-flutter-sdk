part of 'call_session.dart';

/// A call placed to us: it rings, waits for the caller's SDP offer, and is
/// then accepted or rejected.
class IncomingCall extends CallSession {
  IncomingCall({
    required super.iceServerManager,
    super.fallbackTokenProvider,
    super.callInformation = const CallInformation(),
  })  : isTransfer = callInformation.isTransfer,
        transferReason = callInformation.transferReason,
        super._();

  /// To answer or reject a call from a push before `FiretellClient` exists.
  ///
  /// [iceServers] usually come from `IceServerCache`. [fallbackTokenProvider]
  /// returns the agent JWT, used to reconnect once the `call_token` has
  /// expired.
  IncomingCall.fromPush({
    required List<Map<String, dynamic>> iceServers,
    String? Function()? fallbackTokenProvider,
    CallInformation callInformation = const CallInformation(),
  }) : this(
          iceServerManager: IceServerManager.fixed(iceServers),
          fallbackTokenProvider: fallbackTokenProvider,
          callInformation: callInformation,
        );

  /// Whether this call was transferred to us.
  bool isTransfer;

  /// Reason for transfer.
  String? transferReason;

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
      _finish(CallState.error, reason: 'Could not connect the call');
      rethrow;
    }
  }

  /// The user accepts the call. Repeated taps are ignored.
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
      final List<Map<String, dynamic>> iceServers =
          await _iceServerManager.ensureFresh();
      await _webrtc.open(iceServers: iceServers, video: isVideo);

      // 3. Local SDP answer to the caller's offer
      await _webrtc.setRemoteDescription(offer);
      final RTCSessionDescription answer = await _webrtc.createAnswer();

      // 4. Send the answer: the call is active once media connects
      _webSocket
          .send(WsEvents.callAnswer, <String, dynamic>{'sdp': answer.sdp});
      _changeState(CallState.answered);
      _activateIfReady();
    } catch (_) {
      _finish(CallState.error, reason: 'Could not accept the call');
      rethrow;
    }
  }

  /// Rejects the call over the WebSocket.
  Future<void> reject() async {
    if (callId != null) _webSocket.send(WsEvents.callReject);
    await destroy(sendHangup: false);
  }

  /// Rejects the call over HTTP, without needing the WebSocket.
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
        headers: <String, String>{
          'Authorization': 'Bearer $callToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(<String, String>{'reason': 'declined'}),
      );
    } catch (_) {
      // Best effort: the call ends locally anyway
    }
    await destroy(sendHangup: false);
  }

  /// Also unblocks an [accept] waiting for an offer that will never come.
  @override
  void _closeMedia() {
    if (!_callerOffer.isCompleted) _callerOffer.complete(null);
    super._closeMedia();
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

    final Map<String, dynamic> data =
        serverMessage.data ?? const <String, dynamic>{};
    final Object? sdp = data['sdp'];
    final Object? offerSdp = sdp is Map ? sdp['sdp'] : sdp;
    if (offerSdp is String && !_callerOffer.isCompleted) {
      _callerOffer.complete(RTCSessionDescription(offerSdp, 'offer'));
      isVideo = isVideo || RegExp('m=video [1-9]').hasMatch(offerSdp);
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
}
