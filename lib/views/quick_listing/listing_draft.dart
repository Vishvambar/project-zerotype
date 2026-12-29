import 'dart:convert';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

/// Local-only draft. Missing values stay missing; no model or market data is invented.
class ListingDraft {
  ListingDraft({String? id, this.demo = false}) : id = id ?? const Uuid().v4();

  final String id;
  final bool demo;
  final List<ListingPhoto> photos = [];
  String? voicePath;
  // Original seller wording. Never synthesized or inferred from the photo.
  String artisanDescription = '';
  bool storyStepCompleted = false;
  // A connected session has a separate immutable input revision on the server.
  String? connectedSessionId;
  Map<String, dynamic>? connectedReceipt;
  // A bounded copy of the prepared image actually checked before approval.
  String? approvedStudioThumbnail;
  String name = '';
  String material = '';
  // Candidate values are provided only by a future service or an explicitly labelled demo.
  final List<String> materialCandidates = [];
  String size = '';
  String price = '';
  String cost = '';
  String stock = '';
  int revision = 0;
  int? approvedRevision;

  bool get approved => approvedRevision == revision;

  /// Convert a seller-entered rupee amount to exact integer paise.
  static int? paise(String input) {
    final value = normalizeDigits(input).trim();
    if (!RegExp(r'^\d{1,8}(\.\d{1,2})?$').hasMatch(value)) return null;
    final parts = value.split('.');
    final whole = int.parse(parts.first);
    final fractional = parts.length == 2
        ? int.parse(parts.last.padRight(2, '0'))
        : 0;
    return whole * 100 + fractional;
  }

  /// Accept both ASCII and Devanagari digits for local number entry.
  static String normalizeDigits(String input) {
    const devanagari = '०१२३४५६७८९';
    var result = input;
    for (var i = 0; i < 10; i++) {
      result = result.replaceAll(devanagari[i], '$i');
    }
    return result;
  }

  int? get stockCount {
    final value = normalizeDigits(stock).trim();
    return RegExp(r'^\d{1,6}$').hasMatch(value) ? int.tryParse(value) : null;
  }

  /// Every user edit invalidates a previously approved snapshot.
  void changed() {
    revision++;
    approvedRevision = null;
    connectedReceipt = null;
    approvedStudioThumbnail = null;
  }

  /// Return only factual, actionable blockers; optional fields never prevent saving.
  List<ListingIssue> get issues {
    final result = <ListingIssue>[];
    if (photos.isEmpty && !demo) result.add(ListingIssue.photo);
    if (name.trim().isEmpty) result.add(ListingIssue.name);
    if (materialCandidates.isNotEmpty) {
      result.add(ListingIssue.materialConflict);
    }
    final p = paise(price);
    final c = paise(cost);
    if (p == null || p <= 0) result.add(ListingIssue.price);
    if (cost.trim().isNotEmpty && c == null) result.add(ListingIssue.cost);
    if (p != null && c != null && p < c) result.add(ListingIssue.belowCost);
    if (stockCount == null) {
      result.add(ListingIssue.stock);
    } else if (stockCount == 0) {
      result.add(ListingIssue.zeroStock);
    }
    return result;
  }

  /// Lock the exact reviewed revision; never imply external publication.
  bool approve(int expectedRevision) {
    if (connectedSessionId != null ||
        expectedRevision != revision ||
        issues.isNotEmpty) {
      return false;
    }
    approvedRevision = revision;
    return true;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'demo': demo,
    'photos': photos.map((p) => p.toJson()).toList(),
    'voicePath': voicePath,
    'artisanDescription': artisanDescription,
    'storyStepCompleted': storyStepCompleted,
    'connectedSessionId': connectedSessionId,
    'connectedReceipt': connectedReceipt,
    'approvedStudioThumbnail': approvedStudioThumbnail,
    'name': name,
    'material': material,
    'size': size,
    'materialCandidates': List<String>.from(materialCandidates),
    'price': price,
    'cost': cost,
    'stock': stock,
    'revision': revision,
    'approvedRevision': approvedRevision,
  };

  /// Restore the same ID and version; never convert a pending draft into an approval.
  factory ListingDraft.fromJson(Map<String, dynamic> json) {
    final draft = ListingDraft(
      id: json['id'] as String,
      demo: json['demo'] == true,
    );
    draft.photos.addAll(
      (json['photos'] as List<dynamic>? ?? []).map(
        (p) => ListingPhoto.fromJson(Map<String, dynamic>.from(p as Map)),
      ),
    );
    draft.voicePath = json['voicePath'] as String?;
    draft.artisanDescription = json['artisanDescription'] as String? ?? '';
    draft.storyStepCompleted = json['storyStepCompleted'] == true;
    draft.connectedSessionId = json['connectedSessionId'] as String?;
    if (json['connectedReceipt'] is Map) {
      draft.connectedReceipt = Map<String, dynamic>.from(
        json['connectedReceipt'] as Map,
      );
    }
    draft.approvedStudioThumbnail = json['approvedStudioThumbnail'] as String?;
    draft.name = json['name'] as String? ?? '';
    draft.material = json['material'] as String? ?? '';
    draft.materialCandidates.addAll(
      (json['materialCandidates'] as List<dynamic>? ?? []).cast<String>(),
    );
    draft.size = json['size'] as String? ?? '';
    draft.price = json['price'] as String? ?? '';
    draft.cost = json['cost'] as String? ?? '';
    draft.stock = json['stock'] as String? ?? '';
    draft.revision = json['revision'] as int? ?? 0;
    draft.approvedRevision = json['approvedRevision'] as int?;
    return draft;
  }
}

enum ListingIssue {
  photo,
  name,
  materialConflict,
  price,
  cost,
  belowCost,
  stock,
  zeroStock,
}

/// Original media stays local; a bounded thumbnail is persisted for review.
class ListingPhoto {
  const ListingPhoto({
    required this.id,
    required this.thumbnail,
    this.originalPath,
    this.small = false,
  });
  final String id;
  final String thumbnail;
  final String? originalPath;
  final bool small;

  Uint8List get bytes => base64Decode(thumbnail);
  Map<String, dynamic> toJson() => {
    'id': id,
    'thumbnail': thumbnail,
    'originalPath': originalPath,
    'small': small,
  };
  factory ListingPhoto.fromJson(Map<String, dynamic> json) => ListingPhoto(
    id: json['id'] as String,
    thumbnail: json['thumbnail'] as String,
    originalPath: json['originalPath'] as String?,
    small: json['small'] == true,
  );
}
