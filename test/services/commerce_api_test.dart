import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/commerce_api.dart';

void main() {
  test(
    'exact paise and stable idempotency key; no seller claims in body',
    () async {
      final keys = <String>[];
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture-token'),
        client: MockClient((request) async {
          expect(request.url.path, '/api/v2/commerce/catalogue/pot/stock');
          expect(request.headers['authorization'], 'Bearer fixture-token');
          expect(request.followRedirects, isFalse);
          expect(jsonDecode(request.body), {
            'expected_revision': 4,
            'on_hand': 5,
          });
          keys.add(request.headers['idempotency-key']!);
          return http.Response('{"seller_id":"s1","revision":5}', 200);
        }),
      );
      addTearDown(api.close);
      await api.stock('pot', 4, 5);
      await api.stock('pot', 4, 5);
      expect(keys[0], keys[1]);
      expect(
        CommerceApi.commandKey(
          ['catalogue', 'pot', 'stock'],
          {'expected_revision': 4, 'on_hand': 6},
        ),
        isNot(keys[0]),
      );
      expect(CommerceApi.rupees(15025), '₹150.25');
      expect(CommerceApi.rupees(-1), '-₹0.01');
    },
  );

  test(
    'receipt import contains reference only and no claimed seller id',
    () async {
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          expect(jsonDecode(request.body), {
            'session_id': 'session-1',
            'session_revision': 3,
          });
          return http.Response('{"seller_id":"s1"}', 200);
        }),
      );
      addTearDown(api.close);
      await api.importReceipt('session-1', 3);
    },
  );

  test(
    'no request without seller authentication and reject unsafe endpoint',
    () async {
      var requests = 0;
      final api = CommerceApi(
        'http://localhost:8000',
        sellerScope: 's1',
        credentialProvider: () async => null,
        client: MockClient((r) async {
          requests++;
          return http.Response('[]', 200);
        }),
      );
      addTearDown(api.close);
      await expectLater(api.orders(), throwsA(isA<CommerceApiException>()));
      expect(requests, 0);
      expect(
        () => CommerceApi(
          'http://untrusted.example.com',
          sellerScope: 's1',
          credentialProvider: () async =>
              const CommerceCredential('s1', 'fixture'),
        ),
        throwsFormatException,
      );
      expect(
        () => CommerceApi(
          'https://user@commerce.example.com',
          sellerScope: 's1',
          credentialProvider: () async =>
              const CommerceCredential('s1', 'fixture'),
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'malformed body and server errors do not become empty success',
    () async {
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient(
          (r) async => http.Response('{"private":"untrusted"}', 200),
        ),
      );
      addTearDown(api.close);
      await expectLater(api.earnings(), throwsA(isA<CommerceApiException>()));
    },
  );
  test('wrong refreshed seller credential cannot send a request', () async {
    var requests = 0;
    final api = CommerceApi(
      'https://commerce.example.test',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s2', 'fixture'),
      client: MockClient((r) async {
        requests++;
        return http.Response('[]', 200);
      }),
    );
    addTearDown(api.close);
    await expectLater(
      api.stock('pot', 1, 5),
      throwsA(isA<CommerceApiException>()),
    );
    expect(requests, 0);
  });
  test(
    'mixed seller response fails closed instead of displaying another account',
    () async {
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient(
          (r) async =>
              http.Response('[{"seller_id":"s2","catalog_id":"private"}]', 200),
        ),
      );
      addTearDown(api.close);
      await expectLater(api.products(), throwsA(isA<CommerceApiException>()));
    },
  );
  test(
    'reconciliation rejects foreign seller and inconsistent attention status',
    () async {
      final data = <String, dynamic>{
        'seller_id': 's2',
        'as_of': '2026-12-31T00:00:00+00:00',
        'requires_attention': false,
        'reservation_mismatch_count': 1,
        'aged_open_order_count': 0,
        'cancel_requested_count': 0,
        'pending_event_count': 0,
        'aged_pending_event_count': 0,
        'cancelled_order_pending_event_count': 0,
        'aged_open_orders': [],
        'reservation_mismatches': [],
      };
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((_) async => http.Response(jsonEncode(data), 200)),
      );
      addTearDown(api.close);
      await expectLater(api.operations(), throwsA(isA<CommerceApiException>()));
      data['seller_id'] = 's1';
      await expectLater(api.operations(), throwsA(isA<CommerceApiException>()));
      data['requires_attention'] = true;
      expect((await api.operations())['reservation_mismatch_count'], 1);
    },
  );
}
