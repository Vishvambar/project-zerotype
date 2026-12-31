import 'dart:convert';

import 'package:http/http.dart' as http;

import 'listing_endpoint.dart';
import 'merchant_oauth.dart';

/// Public build configuration. Authentication stays on the exact configured
/// project; the old pilot endpoint editor cannot influence this origin.
class SupabaseMerchantConfig {
  SupabaseMerchantConfig({
    required String projectUrl,
    required this.publishableKey,
  }) : projectOrigin = normalizeListingEndpoint(projectUrl) {
    if (!projectOrigin.startsWith('https://') ||
        !isSupabasePublishableKey(publishableKey)) {
      throw const FormatException('Invalid Supabase merchant configuration.');
    }
  }

  factory SupabaseMerchantConfig.fromBuild() => SupabaseMerchantConfig(
    projectUrl: const String.fromEnvironment('BAAZARSETU_SUPABASE_URL'),
    publishableKey: const String.fromEnvironment(
      'BAAZARSETU_SUPABASE_PUBLISHABLE_KEY',
    ),
  );

  final String projectOrigin;
  final String publishableKey;
  String get merchantOrigin => '$projectOrigin$supabaseMerchantPath';
}

typedef SellerLoginInput = ({String email, String password});

/// Staging password sign-in for an already-enrolled seller. No automatic
/// account creation, password storage, logging or browser webview. Phone/OTP
/// remains a separate operator-configured onboarding option for real sellers.
class SupabasePasswordDriver implements MerchantOAuthDriver {
  SupabasePasswordDriver(
    this.config,
    this.input, {
    http.Client? client,
    DateTime Function()? now,
  }) : _client = client ?? http.Client(),
       _now = now ?? DateTime.now;
  final SupabaseMerchantConfig config;
  final Future<SellerLoginInput?> Function() input;
  final http.Client _client;
  final DateTime Function() _now;

  Uri _endpoint(String path, [Map<String, String>? query]) =>
      Uri.parse(config.projectOrigin)
          .replace(path: '/auth/v1/$path', queryParameters: query);

  Future<MerchantTokens?> _exchange(
    String grant,
    Map<String, String> body,
  ) async {
    final request =
        http.Request('POST', _endpoint('token', {'grant_type': grant}))
          ..followRedirects = false
          ..headers['apikey'] = config.publishableKey
          ..headers['Content-Type'] = 'application/json'
          ..body = jsonEncode(body);
    try {
      final response = await _client
          .send(request)
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        await response.stream.listen((_) {}).cancel();
        return null;
      }
      final bytes = await response.stream
          .fold<List<int>>(<int>[], (buffer, chunk) {
            if (buffer.length + chunk.length > 65536) {
              throw const FormatException('Invalid authentication response.');
            }
            return buffer..addAll(chunk);
          })
          .timeout(const Duration(seconds: 15));
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map ||
          data['token_type'] is! String ||
          (data['token_type'] as String).toLowerCase() != 'bearer' ||
          data['access_token'] is! String ||
          data['expires_in'] is! int ||
          data['expires_in'] <= 0 ||
          data['expires_in'] > 86400 ||
          data['refresh_token'] is! String ||
          (data['refresh_token'] as String).isEmpty) {
        return null;
      }
      final access = data['access_token'] as String;
      final refresh = data['refresh_token'] as String;
      if (access.isEmpty ||
          RegExp(r'\s').hasMatch(access) ||
          RegExp(r'\s').hasMatch(refresh)) {
        return null;
      }
      // Ignore unverified user_metadata. MerchantSession must verify /me.
      return MerchantTokens(
        access,
        _now().add(Duration(seconds: data['expires_in'] as int)),
        refreshToken: refresh,
      );
    } catch (_) {
      // Never display upstream Auth response, password, tokens or server detail.
      return null;
    }
  }

  @override
  Future<MerchantTokens?> signIn() async {
    final entered = await input();
    if (entered == null) return null;
    final email = entered.email.trim();
    if (email.isEmpty ||
        email.length > 254 ||
        !email.contains('@') ||
        entered.password.isEmpty ||
        entered.password.length > 1024) {
      return null;
    }
    return _exchange('password', {
      'email': email,
      'password': entered.password,
    });
  }

  @override
  Future<MerchantTokens?> refresh(String refreshToken) =>
      _exchange('refresh_token', {'refresh_token': refreshToken});

  /// Best-effort server refresh-token revocation, local sign-out is independent.
  Future<void> signOutToken(String token) async {
    if (token.isEmpty || RegExp(r'\s').hasMatch(token)) return;
    try {
      final req = http.Request('POST', _endpoint('logout', {'scope': 'local'}))
        ..followRedirects = false
        ..headers['apikey'] = config.publishableKey
        ..headers['Authorization'] = 'Bearer $token';
      final response = await _client
          .send(req)
          .timeout(const Duration(seconds: 10));
      await response.stream.listen((_) {}).cancel();
    } catch (_) {
      /* local credentials have already been invalidated */
    }
  }

  void dispose() => _client.close();
}
