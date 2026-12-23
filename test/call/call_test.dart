import 'dart:io';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_backend.dart';
import '../support/fake_signaling_server.dart';
import '../support/fake_web_rtc.dart';
import '../support/test_helpers.dart';

/// How [Call] reacts to server events and user actions.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeSignalingServer server;
  late FakeWebRtc webRtc;
  late Call call;
  late List<({CallState state, String? reason, Map<String, dynamic>? data})>
      events;

  setUp(() async {
    HttpOverrides.global = null; // the binding blocks real sockets
    server = FakeSignalingServer();
    webRtc = FakeWebRtc()..install();
    await server.start();
    call = Call(iceServers: const [])..callId = 'call_1';
    events = [];
    call.onStateChange.listen(events.add);
    await call.connectSignaling(server.url, fakeJwt());
  });

  tearDown(() async {
    await call.destroy();
    await server.stop();
    webRtc.uninstall();
  });

  Future<void> receive(String event, [Map<String, dynamic> data = const {}]) {
    final int count = events.length;
    server.send(event, data: data);
    return waitFor(() => events.length > count);
  }

  List<Object?> remoteDescriptions() => webRtc
      .callsTo('setRemoteDescription')
      .map((change) => change.arguments['description'])
      .toList();

  test('call.offer fills in the caller and rings', () async {
    await receive('call.offer', {
      'sdp': 'v=0 offer m=video 9',
      'type': 'offer',
      'from': {'number': '+1555'},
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
    expect(call.remoteDescription?.type, 'offer');
    expect(call.remoteDescription?.sdp, 'v=0 offer m=video 9');

    await receive('call.offer', {'from': '+1666', 'is_video': false});
    expect((call.from, call.fromName, call.isVideo), ('+1666', 'Alice', false));
    expect(call.remoteDescription, isNotNull);
  });

  test('every event that carries an SDP applies it', () async {
    await call.prepareOffer();
    await receive('call.held', {
      'sdp': {'type': 'offer', 'sdp': 'v=0 held'},
    });
    expect((events.last.state, call.isHold), (CallState.onHold, true));
    await receive('call.unheld', {'sdp': 'v=0 unheld'});
    expect((events.last.state, call.isHold), (CallState.active, false));
    server.send('call.sdp', data: {'sdp': 'v=0 early'});
    await receive('call.state', {'state': 'RINGING', 'sdp': 'v=0 state'});
    expect(events.last.state, CallState.ringing);
    await waitFor(() => remoteDescriptions().length == 4);
    expect(remoteDescriptions(), [
      {'type': 'offer', 'sdp': 'v=0 held'},
      {'type': 'answer', 'sdp': 'v=0 unheld'},
      {'type': 'answer', 'sdp': 'v=0 early'},
      {'type': 'answer', 'sdp': 'v=0 state'},
    ]);
  });

  test('call.state maps every server state', () async {
    const Map<String, CallState> states = {
      'initiated': CallState.initiated,
      'trying': CallState.trying,
      'ringing': CallState.ringing,
      'answered': CallState.active,
      'active': CallState.active,
      'onhold': CallState.onHold,
      'held': CallState.onHold,
      'ended': CallState.ended,
      'completed': CallState.ended,
      'canceled': CallState.cancel,
      'unknown': CallState.none,
    };
    for (final MapEntry<String, CallState> entry in states.entries) {
      await receive('call.state', {'state': entry.key});
      expect(events.last.state, entry.value, reason: entry.key);
    }
  });

  test('camera and session errors keep the call state', () async {
    await receive('call.camera', {'enabled': false});
    expect(events.last.data, {'event': 'camera', 'enabled': false});
    await receive('session.error', {'message': 'Bad token'});
    expect(events.last.state, CallState.error);
    expect(events.last.reason, 'Bad token');
    await receive('session.error');
    expect(events.last.reason, 'Session error');
    expect(call.callState, CallState.none);
  });

  for (final String event in <String>[
    'call.ended',
    'call.rejected',
    'call.canceled',
  ]) {
    test('$event ends the call', () async {
      await receive(event);
      expect((events.last.state, events.last.reason), (CallState.ended, event));
    });
  }

  test('toggles report their new value', () async {
    await call.prepareOffer();
    final List<Object> changes = <Object>[];
    call.onMuteChange.listen((value) => changes.add(('mute', value)));
    call.onCameraChange.listen((value) => changes.add(('camera', value)));
    call.onSpeakerChange.listen((value) => changes.add(('speaker', value)));
    for (int i = 0; i < 2; i++) {
      await call.toggleMute();
      await call.toggleCamera();
      await call.toggleSpeaker();
      await pumpEventQueue();
    }
    expect(changes, [
      ('mute', true), ('camera', true), ('speaker', true), //
      ('mute', false), ('camera', false), ('speaker', false),
    ]);
  });

  test('actions need an active call', () async {
    expect(call.mute, throwsStateError);
    expect(call.unmute, throwsStateError);
    expect(() => call.sendDTMF('1'), throwsStateError);
    expect(() => call.transfer('1002'), throwsStateError);
    expect(call.unhold, throwsStateError);
    expect(call.accept, throwsStateError);
    await call.hangup();
    await call.muteVideo();
    expect(events, isEmpty);
    expect(server.received, hasLength(1)); // session.connect only
  });

  test('hangup tells the server and ends', () async {
    await call.prepareOffer();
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
    final Call pushed = Call(iceServers: const [])..callId = 'call_2';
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
