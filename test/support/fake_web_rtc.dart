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
      emitPeerEvent(<String, dynamic>{'event': 'iceConnectionState', 'state': state});

  void emitCandidate(String candidate) => emitPeerEvent(<String, dynamic>{
        'event': 'onCandidate',
        'candidate': <String, Object>{
          'candidate': candidate,
          'sdpMid': '0',
          'sdpMLineIndex': 0,
        },
      });

  void emitRemoteTrack() => emitPeerEvent(<String, dynamic>{
        'event': 'onTrack',
        'streams': <Map<String, Object>>[
          <String, Object>{
            'streamId': 'remote_1',
            'ownerTag': _peerConnectionId,
            'audioTracks': <Map<String, dynamic>>[_track('remote_audio', 'audio')],
            'videoTracks': <dynamic>[],
          },
        ],
        'track': _track('remote_audio', 'audio'),
        'receiver': _receiver,
      });

  Map<String, dynamic> _track(String id, String kind) => <String, dynamic>{
        'id': id,
        'label': id,
        'kind': kind,
        'enabled': true,
      };

  Map<String, dynamic> get _parameters => <String, dynamic>{
        'transactionId': '1',
        'rtcp': <String, Object>{'cname': '', 'reducedSize': false},
        'encodings': <dynamic>[],
        'headerExtensions': <dynamic>[],
        'codecs': <dynamic>[],
      };

  Map<String, dynamic> get _sender => <String, dynamic>{
        'senderId': 'sender_1',
        'track': _track('local_audio', 'audio'),
        'rtpParameters': _parameters,
        'ownsTrack': true,
      };

  Map<String, dynamic> get _receiver => <String, dynamic>{
        'receiverId': 'receiver_1',
        'track': _track('remote_audio', 'audio'),
        'rtpParameters': _parameters,
      };

  Future<dynamic> _handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'createPeerConnection':
        return <String, String>{'peerConnectionId': _peerConnectionId};
      case 'getUserMedia':
        await microphonePrompt;
        if (denyMicrophone) throw PlatformException(code: 'denied');
        final bool hasVideo = call.arguments['constraints']['video'] == true;
        return <String, Object>{
          'streamId': 'local_1',
          'audioTracks': <Map<String, dynamic>>[_track('local_audio', 'audio')],
          'videoTracks': <Map<String, dynamic>>[if (hasVideo) _track('local_video', 'video')],
        };
      case 'addTrack':
        return _sender;
      case 'getTransceivers':
        return <String, List<Map<String, Object>>>{
          'transceivers': <Map<String, Object>>[
            <String, Object>{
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
        return <String, String>{'type': _localType, 'sdp': 'v=0 initial'};
      case 'setRemoteDescription':
        final String type = call.arguments['description']['type'] as String;
        if (type == refusedSdpType) throw PlatformException(code: 'refused');
        return null;
      case 'setLocalDescription':
        if (!completesGathering) return null;
        Future<void>.delayed(
          const Duration(milliseconds: 20),
          () => emitPeerEvent(
            <String, dynamic>{'event': 'iceGatheringState', 'state': 'complete'},
          ),
        );
        return null;
      case 'getLocalDescription':
        return <String, String>{'type': _localType, 'sdp': localSdp};
      default:
        return null;
    }
  }
}

/// The ICE servers given to the first peer connection.
Object? iceServersOf(FakeWebRtc webRtc) => (webRtc
    .callsTo('createPeerConnection')
    .first
    .arguments['configuration'] as Map<dynamic, dynamic>)['iceServers'];
