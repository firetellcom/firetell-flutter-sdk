import 'dart:convert';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _fakeJwt() {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  return '${seg(<String, dynamic>{'alg': 'HS256', 'typ': 'JWT'})}.'
      '${seg(<String, dynamic>{'sub': 'agent_1', 'domain': 'ws_test.firetell.app', 'exp': 4102444800})}.'
      'sig';
}

const Map<String, Object> _turn = <String, Object>{
  'urls': <String>['turn:turn.firetell.app:3478'],
  'username': 'u1',
  'credential': 'c1',
};
const Map<String, Object> _turnFresh = <String, Object>{
  'urls': <String>['turn:turn.firetell.app:3478'],
  'username': 'u2',
  'credential': 'c2',
};
const Map<String, List<String>> _stun = <String, List<String>>{
  'urls': <String>['stun:stun.firetell.app:3478'],
};

/// Mock backend. Counts calls to `/api/v1/ice-servers`.
class _Backend {
  _Backend({
    required this.metadataTtl,
    this.refreshStatus = 200,
    this.refreshDelay = Duration.zero,
  });

  final Object? metadataTtl;
  final int refreshStatus;
  final Duration refreshDelay;
  int refreshCalls = 0;
  String? lastAuth;

  late final MockClient client = MockClient((http.Request req) async {
    switch (req.url.path) {
      case '/api/v1':
        return http.Response(
          jsonEncode(<String, Object?>{
            'ws_servers': <String>['wss://ws_test.firetell.app/ws'],
            'ice_servers': <Map<String, Object>>[_stun, _turn],
            'ice_servers_ttl': metadataTtl,
            'ice_servers_expires_at': '2000-01-01T00:00:00Z',
          }),
          200,
        );
      case '/api/v1/ice-servers':
        refreshCalls++;
        lastAuth = req.headers['Authorization'];
        await Future<void>.delayed(refreshDelay);
        if (refreshStatus != 200) return http.Response('boom', refreshStatus);
        return http.Response(
          jsonEncode(<String, Object>{
            'ice_servers': <Map<String, Object>>[_stun, _turnFresh],
            'ice_servers_ttl': 86400,
            'ice_servers_expires_at': '2000-01-01T00:00:00Z',
          }),
          200,
        );
      default:
        // SSE stream etc. — keep it failing quietly.
        return http.Response('', 404);
    }
  });

