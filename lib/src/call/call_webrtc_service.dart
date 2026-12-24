import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../constants/ice_servers.dart';

/// The WebRTC side of one call: microphone, camera, peer connection and SDP.
class CallWebrtcService {
  CallWebrtcService({required this.onConnected, required this.onFailed});

  static const Duration _iceGatheringTimeout = Duration(milliseconds: 2500);

  /// Audio can flow in both directions.
  final void Function() onConnected;

  /// The media connection failed and will not recover.
  final void Function() onFailed;

  final StreamController<MediaStream?> _localStreamController =
      StreamController<MediaStream?>.broadcast();
  final StreamController<MediaStream?> _remoteStreamController =
      StreamController<MediaStream?>.broadcast();
  final StreamController<String> _iceStateController =
      StreamController<String>.broadcast();

  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  String? _remoteSetupRole;
  bool _isDisposed = false;

  Stream<MediaStream?> get onLocalStream => _localStreamController.stream;
  Stream<MediaStream?> get onRemoteStream => _remoteStreamController.stream;
  Stream<String> get onIceState => _iceStateController.stream;

  MediaStream? get localStream => _localStream;
  MediaStream? get remoteStream => _remoteStream;
  bool get isOpen => _peerConnection != null;

  /// Creates the peer connection and captures the microphone (and camera).
  Future<void> open({
    required List<Map<String, dynamic>> iceServers,
    required bool video,
  }) async {
    final RTCPeerConnection peerConnection =
        await createPeerConnection(<String, dynamic>{
      'iceServers': iceServers.isNotEmpty ? iceServers : defaultIceServers,
      'sdpSemantics': 'unified-plan',
    });
    if (_isDisposed) {
      unawaited(peerConnection.close());
      throw StateError('Call ended while opening media');
    }
    _peerConnection = peerConnection;

    peerConnection.onIceConnectionState = (RTCIceConnectionState state) {
      _emit(_iceStateController, state.toString());
      switch (state) {
        case RTCIceConnectionState.RTCIceConnectionStateConnected ||
              RTCIceConnectionState.RTCIceConnectionStateCompleted:
          onConnected();
        case RTCIceConnectionState.RTCIceConnectionStateFailed:
          onFailed();
        default:
          // "Disconnected" often recovers by itself, unlike "failed"
          break;
      }
    };
    peerConnection.onConnectionState = (RTCPeerConnectionState state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        onFailed();
      }
    };
    peerConnection.onTrack = _handleRemoteTrack;

