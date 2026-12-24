import 'dart:async';

import '../data/calls/calls_model.dart';
import '../data/calls/calls_repository.dart';
import '../models/call_information.dart';
import '../models/call_ring_params.dart';
import 'ice_server_manager.dart';
import 'session/call_session.dart';

/// Creates calls in both directions and tracks the ones in progress.
class CallManager {
  CallManager({
    required this.callsRepository,
    required this.iceServerManager,
    required this.agentToken,
    required this.defaultWebSocketUrl,
  });

  final CallsRepository callsRepository;
  final IceServerManager iceServerManager;

  /// Agent JWT, used to reconnect a call whose `call_token` has expired.
  final String agentToken;

  /// Signaling URL for incoming calls that do not carry their own.
  String defaultWebSocketUrl;

  final List<CallSession> _calls = <CallSession>[];

  /// Calls in progress by `call_id`, once the server has given them one.
  Map<String, CallSession> get activeCalls => <String, CallSession>{
        for (final CallSession call in _calls)
          if (call.callId != null) call.callId!: call,
      };

  /// The steps of dialing are in [OutboundCall.start].
  Future<OutboundCall> makeOutboundCall({
    required String to,
    String? from,
    bool isVideo = false,
  }) async {
    final OutboundCall outboundCall = OutboundCall(
      callsRepository: callsRepository,
      iceServerManager: iceServerManager,
      fallbackTokenProvider: () => agentToken,
      callInformation:
          CallInformation(to: to, from: from ?? '', isVideo: isVideo),
    );
    _track(outboundCall);
    await outboundCall.start(
      MakeCallPayload(to: to, from: from, isVideo: isVideo),
    );
    return outboundCall;
  }

  /// Opens the session of a ringing call. It is not accepted yet.
  Future<IncomingCall> handleIncomingCall(CallRingParams params) async {
    // The same call can be announced twice: by SSE and by a push
    final CallSession? knownCall = activeCalls[params.callId];
    if (knownCall is IncomingCall) return knownCall;

    final IncomingCall incomingCall = IncomingCall(
      iceServerManager: iceServerManager,
      fallbackTokenProvider: () => agentToken,
      callInformation: CallInformation(
        to: params.calleeNumber,
        from: params.callerNumber,
        fromName: params.callerName,
        fromAvatar: params.callerAvatar,
        isVideo: params.isVideo,
        isTransfer: params.isTransfer,
        transferReason: params.transferReason,
      ),
    )..callId = params.callId;
    _track(incomingCall);
    await incomingCall.ring(
      wsUrl: params.wsUrl ?? defaultWebSocketUrl,
      callToken: params.callToken,
    );
    return incomingCall;
  }

  /// Transfers over the call's WebSocket, or REST when it is not ours.
  Future<void> transfer(String callId, String target, {String? reason}) async {
    final CallSession? call = activeCalls[callId];
    if (call != null) {
      await call.transfer(target, reason: reason);
    } else {
      await callsRepository.transfer(
        callId,
        TransferCallPayload(target: target, reason: reason),
      );
    }
  }

  /// The server reported that a call is over.
  void closeCall(String callId) {
    unawaited(activeCalls[callId]?.destroy(sendHangup: false));
  }

  /// Hangs up every call.
  void closeAll() {
    for (final CallSession call in _calls) {
      unawaited(call.destroy());
    }
    _calls.clear();
  }

  /// Keeps the call in the list until it is over, whoever ends it.
  void _track(CallSession call) {
    _calls.add(call);
    call.onStateChange.listen(null, onDone: () => _calls.remove(call));
  }
}
