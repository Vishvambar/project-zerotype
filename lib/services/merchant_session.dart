import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../views/quick_listing/listing_session_api.dart';
import 'commerce_api.dart';
import 'listing_endpoint.dart';

/// The sign-in provider supplies access tokens, not an asserted seller ID.
/// The merchant gateway's independently verified /me response establishes scope.
class MerchantSession extends ChangeNotifier {
  MerchantSession._(
    this.origin,
    this._tokens,
    this._identityClient,
    this.sellerScope,
    this._verifiedToken,
    this.publishableKey,
  );

  final String origin;
  final String sellerScope;
  final String? publishableKey;
  final Future<String?> Function() _tokens;
  final http.Client _identityClient;
  String? _verifiedToken;
  bool _closed = false;
  bool get isClosed => _closed;
  late final CommerceApi commerce;
  late final ListingSessionApi listing;

  /// Separate authenticated drafts from the device/pilot profile namespace.
  String get localNamespace =>
      'merchant_${const Uuid().v5('6ba7b811-9dad-11d1-80b4-00c04fd430c8', jsonEncode([origin, sellerScope]))}';

  /// Connect only to a host-provisioned origin, never a seller-entered test URL.
  static Future<MerchantSession> connect(
    String trustedOrigin, {
    required Future<String?> Function() accessTokenProvider,
    http.Client? identityClient,
    http.Client? listingClient,
    http.Client? commerceClient,
    String? publishableKey,
  }) async {
    final origin = normalizeMerchantEndpoint(trustedOrigin);
    if (origin.isEmpty ||
        (isSupabaseMerchantEndpoint(Uri.parse(origin)) &&
            (publishableKey == null ||
                !isSupabasePublishableKey(publishableKey))) ||
        (publishableKey != null &&
            (!isSupabaseMerchantEndpoint(Uri.parse(origin)) ||
                !isSupabasePublishableKey(publishableKey)))) {
      throw const FormatException('Missing merchant gateway.');
    }
    final client = identityClient ?? http.Client();
    try {
      final token = await accessTokenProvider();
      final seller = await _verify(client, origin, token, publishableKey);
      final session = MerchantSession._(
        origin,
        accessTokenProvider,
        client,
        seller,
        token,
        publishableKey,
      );
      session.commerce = CommerceApi(
        origin,
        sellerScope: seller,
        credentialProvider: session._credential,
        client: commerceClient,
      );
      session.listing = ListingSessionApi.authenticated(
        origin,
        sellerScope: seller,
        credentialProvider: session._credential,
        client: listingClient,
      );
      return session;
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  static Future<String> _verify(
    http.Client client,
    String origin,
    String? token,
    String? publishableKey,
  ) async {
    if (token == null || token.isEmpty || RegExp(r'\s').hasMatch(token)) {
      throw const CommerceApiException('SELLER_AUTH_REQUIRED');
    }
    final request = http.Request('GET', Uri.parse('$origin/api/v2/commerce/me'))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $token';
    if (publishableKey != null) request.headers['apikey'] = publishableKey;
    final response = await client
        .send(request)
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      // Cancel the error body rather than buffering arbitrary response data.
      unawaited(
        response.stream.listen((_) {}).cancel().catchError((Object _) {}),
      );
      throw const CommerceApiException('SELLER_AUTH_REQUIRED');
    }
    final data = await response.stream
        .fold<List<int>>(<int>[], (value, chunk) {
          if (value.length + chunk.length > 4096) {
            throw const FormatException('Invalid merchant identity response.');
          }
          return value..addAll(chunk);
        })
        .timeout(const Duration(seconds: 15));
    final decoded = jsonDecode(utf8.decode(data));
    final seller = decoded is Map ? decoded['seller_id'] : null;
    if (seller is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(seller) ||
        seller == 'default_artisan') {
      throw const FormatException('Invalid merchant identity response.');
    }
    return seller;
  }

  /// A changed access token must be re-verified before any media or command is sent.
  Future<CommerceCredential?> _credential() async {
    if (_closed) return null;
    final token = await _tokens();
    if (_closed) return null;
    if (token == null || token.isEmpty) {
      close();
      return null;
    }
    if (token != _verifiedToken) {
      String verifiedSeller;
      try {
        verifiedSeller = await _verify(
          _identityClient,
          origin,
          token,
          publishableKey,
        );
      } on CommerceApiException catch (error) {
        if (error.code == 'SELLER_AUTH_REQUIRED') close();
        rethrow;
      }
      if (_closed) return null;
      if (verifiedSeller != sellerScope) {
        close();
        return null;
      }
      _verifiedToken = token;
    }
    if (_closed) return null;
    return CommerceCredential(
      sellerScope,
      token,
      publishableKey: publishableKey,
    );
  }

  /// Invalidate local credentials on logout; the sign-in host removes this UI.
  void close() {
    if (_closed) return;
    _closed = true;
    _verifiedToken = null;
    _identityClient.close();
    listing.close();
    commerce.close();
    notifyListeners();
  }

  @override
  void dispose() {
    close();
    super.dispose();
  }
}
