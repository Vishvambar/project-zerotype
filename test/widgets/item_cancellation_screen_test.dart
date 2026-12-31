import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/commerce/item_cancellation_screen.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';

void main() {
  testWidgets(
    'seller requests only valid item quantities and stock stays reserved',
    (tester) async {
      String? caseId;
      int writes = 0;
      Map<String, dynamic> order() => {
        'seller_id': 's1',
        'order_id': 'o',
        'revision': caseId == null ? 1 : 2,
        'state': 'PACKED',
        'cancel_requested': false,
        'lines': [
          {
            'catalog_id': 'pot',
            'quantity': 3,
            'active_quantity': 3,
            'pending_cancel_quantity': caseId == null ? 0 : 1,
          },
        ],
      };
      Map<String, dynamic> cancellation() => {
        'seller_id': 's1',
        'order_id': 'o',
        'case_id': caseId,
        'state': 'REQUESTED',
        'reason': 'Fixture',
        'lines': [
          {'catalog_id': 'pot', 'quantity': 1},
        ],
      };
      final api = CommerceApi(
        'https://merchant.example',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          if (request.method == 'POST') {
            writes++;
            expect(request.url.path, '/api/v2/commerce/orders/o/cancellations');
            final body = jsonDecode(request.body) as Map;
            caseId = body['case_id'] as String;
            expect(body['expected_order_revision'], 1);
            expect(body['lines'], [
              {'catalog_id': 'pot', 'quantity': 1},
            ]);
            expect(body['reason'], 'Fixture');
            return http.Response(jsonEncode(cancellation()), 200);
          }
          if (request.url.path.endsWith('/cancellations')) {
            return http.Response(
              jsonEncode(caseId == null ? [] : [cancellation()]),
              200,
            );
          }
          expect(request.url.path, '/api/v2/commerce/orders/o');
          return http.Response(jsonEncode(order()), 200);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: ItemCancellationScreen(
            api: api,
            copy: const QuickCopy('en'),
            orderId: 'o',
            productNames: const {'pot': 'Clay pot'},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Request item cancellation'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('cancel-pot')), '4');
      await tester.enterText(find.byType(TextFormField).last, 'Fixture');
      await tester.tap(find.text('Send request'));
      await tester.pumpAndSettle();
      expect(writes, 0);
      expect(find.text('Invalid quantity'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('cancel-pot')), '1');
      await tester.tap(find.text('Send request'));
      await tester.pumpAndSettle();
      expect(writes, 1);
      expect(find.text('Requested · waiting for partner'), findsOneWidget);
      expect(
        find.text(
          'Request recorded. Stock stays reserved until partner confirmation.',
        ),
        findsOneWidget,
      );
    },
  );
}
