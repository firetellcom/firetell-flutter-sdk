import 'dart:convert';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/test_helpers.dart';

/// REST contract of [FiretellClient]: method, path, body and error message.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBackend backend;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    backend = FakeBackend();
  });

  Future<void> withClient(
    Future<void> Function(FiretellClient client) body,
  ) =>
      backend.run(() async {
        final FiretellClient client =
            FiretellClient(jwt: fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;
        await body(client);
        client.destroy();
      });

  const String conversations = '/api/v1/call-center/conversations';

  final Map<String, (Future<Object?> Function(FiretellClient), Object?, String)>
      endpoints = {
    'POST /api/v1/call-center/calls': (
      (client) => client.initiateCallRest('1002', from: '1001'),
      {'to': '1002', 'from': '1001', 'type': 'audio'},
      'Failed to make call',
    ),
    'GET /api/v1/call-center/phone-numbers': (
      (client) => client.getPhoneNumbers(),
      null,
      'Failed to fetch phone numbers',
    ),
    'POST /api/v1/call-center/calls/call_1/transfer': (
      (client) => client.sendTransfer('call_1', '1002', reason: 'busy'),
      {'target': '1002', 'reason': 'busy'},
      'Failed to transfer call',
    ),
    'GET $conversations': (
      (client) => client.getConversations(),
      null,
      'Failed to fetch conversations',
    ),
    'GET $conversations/c%201': (
      (client) => client.getConversation('c 1'),
      null,
      'Failed to fetch conversation',
    ),
    'POST $conversations': (
      (client) => client.startConversation(
            const StartConversationPayload(
              from: '+2',
              clientNumber: '+1',
              body: 'Hi',
            ),
          ),
      isA<Map<String, dynamic>>()
          .having((body) => body['client_number'], 'client_number', '+1'),
      'Failed to start conversation',
    ),
    'PATCH $conversations/c1': (
      (client) => client.updateConversation(
            'c1',
            const UpdateConversationPayload(status: 'closed'),
          ),
      {'status': 'closed'},
      'Failed to update conversation',
    ),
    'PATCH $conversations/c1/read': (
      (client) => client.markConversationAsRead('c1'),
      null,
      'Failed to mark conversation as read',
    ),
    'GET $conversations/c1/messages': (
      (client) => client.getConversationMessages('c1'),
      null,
      'Failed to fetch conversation messages',
    ),
    'POST $conversations/c1/messages': (
      (client) => client.sendConversationMessage(
            'c1',
            const SendConversationMessagePayload(body: 'Hi'),
          ),
      isA<Map<String, dynamic>>().having((body) => body['body'], 'body', 'Hi'),
      'Failed to send message',
    ),
  };

  endpoints.forEach((String key, endpoint) {
    final (Future<Object?> Function(FiretellClient) call, Object? body, error) =
        endpoint;

    test('$key sends an authorized request', () async {
      backend.reply(key, <String, dynamic>{});
      await withClient((client) async {
        await call(client);
        final http.Request request = backend.lastRequest;
        expect('${request.method} ${request.url.path}', key);
        expect(request.headers['Authorization'], 'Bearer ${fakeJwt()}');
        expect(request.headers['Content-Type'], startsWith('application/json'));
        expect(request.body.isEmpty ? null : jsonDecode(request.body), body);
      });
    });

    test('$key reports the server message, else a default one', () async {
      await withClient((client) async {
        backend.reply(key, {'message': 'No credit'}, status: 402);
        await expectLater(
          () => call(client),
          throwsA(isA<Exception>().having(
              (e) => e.toString(), 'message', 'Exception: No credit')),
        );
        backend.replies[key] = http.Response('oops', 500);
        await expectLater(
          () => call(client),
          throwsA(isA<Exception>().having((e) => e.toString(), 'message',
              'Exception: HTTP 500: $error')),
        );
      });
    });
  });

  test('query parameters are sent only when set', () async {
    backend.reply('GET $conversations', <String, dynamic>{});
    await withClient((client) async {
      await client.getConversations();
      expect(backend.lastRequest.url.hasQuery, isFalse);
      await client.getConversations(
        const ListConversationsQuery(status: 'open', page: 2),
      );
      expect(
        backend.lastRequest.url.queryParameters,
        {'status': 'open', 'page': '2'},
      );
    });
  });

  test('transfer accepts an empty success body', () async {
    backend.replies['POST /api/v1/call-center/calls/call_1/transfer'] =
        http.Response('', 200);
    await withClient((client) => client.sendTransfer('call_1', '1002'));
  });
}
