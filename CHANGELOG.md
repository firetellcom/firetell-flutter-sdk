# Changelog

All notable changes to the `firetell_flutter_sdk` package will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `OutboundCall.isRingbackNeeded` tells the app when to play its own ringback tone, so an
  outbound call is not silent while the callee rings.

### Changed

- **Breaking:** the `Call` class is now `CallSession`. Replace `Call` with `CallSession`
  in your code; its members keep their names.
- **Breaking:** `CallOptions` is now `CallInformation`, and the `options` parameter that
  takes it is `callInformation`.
- Outbound calls become `active` only once the callee has answered **and** media is
  connected. Until then they stay `answered`.
- Incoming calls become `active` once media is connected too, and `onStateChange`
  reports it. Until then an accepted call stays `answered`.
- `accept()` waits up to 15 seconds for the caller's offer instead of failing when the
  user answers before it arrives.
- `CallState.error` is now final: a server `session.error` or a failed media
  connection ends the call and releases the microphone. Close the call screen on
  `error` as well as on `ended`.
- `makeOutboundCall` throws a `TimeoutException` if creating the SDP offer or
  opening the WebSocket takes more than 30 seconds.
- ICE gathering stops as soon as a public address is found, after 2.5 seconds at
  most (was 6), so the callee rings sooner.
- Audio calls start on the earpiece on Android.
- The event stream (SSE) reconnects every 3 seconds instead of waiting up to 60 seconds.
- **Breaking:** `CallSession` no longer has `iceServers`, `iceServersProvider` and the
  `IceServersProvider` typedef.
- **Breaking:** `CallSession` only holds what both directions share. `makeOutboundCall`
  returns an `OutboundCall`; `handlePushIncomingCall` and `createCallSession` return an
  `IncomingCall`, which has `accept()`, `reject()`, `rejectViaHttp()`, `isTransfer` and
  `transferReason`. Replace `CallSession(iceServers: ...)` with
  `IncomingCall.fromPush(iceServers: ...)`.
- `call.state` can no longer mark an outbound call as answered: only `call.answered` does.
- A failed `accept()` is also reported by `onStateChange`, as `error`.
- An incoming call uses the camera only if `isVideo` is true, so `is_video: false` from
  the server is respected.
- **Breaking:** `CallSession.remoteDescription` is no longer public: `accept()` uses the
  offer the server sent.
- **Breaking:** `connectSignaling` takes named parameters: `wsUrl` and `callToken`.
- `CallSession.active` is read-only: it follows `callState`.
- `FiretellClient.activeCalls` returns a copy: ended calls leave it by themselves.
- **Breaking:** `prepareOffer()` is no longer public: `makeOutboundCall` does this step
  itself.
- **Breaking:** `FiretellClient.onCallOffer` is removed: it never reported anything. Listen
  to `onCallRing` for incoming calls.
- **Breaking:** the `ClientEvent` and `CallEvent` enums are removed: nothing used them. Use
  the `on...` streams of `FiretellClient` and `CallSession`.
- **Breaking:** `onCallCreated`, `onCallStarted`, `onCallAnswered` and `onCallEnded` report
  a `CallStatusEvent` instead of a JSON map. Replace `event['data']['call_id']` with
  `event.callId`; the JSON is still in `event.raw`.
- `onCallRing` reports a `CallRingEvent`. It extends `CallRingParams`, so existing listeners
  keep working. It reads the caller and callee only from `from` and `to`.
- **Breaking:** `FiretellClient.onError` is removed, and the `system.error` event of the
  stream no longer ends the session. A failed login is thrown by `ready`.

### Fixed

- Names and messages with accents received over SSE are no longer garbled when the
  network splits them.
- An SSE event that is not a JSON object is skipped instead of throwing.
- `SseConnectionState.connecting` is reported once per attempt, and `disconnected` while
  waiting for the next one.
