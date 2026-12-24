import 'dart:async';
import 'dart:io';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:firetell_flutter_sdk/src/constants/signaling.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_signaling_server.dart';
import '../support/fake_web_rtc.dart';
import '../support/test_helpers.dart';

int _nowSec() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeWebRtc webRtc;
  late FakeSignalingServer server;
  late List<SignalingStatus> statuses;

  IncomingCall newCall({String? token, String? fallback}) {
    final IncomingCall call = IncomingCall.fromPush(
      iceServers: const <Map<String, dynamic>>[],
      fallbackTokenProvider: fallback == null ? null : () => fallback,
    )..callId = 'call_123';
    call.onSignaling.listen((({int attempt, int? closeCode, SignalingStatus status}) e) => statuses.add(e.status));
    return call;
  }

  /// Connects [call] and accepts it.
  Future<void> connectAnswered(IncomingCall call, String callToken) async {
    await call.connectSignaling(wsUrl: server.url, callToken: callToken);
    server.send('call.offer', data: <String, dynamic>{'sdp': 'v=0 offer'});
    await call.accept();
    await waitFor(() => server.events('call.answer').isNotEmpty);
  }

  setUp(() async {
    HttpOverrides.global = null; // the binding blocks real sockets
    webRtc = FakeWebRtc()..install();
    SignalingConfig.reset();
    SignalingConfig.reconnectBaseDelay = const Duration(milliseconds: 50);
    SignalingConfig.reconnectMaxDelay = const Duration(milliseconds: 200);
    SignalingConfig.authTimeout = const Duration(milliseconds: 500);
    statuses = <SignalingStatus>[];
    server = FakeSignalingServer();
    await server.start();
  });

  tearDown(() async {
    await server.stop();
    webRtc.uninstall();
    SignalingConfig.reset();
  });

  test('initial session.connect carries only call_token', () async {
    final String token = fakeJwt(expiresAtSeconds: _nowSec() + 3600);
    final IncomingCall call = newCall();
    await call.connectSignaling(wsUrl: server.url, callToken: token);

    expect(server.events('session.connect').single['data'], <String, String>{
      'call_token': token,
    });
    await call.destroy();
  });

  test('auth timeout when session.connected never arrives', () async {
    server.autoConnect = false;
    final IncomingCall call = newCall();
    await expectLater(
      call.connectSignaling(wsUrl: server.url, callToken: fakeJwt(expiresAtSeconds: _nowSec() + 3600)),
      throwsA(isA<TimeoutException>()),
    );
    await call.destroy();
  });

  test('unexpected drop → resumes with call_id + reconnect:true, flushes outbox',
      () async {
    final String token = fakeJwt(expiresAtSeconds: _nowSec() + 3600);
    final IncomingCall call = newCall();
    await connectAnswered(call, token);

    server.autoConnect = false; // hold the resume until we queued an event
    await server.dropLast(4001);
    await waitFor(() => call.isReconnecting);
    call.sendWsEvent('call.dtmf', <String, dynamic>{'digit': '5'});

    await waitFor(() => server.events('session.connect').length == 2);
    expect(server.events('session.connect').last['data'], <String, Object>{
      'call_token': token,
      'call_id': 'call_123',
      'reconnect': true,
    });
    expect(server.events('call.dtmf'), isEmpty); // still queued

    // Let the next attempt succeed
    server.autoConnect = true;
    await waitFor(() => statuses.contains(SignalingStatus.reconnected),
        timeout: const Duration(seconds: 8));

    expect(call.isReconnecting, isFalse);
    expect(statuses.first, SignalingStatus.reconnecting);
    await waitFor(() => server.events('call.dtmf').length == 1);
    expect(server.events('call.dtmf').single['data'], <String, String>{'digit': '5'});
    expect(call.callState, isNot(CallState.ended));
    await call.destroy();
  });

  test('close code 1000 → no reconnect, active call ends', () async {
    final IncomingCall call = newCall();
    final List<CallState> states = <CallState>[];
    call.onStateChange.listen((({Map<String, dynamic>? data, String? reason, CallState state}) e) => states.add(e.state));
    await connectAnswered(call, fakeJwt(expiresAtSeconds: _nowSec() + 3600));

    await server.dropLast(1000);
    await waitFor(() => call.callState == CallState.ended);

    expect(statuses, isEmpty);
    expect(server.events('session.connect').length, 1);
    expect(states, contains(CallState.ended));
  });

  test('reconnect window elapses → failed + call ended', () async {
    SignalingConfig.reconnectWindow = const Duration(milliseconds: 600);
    final IncomingCall call = newCall();
    String? endReason;
    call.onStateChange.listen((({Map<String, dynamic>? data, String? reason, CallState state}) e) {
      if (e.state == CallState.ended) endReason ??= e.reason;
    });
    await connectAnswered(call, fakeJwt(expiresAtSeconds: _nowSec() + 3600));

    server.acceptConnections = false;
    await server.dropLast(4001);

    await waitFor(() => statuses.contains(SignalingStatus.failed));
    expect(statuses.first, SignalingStatus.reconnecting);
    expect(call.callState, CallState.ended);
    expect(endReason, 'Signaling connection lost');
  });

  test('expired call_token → agent JWT used on resume', () async {
    final String expiredToken = fakeJwt(expiresAtSeconds: _nowSec() - 10);
    final String agentJwt = fakeJwt(expiresAtSeconds: _nowSec() + 3600, subject: 'agent_jwt');
    final IncomingCall call = newCall(fallback: agentJwt);
    await connectAnswered(call, expiredToken);

    await server.dropLast(4001);
    await waitFor(() => statuses.contains(SignalingStatus.reconnected));

    final List<Map<String, dynamic>> connects = server.events('session.connect');
    expect(connects.first['data']['call_token'], expiredToken);
    expect(connects.last['data']['call_token'], agentJwt);
    await call.destroy();
  });

  test('sends session.ping periodically; pong keeps connection alive',
      () async {
    SignalingConfig.pingInterval = const Duration(milliseconds: 100);
    SignalingConfig.idleTimeout = const Duration(milliseconds: 250);
    final IncomingCall call = newCall();
    await connectAnswered(call, fakeJwt(expiresAtSeconds: _nowSec() + 3600));

    await Future<void>.delayed(const Duration(milliseconds: 700));

    expect(server.events('session.ping').length, greaterThanOrEqualTo(4));
    expect(statuses, isEmpty);
    expect(server.events('session.connect').length, 1);
    await call.destroy();
  });

  test('no inbound traffic past idle timeout → reconnect', () async {
    SignalingConfig.pingInterval = const Duration(milliseconds: 100);
    SignalingConfig.idleTimeout = const Duration(milliseconds: 250);
    server.replyPong = false;
    final IncomingCall call = newCall();
    await connectAnswered(call, fakeJwt(expiresAtSeconds: _nowSec() + 3600));

    await waitFor(() => statuses.contains(SignalingStatus.reconnected));
    expect(server.events('session.connect').last['data']['reconnect'], true);
    await call.destroy();
  });

  test('destroy closes with 1000 and does not reconnect', () async {
    final IncomingCall call = newCall();
    await connectAnswered(call, fakeJwt(expiresAtSeconds: _nowSec() + 3600));
    final WebSocket ws = server.sockets.single;

    await call.destroy(sendHangup: true);
    await ws.done;

    expect(ws.closeCode, 1000);
    expect(server.events('call.hangup').length, 1);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(server.events('session.connect').length, 1);
    expect(statuses, isEmpty);
  });

  test('JwtDecoder.isExpired', () {
    expect(JwtDecoder.isExpired(fakeJwt(expiresAtSeconds: _nowSec() - 1)), isTrue);
    expect(JwtDecoder.isExpired(fakeJwt(expiresAtSeconds: _nowSec() + 10)), isTrue); // 30s skew
    expect(JwtDecoder.isExpired(fakeJwt(expiresAtSeconds: _nowSec() + 3600)), isFalse);
    expect(JwtDecoder.isExpired('garbage'), isFalse);
  });
}
