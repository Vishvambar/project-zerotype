import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/merchant_session.dart';
import 'package:project_zerotype/services/supabase_merchant_auth.dart';
import 'package:project_zerotype/services/listing_endpoint.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_session_api.dart';

const project = 'https://fixture.supabase.co';
const publishable = 'sb_publishable_fixture';
const merchant = '$project/functions/v1/merchant';
const sid = 'e5a71103-2095-4d09-b90a-c5ba5c88fc8f';

void main() {
  test('configuration admits only HTTPS origin and publishable key, never secret or pilot path', () {
    expect(
      SupabaseMerchantConfig(
        projectUrl: project,
        publishableKey: publishable,
      ).merchantOrigin,
      merchant,
    );
    expect(normalizeMerchantEndpoint(merchant), merchant);
    expect(() => normalizeListingEndpoint(merchant), throwsFormatException);
    expect(
      () => normalizeMerchantEndpoint('$project/functions/v1/other'),
      throwsFormatException,
    );
    for (final candidate in ['sb_secret_fixture', 'not-a-public-key', '']) {
      expect(
        () => SupabaseMerchantConfig(
          projectUrl: project,
          publishableKey: candidate,
        ),
        throwsFormatException,
      );
    }
    expect(
      () => SupabaseMerchantConfig(
        projectUrl: 'http://localhost:8000',
        publishableKey: publishable,
      ),
      throwsFormatException,
    );
  });
  test('password and refresh requests have exact Auth origin, no redirects and no user metadata trust', () async {
    var calls = 0;
    final config = SupabaseMerchantConfig(
      projectUrl: project,
      publishableKey: publishable,
    );
    final now = DateTime.utc(2026, 12, 31);
    final driver = SupabasePasswordDriver(
      config,
      () async =>
          (email: 'test@example.invalid', password: 'synthetic-password'),
      now: () => now,
      client: MockClient((request) async {
        calls++;
        expect(request.url.origin, project);
        expect(request.followRedirects, false);
        expect(request.headers['apikey'], publishable);
        if (calls == 3) {
          expect(request.url.path, '/auth/v1/logout');
          expect(request.url.queryParameters['scope'], 'local');
          expect(request.headers['authorization'], 'Bearer access-2');
          return http.Response('', 204);
        }
        expect(request.url.path, '/auth/v1/token');
        if (calls == 1) {
          expect(request.url.queryParameters['grant_type'], 'password');
          expect(jsonDecode(request.body), {
            'email': 'test@example.invalid',
            'password': 'synthetic-password',
          });
        } else {
          expect(request.url.queryParameters['grant_type'], 'refresh_token');
          expect(jsonDecode(request.body), {'refresh_token': 'refresh-1'});
        }
        return http.Response(
          jsonEncode({
            'token_type': 'bearer',
            'access_token': 'access-$calls',
            'expires_in': 60,
            'refresh_token': 'refresh-$calls',
            'user': {
              'user_metadata': {'seller_id': 'not-trusted'},
            },
          }),
          200,
        );
      }),
    );
    addTearDown(driver.dispose);
    final first = await driver.signIn();
    expect(first!.accessToken, 'access-1');
    expect(first.expiresAt, now.add(const Duration(seconds: 60)));
    final second = await driver.refresh(first.refreshToken!);
    expect(second!.accessToken, 'access-2');
    await driver.signOutToken(second.accessToken);
    expect(calls, 3);
  });
  test(
    'redirects and malformed authentication results do not unlock account',
    () async {
      final config = SupabaseMerchantConfig(
        projectUrl: project,
        publishableKey: publishable,
      );
      final driver = SupabasePasswordDriver(
        config,
        () async => (email: 'test@example.invalid', password: 'fixture'),
        client: MockClient((r) async {
          expect(r.followRedirects, false);
          return http.Response(
            'provider detail',
            302,
            headers: {'location': 'https://other.invalid'},
          );
        }),
      );
      addTearDown(driver.dispose);
      expect(await driver.signIn(), isNull);
    },
  );
  test('merchant APIs keep Edge prefix and publishable key; refreshed identity remains independently verified', () async {
    var token = 'access1';
    var calls = 0;
    final session = await MerchantSession.connect(
      merchant,
      publishableKey: publishable,
      accessTokenProvider: () async => token,
      identityClient: MockClient((r) async {
        calls++;
        expect(r.url.path, '/functions/v1/merchant/api/v2/commerce/me');
        expect(r.headers['apikey'], publishable);
        return http.Response(
          jsonEncode({'seller_id': token == 'foreign' ? 's2' : 's1'}),
          200,
        );
      }),
      commerceClient: MockClient((r) async {
        expect(r.url.path, '/functions/v1/merchant/api/v2/commerce/catalogue');
        expect(r.headers['apikey'], publishable);
        return http.Response('[]', 200);
      }),
      listingClient: MockClient((r) async {
        expect(r.headers['authorization'], 'Bearer $token');
        expect(r.headers['apikey'], publishable);
        expect(
          r.url.path,
          '/functions/v1/merchant/api/v2/listing-sessions/$sid/prepared-image',
        );
        expect(r.url.queryParameters['expected_revision'], '2');
        return http.Response.bytes([1, 2, 3], 200);
      }),
    );
    addTearDown(session.close);
    await session.commerce.products();
    final image =
        '/api/v2/listing-sessions/$sid/prepared-image?expected_revision=2';
    expect(await session.listing.getStudioPreview(sid, image), [1, 2, 3]);
    token = 'access2';
    await session.commerce.products();
    expect(calls, 2);
    token = 'foreign';
    await expectLater(session.commerce.products(), throwsA(anything));
    expect(session.isClosed, true);
  });
  test('Supabase user explicitly confirms v2 storage notice; preserve original bytes and size cap', () async {
    final dir = await Directory.systemTemp.createTemp('supabase-intake');
    addTearDown(() => dir.delete(recursive: true));
    final photo = await File('${dir.path}/original.jpg')
        .writeAsBytes([1, 2, 3, 4, 5]);
    final draft = ListingDraft()
      ..connectedSessionId = sid
      ..photos.add(
        ListingPhoto(id: 'image', thumbnail: 'AA==', originalPath: photo.path),
      );
    var posts = 0;
    final session = await MerchantSession.connect(
      merchant,
      publishableKey: publishable,
      accessTokenProvider: () async => 'token',
      identityClient: MockClient(
        (_) async => http.Response('{"seller_id":"s1"}', 200),
      ),
      listingClient: MockClient((r) async {
        expect(
          r.url.path,
          startsWith('/functions/v1/merchant/api/v2/listing-sessions'),
        );
        if (r.method == 'GET') return http.Response('', 404);
        posts++;
        expect(
          utf8.decode(r.bodyBytes, allowMalformed: true),
          contains(supabaseIntakeNotice),
        );
        expect(r.bodyBytes, containsAllInOrder([1, 2, 3, 4, 5]));
        return http.Response(
          jsonEncode({'session_id': sid, 'revision': 1, 'status': 'QUEUED'}),
          202,
        );
      }),
    );
    addTearDown(session.close);
    await expectLater(
      session.listing.startOrResume(draft, 'mr'),
      throwsA(isA<ListingSessionException>()),
    );
    expect(posts, 0);
    await session.listing.startOrResume(draft, 'mr', intakeConfirmed: true);
    expect(posts, 1);
    final large = await File('${dir.path}/large.jpg')
        .open(mode: FileMode.write);
    await large.truncate(8 * 1024 * 1024 + 1);
    await large.close();
    draft.photos
      ..clear()
      ..add(
        ListingPhoto(
          id: 'large',
          thumbnail: 'AA==',
          originalPath: '${dir.path}/large.jpg',
        ),
      );
    await expectLater(
      session.listing.startOrResume(draft, 'mr', intakeConfirmed: true),
      throwsA(isA<ListingSessionException>()),
    );
    expect(posts, 1);
  });
}
