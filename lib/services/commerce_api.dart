import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import 'listing_endpoint.dart';

/// A safe, user-facing service error. Never expose arbitrary server text.
class CommerceApiException implements Exception {
  const CommerceApiException(this.code);
  final String code;
}

/// Auth provider must bind a refreshed token to its verified seller identity.
class CommerceCredential {
  const CommerceCredential(
    this.sellerScope,
    this.bearerToken, {
    this.publishableKey,
  });
  final String sellerScope;
  final String bearerToken;
  final String? publishableKey;
}

/// This session belongs to an authenticated seller, not the private AI intake
/// key. The eventual authentication provider supplies a fresh bearer token.
class CommerceApi {
  CommerceApi(
    String endpoint, {
    required this.sellerScope,
    required this.credentialProvider,
    this.privacyRequestsEnabled = const bool.fromEnvironment(
      'BAAZARSETU_ENABLE_PRIVACY_REQUESTS',
    ),
    http.Client? client,
  }) : base = Uri.parse(endpoint.trim()),
       _client = client ?? http.Client() {
    final local = const {
      'localhost',
      '127.0.0.1',
      '10.0.2.2',
    }.contains(base.host);
    if (sellerScope.trim().isEmpty ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment ||
        (base.scheme != 'https' && !(local && base.scheme == 'http'))) {
      throw const FormatException(
        'A trusted HTTPS commerce endpoint is required.',
      );
    }
  }

  final Uri base;

  /// Authenticated seller identifier for client-side scope checks only.
  final String sellerScope;
  final Future<CommerceCredential?> Function() credentialProvider;
  final http.Client _client;
  final bool privacyRequestsEnabled;
  static const _namespace = '6ba7b811-9dad-11d1-80b4-00c04fd430c8';
  static const _maxResponseBytes = 2 * 1024 * 1024;

  /// Integer paise are never converted via rounded floating-point rupees.
  static String rupees(int amount) {
    final magnitude = amount.abs();
    return '${amount < 0 ? '-' : ''}₹${magnitude ~/ 100}.${(magnitude % 100).toString().padLeft(2, '0')}';
  }

  /// Stable command ID survives retries without storing credentials or payloads.
  static String commandKey(List<String> path, Map<String, dynamic> body) =>
      const Uuid().v5(_namespace, jsonEncode([path, body]));

  Uri _uri(List<String> path) => base.replace(
    pathSegments: [
      ...base.pathSegments.where((s) => s.isNotEmpty),
      'api',
      'v2',
      'commerce',
      ...path,
    ],
  );

