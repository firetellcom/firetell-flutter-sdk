import 'dart:async';
import 'dart:convert';

import 'package:firetell_flutter_sdk/src/realtime/sse_stream_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../support/test_helpers.dart';

/// Reading, reopening and closing the server event stream.
void main() {
  late List<StreamController<List<int>>> connections;
  late List<Map<String, dynamic>> events;
  late List<SseConnectionState> states;
  late SseStreamClient client;
  late int statusCode;

  setUp(() async {
    connections = <StreamController<List<int>>>[];
    events = <Map<String, dynamic>>[];
    states = <SseConnectionState>[];
    statusCode = 200;
  });

  tearDown(() => client.close());

  Future<void> withConnection(Future<void> Function() body) =>
      http.runWithClient(
        () async {
          client = SseStreamClient(
            url: 'https://a.b/stream',
            token: 'jwt',
            reconnectDelay: const Duration(milliseconds: 100),
          );
          client.events.listen(events.add);
          client.connectionState.listen(states.add);
          unawaited(client.receiveEvents());
          await waitFor(() => connections.isNotEmpty);
          await pumpEventQueue();
          await body();
        },
        () => MockClient.streaming((http.BaseRequest request, _) async {
          expect(request.headers['Authorization'], 'Bearer jwt');
          final StreamController<List<int>> connection =
              StreamController<List<int>>();
          connections.add(connection);
          return http.StreamedResponse(connection.stream, statusCode);
        }),
      );

  test('reads events whatever way the bytes are cut', () async {
    await withConnection(() async {
      const String text = ': ping\r\n\r\n'
          'event: call.ring\r\ndata: {"name": "Nguyễn Thị Lượng"}\r\n\r\n'
          'id: 7\ndata: {"a":\ndata: 1}\n\n';
      for (final int byte in utf8.encode(text)) {
        connections.single.add(<int>[byte]);
      }
      await waitFor(() => events.length == 2);
      expect(events, <Map<String, dynamic>>[
        <String, dynamic>{'event': 'call.ring', 'name': 'Nguyễn Thị Lượng'},
        <String, dynamic>{'a': 1},
      ]);
    });
  });

  test('takes the name from the JSON when it has one', () async {
    await withConnection(() async {
      connections.single
          .add(utf8.encode('data: {"event": "call.ring", "call_id": "1"}\n\n'));
      await waitFor(() => events.isNotEmpty);
      expect(events.single,
          <String, dynamic>{'event': 'call.ring', 'call_id': '1'});
    });
  });

  test('skips what is not a JSON object', () async {
    await withConnection(() async {
      connections.single.add(utf8.encode(
          'data: hello\n\ndata: [1]\n\nevent: empty\n\ndata: {"a": 1}\n\n'));
      await waitFor(() => events.isNotEmpty);
      expect(events.single, <String, dynamic>{'a': 1});
    });
  });

  test('reconnects when the connection drops, and forgets half an event',
      () async {
    await withConnection(() async {
      connections.single.add(utf8.encode('event: call.ring\ndata: {"a"'));
      await pumpEventQueue();
      unawaited(connections.single.close());
      await waitFor(() => connections.length == 2);
      connections.last.add(utf8.encode('data: {"a": 2}\n\n'));
      await waitFor(() => events.isNotEmpty);
      expect(events.single, <String, dynamic>{'a': 2});
      expect(states, <SseConnectionState>[
        SseConnectionState.connecting,
        SseConnectionState.connected,
        SseConnectionState.disconnected,
        SseConnectionState.connecting,
        SseConnectionState.connected,
      ]);
    });
  });

  test('retries once per failure', () async {
    statusCode = 503;
    await withConnection(() async {
      statusCode = 200;
      await waitFor(() => states.contains(SseConnectionState.connected));
      connections.last.addError(StateError('network lost'));
      unawaited(connections.last.close());
      await waitFor(() => connections.length == 3);
      await pumpEventQueue();
      expect(connections, hasLength(3));
    });
  });

  test('close stops everything', () async {
    await withConnection(() async {
      client.close();
      client.close();
      await pumpEventQueue();
      expect(states.last, SseConnectionState.disconnected);
      connections.single.add(utf8.encode('data: {"a": 1}\n\n'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(connections, hasLength(1));
      expect(events, isEmpty);
    });
  });
}
