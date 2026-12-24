/// Event names received over the server stream (SSE).
abstract final class SseEvents {
  // Calls
  static const String callRing = 'call.ring';
  static const String callCreated = 'call.created';
  static const String callStarted = 'call.started';
  static const String callAnswered = 'call.answered';
  static const String callEnded = 'call.ended';
  static const String callCanceled = 'call.canceled';

  // Agent
  static const String agentState = 'agent.state';
  static const String agentStateForced = 'agent.state.forced';

  // SMS
  static const String messageReceived = 'message.received';
  static const String messageSent = 'message.sent';
  static const String messageUpdated = 'message.updated';
  static const String conversationUpdated = 'conversation.updated';

  // System
  static const String systemError = 'system.error';
}
