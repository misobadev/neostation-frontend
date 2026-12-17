import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../../utils/cloud_copy_backup_name.dart';
import '../../utils/kept_save_copy.dart' as kept;
import '../../utils/kept_save_copy.dart' show KeptCopySource;

/// What keeping a copy did.
sealed class KeepCopyResult {
  const KeepCopyResult();
}

/// The copy was written at [path].
final class CopyWritten extends KeepCopyResult {
  const CopyWritten(this.path);

  final String path;
}

/// A copy already at [path] holds the same bytes, so nothing was written.
final class CopyReused extends KeepCopyResult {
  const CopyReused(this.path);

  final String path;
}

/// Nothing was written: [reason] says why.
final class CopyNotWritten extends KeepCopyResult {
  const CopyNotWritten(this.reason);

  final CopyRefusal reason;
}

/// Why a copy was not written.
enum CopyRefusal {
  /// A link, or something other than a file, has the copy's name, or was
  /// swapped in there once the copy was created.
  notAFile,

  /// Every name the copy may take holds other bytes.
  nameTaken,

  /// The save to copy is not a regular file: a link, a folder, a pipe, or
  /// nothing.
  saveNotAFile,

  /// The copy's name would not read back as this save's copy of its kind
  /// (the save's own name looks like a kept copy's), so Save history would
  /// list it as something else.
  nameMisread,
}

/// The copies the save sync engine keeps beside a save before it replaces a
/// side, each listed in Save history, under one interface for both
/// providers. Each provider keeps its own names, the ones older builds
/// already skip and its Save history lists ([sources]).
///
/// Every copy is created exclusively, so a link at its name is never
/// written through and an existing copy is never written over. It is then
/// filled through one handle (`fillCreatedCopy`): something swapped in at
/// the name after the create is left as it is, and nothing is written. A
/// link that points nowhere, swapped in between the create and that open,
/// can still have an empty file created where it points: closing that needs
/// an open that follows no link, which `dart:io` doesn't offer. A copy cut
/// short is removed, and the error rethrown: the caller then replaces
/// nothing. The slots (the launch copy, the before-download copy) replace
/// their own earlier file, never a link.
///
/// Where no bytes are given, the save is read only when it is a regular
/// file, never through a link.
abstract interface class KeptCopyWriter {
  /// The sources the copies this writer keeps are listed under.
  Set<KeptCopySource> get sources;

  /// Keeps the server's copy of the save at [savePath], [bytes], before this
  /// device's copy is written over it on the server.
  ///
  /// [copyTime] (milliseconds since the epoch) is the time NeoSync's name
  /// holds, the one its old code names the copy by: the cloud copy's file
  /// time (`NeoSyncFile.fileModifiedAtTimestamp`), so one cloud version
  /// always gets one name. RomM names the copy by this device's clock, as
  /// its old code does, and doesn't use it.
  Future<KeepCopyResult> keepServerCopy(
    String savePath,
    List<int> bytes, {
    int? copyTime,
  });

  /// Keeps this device's save at [savePath] (its [bytes], or read from it)
  /// before the server's copy replaces it. Tidied away in time, as kept
  /// copies are.
  Future<KeepCopyResult> keepDeviceCopy(String savePath, {List<int>? bytes});

  /// Keeps this device's save at [savePath] before a first meeting lets the
  /// server's copy replace it. Never removed for being one too many.
  Future<KeepCopyResult> keepFirstSyncCopy(String savePath, {List<int>? bytes});

  /// Keeps the server's copy, [bytes], that a launch wrote over the save at
  /// [savePath] while its game may have been open: one per save, replacing
  /// the last.
  Future<KeepCopyResult> keepLaunchCopy(String savePath, List<int> bytes);

  /// Writes this device's save at [savePath] (its [bytes], or read from it)
  /// as the copy kept before a download over it, in the save's one
  /// before-download slot, which the next download replaces. Once the
  /// download is written, [commitBeforeDownloadCopy] puts it in place; when
  /// the download doesn't happen, [discardBeforeDownloadCopy] removes it.
  Future<KeepCopyResult> stageBeforeDownloadCopy(
    String savePath, {
    List<int>? bytes,
  });

  /// Puts the copy staged at [stagedPath] in place as the before-download
  /// copy of the save at [savePath], and returns where it is. Throws an
  /// [ArgumentError] for a path [stageBeforeDownloadCopy] doesn't stage
  /// that save's copy at.
  Future<String> commitBeforeDownloadCopy(String savePath, String stagedPath);

  /// Removes the copy staged at [stagedPath] for the save at [savePath], if
  /// it is not yet in place. Any other path is left alone.
  Future<void> discardBeforeDownloadCopy(String savePath, String stagedPath);
}