  Future<T> run<T>(Future<T> Function() body) =>
      http.runWithClient(body, () => client);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('FiretellClient ICE servers / TURN refresh', () {
    test('computes local expiry from ice_servers_ttl (ignores expires_at)',
        () async {
      final _Backend backend = _Backend(metadataTtl: 86400);
      await backend.run(() async {
        final DateTime before = DateTime.now();
        final FiretellClient client = FiretellClient(jwt: _fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;

        expect(client.iceServers, <Map<String, Object>>[_stun, _turn]);
        final DateTime exp = client.iceServersExpiresAt!;
        expect(
          exp.difference(before).inSeconds,
          inInclusiveRange(86400 - 5, 86400 + 5),
        );
        client.destroy();
      });
    });

    test('ttl null → no expiry, ensureIceServers never refreshes', () async {
      final _Backend backend = _Backend(metadataTtl: null);
      await backend.run(() async {
        final FiretellClient client = FiretellClient(jwt: _fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;

        expect(client.iceServersExpiresAt, isNull);
        final List<Map<String, dynamic>> servers = await client.ensureIceServers();
        expect(servers, <Map<String, Object>>[_stun, _turn]);
        expect(backend.refreshCalls, 0);
        client.destroy();
      });
    });

    test('valid > 6h → no refresh', () async {
      final _Backend backend = _Backend(metadataTtl: 86400);
      await backend.run(() async {
        final FiretellClient client = FiretellClient(jwt: _fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;

        await client.ensureIceServers();
        expect(backend.refreshCalls, 0);
        client.destroy();
      });
    });

    test('valid < 6h → refreshes once, concurrent calls share request',
        () async {
      final _Backend backend = _Backend(metadataTtl: 3600);
      await backend.run(() async {
        final FiretellClient client = FiretellClient(jwt: _fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;

        final List<List<Map<String, dynamic>>> results = await Future.wait(<Future<List<Map<String, dynamic>>>>[
          client.ensureIceServers(),
          client.ensureIceServers(),
          client.ensureIceServers(),
        ]);

        expect(backend.refreshCalls, 1);
        expect(backend.lastAuth, 'Bearer ${_fakeJwt()}');
        for (final List<Map<String, dynamic>> r in results) {
          expect(r, <Map<String, Object>>[_stun, _turnFresh]);
        }
        expect(
          client.iceServersExpiresAt!.difference(DateTime.now()).inHours,
          greaterThanOrEqualTo(23),
        );

        // Now fresh → no further refresh
        await client.ensureIceServers();
        expect(backend.refreshCalls, 1);
        client.destroy();
      });
    });

    test('ensureIceServers waits for in-flight metadata instead of STUN',
        () async {
      final _Backend backend = _Backend(metadataTtl: 86400);
      await backend.run(() async {
        final FiretellClient client = FiretellClient(jwt: _fakeJwt(), domain: 'ws_test.firetell.app');
        // Called before `ready` completes
        final List<Map<String, dynamic>> servers = await client.ensureIceServers();
        expect(servers, <Map<String, Object>>[_stun, _turn]);
        client.destroy();
      });
    });

    test('refresh error → no throw, keeps cached servers', () async {
      final _Backend backend = _Backend(metadataTtl: 3600, refreshStatus: 500);
      await backend.run(() async {
        final FiretellClient client = FiretellClient(jwt: _fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;

        expect(await client.refreshIceServers(), isFalse);
        final List<Map<String, dynamic>> servers = await client.ensureIceServers();
        expect(servers, <Map<String, Object>>[_stun, _turn]);
        client.destroy();
      });
    });

    test('refresh times out after 3s → no throw, keeps cached servers',
        () async {
      final _Backend backend = _Backend(
        metadataTtl: 3600,
        refreshDelay: const Duration(seconds: 10),
      );
      await backend.run(() async {
        final FiretellClient client = FiretellClient(jwt: _fakeJwt(), domain: 'ws_test.firetell.app');
        await client.ready;

        final Stopwatch sw = Stopwatch()..start();
        final List<Map<String, dynamic>> servers = await client.ensureIceServers();
        sw.stop();

        expect(servers, <Map<String, Object>>[_stun, _turn]);
        expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
        client.destroy();
      });
    });
  });

  group('IceServerCache', () {
    test('returns cached servers while valid', () async {
      await IceServerCache.save(
        <Map<String, dynamic>>[_stun, _turn],
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
      expect(await IceServerCache.load(), <Map<String, Object>>[_stun, _turn]);
    });

    test('drops expired TURN entries, keeps STUN', () async {
      await IceServerCache.save(
        <Map<String, dynamic>>[_stun, _turn],
        expiresAt: DateTime.now().subtract(const Duration(seconds: 1)),
      );
      expect(await IceServerCache.load(), <Map<String, List<String>>>[_stun]);
    });

    test('falls back to defaults when only expired TURN cached', () async {
      await IceServerCache.save(
        <Map<String, dynamic>>[_turn],
        expiresAt: DateTime.now().subtract(const Duration(seconds: 1)),
      );
      final List<Map<String, dynamic>> loaded = await IceServerCache.load();
      expect(loaded.length, 2);
      expect(loaded.first['urls'], contains('stun:stun.l.google.com:19302'));
    });

    test('no expiry → servers returned as-is', () async {
      await IceServerCache.save(<Map<String, dynamic>>[_stun, _turn]);
      expect(await IceServerCache.expiresAt(), isNull);
      expect(await IceServerCache.load(), <Map<String, Object>>[_stun, _turn]);
    });
  });
}
