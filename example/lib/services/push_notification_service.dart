import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:firetell_flutter_sdk/firetell_flutter_sdk.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_callkit_incoming/entities/call_kit_params.dart';
import 'package:flutter_callkit_incoming/entities/ios_params.dart';
import 'package:flutter_callkit_incoming/entities/android_params.dart';
import 'package:flutter_callkit_incoming/entities/notification_params.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:flutter/material.dart';
import '../screens/chat_screen.dart';
import 'cold_start_call_handler.dart';

/// Service that bridges platform push notifications (FCM / APNs) with
/// the Firetell SDK and flutter_callkit_incoming.
///
/// Responsible for:
/// 1. Requesting push permissions and obtaining tokens
/// 2. Registering tokens with the Firetell backend
/// 3. Showing/dismissing native incoming call UI from push payloads
/// 4. Handling foreground FCM messages
class PushNotificationService {
  PushNotificationService._();

  static final FirebaseMessaging _messaging = FirebaseMessaging.instance;

  // ─── Initialization ────────────────────────────────────────────────

  /// Initialize push notifications and register tokens with the
  /// Firetell backend.
  ///
  /// Call this AFTER successful login (`client.ready` resolved).
  static Future<void> initialize({
    required FiretellClient client,
  }) async {
    // 1. Request permission (iOS requires explicit permission)
    final NotificationSettings settings = await _messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
      criticalAlert: true, // Required for VoIP call alerts
    );

    if (settings.authorizationStatus == AuthorizationStatus.denied) {
      debugPrint('Push notification permission denied');
      return;
    }

    // 2. Get tokens
    final String deviceId = await DeviceIdHelper.getOrCreate();
    final bool isIOS = !kIsWeb && Platform.isIOS;

    String? voipToken;
    if (isIOS) {
      // iOS: Apple PushKit VoIP token (raw 64-char hex string)
      // Handled natively by flutter_callkit_incoming via PKPushRegistry
      try {
        final String? token =
            await FlutterCallkitIncoming.getDevicePushTokenVoIP();
        if (token != null && token.isNotEmpty) {
          voipToken = token;
          debugPrint('iOS APNs VoIP Token: $voipToken');
        }
      } catch (e) {
        debugPrint('Failed to get iOS VoIP token from CallKit: $e');
      }
    } else {
      // Android: High-priority FCM data message is used as VoIP push
      voipToken = await _messaging.getToken();
      debugPrint('Android FCM VoIP Token: $voipToken');
    }

    // Register VoIP push token (triggers call.ring pushes)
    if (voipToken != null && voipToken.isNotEmpty) {
      await PushTokenService.registerVoipPushToken(
        baseUrl: client.baseUrl,
        jwt: client.jwt,
        pushToken: voipToken,
        deviceId: deviceId,
        platform: isIOS ? 'ios' : 'android',
      );
    }

    // Register standard notification token (for call.canceled / call.ended)
    final String? fcmToken = await _messaging.getToken();
    if (fcmToken != null && fcmToken.isNotEmpty) {
      debugPrint('FCM Notification Token: $fcmToken');
      await PushTokenService.registerNotificationPushToken(
        baseUrl: client.baseUrl,
        jwt: client.jwt,
        notificationToken: fcmToken,
        deviceId: deviceId,
        platform: isIOS ? 'ios' : 'android',
      );
    }

    // 3. Listen for token refresh
    _messaging.onTokenRefresh.listen((String newToken) async {
      debugPrint('FCM token refreshed: $newToken');
      try {
        // Update notification token
        await PushTokenService.registerNotificationPushToken(
          baseUrl: client.baseUrl,
          jwt: client.jwt,
          notificationToken: newToken,
          deviceId: deviceId,
          platform: isIOS ? 'ios' : 'android',
        );

        // On Android, the FCM token is also the VoIP token
        if (!isIOS) {
          await PushTokenService.registerVoipPushToken(
            baseUrl: client.baseUrl,
            jwt: client.jwt,
            pushToken: newToken,
            deviceId: deviceId,
            platform: 'android',
          );
        }
      } catch (e) {
        debugPrint('Failed to re-register push token: $e');
      }
    });

