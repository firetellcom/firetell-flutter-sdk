import '../../constants/api_endpoints.dart';
import '../api_client.dart';
import 'phone_numbers_model.dart';
import 'phone_numbers_repository.dart';

class PhoneNumbersRepositoryImpl implements PhoneNumbersRepository {
  PhoneNumbersRepositoryImpl({required this.apiClient});

  final ApiClient apiClient;

  @override
  Future<PhoneNumbersResponse> getPhoneNumbers(
    ListPhoneNumbersQuery query,
  ) async =>
      PhoneNumbersResponse.fromJson(
        await apiClient.get(
          ApiEndpoints.phoneNumbers,
          queryParameters: query.toQueryParams(),
          errorMessage: 'Failed to fetch phone numbers',
        ),
      );
}