- An incoming call announced by both SSE and a push is opened once.
- An incoming `call.offer` without a `type` can be accepted.
- Early media (`call.sdp`) no longer causes the real answer to be ignored.
- `call.transferred` ends the call.
- A `call.state` of `ended` or `canceled` ends the call and releases the microphone.
  Unknown and late states are ignored, so they no longer disturb a call in progress.
- A new offer during an answered call no longer makes it ring again.
- Ended calls and calls that failed to connect are removed from
  `FiretellClient.activeCalls` without waiting for the server.
- Logging out or destroying the client while a call is being dialed stops that call.
- A rejected `call_token` fails at once instead of timing out.
- The microphone is released if the call ends while it is still being opened.

## [1.2.0] - 2026-10-07

### Added

- **TURN credential refresh** (parity with Firetell Client SDK v1.4.0):
  - Workspace metadata (`GET /api/v1`) now reads `ice_servers_ttl`. The SDK stores
    the ICE servers and computes a local expiry `now + ice_servers_ttl` using the
    device clock (`ice_servers_expires_at` is intentionally ignored to avoid clock
    skew). `ttl == null` (no TURN configured) → servers never expire / never refresh.
  - `FiretellClient.iceServersExpiresAt` — local expiry of the current TURN credentials.
  - `FiretellClient.ensureIceServers({Duration minValidity = 6h})` — returns ICE
    servers guaranteed valid for at least `minValidity`, refreshing when needed.
    If workspace metadata is still loading, it waits for it (max 3s) instead of
    falling back to STUN. Never throws.
  - `FiretellClient.refreshIceServers()` — fetches `GET /api/v1/ice-servers`
    (Bearer JWT, 3s timeout). Concurrent calls share one in-flight request. Never
    throws; returns `false` on failure and keeps the cached servers (STUN keeps working).
  - `Call(iceServersProvider: ...)` / `IceServersProvider` typedef — optional async
    source awaited right before `RTCPeerConnection` is created.
  - `IceServerCache.expiresAt()`.
