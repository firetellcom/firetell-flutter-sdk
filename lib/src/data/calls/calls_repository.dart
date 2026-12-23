import 'calls_model.dart';

/// What the SDK needs from the server to manage calls.
abstract interface class CallsRepository {
  /// Creates a call and returns what is needed to join its signaling.
  Future<MakeCallResponse> makeCall(MakeCallPayload payload);

  /// Hands a call over to another extension, agent or team.
  Future<void> transfer(String callId, TransferCallPayload payload);
}
