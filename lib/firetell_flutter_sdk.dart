/// Firetell WebRTC VoIP SDK for Flutter.
///
/// Provides audio/video calls with native WebSocket event-based signaling,
/// Full ICE gathering, hold/unhold, mute, DTMF, transfer, and VoIP push
/// notification support (FCM & APNs).
library;

export 'src/firetell_client.dart';
export 'src/call/session/call_session.dart'
    show CallSession, IncomingCall, OutboundCall;
export 'src/enums/enums.dart';
export 'src/models/models.dart';
export 'src/push/push.dart';
export 'src/constants/api_endpoints.dart';
export 'src/utils/call_id_mapper.dart';
export 'src/utils/device_id.dart';
export 'src/call/ice_server_cache.dart';
export 'src/utils/jwt_decoder.dart';
export 'src/realtime/sse_stream_client.dart' show SseConnectionState;
export 'package:flutter_webrtc/flutter_webrtc.dart';
