import 'package:flutter/material.dart';
import 'package:project_zerotype/services/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_copy.dart';
import 'package:project_zerotype/views/quick_listing/quick_listing_screen.dart';

ListingDraft storyDraft() => ListingDraft()
  ..photos.add(
    const ListingPhoto(
      id: 'fixture-photo',
      thumbnail: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=',
    ),
  )
  ..name = 'Clay pot'
  ..price = '300'
  ..stock = '4';

class _TestAudio extends AudioService {
  int recordings = 0;
  String? played;
  bool fail = false;

  @override
  Future<Stream<double>> startRecording() async {
    if (fail) throw StateError('Microphone denied');
    recordings++;
    return const Stream<double>.empty();
  }

  @override
  Future<String?> stopRecording() async => '/recording-$recordings.wav';

  @override
  Future<void> playFile(String path) async {
    played = path;
  }
}

class _TestStore extends ListingStore {
  @override
  Future<String> retainVoice(String draftId, String recordingPath) async =>
      recordingPath;
}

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
      await tester.tap(find.text('Tell your story'));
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
    expect(find.text('Tell us about your product'), findsOneWidget);
    await tester.tap(find.text('Skip for now'));
    await tester.pumpAndSettle();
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
        ..storyStepCompleted = true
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

  testWidgets('artisan text is editable, approved and retained verbatim', (
    tester,
  ) async {
    final draft = storyDraft();
    final store = ListingStore();
    await tester.pumpWidget(
      MaterialApp(
        home: QuickListingScreen(
          draft: draft,
          store: store,
          copy: const QuickCopy('en'),
        ),
      ),
    );
    expect(find.text('Tell us about your product'), findsOneWidget);
    final field = find.byKey(const ValueKey('artisan-description'));
    await tester.scrollUntilVisible(
      field,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.enterText(field, 'हाताने बनवलेले मातीचे भांडे');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Review details'));
    await tester.pumpAndSettle();
    expect(find.text('Your own description'), findsOneWidget);
    expect(find.text('हाताने बनवलेले मातीचे भांडे'), findsOneWidget);
    await tester.ensureVisible(find.text('Edit my story'));
    await tester.tap(find.text('Edit my story'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      field,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(
      tester.widget<TextField>(field).controller!.text,
      'हाताने बनवलेले मातीचे भांडे',
    );
    await tester.enterText(field, 'हाताने बनवलेले भांडे, स्थानिक माती');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Review details'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('See final product'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Your own description'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('हाताने बनवलेले भांडे, स्थानिक माती'), findsOneWidget);
    await tester.tap(find.text('Approve & save locally'));
    await tester.pumpAndSettle();
    final saved = (await store.load()).single;
    expect(saved.approved, isTrue);
    expect(saved.artisanDescription, 'हाताने बनवलेले भांडे, स्थानिक माती');
    expect(saved.storyStepCompleted, isTrue);
    expect(saved.voicePath, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'voice recording can be replayed, replaced and removed without inventing text',
    (tester) async {
      final draft = storyDraft();
      final audio = _TestAudio();
      final store = _TestStore();
      await tester.pumpWidget(
        MaterialApp(
          home: QuickListingScreen(
            draft: draft,
            store: store,
            copy: const QuickCopy('en'),
            audio: audio,
          ),
        ),
      );
      final record = find.byKey(const ValueKey('story-record'));
      await Scrollable.ensureVisible(tester.element(record), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.tap(record);
      await tester.pumpAndSettle();
      expect(find.text('Stop recording'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Skip for now'),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(record);
      await tester.pumpAndSettle();
      expect(draft.voicePath, '/recording-1.wav');
      final play = find.text('Listen to my recording');
      await Scrollable.ensureVisible(tester.element(play), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.tap(play);
      await tester.pumpAndSettle();
      expect(audio.played, draft.voicePath);
      await Scrollable.ensureVisible(tester.element(record), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.tap(record);
      await tester.pumpAndSettle();
      await Scrollable.ensureVisible(tester.element(record), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.tap(record);
      await tester.pumpAndSettle();
      expect(draft.voicePath, '/recording-2.wav');
      // A failed replacement must not destroy the earlier source.
      audio.fail = true;
      await Scrollable.ensureVisible(tester.element(record), alignment: 0.4);
      await tester.pumpAndSettle();
      await tester.tap(record);
      await tester.pumpAndSettle();
      expect(draft.voicePath, '/recording-2.wav');
      expect(draft.artisanDescription, isEmpty);
      final remove = find.text('Remove recording');
      await tester.scrollUntilVisible(
        remove,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(draft.voicePath, isNull);
      await tester.tap(find.text('Skip for now'));
      await tester.pumpAndSettle();
      expect(find.text('No description added.'), findsOneWidget);
      final restored = (await store.load()).single;
      expect(restored.storyStepCompleted, isTrue);
      expect(restored.voicePath, isNull);
      expect(restored.artisanDescription, isEmpty);
      expect(restored.approved, isFalse);
    },
  );

  testWidgets('Marathi story fits narrow screen and can be skipped', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final draft = storyDraft();
    await tester.pumpWidget(
      MaterialApp(
        home: QuickListingScreen(
          draft: draft,
          store: ListingStore(),
          copy: const QuickCopy('mr'),
        ),
      ),
    );
    expect(find.text('तुमच्या उत्पादनाबद्दल सांगा'), findsOneWidget);
    // The voice-first primary action must be reachable without scrolling.
    final record = tester.getRect(find.byKey(const ValueKey('story-record')));
    final skip = tester.getRect(find.text('आत्ता वगळा'));
    expect(record.bottom, lessThan(skip.top));
    await tester.tap(find.text('आत्ता वगळा'));
    await tester.pumpAndSettle();
    expect(find.text('माहिती तपासा'), findsOneWidget);
    expect(draft.storyStepCompleted, isTrue);
    expect(tester.takeException(), isNull);
  });
}
