import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Mock workspace backend: metadata, an open SSE stream and scripted REST
/// replies.
class FakeBackend {
  final List<http.Request> requests = <http.Request>[];

  /// Replies keyed by `METHOD /path`.
  final Map<String, http.Response> replies = <String, http.Response>{};

  /// Holds back every REST reply until it completes.
  Future<void>? replyGate;

  List<String> webSocketServers = <String>['wss://ws_test.firetell.app/ws'];

  final StreamController<List<int>> _sse =
      StreamController<List<int>>.broadcast();

  bool get hasSseListener => _sse.hasListener;

  http.Request get lastRequest => requests.last;

  void reply(String key, Object body, {int status = 200}) =>
      replies[key] = http.Response(jsonEncode(body), status);

  void emitSse(String event, Map<String, dynamic> data) =>
      _sse.add(utf8.encode('event: $event\ndata: ${jsonEncode(data)}\n\n'));

  Future<T> run<T>(Future<T> Function() body) => http.runWithClient(
        body,
        () => MockClient.streaming((
          http.BaseRequest request,
          http.ByteStream bodyStream,
        ) async {
          if (request.url.path == '/stream') {
            return http.StreamedResponse(_sse.stream, 200);
          }
          if (request.url.path == '/api/v1') {
            return _streamed(
              http.Response(
                jsonEncode(
                    <String, List<String>>{'ws_servers': webSocketServers}),
                200,
              ),
            );
          }
          final http.Request copy = http.Request(request.method, request.url)
            ..headers.addAll(request.headers)
            ..bodyBytes = await bodyStream.toBytes();
          requests.add(copy);
          await replyGate;
          return _streamed(
            replies['${request.method} ${request.url.path}'] ??
                http.Response('', 404),
          );
        }),
      );

  http.StreamedResponse _streamed(http.Response response) =>
      http.StreamedResponse(
        Stream<List<int>>.value(response.bodyBytes),
        response.statusCode,
      );
}
