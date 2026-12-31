import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';
import 'package:project_zerotype/views/quick_listing/listing_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'recover pending first photo into the identical draft and only once',
    () async {
      final temp = await Directory.systemTemp.createTemp('camera-recovery-');
      addTearDown(() => temp.delete(recursive: true));
      final store = ListingStore(namespace: 'one', mediaRoot: () async => temp);
      final original = ListingDraft();
      await store.beginPhotoPick(original);
      expect(await ListingStore(namespace: 'two').pendingPhotoDraft(), isNull);
      final afterRestart = ListingStore(
        namespace: 'one',
        mediaRoot: () async => temp,
      );
      final recovered = (await afterRestart.pendingPhotoDraft())!;
      expect(recovered.id, original.id);
      expect(recovered.revision, original.revision);

      final bytes = Uint8List.fromList(
        img.encodeJpg(img.Image(width: 1600, height: 1200)),
      );
      // Some camera applications return an unexpected filename or extension.
      await afterRestart.finishPhotoPick(
        recovered,
        XFile.fromData(bytes, name: 'camera.tmp'),
      );
      final saved = (await afterRestart.load()).single;
      expect(saved.id, original.id);
      expect(saved.photos.length, 1);
      final photo = saved.photos.single;
      expect(photo.originalPath, endsWith('.jpg'));
      expect(
        await File(photo.originalPath!).readAsBytes(),
        orderedEquals(bytes),
      );
      final thumbnail = img.decodePng(photo.bytes)!;
      expect(thumbnail.width, 400);
      expect(thumbnail.height, 300);
      expect(await afterRestart.pendingPhotoDraft(), isNull);
    },
  );

  test(
    'approved prepared photo is bounded and persists with the exact receipt',
    () async {
      final store = ListingStore();
      final preview = await store.approvedStudioThumbnail(
        Uint8List.fromList(img.encodeJpg(img.Image(width: 1600, height: 1200))),
      );
      final thumbnail = img.decodePng(base64Decode(preview))!;
      expect(thumbnail.width, 400);
      expect(thumbnail.height, 300);
      final draft = ListingDraft()
        ..name = 'Approved product'
        ..connectedSessionId = 'test-session'
        ..connectedReceipt = {'session_revision': 2}
        ..approvedStudioThumbnail = preview
        ..approvedRevision = 0;
      await store.save(draft);
      final restored = (await store.load()).single;
      expect(restored.approved, isTrue);
      expect(restored.connectedReceipt, draft.connectedReceipt);
      expect(restored.approvedStudioThumbnail, preview);
      restored.changed();
      expect(restored.approvedStudioThumbnail, isNull);
      expect(restored.approved, isFalse);
    },
  );

  test('newer revision prevents accidental duplicate recovery', () async {
    final store = ListingStore();
    final draft = ListingDraft();
    await store.beginPhotoPick(draft);
    draft.photos.add(
      const ListingPhoto(id: 'already-saved', thumbnail: 'AA=='),
    );
    draft.changed();
    await store.save(
      draft,
    ); // simulate crash between durable save and journal cleanup
    expect(await store.pendingPhotoDraft(), isNull);
    expect((await store.load()).single.photos.length, 1);
  });

  test(
    'canceling first capture clears journal without creating empty draft',
    () async {
      final store = ListingStore();
      final draft = ListingDraft();
      await store.beginPhotoPick(draft);
      await store.clearPhotoPick(draft.id);
      expect(await store.pendingPhotoDraft(), isNull);
      expect(await store.load(), isEmpty);
    },
  );

  test('invalid camera bytes cannot be silently renamed to JPEG', () async {
    final store = ListingStore();
    final draft = ListingDraft();
    await expectLater(
      store.retainPhoto(
        draft.id,
        XFile.fromData(Uint8List.fromList([1, 2, 3]), name: 'fake.jpg'),
      ),
      throwsFormatException,
    );
  });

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

  test('merchant discard is account-scoped, rejects stale saves and preserves other media', () async {
    final temp = await Directory.systemTemp.createTemp('merchant-discard-');
    addTearDown(() => temp.delete(recursive: true));
    const namespaceA = 'merchant_11111111-1111-4111-8111-111111111111';
    const namespaceB = 'merchant_22222222-2222-4222-8222-222222222222';
    final a = ListingStore(namespace: namespaceA, mediaRoot: () async => temp);
    final b = ListingStore(namespace: namespaceB, mediaRoot: () async => temp);
    final draftA = ListingDraft()..name = 'A';
    final draftB = ListingDraft(id: draftA.id)..name = 'B';
    final image = Uint8List.fromList(
      img.encodeJpg(img.Image(width: 80, height: 80)),
    );
    await a.finishPhotoPick(draftA, XFile.fromData(image, name: 'a.jpg'));
    await b.finishPhotoPick(draftB, XFile.fromData(image, name: 'b.jpg'));
    expect(draftA.photos.single.originalPath, contains('/$namespaceA/'));
    expect(draftB.photos.single.originalPath, contains('/$namespaceB/'));
    await a.beginPhotoPick(draftA);
    final stale = ListingDraft.fromJson(draftA.toJson());
    await expectLater(
      a.discardLocalDraft(draftA.id, draftA.revision - 1),
      throwsStateError,
    );
    expect(await a.discardLocalDraft(draftA.id, draftA.revision), true);
    final restarted = ListingStore(
      namespace: namespaceA,
      mediaRoot: () async => temp,
    );
    expect(await restarted.load(), isEmpty);
    expect(await restarted.pendingPhotoDraft(), isNull);
    expect(await File(draftA.photos.single.originalPath!).exists(), false);
    expect(await File(draftB.photos.single.originalPath!).exists(), true);
    expect((await b.load()).single.name, 'B');
    await expectLater(restarted.save(stale), throwsStateError);
    await expectLater(
      restarted.retainPhoto(draftA.id, XFile.fromData(image)),
      throwsStateError,
    );
  });

  test(
    'discard refuses connected drafts and never deletes arbitrary saved paths',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'merchant-discard-legacy-',
      );
      addTearDown(() => temp.delete(recursive: true));
      final store = ListingStore(
        namespace: 'merchant_11111111-1111-4111-8111-111111111111',
        mediaRoot: () async => temp,
      );
      final connected = ListingDraft()
        ..name = 'Sent'
        ..connectedSessionId = 'session';
      await store.save(connected);
      await expectLater(
        store.discardLocalDraft(connected.id, connected.revision),
        throwsStateError,
      );
      final outside = File('${temp.path}/legacy-original.jpg');
      await outside.writeAsBytes([1, 2, 3]);
      final draft = ListingDraft()..name = 'Legacy';
      draft.photos.add(
        ListingPhoto(id: 'old', thumbnail: 'AA==', originalPath: outside.path),
      );
      draft.changed();
      await store.save(draft);
      expect(await store.discardLocalDraft(draft.id, draft.revision), false);
      expect(await outside.exists(), true);
      expect((await store.load()).single.id, connected.id);
    },
  );

  test('discard refuses symlinked media directory', () async {
    final temp = await Directory.systemTemp.createTemp(
      'merchant-discard-link-',
    );
    addTearDown(() => temp.delete(recursive: true));
    const namespace = 'merchant_11111111-1111-4111-8111-111111111111';
    final store = ListingStore(
      namespace: namespace,
      mediaRoot: () async => temp,
    );
    final draft = ListingDraft()..name = 'Draft';
    await store.save(draft);
    final outside = await Directory('${temp.path}/outside').create();
    final marker = File('${outside.path}/keep');
    await marker.writeAsString('preserve');
    await Directory('${temp.path}/quick-listing/$namespace')
        .create(recursive: true);
    await Link('${temp.path}/quick-listing/$namespace/${draft.id}')
        .create(outside.path);
    await expectLater(
      store.discardLocalDraft(draft.id, draft.revision),
      throwsStateError,
    );
    expect(await marker.readAsString(), 'preserve');
    expect((await store.load()).single.id, draft.id);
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
