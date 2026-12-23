import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:web_socket_channel/web_socket_channel.dart';

import '../constants/signaling.dart';
import '../enums/signaling_status.dart';
import '../models/ws_message.dart';
import '../utils/jwt_decoder.dart';
import 'ws_event.dart';

/// The WebSocket of one call: authentication, keep-alive and reconnect.
///
/// Knows nothing about call state; it reports to its owner through callbacks.
class CallWebSocketService {
  CallWebSocketService({
    required this.readCallId,
    required this.readFallbackToken,
    required this.canReconnect,
    required this.onMessage,
    required this.onConnectionError,
    required this.onClosed,
    required this.onReconnectFailed,
  });

  final String? Function() readCallId;

  /// Agent JWT, used to resume once the `call_token` has expired.
  final String? Function() readFallbackToken;

  /// Whether the call is still worth resuming after a drop.
  final bool Function() canReconnect;

  /// A server event other than the session handshake.
  final void Function(WsEventMessage message) onMessage;

  /// The first connection failed. Later drops are handled by reconnecting.
  final void Function() onConnectionError;

  /// The socket closed and will not be reopened.
  final void Function() onClosed;

  /// The reconnect window elapsed.
  final void Function() onReconnectFailed;

  final StreamController<
          ({SignalingStatus status, int attempt, int? closeCode})>
      _statusController = StreamController.broadcast();

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  String? _url;
  String? _callToken;
  bool _isReady = false;
  bool _isDisposed = false;
  bool _isReconnecting = false;
  int _reconnectAttempt = 0;
  DateTime _reconnectStartedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastMessageAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _reconnectTimer;

  /// Fails the connection attempt in progress; no effect once it is over.
  void Function(Object error)? _failPendingConnection;
  Timer? _pingTimer;
  final List<WsEventMessage> _outbox = <WsEventMessage>[];

  Stream<({SignalingStatus status, int attempt, int? closeCode})>
      get onStatus => _statusController.stream;

  bool get isReconnecting => _isReconnecting;

  /// Opens the socket and completes once the session is authenticated.
  Future<void> connect({required String wsUrl, required String callToken}) {
    _url = wsUrl;
    _callToken = callToken;
    return _openSocket(isReconnect: false);
  }

  /// Sends an event, or queues it (up to 50) while reconnecting.
  void send(String event, [Map<String, dynamic>? data]) {
    final WsEventMessage message =
        WsEventMessage(event: event, data: data ?? {});
    final WebSocketChannel? channel = _channel;
    if (channel != null && _isReady) {
      channel.sink.add(jsonEncode(message.toJson()));
    } else if (_isReconnecting &&
        _outbox.length < SignalingConfig.outboxLimit) {
      _outbox.add(message);
    }
  }

  /// Closes the socket for good. 1000 tells the server to clean up at once
  /// instead of waiting for the reconnect grace period.
  void close() {
    _isDisposed = true;
    _stopPing();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _isReconnecting = false;
    _isReady = false;
    _outbox.clear();
    _failPendingConnection?.call(StateError('Call ended while connecting'));
    final WebSocketChannel? channel = _channel;
    if (channel != null) _detachChannel(channel, 1000);
  }

  /// Closes the socket and the status stream.
  void dispose() {
    close();
    _statusController.close();
  }

  // ─── Connection ────────────────────────────────────────────────────

  Future<void> _openSocket({required bool isReconnect}) async {
    final String? url = _url;
    if (url == null) throw StateError('Missing signaling ws_url');

    final Completer<void> authenticated = Completer<void>();
    // It may fail before anyone awaits it
    authenticated.future.ignore();
    final WebSocketChannel channel = WebSocketChannel.connect(Uri.parse(url));
    _channel = channel;
    Timer? authTimer;

    void fail(Object error) {
      authTimer?.cancel();
      if (!authenticated.isCompleted) authenticated.completeError(error);
    }

    _failPendingConnection = fail;

    void startAuthTimer() {
      authTimer ??= Timer(SignalingConfig.authTimeout, () {
        if (authenticated.isCompleted) return;
        _detachChannel(channel);
        fail(TimeoutException(
          'Call WebSocket authentication timed out after '
          '${SignalingConfig.authTimeout.inSeconds}s',
        ));
      });
    }

    // Reconnect attempts include the TCP/TLS handshake in the auth window so
    // a dead network cannot stall the reconnect loop.
    if (isReconnect) startAuthTimer();

    _subscription = channel.stream.listen(
      (dynamic raw) {
        if (!identical(_channel, channel)) return;
        _lastMessageAt = DateTime.now();
        final WsEventMessage? message = _parse(raw);
        if (message == null) return;

        if (message.event == WsEvents.sessionConnected) {
          authTimer?.cancel();
          _isReady = true;
          _startPing();
          _flushOutbox();
          if (!authenticated.isCompleted) authenticated.complete();
        } else if (message.event == WsEvents.sessionError &&
            _isReconnecting &&
            !_isReady) {
          // Failed reconnect attempt: let the retry loop handle it without
          // surfacing a call error.
          _log('session.error during reconnect: ${message.data}');
          _detachChannel(channel);
          fail(StateError('session.error during reconnect'));
        } else {
          if (message.event == WsEvents.sessionError) {
            fail(StateError('${message.data?['message'] ?? 'Session error'}'));
          }
          onMessage(message);
        }
      },
      onError: (Object error) {
        if (!identical(_channel, channel)) return;
        if (!isReconnect && !_isReady) onConnectionError();
        fail(error);
      },
      onDone: () {
        fail(StateError('Call WebSocket closed (code=${channel.closeCode})'));
        if (!identical(_channel, channel)) return; // superseded / detached
        _channel = null;
        _subscription = null;
        _handleClose(channel.closeCode ?? 1006);
      },
    );

    try {
      await Future.any<void>([channel.ready, authenticated.future]);
    } catch (e) {
      if (identical(_channel, channel)) _detachChannel(channel);
      fail(e);
      return authenticated.future;
    }

    if (!identical(_channel, channel) || authenticated.isCompleted) {
      return authenticated.future;
    }

    startAuthTimer();
    // session.connect bypasses the outbox / ready check.
    channel.sink.add(jsonEncode(WsEventMessage(
      event: WsEvents.sessionConnect,
      data: _buildConnectData(isReconnect: isReconnect),
    ).toJson()));

    return authenticated.future;
  }

