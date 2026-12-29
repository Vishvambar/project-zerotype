import 'dart:convert';
import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'listing_draft.dart';

/// Separate local workspace for the V2 preview; not the legacy published catalogue.
class ListingStore {
  ListingStore({this.namespace = 'device'});
  final String namespace;
  static const prefix = 'bazaarsetu_quick_listing_v2_';
  Future<void> _pending = Future<void>.value();

  String get key => '$prefix$namespace';

  /// Load within the selected device/profile workspace.
  Future<List<ListingDraft>> load() async {
    await _pending;
    final prefs = await SharedPreferences.getInstance();
    return _decode(prefs.getString(key));
  }

  List<ListingDraft> _decode(String? raw) {
    if (raw == null) return [];
    return (jsonDecode(raw) as List<dynamic>)
        .map(
          (row) => ListingDraft.fromJson(Map<String, dynamic>.from(row as Map)),
        )
        .toList();
  }

  /// Serialize writes and take the snapshot before awaiting, preserving edits order.
  Future<void> save(ListingDraft draft) {
    if (draft.demo) return Future<void>.value();
    if (draft.revision == 0 &&
        draft.photos.isEmpty &&
        draft.voicePath == null &&
        draft.artisanDescription.isEmpty &&
        !draft.storyStepCompleted &&
        draft.name.isEmpty &&
        draft.material.isEmpty &&
        draft.size.isEmpty &&
        draft.cost.isEmpty &&
        draft.price.isEmpty &&
        draft.stock.isEmpty) {
      return Future<void>.value();
    }
    final snapshot = ListingDraft.fromJson(draft.toJson());
    if (kIsWeb) snapshot.voicePath = null;
    final next = _pending.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      final drafts = _decode(prefs.getString(key));
      final index = drafts.indexWhere((d) => d.id == snapshot.id);
      if (index < 0) {
        drafts.insert(0, snapshot);
      } else {
        final previous = drafts[index];
        if (previous.revision > snapshot.revision) {
          throw StateError('Stale local draft revision');
        }
        if (previous.revision == snapshot.revision) {
          final a = previous.toJson()..remove('approvedRevision');
          final b = snapshot.toJson()..remove('approvedRevision');
          if (jsonEncode(a) != jsonEncode(b)) {
            throw StateError('Conflicting local draft revision');
          }
          if (previous.approved && !snapshot.approved) {
            throw StateError(
              'Approved local snapshot cannot be silently downgraded',
            );
          }
        }
        drafts[index] = snapshot;
      }
      if (!await prefs.setString(
        key,
        jsonEncode(drafts.map((d) => d.toJson()).toList()),
      )) {
        throw StateError('Local draft save failed');
      }
    });
    // A failed write must not permanently poison later explicit retries.
    _pending = next.catchError((Object _) {});
    return next;
  }

  /// Persist the actual user photo on native devices, and only a review thumbnail on web.
  Future<ListingPhoto> retainPhoto(String draftId, XFile file) async {
    final length = await file.length();
    if (length > 20 * 1024 * 1024) throw StateError('Photo too large');
    final bytes = await file.readAsBytes();
    final info = await compute(_thumbnail, bytes);
    if (info == null) throw StateError('Unreadable photo');
    final id = const Uuid().v4();
    String? original;
    if (!kIsWeb) {
      final directory = await _mediaDirectory(draftId);
      // The original bytes and extension are preserved; never overwrite another draft.
      final extension = file.name.split('.').last.toLowerCase();
      final safeExtension = RegExp(r'^[a-z0-9]{1,8}$').hasMatch(extension)
          ? extension
          : 'image';
      original = '${directory.path}/$id.$safeExtension';
      await file.saveTo(original);
    }
    return ListingPhoto(
      id: id,
      thumbnail: info['thumbnail'] as String,
      originalPath: original,
      small: info['small'] as bool,
    );
  }

  /// Copy a native temporary recording into app-owned storage. Browser clips are session-only.
  Future<String> retainVoice(String draftId, String recordingPath) async {
    if (kIsWeb) return recordingPath;
    final directory = await _mediaDirectory(draftId);
    final path = '${directory.path}/${const Uuid().v4()}.wav';
    await XFile(recordingPath).saveTo(path);
    return path;
  }

  Future<Directory> _mediaDirectory(String draftId) async {
    if (!RegExp(r'^[a-f0-9-]{36}$').hasMatch(draftId)) {
      throw StateError('Invalid local draft ID');
    }
    final root = await getApplicationDocumentsDirectory();
    final directory = Directory('${root.path}/quick-listing/$draftId');
    return directory.create(recursive: true);
  }
}

/// Decode safely, never claim AI inspection, and keep the local thumbnail small.
Map<String, Object>? _thumbnail(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  final small = decoded.width < 400 || decoded.height < 400;
  final longest = decoded.width > decoded.height
      ? decoded.width
      : decoded.height;
  final preview = longest > 400
      ? img.copyResize(
          decoded,
          width: decoded.width >= decoded.height ? 400 : null,
          height: decoded.height > decoded.width ? 400 : null,
        )
      : decoded;
  return {
    'thumbnail': base64Encode(img.encodeJpg(preview, quality: 65)),
    'small': small,
  };
}