  Future<Object?> _request(
    List<String> path, {
    Map<String, dynamic>? body,
    String? commandId,
  }) async {
    final credential = await credentialProvider();
    final token = credential?.bearerToken;
    if (credential?.sellerScope != sellerScope ||
        token == null ||
        token.trim().isEmpty ||
        RegExp(r'\s').hasMatch(token)) {
      throw const CommerceApiException('SELLER_AUTH_REQUIRED');
    }
    final request = http.Request(body == null ? 'GET' : 'POST', _uri(path))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $token'
      ..headers['Accept'] = 'application/json';
    if (credential!.publishableKey != null) {
      if (!isSupabaseMerchantEndpoint(base) ||
          !isSupabasePublishableKey(credential.publishableKey!)) {
        throw const CommerceApiException('SELLER_AUTH_REQUIRED');
      }
      request.headers['apikey'] = credential.publishableKey!;
    }
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.headers['Idempotency-Key'] = commandId ?? commandKey(path, body);
      request.body = jsonEncode(body);
    }
    try {
      final timeout =
          base.path == '/functions/v1/merchant' &&
              (path.last == 'import' || path.last == 'prepare-media')
          ? const Duration(seconds: 125)
          : const Duration(seconds: 20);
      final response = await _client.send(request).timeout(timeout);
      final bytes = await response.stream
          .fold<List<int>>(<int>[], (buffer, chunk) {
            if (buffer.length + chunk.length > _maxResponseBytes) {
              throw const CommerceApiException('RESPONSE_TOO_LARGE');
            }
            return buffer..addAll(chunk);
          })
          .timeout(timeout);
      if (response.statusCode != 200) {
        throw CommerceApiException(switch (response.statusCode) {
          401 => 'SELLER_AUTH_REQUIRED',
          404 => 'NOT_FOUND_OR_NOT_AUTHORIZED',
          409 => 'REFRESH_REQUIRED',
          422 => 'CHECK_INPUT',
          _ => 'SERVICE_UNAVAILABLE',
        });
      }
      return jsonDecode(utf8.decode(bytes));
    } on CommerceApiException {
      rethrow;
    } on TimeoutException {
      throw const CommerceApiException('SERVICE_TIMEOUT');
    } catch (_) {
      throw const CommerceApiException('SERVICE_UNAVAILABLE');
    }
  }

  Future<List<Map<String, dynamic>>> _list(List<String> path) async {
    final result = await _request(path);
    if (result is! List ||
        result.any(
          (row) =>
              row is! Map<String, dynamic> || row["seller_id"] != sellerScope,
        )) {
      throw const CommerceApiException('INVALID_RESPONSE');
    }
    return result.cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> _post(
    List<String> path,
    Map<String, dynamic> body, {
    String? commandId,
  }) async {
    final result = await _request(path, body: body, commandId: commandId);
    if (result is! Map<String, dynamic>) {
      throw const CommerceApiException('INVALID_RESPONSE');
    }
    final record = result['product'] is Map ? result['product'] as Map : result;
    if (record['seller_id'] != sellerScope) {
      throw const CommerceApiException('INVALID_RESPONSE');
    }
    return result;
  }

  /// Reads are seller-scoped by server authentication, not a client-supplied ID.
  Future<List<Map<String, dynamic>>> products() => _list(['catalogue']);
  Future<List<Map<String, dynamic>>> orders() => _list(['orders']);
  Future<List<Map<String, dynamic>>> earnings() async {
    final rows = await _list(['earnings']);
    final seen = <String>{};
    for (final row in rows) {
      _validateStatement(row);
      if (!seen.add(row['order_id'] as String)) {
        throw const CommerceApiException('INVALID_STATEMENT');
      }
    }
    return rows;
  }

  /// All immutable reports for this authenticated seller and exact order.
  Future<List<Map<String, dynamic>>> statementHistory(String orderId) async {
    final rows = await _list(['orders', orderId, 'statements']);
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      _validateStatement(row);
      if (row['order_id'] != orderId || row['statement_revision'] != i + 1) {
        throw const CommerceApiException('INVALID_STATEMENT_HISTORY');
      }
    }
    return rows;
  }

  void _validateStatement(Map<String, dynamic> row) {
    final lines = row['lines'];
    final net = row['expected_net_paise'];
    final payout = row['reported_payout_paise'];
    final variance = row['variance_paise'];
    final revision = row['statement_revision'];
    final orderAtReport = row['order_revision_at_report'];
    final currentOrder = row['order_revision_current'];
    bool reference(Object? value) =>
        value is String && value.isNotEmpty && value.length <= 128;
    if (row['seller_id'] != sellerScope ||
        !reference(row['order_id']) ||
        !reference(row['statement_ref']) ||
        row['currency'] != 'INR' ||
        revision is! int ||
        revision < 1 ||
        orderAtReport is! int ||
        orderAtReport < 1 ||
        currentOrder is! int ||
        currentOrder < orderAtReport ||
        row['order_changed_since_report'] != (currentOrder != orderAtReport) ||
        lines is! List ||
        lines.isEmpty ||
        lines.length > 100 ||
        net is! int ||
        net.abs() > 1000000000000 ||
        (payout != null && (payout is! int || payout.abs() > 1000000000000)) ||
        (payout == null
            ? row['payout_ref'] != null
            : !reference(row['payout_ref']))) {
      throw const CommerceApiException('INVALID_STATEMENT');
    }
    final refs = <String>{};
    var total = 0;
    var merchandise = 0;
    for (final line in lines) {
      if (line is! Map<String, dynamic> ||
          !reference(line['reference']) ||
          !refs.add(line['reference'] as String) ||
          !const {
            'MERCHANDISE',
            'FEE',
            'TAX',
            'LOGISTICS',
            'REFUND',
            'REVERSAL',
            'ADJUSTMENT',
            'CREDIT',
          }.contains(line['kind']) ||
          line['amount_paise'] is! int ||
          (line['amount_paise'] as int).abs() > 1000000000000) {
        throw const CommerceApiException('INVALID_STATEMENT');
      }
      if (line['kind'] == 'MERCHANDISE') {
        merchandise++;
        if (line['amount_paise'] <= 0) {
          throw const CommerceApiException('INVALID_STATEMENT');
        }
      }
      total += line['amount_paise'] as int;
    }
    final expectedStatus = payout == null
        ? 'AWAITING_PARTNER_PAYOUT'
        : payout == net
        ? 'PARTNER_REPORTED_MATCH'
        : 'PARTNER_REPORTED_MISMATCH';
    if (merchandise != 1 ||
        total != net ||
        (payout == null
            ? variance != null
            : variance is! int || variance != (payout as int) - net) ||
        row['status'] != expectedStatus) {
      throw const CommerceApiException('INVALID_STATEMENT');
    }
  }

  /// Read-only reconciliation warning; no release or cancellation is requested.
  Future<Map<String, dynamic>> operations() async {
    final result = await _request(['operations']);
    const counts = {
      'reservation_mismatch_count',
      'aged_open_order_count',
      'cancel_requested_count',
      'pending_event_count',
      'aged_pending_event_count',
      'cancelled_order_pending_event_count',
    };
    if (result is! Map<String, dynamic> ||
        result['seller_id'] != sellerScope ||
        result['as_of'] is! String ||
        DateTime.tryParse(result['as_of'] as String) == null ||
        result['requires_attention'] is! bool ||
        counts.any((key) => result[key] is! int || (result[key] as int) < 0) ||
        result['aged_open_orders'] is! List ||
        result['reservation_mismatches'] is! List) {
      throw const CommerceApiException('INVALID_OPERATION_REPORT');
    }
    final needsAttention = counts
        .where((key) => key != 'pending_event_count')
        .any((key) => (result[key] as int) > 0);
    if (needsAttention != result['requires_attention'] ||
        (result['aged_pending_event_count'] as int) >
            (result['pending_event_count'] as int)) {
      throw const CommerceApiException('INVALID_OPERATION_REPORT');
    }
    return result;
  }

  /// References the trusted server receipt; never sends a locally edited copy.
  Future<Map<String, dynamic>> importReceipt(String sessionId, int revision) =>
      _post(
        ['catalogue', 'import'],
        {'session_id': sessionId, 'session_revision': revision},
      );

  /// Fetch one current owner-scoped product instead of scanning the catalogue.
  Future<Map<String, dynamic>> currentProduct(String id) async {
    final result = await _request(['catalogue', id]);
    if (result is! Map<String, dynamic> ||
        result['seller_id'] != sellerScope ||
        result['catalog_id'] != id) {
      throw const CommerceApiException('INVALID_PRODUCT');
    }
    return result;
  }

  /// One seller action prepares the approved record and image, never publishes.
  /// Fetch the current record after importing so a replayed historical command
  /// result cannot be used to stage against a stale product revision.
  Future<Map<String, dynamic>> prepareListing(
    String sessionId,
    int sourceRevision,
  ) async {
    final imported = await importReceipt(sessionId, sourceRevision);
    final id = imported['catalog_id'];
    if (id is! String ||
        imported['source_session_id'] != sessionId ||
        imported['source_revision'] != sourceRevision) {
      throw const CommerceApiException('INVALID_APPROVED_SOURCE');
    }
    final product = await currentProduct(id);
    if (product['source_session_id'] != sessionId ||
        product['source_revision'] != sourceRevision ||
        product['revision'] is! int) {
      throw const CommerceApiException('APPROVED_SOURCE_CHANGED');
    }
    if (product['prepared_asset'] is Map) return product;
    if (!const {
      'LOCAL_APPROVED',
      'REJECTED',
      'UNLISTED',
    }.contains(product['status'])) {
      throw const CommerceApiException('PREPARATION_NOT_ALLOWED');
    }
    final prepared = await prepareMedia(id, product['revision'] as int);
    if (prepared['catalog_id'] != id ||
        prepared['source_session_id'] != sessionId ||
        prepared['source_revision'] != sourceRevision ||
        prepared['prepared_asset'] is! Map) {
      throw const CommerceApiException('INVALID_PREPARED_RESULT');
    }
    return prepared;
  }

  /// Ask the host to resolve and stage the exact approved prepared image.
  Future<Map<String, dynamic>> prepareMedia(String id, int revision) => _post(
    ['catalogue', id, 'prepare-media'],
    {'expected_revision': revision},
  );

  /// Seller explicitly requests a publication or withdrawal, not success.
  Future<Map<String, dynamic>> visibility(
    String id,
    int revision,
    bool visible,
  ) => _post(
    ['catalogue', id, 'visibility'],
    {'expected_revision': revision, 'visible': visible},
  );

  /// Revision-checked physical stock count.
  Future<Map<String, dynamic>> stock(String id, int revision, int onHand) =>
      _post(
        ['catalogue', id, 'stock'],
        {'expected_revision': revision, 'on_hand': onHand},
      );

  /// Seller explicitly confirms a revised price in integer paise.
  Future<Map<String, dynamic>> price(String id, int revision, int paise) =>
      _post(
        ['catalogue', id, 'price'],
        {
          'expected_revision': revision,
          'price_paise': paise,
          'confirmed': true,
        },
      );

  /// Parse a decimal amount without floating-point rounding.
  static int? parseRupees(String raw) {
    final match = RegExp(r'^([0-9]{1,9})(?:\.([0-9]{1,2}))?$')
        .firstMatch(raw.trim());
    if (match == null) return null;
    final fraction = (match.group(2) ?? '').padRight(2, '0');
    final amount = int.parse(match.group(1)!) * 100 + int.parse(fraction);
    return amount > 0 && amount <= 10000000000 ? amount : null;
  }

  /// Seller-side order action. Cancellation remains pending until partner response.
  Future<Map<String, dynamic>> orderAction(
    String id,
    int revision,
    String action, {
    String? reason,
  }) => _post(
    ['orders', id, 'action'],
    {'expected_revision': revision, 'action': action, 'reason': ?reason},
  );

  /// Current owner-bound order, not a stale action response.
  Future<Map<String, dynamic>> currentOrder(String id) async {
    final row = await _request(['orders', id]);
    if (row is! Map<String, dynamic> ||
        row['seller_id'] != sellerScope ||
        row['order_id'] != id ||
        row['revision'] is! int ||
        row['lines'] is! List) {
      throw const CommerceApiException('INVALID_ORDER');
    }
    return row;
  }

  /// Item cancellation cases are seller requests or partner-confirmed outcomes.
  Future<List<Map<String, dynamic>>> cancellationCases(String orderId) async {
    final rows = await _list(['orders', orderId, 'cancellations']);
    if (rows.any(
      (row) =>
          row['order_id'] != orderId ||
          row['case_id'] is! String ||
          row['lines'] is! List ||
          !const {'REQUESTED', 'CONFIRMED', 'REJECTED'}.contains(row['state']),
    )) {
      throw const CommerceApiException('INVALID_CANCEL_CASE');
    }
    return rows;
  }

  /// Request exact quantities; no reserved stock releases from the phone.
  Future<Map<String, dynamic>> requestItemCancellation(
    String orderId,
    String caseId,
    int orderRevision,
    List<Map<String, dynamic>> lines,
    String reason,
  ) async {
    final row = await _post(
      ['orders', orderId, 'cancellations'],
      {
        'case_id': caseId,
        'expected_order_revision': orderRevision,
        'lines': lines,
        'reason': reason,
      },
    );
    if (row['order_id'] != orderId ||
        row['case_id'] != caseId ||
        row['state'] != 'REQUESTED') {
      throw const CommerceApiException('INVALID_CANCEL_CASE');
    }
    return row;
  }

  /// Read only the authenticated seller's item-level return cases.
  Future<List<Map<String, dynamic>>> returnCases(String orderId) async {
    final rows = await _list(['orders', orderId, 'returns']);
    if (rows.any(
      (row) =>
          row['order_id'] != orderId ||
          row['case_id'] is! String ||
          row['revision'] is! int ||
          row['lines'] is! List ||
          !const {
            'REQUESTED',
            'RECEIVED',
            'INSPECTED',
            'COMPLETED',
            'REJECTED',
          }.contains(row['state']),
    )) {
      throw const CommerceApiException('INVALID_RETURN_CASE');
    }
    return rows;
  }

  /// Seller records inspected quantities, never a refund or stock release.
  Future<Map<String, dynamic>> inspectReturn(
    String orderId,
    String caseId,
    int revision,
    List<Map<String, dynamic>> lines,
  ) async {
    final result = await _post(
      ['orders', orderId, 'returns', caseId, 'inspect'],
      {'expected_revision': revision, 'lines': lines},
    );
    if (result['order_id'] != orderId ||
        result['case_id'] != caseId ||
        result['state'] != 'INSPECTED') {
      throw const CommerceApiException('INVALID_RETURN_CASE');
    }
    return result;
  }

  /// Read the current seller's local support queue; not an ONDC complaint list.
  Future<List<Map<String, dynamic>>> supportCases() async {
    final rows = await _list(['support']);
    for (final row in rows) {
      _validateSupport(row);
    }
    return rows;
  }

  void _validateSupport(Map<String, dynamic> row, [String? caseId]) {
    if (row['seller_id'] != sellerScope ||
        row['case_id'] is! String ||
        (caseId != null && row['case_id'] != caseId) ||
        row['revision'] is! int ||
        row['summary'] is! String ||
        row['category'] is! String ||
        !const {
          'OPEN',
          'IN_REVIEW',
          'WAITING_SELLER',
          'PROPOSED',
          'CLOSED',
        }.contains(row['state'])) {
      throw const CommerceApiException('INVALID_SUPPORT_CASE');
    }
  }

  /// Open local support with one optional already-owned order or product.
  Future<Map<String, dynamic>> openSupport(
    String category,
    String summary, {
    required String intentId,
    String? orderId,
    String? catalogId,
  }) async {
    // A request intent is distinct from its content; two real tickets may
    // have identical summaries. Retries of one intent must reuse its ID.
    if (!RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    ).hasMatch(intentId)) {
      throw const CommerceApiException('CHECK_INPUT');
    }
    final row = await _post(
      ['support'],
      {
        'category': category,
        'summary': summary,
        'order_id': ?orderId,
        'catalog_id': ?catalogId,
      },
      commandId: intentId,
    );
    _validateSupport(row);
    return row;
  }

  /// Read the current case and immutable response history from the server.
  Future<Map<String, dynamic>> supportCase(String id) async {
    final row = await _request(['support', id]);
    if (row is! Map<String, dynamic>) {
      throw const CommerceApiException('INVALID_SUPPORT_CASE');
    }
    _validateSupport(row, id);
    if (row['actions'] is! List) {
      throw const CommerceApiException('INVALID_SUPPORT_HISTORY');
    }
    return row;
  }

  /// Respond, accept or dispute a resolution, or request partner escalation.
  Future<Map<String, dynamic>> supportAction(
    String id,
    int revision,
    String action, {
    String? note,
  }) async {
    final row = await _post(
      ['support', id, 'action'],
      {'expected_revision': revision, 'action': action, 'note': ?note},
    );
    _validateSupport(row, id);
    return row;
  }

  /// Privacy withdrawal is a staged Supabase contract, not a legacy pilot API.
  bool get supportsPrivacyRequests =>
      privacyRequestsEnabled && isSupabaseMerchantEndpoint(base);

  static bool _sessionId(Object? value) =>
      value is String &&
      RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
          .hasMatch(value);

  Future<List<Map<String, dynamic>>> privacyIntakes() async {
    if (!supportsPrivacyRequests) {
      throw const CommerceApiException('SERVICE_UNAVAILABLE');
    }
    final rows = await _list(['privacy']);
    final seen = <String>{};
    for (final row in rows) {
      final status = row['status'];
      final session = row['session_id'];
      if (!_sessionId(session) ||
          !seen.add(session as String) ||
          row['first_authorized_at'] is! String ||
          !const {'ACTIVE', 'PAUSED_PENDING_REVIEW'}.contains(status) ||
          (status == 'PAUSED_PENDING_REVIEW' &&
              (row['request_id'] is! String ||
                  row['requested_at'] is! String)) ||
          (status == 'ACTIVE' && row['request_id'] != null)) {
        throw const CommerceApiException('INVALID_RESPONSE');
      }
    }
    return rows;
  }

  /// Request consent withdrawal once. Does not claim deletion of evidence.
  Future<Map<String, dynamic>> withdrawAiConsent(String sessionId) async {
    if (!supportsPrivacyRequests || !_sessionId(sessionId)) {
      throw const CommerceApiException('CHECK_INPUT');
    }
    final record = await _post(
      ['privacy', 'withdraw'],
      {'session_id': sessionId, 'confirmed': true},
    );
    if (record['session_id'] != sessionId ||
        record['status'] != 'PAUSED_PENDING_REVIEW' ||
        record['request_id'] is! String ||
        record['requested_at'] is! String) {
      throw const CommerceApiException('INVALID_RESPONSE');
    }
    return record;
  }

  /// Owner closes the transport when the seller session ends.
  void close() => _client.close();
}
