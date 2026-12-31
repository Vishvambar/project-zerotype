import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../services/listing_endpoint.dart';
import '../../services/commerce_api.dart';
import 'listing_draft.dart';

const listingApiEndpoint = defaultListingEndpoint;
const merchantIntakeNotice = "artisan-intake-v1";
const supabaseIntakeNotice = "artisan-intake-v2-storage";

class ListingSessionException implements Exception {
  const ListingSessionException(
    this.status,
    this.message, {
    this.consentWithdrawn = false,
  });
  final int status;
  final String message;
  final bool consentWithdrawn;
  @override
  String toString() => message;
}

/// Explicit private development connection. Credentials live only in memory.
class ListingSessionApi {
  ListingSessionApi(String endpoint, {this.apiKey = '', http.Client? client})
    : base = Uri.parse(normalizeListingEndpoint(endpoint)),
      _client = client ?? http.Client(),
      sellerScope = null,
      credentialProvider = null {
    if (!const ['http', 'https'].contains(base.scheme) ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment) {
      throw const FormatException('Invalid private development endpoint.');
    }
  }

  /// Merchant credentials are refreshed and verified by the authenticated host.
  /// The fixed origin is never obtained from the editable pilot setting.
  ListingSessionApi.authenticated(
    String endpoint, {
    required this.sellerScope,
    required this.credentialProvider,
    http.Client? client,
  }) : base = Uri.parse(normalizeMerchantEndpoint(endpoint)),
       apiKey = '',
       _client = client ?? http.Client() {
    if (base.host.isEmpty ||
        !RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(sellerScope ?? '') ||
        sellerScope == 'default_artisan' ||
        credentialProvider == null) {
      throw const FormatException('Invalid merchant session.');
    }
  }

  final Uri base;
  final String apiKey;
  final http.Client _client;
  final String? sellerScope;
  final Future<CommerceCredential?> Function()? credentialProvider;

  /// The pilot and authenticated merchant modes are mutually exclusive.
  bool get isMerchant => credentialProvider != null;
  bool get isSupabaseMerchant => isMerchant && isSupabaseMerchantEndpoint(base);

  Future<Map<String, String>> _headers() async {
    if (!isMerchant) return {if (apiKey.isNotEmpty) 'X-API-Key': apiKey};
    final credential = await credentialProvider!();
    final token = credential?.bearerToken;
    if (credential?.sellerScope != sellerScope ||
        token == null ||
        token.isEmpty ||
        RegExp(r'\s').hasMatch(token)) {
      throw const ListingSessionException(
        401,
        'Sign in to your seller account.',
      );
    }
    if (credential!.publishableKey != null &&
        (!isSupabaseMerchant ||
            !isSupabasePublishableKey(credential.publishableKey!))) {
      throw const ListingSessionException(
        401,
        'Invalid seller service configuration.',
      );
    }
    return {
      'Authorization': 'Bearer $token',
      if (credential.publishableKey != null)
        'apikey': credential.publishableKey!,
    };
  }

  Uri _uri([String suffix = '']) => base.replace(
    path:
        '${base.path.replaceFirst(RegExp(r'/$'), '')}/api/v2/listing-sessions$suffix',
  );

  Uri? studioPreviewUri(String id, String path) {
    if (isMerchant) {
      final uri = Uri.tryParse(path);
      if (uri == null ||
          uri.hasAuthority ||
          uri.hasScheme ||
          uri.hasFragment ||
          uri.path != '/api/v2/listing-sessions/$id/prepared-image' ||
          uri.queryParametersAll.length != 1 ||
          uri.queryParametersAll['expected_revision']?.length != 1 ||
          !RegExp(r'^(0|[1-9][0-9]*)$')
              .hasMatch(uri.queryParameters['expected_revision'] ?? '')) {
        return null;
      }
      return base.replace(
        path: '${base.path.replaceFirst(RegExp(r'/$'), '')}${uri.path}',
        query: uri.query,
      );
    }
    // Only the exact session's same-server derived marketplace image is allowed.
    final prefix = '/storage/products/session-$id/marketplace/';
    if (!path.startsWith(prefix) ||
        !RegExp(r'^[A-Za-z0-9_-]+\.(?:webp|png|jpg|jpeg)$')
            .hasMatch(path.substring(prefix.length))) {
      return null;
    }
    return base.replace(
      path: '${base.path.replaceFirst(RegExp(r'/$'), '')}$path',
    );
  }

  Map<String, dynamic> _decode(http.Response response, String sessionId) {
    if (response.statusCode != 200 && response.statusCode != 202) {
      // Interpret only the exact allowlisted privacy code, never raw server text.
      if (isSupabaseMerchant && response.statusCode == 409) {
        Object? body;
        try {
          body = jsonDecode(response.body);
        } catch (_) {}
        if (body is Map && body['detail'] == 'AI_CONSENT_WITHDRAWN') {
          throw const ListingSessionException(
            409,
            'AI consent has been withdrawn for this listing.',
            consentWithdrawn: true,
          );
        }
      }
      // Avoid displaying untrusted server error text, stack traces or private paths.
      throw ListingSessionException(
        response.statusCode,
        switch (response.statusCode) {
          401 =>
            isMerchant
                ? 'Sign in to your seller account.'
                : 'Check the private server key.',
          404 => 'Listing session or pilot endpoint not found.',
          409 => 'The listing changed. Refresh and review the latest details.',
          413 => 'Original files are too large. Try smaller files.',
          422 => 'Check the information you entered.',
          429 => 'AI is busy. Wait a minute before retrying.',
          _ => 'The private server could not complete this request.',
        },
      );
    }
    final raw = jsonDecode(response.body);
    if (raw is! Map<String, dynamic> ||
        raw['session_id'] != sessionId ||
        raw['revision'] is! int ||
        !const {
          'QUEUED',
          'PROCESSING',
          'ACTION_REQUIRED',
          'RETRYABLE',
          'NEEDS_INPUT',
          'READY_TO_APPROVE',
          'APPROVED_LOCAL',
        }.contains(raw['status'])) {
      throw const FormatException('Invalid listing-session response.');
    }
    if (raw['status'] == 'APPROVED_LOCAL') {
      final receipt = raw['receipt'];
      if (receipt is! Map ||
          receipt['status'] != 'LOCAL_LISTING_SAVED' ||
          receipt['external_marketplace_status'] != 'NOT_SUBMITTED' ||
          receipt['session_revision'] != raw['revision'] ||
          (isMerchant && receipt['seller_id'] != sellerScope)) {
        throw const FormatException('Invalid local approval receipt.');
      }
    }
    return raw;
  }

