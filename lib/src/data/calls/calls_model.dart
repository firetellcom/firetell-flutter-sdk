/// Payload for creating an outbound call.
class MakeCallPayload {
  const MakeCallPayload({
    required this.to,
    this.from,
    this.isVideo = false,
  });

  /// Number or extension to call.
  final String to;

  /// Caller ID shown to the other party.
  final String? from;

  final bool isVideo;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'to': to,
        if (from != null) 'from': from,
        'type': isVideo ? 'video' : 'audio',
      };
}

/// Payload for handing a call over to someone else.
class TransferCallPayload {
  const TransferCallPayload({required this.target, this.reason});

  /// Extension, agent username, team ID or SIP account ID.
  final String target;

  final String? reason;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'target': target,
        if (reason != null) 'reason': reason,
      };
}

/// Response from `POST /api/v1/call-center/calls` (REST make-call endpoint).
class MakeCallResponse {
  const MakeCallResponse({
    required this.callId,
    required this.status,
    required this.callToken,
    required this.wsUrl,
    required this.expiresIn,
  });

  factory MakeCallResponse.fromJson(Map<String, dynamic> json) {
    return MakeCallResponse(
      callId: json['call_id'] as String? ?? '',
      status: json['status'] as String? ?? '',
      callToken: json['call_token'] as String? ?? '',
      wsUrl: json['ws_url'] as String? ?? '',
      expiresIn: (json['expires_in'] as num?)?.toInt() ?? 0,
    );
  }

  /// Unique call identifier.
  final String callId;

  /// Call initiation status.
  final String status;

  /// Short-lived JWT for per-call WebSocket authentication.
  final String callToken;

  /// WebSocket URL for this call's signaling session.
  final String wsUrl;

  /// Token expiration in seconds.
  final int expiresIn;

  @override
  String toString() =>
      'MakeCallResponse(callId: $callId, status: $status)';
}

/// Real-time event emitted when a call is created, starts, is answered or ends.
class CallStatusEvent {
  const CallStatusEvent({
    required this.callId,
    this.workspaceId = '',
    this.callerNumber = '',
    this.callerName = '',
    this.callerAvatar,
    this.calleeNumber = '',
    this.calleeName = '',
    this.calleeAvatar,
    this.isVideo = false,
    this.direction = '',
    this.status = '',
    this.startTime,
    this.answerTime,
    this.endTime,
    this.duration = 0,
    this.billableDuration = 0,
    this.hangupCause,
    this.hangupCode,
    this.hangupSource,
    this.agentId,
    this.raw = const <String, dynamic>{},
  });

  factory CallStatusEvent.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic> data = json['data'] is Map ? json['data'] as Map<String, dynamic> : json;
    final Map<String, dynamic>? from = data['from'] as Map<String, dynamic>?;
    final Map<String, dynamic>? to = data['to'] as Map<String, dynamic>?;

    return CallStatusEvent(
      callId: data['call_id'] as String? ?? data['id'] as String? ?? '',
      workspaceId: data['workspace_id'] as String? ?? '',
      callerNumber: from?['number'] as String? ?? '',
      callerName: from?['name'] as String? ?? '',
      callerAvatar: from?['avatar'] as String?,
      calleeNumber: to?['number'] as String? ?? '',
      calleeName: to?['name'] as String? ?? '',
      calleeAvatar: to?['avatar'] as String?,
      isVideo: data['type'] == 'video',
      direction: data['direction'] as String? ?? '',
      status: data['status'] as String? ?? '',
      startTime: DateTime.tryParse(data['start_time'] as String? ?? ''),
      answerTime: DateTime.tryParse(data['answer_time'] as String? ?? ''),
      endTime: DateTime.tryParse(data['end_time'] as String? ?? ''),
      duration: (data['duration'] as num?)?.toInt() ?? 0,
      billableDuration: (data['billsec'] as num?)?.toInt() ?? 0,
      hangupCause: data['hangup_cause'] as String?,
      hangupCode: (data['hangup_code'] as num?)?.toInt(),
      hangupSource: data['hangup_source'] as String?,
      agentId: data['agent_id'] as String?,
      raw: json,
    );
  }

  final String callId;
  final String workspaceId;
  final String callerNumber;
  final String callerName;
  final String? callerAvatar;
  final String calleeNumber;
  final String calleeName;
  final String? calleeAvatar;
  final bool isVideo;

  /// For example `inbound`.
  final String direction;

  /// For example `started`, `active` or `completed`.
  final String status;

  final DateTime? startTime;

  /// Null until somebody answers.
  final DateTime? answerTime;

  /// Null until the call ends.
  final DateTime? endTime;

  /// Seconds from [startTime] to [endTime], ringing included. 0 until the call ends.
  final int duration;

  /// Seconds from [answerTime] to [endTime] (`billsec`). 0 until the call ends.
  final int billableDuration;

  /// For example `NORMAL_CLEARING`.
  final String? hangupCause;
  final int? hangupCode;

  /// Who hung up, for example `caller`.
  final String? hangupSource;

  /// Null until the call reaches an agent.
  final String? agentId;

  /// The whole event, as the server sent it.
  final Map<String, dynamic> raw;

  @override
  String toString() =>
      'CallStatusEvent(callId: $callId, status: $status, duration: $duration)';
}
