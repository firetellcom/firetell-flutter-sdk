import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../constants/ice_servers.dart';

const String _storageKey = 'firetell_ice_servers';
const String _expiresAtKey = 'firetell_ice_servers_expires_at';

/// Caches workspace ICE servers to local storage so they are available
/// during cold-start push-to-call flow (no FiretellClient needed).
///
/// Flow:
/// 1. `FiretellClient` fetches workspace metadata → gets ICE servers
/// 2. `IceServerCache.save(servers, expiresAt: ...)` → persists to SharedPreferences
/// 3. On cold start, `IceServerCache.load()` → cached servers or defaults
///
/// TURN credentials are short-lived. When the cached credentials have
/// expired, [load] drops the TURN entries and keeps only STUN servers
/// (expired TURN credentials would just fail allocation).
class IceServerCache {
  IceServerCache._();

  /// Save ICE servers to local storage.
  ///
  /// [expiresAt] is the local time at which TURN credentials expire
  /// (computed from `ice_servers_ttl`). Pass `null` when the servers do not
  /// expire (e.g. STUN only).
  ///
  /// Called by `FiretellClient` after fetching / refreshing ICE servers.
  static Future<void> save(
    List<Map<String, dynamic>> servers, {
    DateTime? expiresAt,
  }) async {
    if (servers.isEmpty) return;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(servers));
    if (expiresAt != null) {
      await prefs.setInt(_expiresAtKey, expiresAt.millisecondsSinceEpoch);
    } else {
      await prefs.remove(_expiresAtKey);
    }
  }

  /// Load cached ICE servers from local storage.
  ///
  /// Returns the cached servers if available, otherwise [defaultIceServers].
  /// If the cached TURN credentials have expired, TURN entries are removed
  /// (STUN entries are kept; falls back to [defaultIceServers] if none remain).
  static Future<List<Map<String, dynamic>>> load() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? raw = prefs.getString(_storageKey);
      if (raw == null || raw.isEmpty) return List<Map<String, dynamic>>.from(defaultIceServers);

      final List<dynamic> decoded = jsonDecode(raw) as List<dynamic>;
      if (decoded.isEmpty) return List<Map<String, dynamic>>.from(defaultIceServers);

      List<Map<String, dynamic>> servers = decoded
          .map((dynamic server) =>
              Map<String, dynamic>.from(server as Map<dynamic, dynamic>))
          .toList();

      final int? expiresAtMs = prefs.getInt(_expiresAtKey);
      if (expiresAtMs != null &&
          DateTime.now().millisecondsSinceEpoch >= expiresAtMs) {
        servers = servers.where((Map<String, dynamic> s) => !_isTurnServer(s)).toList();
        if (servers.isEmpty) return List<Map<String, dynamic>>.from(defaultIceServers);
      }

      return servers;
    } catch (_) {
      return List<Map<String, dynamic>>.from(defaultIceServers);
    }
  }

  /// Local time at which the cached TURN credentials expire, or `null`
  /// if nothing is cached / the cached servers do not expire.
  static Future<DateTime?> expiresAt() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final int? ms = prefs.getInt(_expiresAtKey);
      return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
    } catch (_) {
      return null;
    }
  }

  /// Clear cached ICE servers (e.g., on logout / workspace switch).
  static Future<void> clear() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove(_storageKey);
    await prefs.remove(_expiresAtKey);
  }

  static bool _isTurnServer(Map<String, dynamic> server) {
    final Object? urls = server['urls'] ?? server['url'];
    final List<dynamic> list = urls is List ? urls : <dynamic>[urls];
    return list.any((dynamic url) {
      final String s = url?.toString().toLowerCase() ?? '';
      return s.startsWith('turn:') || s.startsWith('turns:');
    });
  }
}
