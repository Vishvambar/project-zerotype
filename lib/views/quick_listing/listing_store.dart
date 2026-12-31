import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'listing_draft.dart';

/// Separate local workspace for the V2 preview; not the legacy published catalogue.
class ListingStore {
  ListingStore({this.namespace = 'device', this.mediaRoot});
  final String namespace;
  final Future<Directory> Function()? mediaRoot;
  static const _pendingPhotoKey = 'bazaarsetu_pending_photo_pick_v1';
  static const prefix = 'bazaarsetu_quick_listing_v2_';
  // Separate store instances in the same isolate share serialized namespace
  // writes, so a stale screen cannot recreate a discarded draft.
  static final _writes = <String, Future<void>>{};
  Future<void> _localPending = Future<void>.value();
  Future<void> get _pending =>
      _merchant ? (_writes[key] ?? Future<void>.value()) : _localPending;

  void _trackWrite(Future<void> next) {
    final tracked = next.catchError((Object _) {});
    if (!_merchant) {
      _localPending = tracked;
      return;
    }
    _writes[key] = tracked;
    unawaited(
      tracked.then((_) {
        if (identical(_writes[key], tracked)) _writes.remove(key);
      }),
    );
  }

  String get key => '$prefix$namespace';
  String get _discardKey => '${key}_discarded';
  bool get _merchant => RegExp(r'^merchant_[0-9a-f-]{36}$').hasMatch(namespace);

  Set<String> _discarded(SharedPreferences prefs) =>
      (prefs.getStringList(_discardKey) ?? []).toSet();

  Future<void> _checkNotDiscarded(String id) async {
    final prefs = await SharedPreferences.getInstance();
    if (_discarded(prefs).contains(id)) {
      throw StateError('Draft was discarded');
    }
  }

  /// Load within the selected device/profile workspace.
  Future<List<ListingDraft>> load() async {
    await _pending;
    final prefs = await SharedPreferences.getInstance();
    final discarded = _discarded(prefs);
    return _decode(prefs.getString(key))
        .where((d) => !discarded.contains(d.id))
        .toList();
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
      final discarded = _discarded(prefs);
      if (discarded.contains(snapshot.id)) {
        throw StateError('Draft was discarded');
      }
      final drafts = _decode(prefs.getString(key))
          .where((d) => !discarded.contains(d.id))
          .toList();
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
    _trackWrite(next);
    return next;
  }

  /// Android may destroy MainActivity while the external camera is running.
  /// Journal the exact draft/revision before launching it.
  Future<void> beginPhotoPick(ListingDraft draft) async {
    if (draft.demo || draft.photos.length >= 3) {
      throw StateError('Cannot add photos to this draft.');
    }
    await save(draft);
    final prefs = await SharedPreferences.getInstance();
    final saved = await prefs.setString(
      _pendingPhotoKey,
      jsonEncode({
        'namespace': namespace,
        'draftId': draft.id,
        'revision': draft.revision,
      }),
    );
    if (!saved) throw StateError('Could not preserve the capture draft.');
  }

