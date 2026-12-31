/// What the save sync engine learns from this device's disk, as an
/// interface, so it never touches the disk itself and can be tested with
/// several simulated devices.
///
/// **"Absent" needs proof.** A file reads as absent only when its folder
/// could be read and the file isn't there, or the folder itself is missing
/// on a volume that is there ([presenceOfMissing]). When that can't be told
/// (a card that isn't mounted, a folder it has no permission for, a URI it
/// can't open), the answer is "unknown", and the engine leaves the save
/// alone.
///
/// **Only regular files are read.** A link, a folder, a pipe or any other
/// special file at a save's path is never hashed or read: the engine must
/// not read through a link, and reading a pipe can wait for ever.
library;

import 'package:path/path.dart' as p;

/// Whether a file is on disk.
sealed class FilePresence {
  const FilePresence();
}

/// Something is at the path: a file or, with [isLink], a link, which the
/// engine never reads or writes through.
final class FilePresent extends FilePresence {
  const FilePresent({this.isLink = false});

  final bool isLink;
}

/// Nothing is at the path, and that is known.
final class FileAbsent extends FilePresence {
  const FileAbsent({this.underEmptyLink = false});

  /// Whether the last folder there above the path is a link to a folder that
  /// holds nothing: the empty mount point an unmounted card leaves behind
  /// looks so too. Where a record names the path, that is no proof.
  final bool underEmptyLink;
}

/// Whether the file is there can't be told, or something other than a file
/// or a link is there (a folder, a pipe).
final class FileUnknown extends FilePresence {
  const FileUnknown();
}

/// A file's MD5, or why there is none.
sealed class FileHash {
  const FileHash();
}

/// The file's MD5, as lower-case hex, how many bytes it was taken over, and
/// the file's time (milliseconds since the epoch) when it was read: the
/// item's file check.
final class FileHashed extends FileHash {
  const FileHashed(this.md5, this.size, this.fileTime);

  final String md5;
  final int size;
  final int fileTime;
}

/// There is no file to hash ([FileAbsent]).
final class FileHashAbsent extends FileHash {
  const FileHashAbsent();
}

/// The file could not be read, whether it is there can't be told, or what is
/// there is not a regular file (a link, a folder, a pipe).
final class FileHashUnreadable extends FileHash {
  const FileHashUnreadable();
}

/// A file's size and time, read without its bytes, or why there are none.
sealed class FileCheck {
  const FileCheck();
}

/// The file's size and time (milliseconds since the epoch), as [FileHashed]
/// would give them.
///
/// **A match proves less than it seems.** A file system keeps a file's time
/// in steps (two seconds on FAT32, which many SD cards use), so a file
/// written twice within one step, at the same size (a memory card always
/// is), keeps both. A check equal to the item's file check therefore only
/// shows the file unchanged since its hash when that check was recorded
/// with the file's time at least [fileTimeStep] older than the moment it
/// was hashed: a later write then lands in a newer step. A check recorded
/// sooner must not be trusted; hash the file again.
final class FileChecked extends FileCheck {
  const FileChecked(this.size, this.fileTime);

  final int size;
  final int fileTime;
}

/// There is no file ([FileAbsent]).
final class FileCheckAbsent extends FileCheck {
  const FileCheckAbsent();
}

/// Whether the file is there can't be told, or what is there is not a
/// regular file (a link, a folder, a pipe).
final class FileCheckUnreadable extends FileCheck {
  const FileCheckUnreadable();
}

/// Whether a file is done being written.
sealed class FileSettle {
  const FileSettle();
}

/// The file held the same bytes, time and size across both reads: [md5]
/// is its hash, and [fileTime] its time (milliseconds since the epoch).
final class FileSettled extends FileSettle {
  const FileSettled(this.md5, this.size, this.fileTime);

  final String md5;
  final int size;
  final int fileTime;
}

/// The file changed between the reads, or is empty: it waits for the next
/// return or sweep.
final class FileStillWriting extends FileSettle {
  const FileStillWriting();
}

/// There is no file ([FileAbsent]).
final class FileSettleAbsent extends FileSettle {
  const FileSettleAbsent();
}

/// The file could not be read, whether it is there can't be told, or it is
/// not a regular file ([FileHashUnreadable]).
final class FileSettleUnreadable extends FileSettle {
  const FileSettleUnreadable();
}

/// One file a folder scan found.
final class ScannedFile {
  const ScannedFile(
    this.path, {
    this.isLink = false,
    this.otherPaths = const [],
  });

  final String path;

  /// The file's other paths through links to folders that lead to a folder
  /// the scan listed already. Not every one where links lead round in circles.
  final List<String> otherPaths;

  /// A link to a file, or to nothing, not followed.
  final bool isLink;
}

/// What a scan of a folder found.
final class FolderScan {
  const FolderScan(this.files, {required this.complete});

  /// Regular files and links to files. Folders, pipes and other special
  /// files are left out.
  final List<ScannedFile> files;

  /// Whether every file under the folder was seen. A folder that is surely
  /// missing gives a complete scan with no files. One that can't be read, in
  /// whole or in part, or that holds a link to a folder that is not
  /// followed ([LocalFileFacts.scan]), gives an incomplete one, whose
  /// missing files say nothing.
  final bool complete;
}

/// The coarsest step in which a file system keeps a file's time: FAT32
/// keeps two seconds. A file whose time is within this of the moment it was
/// hashed may still be written again without its time moving
/// ([FileChecked]).
const Duration fileTimeStep = Duration(seconds: 2);

/// How long [LocalFileFacts.settled] waits between its two reads by
/// default.
const Duration defaultSettleDelay = Duration(seconds: 2);