  WsEventMessage? _parse(dynamic raw) {
    try {
      return WsEventMessage.fromJson(
        jsonDecode(raw as String) as Map<String, dynamic>,
      );
    } catch (e) {
      _log('JSON parse error: $e');
      return null;
    }
  }

  /// On reconnect, `call_id` lets the server resume the existing session.
  Map<String, dynamic> _buildConnectData({required bool isReconnect}) {
    final String? callId = readCallId();
    String? token = _callToken;
    if (isReconnect && token != null && JwtDecoder.isExpired(token)) {
      final String? fallbackToken = readFallbackToken();
      if (fallbackToken != null && fallbackToken.isNotEmpty) {
        token = fallbackToken;
      }
    }
    return {
      'call_token': token,
      if (isReconnect && callId != null) 'call_id': callId,
      if (isReconnect) 'reconnect': true,
    };
  }

  /// Stop listening to and close a socket without triggering close handling.
  void _detachChannel(WebSocketChannel channel, [int? closeCode]) {
    if (identical(_channel, channel)) {
      _subscription?.cancel();
      _subscription = null;
      _channel = null;
    }
    try {
      channel.sink.close(closeCode);
    } catch (_) {
      // Ignore close errors during cleanup
    }
  }

  // ─── Reconnect ─────────────────────────────────────────────────────

  void _handleClose(int code) {
    _stopPing();
    final bool wasReady = _isReady;
    _isReady = false;

    // A failed reconnect attempt schedules its own next try.
    if (_isDisposed || _isReconnecting) return;

    // 1000 / 1005: intentional close (server ended or transferred the session)
    final bool isIntentional = code == 1000 || code == 1005;
    if (wasReady && !isIntentional && canReconnect()) {
      _isReconnecting = true;
      _reconnectAttempt = 0;
      _reconnectStartedAt = DateTime.now();
      _scheduleReconnect(code);
    } else {
      onClosed();
    }
  }

  void _scheduleReconnect([int? code]) {
    if (_isDisposed) return;

    final Duration elapsed = DateTime.now().difference(_reconnectStartedAt);
    final Duration remaining = SignalingConfig.reconnectWindow - elapsed;
    if (remaining <= Duration.zero) {
      _isReconnecting = false;
      _outbox.clear();
      _emitStatus(SignalingStatus.failed);
      onReconnectFailed();
      return;
    }

    Duration delay =
        SignalingConfig.reconnectBaseDelay * (1 << _reconnectAttempt);
    if (delay > SignalingConfig.reconnectMaxDelay) {
      delay = SignalingConfig.reconnectMaxDelay;
    }
    if (delay > remaining) delay = remaining;

    _reconnectAttempt++;
    _emitStatus(SignalingStatus.reconnecting, closeCode: code);

    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_isDisposed) return;
      _openSocket(isReconnect: true).then((_) {
        if (_isDisposed) return;
        _isReconnecting = false;
        _emitStatus(SignalingStatus.reconnected);
        _reconnectAttempt = 0;
      }, onError: (Object _) => _scheduleReconnect());
    });
  }

  void _flushOutbox() {
    final List<WsEventMessage> queued = List<WsEventMessage>.of(_outbox);
    _outbox.clear();
    for (final WsEventMessage message in queued) {
      send(message.event, message.data);
    }
  }

  void _emitStatus(SignalingStatus status, {int? closeCode}) {
    if (_statusController.isClosed) return;
    _statusController.add(
      (status: status, attempt: _reconnectAttempt, closeCode: closeCode),
    );
  }

  // ─── Keep-alive ────────────────────────────────────────────────────

  /// Pings periodically (server replies `session.pong`) and reconnects when
  /// nothing has been received for too long.
  void _startPing() {
    _stopPing();
    _lastMessageAt = DateTime.now();
    _pingTimer = Timer.periodic(SignalingConfig.pingInterval, (_) {
      final WebSocketChannel? channel = _channel;
      if (channel == null) return;
      if (DateTime.now().difference(_lastMessageAt) >
          SignalingConfig.idleTimeout) {
        _log('idle timeout, reconnecting');
        _detachChannel(channel);
        _handleClose(SignalingConfig.closeDeadConnection);
        return;
      }
      send(WsEvents.sessionPing);
    });
  }

  void _stopPing() {
    _pingTimer?.cancel();
    _pingTimer = null;
  }

  void _log(String text) => developer.log(
        'CallWebSocketService[${readCallId()}]: $text',
        name: 'FiretellSDK',
      );
}
