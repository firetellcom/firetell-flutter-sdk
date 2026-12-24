import 'dart:async';
import 'dart:developer' as developer;

import 'call/call_manager.dart';
import 'call/session/call_session.dart';
import 'call/ice_server_manager.dart';
import 'constants/api_endpoints.dart';
import 'constants/ice_servers.dart';
import 'data/api_client.dart';
import 'data/calls/calls_model.dart';
import 'data/calls/calls_repository.dart';
import 'data/calls/calls_repository_impl.dart';
import 'data/conversations/conversations_repository.dart';
import 'data/conversations/conversations_repository_impl.dart';
import 'data/phone_numbers/phone_numbers_model.dart';
import 'data/phone_numbers/phone_numbers_repository.dart';
import 'data/phone_numbers/phone_numbers_repository_impl.dart';
import 'models/models.dart';
import 'push/push_token_service.dart';
import 'realtime/realtime_events.dart';
import 'realtime/sse_stream_client.dart' show SseConnectionState;
import 'utils/device_id.dart';
import 'utils/jwt_decoder.dart';

/// SDK version.
const String sdkVersion = '1.1.2';

/// Main Firetell client for managing VoIP calls and Call Center SMS conversations.
///
/// Handles authentication, workspace metadata fetching, SSE real-time event
/// streaming, call lifecycle management, and SMS inbox/messaging.
///
/// Usage:
/// ```dart
/// final client = FiretellClient(
///   jwt: 'your_agent_jwt',
///   domain: 'ws_123.firetell.app',
/// );
///
/// final session = await client.ready;
///
/// // Outbound call
/// final call = await client.makeOutboundCall(to: '+1234567890');
///
/// // Listen for incoming calls
/// client.onCallRing.listen((params) {
///   // Show incoming call UI
/// });
///
/// // Call Center SMS Inbox
/// final inbox = await client.getConversations();
/// client.onMessageReceived.listen((event) {
///   print('New SMS from ${event.from}: ${event.body}');
/// });
/// ```
class FiretellClient {
  /// Create a new FiretellClient.
  ///
  /// [jwt] — Agent authentication JWT.
  /// [domain] — Workspace API domain (e.g. `ws_123.firetell.app`
  /// or `https://ws_123.firetell.app`).
  FiretellClient({
    required String jwt,
    required String domain,
  })  : _jwt = jwt,
        _jwtPayload = JwtDecoder.decode(jwt) {
    if (jwt.isEmpty) throw ArgumentError('jwt is required');
    if (_jwtPayload == null) throw ArgumentError('Invalid JWT');

    _baseUrl = _normalizeDomain(domain);
    _initialize();
  }

  // ─── Public Properties ────────────────────────────────────────────

  /// Current active calls: `Map<call_id, CallSession>`.
  Map<String, CallSession> get activeCalls => _callManager.activeCalls;

  /// ICE servers from workspace metadata (or defaults).
  ///
  /// May contain short-lived TURN credentials; use [ensureIceServers] to get
  /// a list that is guaranteed fresh (the SDK does this before every call).
  List<Map<String, dynamic>> get iceServers => _iceServerManager.iceServers;
  set iceServers(List<Map<String, dynamic>> servers) =>
      _iceServerManager.iceServers = servers;

  /// Local time at which the current TURN credentials expire, or `null` if
  /// the ICE servers do not expire (no TURN configured).
  ///
  /// Computed as `now + ice_servers_ttl` using the device clock (the server's
  /// `ice_servers_expires_at` is ignored to avoid clock-skew issues).
  DateTime? get iceServersExpiresAt => _iceServerManager.expiresAt;

  /// Whether the SSE stream is currently connected.
  bool get isConnected => _events.isConnected;

  /// The SDK version string.
  String get version => sdkVersion;

  /// Workspace base URL.
  String get baseUrl => _baseUrl;

  /// Current JWT.
  String get jwt => _jwt;

  /// Current session info (null if not yet authenticated).
  Session? get session => _session;

  /// Decoded JWT payload.
  JwtPayload? get jwtPayload => _jwtPayload;

  /// Future that completes when the client is fully initialized.
  Future<Session> get ready => _readyCompleter.future;

  // ─── Event Streams ─────────────────────────────────────────────────

  /// Incoming call ring notification (from SSE stream).
  Stream<CallRingParams> get onCallRing => _events.callRing.stream;

  /// Incoming call offer with SDP ready (CallSession has WS connected).
  Stream<CallSession> get onCallOffer => _events.callOffer.stream;

  /// New call created in workspace.
  Stream<Map<String, dynamic>> get onCallCreated => _events.callCreated.stream;

