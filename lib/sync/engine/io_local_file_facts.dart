import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../retroarch_state_signature.dart';
import 'local_file_facts.dart';

/// [LocalFileFacts] read from this device's disk with `dart:io`.
///
/// `File.exists` and `FileStat` answer "not found" for a file they may not
/// read, so neither is trusted for "absent": the file is opened, or its
/// folder listed, and the OS error read. Only "no such file or folder" can
/// make a file absent; a permission error, a URI (a SAF `content://` one)
/// and any other error leave it unknown.
///
/// A missing folder makes its files absent while the volume it is on is
/// there ([presenceOfMissing], with [isVolumeHolder]: by default
/// [isPosixVolumeHolder] for the user running the app, none on Windows,
/// where a missing drive or share leaves no folder above it at all). A
/// volume whose mount point stays behind as an empty folder can't be told
/// from one with an empty folder, and its files read absent.
///
/// Only a regular file is hashed or read: its type is checked without
/// following links just before. A link swapped in after that check is read
/// through; closing that fully would need an open that follows no link,
/// which `dart:io` doesn't offer.
///
/// With [followFolderLinks], a save folder may hold links to folders, or be
/// one, as players make them to keep their saves on a card: a recursive
/// [scan] lists what they hold. A link that leads nowhere may stand for a
/// folder on a card that isn't mounted: a file under it is unknown, not
/// absent. A scan lists it as a link and is still complete, unless it is the
/// folder scanned itself: what is under it is asked about by path. A missing
/// file is judged by where the links lead, so one under a link to where
/// volumes are mounted reads as by the direct path. A link where a file
/// should be is never read through either way.
class IoLocalFileFacts implements LocalFileFacts, FollowsFolderLinks {
  IoLocalFileFacts({
    this.settleDelay = defaultSettleDelay,
    this.followFolderLinks = false,
    Future<void> Function(Duration delay)? wait,
    bool Function(String folder)? isVolumeHolder,
    String? userName,
  }) : _wait = wait ?? Future<void>.delayed,
       _isVolumeHolder =
           isVolumeHolder ??
           defaultIsVolumeHolder(userName: userName ?? _currentUser());

  /// How long [settled] waits between its two reads.
  final Duration settleDelay;

  /// Whether links to folders are followed: for the passes of games only.
  /// Off, as by default, for the pass of a standalone emulator's folder,
  /// where every file found is synced: a link in it could bring in any
  /// folder of the device.
  @override
  final bool followFolderLinks;

  final Future<void> Function(Duration delay) _wait;
  final bool Function(String folder) _isVolumeHolder;

  /// Where volumes are mounted for [userName] on this platform:
  /// [isPosixVolumeHolder], or none on Windows.
  static bool Function(String folder) defaultIsVolumeHolder({
    String? userName,
  }) => Platform.isWindows
      ? (_) => false
      : (folder) => isPosixVolumeHolder(folder, userName: userName);

  static String? _currentUser() {
    final env = Platform.environment;
    final user = env['USER'] ?? env['LOGNAME'];
    if (user != null && user.isNotEmpty) return user;
    // The last part of the home folder, which is the user's name on Linux.
    final home = env['HOME'];
    if (home == null || home.isEmpty) return null;
    final name = home.split('/').where((part) => part.isNotEmpty);
    return name.isEmpty ? null : name.last;
  }

  @override
  Future<FilePresence> presence(String path) async {
    if (_isUri(path)) return const FileUnknown();
    switch (await FileSystemEntity.type(path, followLinks: false)) {
      case FileSystemEntityType.link:
        return const FilePresent(isLink: true);
      case FileSystemEntityType.file:
        return const FilePresent();
      case FileSystemEntityType.notFound:
        return _confirmAbsent(path);
      default:
        // A folder, a pipe or a socket where a save should be.
        return const FileUnknown();
    }
  }

