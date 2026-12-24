import 'dart:convert';

import 'package:http/http.dart' as http;

/// Sends authorized JSON requests to the workspace API.
class ApiClient {
  ApiClient({
    required this.baseUrl,
    required String Function() readToken,
    http.Client Function() createHttpClient = http.Client.new,
  })  : _readToken = readToken,
        _createHttpClient = createHttpClient;

  /// Workspace base URL, without a trailing slash.
  final String baseUrl;

  final String Function() _readToken;
  final http.Client Function() _createHttpClient;

  /// Whether there is an agent JWT to authorize requests with.
  bool get hasToken => _readToken().isNotEmpty;

  Future<Map<String, dynamic>> get(
    String path, {
    Map<String, String>? queryParameters,
    String? errorMessage,
    Duration? timeout,
  }) async =>
      _decode(await send(
        'GET',
        path,
        queryParameters: queryParameters,
        errorMessage: errorMessage,
        timeout: timeout,
      ));

  Future<Map<String, dynamic>> post(
    String path, {
    Map<String, dynamic>? body,
    String? errorMessage,
  }) async =>
      _decode(await send('POST', path, body: body, errorMessage: errorMessage));

  Future<Map<String, dynamic>> patch(
    String path, {
    Map<String, dynamic>? body,
    String? errorMessage,
  }) async =>
      _decode(
        await send('PATCH', path, body: body, errorMessage: errorMessage),
      );

  /// Sends a request and returns the raw response, for endpoints whose body
  /// does not matter.
  ///
  /// Throws on any status other than 200 or 201, with the server's `message`,
  /// else [errorMessage]. Without [errorMessage] the raw body is reported.
  Future<http.Response> send(
    String method,
    String path, {
    Map<String, String>? queryParameters,
    Map<String, dynamic>? body,
    String? errorMessage,
    Duration? timeout,
  }) async {
    final bool hasQuery = queryParameters != null && queryParameters.isNotEmpty;
    final http.Request request = http.Request(
      method,
      Uri.parse('$baseUrl$path')
          .replace(queryParameters: hasQuery ? queryParameters : null),
    )..headers.addAll(<String, String>{
        'Content-Type': 'application/json',
        'Authorization': 'Bearer ${_readToken()}',
      });
    if (body != null) request.body = jsonEncode(body);

    final http.Client httpClient = _createHttpClient();
    try {
      final Future<http.Response> pending =
          httpClient.send(request).then(http.Response.fromStream);
      final http.Response response =
          await (timeout == null ? pending : pending.timeout(timeout));
      if (response.statusCode != 200 && response.statusCode != 201) {
        throw Exception(_describeError(response, errorMessage));
      }
      return response;
    } finally {
      // Also aborts the request on timeout.
      httpClient.close();
    }
  }

  Map<String, dynamic> _decode(http.Response response) =>
      jsonDecode(response.body) as Map<String, dynamic>;

  String _describeError(http.Response response, String? errorMessage) {
    final String status = 'HTTP ${response.statusCode}';
    if (errorMessage == null) return '$status: ${response.body}';
    try {
      final Object? serverMessage = _decode(response)['message'];
      if (serverMessage != null) return serverMessage.toString();
    } catch (_) {
      // Not a JSON object: use the default message.
    }
    return '$status: $errorMessage';
  }
}
