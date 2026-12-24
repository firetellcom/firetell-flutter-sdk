import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads a call.ended event', () {
    final CallStatusEvent event = CallStatusEvent.fromJson(<String, dynamic>{
      'event': 'call.ended',
      'workspace_id': 'ws_1',
      'data': <String, dynamic>{
        'id': 'call_1',
        'call_id': 'call_1',
        'workspace_id': 'ws_1',
        'from': <String, dynamic>{
          'type': 'client',
          'number': '12025550143',
          'name': 'Lan',
          'avatar': null,
        },
        'to': <String, dynamic>{
          'type': 'agent',
          'number': 'agent.huy',
          'name': 'Huy',
          'avatar': null,
        },
        'type': 'audio',
        'direction': 'inbound',
        'status': 'completed',
        'start_time': '2026-08-14T08:32:13.819Z',
        'answer_time': '2026-08-14T08:32:28.140Z',
        'end_time': '2026-08-14T08:32:35.676Z',
        'duration': 22,
        'billsec': 7,
        'hangup_cause': 'NORMAL_CLEARING',
        'hangup_code': 200,
        'hangup_source': 'caller',
        'agent_id': 'ag_1',
      },
    });

    expect(event.callId, 'call_1');
    expect(event.workspaceId, 'ws_1');
    expect((event.callerNumber, event.callerName, event.callerAvatar),
        ('12025550143', 'Lan', null));
    expect((event.calleeNumber, event.calleeName, event.calleeAvatar),
        ('agent.huy', 'Huy', null));
    expect(event.isVideo, isFalse);
    expect((event.direction, event.status), ('inbound', 'completed'));
    expect(event.startTime, DateTime.utc(2026, 8, 14, 8, 32, 13, 819));
    expect(event.answerTime, DateTime.utc(2026, 8, 14, 8, 32, 28, 140));
    expect(event.endTime, DateTime.utc(2026, 8, 14, 8, 32, 35, 676));
    expect((event.duration, event.billableDuration), (22, 7));
    expect((event.hangupCause, event.hangupCode, event.hangupSource),
        ('NORMAL_CLEARING', 200, 'caller'));
    expect(event.agentId, 'ag_1');
  });

  test('reads a call.answered event: the call has not ended yet', () {
    final CallStatusEvent event = CallStatusEvent.fromJson(<String, dynamic>{
      'event': 'call.answered',
      'data': <String, dynamic>{
        'call_id': 'call_1',
        'status': 'active',
        'answer_time': '2026-08-14T08:32:28.140Z',
        'end_time': null,
        'duration': 0,
        'billsec': 0,
        'hangup_cause': null,
        'hangup_code': null,
        'hangup_source': null,
      },
    });

    expect((event.callId, event.status), ('call_1', 'active'));
    expect(event.answerTime, DateTime.utc(2026, 8, 14, 8, 32, 28, 140));
    expect(event.endTime, isNull);
    expect((event.hangupCause, event.hangupCode, event.hangupSource),
        (null, null, null));
  });

  test('missing fields do not throw', () {
    final CallStatusEvent event = CallStatusEvent.fromJson(<String, dynamic>{
      'event': 'call.ended',
      'data': <String, dynamic>{'id': 'call_1', 'answer_time': null},
    });

    expect(event.callId, 'call_1');
    expect(event.answerTime, isNull);
    expect(event.billableDuration, 0);
  });
}
