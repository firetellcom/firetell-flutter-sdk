import 'dart:convert';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/test_helpers.dart';

/// Every server event reaches its public stream.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final Map<String, Stream<Object?> Function(FiretellClient)> streams = {
    'call.created': (client) => client.onCallCreated,
    'call.started': (client) => client.onCallStarted,
    'call.answered': (client) => client.onCallAnswered,
    'call.ended': (client) => client.onCallEnded,
    'call.canceled': (client) => client.onCallCanceled,
    'agent.state': (client) => client.onAgentState,
    'message.received': (client) => client.onMessageReceived,
    'message.sent': (client) => client.onMessageSent,
    'message.updated': (client) => client.onMessageUpdated,
    'conversation.updated': (client) => client.onConversationUpdated,
  };

  streams.forEach((String event, Stream<Object?> Function(FiretellClient) get) {
    test('SSE $event', () async {
      final FakeBackend backend = FakeBackend();
      await backend.run(() async {
        final FiretellClient client =
            FiretellClient(jwt: fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;
        await waitFor(() => backend.hasSseListener);
        final Future<Object?> received = get(client).first;
        backend.emitSse(event, {'id': 'x_1'});
        expect(await received, isNotNull);
        client.destroy();
      });
    });
  });

  Future<void> withClient(
    Future<void> Function(FiretellClient client, FakeBackend backend) body,
  ) async {
    final FakeBackend backend = FakeBackend();
    await backend.run(() async {
      final FiretellClient client =
          FiretellClient(jwt: fakeJwt(), domain: 'ws_test.firetell.app');
      await client.ready;
      await waitFor(() => backend.hasSseListener);
      await body(client, backend);
      client.destroy();
    });
  }

  test('SSE limit exceeded reports an error and ends the session', () async {
    await withClient((client, backend) async {
      final Future<Object> error = client.onError.first;
      final Future<Session?> session = client.onSession.first;
      backend.emitSse('system.error',
          {'code': 'SSE_LIMIT_EXCEEDED', 'message': 'Too many devices'});
      expect((await error).toString(), 'Exception: Too many devices');
      expect(await session, isNull);
      expect(client.session, isNull);
      await waitFor(() => !client.isConnected);
    });
  });

  test('push payloads are accepted flat, nested and JSON-encoded', () async {
    await withClient((client, backend) async {
      final List<String> bodies = <String>[];
      client.onMessageReceived.listen((event) => bodies.add(event.body));
      Map<String, dynamic> message(String body) =>
          {'event': 'message.received', 'id': 'm_1', 'body': body};

      expect(client.handlePushEvent(message('flat')), isTrue);
      expect(client.handlePushEvent({'data': message('nested')}), isTrue);
      expect(
        client.handlePushEvent({'data': jsonEncode(message('encoded'))}),
        isTrue,
      );
      expect(client.handlePushEvent({'event': 'call.ended'}), isFalse);
      expect(client.handlePushEvent({'data': 'not json'}), isFalse);
      await pumpEventQueue();
      expect(bodies, ['flat', 'nested', 'encoded']);

      final Future<ConversationUpdatedEvent> updated =
          client.onConversationUpdated.first;
      expect(
        client.handlePushEvent({'event': 'conversation.updated', 'id': 'c_1'}),
        isTrue,
      );
      await updated;
    });
  });
}
