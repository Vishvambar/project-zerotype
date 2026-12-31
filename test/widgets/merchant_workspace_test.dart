import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:project_zerotype/app.dart';
import 'package:project_zerotype/controllers/language_controller.dart';
import 'package:project_zerotype/services/merchant_session.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_home.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class DiscardFixtureStore extends ListingStore {
  DiscardFixtureStore({required super.namespace});
  final removed = <String>{};
  @override
  Future<bool> discardLocalDraft(String draftId, int expectedRevision) async {
    final rows = await super.load();
    final draft = rows.singleWhere((d) => d.id == draftId);
    expect(draft.revision, expectedRevision);
    expect(draft.connectedSessionId, isNull);
    removed.add(draftId);
    return true;
  }

  @override
  Future<List<ListingDraft>> load() async =>
      (await super.load()).where((d) => !removed.contains(d.id)).toList();
}

void main() {
  testWidgets(
    'merchant draft discard requires human confirmation and keeps server-linked drafts',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'bazaarsetu_user_language': 'en',
        'bazaarsetu_language_setup_done': true,
      });
      final language = LanguageController(autoLoad: false);
      await language.loadLanguagePreference();
      final session = await MerchantSession.connect(
        'https://merchant.example',
        accessTokenProvider: () async => 'fixture-token',
        identityClient: MockClient(
          (_) async => http.Response('{"seller_id":"s1"}', 200),
        ),
        listingClient: MockClient(
          (_) async => throw StateError('unexpected remote action'),
        ),
        commerceClient: MockClient((_) async => http.Response('[]', 200)),
      );
      addTearDown(session.dispose);
      final store = DiscardFixtureStore(namespace: session.localNamespace);
      await store.save(ListingDraft()..name = 'Local only');
      await store.save(
        ListingDraft()
          ..name = 'Connected'
          ..connectedSessionId = 'session1',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: MaterialApp(
            home: QuickListingHome(merchant: session, store: store),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(NavigationDestination).at(1));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byTooltip('Discard local draft'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byTooltip('Discard local draft'), findsOneWidget);
      await tester.tap(find.byTooltip('Discard local draft'));
      await tester.pumpAndSettle();
      expect(find.text('Discard local draft?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Local only'), findsOneWidget);
      await tester.tap(find.byTooltip('Discard local draft'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Discard draft'));
      await tester.pumpAndSettle();
      expect(find.text('Local only'), findsNothing);
      expect(find.text('Connected'), findsOneWidget);
      expect((await store.load()).single.name, 'Connected');
    },
  );

  testWidgets(
    'verified workspace isolates drafts and hides pilot controls on logout',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'bazaarsetu_user_language': 'en',
        'bazaarsetu_language_setup_done': true,
      });
      final language = LanguageController(autoLoad: false);
      await language.loadLanguagePreference();
      final session = await MerchantSession.connect(
        'https://merchant.example',
        accessTokenProvider: () async => 'test-token',
        identityClient: MockClient(
          (_) async => http.Response(jsonEncode({'seller_id': 's1'}), 200),
        ),
        commerceClient: MockClient((_) async => http.Response('[]', 200)),
        listingClient: MockClient(
          (_) async => throw StateError('Unexpected listing request'),
        ),
      );
      addTearDown(session.dispose);
      final privateStore = ListingStore(namespace: session.localNamespace);
      final draft = ListingDraft()
        ..name = 'Verified seller clay lamp'
        ..changed();
      await privateStore.save(draft);
      final pilot = ListingStore(namespace: 'device');
      await pilot.save(
        ListingDraft()
          ..name = 'Other local profile product'
          ..changed(),
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: BazaarSetuApp(merchant: session),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Verified seller clay lamp'), findsOneWidget);
      expect(find.text('Other local profile product'), findsNothing);
      expect(find.byTooltip('Profile'), findsNothing);
      await tester.tap(find.byTooltip('Language'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('listing-endpoint')), findsNothing);
      session.close();
      await tester.pumpAndSettle();
      expect(find.text('Seller session ended. Sign in again.'), findsOneWidget);
      expect(find.text('Verified seller clay lamp'), findsNothing);
    },
  );
}
