import '../../constants/api_endpoints.dart';
import '../api_client.dart';
import 'calls_model.dart';
import 'calls_repository.dart';

class CallsRepositoryImpl implements CallsRepository {
  CallsRepositoryImpl({required this.apiClient});

  final ApiClient apiClient;

  @override
  Future<MakeCallResponse> makeCall(MakeCallPayload payload) async =>
      MakeCallResponse.fromJson(
        await apiClient.post(
          ApiEndpoints.makeCall,
          body: payload.toJson(),
          errorMessage: 'Failed to make call',
        ),
      );

  @override
  Future<void> transfer(String callId, TransferCallPayload payload) async {
    await apiClient.send(
      'POST',
      ApiEndpoints.transfer(callId),
      body: payload.toJson(),
      errorMessage: 'Failed to transfer call',
    );
  }
}
