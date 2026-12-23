---
trigger: always_on
---

# Naming: No Cryptic Abbreviations

> **Scope:** All Dart code written, refactored or reviewed in `firetell-flutter-sdk`.
> **Core Mandate:** Cryptic or self-invented abbreviations are **strictly forbidden**. A reader must understand a name without looking up its declaration.

## Rule

Spell out whole words in variables, parameters, fields, methods, classes and files. This includes closure parameters and `catch` variables.

```dart
// BAD
final res = await initiateCallRest(to);
final pc = _peerConnection;
final msg = WsEventMessage(event: event);
numbers.where((n) => n.enableOutbound);

// GOOD
final MakeCallResponse response = await initiateCallRest(to);
final RTCPeerConnection? peerConnection = _peerConnection;
final WsEventMessage message = WsEventMessage(event: event);
numbers.where((PhoneNumber phoneNumber) => phoneNumber.enableOutbound);
```

## Allowed

- Established domain and platform terms: `id`, `url`, `api`, `sdk`, `http`, `ws`, `sse`, `jwt`, `sdp`, `ice`, `rtc`, `stun`, `turn`, `sip`, `dtmf`, `sms`, `mms`, `did`, `pstn`, `voip`, `fcm`.
- `i`, `j` as loop indexes, `e` for a caught error, `_` for unused values.
- Names fixed by an external contract (JSON keys, server events, third-party APIs).

## Existing code

Apply this to new code and to lines you are already changing. Do not rename public API (exported classes, members, parameters) only to satisfy this rule: it breaks SDK users.