  @override
  Future<bool> canRead(String path) async {
    if (_isUri(path) ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      return false;
    }
    try {
      final file = await File(path).open();
      await file.close();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<bool> sameFile(String a, String b) async {
    if (_isUri(a) || _isUri(b)) return false;
    for (final path in [a, b]) {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
    }
    try {
      return await FileSystemEntity.identical(a, b);
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<FileHash> md5(String path) async {
    if (_isUri(path)) return const FileHashUnreadable();
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return await presence(path) is FileAbsent
          ? const FileHashAbsent()
          : const FileHashUnreadable();
    }
    if (type != FileSystemEntityType.file) return const FileHashUnreadable();
    try {
      final file = File(path);
      final time = (await file.lastModified()).millisecondsSinceEpoch;
      var size = 0;
      final digest = await crypto.md5
          .bind(
            file.openRead().map((chunk) {
              size += chunk.length;
              return chunk;
            }),
          )
          .first;
      return FileHashed(digest.toString(), size, time);
    } on FileSystemException {
      return switch (await presence(path)) {
        FileAbsent() => const FileHashAbsent(),
        _ => const FileHashUnreadable(),
      };
    }
  }

  @override
  Future<FileCheck> check(String path) async {
    if (_isUri(path)) return const FileCheckUnreadable();
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return await presence(path) is FileAbsent
          ? const FileCheckAbsent()
          : const FileCheckUnreadable();
    }
    if (type != FileSystemEntityType.file) return const FileCheckUnreadable();
    try {
      final file = File(path);
      // The time is read as md5 reads it.
      final time = (await file.lastModified()).millisecondsSinceEpoch;
      final size = await file.length();
      return FileChecked(size, time);
    } on FileSystemException {
      return switch (await presence(path)) {
        FileAbsent() => const FileCheckAbsent(),
        _ => const FileCheckUnreadable(),
      };
    }
  }

  @override
  Future<FileSettle> settled(String path) async {
    final before = await _stat(path);
    final first = await md5(path);
    if (first is! FileHashed) return _unsettled(first);
    await _wait(settleDelay);
    final second = await md5(path);
    final after = await _stat(path);
    if (second is! FileHashed) return _unsettled(second);
    final same =
        first.size > 0 &&
        first.md5 == second.md5 &&
        first.size == second.size &&
        first.fileTime == second.fileTime &&
        before != null &&
        after != null &&
        before.size == first.size &&
        after.size == second.size &&
        before.modified == after.modified;
    return same
        ? FileSettled(second.md5, second.size, second.fileTime)
        : const FileStillWriting();
  }

  @override
  Future<String?> stateCore(String path) async {
    if (_isUri(path)) return null;
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    RandomAccessFile? file;
    try {
      file = await File(path).open();
      final head = <int>[];
      const want = RetroArchStateSignature.headLength;
      while (head.length < want) {
        final chunk = await file.read(want - head.length);
        if (chunk.isEmpty) break;
        head.addAll(chunk);
      }
      return RetroArchStateSignature.token(head);
    } on FileSystemException {
      return null;
    } finally {
      try {
        await file?.close();
      } on FileSystemException {
        // Nothing more to do.
      }
    }
  }

  @override
  Future<FolderScan> scan(String folder, {bool recursive = true}) async {
    if (_isUri(folder)) return const FolderScan([], complete: false);
    switch (await _probe(folder)) {
      case FolderProbe.missing:
        final whole = await _whereMissing(folder) is FileAbsent;
        return FolderScan(const [], complete: whole);
      case FolderProbe.unknown:
        return const FolderScan([], complete: false);
      case FolderProbe.there:
        break;
    }
    if (recursive && followFolderLinks) return _scanFollowing(folder);
    final files = <ScannedFile>[];
    var complete = true;
    final entities = Directory(folder)
        .list(recursive: recursive, followLinks: false)
        .handleError(
          (Object _) => complete = false,
          test: (e) => e is FileSystemException,
        );
    await for (final entity in entities) {
      if (entity is Link) {
        // A link to a folder is not followed, so what it holds is unseen:
        // a recursive scan is then incomplete. One level deep, a folder's
        // contents aren't listed anyway.
        if (await FileSystemEntity.type(entity.path) ==
            FileSystemEntityType.directory) {
          if (recursive) complete = false;
        } else {
          files.add(ScannedFile(entity.path, isLink: true));
        }
      } else if (await _isRegularFile(entity)) {
        files.add(ScannedFile(entity.path));
      }
    }
    return FolderScan(files, complete: complete);
  }

  /// [scan] of [root] and everything under it, links to folders followed.
  ///
  /// Each folder is listed once, by its resolved path, which also ends a
  /// loop of links. Its files keep the path they were reached by, since the
  /// record is kept by path, so that path must not depend on the order the
  /// disk lists things in: folders reached without a link come first, then
  /// those behind links in the order of the links' paths, then those behind
  /// links found there. A file's paths by the links that lead to a folder
  /// already listed are its [ScannedFile.otherPaths].
  ///
  /// Nothing bounds how much is listed: a link to a whole disk has all of it
  /// listed, as today's save finder does.
  static Future<FolderScan> _scanFollowing(String root) async {
    final files = <ScannedFile>[];
    // Each folder listed, resolved: the path it was listed by.
    final listed = <String, String>{};
    // Each folder reached again: that path, and the one it was listed by.
    final again = <(String, String)>[];
    var complete = true;
    var starts = [root];
    while (starts.isNotEmpty) {
      final links = <String>[];
      for (final start in starts) {
        final String resolved;
        try {
          resolved = await Directory(start).resolveSymbolicLinks();
        } on FileSystemException {
          complete = false;
          continue;
        }
        // Each folder to list: as it was reached, and resolved.
        final folders = [(start, resolved)];
        while (folders.isNotEmpty) {
          final (folder, real) = folders.removeLast();
          final before = listed[real];
          if (before != null) {
            again.add((folder, before));
            continue;
          }
          listed[real] = folder;
          final entities = Directory(folder)
              .list(followLinks: false)
              .handleError(
                (Object _) => complete = false,
                test: (e) => e is FileSystemException,
              );
          await for (final entity in entities) {
            if (entity is Directory) {
              folders.add((entity.path, p.join(real, p.basename(entity.path))));
            } else if (entity is Link) {
              if (await FileSystemEntity.type(entity.path) ==
                  FileSystemEntityType.directory) {
                links.add(entity.path);
              } else {
                files.add(ScannedFile(entity.path, isLink: true));
              }
            } else if (await _isRegularFile(entity)) {
              files.add(ScannedFile(entity.path));
            }
          }
        }
      }
      starts = links..sort();
    }
    if (again.isEmpty) return FolderScan(files, complete: complete);
    // Asked once for a folder, not for each of its files.
    final others = <String, List<String>>{};
    return FolderScan([
      for (final file in files)
        ScannedFile(
          file.path,
          isLink: file.isLink,
          otherPaths: [
            for (final folder in others[p.dirname(file.path)] ??= _otherPaths(
              p.dirname(file.path),
              again,
            ))
              p.join(folder, p.basename(file.path)),
          ],
        ),
    ], complete: complete);
  }

  /// The most other paths kept of one folder.
  static const _maxOtherPaths = 32;

  /// The other paths of [folder], from the folders reached [again], those by
  /// the fewest links first and no more than [_maxOtherPaths]. Each is used at
  /// most once in one path, so a loop of links gives no endless ones.
  static List<String> _otherPaths(String folder, List<(String, String)> again) {
    final found = <String>{folder};
    var last = [(folder, const <int>{})];
    while (last.isNotEmpty) {
      final next = <(String, Set<int>)>[];
      for (final (from, used) in last) {
        for (final (i, (reached, listed)) in again.indexed) {
          if (used.contains(i)) continue;
          if (from != listed && !p.isWithin(listed, from)) continue;
          final to = from == listed
              ? reached
              : p.join(reached, p.relative(from, from: listed));
          if (!found.add(to)) continue;
          if (found.length > _maxOtherPaths) return [...found.skip(1)];
          next.add((to, {...used, i}));
        }
      }
      last = next;
    }
    return [...found.skip(1)];
  }

  /// Whether a listed [entity] is a regular file: a pipe or a socket is
  /// listed as a [File] too.
  static Future<bool> _isRegularFile(FileSystemEntity entity) async =>
      entity is File &&
      await FileSystemEntity.type(entity.path, followLinks: false) ==
          FileSystemEntityType.file;

  /// [path] read as not found: whether it surely isn't there. Opening it
  /// tells a missing file or folder from one it may not read.
  Future<FilePresence> _confirmAbsent(String path) async {
    try {
      final file = await File(path).open();
      await file.close();
    } on FileSystemException catch (e) {
      if (!_notFound(e)) return const FileUnknown();
      return _whereMissing(path);
    }
    // It appeared meanwhile.
    final type = await FileSystemEntity.type(path, followLinks: false);
    return switch (type) {
      FileSystemEntityType.link => const FilePresent(isLink: true),
      FileSystemEntityType.file => const FilePresent(),
      _ => const FileUnknown(),
    };
  }

  Future<FilePresence> _whereMissing(String path) async {
    String? above;
    final presence = await presenceOfMissing(
      path,
      probe: (folder) async {
        final found = await _probe(folder);
        if (found == FolderProbe.there) above = folder;
        return found;
      },
      isVolumeHolder: _isVolumeHolder,
    );
    final folder = above;
    if (!followFolderLinks || presence is! FileAbsent || folder == null) {
      return presence;
    }
    // Asked again by the direct path, when links led to the folder there.
    try {
      final real = await Directory(folder).resolveSymbolicLinks();
      if (p.equals(real, folder)) return presence;
      final direct = await presenceOfMissing(
        p.join(real, p.relative(path, from: folder)),
        probe: _probe,
        isVolumeHolder: _isVolumeHolder,
      );
      if (direct is! FileAbsent) return direct;
      return FileAbsent(
        underEmptyLink:
            await FileSystemEntity.isLink(folder) &&
            await Directory(folder).list(followLinks: false).isEmpty,
      );
    } on FileSystemException {
      return const FileUnknown();
    }
  }

  /// Whether [folder] is there, by listing it: a folder it may not list is
  /// there all the same. With [followFolderLinks], a link that leads nowhere
  /// can't be told: what it stands for may be on a volume that is missing.
  Future<FolderProbe> _probe(String folder) async {
    try {
      await for (final _ in Directory(folder).list(followLinks: false)) {
        break;
      }
      return FolderProbe.there;
    } on FileSystemException catch (e) {
      if (_notFound(e)) {
        return followFolderLinks && await FileSystemEntity.isLink(folder)
            ? FolderProbe.unknown
            : FolderProbe.missing;
      }
      if (_denied(e)) return FolderProbe.there;
      return FolderProbe.unknown;
    }
  }

  static Future<FileStat?> _stat(String path) async {
    try {
      final stat = await File(path).stat();
      return stat.type == FileSystemEntityType.notFound ? null : stat;
    } on FileSystemException {
      return null;
    }
  }

  static FileSettle _unsettled(FileHash hash) => switch (hash) {
    FileHashAbsent() => const FileSettleAbsent(),
    _ => const FileSettleUnreadable(),
  };

  /// "No such file or folder": ENOENT on POSIX systems, and on Windows a
  /// missing file or path.
  static bool _notFound(FileSystemException e) {
    final code = e.osError?.errorCode;
    if (Platform.isWindows) return code == 2 || code == 3;
    return code == 2;
  }

  /// "Permission denied": EACCES (or EPERM) on POSIX systems, and on
  /// Windows access denied.
  static bool _denied(FileSystemException e) {
    final code = e.osError?.errorCode;
    if (Platform.isWindows) return code == 5;
    return code == 13 || code == 1;
  }

  static final RegExp _uriScheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]+://');

  static bool _isUri(String path) => _uriScheme.hasMatch(path);
}
