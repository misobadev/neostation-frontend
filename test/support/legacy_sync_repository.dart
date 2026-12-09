import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'package:neostation/data/datasources/sqlite_service.dart';

/// `SyncRepository` exactly as it was before NeoSync moved to the save-sync
/// record (NEO-320, upstream `df6c372b`), frozen for the parity test: every
/// provider's records in `app_neo_sync_state`, through the `SqliteService`
/// functions RomM still uses. Only the class name and this comment differ.
/// Not to be changed: it is what the new facade is compared with.
class LegacySyncRepository {
  /// Persists local synchronization state for a file under [provider].
  ///
  /// [remoteRevision] is the NeoSync revision the file now matches. Leaving
  /// it out clears it, which is always safe: NeoSync then uses [fileHash] as
  /// the base.
  ///
  /// [seenCloudHash] is a cloud version of the file this device looked at
  /// and left alone, and [seenLocalToken] the core that wrote this device's
  /// state then (see [recordCloudVersionSeen]). Leaving them out clears them,
  /// which is also safe: at worst that version is fetched once more.
  static Future<void> saveSyncState(
    String provider,
    String filePath,
    int localModifiedAt,
    int cloudUpdatedAt,
    int fileSize, {
    String? fileHash,
    int? remoteRevision,
    String? seenCloudHash,
    String? seenLocalToken,
  }) => SqliteService.saveSyncState(
    provider,
    filePath,
    localModifiedAt,
    cloudUpdatedAt,
    fileSize,
    fileHash: fileHash,
    remoteRevision: remoteRevision,
    seenCloudHash: seenCloudHash,
    seenLocalToken: seenLocalToken,
  );

  /// Retrieves the recorded synchronization state for [provider]'s copy of a
  /// specific file path.
  static Future<Map<String, dynamic>?> getSyncState(
    String provider,
    String filePath,
  ) => SqliteService.getSyncState(provider, filePath);

  /// [provider]'s record of the save at [filePath], kept under the path as
  /// listed or, where a download placed by the resolver recorded it,
  /// normalised: the listed one first.
  static Future<Map<String, dynamic>?> getSyncRecord(
    String provider,
    String filePath,
  ) async {
    final normalised = p.normalize(p.absolute(filePath));
    for (final key in {filePath, normalised}) {
      final record = await getSyncState(provider, key);
      if (record != null) return record;
    }
    return null;
  }

  /// Records that [provider] looked at the cloud version of the save state
  /// at [filePath] whose bytes hash to [cloudHash] and left it alone: another
  /// core wrote it, and the one that wrote this device's state
  /// ([localToken]) can't load it.
  ///
  /// The rest of the record stays as it was, so the state still reads as
  /// changed here, or not, as before; [cloudUpdatedAt], given for a cloud
  /// copy listed with no checksum, moves the cloud time seen forward to it
  /// (never back), as that time is then all that tells its versions apart.
  /// Without a record the state was never synced here, and is recorded with
  /// no time and no hash, so it still reads as changed here and goes up.
  ///
  /// Written into each record kept for the state, under the path given or
  /// the normalised one, so whichever a sync reads holds it. A blank record
  /// is added under the path given only when there is none: next to an
  /// existing one, it would be read first and make the state look changed
  /// here.
  static Future<void> recordCloudVersionSeen(
    String provider,
    String filePath,
    String cloudHash, {
    required String localToken,
    int? cloudUpdatedAt,
  }) async {
    final normalised = p.normalize(p.absolute(filePath));
    final records = <String, Map<String, dynamic>?>{};
    for (final key in {filePath, normalised}) {
      final record = await getSyncState(provider, key);
      if (record != null) records[key] = record;
    }
    if (records.isEmpty) records[filePath] = null;
    for (final MapEntry(:key, value: record) in records.entries) {
      final cloudTime = (record?['cloud_updated_at'] as int?) ?? 0;
      await saveSyncState(
        provider,
        key,
        (record?['local_modified_at'] as int?) ?? 0,
        cloudUpdatedAt != null && cloudUpdatedAt > cloudTime
            ? cloudUpdatedAt
            : cloudTime,
        (record?['file_size'] as int?) ?? 0,
        fileHash: record?['file_hash'] as String?,
        remoteRevision: record?['remote_revision'] as int?,
        seenCloudHash: cloudHash,
        seenLocalToken: localToken,
      );
    }
  }

