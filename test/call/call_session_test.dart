import 'dart:async';
import 'dart:io';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:firetell_flutter_sdk/src/constants/signaling.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_backend.dart';
import '../support/fake_signaling_server.dart';
import '../support/fake_web_rtc.dart';
import '../support/test_helpers.dart';

/// How [CallSession] reacts to server events and user actions.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeSignalingServer server;
  late FakeWebRtc webRtc;
  late IncomingCall call;
  late List<({CallState state, String? reason, Map<String, dynamic>? data})>
      events;

  setUp(() async {
    HttpOverrides.global = null; // the binding blocks real sockets
    server = FakeSignalingServer();
    webRtc = FakeWebRtc()..install();
    await server.start();
    call = IncomingCall.fromPush(iceServers: const <Map<String, dynamic>>[])..callId = 'call_1';
    events = <({Map<String, dynamic>? data, String? reason, CallState state})>[];
    call.onStateChange.listen(events.add);
    await call.connectSignaling(wsUrl: server.url, callToken: fakeJwt());
  });

  tearDown(() async {
    await call.destroy();
    await server.stop();
    webRtc.uninstall();
  });

  Future<void> receive(String event, [Map<String, dynamic> data = const <String, dynamic>{}]) {
    final int count = events.length;
    server.send(event, data: data);
    return waitFor(() => events.length > count);
  }

  Future<void> answer() async {
    await receive('call.offer', <String, dynamic>{'sdp': 'v=0 offer', 'type': 'offer'});
    await call.accept();
  }

  test('call.offer fills in the caller and rings', () async {
    await receive('call.offer', <String, dynamic>{
      'sdp': 'v=0 offer m=video 9',
      'type': 'offer',
      'from': <String, String>{'number': '+1555'},
      'from_name': 'Alice',
      'from_avatar': 'https://a/b.png',
      'is_transfer': true,
      'transfer_reason': 'busy',
    });
    expect(events.single.state, CallState.ringing);
    expect(call.callState, CallState.ringing);
    expect((call.from, call.fromName, call.fromAvatar),
        ('+1555', 'Alice', 'https://a/b.png'));
    expect((call.isVideo, call.isTransfer, call.transferReason),
        (true, true, 'busy'));

    await receive('call.offer', <String, dynamic>{'from': '+1666', 'is_video': false});
    expect((call.from, call.fromName, call.isVideo), ('+1666', 'Alice', false));

    // An offer without SDP keeps the one received before
    await call.accept();
    expect(
      webRtc.callsTo('setRemoteDescription').single.arguments['description'],
      <String, String>{'type': 'offer', 'sdp': 'v=0 offer m=video 9'},
    );
  });

  test('accept waits for the offer, and answers once', () async {
    final Future<void> firstTap = call.accept();
    await call.accept(); // a second tap
    await pumpEventQueue();
    expect(webRtc.callsTo('getUserMedia'), isEmpty);

    server.send('call.offer', data: <String, dynamic>{'sdp': 'v=0 offer'}); // no type
    await firstTap;
    expect(
      webRtc.callsTo('setRemoteDescription').single.arguments['description'],
      <String, String>{'type': 'offer', 'sdp': 'v=0 offer'},
    );
    await waitFor(() => server.events('call.answer').isNotEmpty);
    expect(server.events('call.answer'), hasLength(1));
  });

  test('accept gives up when the offer never arrives', () async {
    SignalingConfig.callerOfferTimeout = const Duration(milliseconds: 50);
    addTearDown(SignalingConfig.reset);
    await expectLater(call.accept(), throwsA(isA<TimeoutException>()));
    expect(call.callState, CallState.error);
  });

  test('accept stops waiting when the caller hangs up', () async {
    final Future<void> expectation = expectLater(call.accept(), throwsStateError);
    server.send('call.ended');
    await expectation;
    expect(call.callState, CallState.ended);
    expect(webRtc.callsTo('getUserMedia'), isEmpty);
  });

  test('an accepted call is active once media connects', () async {
    await answer();
    await pumpEventQueue();
    expect(events.last.state, CallState.answered);
    webRtc.emitIceState('connected');
    await waitFor(() => events.last.state == CallState.active);
    expect(events.map((({Map<String, dynamic>? data, String? reason, CallState state}) event) => event.state),
        <CallState>[CallState.ringing, CallState.answered, CallState.active]);
  });

  test('call.state cannot answer a ringing call', () async {
    await receive('call.offer', <String, dynamic>{'sdp': 'v=0 offer', 'type': 'offer'});
    server.send('call.state', data: <String, dynamic>{'state': 'active'});
    server.send('call.state', data: <String, dynamic>{'state': 'onhold'});
    await receive('call.camera');
    expect(call.callState, CallState.ringing);
    expect(call.active, isFalse);

    await call.accept();
    expect(call.active, isTrue);
    server.send('call.state', data: <String, dynamic>{'state': 'active'});
    await receive('call.camera');
    expect(call.callState, CallState.answered); // media is not connected yet
    webRtc.emitIceState('connected');
    await waitFor(() => call.callState == CallState.active);
  });

  test('a new offer does not make an answered call ring again', () async {
    await answer();
    server.send('call.offer', data: <String, dynamic>{'sdp': 'v=0 again', 'type': 'offer'});
    await receive('call.camera');
    expect(call.callState, CallState.answered);
    expect(call.active, isTrue);
  });

  test('a camera event keeps the call state', () async {
    await receive('call.camera', <String, dynamic>{'enabled': false});
    expect(events.last.data, <String, Object>{'event': 'camera', 'enabled': false});
    expect(call.callState, CallState.none);
  });

  for (final String event in <String>[
    'call.ended',
    'call.rejected',
    'call.canceled',
    'call.transferred',
  ]) {
    test('$event ends the call', () async {
      await receive(event);
      expect((events.last.state, events.last.reason), (CallState.ended, event));
    });
  }

  test('toggles report their new value', () async {
    await answer();
    final List<Object> changes = <Object>[];
    call.onMuteChange.listen((bool value) => changes.add(('mute', value)));
    call.onCameraChange.listen((bool value) => changes.add(('camera', value)));
    call.onSpeakerChange.listen((bool value) => changes.add(('speaker', value)));
    for (int i = 0; i < 2; i++) {
      await call.toggleMute();
      await call.toggleCamera();
      await call.toggleSpeaker();
      await pumpEventQueue();
    }
    expect(changes, <(String, bool)>[
      ('mute', true), ('camera', true), ('speaker', true), //
      ('mute', false), ('camera', false), ('speaker', false),
    ]);
  });

  test('uses the ICE servers it was created with', () async {
    final IncomingCall pushed = IncomingCall.fromPush(iceServers: const <Map<String, dynamic>>[
      <String, dynamic>{'urls': 'turn:push.example'},
    ])
      ..callId = 'call_2';
    await pushed.connectSignaling(wsUrl: server.url, callToken: fakeJwt());
    server.send('call.offer', data: <String, dynamic>{'sdp': 'v=0 offer', 'type': 'offer'});
    await waitFor(() => pushed.callState == CallState.ringing);
    await pushed.accept();
    expect(iceServersOf(webRtc), <Map<String, String>>[
      <String, String>{'urls': 'turn:push.example'},
    ]);
    await pushed.destroy();
  });

  test('actions need an active call', () async {
    expect(call.mute, throwsStateError);
    expect(call.unmute, throwsStateError);
    expect(() => call.sendDTMF('1'), throwsStateError);
    expect(() => call.transfer('1002'), throwsStateError);
    expect(call.unhold, throwsStateError);
    await call.hangup();
    await call.muteVideo();
    expect(events, isEmpty);
    expect(server.received, hasLength(1)); // session.connect only
  });

  test('hangup tells the server and ends', () async {
    await answer();
    await call.hangup();
    await waitFor(() => server.events('call.hangup').length == 1);
    await waitFor(() => events.isNotEmpty);
    expect(
      (events.last.state, events.last.reason),
      (CallState.ended, 'Local Hangup'),
    );
  });

  test('reject over WebSocket and over HTTP', () async {
    await call.reject();
    await waitFor(() => server.events('call.reject').length == 1);
    expect(call.callState, CallState.ended);

    final FakeBackend backend = FakeBackend();
    final IncomingCall pushed = IncomingCall.fromPush(iceServers: const <Map<String, dynamic>>[])..callId = 'call_2';
    await backend.run(
      () => pushed.rejectViaHttp(baseUrl: 'https://a.b', callToken: 'token_2'),
    );
    expect(backend.lastRequest.url.toString(),
        'https://a.b/api/v1/call-center/calls/call_2/reject');
    expect(backend.lastRequest.headers['Authorization'], 'Bearer token_2');
    expect(backend.lastRequest.body, '{"reason":"declined"}');
    expect(pushed.callState, CallState.ended);
  });
}