  /// Call started (ringing at destination).
  Stream<Map<String, dynamic>> get onCallStarted => _events.callStarted.stream;

  /// Call answered.
  Stream<Map<String, dynamic>> get onCallAnswered => _events.callAnswered.stream;

  /// Call ended.
  Stream<Map<String, dynamic>> get onCallEnded => _events.callEnded.stream;

  /// Call canceled (before answer).
  Stream<Map<String, dynamic>> get onCallCanceled => _events.callCanceled.stream;

  /// Agent state changed.
  Stream<Map<String, dynamic>> get onAgentState => _events.agentState.stream;

  /// Session state changed (null on logout/destroy).
  Stream<Session?> get onSession => _sessionController.stream;

  /// Error event.
  Stream<Object> get onError => _errorController.stream;

  /// SSE connection state changes.
  Stream<SseConnectionState> get onConnectionState => _events.connectionState.stream;

  /// Inbound SMS/MMS message received from customer.
  Stream<MessageReceivedEvent> get onMessageReceived => _events.messageReceived.stream;

  /// Outbound SMS/MMS message sent by any agent in the workspace/team.
  Stream<MessageSentEvent> get onMessageSent => _events.messageSent.stream;

  /// Message carrier delivery status updated (`queued`, `sent`, `delivered`, `failed`).
  Stream<MessageUpdatedEvent> get onMessageUpdated => _events.messageUpdated.stream;

  /// Conversation thread updated (status, assignment, unread count, or last message).
  Stream<ConversationUpdatedEvent> get onConversationUpdated => _events.conversationUpdated.stream;

  // ─── Private State ─────────────────────────────────────────────────

  String _jwt;
  JwtPayload? _jwtPayload;
  late String _baseUrl;
  Session? _session;
  final Completer<Session> _readyCompleter = Completer<Session>();
  final StreamController<Session?> _sessionController =
      StreamController<Session?>.broadcast();
  final StreamController<Object> _errorController =
      StreamController<Object>.broadcast();

  late final ApiClient _apiClient =
      ApiClient(baseUrl: _baseUrl, readToken: () => _jwt);
  late final CallsRepository _callsRepository =
      CallsRepositoryImpl(apiClient: _apiClient);
  late final PhoneNumbersRepository _phoneNumbersRepository =
      PhoneNumbersRepositoryImpl(apiClient: _apiClient);
  late final ConversationsRepository _conversationsRepository =
      ConversationsRepositoryImpl(apiClient: _apiClient);
  late final IceServerManager _iceServerManager =
      IceServerManager(apiClient: _apiClient, metadataReady: ready);
  late final CallManager _callManager = CallManager(
    callsRepository: _callsRepository,
    iceServerManager: _iceServerManager,
    agentToken: _jwt,
    defaultWebSocketUrl:
        'wss://${_baseUrl.replaceFirst(RegExp(r'^https?://'), '')}/ws',
  );
  late final RealtimeEvents _events = RealtimeEvents(
    onIncomingCall: (CallRingParams params) {
      // Without a token, only the push for this call can open it
      if (params.callToken.isEmpty) return;
      _callManager.handleIncomingCall(params).ignore();
    },
    onCallOver: _callManager.closeCall,
    onConnectionRejected: (Exception error) {
      _session = null;
      _errorController.add(error);
      _sessionController.add(null);
    },
  );

  // ─── Initialization ────────────────────────────────────────────────

  /// `ws_123.firetell.app/` → `https://ws_123.firetell.app`
  static String _normalizeDomain(String domain) {
    if (domain.isEmpty) throw ArgumentError('Workspace domain is required');
    final String address =
        domain.endsWith('/') ? domain.substring(0, domain.length - 1) : domain;
    return address.startsWith(RegExp('https?://'))
        ? address
        : 'https://$address';
  }

  /// Loads the workspace settings, opens the event stream, then completes
  /// [ready].
  Future<void> _initialize() async {
    try {
      final Map<String, dynamic> metadata =
          await _apiClient.get(ApiEndpoints.workspaceMetadata);
      final List<dynamic>? webSocketServers =
          metadata['ws_servers'] as List<dynamic>?;
      if (webSocketServers != null && webSocketServers.isNotEmpty) {
        _callManager.defaultWebSocketUrl = webSocketServers.first.toString();
      }
      _iceServerManager.apply(metadata);
      _events.connect(url: '$_baseUrl${ApiEndpoints.eventStream}', token: _jwt);

      final Session session = Session(
        sessionId: 'ses_${DateTime.now().millisecondsSinceEpoch}',
        username: _jwtPayload?.sub ?? '',
        displayName: _jwtPayload?.sub ?? '',
        domain: _jwtPayload?.domain ?? '',
        expiresAt: (_jwtPayload?.exp ?? 0) * 1000,
      );
      _session = session;
      _sessionController.add(session);
      _readyCompleter.complete(session);
    } catch (e) {
      developer.log(
        'FiretellClient: Error fetching workspace metadata: $e',
        name: 'FiretellSDK',
      );
      _readyCompleter.completeError(
        e is Exception ? e : Exception('Failed to fetch workspace metadata'),
      );
    }
  }

