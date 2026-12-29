import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'queued local edits are saved in order and keep same identifier',
    () async {
      final store = ListingStore(namespace: 'one');
      final draft = ListingDraft()..name = 'Original';
      final first = store.save(draft);
      draft.name = 'Corrected';
      draft.changed();
      final second = store.save(draft);
      await Future.wait([first, second]);
      final restored = await ListingStore(namespace: 'one').load();
      expect(restored.single.name, 'Corrected');
      expect(restored.single.id, draft.id);
      expect(restored.single.revision, 1);
    },
  );

  test('different local namespaces are not mixed', () async {
    await ListingStore(namespace: 'one').save(ListingDraft()..name = 'One');
    await ListingStore(namespace: 'two').save(ListingDraft()..name = 'Two');
    expect((await ListingStore(namespace: 'one').load()).single.name, 'One');
    expect((await ListingStore(namespace: 'two').load()).single.name, 'Two');
  });

  test('sample is never persisted', () async {
    final store = ListingStore();
    await store.save(ListingDraft(demo: true)..name = 'Example');
    expect(await store.load(), isEmpty);
  });

  test('stale revision cannot overwrite a newer local draft', () async {
    final store = ListingStore();
    final draft = ListingDraft()..name = 'Old';
    await store.save(draft);
    final stale = ListingDraft.fromJson(draft.toJson());
    draft.changed();
    draft.name = 'New';
    await store.save(draft);
    await expectLater(store.save(stale), throwsStateError);
    expect((await store.load()).single.name, 'New');
  });

  test('batch saves do not duplicate or mix records', () async {
    final store = ListingStore();
    final drafts = List.generate(20, (i) => ListingDraft()..name = 'Item $i');
    await Future.wait(drafts.map(store.save));
    await store.save(drafts.first);
    final restored = await store.load();
    expect(restored.length, 20);
    expect(restored.map((d) => d.name).toSet().length, 20);
  });

  test(
    'story-only local draft retains original script and source reference',
    () async {
      final store = ListingStore();
      final draft = ListingDraft()
        ..artisanDescription = 'माझ्या गावातील माती'
        ..voicePath = '/local/voice.wav'
        ..storyStepCompleted = true;
      await store.save(draft);
      final restored = (await store.load()).single;
      expect(restored.artisanDescription, draft.artisanDescription);
      expect(restored.voicePath, draft.voicePath);
      expect(restored.storyStepCompleted, isTrue);
    },
  );
}
