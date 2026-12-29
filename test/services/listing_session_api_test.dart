import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_session_api.dart';

void main() {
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
