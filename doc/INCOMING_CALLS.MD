# Incoming Calls

Incoming calls can arrive through two channels depending on app state:

| App State | Channel | Mechanism |
|-----------|---------|-----------|
| **Foreground** | SSE stream | `client.onCallRing` |
| **Background / Killed** | VoIP Push | FCM (Android) / APNs (iOS) |

## The Flow

| Step | What happens | Where |
|------|--------------|-------|
| 1 | The server announces the call, over SSE or a push | `client.onCallRing`, or your push handler |
| 2 | The SDK opens the call WebSocket: `ringing` | `client.handlePushIncomingCall(params)` |
| 3 | The server sends the caller's SDP (`call.offer`) | handled by the SDK |
| 4 | The user taps Answer: `answered` | `call.accept()` |
| 5 | Media connects: `active` | handled by the SDK |

`accept()` can be called at any time: it waits for `call.offer`, up to 15 seconds.
A call announced by both SSE and a push is opened once.

## Foreground — SSE Stream

When the app is in the foreground, incoming calls arrive via the SSE real-time event stream:

```dart
// Listen for incoming call ring notifications
client.onCallRing.listen((CallRingEvent params) {
  print('Incoming call from ${params.callerName} (${params.callerNumber})');
  print('Call ID: ${params.callId}');
  print('Is video: ${params.isVideo}');
  print('Is transfer: ${params.isTransfer}');

  // Show your incoming call UI...
});
```

### CallRingEvent

`CallRingEvent` is a `CallRingParams` (the class used for pushes) with a `timestamp`.

| Property | Type | Description |
|----------|------|-------------|
| `callId` | `String` | Unique call ID |
| `callToken` | `String` | JWT for per-call WebSocket auth |
| `wsUrl` | `String?` | WebSocket URL for signaling |
| `callerNumber` | `String` | Caller's phone number or extension |
| `callerName` | `String` | Caller's display name |
| `callerAvatar` | `String?` | Caller's avatar URL |
| `calleeNumber` | `String` | Destination number |
| `calleeName` | `String` | Destination display name |
| `isTransfer` | `bool` | Whether this is a transferred call |
| `transferReason` | `String?` | Transfer reason (if applicable) |
| `isVideo` | `bool` | Whether this is a video call |
| `ringTimeoutSecs` | `int` | Ring timeout in seconds (default: 30) |
| `timestamp` | `DateTime?` | When the server sent the event |

### Accepting a Call

```dart
// The session of this call
final call = await client.handlePushIncomingCall(params);

call.onStateChange.listen((event) {
  if (event.state == CallState.active) {
    print('Call connected!'); // audio flowing
  }
});

// When the user taps Answer
await call.accept();
```

### Declining a Call

**Option 1: WebSocket reject** (app is connected)

```dart
final call = await client.handlePushIncomingCall(params);
await call.reject();
```

**Option 2: HTTP reject** (faster, no WS needed — preferred for push)

```dart
final call = IncomingCall.fromPush(iceServers: client.iceServers);
call.callId = params.callId;
await call.rejectViaHttp(
  baseUrl: client.baseUrl,
  callToken: params.callToken,
);
```

The HTTP reject completes in ~50ms vs several seconds for WebSocket-based reject.

## Background / Killed — VoIP Push

When the app is in the background or completely terminated, calls arrive via push notifications. See the dedicated [VoIP Push Notifications](VOIP_PUSH.MD) guide for full setup.

### Quick Overview

```dart
// In main.dart — top-level background handler
@pragma('vm:entry-point')
Future<void> _backgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp();

  if (message.data['event'] == 'call.ring') {
    final params = CallRingParams.fromFcmData(message.data);
    // Show native incoming call UI
    await FlutterCallkitIncoming.showCallkitIncoming(/* ... */);
  }
}
```

### Parsing Push Payloads

```dart
// From FCM (Android)
final params = CallRingParams.fromFcmData(message.data);

// From APNs (iOS)
final params = CallRingParams.fromApnsPayload(payload);

// From a generic Map
final params = CallRingParams.fromMap(data);
```

### CallCancelParams (Dismiss notification)

```dart
// When a call.canceled or call.ended push arrives
final cancelParams = CallCancelParams.fromFcmData(message.data);
await FlutterCallkitIncoming.endCall(cancelParams.callId);
```

## Incoming Call State Machine

```
Inbound call:

  none → ringing → answered → active → ended
                                 ↕
                              onHold
```

## Next Steps

- [VoIP Push Notifications](VOIP_PUSH.MD) — Full FCM + APNs setup
- [Call Controls](CALL_CONTROLS.MD) — Mute, hold, DTMF, transfer