    final MediaStream localStream = await navigator.mediaDevices
        .getUserMedia(<String, dynamic>{'audio': true, 'video': video});
    if (!identical(_peerConnection, peerConnection)) {
      _releaseStream(localStream);
      throw StateError('Call ended while opening media');
    }
    _localStream = localStream;
    // Android may start on the loudspeaker
    if (!video && defaultTargetPlatform == TargetPlatform.android) {
      Helper.setSpeakerphoneOn(false).catchError((Object _) {});
    }
    for (final MediaStreamTrack track in localStream.getTracks()) {
      await peerConnection.addTrack(track, localStream);
    }
    _emit(_localStreamController, localStream);
  }

  void _handleRemoteTrack(RTCTrackEvent event) {
    if (event.streams.isNotEmpty) {
      _remoteStream = event.streams.first;
    } else if (_remoteStream != null) {
      _remoteStream!.addTrack(event.track);
    } else {
      createLocalMediaStream('remote').then((MediaStream stream) {
        _remoteStream = stream..addTrack(event.track);
        _emit(_remoteStreamController, stream);
      });
      return;
    }
    _emit(_remoteStreamController, _remoteStream);
  }

  // ─── SDP ───────────────────────────────────────────────────────────

  /// Creates a local offer that already contains the ICE candidates.
  Future<RTCSessionDescription> createOffer() async {
    final RTCPeerConnection peerConnection = _peerConnection!;
    await peerConnection.setLocalDescription(
        await peerConnection.createOffer(<String, dynamic>{}));
    return _waitForIceCandidates(peerConnection);
  }

  /// Creates a local answer that already contains the ICE candidates.
  Future<RTCSessionDescription> createAnswer() async {
    final RTCPeerConnection peerConnection = _peerConnection!;
    await peerConnection.setLocalDescription(
        await peerConnection.createAnswer(<String, dynamic>{}));
    return _waitForIceCandidates(peerConnection);
  }

  /// Changes the direction of the tracks we send, then creates a new offer.
  Future<RTCSessionDescription> renegotiate(
    TransceiverDirection direction,
  ) async {
    for (final RTCRtpTransceiver transceiver
        in await _peerConnection!.getTransceivers()) {
      if (transceiver.sender.track != null) {
        await transceiver.setDirection(direction);
      }
    }
    return createOffer();
  }

  /// Applies the other party's SDP. Throws when it is refused.
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    final RTCPeerConnection? peerConnection = _peerConnection;
    if (peerConnection == null) return;
    // Skip duplicate answer
    if (description.type == 'answer' &&
        peerConnection.signalingState ==
            RTCSignalingState.RTCSignalingStateStable) {
      return;
    }
    await peerConnection.setRemoteDescription(
      RTCSessionDescription(
        _keepSetupRole(description.sdp ?? ''),
        description.type,
      ),
    );
  }

  /// Keeps the DTLS role agreed first: changing it on renegotiation fails
  /// with 'Failed to set SSL role'.
  String _keepSetupRole(String sdp) {
    final RegExp setupLine = RegExp(r'a=setup:(active|passive|actpass)');
    final String? role = setupLine.firstMatch(sdp)?.group(1);
    if (role != 'active' && role != 'passive') return sdp;
    final String agreedRole = _remoteSetupRole ??= role!;
    return role == agreedRole
        ? sdp
        : sdp.replaceAll(setupLine, 'a=setup:$agreedRole');
  }

  /// Firetell's media server requires Full ICE (not Trickle ICE), so the SDP
  /// is only sent once the candidates are in it: when gathering completes, a
  /// public (srflx) address is found, or time is up.
  Future<RTCSessionDescription> _waitForIceCandidates(
    RTCPeerConnection peerConnection,
  ) async {
    if (peerConnection.iceGatheringState ==
        RTCIceGatheringState.RTCIceGatheringStateComplete) {
      final RTCSessionDescription? description =
          await peerConnection.getLocalDescription();
      if (description != null) return description;
    }

    final Completer<void> gathered = Completer<void>();
    void finish() {
      if (!gathered.isCompleted) gathered.complete();
    }

    peerConnection.onIceCandidate = (RTCIceCandidate candidate) {
      // An empty candidate signals the end of gathering
      final String text = candidate.candidate ?? '';
      if (text.isEmpty || text.contains('typ srflx')) finish();
    };
    peerConnection.onIceGatheringState = (RTCIceGatheringState state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete) finish();
    };
    final Timer timeoutTimer = Timer(_iceGatheringTimeout, finish);

    await gathered.future;
    timeoutTimer.cancel();
    peerConnection.onIceCandidate = null;
    peerConnection.onIceGatheringState = null;

    final RTCSessionDescription? description =
        await peerConnection.getLocalDescription();
    if (description == null) {
      throw StateError('No local description after ICE gathering');
    }
    return description;
  }

  // ─── Tracks ────────────────────────────────────────────────────────

  void setMicrophoneEnabled(bool enabled) {
    for (final MediaStreamTrack track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
  }

  void setCameraEnabled(bool enabled) {
    for (final MediaStreamTrack track
        in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
  }

  Future<void> switchCamera() async {
    final List<MediaStreamTrack> tracks =
        _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (tracks.isNotEmpty) await Helper.switchCamera(tracks.first);
  }

  // ─── Cleanup ───────────────────────────────────────────────────────

  /// Releases the peer connection, microphone and camera. Can be reopened.
  void close() {
    _remoteSetupRole = null;

    final RTCPeerConnection? peerConnection = _peerConnection;
    _peerConnection = null;
    if (peerConnection != null) {
      peerConnection
        ..onIceCandidate = null
        ..onIceConnectionState = null
        ..onConnectionState = null
        ..onIceGatheringState = null
        ..onTrack = null
        ..close();
    }

    final MediaStream? localStream = _localStream;
    _localStream = null;
    if (localStream != null) {
      _releaseStream(localStream);
      _emit(_localStreamController, null);
    }

    if (_remoteStream != null) {
      _remoteStream = null;
      _emit(_remoteStreamController, null);
    }
  }

  void _releaseStream(MediaStream stream) {
    for (final MediaStreamTrack track in stream.getTracks()) {
      track.stop();
    }
    stream.dispose();
  }

  /// Releases everything, including the streams.
  void dispose() {
    _isDisposed = true;
    close();
    _localStreamController.close();
    _remoteStreamController.close();
    _iceStateController.close();
  }

  void _emit<T>(StreamController<T> controller, T value) {
    if (!controller.isClosed) controller.add(value);
  }
}
