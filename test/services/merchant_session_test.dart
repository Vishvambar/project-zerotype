import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/services/merchant_session.dart';
import 'package:project_zerotype/views/quick_listing/listing_session_api.dart';

void main() {
  const origin = 'https://merchant.example';
  const sid = 'e5a71103-2095-4d09-b90a-c5ba5c88fc8f';
  String? token;
  int identityCalls = 0;
  int listingCalls = 0;
  int commerceCalls = 0;

  setUp(() {
    token = 'token-a';
    identityCalls = 0;
    listingCalls = 0;
    commerceCalls = 0;
  });

  Future<MerchantSession> connect({String endpoint = origin}) {
    return MerchantSession.connect(
      endpoint,
      accessTokenProvider: () async => token,
      identityClient: MockClient((request) async {
        identityCalls++;
        expect(request.followRedirects, false);
        expect(request.url.path, '/api/v2/commerce/me');
        expect(request.headers['x-api-key'], isNull);
        final auth = request.headers['authorization'];
        return http.Response(
          jsonEncode({'seller_id': auth == 'Bearer token-b' ? 's2' : 's1'}),
          200,
        );
      }),
      listingClient: MockClient((request) async {
        listingCalls++;
        expect(request.url.host, Uri.parse(endpoint).host);
        expect(request.headers['x-api-key'], isNull);
        expect(request.headers['authorization'], 'Bearer $token');
        expect(request.followRedirects, false);
        if (request.url.path.endsWith('/prepared-image')) {
          expect(request.url.queryParameters['expected_revision'], '2');
          return http.Response.bytes([1, 2, 3], 200);
        }
        return http.Response(
          jsonEncode({
            'session_id': sid,
            'revision': 2,
            'status': 'NEEDS_INPUT',
          }),
          200,
        );
      }),
      commerceClient: MockClient((request) async {
        commerceCalls++;
        expect(request.headers['authorization'], 'Bearer $token');
        expect(request.headers['x-api-key'], isNull);
        return http.Response('[]', 200);
      }),
    );
  }

  test('one gateway binds both APIs and only refreshes verified token', () async {
    final session = await connect();
    addTearDown(session.close);
    expect(session.sellerScope, 's1');
    expect(identityCalls, 1);
    expect((await session.listing.get(sid))['revision'], 2);
    await session.commerce.products();
    expect(listingCalls, 1);
    expect(commerceCalls, 1);
    token = 'refreshed-a';
    await session.listing.get(sid);
    expect(identityCalls, 2);
    await session.commerce.products();
    expect(identityCalls, 2);
    expect(
      await session.listing.getStudioPreview(
        sid,
        '/api/v2/listing-sessions/$sid/prepared-image?expected_revision=2',
      ),
      [1, 2, 3],
    );
    for (final forged in [
      'https://other.example/api/v2/listing-sessions/$sid/prepared-image?expected_revision=2',
      '/storage/products/session-$sid/marketplace/x.webp',
      '/api/v2/listing-sessions/other/prepared-image?expected_revision=2',
      '/api/v2/listing-sessions/$sid/prepared-image?expected_revision=2&expected_revision=3',
    ]) {
      expect(session.listing.studioPreviewUri(sid, forged), isNull);
    }
  });

  test(
    'account switch fails closed before listing data or commerce requests',
    () async {
      final session = await connect();
      addTearDown(session.close);
      token = 'token-b';
      await expectLater(
        session.listing.get(sid),
        throwsA(isA<ListingSessionException>()),
      );
      expect(listingCalls, 0);
      expect(session.isClosed, true);
      await expectLater(
        session.commerce.products(),
        throwsA(isA<CommerceApiException>()),
      );
      expect(commerceCalls, 0);
    },
  );

  test('authenticated storage namespace depends on both origin and verified seller', () async {
    final a = await connect();
    addTearDown(a.close);
    final otherHost = await connect(endpoint: 'https://other.example');
    addTearDown(otherHost.close);
    expect(a.localNamespace, isNot(otherHost.localNamespace));
    token = 'token-b';
    final b = await connect();
    addTearDown(b.close);
    expect(a.localNamespace, isNot(b.localNamespace));
    expect(a.localNamespace, startsWith('merchant_'));
  });

  test('approval belonging to a different tenant is not accepted', () async {
    final api = ListingSessionApi.authenticated(
      origin,
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'test'),
      client: MockClient(
        (request) async => http.Response(
          jsonEncode({
            'session_id': sid,
            'revision': 2,
            'status': 'APPROVED_LOCAL',
            'receipt': {
              'status': 'LOCAL_LISTING_SAVED',
              'external_marketplace_status': 'NOT_SUBMITTED',
              'session_revision': 2,
              'seller_id': 's2',
            },
          }),
          200,
        ),
      ),
    );
    addTearDown(api.close);
    await expectLater(api.get(sid), throwsFormatException);
  });
}
