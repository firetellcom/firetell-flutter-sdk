import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import '../call/session/call_session.dart';
import '../data/conversations/conversations_model.dart';
import '../models/call_ring_params.dart';
import 'sse_stream_client.dart';

/// Turns server events (SSE and push) into typed streams.
class RealtimeEvents {
  RealtimeEvents({
    required this.onIncomingCall,
    required this.onCallOver,
    required this.onConnectionRejected,
  });

  final void Function(CallRingParams params) onIncomingCall;

  /// A call ended or was canceled.
  final void Function(String callId) onCallOver;

  /// The server refused the stream and it will not be reopened.
  final void Function(Exception error) onConnectionRejected;

  final StreamController<CallRingParams> callRing = StreamController<CallRingParams>.broadcast();
  final StreamController<CallSession> callOffer = StreamController<CallSession>.broadcast();
  final StreamController<Map<String, dynamic>> callCreated = StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> callStarted = StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> callAnswered = StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> callEnded = StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> callCanceled = StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> agentState = StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<MessageReceivedEvent> messageReceived = StreamController<MessageReceivedEvent>.broadcast();
  final StreamController<MessageSentEvent> messageSent = StreamController<MessageSentEvent>.broadcast();
  final StreamController<MessageUpdatedEvent> messageUpdated = StreamController<MessageUpdatedEvent>.broadcast();
  final StreamController<ConversationUpdatedEvent> conversationUpdated =
      StreamController<ConversationUpdatedEvent>.broadcast();
  final StreamController<SseConnectionState> connectionState = StreamController<SseConnectionState>.broadcast();

  SseStreamClient? _sseClient;
  bool _isConnected = false;

  bool get isConnected => _isConnected;

  void connect({required String url, required String token}) {
    close();
    final SseStreamClient sseClient = SseStreamClient(url: url, token: token);
    _sseClient = sseClient;
    sseClient.events.listen(
      (SseEvent event) => _dispatch(
        event.event,
        event.data as Map<String, dynamic>? ?? <String, dynamic>{},
      ),
    );
    sseClient.connectionState.listen((SseConnectionState state) {
      _isConnected = state == SseConnectionState.connected;
      _emit(connectionState, state);
    });
    sseClient.connect();
  }

  /// Handles an SMS push payload. Returns false if it is anything else.
  bool handlePush(Map<String, dynamic> payload) {
    final Map<String, dynamic> data = _unwrapPush(payload);
    final String? event = _eventNameIn(payload) ??
        _eventNameIn(data) ??
        _eventNameIn(payload['message_data']) ??
        _eventNameIn(payload['conversation_data']);
    if (event != 'message.received' && event != 'conversation.updated') {
      return false;
    }
    _dispatch(event!, data);
    return true;
  }

  void _dispatch(String event, Map<String, dynamic> data) {
    switch (event) {
      case 'call.ring':
        final CallRingParams params =
            CallRingParams.fromSseData(data, callId: _callIdIn(data));
        _emit(callRing, params);
        onIncomingCall(params);
      case 'call.created':
        _emit(callCreated, data);
      case 'call.started':
        _emit(callStarted, data);
      case 'call.answered':
        _emit(callAnswered, data);
      case 'call.ended':
        onCallOver(_callIdIn(data));
        _emit(callEnded, data);
      case 'call.canceled':
        onCallOver(_callIdIn(data));
        _emit(callCanceled, data);
      case 'agent.state' || 'agent.state.forced':
        _emit(agentState, data);
      case 'message.received':
        _emit(messageReceived, MessageReceivedEvent.fromJson(data));
      case 'message.sent':
        _emit(messageSent, MessageSentEvent.fromJson(data));
      case 'message.updated':
        _emit(messageUpdated, MessageUpdatedEvent.fromJson(data));
      case 'conversation.updated':
        _emit(conversationUpdated, ConversationUpdatedEvent.fromJson(data));
      case 'system.error':
        developer.log('SSE system error: $data', name: 'FiretellSDK');
        if (data['code'] == 'SSE_LIMIT_EXCEEDED') {
          _sseClient?.close();
          onConnectionRejected(
            Exception(data['message'] ?? 'SSE connection limit exceeded'),
          );
        }
    }
  }

  /// Closes the server stream; [connect] can open it again.
  void close() {
    _sseClient?.dispose();
    _sseClient = null;
    _isConnected = false;
  }

  /// Closes the server stream and every event stream.
  void dispose() {
    close();
    for (final StreamController<Object> controller in <StreamController<Object>>[
      callRing,
      callOffer,
      callCreated,
      callStarted,
      callAnswered,
      callEnded,
      callCanceled,
      agentState,
      messageReceived,
      messageSent,
      messageUpdated,
      conversationUpdated,
      connectionState,
    ]) {
      controller.close();
    }
  }

  void _emit<T>(StreamController<T> controller, T event) {
    if (!controller.isClosed) controller.add(event);
  }

  /// FCM nests the content in `data`, as a map or as a JSON string.
  Map<String, dynamic> _unwrapPush(Map<String, dynamic> payload) {
    Object? data = payload['data'];
    if (data is String) {
      try {
        data = jsonDecode(data);
      } catch (_) {
        // Not JSON: use the payload itself.
      }
    }
    return data is Map ? data.cast<String, dynamic>() : payload;
  }

  String? _eventNameIn(Object? source) =>
      source is Map ? source['event']?.toString() : null;

  String _callIdIn(Map<String, dynamic> data) {
    final Object? nested = data['data'];
    final Object? callId =
        (nested is Map ? nested['call_id'] ?? nested['id'] : null) ??
            data['call_id'] ??
            data['id'];
    return callId?.toString() ?? '';
  }
}
