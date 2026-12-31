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

  test('price parser uses exact integer paise and rejects invalid values', () {
    expect(CommerceApi.parseRupees('150.25'), 15025);
    expect(CommerceApi.parseRupees('10.5'), 1050);
    expect(CommerceApi.parseRupees('100000000.00'), 10000000000);
    for (final invalid in [
      '-1',
      '0',
      '1.001',
      '1e2',
      '100000000.01',
      '₹5',
      'NaN',
      '1,000',
    ]) {
      expect(CommerceApi.parseRupees(invalid), isNull);
    }
  });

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
  test('one-tap preparation uses current revision and recovers a lost response without second staging', () async {
    var imported = 0;
    var staged = 0;
    var stageCommitted = false;
    final importKeys = <String>[];
    Map<String, dynamic> product(int rev, bool ready) => {
      'seller_id': 's1',
      'catalog_id': 'pot',
      'source_session_id': 'session-1',
      'source_revision': 3,
      'revision': rev,
      'status': 'LOCAL_APPROVED',
      'prepared_asset': ready ? {'asset_id': 'asset'} : null,
    };
    final api = CommerceApi(
      'https://merchant.example.test',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient((request) async {
        if (request.url.path.endsWith('/import')) {
          imported++;
          importKeys.add(request.headers['idempotency-key']!);
          return http.Response(
            jsonEncode(product(1, false)),
            200,
          ); // historical receipt import
        }
        if (request.method == 'GET' && request.url.path.endsWith('/pot')) {
          return http.Response(
            jsonEncode(product(stageCommitted ? 3 : 2, stageCommitted)),
            200,
          );
        }
        if (request.url.path.endsWith('/prepare-media')) {
          staged++;
          expect(jsonDecode(request.body), {'expected_revision': 2});
          stageCommitted = true;
          return http.Response('', 503); // commit succeeded, response lost
        }
        fail('Unexpected request or publication');
      }),
    );
    addTearDown(api.close);
    await expectLater(
      api.prepareListing('session-1', 3),
      throwsA(isA<CommerceApiException>()),
    );
    final result = await api.prepareListing('session-1', 3);
    expect(result['prepared_asset'], isA<Map>());
    expect(imported, 2);
    expect(importKeys.toSet().length, 1);
    expect(staged, 1);
  });
  test(
    'support request intents distinguish repeat requests from retries',
    () async {
      final keys = <String>[];
      final api = CommerceApi(
        'https://merchant.example',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          keys.add(request.headers['idempotency-key']!);
          expect(jsonDecode(request.body), {
            'category': 'technical',
            'summary': 'App problem',
          });
          return http.Response(
            jsonEncode({
              'seller_id': 's1',
              'case_id': 'case-${keys.length}',
              'revision': 1,
              'state': 'OPEN',
              'summary': 'App problem',
              'category': 'technical',
            }),
            200,
          );
        }),
      );
      addTearDown(api.close);
      const first = '12345678-1234-4234-8234-123456789abc';
      const second = '12345678-1234-4234-8234-123456789abd';
      await api.openSupport('technical', 'App problem', intentId: first);
      await api.openSupport('technical', 'App problem', intentId: first);
      await api.openSupport('technical', 'App problem', intentId: second);
      expect(keys, [first, first, second]);
      await expectLater(
        api.openSupport('technical', 'App problem', intentId: 'bad'),
        throwsA(isA<CommerceApiException>()),
      );
      expect(keys.length, 3);
    },
  );
  test('support detail rejects foreign seller or mismatched case', () async {
    final row = <String, dynamic>{
      'seller_id': 's2',
      'case_id': 'case1',
      'revision': 1,
      'state': 'OPEN',
      'summary': 'fixture',
      'category': 'technical',
      'actions': [],
    };
    final api = CommerceApi(
      'https://merchant.example',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient((_) async => http.Response(jsonEncode(row), 200)),
    );
    addTearDown(api.close);
    await expectLater(
      api.supportCase('case1'),
      throwsA(isA<CommerceApiException>()),
    );
    row['seller_id'] = 's1';
    row['case_id'] = 'case2';
    await expectLater(
      api.supportCase('case1'),
      throwsA(isA<CommerceApiException>()),
    );
    row['case_id'] = 'case1';
    expect((await api.supportCase('case1'))['state'], 'OPEN');
  });
}
