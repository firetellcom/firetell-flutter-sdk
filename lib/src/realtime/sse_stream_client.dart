import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Connection state of the SSE stream.
enum SseConnectionState { connecting, connected, disconnected }

/// Receives server events (SSE) until it is closed.
class SseStreamClient {
  SseStreamClient({
    required this.url,
    required this.token,
    this.reconnectDelay = const Duration(seconds: 3),
  });

  final String url;
  final String token;

  /// Wait before connecting again.
  final Duration reconnectDelay;

  final StreamController<Map<String, dynamic>> _eventController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<SseConnectionState> _stateController =
      StreamController<SseConnectionState>.broadcast();

  http.Client _httpClient = http.Client();

  /// The JSON of each event, as the server sent it. Its name is in `event`.
  Stream<Map<String, dynamic>> get events => _eventController.stream;

  Stream<SseConnectionState> get connectionState => _stateController.stream;

  /// Connects and receives events until [close]. Connects again whenever the
  /// connection drops.
  Future<void> receiveEvents() async {
    while (!_eventController.isClosed) {
      _stateController.add(SseConnectionState.connecting);
      try {
        // 1. Open the connection
        final http.Request request = http.Request('GET', Uri.parse(url))
          ..headers['Accept'] = 'text/event-stream'
          ..headers['Cache-Control'] = 'no-cache'
          ..headers['Authorization'] = 'Bearer $token';
        final http.StreamedResponse response = await _httpClient.send(request);
        if (response.statusCode != 200) throw StateError('SSE refused');
        _stateController.add(SseConnectionState.connected);

        // 2. Read it line by line, until it drops. An empty line ends an event:
        //      event: call.ring
        //      data: {"call_id": "call_1"}
        final Stream<String> lines = response.stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter());
        String event = '';
        String data = '';
        await for (final String line in lines) {
          if (line.startsWith('event:')) {
            event = line.substring(6).trim();
          } else if (line.startsWith('data:')) {
            data += line.substring(5);
          } else if (line.isEmpty) {
            try {
              final Object? json = jsonDecode(data);
              if (json is Map<String, dynamic>) {
                if (event.isNotEmpty) json['event'] = event;
                _eventController.add(json);
              }
            } on FormatException {
              // Not JSON, for example a ping: skip it
            }
            event = '';
            data = '';
          }
        }
      } catch (_) {
        // No network, the server refused, or close() was called
      }
      if (_eventController.isClosed) return;

      // 3. Wait before connecting again
      _httpClient.close();
      _httpClient = http.Client(); // a closed one cannot be used again
      _stateController.add(SseConnectionState.disconnected);
      await Future<void>.delayed(reconnectDelay);
    }
  }

  /// Stops for good. Safe to call twice.
  void close() {
    if (_eventController.isClosed) return;
    _eventController.close(); // also ends the loop of receiveEvents()
    _httpClient.close();
    _stateController
      ..add(SseConnectionState.disconnected)
      ..close();
  }
}
