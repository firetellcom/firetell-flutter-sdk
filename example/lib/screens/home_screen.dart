import 'dart:async';

import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter/material.dart';
import 'package:flutter_callkit_incoming/entities/call_event.dart' as callkit;
import 'package:flutter_callkit_incoming/entities/call_kit_params.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';


import '../services/push_notification_service.dart';
import 'call_screen.dart';
import 'conversations_screen.dart';
import 'dialpad_screen.dart';
import 'new_conversation_screen.dart';
import 'video_call_screen.dart';

/// Home screen — shows connection status, incoming call events, and
/// provides access to the dial pad.
///
/// Also wires up:
/// - Push token registration (FCM / APNs)
/// - CallKit event listener for push-originated answer/decline
/// - SSE incoming call dialog for foreground calls
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.client, required this.session});

  final FiretellClient client;
  final Session session;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late final CallKitHandler _callKitHandler;
  late final StreamSubscription<SseConnectionState> _connectionSub;
  StreamSubscription<callkit.CallEvent?>? _callKitEventSub;
  SseConnectionState _connectionState = SseConnectionState.connecting;
  final List<String> _eventLog = <String>[];
  int _selectedTabIndex = 0;

  @override
  void initState() {
    super.initState();

    // 1. Register push tokens with Firetell backend
    _registerPushTokens();

    // 2. Listen to SSE connection state
    _connectionSub = widget.client.onConnectionState.listen((SseConnectionState state) {
      setState(() => _connectionState = state);
      _log('SSE: ${state.name}');
    });

    // 3. Setup CallKit handler for the SDK-level WS+WebRTC flow
    _callKitHandler = CallKitHandler(client: widget.client);

    _callKitHandler.onCallConnected = (CallSession call) {
      _log('Call connected: ${call.callId}');
      _navigateToCallScreen(call);
    };

    _callKitHandler.onCallDeclined = (String callId) {
      _log('Call declined: $callId');
    };

    _callKitHandler.onCallError = (String callId, Object error) {
      _log('Call error: $callId — $error');
    };

    // 4. Listen for CallKit events from push-originated calls
    //
    // When the app is in background/terminated and a VoIP push arrives:
    //   background handler → showIncomingCallFromPush() → native CallKit UI
    //   user answers → EVENT_ACTION_CALL_ACCEPT fires HERE in foreground
    //
    // We need to intercept this and connect WS + WebRTC.
    _callKitEventSub =
        FlutterCallkitIncoming.onEvent.listen(_handleCallKitEvent);

    // 5. Check if app was opened from a missed CallKit action
    _checkPendingCallKitActions();

    // 6. Incoming calls while the app is open (SSE)
    widget.client.onCallRing.listen((CallRingParams params) async {
      _log('Ring: ${params.callerName} (${params.callerNumber})');
      if (params.callToken.isEmpty) return; // the push will bring the token
      try {
        final IncomingCall call =
            await widget.client.handlePushIncomingCall(params);
        if (mounted) _showIncomingCallDialog(call);
      } catch (e) {
        _log('Incoming call failed: $e');
      }
    });

    // 7. Listen to call lifecycle events
    widget.client.onCallEnded.listen((Map<String, dynamic> data) {
      _log('Ended: ${data['call_id'] ?? data['id'] ?? ''}');
    });

    widget.client.onCallCanceled.listen((Map<String, dynamic> data) {
      _log('Canceled: ${data['call_id'] ?? data['id'] ?? ''}');
      // Dismiss CallKit UI if still showing
      final String? callId =
          data['call_id']?.toString() ?? data['id']?.toString();
      if (callId != null) {
        FlutterCallkitIncoming.endCall(callId);
      }
    });
    // 8. Listen to SMS events
    widget.client.onMessageReceived.listen((MessageReceivedEvent event) {
      _log('SMS from ${event.clientNumber}: ${event.body}');
      if (_selectedTabIndex != 1 && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('New SMS from ${event.clientNumber}: ${event.body}'),
            action: SnackBarAction(
              label: 'View',
              onPressed: () {
                setState(() => _selectedTabIndex = 1);
              },
            ),
          ),
        );
      }
    });

    widget.client.onMessageSent.listen((MessageSentEvent event) {
      _log('SMS sent to ${event.clientNumber}: ${event.body}');
    });

    widget.client.onConversationUpdated.listen((ConversationUpdatedEvent event) {
      _log('Conversation ${event.id} updated: status=${event.status ?? ""}');
    });

  }

  @override
  void dispose() {
    _connectionSub.cancel();
    _callKitEventSub?.cancel();
    _callKitHandler.dispose();
    super.dispose();
  }

  // ─── Push Registration ─────────────────────────────────────────────

  Future<void> _registerPushTokens() async {
    try {
      await PushNotificationService.initialize(client: widget.client);
      _log('Push tokens registered');
    } catch (e) {
      _log('Push registration failed: $e');
    }
  }

  // ─── CallKit Event Handler (Push-originated calls) ─────────────────

  Future<void> _handleCallKitEvent(callkit.CallEvent? event) async {
    if (event == null) return;

    switch (event) {
      case callkit.CallEventActionCallAccept():
        await _handlePushCallAccept(event);
      case callkit.CallEventActionCallDecline():
        await _handlePushCallDecline(event);
      case callkit.CallEventActionCallEnded():
        _handlePushCallEnded(event);
      case callkit.CallEventActionCallTimeout():
        _handlePushCallTimeout(event);
      default:
        break;
    }
  }

  /// User answered from CallKit UI (could be from lock screen / background).
  ///
  /// The `extra` map in CallKitParams contains the original push payload
  /// (CallRingParams.toMap()), so we have call_token and ws_url to
  /// connect the per-call WebSocket.
  Future<void> _handlePushCallAccept(callkit.CallEventActionCallAccept event) async {
    final String callId = event.callKitParams.id;
    final Map<String, dynamic>? extra = event.callKitParams.extra;

    if (extra == null) {
      _log('Accept: missing extra data');
      return;
    }

    // Check if this call is already being handled by CallKitHandler
    if (widget.client.activeCalls.containsKey(callId)) {
      _log('Accept: call $callId already active, skipping');
      return;
    }

    _log('Answering push call: $callId');

    try {
      // Reconstruct CallRingParams from the extra data stored in CallKitParams
      final CallRingParams params = CallRingParams.fromMap(extra);

      // Connect WS + setup WebRTC + send call.answer
      final IncomingCall call = await widget.client.handlePushIncomingCall(params);
      await call.accept();

      _log('Push call connected: $callId');
      _navigateToCallScreen(call);
    } catch (e) {
      _log('Push call accept failed: $e');
      // End CallKit call since setup failed
      FlutterCallkitIncoming.endCall(callId);
    }
  }

  /// User declined from CallKit UI — fast HTTP reject, no WS needed.
  Future<void> _handlePushCallDecline(callkit.CallEventActionCallDecline event) async {
    final String callId = event.callKitParams.id;
    final Map<String, dynamic>? extra = event.callKitParams.extra;

    if (extra == null) return;

    _log('Declining push call: $callId');

    final String? callToken = extra['call_token'] as String?;
    if (callToken != null) {
      final IncomingCall call = IncomingCall.fromPush(iceServers: widget.client.iceServers);
      call.callId = callId;
      await call.rejectViaHttp(
        baseUrl: widget.client.baseUrl,
        callToken: callToken,
      );
    }
  }

  void _handlePushCallEnded(callkit.CallEventActionCallEnded event) {
    final String callId = event.callKitParams.id;

    final CallSession? call = widget.client.activeCalls[callId];
    if (call != null) {
      call.hangup();
    }
  }

  void _handlePushCallTimeout(callkit.CallEventActionCallTimeout event) {
    final String callId = event.id;
    _log('Push call timed out: $callId');
  }

  /// Check for pending CallKit actions when app launches
  /// (e.g., user answered from terminated state, app is now in foreground).
  Future<void> _checkPendingCallKitActions() async {
    final List<CallKitParams> activeCalls = await FlutterCallkitIncoming.activeCalls();
    if (activeCalls.isNotEmpty) {
      _log('Found ${activeCalls.length} pending CallKit call(s)');
      // These will be handled by the onEvent listener above
    }
  }

  // ─── UI Helpers ────────────────────────────────────────────────────

  void _log(String message) {
    final DateTime now = DateTime.now();
    final String time =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    setState(() {
      _eventLog.insert(0, '[$time] $message');
      if (_eventLog.length > 50) _eventLog.removeLast();
    });
  }

  void _navigateToCallScreen(CallSession call) {
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => call.isVideo
            ? VideoCallScreen(call: call)
            : CallScreen(call: call),
      ),
    );
  }

  /// Show in-app incoming call dialog (foreground SSE flow).
  ///
  /// This is used when the app is in foreground and the incoming call
  /// arrives via SSE (not push). Push-originated calls use native
  /// CallKit UI instead.
  void _showIncomingCallDialog(IncomingCall call) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext ctx) => AlertDialog(
        title: Text(call.isVideo ? 'Incoming Video Call' : 'Incoming Call'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(call.isVideo ? Icons.videocam : Icons.phone_callback,
                size: 48,
                color: call.isVideo
                    ? Theme.of(ctx).colorScheme.primary
                    : null),
            const SizedBox(height: 16),
            Text(
              call.fromName.isNotEmpty ? call.fromName : call.from,
              style: Theme.of(ctx).textTheme.titleLarge,
            ),
            if (call.from.isNotEmpty)
              Text(call.from,
                  style: Theme.of(ctx).textTheme.bodyMedium),
          ],
        ),
        actions: <Widget>[
          TextButton.icon(
            onPressed: () async {
              Navigator.of(ctx).pop();
              await call.reject();
              _log('Rejected: ${call.callId}');
            },
            icon: const Icon(Icons.call_end, color: Colors.red),
            label: const Text('Decline'),
          ),
          FilledButton.icon(
            onPressed: () async {
              Navigator.of(ctx).pop();
              try {
                await call.accept();
                _log('Accepted: ${call.callId}');
                _navigateToCallScreen(call);
              } catch (e) {
                _log('Accept error: $e');
              }
            },
            icon: const Icon(Icons.call),
            label: const Text('Answer'),
          ),
        ],
      ),
    );
  }

  Future<void> _logout() async {
    await widget.client.logout();
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => const _LoggedOutScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool isConnected = _connectionState == SseConnectionState.connected;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _selectedTabIndex == 0
              ? 'Agent: ${widget.session.username}'
              : 'SMS Conversations',
        ),
        actions: <Widget>[
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Icon(
              Icons.circle,
              size: 12,
              color: isConnected ? Colors.green : Colors.orange,
            ),
          ),
          IconButton(
            onPressed: _logout,
            icon: const Icon(Icons.logout),
            tooltip: 'Logout',
          ),
        ],
      ),
      body: IndexedStack(
        index: _selectedTabIndex,
        children: <Widget>[
          // Tab 0: Calls & Events
          Column(
            children: <Widget>[
              // Status card
              Card(
                margin: const EdgeInsets.all(16),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        isConnected ? Icons.cloud_done : Icons.cloud_off,
                        color: isConnected ? Colors.green : Colors.orange,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              isConnected ? 'Connected' : 'Connecting...',
                              style: theme.textTheme.titleMedium,
                            ),
                            Text(
                              widget.session.domain,
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                      Text(
                        '${widget.client.activeCalls.length} active',
                        style: theme.textTheme.labelLarge,
                      ),
                    ],
                  ),
                ),
              ),

              // Event log
              Expanded(
                child: _eventLog.isEmpty
                    ? const Center(
                        child: Text(
                          'No events yet.\nMake a call, send an SMS, or wait for events.',
                          textAlign: TextAlign.center,
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: _eventLog.length,
                        itemBuilder: (_, int i) => Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text(
                            _eventLog[i],
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                      ),
              ),
            ],
          ),

          // Tab 1: SMS Inbox
          ConversationsScreen(
            client: widget.client,
            embedded: true,
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _selectedTabIndex,
        onDestinationSelected: (int index) {
          setState(() => _selectedTabIndex = index);
        },
        destinations: const <Widget>[
          NavigationDestination(
            icon: Icon(Icons.phone_in_talk_outlined),
            selectedIcon: Icon(Icons.phone_in_talk),
            label: 'Calls & Logs',
          ),
          NavigationDestination(
            icon: Icon(Icons.chat_outlined),
            selectedIcon: Icon(Icons.chat),
            label: 'SMS Inbox',
          ),
        ],
      ),
      floatingActionButton: _selectedTabIndex == 0
          ? FloatingActionButton.extended(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => DialpadScreen(client: widget.client),
                  ),
                );
              },
              icon: const Icon(Icons.dialpad),
              label: const Text('Dial'),
            )
          : FloatingActionButton.extended(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => NewConversationScreen(client: widget.client),
                  ),
                );
              },
              icon: const Icon(Icons.add_comment),
              label: const Text('New SMS'),
            ),
    );
  }
}

class _LoggedOutScreen extends StatelessWidget {
  const _LoggedOutScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.logout, size: 64),
            const SizedBox(height: 16),
            const Text('Logged out'),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: () {
                // This should navigate back to LoginScreen
                Navigator.of(context).pushReplacement(
                  MaterialPageRoute<void>(
                    builder: (_) => const _LoggedOutScreen(),
                  ),
                );
              },
              child: const Text('Login again'),
            ),
          ],
        ),
      ),
    );
  }
}
