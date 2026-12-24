import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads a call.ring event', () {
    final CallRingEvent event = CallRingEvent.fromJson(<String, dynamic>{
      'event': 'call.ring',
      'call_id': 'call_1',
      'call_token': 'token_1',
      'ws_url': 'wss://ws_1.firetell.app/ws',
      'from': <String, dynamic>{
        'number': '+12025550143',
        'name': 'Lan',
        'avatar': null,
      },
      'to': <String, dynamic>{'number': '+18005550199', 'name': 'Support Team'},
      'is_transfer': false,
      'timestamp': '2026-07-30T16:07:00.000Z',
    });

    expect((event.callId, event.callToken), ('call_1', 'token_1'));
    expect(event.wsUrl, 'wss://ws_1.firetell.app/ws');
    expect((event.callerNumber, event.callerName, event.callerAvatar),
        ('+12025550143', 'Lan', null));
    expect((event.calleeNumber, event.calleeName),
        ('+18005550199', 'Support Team'));
    expect((event.isTransfer, event.isVideo), (false, false));
    expect(event.timestamp, DateTime.utc(2026, 7, 30, 16, 7));
  });

  test('missing fields do not throw', () {
    final CallRingEvent event =
        CallRingEvent.fromJson(<String, dynamic>{'call_id': 'call_1'});

    expect((event.callId, event.callToken, event.wsUrl), ('call_1', '', null));
    expect((event.callerNumber, event.callerName), ('', ''));
    expect(event.timestamp, isNull);
  });
}
