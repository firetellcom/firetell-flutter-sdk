import '../constants/api_endpoints.dart';
import '../models/make_call_response.dart';
import '../models/phone_number.dart';
import '../data/api_client.dart';

/// REST endpoints for calls and caller IDs.
class CallsApi {
  CallsApi(this._apiClient);

  final ApiClient _apiClient;

  Future<MakeCallResponse> makeCall(
    String to, {
    String? from,
    bool isVideo = false,
  }) async =>
      MakeCallResponse.fromJson(
        await _apiClient.post(
          ApiEndpoints.makeCall,
          body: {
            'to': to,
            if (from != null) 'from': from,
            'type': isVideo ? 'video' : 'audio',
          },
          errorMessage: 'Failed to make call',
        ),
      );

  Future<void> transfer(String callId, String target, {String? reason}) async {
    await _apiClient.send(
      'POST',
      ApiEndpoints.transfer(callId),
      body: {
        'target': target,
        if (reason != null) 'reason': reason,
      },
      errorMessage: 'Failed to transfer call',
    );
  }

  Future<PhoneNumbersResponse> getPhoneNumbers({
    required int page,
    required int limit,
  }) async =>
      PhoneNumbersResponse.fromJson(
        await _apiClient.get(
          ApiEndpoints.phoneNumbers,
          queryParameters: {'page': '$page', 'limit': '$limit'},
          errorMessage: 'Failed to fetch phone numbers',
        ),
      );
}
