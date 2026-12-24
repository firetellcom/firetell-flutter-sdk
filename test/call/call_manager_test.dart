import 'dart:io';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_backend.dart';
import '../support/fake_signaling_server.dart';
import '../support/fake_web_rtc.dart';
import '../support/test_helpers.dart';

/// Whole call flows through [FiretellClient]: REST, SSE, WebSocket and WebRTC.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBackend backend;
  late FakeSignalingServer server;
  late FakeWebRtc webRtc;

  setUp(() async {
    HttpOverrides.global = null; // the binding blocks real sockets
    SharedPreferences.setMockInitialValues({});
    backend = FakeBackend();
    server = FakeSignalingServer();
    webRtc = FakeWebRtc()..install();
    await server.start();
    backend.reply('POST /api/v1/call-center/calls', {
      'call_id': 'call_1',
      'call_token': 'token_1',
      'ws_url': server.url,
    });
  });

  tearDown(() async {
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
        await waitFor(() => backend.hasSseListener);
        await body(client);
        client.destroy();
      });

  Map<String, dynamic> ring() => {
        'call_id': 'call_2',
        'call_token': 'token_2',
        'ws_url': server.url,
        'from': {'number': '+15550001', 'name': 'Alice'},
        'to': {'number': '1001'},
      };

  test('outbound: offer first, then REST, WebSocket and call.offer', () async {
    await withClient((client) async {
      final CallSession call =
          await client.makeOutboundCall(to: '1002', from: '1001');
      final List<CallState> states = <CallState>[];
      call.onStateChange.listen((event) => states.add(event.state));

      expect(call.callId, 'call_1');
      expect(call.callState, CallState.initiated);
      expect(client.activeCalls, {'call_1': call});
      expect(
        webRtc.methodNames,
        containsAllInOrder([
          'createPeerConnection',
          'getUserMedia',
          'addTrack',
          'createOffer',
          'setLocalDescription',
          'getLocalDescription',
        ]),
      );
      await waitFor(() => server.events('call.offer').isNotEmpty);
      expect(server.received.map((message) => message['event']),
          ['session.connect', 'call.offer']);
      expect(server.received.first['data'], {'call_token': 'token_1'});
      expect(server.received.last['data'], {'sdp': FakeWebRtc.localSdp});

      server.send('call.answered', data: {'sdp': 'v=0 answer'});
      await waitFor(() => states.contains(CallState.answered));
      expect(call.callState, CallState.answered);
      webRtc.emitIceState('connected');
      await waitFor(() => states.contains(CallState.active));
      await waitFor(
          () => webRtc.callsTo('setRemoteDescription').isNotEmpty);
      expect(
        webRtc.callsTo('setRemoteDescription').single.arguments['description'],
        {'sdp': 'v=0 answer', 'type': 'answer'},
      );

      final List<MediaStream?> remoteStreams = <MediaStream?>[];
      call.onRemoteStream.listen(remoteStreams.add);
      webRtc.emitRemoteTrack();
      await waitFor(() => remoteStreams.isNotEmpty);
      expect(call.remoteStream?.id, 'remote_1');

      server.send('call.ended', data: {'reason': 'normal'});
      await waitFor(() => states.contains(CallState.ended));
      expect(call.active, isFalse);
      expect(call.localStream, isNull);
      expect(call.remoteStream, isNull);
      expect(webRtc.methodNames,
          containsAll(['peerConnectionClose', 'trackDispose', 'streamDispose']));
    });
  });

  test('outbound: denied microphone fails before the REST call', () async {
    webRtc.denyMicrophone = true;
    await withClient((client) async {
      await expectLater(client.makeOutboundCall(to: '1002'), throwsA(anything));
      expect(backend.requests, isEmpty);
      await waitFor(() => webRtc.callsTo('peerConnectionClose').isNotEmpty);
    });
  });

  test('in-call controls reach the media and the server', () async {
    await withClient((client) async {
      final CallSession call = await client.makeOutboundCall(to: '1002', isVideo: true);

      await call.mute();
      await call.unmute();
      await call.muteVideo();
      await call.unmuteVideo();
      await call.setSpeakerphoneOn(true);
      call.sendDTMF('5');
      await call.onhold();
      expect(call.isHold, isTrue);
      await call.unhold();
      expect(call.callState, CallState.active);

      await waitFor(() => server.events('call.unhold').isNotEmpty);
      expect(server.received.skip(2), [
        {'event': 'call.mute', 'data': {'muted': true}},
        {'event': 'call.mute', 'data': {'muted': false}},
        {'event': 'call.camera', 'data': {'muted': true}},
        {'event': 'call.camera', 'data': {'muted': false}},
        {'event': 'call.dtmf', 'data': {'digit': '5', 'duration': 250}},
        {'event': 'call.hold', 'data': {'sdp': FakeWebRtc.localSdp}},
        {'event': 'call.unhold', 'data': {'sdp': FakeWebRtc.localSdp}},
      ]);
      expect(
        webRtc.callsTo('mediaStreamTrackSetEnable').map((MethodCall change) =>
            (change.arguments['trackId'], change.arguments['enabled'])),
        [
          ('local_audio', false),
          ('local_audio', true),
          ('local_video', false),
          ('local_video', true),
        ],
      );
      expect(
        webRtc.callsTo('rtpTransceiverSetDirection').map(
            (MethodCall change) => change.arguments['direction']),
        ['sendonly', 'sendrecv'],
      );

      await call.hangup();
      await waitFor(() => !call.isSpeakerOn);
      await waitFor(() => server.events('call.hangup').isNotEmpty);
      expect(
        webRtc.callsTo('enableSpeakerphone').map(
            (MethodCall change) => change.arguments['enable']),
        [true, false],
      );
    });
  });

  test('incoming: SSE ring opens a session that can be accepted', () async {
    await withClient((client) async {
      final List<CallRingParams> rings = <CallRingParams>[];
      client.onCallRing.listen(rings.add);
      backend.emitSse('call.ring', ring());
      await waitFor(() => server.events('session.connect').isNotEmpty);

      expect(rings.single.callerName, 'Alice');
      final IncomingCall call =
          client.activeCalls['call_2']! as IncomingCall;
      expect((call.from, call.to, call.fromName), ('+15550001', '1001', 'Alice'));

      server.send('call.offer', data: {
        'sdp': {'type': 'offer', 'sdp': 'v=0 offer a=setup:actpass'},
      });
      await waitFor(() => call.callState == CallState.ringing);
      await call.accept();

      await waitFor(() => server.events('call.answer').isNotEmpty);
      expect(server.events('call.answer').single['data'],
          {'sdp': FakeWebRtc.localSdp});
      expect(
        webRtc.methodNames,
        containsAllInOrder(
            ['setRemoteDescription', 'createAnswer', 'setLocalDescription']),
      );
    });
  });

  for (final String event in <String>['call.ended', 'call.canceled']) {
    test('SSE $event closes and forgets the call', () async {
      await withClient((client) async {
        backend.emitSse('call.ring', ring());
        await waitFor(() => server.events('session.connect').isNotEmpty);
        final CallSession call = client.activeCalls['call_2']!;

        backend.emitSse(event, {'call_id': 'call_2'});
        await waitFor(() => client.activeCalls.isEmpty);
        expect(call.callState, CallState.ended);
      });
    });
  }

  test('hanging up locally forgets the call', () async {
    await withClient((client) async {
      final CallSession call = await client.makeOutboundCall(to: '1002');
      expect(client.activeCalls, {'call_1': call});

      await call.hangup();
      await waitFor(() => client.activeCalls.isEmpty);
    });
  });

  test('a call that cannot connect is forgotten', () async {
    server.acceptConnections = false;
    await withClient((client) async {
      await expectLater(client.makeOutboundCall(to: '1002'), throwsA(anything));
      await waitFor(() => client.activeCalls.isEmpty);

      await expectLater(
        client.createCallSession(
          callToken: 'token_2',
          wsUrl: server.url,
          callId: 'call_2',
        ),
        throwsA(anything),
      );
      await waitFor(() => client.activeCalls.isEmpty);
    });
  });

  test('a call announced by SSE and by a push is opened once', () async {
    await withClient((client) async {
      backend.emitSse('call.ring', ring());
      await waitFor(() => client.activeCalls.isNotEmpty);
      final CallSession call = await client
          .handlePushIncomingCall(CallRingParams.fromSseData(ring(), callId: 'call_2'));

      expect(client.activeCalls, {'call_2': call});
      await waitFor(() => server.events('session.connect').isNotEmpty);
      await pumpEventQueue();
      expect(server.events('session.connect'), hasLength(1));
    });
  });

  test('a ring without a token waits for the push', () async {
    await withClient((client) async {
      final List<CallRingParams> rings = <CallRingParams>[];
      client.onCallRing.listen(rings.add);
      backend.emitSse('call.ring', ring()..remove('call_token'));
      await waitFor(() => rings.isNotEmpty);
      expect(client.activeCalls, isEmpty);
    });
  });

  test('push call without ws_url uses the workspace WebSocket server',
      () async {
    backend.webSocketServers = <String>[server.url];
    await withClient((client) async {
      final CallSession call = await client.handlePushIncomingCall(
        CallRingParams.fromFcmData(
            const {'call_id': 'call_3', 'call_token': 'token_3'}),
      );
      expect(client.activeCalls['call_3'], call);
      expect(server.received.single['data'], {'call_token': 'token_3'});
    });
  });

  test('sendTransfer uses the WebSocket for an active call', () async {
    await withClient((client) async {
      final CallSession call = await client.makeOutboundCall(to: '1002');
      await client.sendTransfer('call_1', '1003', reason: 'busy');
      await waitFor(() => server.events('call.transfer').isNotEmpty);
      expect(server.events('call.transfer').single['data'],
          {'target': '1003', 'reason': 'busy'});
      expect(call.callState, CallState.ended);
    });
  });
}