/// [KeptCopyWriter] with NeoSync's names:
///
/// * the server's copy: `<save>.cloud-<copy time>.neosync.bak`
///   ([cloudCopyBackupPath]). Never with an attempt number, which would read
///   as another save's copy. When that name is taken, a copy there with the
///   same bytes is reused; else the name tagged with the bytes' MD5 is used;
///   else nothing is written. A copy cut short at the tagged name (the app
///   stopped while writing it) holds other bytes, so later passes for that
///   cloud version find both names taken and keep nothing, until it is
///   removed;
/// * this device's copy: `<save>.local-<time>[-N].neosync.bak`;
/// * the first-sync copy: `<save>.first-<time>[-N].neosync.bak`;
/// * the launch copy: `<save>.cloud-launch.neosync.bak`;
/// * the before-download copy: the slot `<save>.neosync.bak`, written at
///   once, as today. Its staged copy is already in place, so discarding it
///   leaves it: the slot it replaced is gone either way, and it holds the
///   save's own bytes.
class NeoSyncKeptCopyWriter implements KeptCopyWriter {
  NeoSyncKeptCopyWriter({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  @override
  Set<KeptCopySource> get sources => kept.neoSyncKeptCopySources;

  @override
  Future<KeepCopyResult> keepServerCopy(
    String savePath,
    List<int> bytes, {
    int? copyTime,
  }) async {
    final checksum = crypto.md5.convert(bytes).toString();
    // The time's name first; without a usable time both are the checksum's.
    final names = {
      cloudCopyBackupPath(savePath, modifiedAt: copyTime, checksum: checksum),
      cloudCopyBackupPath(savePath, modifiedAt: null, checksum: checksum),
    };
    for (final name in names) {
      if (await _createOnce(name)) return _fill(name, bytes);
      if (await _holds(name, bytes)) return CopyReused(name);
    }
    return const CopyNotWritten(CopyRefusal.nameTaken);
  }

  @override
  Future<KeepCopyResult> keepDeviceCopy(String savePath, {List<int>? bytes}) =>
      _keepDated(
        savePath,
        bytes,
        (content) =>
            kept.keepLocalCopy(savePath, now: _clock(), bytes: content),
      );

  @override
  Future<KeepCopyResult> keepFirstSyncCopy(
    String savePath, {
    List<int>? bytes,
  }) => _keepDated(
    savePath,
    bytes,
    (content) =>
        kept.keepFirstSyncCopy(savePath, now: _clock(), bytes: content),
  );

  @override
  Future<KeepCopyResult> keepLaunchCopy(String savePath, List<int> bytes) =>
      _writeSlot(savePath, kept.neoSyncLaunchCopyPath(savePath), bytes);

  @override
  Future<KeepCopyResult> stageBeforeDownloadCopy(
    String savePath, {
    List<int>? bytes,
  }) async {
    final content = bytes ?? await _readSave(savePath);
    if (content == null) return const CopyNotWritten(CopyRefusal.saveNotAFile);
    return _writeSlot(savePath, '$savePath${kept.keptCopyEnding}', content);
  }

  @override
  Future<String> commitBeforeDownloadCopy(
    String savePath,
    String stagedPath,
  ) async {
    if (stagedPath != '$savePath${kept.keptCopyEnding}') {
      throw ArgumentError.value(stagedPath, 'stagedPath', 'Not this slot');
    }
    return stagedPath;
  }

  @override
  Future<void> discardBeforeDownloadCopy(
    String savePath,
    String stagedPath,
  ) async {}
}

/// [KeptCopyWriter] with RomM's names:
///
/// * the server's copy: `<save>.romm-conflict-<local time>[-N]`, which with
///   an attempt number still reads as a conflict copy, with no time;
/// * this device's copy: `<save>.romm-local-<local time>[-N]`;
/// * the first-sync copy: `<save>.first-<time>[-N].neosync.bak`, as
///   NeoSync's;
/// * the launch copy: `<save>.romm-conflict-launch`;
/// * the before-download copy: staged at `<save>.romm-local-last.new`, then
///   renamed over the slot `<save>.romm-local-last` once the download is
///   written, so a download that never happens takes nothing from the slot.
class RommKeptCopyWriter implements KeptCopyWriter {
  RommKeptCopyWriter({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  @override
  Set<KeptCopySource> get sources => kept.rommKeptCopySources;

  @override
  Future<KeepCopyResult> keepServerCopy(
    String savePath,
    List<int> bytes, {
    int? copyTime,
  }) async {
    final at = _clock();
    final path = await kept.createExclusively(
      (attempt) => kept.rommConflictCopyPath(savePath, at, attempt: attempt),
    );
    return _fill(path, bytes);
  }

  @override
  Future<KeepCopyResult> keepDeviceCopy(String savePath, {List<int>? bytes}) =>
      _keepDated(
        savePath,
        bytes,
        (content) =>
            kept.keepRommLocalCopy(savePath, now: _clock(), bytes: content),
      );

  @override
  Future<KeepCopyResult> keepFirstSyncCopy(
    String savePath, {
    List<int>? bytes,
  }) => _keepDated(
    savePath,
    bytes,
    (content) =>
        kept.keepFirstSyncCopy(savePath, now: _clock(), bytes: content),
  );

  @override
  Future<KeepCopyResult> keepLaunchCopy(String savePath, List<int> bytes) =>
      _writeSlot(savePath, kept.rommLaunchCopyPath(savePath), bytes);

  @override
  Future<KeepCopyResult> stageBeforeDownloadCopy(
    String savePath, {
    List<int>? bytes,
  }) async {
    if (!_readsBack(savePath, kept.rommLocalSlotPath(savePath))) {
      return const CopyNotWritten(CopyRefusal.nameMisread);
    }
    final staging = kept.rommLocalSlotStagingPath(savePath);
    final type = await FileSystemEntity.type(staging, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound) {
      return const CopyNotWritten(CopyRefusal.notAFile);
    }
    final content = bytes ?? await _readSave(savePath);
    if (content == null) return const CopyNotWritten(CopyRefusal.saveNotAFile);
    try {
      return CopyWritten(
        await kept.stageRommLocalSlot(savePath, bytes: content),
      );
    } on kept.KeptCopySwapped {
      return const CopyNotWritten(CopyRefusal.notAFile);
    }
  }

  @override
  Future<String> commitBeforeDownloadCopy(
    String savePath,
    String stagedPath,
  ) async {
    if (stagedPath != kept.rommLocalSlotStagingPath(savePath)) {
      throw ArgumentError.value(stagedPath, 'stagedPath', 'Not this slot');
    }
    return kept.commitRommLocalSlot(savePath, stagedPath);
  }

  @override
  Future<void> discardBeforeDownloadCopy(
    String savePath,
    String stagedPath,
  ) async {
    // Only the staged copy, never the slot or anything else.
    if (stagedPath != kept.rommLocalSlotStagingPath(savePath)) return;
    if (await FileSystemEntity.type(stagedPath, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    await _deleteQuietly(stagedPath);
  }
}

/// Keeps a dated copy with [keep], from [bytes] or the save's own bytes.
Future<KeepCopyResult> _keepDated(
  String savePath,
  List<int>? bytes,
  Future<String> Function(List<int> content) keep,
) async {
  final content = bytes ?? await _readSave(savePath);
  if (content == null) return const CopyNotWritten(CopyRefusal.saveNotAFile);
  try {
    return CopyWritten(await keep(content));
  } on kept.KeptCopySwapped {
    return const CopyNotWritten(CopyRefusal.notAFile);
  }
}

/// The bytes of the save at [savePath], or null when it is not a regular
/// file (a link is never read through). A link swapped in after the check
/// is read through: `dart:io` has no open that follows no link.
Future<List<int>?> _readSave(String savePath) async {
  if (await FileSystemEntity.type(savePath, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  return File(savePath).readAsBytes();
}

/// Whether the slot at [slotPath] reads back as the save at [savePath]'s
/// own slot: its plain before-download copy, or its launch copy.
bool _readsBack(String savePath, String slotPath) {
  final name = kept.parseKeptCopyPath(slotPath);
  if (name == null || name.firstSync || name.stampedAt != null) return false;
  if (!p.equals(name.savePath, savePath)) return false;
  return switch (name.source) {
    KeptCopySource.beforeDownload ||
    KeptCopySource.rommBeforeDownload => !name.launch,
    KeptCopySource.otherDevice || KeptCopySource.serverConflict => name.launch,
    _ => false,
  };
}

/// Writes [bytes] as the one copy at [slotPath] of the save at [savePath],
/// replacing the file there, never a link or anything else, and never under
/// a name that would read back as something else.
Future<KeepCopyResult> _writeSlot(
  String savePath,
  String slotPath,
  List<int> bytes,
) async {
  if (!_readsBack(savePath, slotPath)) {
    return const CopyNotWritten(CopyRefusal.nameMisread);
  }
  return await kept.writeLaunchCopy(slotPath, bytes)
      ? CopyWritten(slotPath)
      : const CopyNotWritten(CopyRefusal.notAFile);
}

/// Creates [path] exclusively: false, creating nothing, when something (a
/// link included) already has the name. Any other failure is rethrown.
Future<bool> _createOnce(String path) async {
  try {
    await File(path).create(exclusive: true);
    return true;
  } on FileSystemException {
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return false;
    }
    rethrow;
  }
}

/// Fills the copy just created at [path] with [bytes]. Something swapped in
/// at the name is left alone, and nothing written; a copy cut short is
/// removed, and the error rethrown.
Future<KeepCopyResult> _fill(String path, List<int> bytes) async {
  try {
    await kept.fillCreatedCopy(path, bytes);
    return CopyWritten(path);
  } on kept.KeptCopySwapped {
    return const CopyNotWritten(CopyRefusal.notAFile);
  } catch (_) {
    await _deleteQuietly(path);
    rethrow;
  }
}

/// Whether [path] is a file, not a link, holding exactly [bytes].
Future<bool> _holds(String path, List<int> bytes) async {
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    return false;
  }
  try {
    final file = File(path);
    if (await file.length() != bytes.length) return false;
    final held = await crypto.md5.bind(file.openRead()).first;
    return held == crypto.md5.convert(bytes);
  } on FileSystemException {
    return false;
  }
}

Future<void> _deleteQuietly(String path) async {
  try {
    await File(path).delete();
  } on FileSystemException {
    // Nothing more to undo.
  }
}
