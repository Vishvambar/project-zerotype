import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/app.dart';
import 'package:project_zerotype/controllers/language_controller.dart';
import 'package:project_zerotype/controllers/seller_profile_controller.dart';
import 'package:project_zerotype/services/storage_service.dart';
import 'package:project_zerotype/views/widgets/bilingual_text.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_screen.dart';

void main() {
  testWidgets('BazaarSetu app smoke test', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'bazaarsetu_user_language': 'hi',
      'bazaarsetu_language_setup_done': true,
    });

    final languageCtrl = LanguageController();
    await languageCtrl.loadLanguagePreference();

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: languageCtrl,
        child: const BazaarSetuApp(),
      ),
    );

    await tester.pump();

    // Verify BazaarSetu branding and Karigar Hub header are rendered (no Voice test toggle)
    expect(find.text('BazaarSetu'), findsOneWidget);
    expect(find.text('Karigar Hub'), findsOneWidget);
    expect(find.text('Voice Mode (Test)'), findsNothing);
    expect(find.text('Bhashini'), findsNothing);
    expect(find.text('Whisper'), findsNothing);
  });

  testWidgets('BazaarSetu first launch opens language selection screen', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({});

    final languageCtrl = LanguageController();
    await languageCtrl.loadLanguagePreference();

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: languageCtrl,
        child: const BazaarSetuApp(),
      ),
    );

    await tester.pump();

    expect(find.text('Choose your language'), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    expect(find.text('हिन्दी'), findsOneWidget);
    // Scroll the short phone layout to the last option.
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('language-mr')),
      150,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('मराठी'), findsOneWidget);
    final confirm = find.byKey(const ValueKey('language-confirm'));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);

    final marathi = find.byKey(const ValueKey('language-mr'));
    await Scrollable.ensureVisible(tester.element(marathi), alignment: 0.25);
    await tester.pumpAndSettle();
    await tester.tap(marathi);
    await tester.pumpAndSettle();
    expect(find.text('पुढे जा'), findsOneWidget);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.text('कारागीर केंद्र'), findsOneWidget);
    expect(languageCtrl.primaryLanguageCode, 'mr');
    expect(languageCtrl.displayMode, LanguageDisplayMode.single);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('bazaarsetu_primary_language'), 'mr');
    expect(prefs.getBool('bazaarsetu_language_setup_done'), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('language settings keep selection until confirmed', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final languageCtrl = LanguageController(autoLoad: false);
    await languageCtrl.setLanguagePreferences(
      mode: LanguageDisplayMode.single,
      primaryCode: 'en',
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: languageCtrl,
        child: const BazaarSetuApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Language'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('language-hi')));
    await tester.pumpAndSettle();
    expect(languageCtrl.primaryLanguageCode, 'en');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Karigar Hub'), findsOneWidget);

    await tester.tap(find.byTooltip('Language'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('language-hi')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('language-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('कारीगर केंद्र'), findsOneWidget);
    expect(languageCtrl.primaryLanguageCode, 'hi');
    final restored = LanguageController(autoLoad: false);
    addTearDown(restored.dispose);
    await restored.loadLanguagePreference();
    expect(restored.primaryLanguageCode, 'hi');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'runtime endpoint saves, reloads, changes and reaches the listing screen',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final controller = LanguageController(autoLoad: false);
      addTearDown(controller.dispose);
      await controller.setLanguagePreferences(
        mode: LanguageDisplayMode.single,
        primaryCode: 'en',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: controller,
          child: const BazaarSetuApp(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Language'));
      await tester.pumpAndSettle();
      final endpoint = find.byKey(const ValueKey('listing-endpoint'));
      await tester.scrollUntilVisible(
        endpoint,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(endpoint, 'https://first.example/');
      await tester.tap(find.byKey(const ValueKey('language-confirm')));
      await tester.pumpAndSettle();
      expect(controller.listingEndpoint, 'https://first.example');
      final restored = LanguageController(autoLoad: false);
      addTearDown(restored.dispose);
      await restored.loadLanguagePreference();
      expect(restored.listingEndpoint, 'https://first.example');
      await tester.tap(find.byTooltip('Language'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        endpoint,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        tester.widget<TextField>(endpoint).controller!.text,
        'https://first.example',
      );
      await tester.enterText(endpoint, 'http://remote.example');
      await tester.tap(find.byKey(const ValueKey('language-confirm')));
      await tester.pumpAndSettle();
      expect(find.text('Enter an HTTPS server URL only.'), findsOneWidget);
      expect(controller.listingEndpoint, 'https://first.example');
      await tester.enterText(endpoint, 'https://second.example');
      await tester.tap(find.byKey(const ValueKey('language-confirm')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start listing'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<QuickListingScreen>(find.byType(QuickListingScreen))
            .endpoint,
        'https://second.example',
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Language'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        endpoint,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(endpoint, '');
      await tester.tap(find.byKey(const ValueKey('language-confirm')));
      await tester.pumpAndSettle();
      expect(controller.listingEndpoint, '');
    },
  );

  testWidgets('BilingualText switches between single and bilingual modes', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final languageCtrl = LanguageController(autoLoad: false);
    await languageCtrl.setLanguagePreferences(
      mode: LanguageDisplayMode.single,
      primaryCode: 'ta',
    );

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: languageCtrl,
        child: const MaterialApp(
          home: Scaffold(
            body: BilingualText(
              english: 'Clay Pot',
              local: 'मिट्टी का घड़ा',
              translations: {
                'en': 'Clay Pot',
                'hi': 'मिट्टी का घड़ा',
                'ta': 'மண் பானை',
              },
            ),
          ),
        ),
      ),
    );

    expect(find.text('மண் பானை'), findsOneWidget);
    expect(find.text('Clay Pot'), findsNothing);

    await languageCtrl.setLanguagePreferences(
      mode: LanguageDisplayMode.bilingual,
      primaryCode: 'en',
      secondaryCode: 'ta',
    );
    await tester.pump();

    expect(find.text('Clay Pot'), findsOneWidget);
    expect(find.text('மண் பானை'), findsOneWidget);
  });

  testWidgets('only the new workflow routes are registered', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final languageCtrl = LanguageController(autoLoad: false);
    await languageCtrl.setLanguagePreferences(
      mode: LanguageDisplayMode.single,
      primaryCode: 'en',
    );

    final profileCtrl = SellerProfileController(
      storageService: StorageService(),
      autoLoad: false,
    );
    addTearDown(profileCtrl.dispose);
    await profileCtrl.loadProfile();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: languageCtrl),
          ChangeNotifierProvider.value(value: profileCtrl),
        ],
        child: const BazaarSetuApp(),
      ),
    );
    await tester.pumpAndSettle();

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(
      app.routes?.keys,
      unorderedEquals(['/', '/language-selection', '/seller-profile']),
    );
    expect(find.byTooltip('Help'), findsNothing);
    expect(find.text('Start listing'), findsOneWidget);
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is NavigationDestination && widget.label == 'Products',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Open existing catalogue (legacy)'), findsNothing);
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is NavigationDestination && widget.label == 'Orders',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('About this preview'), findsNothing);
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is NavigationDestination && widget.label == 'Earnings',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('About this preview'), findsNothing);
    await tester.tap(find.byTooltip('Profile'));
    await tester.pumpAndSettle();
    expect(find.text('Artisan Seller Profile'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
