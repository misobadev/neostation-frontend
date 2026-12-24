import 'package:crypto/crypto.dart' as crypto;
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/retroarch_state_signature.dart';
import 'package:path/path.dart' as p;

/// [LocalFileFacts] over a file tree held in memory, for the engine's tests:
/// one per simulated device. Paths are POSIX paths.
///
/// A folder is there when it was made ([makeFolder]) or holds anything.
/// Missing paths follow the disk's rule ([presenceOfMissing]), with
/// [isPosixVolumeHolder] for [userName]: so taking a card's folder away
/// ([removeFolder]) is unmounting it. A path made unreadable
/// ([makeUnreadable]) reads as unknown, and so does everything under it.
class FakeLocalFileFacts implements LocalFileFacts {
  FakeLocalFileFacts({this.userName});

  final String? userName;

  final Map<String, List<int>> _files = {};
  final Map<String, int> _times = {};
  final Map<String, String> _links = {};
  final Set<String> _folders = {'/'};
  final Set<String> _unreadable = {};
  var _clock = 0;

  /// Runs once, between [settled]'s two reads, as a write the emulator makes
  /// then would.
  Future<void> Function()? duringNextSettle;

  /// Writes [bytes] at [path], giving it a new time.
  void write(String path, List<int> bytes) {
    _files[path] = List.of(bytes);
    _times[path] = ++_clock;
    _links.remove(path);
  }

  /// Writes [bytes] at [path] keeping its time, as a write within one step
  /// of a coarse file time (FAT32 keeps two seconds) would.
  void writeKeepingTime(String path, List<int> bytes) {
    final time = _times[path];
    write(path, bytes);
    if (time != null) _times[path] = time;
  }

  /// Gives the file at [path] a new time, its bytes kept.
  void touch(String path) => _times[path] = ++_clock;

  /// Gives the file at [path] the time [time]; what is written after it is
  /// later than any time set.
  void setTime(String path, int time) {
    _times[path] = time;
    if (time > _clock) _clock = time;
  }

  /// Puts a link at [path] to [target].
  void link(String path, String target) {
    _files.remove(path);
    _links[path] = target;
  }

  void delete(String path) {
    _files.remove(path);
    _times.remove(path);
    _links.remove(path);
  }

  void makeFolder(String folder) => _folders.add(p.posix.normalize(folder));

  /// Takes [folder] away with everything under it.
  void removeFolder(String folder) {
    bool gone(String path) => _under(path, folder);
    _files.removeWhere((path, _) => gone(path));
    _times.removeWhere((path, _) => gone(path));
    _links.removeWhere((path, _) => gone(path));
    _folders.removeWhere(gone);
  }

  void makeUnreadable(String path) => _unreadable.add(path);

  void makeReadable(String path) => _unreadable.remove(path);

  static bool _under(String path, String root) =>
      path == root || p.posix.isWithin(root, path);

  /// Whether [path] is under an unreadable folder, so it can't be reached.
  bool _behindUnreadable(String path) =>
      _unreadable.any((u) => p.posix.isWithin(u, path));

  bool _folderThere(String folder) =>
      _folders.contains(folder) ||
      _folders.any((f) => p.posix.isWithin(folder, f)) ||
      _files.keys.any((f) => p.posix.isWithin(folder, f)) ||
      _links.keys.any((f) => p.posix.isWithin(folder, f));

  Future<FolderProbe> _probe(String folder) async {
    if (_behindUnreadable(folder)) return FolderProbe.unknown;
    return _folderThere(folder) ? FolderProbe.there : FolderProbe.missing;
  }

  bool _isFile(String path) =>
      _files.containsKey(path) &&
      !_unreadable.contains(path) &&
      !_behindUnreadable(path);

