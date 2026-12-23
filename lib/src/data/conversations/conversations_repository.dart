import 'conversations_model.dart';

/// What the SDK needs from the server for Call Center SMS conversations.
abstract interface class ConversationsRepository {
  Future<ConversationsResponse> getConversations([
    ListConversationsQuery? query,
  ]);

  Future<Conversation> getConversation(String conversationId);

  /// Opens a conversation by sending its first message.
  Future<StartConversationResponse> startConversation(
    StartConversationPayload payload,
  );

  /// Changes the status, or the assigned agent or team.
  Future<Conversation> updateConversation(
    String conversationId,
    UpdateConversationPayload payload,
  );

  Future<MarkAsReadResponse> markAsRead(String conversationId);

  /// Returns the message history in chronological order.
  Future<ConversationMessagesResponse> getMessages(
    String conversationId, [
    ListMessagesQuery? query,
  ]);

  Future<ConversationMessage> sendMessage(
    String conversationId,
    SendConversationMessagePayload payload,
  );
}