- **Signaling keep-alive & automatic reconnect** (parity with Firetell Client SDK v1.3.0):
  - Per-call WebSocket sends `session.ping` every 25s (server replies `session.pong`);
    no inbound message for 60s ⇒ connection treated as dead (half-open detection,
    stays well below Cloudflare's 100s idle timeout).
  - On an unexpected drop (any close code except 1000/1005, call not ended) the SDK
    resumes the same call: `session.connect {call_token, call_id, reconnect: true}`
    with exponential backoff 0.5s → 4s inside a 14s window (shorter than the server's
    15s disconnect grace). Each attempt (incl. TCP/TLS handshake) must authenticate
    within 3s. If the `call_token` has expired, the agent JWT is used instead.
  - Events sent while reconnecting (e.g. mute, DTMF, hold) are queued (max 50) and
    flushed after `session.connected`. `session.error` during a reconnect attempt is
    retried silently instead of surfacing a call error.
  - If the window elapses: `onSignaling` emits `failed`, the call ends with reason
    `Signaling connection lost`.
  - New API: `Call.onSignaling` stream (`SignalingStatus.reconnecting` /
    `reconnected` / `failed`, with attempt number and close code),
    `Call.isReconnecting`, `Call(fallbackTokenProvider: ...)`,
    `JwtDecoder.isExpired()`.

### Changed

- `makeOutboundCall()`, `createCallSession()` and `handlePushIncomingCall()` create
  calls with `iceServersProvider: ensureIceServers`, so `prepareOffer()` / `accept()`
  always `await ensureIceServers()` before creating the peer connection.
- Incoming calls prefetch TURN credentials (fire-and-forget, parallel to ringing):
  on SSE `call.ring`, in `handlePushIncomingCall()`, and in
  `CallKitHandler.showIncomingCall()` (VoIP push → CallKit / ConnectionService).
- `IceServerCache.save(servers, {DateTime? expiresAt})` now persists the TTL-based
  expiry; `IceServerCache.load()` drops expired TURN entries (keeps STUN, or falls
  back to defaults) so cold-start push calls never use dead credentials.
  Refreshed servers are re-cached automatically.
- `Call.iceServers` is no longer `final` (updated with the provider result).
- A dropped signaling WebSocket no longer ends the call immediately; it is resumed
  as described above (previously any `onDone` destroyed an active call).
- `Call.destroy()` closes the WebSocket with code `1000` so the server cleans up
  immediately instead of waiting for the reconnect grace period.
- `Call.sendWsEvent()` only sends after `session.connected` (events are queued while
  reconnecting, dropped otherwise).

## [1.1.2] - 2026-10-01

### Added

- **Call Center SMS Conversations Module**:
  - Full parity with Firetell Client SDK v1.2.6 & v1.2.7 for SMS/MMS inbox and conversational messaging.
  - **REST API Methods on `FiretellClient`**:
    - `getConversations({query})`: List paginated conversation threads with filtering by status, assigned agent, assigned team, unread count, and search query.
    - `getConversation(conversationId)`: Retrieve details of a specific conversation thread.
    - `startConversation(payload)`: Initiate a new SMS conversation thread or dispatch initial outbound message to a client using `client_number` (with backward-compatible fallback to `to`).
    - `updateConversation(conversationId, payload)`: Update conversation metadata (assign/reassign agent, team, or toggle open/closed status).
    - `markConversationAsRead(conversationId)`: Mark conversation as read and reset `unread_count` to 0.
    - `getConversationMessages(conversationId, {query})`: Fetch chronological message history of a conversation thread.
    - `sendConversationMessage(conversationId, payload)`: Send outbound SMS/MMS message with optional media attachments in an active thread.
  - **Real-Time Client Events & Streams on `FiretellClient`**:
    - `onMessageReceived` (`ClientEvent.messageReceived` / `"message.received"`): Fired when an inbound SMS is received from a customer.
    - `onMessageSent` (`ClientEvent.messageSent` / `"message.sent"`): Fired when an outbound SMS is sent by any agent in the workspace/team (prevents agent collisions).
    - `onMessageUpdated` (`ClientEvent.messageUpdated` / `"message.updated"`): Fired when carrier delivery status transitions (`queued`, `sent`, `delivered`, `failed`).
    - `onConversationUpdated` (`ClientEvent.conversationUpdated` / `"conversation.updated"`): Fired when conversation thread assignment, status, or unread counter changes.
  - **Push Notification Support (`handlePushEvent`)**:
    - Added `client.handlePushEvent(Map<String, dynamic> payload)` to process background and foreground push notifications (FCM & APNs) containing `message_data` or `conversation_data`.
  - **Data Models**:
    - `Conversation`, `ConversationLastMessage`, `ConversationMessage`.
    - `ListConversationsQuery`, `ConversationsResponse`.
    - `ListMessagesQuery`, `ConversationMessagesResponse`.
    - `StartConversationPayload`, `StartConversationResponse`.
    - `SendConversationMessagePayload`, `UpdateConversationPayload`, `MarkAsReadResponse`.
    - `MessageReceivedEvent`, `MessageSentEvent`, `MessageUpdatedEvent`, `ConversationUpdatedEvent`.

## [1.1.1] - 2026-09-22

### Fixed

- **iOS CallKit UUID requirement** — iOS CallKit rejects call IDs that are not in UUID format.
  The VoIP push payload from the Firetell server uses its own string format (`call_xxxxxxxx`),
  which caused CallKit to silently fail on iOS.

  Added `CallIdMapper` (`lib/src/utils/call_id_mapper.dart`): a bidirectional singleton registry
  that maps server call IDs to RFC 4122 v4 UUIDs at the point of `showIncomingCall()`. The UUID
  is passed to `CallKitParams.id` for CallKit, while all internal operations (WebSocket signaling,
  HTTP reject, `activeCalls` map) continue to use the original server call ID.
  - UUID is generated using `dart:math` (`Random.secure()`) — no new dependencies added.
  - `dismissIncomingCall(serverCallId)` now resolves the correct UUID before calling `endCall()`.
  - Mapper entries are cleaned up on accept, decline, end, and timeout to prevent memory leaks.
  - Android is unaffected: the mapper's fallback path returns the raw ID if no UUID mapping exists.

### Added

- `CallIdMapper` exported from the top-level `firetell_flutter_sdk.dart` for consumer-side
  introspection and debugging.

## [1.1.0] - 2026-09-14

### Added

- **Mobile Video Call Support**:
  - Full video calling support with native WebSocket signaling and WebRTC peer connection.
  - Camera controls on [Call](lib/src/call.dart):
    - `isCameraOff` boolean property to check current camera transmission state.
    - `muteVideo()` to disable local video tracks and notify remote peer via `call.camera`.
    - `unmuteVideo()` to re-enable local video tracks and notify remote peer via `call.camera`.
    - `toggleCamera()` convenience method to toggle camera on/off.
    - `switchCamera()` to switch between front-facing and rear-facing device cameras using `Helper.switchCamera`.
    - `onCameraChange` broadcast stream to listen for local camera mute/unmute state changes.
  - SDP video auto-detection:
    - Automatically detects video media description (`m=video`) in remote SDP offers received via WebSocket signaling (`call.offer`).
    - Sets `isVideo = true` in `Call.accept()` if SDP offer contains video, ensuring matching audio/video media negotiation.
  - WebSocket signaling updates:
    - Added `call.camera` message handler in `_handleWsMessage` to synchronize camera state events between peers.
- **Example Application Video Calling**:
  - Created dedicated full-screen [VideoCallScreen](example/lib/screens/video_call_screen.dart) with local Picture-in-Picture preview, remote video feed rendering, camera switch button, camera mute/unmute toggle, microphone mute, speakerphone toggle, and call duration badge.
  - Added dedicated Video Call action button on the dial pad alongside the audio call button.
  - Updated in-app incoming call dialog to show video calling indicators when `call.isVideo` is true.
  - Exported `package:flutter_webrtc/flutter_webrtc.dart` from package library entry point for seamless UI renderer integration (`RTCVideoRenderer`, `RTCVideoView`, `RTCVideoViewObjectFit`).
- **Platform Permissions**:
  - Added `android.permission.CAMERA` and `NSCameraUsageDescription` setup guidance in documentation and README.

## [1.0.3] - 2026-09-14

### Added

- **Speakerphone Control**:
  - Added `isSpeakerOn` boolean property to [Call](lib/src/call.dart) to check current speaker status.
  - Added `setSpeakerphoneOn(bool enable)` to route audio between device loudspeaker and earpiece.
  - Added `toggleSpeaker()` convenience method to toggle speakerphone on/off.
  - Added `onSpeakerChange` broadcast stream to listen for speaker state changes.
  - Automatically resets speakerphone to earpiece on call cleanup.
- **Phone Numbers (DIDs) & Caller ID Support**:
  - Added `PhoneNumber`, `PhoneNumberCapabilities`, and `PhoneNumbersResponse` models.
  - Added `client.getPhoneNumbers({page, limit})` and `client.getPhoneNumbersResponse({page, limit})` to fetch agent/team accessible phone numbers for outbound Caller ID (`from`).
  - Updated example `DialpadScreen` to automatically fetch available DIDs and provide an interactive Caller ID dropdown selector when dialing outbound.
- **Backend Device Push Token Cleanup on Logout**:
  - Upgraded `FiretellClient.logout({deviceId})` to an asynchronous method that calls `POST /api/v1/me/logout` with `device_id` to unregister push tokens on the server, ensuring the device stops receiving VoIP incoming calls after logout.
  - Automatically resolves `deviceId` from `DeviceIdHelper.getOrCreate()` if not explicitly specified.
- **Example Application**:
  - Added a dedicated Speaker/Earpiece toggle button with live state feedback to the active call screen.
  - Added dynamic Caller ID selector on the Dial Pad screen.
  - Streamlined logout flow via `await client.logout()`.

## [1.0.2] - 2026-09-14

### Changed

- **Upgraded Dependencies**:
  - Updated to modern packages: `flutter_callkit_incoming: ^3.1.5`, `flutter_webrtc: ^1.6.2`, `web_socket_channel: ^3.0.3`, `http: ^1.6.0`, `uuid: ^4.6.0`, `shared_preferences: ^2.5.5`, `device_info_plus: ^13.2.0`.
- **flutter_callkit_incoming 3.x Compatibility**:
  - Adapted `CallKitHandler` and example handlers to support `flutter_callkit_incoming 3.x` sealed class event hierarchy (`CallEventActionCallAccept`, `CallEventActionCallDecline`, etc.).
  - Configured `missedCallNotification:` and `callingNotification:` in `CallKitParams`.
  - Resolved `CallEvent` naming conflict with SDK's internal enum via explicit namespace aliasing.

### Fixed

- **WebRTC Local Description Handling**:
  - Fixed `localDescription` getter error in `flutter_webrtc` by utilizing asynchronous `await pc.getLocalDescription()`.
- **Linter & Code Health**:
  - Fixed `unawaited_return_in_try_block` lint in WebSocket connect handshake.
  - Replaced unhandled `catchError` with clean `unawaited` try/catch block in `FiretellClient`.
  - Added unnamed `library;` directive for Dart 3 library doc comment compliance.
  - Renamed documentation directory to `doc/` and main markdown file to `README.md` per pub.dev package layout guidelines.

## [1.0.1] - 2026-09-14

### Fixed

- **iOS VoIP Push Token Registration**:
  - Differentiated Apple PushKit VoIP tokens (`PKPushRegistry`) from standard Firebase FCM tokens.
  - Used `FlutterCallkitIncoming.getDevicePushTokenVoIP()` to obtain the raw 64-character hex APNs VoIP token on iOS for `POST /api/v1/me/devices/voip-push-token`.
  - Maintained FCM token registration for standard notification push (`POST /api/v1/me/devices/notification-push-token`) to handle background call cancellations (`call.canceled`) and endings (`call.ended`) across both iOS and Android.
  - Updated FCM token refresh listener to automatically synchronize updated tokens based on the running platform.

## [1.0.0] - 2026-09-14

### Added

- **Core WebRTC Calling**:
  - `FiretellClient` class for managing sessions, tokens, device registrations, and SSE event streaming.
  - `Call` class implementing full WebRTC lifecycle (`makeCall`, `accept`, `reject`, `hangup`, `hold`/`unhold`, `mute`/`unmute`, `sendDTMF`).
  - Native WebSocket per-call signaling protocol using event-based messages (`session.connect`, `call.offer`, `call.answer`, `call.ice_candidate`, `call.hangup`).
  - Full ICE candidate gathering before sending SDP offer/answer for maximum NAT traversal reliability.

- **VoIP Push Notification & Cold-Start Support**:
  - `PushTokenService` for registering device VoIP push tokens (`fcm_voip`, `apns_voip`, `fcm_data`) with backend REST API.
  - `DeviceIdHelper` providing persistent unique device UUID identification across app restarts (`SharedPreferences`).
  - `IceServerCache` for offline and cold-start STUN/TURN server caching.
  - `CallKitHandler` and `ColdStartCallHandler` patterns enabling instant incoming call connection from locked screen or killed app state using push payload credentials (`ws_url` and `call_token`).

- **Reactive Event Streams**:
  - Stream-based client events: `onCallOffer`, `onCallAccepted`, `onCallEnded`, `onCallRejected`, `onCallRinging`.
  - Granular call state streams: `onStateChanged`, `onRemoteStream`, `onLocalStream`, `onEvent`.

- **Comprehensive Example App**:
  - Complete Flutter demo app covering login, push token registration, incoming call notification with CallKit, active call UI, and audio stream routing.

- **Documentation**:
  - Internal architecture, WebRTC call flow diagrams, and VoIP push integration guides under `docs/`.
