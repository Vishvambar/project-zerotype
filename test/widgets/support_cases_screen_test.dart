import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/commerce/support_cases_screen.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';

void main() {
  testWidgets(
    'seller opens contextual support and explicitly accepts partner proposal',
    (tester) async {
      var opened = false;
      var closed = false;
      var posts = 0;
      Map<String, dynamic> row() => {
        'seller_id': 's1',
        'case_id': 'local-ticket',
        'order_id': 'order1',
        'category': 'pickup',
        'summary': 'Pickup / delivery',
        'state': closed ? 'CLOSED' : 'PROPOSED',
        'revision': closed ? 3 : 2,
        'escalation_requested': false,
        'partner_reported_reference': null,
        'actions': [
          {'actor': 'seller', 'action': 'opened', 'note': null},
          {
            'actor': 'partner',
            'action': 'propose_resolution',
            'note': 'Fixture response',
          },
          if (closed) {'actor': 'seller', 'action': 'accept_resolution'},
        ],
      };
      final api = CommerceApi(
        'https://merchant.example',
        sellerScope: 's1',
        credentialProvider: () async => const CommerceCredential('s1', 'test'),
        client: MockClient((request) async {
          if (request.method == 'POST') {
            posts++;
            if (request.url.path.endsWith('/support')) {
              expect(jsonDecode(request.body), {
                'category': 'pickup',
                'summary': 'Pickup / delivery',
                'order_id': 'order1',
              });
              opened = true;
            } else {
              expect(
                request.url.path,
                '/api/v2/commerce/support/local-ticket/action',
              );
              expect(jsonDecode(request.body), {
                'expected_revision': 2,
                'action': 'accept_resolution',
              });
              closed = true;
            }
            return http.Response(jsonEncode(row()), 200);
          }
          if (request.url.path.endsWith('/local-ticket')) {
            return http.Response(jsonEncode(row()), 200);
          }
          expect(request.url.path, '/api/v2/commerce/support');
          return http.Response(jsonEncode(opened ? [row()] : []), 200);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: SupportCasesScreen(
            api: api,
            copy: const QuickCopy('en'),
            orderId: 'order1',
            contextLabel: 'Order order1',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('New support request'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'This opens a local support ticket. It does not submit a network grievance.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Pickup / delivery'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open support ticket'));
      await tester.pumpAndSettle();
      expect(posts, 1);
      expect(find.text('Partner proposed a resolution'), findsOneWidget);
      expect(find.text('Fixture response'), findsOneWidget);
      expect(find.textContaining('Partner-reported reference'), findsNothing);
      await tester.ensureVisible(find.text('Accept resolution'));
      await tester.tap(find.text('Accept resolution'));
      await tester.pumpAndSettle();
      expect(posts, 1);
      expect(find.text('Accept resolution and close?'), findsOneWidget);
      await tester.tap(find.text('Accept and close'));
      await tester.pumpAndSettle();
      expect(posts, 2);
      expect(find.text('Closed by seller'), findsOneWidget);
      expect(find.text('Accept resolution'), findsNothing);
    },
  );
}
