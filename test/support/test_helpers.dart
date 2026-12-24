import 'dart:async';
import 'dart:convert';

/// Unsigned JWT accepted by the SDK's decoder.
String fakeJwt({int expiresAtSeconds = 4102444800, String subject = 'agent_1'}) {
  String encode(Map<String, dynamic> part) =>
      base64Url.encode(utf8.encode(jsonEncode(part))).replaceAll('=', '');
  return '${encode(<String, dynamic>{'alg': 'HS256'})}.'
      '${encode(<String, dynamic>{
        'sub': subject,
        'domain': 'ws_test.firetell.app',
        'exp': expiresAtSeconds,
      })}.sig';
}

Future<void> waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final Stopwatch stopwatch = Stopwatch()..start();
  while (!condition()) {
    if (stopwatch.elapsed > timeout) {
      throw TimeoutException('condition not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
