import 'dart:io';
import 'dart:typed_data';

import '../../utils/kept_save_copy.dart' as kept;
import '../../utils/kept_save_copy.dart' show KeptCopySource;
import 'local_file_facts.dart' show FollowsFolderLinks;
import 'save_disk.dart';

/// [SaveDisk] on this device's disk, with `dart:io`.
///
/// Each path's type is read without following links just before it is
/// used. A link swapped in after that check can still be followed by the
/// open that comes next: closing that fully needs an open that follows no
/// link, which `dart:io` doesn't offer (as for `IoLocalFileFacts` and the
/// kept copies).
///
/// Only the last part of a path is checked: a file inside a folder that is
/// a link is read, written, renamed and removed as any other, wherever the
/// link leads when each step is taken. A side file and its save share a
/// folder, so a folder link changed between the two leaves the rename no
/// side file to move, and it is refused.
///
/// A URI (a SAF `content://` one) is never a file here: refused throughout.
class IoSaveDisk implements SaveDisk, FollowsFolderLinks {
  const IoSaveDisk({this.followFolderLinks = false});

  /// Whether [ensureFolder] accepts a folder that is itself a link to a
  /// folder: for the passes of games only, with `IoLocalFileFacts`' setting
  /// of the same name. Off, as by default, for the pass of a standalone
  /// emulator's folder, where a link put in place after its scan would take
  /// new files out of the folder.
  @override
  final bool followFolderLinks;

  @override
  Future<DiskFileRead?> readRegular(String path) async {
    if (_isUri(path) || !await _isPlainFile(path)) return null;
    try {
      final file = File(path);
      final before = await file.stat();
      final bytes = await file.readAsBytes();
      final after = await file.stat();
      // Written to while it was read: not one file's bytes.
      if (after.type != FileSystemEntityType.file ||
          before.modified != after.modified ||
          before.size != after.size ||
          after.size != bytes.length) {
        return null;
      }
      final time = (await file.lastModified()).millisecondsSinceEpoch;
      return DiskFileRead(Uint8List.fromList(bytes), time);
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<File?> uploadSource(String path) async {
    if (_isUri(path) || !await _isPlainFile(path)) return null;
    return File(path);
  }

  @override
  Future<String?> writeSide(String target, List<int> bytes) async {
    if (_isUri(target)) return null;
    final side = kept.neoSyncPartialPath(target);
    switch (await FileSystemEntity.type(side, followLinks: false)) {
      case FileSystemEntityType.notFound:
        break;
      case FileSystemEntityType.file:
        // Left by a run cut short: only ever a download not yet in place.
        await File(side).delete();
      default:
        return null;
    }
    final file = File(side);
    try {
      await file.create(exclusive: true);
    } on FileSystemException {
      // Something took the name meanwhile: it isn't ours to remove.
      if (await FileSystemEntity.type(side, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return null;
      }
      rethrow;
    }
    try {
      await kept.fillCreatedCopy(side, bytes);
    } on kept.KeptCopySwapped {
      return null;
    } catch (_) {
      await discardSide(side);
      rethrow;
    }
    return side;
  }

  @override
  Future<bool> replace(String sidePath, String target) async {
    if (_isUri(target) || !_isSidePath(sidePath)) return false;
    if (!await _isPlainFile(sidePath)) return false;
    final type = await FileSystemEntity.type(target, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound) {
      return false;
    }
    await File(sidePath).rename(target);
    return true;
  }

  @override
  Future<bool> discardSide(String sidePath) async {
    if (!_isSidePath(sidePath)) return false;
    return _deletePlainFile(sidePath);
  }

  @override
  Future<bool> discardFreshCopy(String copyPath) async {
    if (_isUri(copyPath) || !kept.isKeptCopyPath(copyPath)) return false;
    if (_isSidePath(copyPath)) return false;
    return _deletePlainFile(copyPath);
  }

  @override
  Future<bool> ensureFolder(String folder) async {
    if (_isUri(folder)) return false;
    try {
      if (await FileSystemEntity.type(folder, followLinks: false) ==
          FileSystemEntityType.notFound) {
        await Directory(folder).create(recursive: true);
      }
      // A link is never created through: one that leads nowhere is no
      // folder, and stays as it is.
      return await FileSystemEntity.type(
            folder,
            followLinks: followFolderLinks,
          ) ==
          FileSystemEntityType.directory;
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<void> tidy(
    String savePath, {
    required Set<KeptCopySource> sources,
    required Set<String> justKept,
  }) async {
    try {
      await kept.tidyKeptCopies(savePath, sources: sources, justKept: justKept);
    } catch (_) {
      // A tidy that fails leaves copies for the next one.
    }
  }

  static bool _isSidePath(String path) =>
      !_isUri(path) && path.endsWith(kept.neoSyncPartialMarker);

  static Future<bool> _isPlainFile(String path) async =>
      await FileSystemEntity.type(path, followLinks: false) ==
      FileSystemEntityType.file;

  static Future<bool> _deletePlainFile(String path) async {
    if (!await _isPlainFile(path)) return false;
    try {
      await File(path).delete();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static final RegExp _uriScheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]+://');

  static bool _isUri(String path) => _uriScheme.hasMatch(path);
}