/// Something that reads or writes this device's disk and can be set to go
/// through links to folders: for the passes of games only. A folder's pass
/// syncs every file it finds, so it refuses one that is set so.
abstract interface class FollowsFolderLinks {
  bool get followFolderLinks;
}

/// Throws a [StateError] when one of [parts] follows links to folders.
void refuseFolderLinks(Iterable<Object> parts) {
  if (parts.any((x) => x is FollowsFolderLinks && x.followFolderLinks)) {
    throw StateError('A folder pass never follows links to folders');
  }
}

/// What the engine learns from this device's disk.
abstract interface class LocalFileFacts {
  /// Whether something is at [path].
  Future<FilePresence> presence(String path);

  /// Whether the regular file at [path] can be opened for reading; false for
  /// anything else, a link included. Reads none of it.
  Future<bool> canRead(String path);

  /// Whether [a] and [b] are one regular file, reached by two paths. False
  /// when that can't be told, or either is no regular file (a link included).
  Future<bool> sameFile(String a, String b);

  /// The MD5 of the regular file at [path], read as a stream, with its size
  /// and time. A file that is gone reads [FileHashAbsent]; one that can't be
  /// read, or is not a regular file (a link included), [FileHashUnreadable].
  Future<FileHash> md5(String path);

  /// The size and time of the regular file at [path], read without its
  /// bytes, so that a large file (a memory card) isn't hashed again while
  /// they still match the item's file check, when that check can be
  /// trusted ([FileChecked]). The same time as [md5] gives.
  /// A file it may not read still has a size and a time: reading it is
  /// [md5]'s job. Anything but a regular file (a link included) gives
  /// [FileCheckUnreadable], as for [md5].
  Future<FileCheck> check(String path);

  /// Whether the file at [path] is done being written: hashed, then, after
  /// the settle delay timed from the end of that hash, hashed again, with
  /// its time and size read before the first hash and after the second.
  /// Settled only when nothing changed; any change, even one that keeps the
  /// size, reads as still being written. An empty file never settles: an
  /// emulator often creates its save empty before writing it. Only a
  /// regular file is read, as for [md5].
  Future<FileSettle> settled(String path);

  /// The core that wrote the save state at [path]
  /// (`RetroArchStateSignature.token`), read from the state's head only.
  /// Null when that can't be told: a core the bytes don't name, a file that
  /// isn't a RetroArch state, one that can't be read, or anything but a
  /// regular file. Null is "no opinion", never "another core".
  Future<String?> stateCore(String path);

  /// The files under [folder], and its subfolders when [recursive]. Links
  /// to files are listed, not followed. Links to folders are followed only
  /// where the implementation is set to: each file is then listed under the
  /// path it was reached by, and a folder reached twice is listed once.
  Future<FolderScan> scan(String folder, {bool recursive = true});
}

/// What listing a folder showed.
enum FolderProbe {
  /// It is there, whether or not it may be listed.
  there,

  /// It is surely missing.
  missing,

  /// It can't be told.
  unknown,
}

/// Whether [path], which was not found, is surely absent: the rule every
/// [LocalFileFacts] follows. Walking up from its folder ([probe] tells
/// whether each is there):
///
/// * the first folder that is there decides. When it holds volumes
///   ([isVolumeHolder]), what is missing is a volume (a card that isn't
///   mounted), and the path is unknown; otherwise it is absent;
/// * a missing folder that holds volumes is unknown at once: what is under
///   it can't be told, so the walk never climbs past it;
/// * a folder that can't be told, or no folder there at all, is unknown.
Future<FilePresence> presenceOfMissing(
  String path, {
  required Future<FolderProbe> Function(String folder) probe,
  required bool Function(String folder) isVolumeHolder,
  p.Context? context,
}) async {
  final ctx = context ?? p.context;
  var folder = ctx.dirname(path);
  for (;;) {
    switch (await probe(folder)) {
      case FolderProbe.there:
        return isVolumeHolder(folder)
            ? const FileUnknown()
            : const FileAbsent();
      case FolderProbe.unknown:
        return const FileUnknown();
      case FolderProbe.missing:
        if (isVolumeHolder(folder)) return const FileUnknown();
        final above = ctx.dirname(folder);
        if (above == folder) return const FileUnknown();
        folder = above;
    }
  }
}

/// Whether the POSIX [folder] is where volumes are mounted, so that a
/// missing folder right under it is a missing volume: `/` itself,
/// `/storage`, `/storage/emulated`, `/mnt`, `/mnt/media_rw`, `/mnt/user`,
/// `/media`, `/run/media` and `/Volumes`, and, for the user [userName],
/// `/media/<userName>` and `/run/media/<userName>`. Any other folder in
/// `/media` or `/run/media` is a volume (some systems mount a card there by
/// its label), not a place volumes are mounted.
bool isPosixVolumeHolder(String folder, {String? userName}) {
  final f = p.posix.normalize(folder);
  const holders = {
    '/',
    '/storage',
    '/storage/emulated',
    '/mnt',
    '/mnt/media_rw',
    '/mnt/user',
    '/media',
    '/run/media',
    '/Volumes',
  };
  if (holders.contains(f)) return true;
  if (userName == null || userName.isEmpty) {
    // With no user name known, a folder straight under these may be the
    // user's folder of mounted volumes: "can't be told" is safer than
    // "absent" for a card that isn't there.
    final parent = p.posix.dirname(f);
    return parent == '/media' || parent == '/run/media';
  }
  return f == '/media/$userName' || f == '/run/media/$userName';
}
