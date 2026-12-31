import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/commerce/statement_history_screen.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';

Map<String, dynamic> report(int revision) => {
  'seller_id': 's1',
  'order_id': 'order1',
  'statement_revision': revision,
  'statement_ref': 'statement-$revision',
  'order_revision_at_report': revision + 1,
  'order_revision_current': 3,
  'order_changed_since_report': revision == 1,
  'currency': 'INR',
  'lines': [
    {'reference': 'merchandise', 'kind': 'MERCHANDISE', 'amount_paise': 20000},
    {'reference': 'fee', 'kind': 'FEE', 'amount_paise': -1000},
    {
      'reference': 'refund',
      'kind': 'REFUND',
      'amount_paise': revision == 1 ? -1000 : -3000,
    },
  ],
  'expected_net_paise': revision == 1 ? 18000 : 16000,
  'reported_payout_paise': revision == 1 ? null : 15000,
  'payout_ref': revision == 1 ? null : 'fixture-payout',
  'variance_paise': revision == 1 ? null : -1000,
  'status': revision == 1
      ? 'AWAITING_PARTNER_PAYOUT'
      : 'PARTNER_REPORTED_MISMATCH',
};

void main() {
  testWidgets('statement lines, signed difference and history are read-only', (
    tester,
  ) async {
    final calls = <String>[];
    final api = CommerceApi(
      'https://merchant.example',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient((r) async {
        calls.add(r.method);
        expect(r.url.path, '/api/v2/commerce/orders/order1/statements');
        return http.Response(jsonEncode([report(1), report(2)]), 200);
      }),
    );
    addTearDown(api.close);
    await tester.pumpWidget(
      MaterialApp(
        home: StatementHistoryScreen(
          api: api,
          copy: const QuickCopy('en'),
          orderId: 'order1',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Report 2 · Latest'), findsOneWidget);
    expect(find.text('Reported total differs'), findsOneWidget);
    expect(find.text('Sum of reported lines: ₹160.00'), findsOneWidget);
    expect(find.text('Difference: -₹10.00'), findsOneWidget);
    expect(find.text('Refund'), findsOneWidget);
    expect(find.text('-₹30.00'), findsOneWidget);
    expect(find.textContaining('not proof of bank payment'), findsOneWidget);
    await tester.ensureVisible(find.text('Report 1'));
    await tester.tap(find.text('Report 1'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Order changed after this report'),
      findsOneWidget,
    );
    expect(find.text('Partner-reported payout: Not reported'), findsOneWidget);
    expect(calls, ['GET']);
  });

  testWidgets('corrupt report does not display amounts; safe refresh', (
    tester,
  ) async {
    var corrupt = true;
    final api = CommerceApi(
      'https://merchant.example',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient(
        (r) async => http.Response(
          jsonEncode([
            corrupt ? {...report(1), 'expected_net_paise': 999999} : report(1),
          ]),
          200,
        ),
      ),
    );
    addTearDown(api.close);
    await tester.pumpWidget(
      MaterialApp(
        home: StatementHistoryScreen(
          api: api,
          copy: const QuickCopy('en'),
          orderId: 'order1',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Could not verify reports. Retry.'), findsOneWidget);
    expect(find.textContaining('₹9999'), findsNothing);
    corrupt = false;
    await tester.tap(find.text('Could not verify reports. Retry.'));
    await tester.pumpAndSettle();
    expect(find.text('Report 1 · Latest'), findsOneWidget);
  });

  test('history refuses stale revision sequence, foreign order and invalid arithmetic', () async {
    var rows = <Map<String, dynamic>>[report(1), report(2)];
    final api = CommerceApi(
      'https://merchant.example',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient((_) async => http.Response(jsonEncode(rows), 200)),
    );
    addTearDown(api.close);
    expect((await api.statementHistory('order1')).length, 2);
    for (final invalid in [
      [report(2)],
      [
        {...report(1), 'order_id': 'other'},
      ],
      [
        {...report(1), 'seller_id': 's2'},
      ],
      [
        {...report(1), 'variance_paise': 0},
      ],
      [
        {...report(1), 'expected_net_paise': 1},
      ],
      [
        {...report(1), 'order_changed_since_report': false},
      ],
      [
        {...report(1), 'status': 'PARTNER_REPORTED_MATCH'},
      ],
    ]) {
      rows = invalid;
      await expectLater(
        api.statementHistory('order1'),
        throwsA(isA<CommerceApiException>()),
      );
    }
  });
}
