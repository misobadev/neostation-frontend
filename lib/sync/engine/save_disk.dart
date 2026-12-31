/// How the run of one game's pass (`game_pass_run.dart`) writes to this
/// device's disk, as an interface: it touches the disk only through this,
/// the file facts (`LocalFileFacts`) and the kept copies
/// (`KeptCopyWriter`), so it can be tested on simulated devices.
///
/// **Only regular files.** Nothing here reads, writes or renames through a
/// link at a file's path (the folder it is in may be a link), and nothing
/// replaces a folder, a pipe or a link: such a thing at a path is refused,
/// and left as it is.
///
/// **Only the run's own files are removed.** A download's side file
/// ([discardSide]) and a copy the run has just kept ([discardFreshCopy]),
/// each only when it is a plain file under its own kind of name. A save is
/// never removed: it is only ever replaced, by [replace], with a download
/// the run has checked.
library;

import 'dart:io';
import 'dart:typed_data';

import '../../utils/kept_save_copy.dart' show KeptCopySource;

/// A regular file's bytes, as read in one go, and its time then.
final class DiskFileRead {
  const DiskFileRead(this.bytes, this.fileTime);

  final Uint8List bytes;

  /// The file's time, in milliseconds since the epoch, read as
  /// `LocalFileFacts` reads it.
  final int fileTime;

  int get size => bytes.length;
}

/// What the run writes to this device's disk.
abstract interface class SaveDisk {
  /// The bytes of the regular file at [path], read without following a
  /// link, and its time. Null when it is anything else (a link, a folder, a
  /// pipe, nothing), can't be read, or changed while it was read.
  Future<DiskFileRead?> readRegular(String path);

  /// The file at [path] for a transport to upload, named as it is: only a
  /// regular file, never a link, anything else or a URI (`content://`).
  /// Null otherwise.
  Future<File?> uploadSource(String path);

  /// Writes [bytes] to the side file of the save at [target]
  /// (`neoSyncPartialPath`), created exclusively and filled through the
  /// handle just created, and flushed. A side file left by an earlier run
  /// cut short is removed first, but only when it is a plain file.
  ///
  /// Returns the side file's path; null, having written nothing, when
  /// something other than a plain file has its name (or was swapped in
  /// there). Throws a [FileSystemException] when the write fails, the side
  /// file it made removed.
  Future<String?> writeSide(String target, List<int> bytes);

  /// Renames the side file at [sidePath] over [target], which holds a
  /// regular file or nothing. False, having changed nothing, when [target]
  /// holds anything else (a link, a folder, a pipe), or [sidePath] is not a
  /// plain side file. Throws a [FileSystemException] when the rename fails.
  Future<bool> replace(String sidePath, String target);

  /// Removes the side file at [sidePath], only when it is a plain file
  /// named as a side file. Whether it was removed.
  Future<bool> discardSide(String sidePath);

  /// Removes the copy the run has just kept at [copyPath], before any
  /// download over its save was tried, only when it is a plain file named
  /// as a kept copy. Whether it was removed.
  Future<bool> discardFreshCopy(String copyPath);

  /// Makes [folder] where a new save goes (with the folders above it), when
  /// it isn't there. Whether it is a folder now. A link to a folder counts
  /// only where the implementation is set to follow folder links; a link to
  /// a file or to nothing never does, and nothing is made through it.
  Future<bool> ensureFolder(String folder);

  /// Tidies the kept copies of the save at [savePath] from [sources]
  /// (`tidyKeptCopies`), [justKept] first. Never throws.
  Future<void> tidy(
    String savePath, {
    required Set<KeptCopySource> sources,
    required Set<String> justKept,
  });
}