  /// Sets [provider]'s record of the save at [filePath] to the file as it is
  /// now (its time, size and MD5) with no cloud copy seen (0): the file
  /// reads as unchanged here, and any cloud copy as newer. Written under the
  /// path given and, where a record is kept there too, the normalised one
  /// (both providers read either). Does nothing when the file is gone, or
  /// when [expectedHash] is given and the file no longer hashes to it (it
  /// changed since the caller looked: whatever it holds now syncs as usual),
  /// or when it is written while being read.
  ///
  /// For a save the emulator wrote back over a launch's download: the next
  /// launch downloads the cloud copy again, and nothing uploads the file.
  /// Returns whether the record was written.
  static Future<bool> resetToFile(
    String provider,
    String filePath, {
    String? expectedHash,
    @visibleForTesting Future<void> Function()? afterHash,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) return false;
    // Its time and size before and after the hash: one written meanwhile
    // (the emulator saving) isn't recorded with the old bytes' hash.
    final stat = await file.stat();
    final hash = (await md5.bind(file.openRead()).first).toString();
    if (expectedHash != null && hash != expectedHash) return false;
    await afterHash?.call();
    final after = await file.stat();
    if (after.modified != stat.modified || after.size != stat.size) {
      return false;
    }
    for (final key in await _recordKeys(provider, filePath)) {
      await saveSyncState(
        provider,
        key,
        stat.modified.millisecondsSinceEpoch,
        0,
        stat.size,
        fileHash: hash,
      );
    }
    return true;
  }

  /// Sets [provider]'s record of the save at [filePath] to "changed here and
  /// in the cloud": no time, no hash and no cloud copy seen. The next sync
  /// takes its usual way for a save changed on both sides: this device's copy
  /// goes up, and the cloud's is kept first as a dated copy in Save history.
  ///
  /// For a save that held changes made here, not yet synced, when a launch
  /// downloaded the cloud's copy over it, and that the emulator then wrote
  /// back: the download moved the record to the cloud's copy, which would
  /// make the write-back read as a plain change and upload over the cloud's
  /// copy without keeping it. Nothing is done when there is no record.
  /// Returns whether a record was written.
  static Future<bool> markChangedOnBothSides(
    String provider,
    String filePath,
  ) async {
    var written = false;
    for (final key in await _recordKeys(provider, filePath)) {
      final record = await getSyncState(provider, key);
      if (record == null) continue;
      await saveSyncState(
        provider,
        key,
        0,
        0,
        (record['file_size'] as int?) ?? 0,
      );
      written = true;
    }
    return written;
  }

  /// The keys [provider]'s record of [filePath] is kept under: the path
  /// given and, where a record is kept there too, the normalised one.
  static Future<Set<String>> _recordKeys(
    String provider,
    String filePath,
  ) async {
    final normalised = p.normalize(p.absolute(filePath));
    return {
      filePath,
      if (normalised != filePath &&
          await getSyncState(provider, normalised) != null)
        normalised,
    };
  }

  /// Whether [provider] is known to have no record of the save at
  /// [filePath], under its path as listed or as a download placed by the
  /// resolver records it (normalised). False when the record can't be read:
  /// a failed read is no proof the save was never synced here.
  static Future<bool> knownNeverSynced(String provider, String filePath) =>
      SqliteService.hasNoSyncState(provider, {
        filePath,
        p.normalize(p.absolute(filePath)),
      });
}
