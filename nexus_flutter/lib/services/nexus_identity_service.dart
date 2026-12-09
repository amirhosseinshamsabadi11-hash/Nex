import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Client for the Nexus Cloudflare Worker identity API.
///
/// Configure the endpoint at build time:
/// flutter run --dart-define=NEXUS_SIGNALING_URL=https://your-worker.workers.dev
class NexusIdentityService {
  NexusIdentityService({
    required String baseUrl,
    FlutterSecureStorage? storage,
    HttpClient? httpClient,
  })  : _baseUri = Uri.parse(_normalizeBaseUrl(baseUrl)),
        _storage = storage ?? const FlutterSecureStorage(),
        _http = httpClient ?? HttpClient();

  static const _idKey = 'nexus.identity.id';
  static const _tokenKey = 'nexus.identity.token';
  static const _nameKey = 'nexus.identity.displayName';
  static const _linkKey = 'nexus.identity.profileLink';

  final Uri _baseUri;
  final FlutterSecureStorage _storage;
  final HttpClient _http;

  static String _normalizeBaseUrl(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError(
        'NEXUS_SIGNALING_URL is not configured. '
        'Pass the Worker URL using --dart-define.',
      );
    }
    final uri = Uri.parse(trimmed);
    if (!uri.hasScheme || !uri.hasAuthority ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      throw ArgumentError.value(value, 'baseUrl', 'Expected an HTTP(S) URL');
    }
    return trimmed.endsWith('/') ? trimmed.substring(0, trimmed.length - 1) : trimmed;
  }

  Future<Map<String, String>> createIdentity(String displayName) async {
    final name = displayName.trim();
    if (name.isEmpty) throw ArgumentError('Display name cannot be empty');

    final data = await _request(
      'POST',
      '/v1/identities',
      body: {'displayName': name},
    );

    final id = data['id'];
    final token = data['token'];
    final returnedName = data['displayName'];
    final profileLink = data['profileLink'];

    if (id is! String || token is! String ||
        returnedName is! String || profileLink is! String) {
      throw const FormatException('Worker returned an invalid identity response');
    }

    await _storage.write(key: _idKey, value: id);
    await _storage.write(key: _tokenKey, value: token);
    await _storage.write(key: _nameKey, value: returnedName);
    await _storage.write(key: _linkKey, value: profileLink);

    return {
      'id': id,
      'displayName': returnedName,
      'profileLink': profileLink,
    };
  }

  Future<Map<String, String>?> loadIdentity() async {
    final id = await _storage.read(key: _idKey);
    final token = await _storage.read(key: _tokenKey);
    if (id == null || token == null) return null;

    return {
      'id': id,
      'token': token,
      'displayName': await _storage.read(key: _nameKey) ?? 'Nexus User',
      'profileLink': await _storage.read(key: _linkKey) ?? 'nexus://user/$id',
    };
  }

  Future<Map<String, dynamic>> getIdentityStatus() async {
    final identity = await loadIdentity();
    if (identity == null) throw StateError('No Nexus identity is stored');

    return _request(
      'GET',
      '/v1/identities/${Uri.encodeComponent(identity['id']!)}',
      token: identity['token'],
    );
  }

  /// Revokes the remote identity first, then clears credentials on this device.
  Future<void> revokeIdentity() async {
    final identity = await loadIdentity();
    if (identity == null) return;

    await _request(
      'POST',
      '/v1/identities/${Uri.encodeComponent(identity['id']!)}/revoke',
      token: identity['token'],
    );

    await _storage.delete(key: _idKey);
    await _storage.delete(key: _tokenKey);
    await _storage.delete(key: _nameKey);
    await _storage.delete(key: _linkKey);
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? token,
  }) async {
    final uri = _baseUri.resolve(path);
    final request = await _http.openUrl(method, uri).timeout(
      const Duration(seconds: 15),
    );
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    if (token != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }

    final response = await request.close().timeout(const Duration(seconds: 20));
    final responseText = await response.transform(utf8.decoder).join();
    Map<String, dynamic> decoded = {};
    if (responseText.isNotEmpty) {
      final value = jsonDecode(responseText);
      if (value is Map<String, dynamic>) decoded = value;
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded['error'] ?? decoded['message'] ??
          'HTTP ${response.statusCode}';
      throw HttpException('Nexus Worker request failed: $message', uri: uri);
    }
    return decoded;
  }

  void close() => _http.close(force: true);
}
