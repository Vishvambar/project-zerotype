import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/listing_endpoint.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_session_api.dart';

void main() {
  test('endpoint accepts HTTPS origin, blank and local emulator only', () {
    expect(
      normalizeListingEndpoint(' https://test.example/ '),
      'https://test.example',
    );
    expect(normalizeListingEndpoint(''), '');
    expect(
      normalizeListingEndpoint('http://10.0.2.2:8000'),
      'http://10.0.2.2:8000',
    );
    for (final bad in [
      'not a url',
      'http://remote.example',
      'https://user:password@test.example',
      'https://test.example?key=secret',
      'https://test.example/api/v2',
      'https://test.example/#secret',
      'https://test.example:xyz',
    ]) {
      expect(() => normalizeListingEndpoint(bad), throwsFormatException);
    }
  });

  test(
    'authenticated preview uses exact private URL and rejects redirects',
    () async {
      var count = 0;
      final api = ListingSessionApi(
        'https://test.example',
        apiKey: 'test-key',
        client: MockClient((request) async {
          count++;
          expect(request.followRedirects, isFalse);
          expect(request.headers['x-api-key'], 'test-key');
          expect(request.url.host, 'test.example');
          expect(
            request.url.path,
            '/storage/products/session-test-session/marketplace/hero.webp',
          );
          return http.Response.bytes([1, 2, 3], 200);
        }),
      );
      addTearDown(api.close);
      const path =
          '/storage/products/session-test-session/marketplace/hero.webp';
      expect(await api.getStudioPreview('test-session', path), [1, 2, 3]);
      await expectLater(
        api.getStudioPreview('test-session', 'https://other.example/hero.webp'),
        throwsFormatException,
      );
      expect(count, 1);
      final redirected = ListingSessionApi(
        'https://test.example',
        client: MockClient((request) async {
          expect(request.followRedirects, isFalse);
          return http.Response(
            '',
            302,
            headers: {'location': 'https://other.example'},
          );
        }),
      );
      addTearDown(redirected.close);
      await expectLater(
        redirected.getStudioPreview('test-session', path),
        throwsFormatException,
      );
    },
  );

  test(
    'reconnect uploads original bytes once and keeps the same session ID',
    () async {
      final temp = await Directory.systemTemp.createTemp('bz-session-');
      addTearDown(() => temp.delete(recursive: true));
      final file = await File('${temp.path}/original.jpg')
          .writeAsBytes([1, 2, 3, 4, 5]);
      final draft = ListingDraft()
        ..connectedSessionId = 'test-session'
        ..artisanDescription = 'मातीचे भांडे'
        ..photos.add(
          ListingPhoto(
            id: 'capture',
            thumbnail: 'AA==',
            originalPath: file.path,
          ),
        );
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        expect(
          request.headers.entries
              .firstWhere((entry) => entry.key.toLowerCase() == 'x-api-key')
              .value,
          'local-test-key',
        );
        if (request.method == 'GET') {
          return http.Response('', 404);
        }
        expect(request.method, 'POST');
        expect(request.url.path, '/api/v2/listing-sessions');
        expect(request.bodyBytes, containsAllInOrder([1, 2, 3, 4, 5]));
        expect(
          utf8.decode(request.bodyBytes, allowMalformed: true),
          contains('मातीचे भांडे'),
        );
        return http.Response(
          jsonEncode({
            'session_id': 'test-session',
            'revision': 0,
            'status': 'QUEUED',
          }),
          202,
        );
      });
      final api = ListingSessionApi(
        'http://localhost:8000',
        apiKey: 'local-test-key',
        client: client,
      );
      addTearDown(api.close);
      final state = await api.startOrResume(draft, 'mr');
      expect(state['status'], 'QUEUED');
      expect(requests.length, 2);
      expect(requests.first.url.path, '/api/v2/listing-sessions/test-session');
    },
  );

  test('merchant upload requires explicit notice acknowledgment', () async {
    final temp = await Directory.systemTemp.createTemp('bz-intake-test-');
    addTearDown(() => temp.delete(recursive: true));
    final file = await File('${temp.path}/original.png')
        .writeAsBytes([1, 2, 3, 4]);
    const sid = 'e5a71103-2095-4d09-b90a-c5ba5c88fc8f';
    final draft = ListingDraft()
      ..connectedSessionId = sid
      ..photos.add(
        ListingPhoto(id: 'photo', thumbnail: 'AA==', originalPath: file.path),
      );
    var posts = 0;
    final api = ListingSessionApi.authenticated(
      'https://merchant.example',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient((request) async {
        if (request.method == 'GET') return http.Response('', 404);
        posts++;
        expect(
          utf8.decode(request.bodyBytes, allowMalformed: true),
          contains(merchantIntakeNotice),
        );
        expect(request.bodyBytes, containsAllInOrder([1, 2, 3, 4]));
        return http.Response(
          jsonEncode({'session_id': sid, 'revision': 0, 'status': 'QUEUED'}),
          202,
        );
      }),
    );
    addTearDown(api.close);
    await expectLater(
      api.startOrResume(draft, 'en'),
      throwsA(isA<ListingSessionException>()),
    );
    expect(posts, 0);
    await api.startOrResume(draft, 'en', intakeConfirmed: true);
    expect(posts, 1);
  });

  test(
    'answer and approval requests include expected server revision',
    () async {
      final client = MockClient((request) async {
        final payload = jsonDecode(request.body) as Map;
        expect(payload['expected_revision'], 5);
        return http.Response(
          jsonEncode({
            'session_id': 'test-session',
            'revision': 5,
            'status': 'APPROVED_LOCAL',
            'receipt': {
              'status': 'LOCAL_LISTING_SAVED',
              'external_marketplace_status': 'NOT_SUBMITTED',
              'session_revision': 5,
            },
          }),
          200,
        );
      });
      final api = ListingSessionApi('http://localhost:8000/', client: client);
      addTearDown(api.close);
      final out = await api.approve('test-session', 5);
      expect(out['status'], 'APPROVED_LOCAL');
    },
  );

  test(
    'rejects published or mismatched receipt, never fabricates approval',
    () async {
      final api = ListingSessionApi(
        'http://localhost:8000',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'session_id': 'test-session',
              'revision': 1,
              'status': 'APPROVED_LOCAL',
              'receipt': {
                'status': 'LOCAL_LISTING_SAVED',
                'external_marketplace_status': 'LIVE',
                'session_revision': 1,
              },
            }),
            200,
          ),
        ),
      );
      addTearDown(api.close);
      await expectLater(api.get('test-session'), throwsFormatException);
    },
  );

  test('connected draft cannot be approved by legacy offline route', () {
    final draft = ListingDraft()
      ..photos.add(const ListingPhoto(id: 'capture', thumbnail: 'AA=='))
      ..name = 'Clay pot'
      ..price = '40'
      ..stock = '4'
      ..connectedSessionId = 'test-session';
    expect(draft.issues, isEmpty);
    expect(draft.approve(draft.revision), isFalse);
    expect(
      ListingDraft.fromJson(draft.toJson()).connectedSessionId,
      'test-session',
    );
  });
}
