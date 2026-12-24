import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Minimal Firetell per-call signaling server.
class FakeSignalingServer {
  late final HttpServer _server;
  final List<WebSocket> sockets = <WebSocket>[];
  final List<Map<String, dynamic>> received = <Map<String, dynamic>>[];

  /// Reply `session.connected` to `session.connect`.
  bool autoConnect = true;

  /// Reply `session.pong` to `session.ping`.
  bool replyPong = true;

  /// Accept WebSocket upgrades (false → HTTP 503).
  bool acceptConnections = true;

  String get url => 'ws://127.0.0.1:${_server.port}/ws';

  List<Map<String, dynamic>> events(String name) => received
      .where((Map<String, dynamic> message) => message['event'] == name)
      .toList();

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((HttpRequest request) async {
      if (!acceptConnections) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
        return;
      }
      final WebSocket socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((dynamic raw) {
        final Map<String, dynamic> message =
            jsonDecode(raw as String) as Map<String, dynamic>;
        received.add(message);
        if (message['event'] == 'session.connect' && autoConnect) {
          send('session.connected', socket: socket);
        } else if (message['event'] == 'session.ping' && replyPong) {
          send('session.pong', socket: socket);
        }
      });
    });
  }

  void send(
    String event, {
    Map<String, dynamic> data = const <String, dynamic>{},
    WebSocket? socket,
  }) {
    (socket ?? sockets.last)
        .add(jsonEncode(<String, Object>{'event': event, 'data': data}));
  }

  Future<void> dropLast([int code = 4001]) => sockets.last.close(code);

  Future<void> stop() async {
    for (final WebSocket socket in sockets) {
      await socket.close();
    }
    await _server.close(force: true);
  }
}
