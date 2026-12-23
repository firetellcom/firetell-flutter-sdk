part of 'call_session.dart';

/// A call placed to us: it receives the caller's SDP offer, rings, and is
/// then accepted or rejected.
class IncomingCall extends CallSession {
  IncomingCall({
    required super.iceServers,
    super.iceServersProvider,
    super.fallbackTokenProvider,
    super.options,
  }) : super._();

  @override
  Future<void> accept() async {
    final RTCSessionDescription? offer = remoteDescription;
    if (callId == null) throw StateError('callId is missing');
    if (offer == null) throw StateError('remoteDescription is missing');

    try {
      // 1. Microphone and peer connection
      isVideo = isVideo || _offersVideo(offer);
      await _openMedia();

      // 2. Local SDP answer to the caller's offer
      await _webrtc.setRemoteDescription(offer);
      final RTCSessionDescription answer = await _webrtc.createAnswer();

      // 3. Send the answer: both sides can talk
      _webSocket.send(WsEvents.callAnswer, {'sdp': answer.sdp});
      active = true;
      _state = CallState.answered;
    } catch (_) {
      _state = CallState.error;
      destroy(sendHangup: false);
      rethrow;
    }
  }

  // ─── Server events ─────────────────────────────────────────────────

  /// The caller's offer arrived: the call rings.
  @override
  void _onOffer(
    RTCSessionDescription? description,
    Map<String, dynamic>? data,
  ) {
    remoteDescription = description ?? remoteDescription;
    _updateCaller(data ?? const {}, description);
    _changeState(CallState.ringing, data: data);
  }

  /// The server confirmed our answer.
  @override
  Future<void> _onAnswered(
    RTCSessionDescription? description,
    Map<String, dynamic>? data,
  ) async {
    if (description != null) unawaited(_applyRemoteDescription(description));
    active = true;
    _state = CallState.active;
    _emit(CallState.answered, data: data);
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
}
