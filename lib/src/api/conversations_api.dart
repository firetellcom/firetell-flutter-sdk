import '../constants/api_endpoints.dart';
import '../models/conversation.dart';
import 'api_client.dart';

/// REST endpoints for Call Center SMS conversations.
class ConversationsApi {
  ConversationsApi(this._apiClient);

  final ApiClient _apiClient;

  Future<ConversationsResponse> getConversations([
    ListConversationsQuery? query,
  ]) async =>
      ConversationsResponse.fromJson(
        await _apiClient.get(
          ApiEndpoints.conversations,
          queryParameters: query?.toQueryParams(),
          errorMessage: 'Failed to fetch conversations',
        ),
      );

  Future<Conversation> getConversation(String conversationId) async =>
      Conversation.fromJson(
        await _apiClient.get(
          ApiEndpoints.conversationDetails(conversationId),
          errorMessage: 'Failed to fetch conversation',
        ),
      );

  Future<StartConversationResponse> startConversation(
    StartConversationPayload payload,
  ) async {
    if (payload.clientNumber.isEmpty && (payload.to ?? '').isEmpty) {
      throw ArgumentError('clientNumber is required to start a conversation');
    }
    return StartConversationResponse.fromJson(
      await _apiClient.post(
        ApiEndpoints.conversations,
        body: payload.toJson(),
        errorMessage: 'Failed to start conversation',
      ),
    );
  }

  Future<Conversation> updateConversation(
    String conversationId,
    UpdateConversationPayload payload,
  ) async =>
      Conversation.fromJson(
        await _apiClient.patch(
          ApiEndpoints.conversationDetails(conversationId),
          body: payload.toJson(),
          errorMessage: 'Failed to update conversation',
        ),
      );

  Future<MarkAsReadResponse> markAsRead(String conversationId) async =>
      MarkAsReadResponse.fromJson(
        await _apiClient.patch(
          ApiEndpoints.conversationRead(conversationId),
          errorMessage: 'Failed to mark conversation as read',
        ),
      );

  Future<ConversationMessagesResponse> getMessages(
    String conversationId, [
    ListMessagesQuery? query,
  ]) async =>
      ConversationMessagesResponse.fromJson(
        await _apiClient.get(
          ApiEndpoints.conversationMessages(conversationId),
          queryParameters: query?.toQueryParams(),
          errorMessage: 'Failed to fetch conversation messages',
        ),
      );

  Future<ConversationMessage> sendMessage(
    String conversationId,
    SendConversationMessagePayload payload,
  ) async =>
      ConversationMessage.fromJson(
        await _apiClient.post(
          ApiEndpoints.conversationMessages(conversationId),
          body: payload.toJson(),
          errorMessage: 'Failed to send message',
        ),
      );
}
