import 'package:flutter_test/flutter_test.dart';
import 'package:project_zerotype/views/quick_listing/listing_draft.dart';

ListingDraft completeDraft() => ListingDraft()
  ..photos.add(const ListingPhoto(id: 'photo-a', thumbnail: 'AA=='))
  ..name = 'Clay pot'
  ..material = 'Clay'
  ..price = '450.50'
  ..cost = '340'
  ..stock = '5';

void main() {
  test('exact money and Devanagari input, no negative or NaN values', () {
    expect(ListingDraft.paise('450.50'), 45050);
    expect(ListingDraft.paise('३४०.५'), 34050);
    expect(ListingDraft.paise('-1'), isNull);
    expect(ListingDraft.paise('NaN'), isNull);
    expect(ListingDraft.paise('1.001'), isNull);
  });

  test('brand new real draft has no fabricated facts', () {
    final draft = ListingDraft();
    expect(draft.name, isEmpty);
    expect(draft.price, isEmpty);
    expect(draft.stock, isEmpty);
    expect(
      draft.issues,
      containsAll([
        ListingIssue.photo,
        ListingIssue.name,
        ListingIssue.price,
        ListingIssue.stock,
      ]),
    );
  });

  test('valid draft approval is bound to the reviewed revision', () {
    final draft = completeDraft();
    expect(draft.issues, isEmpty);
    expect(draft.approve(draft.revision), isTrue);
    expect(draft.approved, isTrue);
    draft.price = '460';
    draft.changed();
    expect(draft.approved, isFalse);
    expect(draft.approve(0), isFalse);
    expect(draft.approve(draft.revision), isTrue);
  });

  test(
    'below cost and zero stock block local approval, not draft serialization',
    () {
      final draft = completeDraft()
        ..price = '200'
        ..stock = '0';
      expect(
        draft.issues,
        containsAll([ListingIssue.belowCost, ListingIssue.zeroStock]),
      );
      expect(draft.approve(draft.revision), isFalse);
      final restored = ListingDraft.fromJson(draft.toJson());
      expect(restored.id, draft.id);
      expect(restored.stock, '0');
      expect(restored.approved, isFalse);
    },
  );

  test('unknown material, size and cost are optional, no assumption made', () {
    final draft = completeDraft()
      ..material = ''
      ..size = ''
      ..cost = '';
    expect(draft.issues, isEmpty);
    expect(draft.approve(draft.revision), isTrue);
  });

  test('twenty products have independent IDs and values', () {
    final drafts = List.generate(20, (i) => ListingDraft()..name = 'Item $i');
    expect(drafts.map((d) => d.id).toSet().length, 20);
    expect(drafts[19].name, 'Item 19');
    expect(drafts[0].name, 'Item 0');
  });

  test('uncertain material remains unresolved until the seller answers', () {
    final draft = completeDraft();
    draft.materialCandidates.addAll(['Clay', 'Plaster']);
    expect(draft.issues, contains(ListingIssue.materialConflict));
    expect(draft.approve(draft.revision), isFalse);
    draft.material = 'Clay';
    draft.materialCandidates.clear();
    draft.changed();
    expect(draft.approve(draft.revision), isTrue);
  });

  test('older drafts load without fabricating any story', () {
    final old = completeDraft().toJson()
      ..remove('artisanDescription')
      ..remove('storyStepCompleted');
    final restored = ListingDraft.fromJson(old);
    expect(restored.artisanDescription, isEmpty);
    expect(restored.storyStepCompleted, isFalse);
  });

  test('story is optional and changes invalidate local approval', () {
    final draft = completeDraft();
    expect(draft.approve(draft.revision), isTrue);
    draft.artisanDescription = 'Original artisan wording';
    draft.changed();
    expect(draft.approved, isFalse);
    expect(draft.issues, isEmpty);
    expect(
      ListingDraft.fromJson(draft.toJson()).artisanDescription,
      'Original artisan wording',
    );
    expect(draft.approve(draft.revision), isTrue);
  });
}