    // 4. Handle foreground FCM messages
    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      debugPrint('FCM foreground message: ${message.data}');
      _handleForegroundMessage(message, client);
    });

    // 5. Handle app opened from background notification tap
    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      debugPrint('FCM onMessageOpenedApp: ${message.data}');
      client.handlePushEvent(message.data);
      _handleNotificationTap(message.data, client);
    });

    // 6. Handle app opened from notification tap (terminated → foreground)
    final RemoteMessage? initialMessage = await _messaging.getInitialMessage();
    if (initialMessage != null) {
      debugPrint('App opened from push: ${initialMessage.data}');
      client.handlePushEvent(initialMessage.data);
      _handleNotificationTap(initialMessage.data, client);
    }
  }

  static Future<void> _handleNotificationTap(
    Map<String, dynamic> data,
    FiretellClient client,
  ) async {
    final String? event = data['event']?.toString();
    final String? conversationId = data['conversation_id']?.toString() ??
        (event == 'conversation.updated' ? data['id']?.toString() : null);

    if (conversationId != null && conversationId.isNotEmpty) {
      try {
        final Conversation conversation =
            await client.getConversation(conversationId);
        final NavigatorState? nav =
            ColdStartCallHandler.navigatorKey?.currentState;
        if (nav != null) {
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => ChatScreen(
                client: client,
                conversation: conversation,
              ),
            ),
          );
        }
      } catch (e) {
        debugPrint('Failed to open conversation from push tap: ');
      }
    }
  }

  // ─── Foreground FCM Handler ────────────────────────────────────────

  static void _handleForegroundMessage(
    RemoteMessage message,
    FiretellClient client,
  ) {
    // Dispatch SMS conversation push events (message.received, conversation.updated)
    client.handlePushEvent(message.data);

    final String? event = message.data['event'] as String?;

    if (event == 'call.canceled' || event == 'call.ended') {
      final String? callId = message.data['call_id'] as String?;
      if (callId != null) {
        // Dismiss any pending incoming call UI
        FlutterCallkitIncoming.endCall(callId);

        // Cleanup SDK call if exists
        final CallSession? call = client.activeCalls[callId];
        if (call != null) {
          call.destroy(sendHangup: false);
        }
      }
    }
    // Note: call.ring in foreground is handled by SSE → client.onCallRing,
    // no need to duplicate here.
  }

  // ─── Static Push Handlers (called from background isolate) ─────────

  /// Show native incoming call UI from a push notification payload.
  ///
  /// Called from the top-level FCM background message handler.
  /// This runs in a SEPARATE ISOLATE — no access to client instance.
  static Future<void> showIncomingCallFromPush(CallRingParams params) async {
    final CallKitParams callKitParams = CallKitParams(
      id: params.callId,
      nameCaller: params.callerName.isNotEmpty
          ? params.callerName
          : params.callerNumber,
      handle: params.callerNumber,
      type: params.isVideo ? 1 : 0,
      duration: params.ringTimeoutSecs * 1000,
      extra: params.toMap(),
      ios: const IOSParams(
        supportsVideo: false,
        maximumCallGroups: 1,
        maximumCallsPerCallGroup: 1,
        audioSessionMode: 'voiceChat',
        audioSessionActive: true,
        audioSessionPreferredSampleRate: 44100.0,
        audioSessionPreferredIOBufferDuration: 0.005,
      ),
      android: const AndroidParams(
        isShowLogo: false,
        backgroundColor: '#1a1a2e',
        actionColor: '#4fd1c5',
        isShowFullLockedScreen: true,
        isShowCallID: false,
        isCustomNotification: false,
      ),
      missedCallNotification: const NotificationParams(
        showNotification: true,
        isShowCallback: true,
      ),
      callingNotification: const NotificationParams(
        showNotification: true,
      ),
    );

    await FlutterCallkitIncoming.showCallkitIncoming(callKitParams);
  }

  /// Dismiss native incoming call UI when call is canceled/ended.
  ///
  /// Called from the top-level FCM background message handler.
  static Future<void> dismissCallFromPush(String callId) async {
    await FlutterCallkitIncoming.endCall(callId);
  }
}
