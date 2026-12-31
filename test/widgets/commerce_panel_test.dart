import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/controllers/language_controller.dart';
import 'package:project_zerotype/controllers/seller_profile_controller.dart';
import 'package:project_zerotype/models/seller_profile.dart';
import 'package:project_zerotype/services/storage_service.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_home.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/services/commerce_api.dart';
import 'package:project_zerotype/views/commerce/commerce_panel.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';

Widget surface(CommerceApi api, CommerceTab tab) => MaterialApp(
  home: Scaffold(
    body: SingleChildScrollView(
      child: CommercePanel(api: api, copy: const QuickCopy('en'), tab: tab),
    ),
  ),
);

void main() {
  testWidgets('seller explicitly confirms exact local price, not publication', (
    tester,
  ) async {
    var changed = false;
    var posts = 0;
    Map<String, dynamic> row() => {
      'seller_id': 's1',
      'catalog_id': 'pot',
      'name': 'Clay pot',
      'status': 'UNLISTED',
      'revision': changed ? 3 : 2,
      'unit_price_paise': changed ? 18050 : 15025,
      'original_approved_price_paise': 15025,
      'price_differs_from_original': changed,
      'available': 5,
      'reserved': 0,
      'on_hand': 5,
      'prepared_asset': {'asset_id': 'asset'},
    };
    final api = CommerceApi(
      'https://commerce.example.test',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient((request) async {
        if (request.method == 'POST') {
          expect(request.url.path, '/api/v2/commerce/catalogue/pot/price');
          expect(jsonDecode(request.body), {
            'expected_revision': 2,
            'price_paise': 18050,
            'confirmed': true,
          });
          posts++;
          changed = true;
          return http.Response(jsonEncode(row()), 200);
        }
        return http.Response(jsonEncode([row()]), 200);
      }),
    );
    addTearDown(api.close);
    await tester.pumpWidget(surface(api, CommerceTab.catalogue));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change price'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '180.50');
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(posts, 0);
    expect(find.text('Confirm new price?'), findsOneWidget);
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(posts, 1);
    expect(find.text('Price: ₹180.50'), findsOneWidget);
    expect(
      find.text('Seller-confirmed revised price · original approval preserved'),
      findsOneWidget,
    );
    expect(find.text('Request publication'), findsOneWidget);
  });

  testWidgets('partner acceptance is not confirmed visibility', (tester) async {
    final api = CommerceApi(
      'https://commerce.example.test',
      sellerScope: 's1',
      credentialProvider: () async => const CommerceCredential('s1', 'fixture'),
      client: MockClient(
        (request) async => http.Response(
          jsonEncode([
            {
              'seller_id': 's1',
              'catalog_id': 'pot',
              'name': 'Clay pot',
              'status': 'SUBMISSION_ACCEPTED',
              'revision': 4,
              'unit_price_paise': 15025,
              'available': 5,
              'reserved': 0,
              'on_hand': 5,
              'prepared_asset': {'asset_id': 'asset'},
            },
          ]),
          200,
        ),
      ),
    );
    addTearDown(api.close);
    await tester.pumpWidget(surface(api, CommerceTab.catalogue));
    await tester.pumpAndSettle();
    expect(
      find.text('Partner accepted · visibility not confirmed'),
      findsOneWidget,
    );
    expect(find.text('Request publication'), findsNothing);
    expect(find.text('Visibility confirmed by partner'), findsNothing);
    expect(find.text('Price: ₹150.25'), findsOneWidget);
  });

  testWidgets(
    'publication requires explicit confirmation and sends requested intent',
    (tester) async {
      var submitted = false;
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          if (request.method == 'POST') {
            expect(jsonDecode(request.body), {
              'expected_revision': 2,
              'visible': true,
            });
            submitted = true;
            return http.Response('{"seller_id":"s1"}', 200);
          }
          return http.Response(
            jsonEncode([
              {
                'seller_id': 's1',
                'catalog_id': 'pot',
                'name': 'Clay pot',
                'status': submitted ? 'SUBMISSION_PENDING' : 'LOCAL_APPROVED',
                'revision': 2,
                'unit_price_paise': 15025,
                'available': 5,
                'reserved': 0,
                'on_hand': 5,
                'prepared_asset': {'asset_id': 'asset'},
              },
            ]),
            200,
          );
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(surface(api, CommerceTab.catalogue));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Request publication'));
      await tester.pumpAndSettle();
      expect(submitted, isFalse);
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(submitted, isTrue);
      expect(find.text('Publication requested'), findsOneWidget);
      expect(find.text('Visibility confirmed by partner'), findsNothing);
    },
  );

  testWidgets(
    'pending work is a seller-scoped read-only warning, not an expiry action',
    (tester) async {
      var checks = 0;
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          expect(request.method, 'GET');
          if (request.url.path.endsWith('/operations')) {
            checks++;
            return http.Response(
              jsonEncode({
                'seller_id': 's1',
                'as_of': '2026-12-31T00:00:00+00:00',
                'requires_attention': true,
                'reservation_mismatch_count': 1,
                'aged_open_order_count': 2,
                'cancel_requested_count': 1,
                'pending_event_count': 3,
                'aged_pending_event_count': 2,
                'cancelled_order_pending_event_count': 0,
                'aged_open_orders': [],
                'reservation_mismatches': [],
              }),
              200,
            );
          }
          return http.Response('[]', 200);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(surface(api, CommerceTab.orders));
      await tester.pumpAndSettle();
      expect(checks, 0);
      await tester.tap(find.text('Check pending work'));
      await tester.pumpAndSettle();
      expect(checks, 1);
      expect(find.text('Needs partner attention'), findsOneWidget);
      expect(find.text('Long-pending orders: 2'), findsOneWidget);
      expect(find.text('Stock discrepancies: 1'), findsOneWidget);
      expect(
        find.text(
          'This is a local check. Do not release reserved stock without partner confirmation.',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'order action is seller intent and missing payout stays unknown',
    (tester) async {
      var accepted = false;
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((request) async {
          if (request.method == 'POST') {
            expect(jsonDecode(request.body), {
              'expected_revision': 1,
              'action': 'accept',
            });
            accepted = true;
            return http.Response('{"seller_id":"s1"}', 200);
          }
          if (request.url.path.endsWith('/orders')) {
            return http.Response(
              jsonEncode([
                {
                  'seller_id': 's1',
                  'order_id': 'order1',
                  'state': accepted ? 'ACCEPTED' : 'RESERVED',
                  'revision': accepted ? 2 : 1,
                  'cancel_requested': false,
                  'lines': [
                    {
                      'seller_id': 's1',
                      'catalog_id': 'pot',
                      'quantity': 2,
                      'unit_price_paise': 15025,
                    },
                  ],
                  'merchandise_total_paise': 30050,
                },
              ]),
              200,
            );
          }
          if (request.url.path.endsWith('/earnings')) {
            return http.Response(
              jsonEncode([
                {
                  'seller_id': 's1',
                  'order_id': 'order1',
                  'status': 'AWAITING_PARTNER_PAYOUT',
                  'expected_net_paise': 29000,
                  'statement_ref': 'stmt1',
                  'statement_revision': 1,
                  'currency': 'INR',
                  'order_revision_at_report': 2,
                  'order_revision_current': 2,
                  'lines': [
                    {
                      'reference': 'gross',
                      'kind': 'MERCHANDISE',
                      'amount_paise': 30050,
                    },
                    {'reference': 'fee', 'kind': 'FEE', 'amount_paise': -1050},
                  ],
                  'reported_payout_paise': null,
                  'variance_paise': null,
                  'order_changed_since_report': false,
                },
              ]),
              200,
            );
          }
          return http.Response(
            '[{"seller_id":"s1","catalog_id":"pot","name":"Clay pot"}]',
            200,
          );
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(surface(api, CommerceTab.orders));
      await tester.pumpAndSettle();
      expect(find.text('Clay pot × 2 · ₹150.25'), findsOneWidget);
      expect(
        find.text('Merchandise total (not payout): ₹300.50'),
        findsOneWidget,
      );
      await tester.tap(find.text('Accept order'));
      await tester.pumpAndSettle();
      expect(accepted, isTrue);
      expect(find.text('Accepted by seller'), findsOneWidget);
      await tester.pumpWidget(surface(api, CommerceTab.earnings));
      await tester.pumpAndSettle();
      expect(find.text('Payout not reported'), findsOneWidget);
      expect(
        find.text('Partner-reported payout: Not reported'),
        findsOneWidget,
      );
      expect(
        find.text('This is a partner statement, not bank confirmation.'),
        findsOneWidget,
      );
    },
  );
  testWidgets(
    'home only connects commerce when local profile matches verified seller',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final language = LanguageController(autoLoad: false);
      final profile = SellerProfileController(
        storageService: StorageService(),
        autoLoad: false,
      );
      addTearDown(language.dispose);
      addTearDown(profile.dispose);
      await language.setLanguagePreferences(
        mode: LanguageDisplayMode.single,
        primaryCode: 'en',
      );
      await profile.saveProfile(
        const SellerProfile(
          sellerId: 's1',
          name: 'Fixture',
          clusterName: 'Fixture village',
        ),
      );
      var requests = 0;
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((r) async {
          requests++;
          return http.Response('[]', 200);
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: language),
            ChangeNotifierProvider.value(value: profile),
          ],
          child: MaterialApp(home: QuickListingHome(commerce: api)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.receipt_long_outlined));
      await tester.pumpAndSettle();
      expect(find.text('Partner orders'), findsOneWidget);
      expect(requests, 2);
      await profile.saveProfile(
        const SellerProfile(
          sellerId: 's2',
          name: 'Second fixture',
          clusterName: 'Fixture village',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Partner orders'), findsNothing);
      expect(
        find.text(
          'Live orders are not connected to this preview. No order status has been invented.',
        ),
        findsOneWidget,
      );
      expect(requests, 2);
    },
  );

  testWidgets(
    'only authenticated sellers own approved intake may be imported',
    (tester) async {
      var imports = 0;
      var stages = 0;
      Map<String, dynamic> product() => {
        "seller_id": "s1",
        "catalog_id": "pot",
        "source_session_id": "own-session",
        "source_revision": 3,
        "revision": stages > 0 ? 2 : 1,
        "status": "LOCAL_APPROVED",
        "name": "Own approved record",
        "unit_price_paise": 10050,
        "available": 1,
        "reserved": 0,
        "on_hand": 1,
        "prepared_asset": stages > 0 ? {"asset_id": "fixture"} : null,
      };
      final own = ListingDraft()
        ..name = 'Own approved record'
        ..connectedSessionId = 'own-session'
        ..approvedRevision = 0
        ..connectedReceipt = {'seller_id': 's1', 'session_revision': 3};
      final other = ListingDraft()
        ..name = 'Other seller record'
        ..connectedSessionId = 'other-session'
        ..approvedRevision = 0
        ..connectedReceipt = {'seller_id': 's2', 'session_revision': 3};
      final api = CommerceApi(
        'https://commerce.example.test',
        sellerScope: 's1',
        credentialProvider: () async =>
            const CommerceCredential('s1', 'fixture'),
        client: MockClient((r) async {
          if (r.method == 'POST' && r.url.path.endsWith('/import')) {
            imports++;
            expect(jsonDecode(r.body), {
              'session_id': 'own-session',
              'session_revision': 3,
            });
            return http.Response(jsonEncode(product()), 200);
          }
          if (r.method == 'POST' && r.url.path.endsWith('/prepare-media')) {
            stages++;
            expect(jsonDecode(r.body), {'expected_revision': 1});
            return http.Response(jsonEncode(product()), 200);
          }
          expect(r.method, 'GET'); // Never publish during preparation.
          if (r.url.path.endsWith('/pot')) {
            return http.Response(jsonEncode(product()), 200);
          }
          return http.Response(
            jsonEncode(imports == 0 ? [] : [product()]),
            200,
          );
        }),
      );
      addTearDown(api.close);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CommercePanel(
                api: api,
                copy: const QuickCopy('en'),
                tab: CommerceTab.catalogue,
                localDrafts: [own, other],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Own approved record'), findsOneWidget);
      expect(find.text('Other seller record'), findsNothing);
      await tester.tap(find.text('Prepare catalogue & photo'));
      await tester.pumpAndSettle();
      expect(imports, 1);
      expect(stages, 1);
      expect(find.text('Request publication'), findsOneWidget);
      expect(find.text('Visibility confirmed by partner'), findsNothing);
    },
  );
}