  Future<void> clearPhotoPick(String draftId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingPhotoKey);
    if (raw == null) return;
    final marker = jsonDecode(raw) as Map;
    if (marker['namespace'] == namespace && marker['draftId'] == draftId) {
      await prefs.remove(_pendingPhotoKey);
    }
  }

  /// A new activity can recover only the matching local draft, not another
  /// profile or a newer revision that may already have imported the image.
  Future<ListingDraft?> pendingPhotoDraft() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingPhotoKey);
    if (raw == null) return null;
    final marker = jsonDecode(raw) as Map;
    if (marker['namespace'] != namespace) return null;
    final id = marker['draftId'] as String;
    if (_discarded(prefs).contains(id)) {
      await clearPhotoPick(id);
      return null;
    }
    final revision = marker['revision'] as int;
    final drafts = await load();
    final matches = drafts.where((d) => d.id == id);
    final draft = matches.isEmpty ? ListingDraft(id: id) : matches.single;
    if (draft.revision != revision ||
        draft.approved ||
        draft.photos.length >= 3) {
      await clearPhotoPick(id);
      return null;
    }
    return draft;
  }

  /// Copy the original before making a durable draft revision. Used by both
  /// normal capture and Android's lost-data restoration.
  Future<void> finishPhotoPick(ListingDraft draft, XFile file) async {
    if (draft.demo || draft.photos.length >= 3) {
      throw StateError('Photo limit reached');
    }
    final photo = await retainPhoto(draft.id, file);
    draft.photos.add(photo);
    draft.connectedSessionId = null;
    draft.storyStepCompleted = false;
    draft.changed();
    await save(draft);
    await clearPhotoPick(draft.id);
  }

  /// Cache only a bounded prepared preview, without modifying source photos.
  Future<String> approvedStudioThumbnail(Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > 20 * 1024 * 1024) {
      throw const FormatException('Invalid prepared preview size');
    }
    return (await _thumbnail(bytes))['thumbnail'] as String;
  }

  /// Persist the actual user photo on native devices, and only a review thumbnail on web.
  Future<ListingPhoto> retainPhoto(String draftId, XFile file) async {
    await _checkNotDiscarded(draftId);
    final length = await file.length();
    if (length <= 0) throw const FormatException('Empty photo');
    if (length > 20 * 1024 * 1024) {
      throw const FormatException('Photo exceeds 20 MB');
    }
    final bytes = await file.readAsBytes();
    final extension = _photoExtension(bytes);
    final info = await _thumbnail(bytes);
    final id = const Uuid().v4();
    String? original;
    if (!kIsWeb) {
      final directory = await _mediaDirectory(draftId);
      // Use file content to identify JPEG/PNG/WebP even when a camera
      // provider returns a filename with no useful extension.
      original = '${directory.path}/$id.$extension';
      await file.saveTo(original);
      try {
        await _checkNotDiscarded(draftId);
      } catch (_) {
        // Only the newly generated file in this app-owned scoped directory.
        if (await File(original).exists()) await File(original).delete();
        rethrow;
      }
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
    await _checkNotDiscarded(draftId);
    if (kIsWeb) return recordingPath;
    final directory = await _mediaDirectory(draftId);
    final path = '${directory.path}/${const Uuid().v4()}.wav';
    await XFile(recordingPath).saveTo(path);
    try {
      await _checkNotDiscarded(draftId);
    } catch (_) {
      if (await File(path).exists()) await File(path).delete();
      rethrow;
    }
    return path;
  }

  /// Remove only an unapproved merchant draft's local record and newly
  /// account-scoped app copies. No private-AI/server/partner deletion is implied.
  /// A durable tombstone is written first to fence stale saves/camera callbacks.
  Future<bool> discardLocalDraft(String draftId, int expectedRevision) {
    if (!_merchant) throw StateError('Verified merchant namespace required');
    var mediaCleaned = true;
    final next = _pending.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      final discarded = _discarded(prefs);
      final drafts = _decode(prefs.getString(key));
      final index = drafts.indexWhere((draft) => draft.id == draftId);
      if (index < 0 || discarded.contains(draftId)) {
        throw StateError('Draft no longer exists');
      }
      final draft = drafts[index];
      if (draft.revision != expectedRevision ||
          draft.approved ||
          draft.connectedSessionId != null ||
          draft.connectedReceipt != null) {
        throw StateError(
          'Draft changed or is connected to an approved workflow',
        );
      }
      final directory = await _safeMediaDirectory(draftId, create: false);
      // Older releases retained originals outside the merchant namespace. Do
      // not infer ownership of arbitrary stored paths or delete gallery files.
      final paths = <String>[
        for (final photo in draft.photos)
          if (photo.originalPath != null) photo.originalPath!,
        if (draft.voicePath != null) draft.voicePath!,
      ];
      if (paths.any((path) => !path.startsWith('${directory.path}/'))) {
        mediaCleaned = false;
      }
      discarded.add(draftId);
      if (!await prefs.setStringList(_discardKey, discarded.toList())) {
        throw StateError('Could not fence discarded draft');
      }
      drafts.removeAt(index);
      if (!await prefs.setString(
        key,
        jsonEncode(
          drafts
              .where((d) => !discarded.contains(d.id))
              .map((d) => d.toJson())
              .toList(),
        ),
      )) {
        throw StateError('Could not remove saved draft record');
      }
      await clearPhotoPick(draftId);
      try {
        if (await directory.exists()) await directory.delete(recursive: true);
      } catch (_) {
        mediaCleaned = false;
      }
    });
    _trackWrite(next);
    return next.then((_) => mediaCleaned);
  }

  Future<Directory> _mediaDirectory(String draftId) =>
      _safeMediaDirectory(draftId, create: true);

  Future<Directory> _safeMediaDirectory(
    String draftId, {
    required bool create,
  }) async {
    if (!RegExp(r'^[a-f0-9-]{36}$').hasMatch(draftId)) {
      throw StateError('Invalid local draft ID');
    }
    final root =
        await (mediaRoot?.call() ?? getApplicationDocumentsDirectory());
    if (!_merchant) {
      final legacy = Directory('${root.path}/quick-listing/$draftId');
      return create ? legacy.create(recursive: true) : legacy;
    }
    // Every path component beneath the app-owned root must be an actual
    // directory (or missing), never a symlink. No arbitrary saved paths used.
    if (create && !await root.exists()) await root.create(recursive: true);
    final canonicalRoot = await root.exists()
        ? await root.resolveSymbolicLinks()
        : root.absolute.path;
    var directory = Directory(canonicalRoot);
    for (final part in ['quick-listing', namespace, draftId]) {
      directory = Directory('${directory.path}/$part');
      final type = await FileSystemEntity.type(
        directory.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw StateError('Unsafe draft media directory');
      }
      if (create && type == FileSystemEntityType.notFound) {
        await directory.create();
      }
    }
    return directory;
  }
}

