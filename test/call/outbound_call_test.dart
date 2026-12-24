import 'dart:async';
import 'dart:io';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:firetell_flutter_sdk/src/constants/signaling.dart';
import 'package:flutter/src/services/message_codec.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/fake_signaling_server.dart';
import '../support/fake_web_rtc.dart';
import '../support/test_helpers.dart';

/// What happens to an outbound call before and after the callee answers.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBackend backend;
  late FakeSignalingServer server;
  late FakeWebRtc webRtc;
  late List<({CallState state, String? reason, Map<String, dynamic>? data})>
      events;

  setUp(() async {
    HttpOverrides.global = null; // the binding blocks real sockets
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SignalingConfig.reset();
    backend = FakeBackend();
    server = FakeSignalingServer();
    webRtc = FakeWebRtc()..install();
    events = <({Map<String, dynamic>? data, String? reason, CallState state})>[];
    await server.start();
    backend.reply('POST /api/v1/call-center/calls', <String, String>{
      'call_id': 'call_1',
      'call_token': 'token_1',
      'ws_url': server.url,
    });
  });

  tearDown(() async {
    SignalingConfig.reset();
    await server.stop();
    webRtc.uninstall();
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

  Future<void> withCall(
    Future<void> Function(OutboundCall call, FiretellClient client) body,
  ) =>
      withClient((FiretellClient client) async {
        final OutboundCall call = await client.makeOutboundCall(to: '1002');
        call.onStateChange.listen(events.add);
        await body(call, client);
      });

  List<CallState> states() => events.map((({Map<String, dynamic>? data, String? reason, CallState state}) event) => event.state).toList();

  List<Object?> remoteDescriptions() => webRtc
      .callsTo('setRemoteDescription')
      .map((MethodCall change) => change.arguments['description'])
      .toList();

  Future<void> expectEnded(FiretellClient client) async {
    await waitFor(() => client.activeCalls.isEmpty);
    await waitFor(() => webRtc.callsTo('trackDispose').isNotEmpty ||
        webRtc.callsTo('streamDispose').isNotEmpty);
  }

  test('an SDP is applied before the answer, with it and after it', () async {
    await withCall((OutboundCall call, FiretellClient client) async {
      // Before the callee answers
      server.send('call.state', data: <String, dynamic>{'state': 'RINGING'});
      server.send('call.sdp', data: <String, dynamic>{'sdp': 'v=0 early'});
      await waitFor(() => remoteDescriptions().length == 1);
      // Once answered
      server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
      server.send('call.held', data: <String, dynamic>{
        'sdp': <String, String>{'type': 'offer', 'sdp': 'v=0 held'},
      });
      await waitFor(() => call.isHold);
      server.send('call.unheld', data: <String, dynamic>{'sdp': 'v=0 unheld'});
      await waitFor(() => remoteDescriptions().length == 4);
      expect(states(), <CallState>[
        CallState.ringing,
        CallState.answered,
        CallState.onHold,
        CallState.active,
      ]);
      expect(remoteDescriptions(), <Map<String, String>>[
        <String, String>{'type': 'pranswer', 'sdp': 'v=0 early'},
        <String, String>{'type': 'answer', 'sdp': 'v=0 answer'},
        <String, String>{'type': 'offer', 'sdp': 'v=0 held'},
        <String, String>{'type': 'answer', 'sdp': 'v=0 unheld'},
      ]);
    });
  });

  group('call.state', () {
    test('follows the call forward, never back', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        for (final String state in <String>['initiated', 'trying', 'ringing']) {
          server.send('call.state', data: <String, dynamic>{'state': state});
        }
        await waitFor(() => events.length == 3);
        webRtc.emitIceState('connected');
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => call.callState == CallState.active);
        for (final String state in <String>[
          'ringing', // late
          'onhold',
          'active',
          'held',
          'answered',
        ]) {
          server.send('call.state', data: <String, dynamic>{'state': state});
        }
        await waitFor(() => events.length == 9);
        expect(states(), <CallState>[
          CallState.initiated,
          CallState.trying,
          CallState.ringing,
          CallState.answered,
          CallState.active,
          CallState.onHold,
          CallState.active,
          CallState.onHold,
          CallState.active,
        ]);
      });
    });

    test('an unknown state leaves the call as it is', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        server.send('call.state', data: <String, dynamic>{'state': 'queued'});
        server.send('call.camera'); // marks that the state was handled
        await waitFor(() => events.isNotEmpty);
        expect(call.callState, CallState.initiated);

        await call.hangup();
        await waitFor(() => server.events('call.hangup').isNotEmpty);
        await expectEnded(client);
      });
    });

    for (final (String state, CallState expected) in <(String, CallState)>[
      ('ended', CallState.ended),
      ('completed', CallState.ended),
      ('canceled', CallState.cancel),
    ]) {
      test('$state ends the call and releases the microphone', () async {
        await withCall((OutboundCall call, FiretellClient client) async {
          server.send('call.state', data: <String, dynamic>{'state': state});
          await expectEnded(client);
          expect(states(), <CallState>[expected]);
          expect(call.active, isFalse);
          expect(server.events('call.hangup'), isEmpty);
        });
      });
    }
  });

  test('uses the ICE servers held by the client', () async {
    await withClient((FiretellClient client) async {
      client.iceServers = <Map<String, dynamic>>[
        <String, dynamic>{'urls': 'turn:client.example'},
      ];
      await client.makeOutboundCall(to: '1002');
      expect(iceServersOf(webRtc), <Map<String, String>>[
        <String, String>{'urls': 'turn:client.example'},
      ]);
    });
  });

  group('answer', () {
    test('early media does not replace the real answer', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        server.send('call.sdp', data: <String, dynamic>{'sdp': 'v=0 early'});
        await waitFor(() => remoteDescriptions().length == 1);
        expect(call.callState, CallState.initiated);

        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => remoteDescriptions().length == 2);
        expect(remoteDescriptions(), <Map<String, String>>[
          <String, String>{'type': 'pranswer', 'sdp': 'v=0 early'},
          <String, String>{'type': 'answer', 'sdp': 'v=0 answer'},
        ]);
      });
    });

    test('a waiting sound that arrives after the answer is ignored', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        server.send('call.sdp', data: <String, dynamic>{'sdp': 'v=0 late'});
        server.send('call.held', data: <String, dynamic>{'sdp': 'v=0 held'});
        await waitFor(() => remoteDescriptions().length == 2);
        expect(remoteDescriptions(), <Map<String, String>>[
          <String, String>{'type': 'answer', 'sdp': 'v=0 answer'},
          <String, String>{'type': 'answer', 'sdp': 'v=0 held'},
        ]);
      });
    });

    test('answered first: active once media connects', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => states().contains(CallState.answered));
        await pumpEventQueue();
        expect(states(), <CallState>[CallState.answered]);
        webRtc.emitIceState('connected');
        await waitFor(() => states().contains(CallState.active));
        webRtc.emitIceState('completed');
        await pumpEventQueue();
        expect(states(), <CallState>[CallState.answered, CallState.active]);
      });
    });

    test('media connected first: active once answered', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        webRtc.emitIceState('connected');
        await pumpEventQueue();
        expect(states(), isEmpty);
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => states().contains(CallState.active));
        expect(states(), <CallState>[CallState.answered, CallState.active]);
      });
    });

    test('call.state cannot answer the call', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        webRtc.emitIceState('connected');
        server.send('call.state', data: <String, dynamic>{'state': 'answered'});
        server.send('call.camera'); // marks that the state was handled
        await waitFor(() => events.isNotEmpty);
        expect(call.callState, CallState.initiated);

        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => call.callState == CallState.active);
        expect(remoteDescriptions(), <Map<String, String>>[
          <String, String>{'type': 'answer', 'sdp': 'v=0 answer'},
        ]);
      });
    });

    test('a repeated answer changes nothing', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        webRtc.emitIceState('connected');
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => call.callState == CallState.active);
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        server.send('call.camera'); // marks that the answer was handled
        await waitFor(() => events.length == 3);
        expect(states(),
            <CallState>[CallState.answered, CallState.active, CallState.active]);
      });
    });

    test('a refused answer ends the call', () async {
      webRtc.refusedSdpType = 'answer';
      await withCall((OutboundCall call, FiretellClient client) async {
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await expectEnded(client);
        expect(events.last.state, CallState.error);
        await waitFor(() => server.events('call.hangup').isNotEmpty);
      });
    });
  });

  group('ringback', () {
    late List<bool> ringback;

    Future<void> withRingback(
      Future<void> Function(OutboundCall call) body,
    ) =>
        withCall((OutboundCall call, FiretellClient client) async {
          ringback = <bool>[call.isRingbackNeeded.value];
          call.isRingbackNeeded.addListener(
              () => ringback.add(call.isRingbackNeeded.value));
          await pumpEventQueue();
          expect(ringback, <bool>[true]);
          await body(call);
        });

    test('stops when the network sends audio', () async {
      await withRingback((OutboundCall call) async {
        server.send('call.sdp', data: <String, dynamic>{'sdp': 'v=0 early'});
        await waitFor(() => ringback.length == 2);
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => call.callState == CallState.answered);
        await pumpEventQueue();
        expect(ringback, <bool>[true, false]);
      });
    });

    test('goes on when that audio is refused', () async {
      webRtc.refusedSdpType = 'pranswer';
      await withRingback((OutboundCall call) async {
        server.send('call.sdp', data: <String, dynamic>{'sdp': 'v=0 early'});
        await waitFor(() => remoteDescriptions().isNotEmpty);
        await pumpEventQueue();
        expect(ringback, <bool>[true]);
      });
    });

    test('stops when the callee answers', () async {
      await withRingback((OutboundCall call) async {
        server.send('call.answered', data: <String, dynamic>{'sdp': 'v=0 answer'});
        await waitFor(() => ringback.length == 2);
        expect(ringback, <bool>[true, false]);
      });
    });

    test('stops when the call ends', () async {
      await withRingback((OutboundCall call) async {
        await call.hangup();
        await waitFor(() => ringback.length == 2);
        expect(ringback, <bool>[true, false]);
      });
    });
  });

  group('failure', () {
    test('a failed media connection ends the call', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        webRtc.emitIceState('disconnected');
        await pumpEventQueue();
        expect(call.callState, CallState.initiated); // it may still recover

        webRtc.emitIceState('failed');
        await expectEnded(client);
        expect((events.last.state, events.last.reason),
            (CallState.error, 'Media connection failed'));
        await waitFor(() => server.events('call.hangup').isNotEmpty);
      });
    });

    test('session.error ends the call', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        server.send('session.error', data: <String, dynamic>{'message': 'Bad token'});
        await expectEnded(client);
        expect(states(), <CallState>[CallState.error]);
        expect(events.last.reason, 'Bad token');
      });
    });

    test('call.transferred ends the call once', () async {
      await withCall((OutboundCall call, FiretellClient client) async {
        await call.transfer('1003');
        server.send('call.state', data: <String, dynamic>{'state': 'ringing'}); // late
        server.send('call.transferred');
        await expectEnded(client);
        expect(states(), <CallState>[CallState.ended]);
      });
    });
  });

  group('setup', () {
    test('a rejected call token fails at once', () async {
      server.autoConnect = false;
      await withClient((FiretellClient client) async {
        final Future<CallSession> pending = client.makeOutboundCall(to: '1002');
        final Future<void> expectation = expectLater(
          pending,
          throwsA(isA<StateError>()
              .having((StateError error) => error.message, 'message', 'Bad token')),
        );
        await waitFor(() => server.events('session.connect').isNotEmpty);
        server.send('session.error', data: <String, dynamic>{'message': 'Bad token'});
        await expectation;
        await expectEnded(client);
      });
    });

    test('a call canceled while connecting never sends its offer', () async {
      server.autoConnect = false;
      await withClient((FiretellClient client) async {
        final Future<void> expectation = expectLater(
          client.makeOutboundCall(to: '1002'),
          throwsStateError,
        );
        await waitFor(() => server.events('session.connect').isNotEmpty);
        await client.activeCalls['call_1']!.hangup();
        await expectation;
        await expectEnded(client);
        expect(server.events('call.offer'), isEmpty);
      });
    });

    test('closing the client while the microphone opens stops the call',
        () async {
      final Completer<void> prompt = Completer<void>();
      webRtc.microphonePrompt = prompt.future;
      await withClient((FiretellClient client) async {
        final Future<void> expectation = expectLater(
          client.makeOutboundCall(to: '1002'),
          throwsStateError,
        );
        await waitFor(() => webRtc.callsTo('getUserMedia').isNotEmpty);
        client.destroy();
        prompt.complete();
        await expectation;
        await waitFor(() => webRtc.callsTo('streamDispose').isNotEmpty);
        expect(backend.requests, isEmpty);
      });
    });

    test('closing the client during the REST call stops the call', () async {
      final Completer<void> reply = Completer<void>();
      backend.replyGate = reply.future;
      await withClient((FiretellClient client) async {
        final Future<void> expectation = expectLater(
          client.makeOutboundCall(to: '1002'),
          throwsStateError,
        );
        await waitFor(() => backend.requests.isNotEmpty);
        client.destroy();
        reply.complete();
        await expectation;
        expect(server.received, isEmpty);
      });
    });

    test('waits for the user to answer the microphone prompt', () async {
      SignalingConfig.outboundStepTimeout = const Duration(milliseconds: 200);
      final Completer<void> prompt = Completer<void>();
      webRtc.microphonePrompt = prompt.future;
      await withClient((FiretellClient client) async {
        final Future<CallSession> pending = client.makeOutboundCall(to: '1002');
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(backend.requests, isEmpty);

        prompt.complete();
        await pending;
        expect(client.activeCalls, isNotEmpty);
      });
    });

    test('does not wait for more candidates than needed', () async {
      webRtc.completesGathering = false;
      await withClient((FiretellClient client) async {
        final Future<CallSession> pending = client.makeOutboundCall(to: '1002');
        await waitFor(() => webRtc.callsTo('setLocalDescription').isNotEmpty);
        await pumpEventQueue();
        webRtc.emitCandidate('candidate:1 typ host');
        await pumpEventQueue();
        expect(webRtc.callsTo('getLocalDescription'), isEmpty);

        webRtc.emitCandidate('candidate:2 typ srflx');
        await waitFor(
          () => webRtc.callsTo('getLocalDescription').isNotEmpty,
          timeout: const Duration(seconds: 1), // well before gathering gives up
        );
        await pending;
      });
    });
  });
}
