import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:project_zerotype/controllers/language_controller.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_home.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_screen.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _thumbnail =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=';

class _FakeCaptureStore extends ListingStore {
  int imports = 0;
  @override
  Future<ListingPhoto> retainPhoto(String draftId, XFile file) async {
    imports++;
    return const ListingPhoto(
      id: 'returned-camera-photo',
      thumbnail: _thumbnail,
    );
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('successful camera result appears and is durably saved', (
    tester,
  ) async {
    final store = _FakeCaptureStore();
    final draft = ListingDraft();
    await tester.pumpWidget(
      MaterialApp(
        home: QuickListingScreen(
          draft: draft,
          store: store,
          copy: const QuickCopy('en'),
          pickPhoto: (source) async {
            expect(source, ImageSource.camera);
            expect((await store.pendingPhotoDraft())!.id, draft.id);
            return XFile('/camera/cache/photo.jpg');
          },
        ),
      ),
    );
    final camera = find.text('Take photo');
    await Scrollable.ensureVisible(tester.element(camera), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(camera);
    await tester.pumpAndSettle();
    expect(draft.photos.single.id, 'returned-camera-photo');
    expect((await store.load()).single.id, draft.id);
    expect(await store.pendingPhotoDraft(), isNull);
    expect(store.imports, 1);
    expect(find.text('1/3 photos • originals stay local'), findsOneWidget);
  });

  testWidgets(
    'camera cancellation shows an actionable message, no draft or photo invented',
    (tester) async {
      final store = _FakeCaptureStore();
      final draft = ListingDraft();
      await tester.pumpWidget(
        MaterialApp(
          home: QuickListingScreen(
            draft: draft,
            store: store,
            copy: const QuickCopy('en'),
            pickPhoto: (_) async => null,
          ),
        ),
      );
      final camera = find.text('Take photo');
      await Scrollable.ensureVisible(tester.element(camera), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(camera);
      await tester.pumpAndSettle();
      expect(
        find.text('No photo was returned. Try again or choose from Gallery.'),
        findsOneWidget,
      );
      expect(draft.photos, isEmpty);
      expect(await store.pendingPhotoDraft(), isNull);
      expect(store.imports, 0);
    },
  );

  testWidgets(
    'Android activity restart recovers photo directly to capture screen',
    (tester) async {
      final store = _FakeCaptureStore();
      final draft = ListingDraft();
      await store.beginPhotoPick(draft);
      final language = LanguageController(autoLoad: false);
      addTearDown(language.dispose);
      await language.setLanguagePreferences(
        mode: LanguageDisplayMode.single,
        primaryCode: 'en',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: language,
          child: MaterialApp(
            home: QuickListingHome(
              store: store,
              retrieveLostPhoto: () async =>
                  LostDataResponse(files: [XFile('/camera/cache/photo.jpg')]),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Show your product'), findsOneWidget);
      final screen = tester.widget<QuickListingScreen>(
        find.byType(QuickListingScreen),
      );
      expect(screen.draft.id, draft.id);
      expect(screen.draft.photos.single.id, 'returned-camera-photo');
      expect(store.imports, 1);
      expect(await store.pendingPhotoDraft(), isNull);
    },
  );
}
