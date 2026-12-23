import '../../constants/api_endpoints.dart';
import '../api_client.dart';
import 'conversations_model.dart';
import 'conversations_repository.dart';

class ConversationsRepositoryImpl implements ConversationsRepository {
  ConversationsRepositoryImpl({required this.apiClient});

  final ApiClient apiClient;

  @override
  Future<ConversationsResponse> getConversations([
    ListConversationsQuery? query,
  ]) async =>
      ConversationsResponse.fromJson(
        await apiClient.get(
          ApiEndpoints.conversations,
          queryParameters: query?.toQueryParams(),
          errorMessage: 'Failed to fetch conversations',
        ),
      );

  @override
  Future<Conversation> getConversation(String conversationId) async =>
      Conversation.fromJson(
        await apiClient.get(
          ApiEndpoints.conversationDetails(conversationId),
          errorMessage: 'Failed to fetch conversation',
        ),
      );

  @override
  Future<StartConversationResponse> startConversation(
    StartConversationPayload payload,
  ) async {
    if (payload.clientNumber.isEmpty && (payload.to ?? '').isEmpty) {
      throw ArgumentError('clientNumber is required to start a conversation');
    }
    return StartConversationResponse.fromJson(
      await apiClient.post(
        ApiEndpoints.conversations,
        body: payload.toJson(),
        errorMessage: 'Failed to start conversation',
      ),
    );
  }

  @override
  Future<Conversation> updateConversation(
    String conversationId,
    UpdateConversationPayload payload,
  ) async =>
      Conversation.fromJson(
        await apiClient.patch(
          ApiEndpoints.conversationDetails(conversationId),
          body: payload.toJson(),
          errorMessage: 'Failed to update conversation',
        ),
      );

  @override
  Future<MarkAsReadResponse> markAsRead(String conversationId) async =>
      MarkAsReadResponse.fromJson(
        await apiClient.patch(
          ApiEndpoints.conversationRead(conversationId),
          errorMessage: 'Failed to mark conversation as read',
        ),
      );

  @override
  Future<ConversationMessagesResponse> getMessages(
    String conversationId, [
    ListMessagesQuery? query,
  ]) async =>
      ConversationMessagesResponse.fromJson(
        await apiClient.get(
          ApiEndpoints.conversationMessages(conversationId),
          queryParameters: query?.toQueryParams(),
          errorMessage: 'Failed to fetch conversation messages',
        ),
      );

  @override
  Future<ConversationMessage> sendMessage(
    String conversationId,
    SendConversationMessagePayload payload,
  ) async =>
      ConversationMessage.fromJson(
        await apiClient.post(
          ApiEndpoints.conversationMessages(conversationId),
          body: payload.toJson(),
          errorMessage: 'Failed to send message',
        ),
      );
}