/// The backend accepts these three encoded formats. Do not silently convert
/// an original or trust an extension provided by a camera application.
String _photoExtension(Uint8List bytes) {
  bool startsWith(List<int> signature) {
    if (bytes.length < signature.length) return false;
    for (var i = 0; i < signature.length; i++) {
      if (bytes[i] != signature[i]) return false;
    }
    return true;
  }

  if (startsWith(const [0xff, 0xd8, 0xff])) return 'jpg';
  if (startsWith(const [137, 80, 78, 71, 13, 10, 26, 10])) return 'png';
  if (bytes.length >= 12 &&
      String.fromCharCodes(bytes.sublist(0, 4)) == 'RIFF' &&
      String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP') {
    return 'webp';
  }
  throw const FormatException('Choose a JPEG, PNG or WebP photo');
}

/// Native decoder creates only a 400-pixel review image; release every native
/// handle and keep the original encoded file unchanged.
Future<Map<String, Object>> _thumbnail(Uint8List bytes) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? preview;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final width = descriptor.width;
    final height = descriptor.height;
    final longest = width > height ? width : height;
    final scale = longest > 400 ? 400 / longest : 1.0;
    codec = await descriptor.instantiateCodec(
      targetWidth: (width * scale).round().clamp(1, 400).toInt(),
      targetHeight: (height * scale).round().clamp(1, 400).toInt(),
    );
    preview = (await codec.getNextFrame()).image;
    final png = await preview.toByteData(format: ui.ImageByteFormat.png);
    if (png == null) {
      throw const FormatException('Could not prepare photo preview');
    }
    return {
      'thumbnail': base64Encode(
        png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      ),
      'small': width < 400 || height < 400,
    };
  } finally {
    preview?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer.dispose();
  }
}
