/// Per-call WebSocket signaling timings (keep-alive / reconnect).
///
/// Mirrors firetell-client-sdk `call.ts`. Internal (not exported); values are
/// mutable only so tests can shorten them — call [reset] after changing.
class SignalingConfig {
  SignalingConfig._();

  /// Must receive `session.connected` within this window after opening the socket.
  static Duration authTimeout = _authTimeout;

  /// App-level keep-alive; must stay well below Cloudflare's 100s idle timeout.
  static Duration pingInterval = _pingInterval;

  /// No inbound message for this long => connection considered dead.
  static Duration idleTimeout = _idleTimeout;

  /// Total reconnect window; must be shorter than server DISCONNECT_GRACE_MS (15s).
  static Duration reconnectWindow = _reconnectWindow;

  /// Max time to create the SDP offer, and to open the WebSocket, of a call.
  static Duration outboundStepTimeout = _outboundStepTimeout;

  /// Max time an accepted call waits for the caller's SDP offer.
  static Duration callerOfferTimeout = _callerOfferTimeout;

  static Duration reconnectBaseDelay = _reconnectBaseDelay;
  static Duration reconnectMaxDelay = _reconnectMaxDelay;

  /// Max events queued while signaling is reconnecting.
  static const int outboxLimit = 50;

  /// Custom close code used when the SDK drops a dead connection itself.
  static const int closeDeadConnection = 4000;

  static const Duration _authTimeout = Duration(seconds: 3);
  static const Duration _pingInterval = Duration(seconds: 25);
  static const Duration _idleTimeout = Duration(seconds: 60);
  static const Duration _reconnectWindow = Duration(seconds: 14);
  static const Duration _outboundStepTimeout = Duration(seconds: 30);
  static const Duration _callerOfferTimeout = Duration(seconds: 15);
  static const Duration _reconnectBaseDelay = Duration(milliseconds: 500);
  static const Duration _reconnectMaxDelay = Duration(seconds: 4);

  /// Restore production defaults.
  static void reset() {
    authTimeout = _authTimeout;
    pingInterval = _pingInterval;
    idleTimeout = _idleTimeout;
    reconnectWindow = _reconnectWindow;
    outboundStepTimeout = _outboundStepTimeout;
    callerOfferTimeout = _callerOfferTimeout;
    reconnectBaseDelay = _reconnectBaseDelay;
    reconnectMaxDelay = _reconnectMaxDelay;
  }
}