  // Do not follow redirects: the key and original media must stay on
  // the exact server the seller explicitly selected.
  Future<http.Response> _send(
    http.BaseRequest request, {
    int timeout = 20,
  }) async {
    request.followRedirects = false;
    request.headers.addAll(await _headers());
    final stream = await _client
        .send(request)
        .timeout(Duration(seconds: timeout));
    final limit =
        request.url.path.endsWith('/prepared-image') ||
            request.url.path.startsWith('/storage/')
        ? 8 * 1024 * 1024
        : 256 * 1024;
    final bytes = await stream.stream
        .fold<List<int>>(<int>[], (buffer, chunk) {
          if (buffer.length + chunk.length > limit) {
            throw const FormatException('Listing response is too large.');
          }
          return buffer..addAll(chunk);
        })
        .timeout(const Duration(seconds: 30));
    return http.Response.bytes(
      bytes,
      stream.statusCode,
      headers: stream.headers,
    );
  }

  Future<Map<String, dynamic>> get(String id) async =>
      _decode(await _send(http.Request('GET', _uri('/$id'))), id);

  Future<Uint8List> getStudioPreview(String id, String path) async {
    final uri = studioPreviewUri(id, path);
    if (uri == null) throw const FormatException('Invalid studio preview.');
    final result = await _send(http.Request('GET', uri));
    if (result.statusCode != 200 || result.bodyBytes.isEmpty) {
      throw const FormatException('Studio preview not available.');
    }
    return result.bodyBytes;
  }

  /// Resume an existing intake first. On 404 retry exactly the same UUID and
  /// original native file bytes; never replace originals with thumbnails.
  Future<Map<String, dynamic>> startOrResume(
    ListingDraft draft,
    String language, {
    bool intakeConfirmed = false,
  }) async {
    final id = draft.connectedSessionId!;
    try {
      return await get(id);
    } on ListingSessionException catch (error) {
      if (error.status != 404) rethrow;
    }
    if (isMerchant && !intakeConfirmed) {
      throw const ListingSessionException(
        422,
        "Confirm the AI upload notice first.",
      );
    }
    if (draft.photos.isEmpty ||
        draft.photos.any((p) => p.originalPath == null)) {
      throw const FormatException(
        'Original photos are unavailable. Retake the photos.',
      );
    }
    final request = http.MultipartRequest('POST', _uri())
      ..fields.addAll({
        'session_id': id,
        'story_text': draft.artisanDescription,
        'language': language,
        if (isMerchant)
          'intake_notice': isSupabaseMerchant
              ? supabaseIntakeNotice
              : merchantIntakeNotice,
      });
    for (final photo in draft.photos) {
      request.files.add(
        await http.MultipartFile.fromPath('photos', photo.originalPath!),
      );
    }
    if (draft.voicePath != null) {
      request.files.add(
        await http.MultipartFile.fromPath('voice', draft.voicePath!),
      );
    }
    if (isSupabaseMerchant &&
        (request.files.any((file) => file.length > 8 * 1024 * 1024) ||
            request.files.fold<int>(0, (sum, file) => sum + file.length) >
                28 * 1024 * 1024)) {
      throw const ListingSessionException(
        413,
        'Original files are too large. Use photos or recordings under 8 MB each (28 MB total).',
      );
    }
    return _decode(
      await _send(request, timeout: isSupabaseMerchant ? 130 : 90),
      id,
    );
  }

  Future<Map<String, dynamic>> answer(
    String id,
    int revision,
    Map<String, dynamic> answers,
  ) => _mutate(id, 'answers', {
    'expected_revision': revision,
    'answers': answers,
  }, patch: true);

  Future<Map<String, dynamic>> retry(
    String id,
    int revision, {
    bool skipVoice = false,
  }) => _mutate(id, 'retry', {
    'expected_revision': revision,
    'skip_voice': skipVoice,
  });

  Future<Map<String, dynamic>> approve(
    String id,
    int revision, {
    bool studioReviewed = false,
  }) => _mutate(id, 'approve', {
    'expected_revision': revision,
    'studio_reviewed': studioReviewed,
  });

  Future<Map<String, dynamic>> _mutate(
    String id,
    String route,
    Map<String, dynamic> body, {
    bool patch = false,
  }) async {
    final url = _uri('/$id/$route');
    final request = http.Request(patch ? 'PATCH' : 'POST', url)
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(body);
    return _decode(await _send(request), id);
  }

  void close() => _client.close();
}
