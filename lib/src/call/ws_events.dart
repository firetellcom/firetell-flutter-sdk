/// Event names exchanged over a call's WebSocket.
abstract final class WsEvents {
  // Session
  static const String sessionConnect = 'session.connect';
  static const String sessionConnected = 'session.connected';
  static const String sessionError = 'session.error';
  static const String sessionPing = 'session.ping';

  // Setting up a call
  static const String callOffer = 'call.offer';
  static const String callAnswer = 'call.answer';
  static const String callAnswered = 'call.answered';
  static const String callSdp = 'call.sdp';
  static const String callState = 'call.state';

  // Ending a call
  static const String callReject = 'call.reject';
  static const String callRejected = 'call.rejected';
  static const String callCanceled = 'call.canceled';
  static const String callHangup = 'call.hangup';
  static const String callEnded = 'call.ended';
  static const String callTransfer = 'call.transfer';
  static const String callTransferred = 'call.transferred';

  // During a call
  static const String callMute = 'call.mute';
  static const String callCamera = 'call.camera';
  static const String callDtmf = 'call.dtmf';
  static const String callHold = 'call.hold';
  static const String callHeld = 'call.held';
  static const String callUnhold = 'call.unhold';
  static const String callUnheld = 'call.unheld';
}
