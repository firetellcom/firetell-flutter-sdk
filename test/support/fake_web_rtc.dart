import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Answers the `flutter_webrtc` platform channels and records every call.
class FakeWebRtc {
  static const String localSdp = 'v=0 local typ srflx';
  static const MethodChannel _methods = MethodChannel('FlutterWebRTC.Method');
  static const String _peerConnectionId = 'peer_1';

  final List<MethodCall> calls = <MethodCall>[];

  /// Makes `getUserMedia` fail, as when the microphone is denied.
  bool denyMicrophone = false;

  /// Makes `getUserMedia` wait, as while the permission dialog is open.
  Future<void>? microphonePrompt;

  /// SDP type for which `setRemoteDescription` fails.
  String? refusedSdpType;

  /// Whether ICE gathering reports completion.
  bool completesGathering = true;

  MockStreamHandlerEventSink? _peerEvents;
  String _localType = 'offer';

  TestDefaultBinaryMessenger get _messenger =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  List<String> get methodNames =>
      calls.map((MethodCall call) => call.method).toList();

  List<MethodCall> callsTo(String method) =>
      calls.where((MethodCall call) => call.method == method).toList();

  void install() {
    _messenger.setMockMethodCallHandler(_methods, _handle);
    _messenger.setMockStreamHandler(
      const EventChannel('FlutterWebRTC/peerConnectionEvent$_peerConnectionId'),
      MockStreamHandler.inline(
        onListen: (Object? arguments, MockStreamHandlerEventSink events) =>
            _peerEvents = events,
      ),
    );
  }

  void uninstall() => _messenger.setMockMethodCallHandler(_methods, null);

  void emitPeerEvent(Map<String, dynamic> event) => _peerEvents?.success(event);

  void emitIceState(String state) =>
      emitPeerEvent({'event': 'iceConnectionState', 'state': state});

  void emitCandidate(String candidate) => emitPeerEvent({
        'event': 'onCandidate',
        'candidate': {
          'candidate': candidate,
          'sdpMid': '0',
          'sdpMLineIndex': 0,
        },
      });

  void emitRemoteTrack() => emitPeerEvent({
        'event': 'onTrack',
        'streams': [
          {
            'streamId': 'remote_1',
            'ownerTag': _peerConnectionId,
            'audioTracks': [_track('remote_audio', 'audio')],
            'videoTracks': <dynamic>[],
          },
        ],
        'track': _track('remote_audio', 'audio'),
        'receiver': _receiver,
      });

  Map<String, dynamic> _track(String id, String kind) => {
        'id': id,
        'label': id,
        'kind': kind,
        'enabled': true,
      };

  Map<String, dynamic> get _parameters => {
        'transactionId': '1',
        'rtcp': {'cname': '', 'reducedSize': false},
        'encodings': <dynamic>[],
        'headerExtensions': <dynamic>[],
        'codecs': <dynamic>[],
      };

  Map<String, dynamic> get _sender => {
        'senderId': 'sender_1',
        'track': _track('local_audio', 'audio'),
        'rtpParameters': _parameters,
        'ownsTrack': true,
      };

  Map<String, dynamic> get _receiver => {
        'receiverId': 'receiver_1',
        'track': _track('remote_audio', 'audio'),
        'rtpParameters': _parameters,
      };

  Future<dynamic> _handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'createPeerConnection':
        return {'peerConnectionId': _peerConnectionId};
      case 'getUserMedia':
        await microphonePrompt;
        if (denyMicrophone) throw PlatformException(code: 'denied');
        final bool hasVideo = call.arguments['constraints']['video'] == true;
        return {
          'streamId': 'local_1',
          'audioTracks': [_track('local_audio', 'audio')],
          'videoTracks': [if (hasVideo) _track('local_video', 'video')],
        };
      case 'addTrack':
        return _sender;
      case 'getTransceivers':
        return {
          'transceivers': [
            {
              'transceiverId': 'transceiver_1',
              'direction': 'sendrecv',
              'mid': '0',
              'sender': _sender,
              'receiver': _receiver,
            },
          ],
        };
      case 'createOffer' || 'createAnswer':
        _localType = call.method == 'createOffer' ? 'offer' : 'answer';
        return {'type': _localType, 'sdp': 'v=0 initial'};
      case 'setRemoteDescription':
        final String type = call.arguments['description']['type'] as String;
        if (type == refusedSdpType) throw PlatformException(code: 'refused');
        return null;
      case 'setLocalDescription':
        if (!completesGathering) return null;
        Future<void>.delayed(
          const Duration(milliseconds: 20),
          () => emitPeerEvent(
            {'event': 'iceGatheringState', 'state': 'complete'},
          ),
        );
        return null;
      case 'getLocalDescription':
        return {'type': _localType, 'sdp': localSdp};
      default:
        return null;
    }
  }
}

/// The ICE servers given to the first peer connection.
Object? iceServersOf(FakeWebRtc webRtc) => (webRtc
    .callsTo('createPeerConnection')
    .first
    .arguments['configuration'] as Map)['iceServers'];
