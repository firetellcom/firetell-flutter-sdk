# Outbound Calls

## Making a Call

Your app requests the microphone permission (and the camera one for video)
**before** calling `makeOutboundCall`. The SDK does not manage permissions: if the
microphone cannot be opened, `makeOutboundCall` throws and nobody is called.

```dart
final call = await client.makeOutboundCall(
  to: '+1234567890',      // Phone number, extension, or SIP URI
  from: '1001',           // Optional: caller extension
  isVideo: false,         // Optional: video call (default: audio)
);
```

### What happens internally

1. **WebRTC setup** — `getUserMedia()` acquires the microphone
2. **Full ICE gathering** — SDP offer is created and ICE candidates are gathered, until a public address is found (2.5 seconds at most)
3. **REST API call** — `POST /api/v1/call-center/calls` with the destination number
4. **WebSocket connect** — Per-call WS is opened using the `call_token` from the REST response
5. **SDP offer sent** — The gathered SDP is sent via `call.offer` WebSocket event

If creating the SDP offer or opening the WebSocket takes more than 30 seconds,
`makeOutboundCall` throws a `TimeoutException`. Opening the microphone and the
REST call have no time limit.

### Parameters

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `to` | `String` | ✅ | Destination: phone number (`+1234567890`), extension (`1001`), agent username, team ID (`te_...`), or SIP account (`si_...`) |
| `from` | `String` | ❌ | Caller ID or extension number |
| `isVideo` | `bool` | ❌ | Enable video (default: `false`) |

## Listening to Call State

```dart
call.onStateChange.listen((event) {
  switch (event.state) {
    case CallState.initiated:
      print('Call initiated');
    case CallState.trying:
      print('Trying...');
    case CallState.ringing:
      print('Ringing at destination');
    case CallState.answered:
      print('Call answered, connecting media...');
    case CallState.active:
      print('Call active — media flowing ✅');
    case CallState.ended:
      print('Call ended. Reason: ${event.reason}');
    case CallState.error:
      print('Call error: ${event.reason}');
    case CallState.cancel:
      print('Call canceled');
    default:
      break;
  }
});
```

`answered` means the callee picked up; `active` follows as soon as audio can flow.

Both `ended` and `error` are final: the call is over and its microphone and
connections are released. Close the call screen on either one.

## Ringback Tone

The SDK does not play a sound while the callee rings: it tells the app when to.
`player` stands for the audio player of your app.

```dart
void updateRingback() =>
    call.isRingbackNeeded.value ? player.play() : player.stop();

updateRingback(); // the callee is already ringing
call.isRingbackNeeded.addListener(updateRingback); // later changes
```

It turns `false` once the network sends its own waiting sound, the callee answers or
the call ends.

## Call State Machine

```
Outbound call:

  none → initiated → trying → ringing → answered → active → ended
                                                       ↕
                                                    onHold
```

## Accessing Call Properties

```dart
print('Call ID: ${call.callId}');
print('To: ${call.to}');
print('From: ${call.from}');
print('State: ${call.callState}');
print('Active: ${call.active}');
print('Muted: ${call.isMuted}');
print('On hold: ${call.isHold}');
```

## Handling the Remote Audio Stream

```dart
call.onRemoteStream.listen((stream) {
  if (stream != null) {
    // For audio calls, the stream plays automatically through the device speaker.
    // For video calls, attach to a RTCVideoRenderer.
  }
});
```

## Ending a Call

```dart
await call.hangup();
```

## Error Handling

```dart
try {
  final call = await client.makeOutboundCall(to: '+1234567890');
} catch (e) {
  print('Failed to make call: $e');
  // Common errors:
  // - Network unreachable
  // - Invalid JWT / expired token
  // - Insufficient credits
  // - Invalid destination number
}
```

## Next Steps

- [Incoming Calls](INCOMING_CALLS.MD)
- [Call Controls](CALL_CONTROLS.MD) — Mute, hold, DTMF, transfer
