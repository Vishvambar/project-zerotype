import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../services/listing_endpoint.dart';
import 'listing_draft.dart';

const listingApiEndpoint = defaultListingEndpoint;

class ListingSessionException implements Exception {
  const ListingSessionException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => message;
}

/// Explicit private development connection. Credentials live only in memory.
class ListingSessionApi {
  ListingSessionApi(String endpoint, {this.apiKey = '', http.Client? client})
    : base = Uri.parse(normalizeListingEndpoint(endpoint)),
      _client = client ?? http.Client() {
    if (!const ['http', 'https'].contains(base.scheme) ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment) {
      throw const FormatException('Invalid private development endpoint.');
    }
  }

  final Uri base;
  final String apiKey;
  final http.Client _client;
  Map<String, String> get _headers => {
    if (apiKey.isNotEmpty) 'X-API-Key': apiKey,
  };

  Uri _uri([String suffix = '']) => base.replace(
    path:
        '${base.path.replaceFirst(RegExp(r'/$'), '')}/api/v2/listing-sessions$suffix',
  );

  Uri? studioPreviewUri(String id, String path) {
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
      // Avoid displaying untrusted server error text, stack traces or private paths.
      throw ListingSessionException(
        response.statusCode,
        switch (response.statusCode) {
          401 => 'Check the private server key.',
          404 => 'Listing session or pilot endpoint not found.',
          409 => 'The listing changed. Refresh and review the latest details.',
          422 => 'Check the information you entered.',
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
          receipt['session_revision'] != raw['revision']) {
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
    final stream = await _client
        .send(request)
        .timeout(Duration(seconds: timeout));
    return http.Response.fromStream(stream)
        .timeout(const Duration(seconds: 30));
  }

  Future<Map<String, dynamic>> get(String id) async => _decode(
    await _send(http.Request('GET', _uri('/$id'))..headers.addAll(_headers)),
    id,
  );

  Future<Uint8List> getStudioPreview(String id, String path) async {
    final uri = studioPreviewUri(id, path);
    if (uri == null) throw const FormatException('Invalid studio preview.');
    final result = await _send(
      http.Request('GET', uri)..headers.addAll(_headers),
    );
    if (result.statusCode != 200 || result.bodyBytes.isEmpty) {
      throw const FormatException('Studio preview not available.');
    }
    return result.bodyBytes;
  }

  /// Resume an existing intake first. On 404 retry exactly the same UUID and
  /// original native file bytes; never replace originals with thumbnails.
  Future<Map<String, dynamic>> startOrResume(
    ListingDraft draft,
    String language,
  ) async {
    final id = draft.connectedSessionId!;
    try {
      return await get(id);
    } on ListingSessionException catch (error) {
      if (error.status != 404) rethrow;
    }
    if (draft.photos.isEmpty ||
        draft.photos.any((p) => p.originalPath == null)) {
      throw const FormatException(
        'Original photos are unavailable. Retake the photos.',
      );
    }
    final request = http.MultipartRequest('POST', _uri())
      ..headers.addAll(_headers)
      ..fields.addAll({
        'session_id': id,
        'story_text': draft.artisanDescription,
        'language': language,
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
    return _decode(await _send(request, timeout: 90), id);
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
      ..headers.addAll({..._headers, 'Content-Type': 'application/json'})
      ..body = jsonEncode(body);
    return _decode(await _send(request), id);
  }

  void close() => _client.close();
}