  // ─── ICE Servers / TURN Credentials ────────────────────────────────

  /// Ensure ICE servers (TURN credentials) stay valid for at least
  /// [minValidity] (default 6h), refreshing from the server when needed.
  ///
  /// Never throws: on failure the cached servers are returned (STUN keeps
  /// working even if TURN credentials expired). Called automatically before
  /// each call's `RTCPeerConnection` is created, and prefetched (without
  /// awaiting) when an incoming call rings.
  Future<List<Map<String, dynamic>>> ensureIceServers({
    Duration minValidity = iceRefreshThreshold,
  }) =>
      _iceServerManager.ensureFresh(minValidity: minValidity);

  /// Fetch fresh ICE servers (TURN credentials) from
  /// `GET /api/v1/ice-servers`.
  ///
  /// Concurrent calls share the same in-flight request. Times out after 3s.
  /// Never throws; returns `true` if the servers were refreshed, `false` on
  /// failure (cached servers are kept).
  Future<bool> refreshIceServers() => _iceServerManager.refresh();

  // ─── Push ──────────────────────────────────────────────────────────

  /// Ingest and parse an incoming push notification payload for SMS messages or conversations.
  ///
  /// Dispatches to [onMessageReceived] or [onConversationUpdated] if the push
  /// event matches `message.received` or `conversation.updated`.
  ///
  /// Returns `true` if the payload was recognized and handled.
  bool handlePushEvent(Map<String, dynamic> payload) =>
      _events.handlePush(payload);

  // ─── REST API ──────────────────────────────────────────────────────

  /// Call the REST API to initiate a new outbound call.
  ///
  /// Returns call metadata including `call_id`, `call_token`, and `ws_url`.
  Future<MakeCallResponse> initiateCallRest(
    String to, {
    String? from,
    bool isVideo = false,
  }) =>
      _callsRepository.makeCall(
        MakeCallPayload(to: to, from: from, isVideo: isVideo),
      );

  /// Fetch phone numbers (DIDs) accessible by the authenticated agent/team.
  ///
  /// Calls `GET /api/v1/call-center/phone-numbers` using the agent's JWT.
  ///
  /// Use these numbers as outbound caller ID (`from`) when calling external
  /// mobile or landline numbers (PSTN).
  Future<List<PhoneNumber>> getPhoneNumbers({
    int page = 1,
    int limit = 100,
  }) async {
    final PhoneNumbersResponse response =
        await getPhoneNumbersResponse(page: page, limit: limit);
    return response.data;
  }

  /// Fetch paginated phone numbers response including metadata.
  Future<PhoneNumbersResponse> getPhoneNumbersResponse({
    int page = 1,
    int limit = 100,
  }) =>
      _phoneNumbersRepository.getPhoneNumbers(
        ListPhoneNumbersQuery(page: page, limit: limit),
      );

  // ─── Call Center SMS Conversations ─────────────────────────────────

  /// List conversation threads (SMS Inbox) for Call Center agents.
  ///
  /// Calls `GET /api/v1/call-center/conversations` using the agent's JWT.
  Future<ConversationsResponse> getConversations([
    ListConversationsQuery? query,
  ]) =>
      _conversationsRepository.getConversations(query);

  /// Get details of a single conversation thread.
  ///
  /// Calls `GET /api/v1/call-center/conversations/:id` using the agent's JWT.
  Future<Conversation> getConversation(String conversationId) =>
      _conversationsRepository.getConversation(conversationId);

  /// Start a new conversation thread or send initial outbound SMS to a client.
  ///
  /// Calls `POST /api/v1/call-center/conversations` using the agent's JWT.
  Future<StartConversationResponse> startConversation(
    StartConversationPayload payload,
  ) =>
      _conversationsRepository.startConversation(payload);

  /// Update conversation thread metadata (assign agent, assign team, status open/closed).
  ///
  /// Calls `PATCH /api/v1/call-center/conversations/:id` using the agent's JWT.
  Future<Conversation> updateConversation(
    String conversationId,
    UpdateConversationPayload payload,
  ) =>
      _conversationsRepository.updateConversation(conversationId, payload);