  @override
  Future<FilePresence> presence(String path) async {
    if (path.contains('://') || _behindUnreadable(path)) {
      return const FileUnknown();
    }
    if (_links.containsKey(path)) return const FilePresent(isLink: true);
    // Under a link the disk follows it; the fake can't, so it can't tell.
    if (_links.keys.any((link) => p.posix.isWithin(link, path))) {
      return const FileUnknown();
    }
    if (_files.containsKey(path)) return const FilePresent();
    if (_folderThere(path)) return const FileUnknown();
    return presenceOfMissing(
      path,
      probe: _probe,
      isVolumeHolder: (folder) =>
          isPosixVolumeHolder(folder, userName: userName),
      context: p.posix,
    );
  }

  @override
  Future<bool> canRead(String path) async => _isFile(path);

  /// No path of the fake's leads to another's file: it follows no link.
  @override
  Future<bool> sameFile(String a, String b) async =>
      _isFile(a) && p.posix.equals(a, b);

  @override
  Future<FileHash> md5(String path) async {
    if (_isFile(path)) {
      final bytes = _files[path]!;
      return FileHashed(
        crypto.md5.convert(bytes).toString(),
        bytes.length,
        _times[path]!,
      );
    }
    return await presence(path) is FileAbsent
        ? const FileHashAbsent()
        : const FileHashUnreadable();
  }

  @override
  Future<FileCheck> check(String path) async {
    // A file it may not read still has a size and a time, as on disk; one
    // behind a folder it can't reach has neither.
    if (_files.containsKey(path) && !_behindUnreadable(path)) {
      return FileChecked(_files[path]!.length, _times[path]!);
    }
    return await presence(path) is FileAbsent
        ? const FileCheckAbsent()
        : const FileCheckUnreadable();
  }

  @override
  Future<FileSettle> settled(String path) async {
    final first = await md5(path);
    if (first is! FileHashed) return _unsettled(first);
    final during = duringNextSettle;
    duringNextSettle = null;
    await during?.call();
    final second = await md5(path);
    if (second is! FileHashed) return _unsettled(second);
    final same =
        first.size > 0 &&
        first.md5 == second.md5 &&
        first.fileTime == second.fileTime;
    return same
        ? FileSettled(second.md5, second.size, second.fileTime)
        : const FileStillWriting();
  }

  @override
  Future<String?> stateCore(String path) async {
    if (!_isFile(path)) return null;
    final bytes = _files[path]!;
    final head = bytes.length < RetroArchStateSignature.headLength
        ? bytes
        : bytes.sublist(0, RetroArchStateSignature.headLength);
    return RetroArchStateSignature.token(head);
  }

  @override
  Future<FolderScan> scan(String folder, {bool recursive = true}) async {
    final root = p.posix.normalize(folder);
    switch (await _probe(root)) {
      case FolderProbe.unknown:
        return const FolderScan([], complete: false);
      case FolderProbe.missing:
        final whole = await presence(root) is FileAbsent;
        return FolderScan(const [], complete: whole);
      case FolderProbe.there:
        if (_unreadable.contains(root)) {
          return const FolderScan([], complete: false);
        }
    }
    bool listed(String path) =>
        (recursive
            ? p.posix.isWithin(root, path)
            : p.posix.dirname(path) == root) &&
        !_behindUnreadable(path);
    // A folder it can't read hides what is in it; a file it may not read is
    // still listed, as on disk (listing needs no permission on the file).
    var complete = !_unreadable.any(
      (u) => p.posix.isWithin(root, u) && !_files.containsKey(u),
    );
    final files = <ScannedFile>[];
    for (final path in _files.keys) {
      if (listed(path)) files.add(ScannedFile(path));
    }
    for (final MapEntry(key: path, value: target) in _links.entries) {
      if (!listed(path)) continue;
      if (!_files.containsKey(target) && _folderThere(target)) {
        complete = false;
      } else {
        files.add(ScannedFile(path, isLink: true));
      }
    }
    return FolderScan(files, complete: complete);
  }

  static FileSettle _unsettled(FileHash hash) => switch (hash) {
    FileHashAbsent() => const FileSettleAbsent(),
    _ => const FileSettleUnreadable(),
  };
}
