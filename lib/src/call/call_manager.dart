import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../api/calls_api.dart';
import '../models/call_options.dart';
import '../models/call_ring_params.dart';
import '../models/make_call_response.dart';
import 'call.dart';
import 'ice_server_manager.dart';

/// Creates calls in both directions and tracks the ones in progress.
class CallManager {
  CallManager({
    required CallsApi callsApi,
    required IceServerManager iceServerManager,
    required String? Function() fallbackTokenProvider,
    required this.defaultWebSocketUrl,
  })  : _callsApi = callsApi,
        _iceServerManager = iceServerManager,
        _fallbackTokenProvider = fallbackTokenProvider;

  final CallsApi _callsApi;
  final IceServerManager _iceServerManager;
  final String? Function() _fallbackTokenProvider;

  /// Signaling URL for incoming calls that do not carry their own.
  String defaultWebSocketUrl;

  /// Calls in progress by `call_id`.
  final Map<String, Call> activeCalls = <String, Call>{};

  Future<Call> makeOutboundCall({
    required String to,
    String? from,
    bool isVideo = false,
  }) async {
    final Call call = _createCall(
      CallOptions(to: to, from: from ?? '', isVideo: isVideo),
    );

    try {
      // Setup WebRTC and gather Full ICE SDP
      final RTCSessionDescription offer = await call.prepareOffer();

      final MakeCallResponse response =
          await _callsApi.makeCall(to, from: from, isVideo: isVideo);
      call.callId = response.callId;
      activeCalls[response.callId] = call;

      await call.connectSignaling(response.wsUrl, response.callToken);
      call.sendWsEvent('call.offer', {'sdp': offer.sdp});
      return call;
    } catch (_) {
      unawaited(call.destroy(sendHangup: false));
      rethrow;
    }
  }

  /// The server announced an incoming call: get everything ready to answer.
  void handleRing(CallRingParams params) {
    if (params.callToken.isEmpty) {
      unawaited(_iceServerManager.ensureFresh());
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
    unawaited(_iceServerManager.ensureFresh());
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
    final Call call = _createCall(options)..callId = callId;
    activeCalls[callId] = call;
    await call.connectSignaling(wsUrl, callToken);
    return call;
  }

  /// Transfers over the call's WebSocket, or REST when it is not ours.
  Future<void> transfer(String callId, String target, {String? reason}) async {
    final Call? call = activeCalls[callId];
    if (call != null) {
      await call.transfer(target, reason: reason);
    } else {
      await _callsApi.transfer(callId, target, reason: reason);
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

  Call _createCall(CallOptions options) => Call(
        iceServers: _iceServerManager.iceServers,
        iceServersProvider: _iceServerManager.ensureFresh,
        fallbackTokenProvider: _fallbackTokenProvider,
        options: options,
      );
}