  /// Mark conversation messages as read by agent.
  ///
  /// Calls `PATCH /api/v1/call-center/conversations/:id/read` using the agent's JWT.
  Future<MarkAsReadResponse> markConversationAsRead(
    String conversationId,
  ) =>
      _conversationsRepository.markAsRead(conversationId);

  /// Get message history for a conversation thread in chronological order.
  ///
  /// Calls `GET /api/v1/call-center/conversations/:id/messages` using the agent's JWT.
  Future<ConversationMessagesResponse> getConversationMessages(
    String conversationId, [
    ListMessagesQuery? query,
  ]) =>
      _conversationsRepository.getMessages(conversationId, query);

  /// Send SMS/MMS message to client in an existing conversation thread.
  ///
  /// Calls `POST /api/v1/call-center/conversations/:id/messages` using the agent's JWT.
  Future<ConversationMessage> sendConversationMessage(
    String conversationId,
    SendConversationMessagePayload payload,
  ) =>
      _conversationsRepository.sendMessage(conversationId, payload);

  // ─── Call Session Management ───────────────────────────────────────

  /// Create a new [IncomingCall] instance and connect its dedicated per-call
  /// WebSocket signaling channel.
  Future<IncomingCall> createCallSession({
    required String callToken,
    required String wsUrl,
    required String callId,
    CallInformation callInformation = const CallInformation(),
  }) =>
      _callManager.handleIncomingCall(CallRingParams(
        callId: callId,
        callToken: callToken,
        wsUrl: wsUrl,
        callerNumber: callInformation.from,
        callerName: callInformation.fromName,
        callerAvatar: callInformation.fromAvatar,
        calleeNumber: callInformation.to,
        isTransfer: callInformation.isTransfer,
        transferReason: callInformation.transferReason,
        isVideo: callInformation.isVideo,
      ));

  /// Initiate a new outbound call.
  ///
  /// Creates an [OutboundCall], sets up WebRTC media, gathers Full ICE candidates,
  /// calls the REST API, connects the per-call WebSocket, and sends
  /// the SDP offer.
  ///
  /// Returns the [OutboundCall] instance for controlling the call.
  Future<OutboundCall> makeOutboundCall({
    required String to,
    String? from,
    bool isVideo = false,
  }) =>
      _callManager.makeOutboundCall(to: to, from: from, isVideo: isVideo);

  /// Handle an incoming call from a VoIP push notification.
  ///
  /// Creates an [IncomingCall] instance from the push payload parameters and
  /// connects the signaling WebSocket. The call is NOT auto-answered —
  /// the consumer must call `call.accept()` when the user taps answer.
  ///
  /// ```dart
  /// final call = await client.handlePushIncomingCall(ringParams);
  /// // User taps "Answer" on CallKit / flutter_callkit_incoming
  /// await call.accept();
  /// ```
  Future<IncomingCall> handlePushIncomingCall(CallRingParams params) =>
      _callManager.handleIncomingCall(params);

  /// Send a call transfer via WebSocket or REST API fallback.
  Future<void> sendTransfer(
    String callId,
    String target, {
    String? reason,
  }) =>
      _callManager.transfer(callId, target, reason: reason);

  // ─── Lifecycle ─────────────────────────────────────────────────────

  /// Logout the agent — unregisters the device push token from the backend
  /// via `POST /api/v1/me/logout` (preventing incoming push notifications
  /// after logout), hangs up all active calls, closes the SSE stream,
  /// and cleans up the local session.
  ///
  /// If [deviceId] is omitted, it automatically uses the persistent device ID
  /// from [DeviceIdHelper.getOrCreate()].
  Future<void> logout({String? deviceId}) async {
    // 1. Unregister device push token from backend so device no longer rings
    try {
      final String resolvedDeviceId =
          deviceId ?? await DeviceIdHelper.getOrCreate();
      await PushTokenService.logout(
        baseUrl: _baseUrl,
        jwt: _jwt,
        deviceId: resolvedDeviceId,
      );
    } catch (e) {
      developer.log(
        'FiretellClient.logout: failed to remove push token from backend: $e',
        name: 'FiretellSDK',
      );
    }

    // 2. Hangup all active calls
    _callManager.closeAll();

    // 3. Clean up local session and SSE stream
    _events.close();
    _session = null;
    _sessionController.add(null);
  }

  /// Fully destroy the client — cleanup everything without server
  /// communication.
  void destroy() {
    _callManager.closeAll();
    _events.dispose();
    _session = null;
    _jwtPayload = null;
    _jwt = '';
    _sessionController.close();
    _errorController.close();
  }
}
