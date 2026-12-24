import 'call_ring_params.dart';

/// Real-time event emitted when an incoming call rings (`call.ring`).
class CallRingEvent extends CallRingParams {
  const CallRingEvent({
    required super.callId,
    required super.callToken,
    super.wsUrl,
    super.callerNumber,
    super.callerName,
    super.callerAvatar,
    super.calleeNumber,
    super.calleeName,
    super.isTransfer,
    super.transferReason,
    super.isVideo,
    this.timestamp,
  });

  factory CallRingEvent.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic>? from = json['from'] as Map<String, dynamic>?;
    final Map<String, dynamic>? to = json['to'] as Map<String, dynamic>?;

    return CallRingEvent(
      callId: json['call_id'] as String? ?? '',
      callToken: json['call_token'] as String? ?? '',
      wsUrl: json['ws_url'] as String?,
      callerNumber: from?['number'] as String? ?? '',
      callerName: from?['name'] as String? ?? '',
      callerAvatar: from?['avatar'] as String?,
      calleeNumber: to?['number'] as String? ?? '',
      calleeName: to?['name'] as String? ?? '',
      isTransfer: json['is_transfer'] == true,
      transferReason: json['transfer_reason'] as String?,
      isVideo: json['is_video'] == true,
      timestamp: DateTime.tryParse(json['timestamp'] as String? ?? ''),
    );
  }

  /// When the server sent the event.
  final DateTime? timestamp;
}
