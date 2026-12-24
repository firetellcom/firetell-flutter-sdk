import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import '../data/calls/calls_model.dart';
import '../data/conversations/conversations_model.dart';
import '../models/call_ring_params.dart';
import 'sse_events.dart';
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

  /// Every server event, as the server sent it.
  final StreamController<Map<String, dynamic>> _eventController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<SseConnectionState> _stateController =
      StreamController<SseConnectionState>.broadcast();

  SseStreamClient? _sseClient;
  bool _isConnected = false;

  bool get isConnected => _isConnected;

  Stream<SseConnectionState> get connectionState => _stateController.stream;

  Stream<CallRingParams> get callRing => _on(SseEvents.callRing).map(_callRingParams);
  Stream<CallStatusEvent> get callCreated =>
      _on(SseEvents.callCreated).map(CallStatusEvent.fromJson);
  Stream<CallStatusEvent> get callStarted =>
      _on(SseEvents.callStarted).map(CallStatusEvent.fromJson);
  Stream<CallStatusEvent> get callAnswered =>
      _on(SseEvents.callAnswered).map(CallStatusEvent.fromJson);
  Stream<CallStatusEvent> get callEnded =>
      _on(SseEvents.callEnded).map(CallStatusEvent.fromJson);
  Stream<Map<String, dynamic>> get callCanceled => _on(SseEvents.callCanceled);
  Stream<Map<String, dynamic>> get agentState =>
      _eventController.stream.where((Map<String, dynamic> event) =>
          event['event'] == SseEvents.agentState ||
          event['event'] == SseEvents.agentStateForced);
  Stream<MessageReceivedEvent> get messageReceived =>
      _on(SseEvents.messageReceived).map(MessageReceivedEvent.fromJson);
  Stream<MessageSentEvent> get messageSent =>
      _on(SseEvents.messageSent).map(MessageSentEvent.fromJson);
  Stream<MessageUpdatedEvent> get messageUpdated =>
      _on(SseEvents.messageUpdated).map(MessageUpdatedEvent.fromJson);
  Stream<ConversationUpdatedEvent> get conversationUpdated =>
      _on(SseEvents.conversationUpdated).map(ConversationUpdatedEvent.fromJson);

  Stream<Map<String, dynamic>> _on(String name) => _eventController.stream
      .where((Map<String, dynamic> event) => event['event'] == name);

  void connect({required String url, required String token}) {
    close();
    final SseStreamClient sseClient = SseStreamClient(url: url, token: token);
    _sseClient = sseClient;
    sseClient.events.listen(_onEvent);
    sseClient.connectionState.listen((SseConnectionState state) {
      _isConnected = state == SseConnectionState.connected;
      if (!_stateController.isClosed) _stateController.add(state);
    });
    sseClient.receiveEvents();
  }

  /// Handles an SMS push payload. Returns false if it is anything else.
  bool handlePush(Map<String, dynamic> payload) {
    final Map<String, dynamic> data = _unwrapPush(payload);
    final String? event = _eventNameIn(payload) ??
        _eventNameIn(data) ??
        _eventNameIn(payload['message_data']) ??
        _eventNameIn(payload['conversation_data']);
    if (event != SseEvents.messageReceived && event != SseEvents.conversationUpdated) {
      return false;
    }
    _onEvent(<String, dynamic>{...data, 'event': event});
    return true;
  }

  /// Passes the event to the app, then does the SDK's own part.
  void _onEvent(Map<String, dynamic> event) {
    if (_eventController.isClosed) return;
    _eventController.add(event);

    switch (event['event']) {
      case SseEvents.callRing:
        onIncomingCall(_callRingParams(event));
      case SseEvents.callEnded || SseEvents.callCanceled:
        onCallOver(_callIdIn(event));
      case SseEvents.systemError:
        developer.log('SSE system error: $event', name: 'FiretellSDK');
        if (event['code'] == 'SSE_LIMIT_EXCEEDED') {
          _sseClient?.close();
          onConnectionRejected(
            Exception(event['message'] ?? 'SSE connection limit exceeded'),
          );
        }
    }
  }

  /// Closes the server stream; [connect] can open it again.
  void close() {
    _sseClient?.close();
    _sseClient = null;
    _isConnected = false;
  }

  /// Closes the server stream and every event stream.
  void dispose() {
    close();
    _eventController.close();
    _stateController.close();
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

  CallRingParams _callRingParams(Map<String, dynamic> event) =>
      CallRingParams.fromSseData(event, callId: _callIdIn(event));

  String _callIdIn(Map<String, dynamic> data) {
    final Object? nested = data['data'];
    final Object? callId =
        (nested is Map ? nested['call_id'] ?? nested['id'] : null) ??
            data['call_id'] ??
            data['id'];
    return callId?.toString() ?? '';
  }
}
