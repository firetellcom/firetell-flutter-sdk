import 'dart:async';
import 'dart:developer' as developer;

import '../data/api_client.dart';
import '../constants/api_endpoints.dart';
import '../constants/ice_servers.dart';
import 'ice_server_cache.dart';

/// Holds the workspace ICE servers and keeps their TURN credentials fresh.
class IceServerManager {
  /// [metadataReady] completes once the workspace metadata, which carries the
  /// first ICE servers, has loaded or failed.
  IceServerManager({
    required ApiClient apiClient,
    required Future<Object?> metadataReady,
  })  : _isLoaded = false,
        _apiClient = apiClient,
        _metadataReady = metadataReady;

  /// Servers that are never refreshed: for a push call answered before
  /// `FiretellClient` exists.
  IceServerManager.fixed(this.iceServers)
      : _apiClient = null,
        _metadataReady = null,
        _isLoaded = true;

  final ApiClient? _apiClient;
  final Future<Object?>? _metadataReady;

  List<Map<String, dynamic>> iceServers =
      List<Map<String, dynamic>>.from(defaultIceServers);

  /// Local expiry of the TURN credentials; null when they do not expire.
  DateTime? get expiresAt => _expiresAt;

  DateTime? _expiresAt;
  bool _isLoaded;
  Future<bool>? _pendingRefresh;

  /// Store the ICE servers found in a server response.
  ///
  /// The expiry is computed from the TTL, so device clock skew does not
  /// affect it.
  void apply(Map<String, dynamic> response) {
    final Object? servers = response['ice_servers'];
    iceServers = servers is List && servers.isNotEmpty
        ? servers
            .map((dynamic server) =>
                Map<String, dynamic>.from(server as Map<dynamic, dynamic>))
            .toList()
        : List<Map<String, dynamic>>.from(defaultIceServers);

    final num? ttlSeconds = num.tryParse('${response['ice_servers_ttl']}');
    _expiresAt = ttlSeconds != null && ttlSeconds > 0
        ? DateTime.now()
            .add(Duration(milliseconds: (ttlSeconds * 1000).round()))
        : null;
    _isLoaded = true;

    // Cache for cold-start push-to-call flow
    unawaited(
      IceServerCache.save(iceServers, expiresAt: _expiresAt)
          .catchError((Object _) {}),
    );
  }

  /// Returns servers valid for at least [minValidity], refreshing if needed.
  /// Never throws: falls back to the servers already held.
  Future<List<Map<String, dynamic>>> ensureFresh({
    Duration minValidity = iceRefreshThreshold,
  }) async {
    // Metadata still loading: wait briefly instead of sending a duplicate
    // request.
    if (!_isLoaded) {
      try {
        await _metadataReady?.timeout(iceRefreshTimeout);
      } catch (_) {
        // Fall through with whatever is held.
      }
    }

    final DateTime? expiresAt = _expiresAt;
    if (expiresAt != null &&
        expiresAt.difference(DateTime.now()) <= minValidity) {
      await refresh();
    }
    return iceServers;
  }

  /// Fetches fresh servers; concurrent calls share one request. Never throws:
  /// returns false when the servers could not be refreshed.
  Future<bool> refresh() =>
      _pendingRefresh ??= _fetch().whenComplete(() => _pendingRefresh = null);

  Future<bool> _fetch() async {
    final ApiClient? apiClient = _apiClient;
    if (apiClient == null || !apiClient.hasToken) return false;
    try {
      apply(
        await apiClient.get(
          ApiEndpoints.iceServers,
          timeout: iceRefreshTimeout,
        ),
      );
      return true;
    } catch (e) {
      developer.log(
        'IceServerManager: refresh failed, using cached servers: $e',
        name: 'FiretellSDK',
      );
      return false;
    }
  }
}
