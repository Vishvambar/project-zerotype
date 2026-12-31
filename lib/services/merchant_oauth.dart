import 'package:flutter_appauth/flutter_appauth.dart';

import 'listing_endpoint.dart';

/// Public, operator-provisioned configuration only. No client secret or
/// seller-controlled endpoint is accepted by merchant mode.
class MerchantOAuthConfig {
  MerchantOAuthConfig({
    required String origin,
    required this.issuer,
    required this.clientId,
    required this.audience,
    this.resourceParameter = 'audience',
  }) : origin = normalizeListingEndpoint(origin) {
    final authority = Uri.tryParse(issuer);
    if (!this.origin.startsWith('https://') ||
        authority == null ||
        authority.scheme != 'https' ||
        authority.host.isEmpty ||
        authority.userInfo.isNotEmpty ||
        authority.hasQuery ||
        authority.hasFragment ||
        RegExp(r'\s').hasMatch(issuer) ||
        clientId.isEmpty ||
        audience.isEmpty ||
        RegExp(r'\s').hasMatch(clientId) ||
        RegExp(r'\s').hasMatch(audience) ||
        !const {'audience', 'resource', 'none'}.contains(resourceParameter)) {
      throw const FormatException('Invalid merchant identity configuration.');
    }
  }

  factory MerchantOAuthConfig.fromBuild() => MerchantOAuthConfig(
    origin: const String.fromEnvironment('BAAZARSETU_MERCHANT_ORIGIN'),
    issuer: const String.fromEnvironment('BAAZARSETU_OIDC_ISSUER'),
    clientId: const String.fromEnvironment('BAAZARSETU_OIDC_CLIENT_ID'),
    audience: const String.fromEnvironment('BAAZARSETU_OIDC_AUDIENCE'),
    resourceParameter: const String.fromEnvironment(
      'BAAZARSETU_OIDC_RESOURCE_PARAMETER',
      defaultValue: 'audience',
    ),
  );

  final String origin;
  final String issuer;
  final String clientId;
  final String audience;
  final String resourceParameter;
  static const redirectUri = 'com.projectzerotype.app:/oauth2redirect';
  static const scopes = ['openid', 'offline_access', 'seller:commerce'];

  Map<String, String>? get resource =>
      resourceParameter == 'none' ? null : {resourceParameter: audience};
}

/// Only access credentials and expiry cross the provider boundary. ID tokens
/// are deliberately not accepted as API access tokens.
class MerchantTokens {
  const MerchantTokens(this.accessToken, this.expiresAt, {this.refreshToken});
  final String accessToken;
  final DateTime expiresAt;
  final String? refreshToken;

  bool usable(DateTime now) =>
      accessToken.isNotEmpty &&
      !RegExp(r'\s').hasMatch(accessToken) &&
      expiresAt.isAfter(now);
}

abstract interface class MerchantOAuthDriver {
  Future<MerchantTokens?> signIn();
  Future<MerchantTokens?> refresh(String refreshToken);
}

/// System browser and authorization-code PKCE exchange are handled by AppAuth,
/// not hand-written OAuth or a WebView. Browser cancellation is normal.
class AppAuthMerchantDriver implements MerchantOAuthDriver {
  AppAuthMerchantDriver(this.config, {FlutterAppAuth? appAuth})
    : _appAuth = appAuth ?? const FlutterAppAuth();

  final MerchantOAuthConfig config;
  final FlutterAppAuth _appAuth;

  MerchantTokens? _tokens(TokenResponse result) {
    final access = result.accessToken;
    final expires = result.accessTokenExpirationDateTime;
    if (access == null ||
        expires == null ||
        result.tokenType?.toLowerCase() != 'bearer') {
      return null;
    }
    return MerchantTokens(access, expires, refreshToken: result.refreshToken);
  }

  @override
  Future<MerchantTokens?> signIn() async {
    try {
      final response = await _appAuth.authorizeAndExchangeCode(
        AuthorizationTokenRequest(
          config.clientId,
          MerchantOAuthConfig.redirectUri,
          issuer: config.issuer,
          scopes: MerchantOAuthConfig.scopes,
          additionalParameters: config.resource,
          promptValues: const ['login'],
          allowInsecureConnections: false,
        ),
      );
      return _tokens(response);
    } on FlutterAppAuthUserCancelledException {
      return null;
    }
  }

  @override
  Future<MerchantTokens?> refresh(String refreshToken) async {
    final response = await _appAuth.token(
      TokenRequest(
        config.clientId,
        MerchantOAuthConfig.redirectUri,
        issuer: config.issuer,
        refreshToken: refreshToken,
        additionalParameters: config.resourceParameter == 'resource'
            ? config.resource
            : null,
        scopes: MerchantOAuthConfig.scopes,
        allowInsecureConnections: false,
      ),
    );
    return _tokens(response);
  }
}

/// In-memory only, no disk/preferences/logging. Concurrent calls coalesce a
/// single refresh so rotating refresh tokens cannot be used twice. A missing
/// rotated refresh token requires reauthentication when the access token ends.
class MerchantTokenSession {
  MerchantTokenSession(this.driver, {DateTime Function()? now})
    : _now = now ?? DateTime.now;
  final MerchantOAuthDriver driver;
  final DateTime Function() _now;
  MerchantTokens? _tokens;
  Future<String?>? _refreshing;
  bool _closed = false;

  Future<bool> signIn() async {
    if (_closed || _tokens != null) return false;
    final tokens = await driver.signIn();
    if (_closed || tokens == null || !tokens.usable(_now())) return false;
    _tokens = tokens;
    return true;
  }

  Future<String?> accessToken() async {
    if (_closed) return null;
    final tokens = _tokens;
    if (tokens == null) return null;
    if (tokens.usable(_now().add(const Duration(seconds: 30)))) {
      return tokens.accessToken;
    }
    final current = _refreshing;
    if (current != null) return current;
    final refresh = tokens.refreshToken;
    if (refresh == null || refresh.isEmpty) {
      // A valid short-lived token can finish the current call; then sign-in.
      if (tokens.usable(_now())) return tokens.accessToken;
      close();
      return null;
    }
    final future = _rotate(refresh);
    _refreshing = future;
    try {
      return await future;
    } finally {
      if (identical(_refreshing, future)) _refreshing = null;
    }
  }

  Future<String?> _rotate(String refresh) async {
    try {
      final next = await driver.refresh(refresh);
      if (_closed || next == null || !next.usable(_now())) {
        close();
        return null;
      }
      _tokens = next;
      return next.accessToken;
    } catch (_) {
      // Rotation may already have occurred even if the response was lost.
      // Do not replay the old refresh token or log provider error payloads.
      close();
      return null;
    }
  }

  /// Invalidate memory before best-effort remote sign-out. The supplied
  /// provider receives only the last access token and never logs it.
  Future<void> signOut(Future<void> Function(String) revoke) async {
    final access = _tokens?.accessToken;
    close();
    if (access != null && access.isNotEmpty) {
      try {
        await revoke(access);
      } catch (_) {
        /* local logout is final */
      }
    }
  }

  void close() {
    _closed = true;
    _tokens = null;
    _refreshing = null;
  }
}
