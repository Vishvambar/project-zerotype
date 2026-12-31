import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/commerce/return_cases_screen.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';

void main() {
  testWidgets(
    'seller inspects exact received quantities, does not restore stock or refund',
    (tester) async {
      var inspected = false;
      var commands = 0;
      Map<String, dynamic> row() => {
        'seller_id': 's1',
        'order_id': 'o',
        'case_id': 'c',
        'revision': inspected ? 3 : 2,
        'state': inspected ? 'INSPECTED' : 'RECEIVED',
        'reason': 'Return fixture',
        'lines': [
          {
            'catalog_id': 'pot',
            'quantity': 2,
            'sellable_quantity': inspected ? 1 : null,
          },
        ],
      };
      final api = CommerceApi(
        'https://merchant.example',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          if (request.method == 'POST') {
            commands++;
            expect(
              request.url.path,
              '/api/v2/commerce/orders/o/returns/c/inspect',
            );
            expect(jsonDecode(request.body), {
              'expected_revision': 2,
              'lines': [
                {'catalog_id': 'pot', 'sellable_quantity': 1},
              ],
            });
            inspected = true;
            return http.Response(jsonEncode(row()), 200);
          }
          expect(request.url.path, '/api/v2/commerce/orders/o/returns');
          return http.Response(jsonEncode([row()]), 200);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: ReturnCasesScreen(
            api: api,
            copy: const QuickCopy('en'),
            orderId: 'o',
            productNames: const {'pot': 'Clay pot'},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Clay pot × 2'), findsOneWidget);
      await tester.tap(find.text('Inspect received items'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('inspect-pot')), '3');
      await tester.tap(find.text('Send inspection'));
      await tester.pumpAndSettle();
      expect(commands, 0);
      expect(find.text('Enter a valid count'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('inspect-pot')), '1');
      await tester.tap(find.text('Send inspection'));
      await tester.pumpAndSettle();
      expect(commands, 1);
      expect(
        find.text('Await partner; stock is not restored yet.'),
        findsOneWidget,
      );
      expect(find.text('Inspection sent · awaiting partner'), findsOneWidget);
    },
  );
}
