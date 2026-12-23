import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../constants/signaling.dart';
import '../data/calls/calls_model.dart';
import '../data/calls/calls_repository.dart';
import '../models/call_options.dart';
import '../models/call_ring_params.dart';
import 'call.dart';
import 'ice_server_manager.dart';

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

  /// Calls in progress by `call_id`.
  final Map<String, Call> activeCalls = <String, Call>{};

  Future<Call> makeOutboundCall({
    required String to,
    String? from,
    bool isVideo = false,
  }) async {
    final CallOptions callOptions =
        CallOptions(to: to, from: from ?? '', isVideo: isVideo);
    final Call call = _buildCallObject(callOptions);
    final Duration stepTimeout = SignalingConfig.outboundStepTimeout;

    try {
      // 1. Microphone and SDP offer, with its ICE candidates
      final RTCSessionDescription offer =
          await call.prepareOffer().timeout(stepTimeout);

      // 2. Create the call on the server
      final MakeCallResponse response = await callsRepository
          .makeCall(MakeCallPayload(to: to, from: from, isVideo: isVideo))
          .timeout(stepTimeout);
      _track(response.callId, call);

      // 3. Join its signaling and send the offer: the callee starts ringing
      await call
          .connectSignaling(response.wsUrl, response.callToken)
          .timeout(stepTimeout);
      call.sendWsEvent('call.offer', {'sdp': offer.sdp});
      return call;
    } catch (_) {
      unawaited(call.cancelOutboundCall());
      rethrow;
    }
  }

  /// The server announced an incoming call: get everything ready to answer.
  void handleRing(CallRingParams params) {
    if (params.callToken.isEmpty) {
      unawaited(iceServerManager.ensureFresh());
      return;
    }
    openIncomingCall(params).then<void>(
      (_) {},
      onError: (Object error) => developer.log(
        'CallManager: Error connecting call WS from SSE ring: $error',
        name: 'FiretellSDK',
      ),
    );
  }

  /// Opens the session of a ringing call. It is not answered yet.
  Future<Call> openIncomingCall(CallRingParams params) {
    // Refresh TURN credentials while ringing so accept() is fast
    unawaited(iceServerManager.ensureFresh());
    return createCallSession(
      callToken: params.callToken,
      wsUrl: params.wsUrl ?? defaultWebSocketUrl,
      callId: params.callId,
      options: CallOptions(
        to: params.calleeNumber,
        from: params.callerNumber,
        fromName: params.callerName,
        fromAvatar: params.callerAvatar,
        isVideo: params.isVideo,
        isTransfer: params.isTransfer,
        transferReason: params.transferReason,
      ),
    );
  }

  Future<Call> createCallSession({
    required String callToken,
    required String wsUrl,
    required String callId,
    required CallOptions options,
  }) async {
    final Call call = _buildCallObject(options);
    _track(callId, call);
    try {
      await call.connectSignaling(wsUrl, callToken);
      return call;
    } catch (_) {
      unawaited(call.destroy(sendHangup: false));
      rethrow;
    }
  }

  /// Transfers over the call's WebSocket, or REST when it is not ours.
  Future<void> transfer(String callId, String target, {String? reason}) async {
    final Call? call = activeCalls[callId];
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
    unawaited(activeCalls.remove(callId)?.destroy(sendHangup: false));
  }

  /// Hangs up every call.
  void closeAll() {
    for (final Call call in activeCalls.values) {
      unawaited(call.destroy());
    }
    activeCalls.clear();
  }

  /// Lists the call in [activeCalls] until it is over, whoever ends it.
  void _track(String callId, Call call) {
    call.callId = callId;
    activeCalls[callId] = call;
    call.onStateChange.listen(
      null,
      onDone: () {
        // A newer call may have taken over this ID
        if (identical(activeCalls[callId], call)) activeCalls.remove(callId);
      },
    );
  }

  /// Only builds the object; nothing is dialed or connected yet.
  Call _buildCallObject(CallOptions options) => Call(
        iceServers: iceServerManager.iceServers,
        iceServersProvider: iceServerManager.ensureFresh,
        fallbackTokenProvider: () => agentToken,
        options: options,
      );
}
