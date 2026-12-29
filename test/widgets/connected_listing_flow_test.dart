import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/views/quick_listing/connected_listing_screen.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_session_api.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets(
    'private connected review requires explicit identity, pricing and approval',
    (tester) async {
      final draft = ListingDraft()
        ..connectedSessionId = 'test-session'
        ..artisanDescription = 'My handmade pot'
        ..photos.add(const ListingPhoto(id: 'photo', thumbnail: 'AA=='));
      final store = ListingStore();
      var revision = 0;
      var approved = false;
      final fields = <String, dynamic>{
        'product_name': 'Clay pot',
        'category': 'Pottery',
        'domain_code': 'ONDC:RET16',
        'description_en': 'My handmade pot',
        'materials': <String>[],
      };
      Map<String, dynamic> result() => {
        'session_id': 'test-session',
        'revision': revision,
        'status': approved
            ? 'APPROVED_LOCAL'
            : revision == 2
            ? 'READY_TO_APPROVE'
            : 'NEEDS_INPUT',
        'stage': 'review',
        'story_text': 'My handmade pot',
        'draft': fields,
        'stock_count': revision == 2 ? 4 : null,
        'question': revision == 2
            ? null
            : {'field': revision == 0 ? 'product_name' : 'final_price_inr'},
        'review_fields': revision == 0
            ? [
                'product_name',
                'category',
                'domain_code',
                'description_en',
                'final_price_inr',
                'stock_count',
              ]
            : revision == 1
            ? ['final_price_inr', 'stock_count']
            : <String>[],
        if (approved)
          'receipt': {
            ...fields,
            'status': 'LOCAL_LISTING_SAVED',
            'external_marketplace_status': 'NOT_SUBMITTED',
            'session_revision': revision,
            'stock_count': 4,
          },
      };
      final api = ListingSessionApi(
        'http://localhost:8000',
        client: MockClient((request) async {
          if (request.method == 'PATCH') {
            final body = jsonDecode(request.body) as Map;
            expect(body['expected_revision'], revision);
            final answers = body['answers'] as Map;
            if (revision == 0) {
              expect(answers['description_en'], 'My handmade pot');
              expect(answers['domain_code'], 'ONDC:RET16');
            } else {
              expect(answers['final_price_inr'], '150');
              expect(answers['stock_count'], '4');
              fields['final_price_inr'] = 150;
            }
            revision++;
          } else if (request.method == 'POST') {
            expect(request.url.path, endsWith('/approve'));
            expect(revision, 2);
            approved = true;
          }
          return http.Response(jsonEncode(result()), 200);
        }),
      );
      addTearDown(api.close);

      await tester.pumpWidget(
        MaterialApp(
          home: ConnectedListingScreen(
            api: api,
            draft: draft,
            store: store,
            copy: const QuickCopy('en'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Your original story'), findsOneWidget);
      expect(find.text('Approve & save locally'), findsNothing);
      final confirm = find.text('Confirm these details');
      await tester.scrollUntilVisible(
        confirm,
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(confirm), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(revision, 1);
      final price = find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == 'Selling price (₹)',
      );
      await tester.scrollUntilVisible(
        price,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(price), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.enterText(price, '150');
      final stock = find.byWidgetPredicate(
        (w) =>
            w is TextField && w.decoration?.labelText == 'Available quantity',
      );
      await Scrollable.ensureVisible(tester.element(stock), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.enterText(stock, '4');
      await tester.pumpAndSettle();
      final priceConfirm = find.text('Confirm price & quantity');
      await tester.scrollUntilVisible(
        priceConfirm,
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(
        tester.element(priceConfirm),
        alignment: 0.4,
      );
      await tester.pumpAndSettle();
      await tester.tap(priceConfirm);
      await tester.pumpAndSettle();
      expect(revision, 2);
      expect(approved, isFalse);
      final approve = find.text('Approve & save locally');
      await tester.scrollUntilVisible(
        approve,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(approve), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.tap(approve);
      await tester.pumpAndSettle();
      expect(approved, isTrue);
      expect(find.text('Saved on the private server'), findsOneWidget);
      final restored = (await store.load()).single;
      expect(
        restored.connectedReceipt!['external_marketplace_status'],
        'NOT_SUBMITTED',
      );
      expect(restored.approved, isTrue);
      expect(restored.artisanDescription, 'My handmade pot');
    },
  );

  testWidgets('saved connected draft cannot fall into offline approval', (
    tester,
  ) async {
    final draft = ListingDraft()
      ..connectedSessionId = 'existing-session'
      ..storyStepCompleted = true
      ..name = 'Product'
      ..price = '10'
      ..stock = '1';
    await tester.pumpWidget(
      MaterialApp(
        home: QuickListingScreen(
          draft: draft,
          store: ListingStore(),
          copy: const QuickCopy('en'),
        ),
      ),
    );
    expect(find.text('Resume your AI listing'), findsOneWidget);
    expect(find.text('Approve & save locally'), findsNothing);
    await tester.tap(find.text('Resume AI listing'));
    await tester.pumpAndSettle();
    expect(
      find.text('Reconnect to your private server to resume this listing.'),
      findsOneWidget,
    );
    expect(draft.approved, isFalse);
  });
}
