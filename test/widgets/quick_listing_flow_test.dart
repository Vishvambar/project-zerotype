import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_screen.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets(
    'real creation begins with capture and no photo blocks continuation',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: QuickListingScreen(
            draft: ListingDraft(),
            store: ListingStore(),
            copy: const QuickCopy('en'),
          ),
        ),
      );
      expect(find.text('Show your product'), findsOneWidget);
      await tester.tap(find.text('Review details'));
      await tester.pump();
      expect(find.text('Add a photo of this product.'), findsOneWidget);
    },
  );

  testWidgets('sample review has explicit confirmation and never persists', (
    tester,
  ) async {
    final store = ListingStore();
    final draft = ListingDraft(demo: true)
      ..name = 'Example'
      ..price = '80'
      ..cost = '50'
      ..stock = '5';
    await tester.pumpWidget(
      MaterialApp(
        home: QuickListingScreen(
          draft: draft,
          store: store,
          copy: const QuickCopy('en'),
        ),
      ),
    );
    expect(find.text('Check the details'), findsOneWidget);
    await tester.tap(find.text('See final product'));
    await tester.pumpAndSettle();
    expect(find.text('One last check'), findsOneWidget);
    await tester.tap(find.text('Approve & save locally'));
    await tester.pumpAndSettle();
    expect(find.text('Sample complete'), findsOneWidget);
    expect(await store.load(), isEmpty);
  });

  testWidgets(
    'real local review requires approval and persists the actual product',
    (tester) async {
      final store = ListingStore();
      final draft = ListingDraft()
        ..photos.add(
          const ListingPhoto(
            id: 'fixture-photo',
            thumbnail: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=',
          ),
        )
        ..name = 'My clay pot'
        ..price = '450'
        ..cost = '340'
        ..stock = '5';
      await tester.pumpWidget(
        MaterialApp(
          home: QuickListingScreen(
            draft: draft,
            store: store,
            copy: const QuickCopy('en'),
          ),
        ),
      );
      await tester.tap(find.text('See final product'));
      await tester.pumpAndSettle();
      expect(draft.approved, isFalse);
      await tester.tap(find.text('Approve & save locally'));
      await tester.pumpAndSettle();
      expect(find.text('Saved on this device'), findsOneWidget);
      final restored = (await store.load()).single;
      expect(restored.approved, isTrue);
      expect(restored.id, draft.id);
      expect(restored.price, '450');
    },
  );

  testWidgets('capture fits a narrow Marathi phone layout', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: QuickListingScreen(
          draft: ListingDraft(),
          store: ListingStore(),
          copy: const QuickCopy('mr'),
        ),
      ),
    );
    expect(find.text('तुमचे उत्पादन दाखवा'), findsOneWidget);
    expect(find.text('फोटो घ्या'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
