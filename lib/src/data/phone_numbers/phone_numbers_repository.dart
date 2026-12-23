import 'phone_numbers_model.dart';

/// What the SDK needs from the server to list caller IDs.
abstract interface class PhoneNumbersRepository {
  /// Lists the numbers the agent may use as caller ID.
  Future<PhoneNumbersResponse> getPhoneNumbers(ListPhoneNumbersQuery query);
}
