import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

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
class IoLocalFileFacts implements LocalFileFacts {
  IoLocalFileFacts({
    this.settleDelay = defaultSettleDelay,
    Future<void> Function(Duration delay)? wait,
    bool Function(String folder)? isVolumeHolder,
    String? userName,
  }) : _wait = wait ?? Future<void>.delayed,
       _isVolumeHolder =
           isVolumeHolder ??
           defaultIsVolumeHolder(userName: userName ?? _currentUser());

  /// How long [settled] waits between its two reads.
  final Duration settleDelay;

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
      } else if (entity is File &&
          await FileSystemEntity.type(entity.path, followLinks: false) ==
              FileSystemEntityType.file) {
        // A pipe or a socket is listed as a file too: left out.
        files.add(ScannedFile(entity.path));
      }
    }
    return FolderScan(files, complete: complete);
  }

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

  Future<FilePresence> _whereMissing(String path) =>
      presenceOfMissing(path, probe: _probe, isVolumeHolder: _isVolumeHolder);

  /// Whether [folder] is there, by listing it: a folder it may not list is
  /// there all the same.
  static Future<FolderProbe> _probe(String folder) async {
    try {
      await for (final _ in Directory(folder).list(followLinks: false)) {
        break;
      }
      return FolderProbe.there;
    } on FileSystemException catch (e) {
      if (_notFound(e)) return FolderProbe.missing;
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
