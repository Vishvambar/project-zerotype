import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:project_zerotype/controllers/language_controller.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_home.dart';
import 'package:project_zerotype/views/quick_listing/approved_product_screen.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:project_zerotype/views/quick_listing/connected_listing_screen.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_session_api.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Simulate one failed device write after the server has already approved.
class _FailFirstReceiptStore extends ListingStore {
  int attempts = 0;

  @override
  Future<void> save(ListingDraft draft) async {
    attempts++;
    if (attempts == 1) throw StateError('Device storage full');
    return super.save(draft);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets(
    'rate limited AI work preserves draft and never automatically retries',
    (tester) async {
      final draft = ListingDraft()
        ..connectedSessionId = 'fixture-session'
        ..name = 'Pot';
      var requests = 0;
      final api = ListingSessionApi.authenticated(
        'https://merchant.example',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((_) async {
          requests++;
          return http.Response(
            '{"detail":"untrusted internal detail"}',
            429,
            headers: {'Retry-After': '60'},
          );
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: ConnectedListingScreen(
            api: api,
            draft: draft,
            store: ListingStore(),
            copy: const QuickCopy('en'),
            intakeConfirmed: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          'AI is busy. Your draft is safe. Wait a minute before retrying.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('untrusted internal'), findsNothing);
      expect(draft.connectedSessionId, 'fixture-session');
      await tester.pump(const Duration(seconds: 65));
      expect(requests, 1);
    },
  );

  testWidgets(
    'withdrawn session never reconnects, polls or sends new AI intake',
    (tester) async {
      final draft = ListingDraft()
        ..connectedSessionId = 'e5a71103-2095-4d09-b90a-c5ba5c88fc8f';
      var requests = 0;
      final api = ListingSessionApi.authenticated(
        'https://fixture.supabase.co/functions/v1/merchant',
        sellerScope: 's1',
        credentialProvider: () async => const CommerceCredential(
          's1',
          'fixture',
          publishableKey: 'sb_publishable_fixture',
        ),
        client: MockClient((r) async {
          requests++;
          expect(r.method, 'GET');
          return http.Response('{"detail":"AI_CONSENT_WITHDRAWN"}', 409);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: ConnectedListingScreen(
            api: api,
            draft: draft,
            store: ListingStore(),
            copy: const QuickCopy('en'),
            intakeConfirmed: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('You withdrew AI consent'), findsOneWidget);
      expect(find.text('Refresh / reconnect'), findsNothing);
      await tester.pump(const Duration(seconds: 15));
      expect(requests, 1);
      expect(draft.connectedSessionId, 'e5a71103-2095-4d09-b90a-c5ba5c88fc8f');
    },
  );

  testWidgets(
    'merchant intake cancel sends nothing, confirmation permits resume',
    (tester) async {
      const id = 'e5a71103-2095-4d09-b90a-c5ba5c88fc8f';
      final draft = ListingDraft()
        ..connectedSessionId = id
        ..photos.add(
          ListingPhoto(
            id: 'photo',
            thumbnail: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=',
          ),
        );
      var count = 0;
      final api = ListingSessionApi.authenticated(
        'https://merchant.example',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          count++;
          expect(request.method, 'GET');
          return http.Response(
            jsonEncode({
              'session_id': id,
              'revision': 0,
              'status': 'ACTION_REQUIRED',
              'stage': 'photo_retake',
              'warnings': ['Try a new photograph'],
            }),
            200,
          );
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: QuickListingScreen(
            draft: draft,
            store: ListingStore(),
            copy: const QuickCopy('en'),
            connectedApi: api,
          ),
        ),
      );
      await tester.tap(find.text('Resume AI listing'));
      await tester.pumpAndSettle();
      expect(find.text('Send to AI for review?'), findsOneWidget);
      await tester.tap(find.text('Keep draft here'));
      await tester.pumpAndSettle();
      expect(count, 0);
      await tester.tap(find.text('Resume AI listing'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send to AI'));
      await tester.pumpAndSettle();
      expect(count, 1);
    },
  );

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
        'suggested_price_inr': revision == 2 ? null : 150,
        'stock_count': revision >= 1 ? 4 : null,
        'question': revision == 2
            ? null
            : {
                'field': revision == 0 ? 'product_name' : 'final_price_inr',
                if (revision == 1) 'value': 150,
              },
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
      expect(tester.widget<TextField>(price).controller!.text, '150');
      expect(
        find.text(
          'Suggested price from your story. Check or change it before confirming.',
        ),
        findsOneWidget,
      );
      expect(approved, isFalse);
      expect(revision, 1);
      expect(fields['final_price_inr'], isNull);
      expect(find.text('Approve & save locally'), findsNothing);
      final stock = find.byWidgetPredicate(
        (w) =>
            w is TextField && w.decoration?.labelText == 'Available quantity',
      );
      await Scrollable.ensureVisible(tester.element(stock), alignment: 0.4);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(stock).controller!.text, '4');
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

  testWidgets(
    'server approval is not a saved phone product until cache succeeds',
    (tester) async {
      final draft = ListingDraft()..connectedSessionId = 'test-cache';
      final store = _FailFirstReceiptStore();
      var requests = 0;
      final api = ListingSessionApi(
        'http://localhost:8000',
        client: MockClient((request) async {
          requests++;
          expect(request.method, 'GET');
          return http.Response(
            jsonEncode({
              'session_id': 'test-cache',
              'revision': 4,
              'status': 'APPROVED_LOCAL',
              'receipt': {
                'status': 'LOCAL_LISTING_SAVED',
                'external_marketplace_status': 'NOT_SUBMITTED',
                'session_revision': 4,
                'product_name': 'Clay pot',
                'materials': ['Clay'],
                'final_price_inr': 150,
                'stock_count': 4,
              },
            }),
            200,
          );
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
      expect(find.text('Saved on the private server'), findsOneWidget);
      expect(draft.approved, isFalse);
      expect(draft.connectedReceipt, isNull);
      expect(await store.load(), isEmpty);
      expect(find.text('Done'), findsNothing);
      expect(
        find.textContaining('this phone could not save a copy'),
        findsOneWidget,
      );
      await tester.ensureVisible(find.text('Save on this phone'));
      await tester.tap(find.text('Save on this phone'));
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(store.attempts, 2);
      expect(draft.approved, isTrue);
      expect((await store.load()).single.approved, isTrue);
      expect(find.text('Done'), findsOneWidget);
      expect(
        find.textContaining('this phone could not save a copy'),
        findsNothing,
      );
    },
  );

  testWidgets('taxonomy dropdown only submits group-compatible product types', (
    tester,
  ) async {
    final draft = ListingDraft()..connectedSessionId = 'test-taxonomy';
    var patched = false;
    final api = ListingSessionApi(
      'http://localhost:8000',
      client: MockClient((request) async {
        if (request.method == 'PATCH') {
          final answers = (jsonDecode(request.body) as Map)['answers'] as Map;
          expect(answers['domain_code'], 'ONDC:RET17');
          expect(answers['category'], 'Wooden toys');
          patched = true;
        }
        return http.Response(
          jsonEncode({
            'session_id': 'test-taxonomy',
            'revision': patched ? 1 : 0,
            'status': 'NEEDS_INPUT',
            'draft': {
              'product_name': 'Wooden toy',
              'description_en': 'A carved toy',
              'domain_code': patched ? 'ONDC:RET17' : 'ONDC:RET16',
              'category': patched ? 'Wooden toys' : 'Decorative objects',
            },
            'domain_options': [
              {'label': 'Home and kitchen', 'value': 'ONDC:RET16'},
              {'label': 'Toys and games', 'value': 'ONDC:RET17'},
            ],
            'category_options': {
              'ONDC:RET16': [
                {'label': 'Decorative objects', 'value': 'Decorative objects'},
              ],
              'ONDC:RET17': [
                {'label': 'Wooden toys', 'value': 'Wooden toys'},
                {'label': 'Other', 'value': 'Other'},
              ],
            },
            'question': {'field': 'category'},
            'review_fields': ['category', 'domain_code', 'final_price_inr'],
          }),
          200,
        );
      }),
    );
    addTearDown(api.close);
    await tester.pumpWidget(
      MaterialApp(
        home: ConnectedListingScreen(
          api: api,
          draft: draft,
          store: ListingStore(),
          copy: const QuickCopy('en'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final group = find.byType(DropdownButtonFormField<String>).first;
    await tester.ensureVisible(group);
    await tester.tap(group);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Toys and games').last);
    await tester.pumpAndSettle();
    final confirm = find.widgetWithText(FilledButton, 'Confirm these details');
    await tester.scrollUntilVisible(
      confirm,
      220,
      scrollable: find.byType(Scrollable).first,
    );
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    final category = find.byType(DropdownButtonFormField<String>).last;
    await tester.ensureVisible(category);
    await tester.tap(category);
    await tester.pumpAndSettle();
    expect(find.text('Wooden toys'), findsWidgets);
    expect(
      find.widgetWithText(DropdownMenuItem<String>, 'Decorative objects'),
      findsNothing,
    );
    await tester.tap(find.text('Wooden toys').last);
    await tester.pumpAndSettle();
    expect(patched, isFalse);
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(patched, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'My products opens saved details, never resumes an approved AI listing',
    (tester) async {
      const photo =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=';
      final store = ListingStore();
      final approved = ListingDraft()
        ..connectedSessionId = 'old-server-session'
        ..name = 'Approved clay pot'
        ..artisanDescription = 'Raw spoken seller words'
        ..voicePath = '/local/recording.wav'
        ..photos.add(const ListingPhoto(id: 'photo', thumbnail: photo))
        ..approvedStudioThumbnail = photo
        ..price = '150'
        ..stock = '4'
        ..approvedRevision = 0
        ..connectedReceipt = {
          'product_name': 'Approved clay pot',
          'description_en': 'Decorative pot with a rounded shape.',
          'category': 'Pottery',
          'domain_code': 'ONDC:RET16',
          'final_price_inr': 150,
          'stock_count': 4,
          'materials': ['Clay'],
          'weight_or_quantity': {'raw_text': '500 g'},
          'external_marketplace_status': 'NOT_SUBMITTED',
        };
      await store.save(approved);
      await store.save(
        ListingDraft()
          ..name = 'Unfinished draft'
          ..connectedSessionId = 'draft-session',
      );
      final language = LanguageController(autoLoad: false);
      addTearDown(language.dispose);
      await language.setLanguagePreferences(
        mode: LanguageDisplayMode.single,
        primaryCode: 'en',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: MaterialApp(home: QuickListingHome(store: store)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byWidgetPredicate(
          (widget) =>
              widget is NavigationDestination && widget.label == 'Products',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Approved clay pot'));
      await tester.pumpAndSettle();
      expect(find.byType(ApprovedProductScreen), findsOneWidget);
      expect(find.text('Product details'), findsOneWidget);
      expect(find.text('Approved product photo'), findsOneWidget);
      expect(find.text('Resume your AI listing'), findsNothing);
      expect(find.text('Raw spoken seller words'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('Decorative pot with a rounded shape.'),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('₹150'), findsOneWidget);
      expect(find.text('Decorative pot with a rounded shape.'), findsOneWidget);
      expect(find.text('Home and kitchen'), findsOneWidget);
      expect(find.text('Pottery'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('500 g'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('500 g'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unfinished draft'));
      await tester.pumpAndSettle();
      expect(find.text('Resume your AI listing'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'older approved receipt is viewable offline without prepared-image cache',
    (tester) async {
      final old = ListingDraft()
        ..name = 'Older approved item'
        ..connectedSessionId = 'expired-server-session'
        ..price = '99'
        ..stock = '2'
        ..photos.add(
          const ListingPhoto(
            id: 'old-photo',
            thumbnail: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=',
          ),
        )
        ..approvedRevision = 0
        ..connectedReceipt = {
          'product_name': 'Older approved item',
          'description_en': 'Previously saved description.',
          'final_price_inr': 99,
          'stock_count': 2,
          'external_marketplace_status': 'NOT_SUBMITTED',
        };
      final store = ListingStore();
      await store.save(old);
      final language = LanguageController(autoLoad: false);
      addTearDown(language.dispose);
      await language.setLanguagePreferences(
        mode: LanguageDisplayMode.single,
        primaryCode: 'en',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: MaterialApp(home: QuickListingHome(store: store)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Older approved item'));
      await tester.tap(find.text('Older approved item'));
      await tester.pumpAndSettle();
      expect(find.byType(ApprovedProductScreen), findsOneWidget);
      expect(find.text('₹99'), findsOneWidget);
      expect(find.text('Previously saved description.'), findsOneWidget);
      expect(find.text('Resume your AI listing'), findsNothing);
      expect(
        find.text(
          'Prepared photo not saved on this device. Original photos are shown.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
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
