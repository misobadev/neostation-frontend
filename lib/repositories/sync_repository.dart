import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../data/datasources/sqlite_service.dart';
import '../models/sync_record.dart';
import '../services/logger_service.dart';
import '../sync/engine/sync_scope.dart';
import 'sync_record_repository.dart';

/// Answers which NeoSync account this session's sync records belong to: the
/// signed-in user's, or null when that can't be told (signed out, or a token
/// kept for the session only and gone since).
typedef NeoSyncAccountResolver = Future<SyncScope?> Function();

/// Repository for cloud save synchronization state.
///
/// State is keyed on ([provider], filePath): every record is owned by the
/// sync provider that wrote it, so RomM and NeoSync never overwrite each
/// other's recorded cloud timestamps for the same local file.
///
/// **Where the records are (NEO-320).** RomM's are rows of
/// `app_neo_sync_state`, as before. NeoSync's are in the save-sync record
/// ([SyncRecordRepository]): one item per file, found by its key, and a
/// remote per NeoSync account. The calls and the map they read stay as they
/// were, so NeoSync's own logic is unchanged; the map's keys are the old
/// row's, from the remote: `local_modified_at`, `file_size` and
/// `cloud_updated_at` are its synced file time, size and cloud time,
/// `file_hash` and `remote_revision` its base hash and revision, and
/// `seen_cloud_hash`/`seen_local_token` its seen hash and token. A write
/// replaces those fields whole, as a row was replaced (an omitted revision
/// or seen version is cleared); it never touches the item's own file check,
/// nor the remote's server id, server time and state, which only the engine
/// sets.
///
/// For NeoSync:
///
/// - **Account.** A record is read from the remote of the account
///   [registerNeoSyncAccount]'s resolver answers, or, when that account has
///   none, from the remote made while no account was known (copied from
///   `app_neo_sync_state` by migration v205); the next write by the account
///   claims that one, rather than adding a second. Another account therefore
///   meets each save the first account has written since for the first
///   time, and finds the first account's records untouched; a copied record
///   no account has written yet is read, and then claimed, by whichever
///   account writes it first. While the resolver answers null, records are read
///   from the unscoped remote only, and nothing is written: a write reports
///   it wasn't made. With no resolver registered (tests, a dual-screen
///   device's second engine), records are read and written unscoped.
/// - **Spellings.** Spellings of one file (`/sdcard/…` and
///   `/storage/emulated/0/…`, or a path and its normalised form) share one
///   item, so they read and write one record. Where two records were kept
///   for such a file, the copy kept the one written last. Under a key that
///   can't tell files apart (two items, or one that may be another file),
///   the item whose path is the one asked, letter case kept, holds the
///   record, and a write with no such item adds one beside the others.
/// - **Errors.** A read that fails answers null ("never synced"), as before,
///   and [knownNeverSynced] false; a failed write is logged and not thrown.
///   [resetToFile], [markChangedOnBothSides] and [recordCloudVersionSeen]
///   return false when a write failed or was skipped, for RomM too.
class SyncRepository {
  static const String _neoSync = SyncRecordRepository.neoSync;

  static NeoSyncAccountResolver? _neoSyncAccount;

  /// Registers how NeoSync's records find their account: `main` registers
  /// `AuthService.syncScope`. Null unregisters it, which makes NeoSync's
  /// records unscoped again.
  static void registerNeoSyncAccount(NeoSyncAccountResolver? resolver) =>
      _neoSyncAccount = resolver;

  /// The account NeoSync's records are written under now. `known` is false
  /// while a resolver is registered and tells no account (offline before any
  /// sign-in was confirmed, signed out): nothing is written then. `key` is
  /// the account's `SyncScope.key`, or null when known but unscoped (no
  /// resolver registered). A launch download records `key` when `known`,
  /// and the check of launch downloads acts on it only under that account.
  static Future<({bool known, String? key})> neoSyncRecordAccount() async {
    final account = await _NeoSyncRecords._account();
    return (known: account.known, key: account.scope?.key);
  }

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
  }) async {
    await _save(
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
  }

  /// [saveSyncState], returning whether the record was written: false when
  /// the write failed (logged) or, for NeoSync, was skipped as no account is
  /// known.
  static Future<bool> _save(
    String provider,
    String filePath,
    int localModifiedAt,
    int cloudUpdatedAt,
    int fileSize, {
    String? fileHash,
    int? remoteRevision,
    String? seenCloudHash,
    String? seenLocalToken,
  }) => provider == _neoSync
      ? _NeoSyncRecords.save(
          filePath,
          localModifiedAt,
          cloudUpdatedAt,
          fileSize,
          fileHash: fileHash,
          remoteRevision: remoteRevision,
          seenCloudHash: seenCloudHash,
          seenLocalToken: seenLocalToken,
        )
      : SqliteService.saveSyncState(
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
  /// specific file path. Null when there is none, and when it can't be read.
  ///
  /// NeoSync's is found by the file's key, so any spelling of the file finds
  /// it (see the class's notes).
  static Future<Map<String, dynamic>?> getSyncState(
    String provider,
    String filePath,
  ) async {
    if (provider != _neoSync) {
      return SqliteService.getSyncState(provider, filePath);
    }
    try {
      return await _NeoSyncRecords.read(filePath);
    } on SyncRecordException {
      // Logged by the record's repository. As before, a record that can't
      // be read reads as none.
      return null;
    }
  }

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
  /// here. NeoSync's spellings of one file share one record.
  ///
  /// Returns whether every record was written.
  static Future<bool> recordCloudVersionSeen(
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
    var written = true;
    for (final MapEntry(:key, value: record) in records.entries) {
      final cloudTime = (record?['cloud_updated_at'] as int?) ?? 0;
      written &= await _save(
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
    return written;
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
  /// Returns whether the record was written: false when a write failed or
  /// was skipped, so a caller that would forget the save keeps it to try
  /// again.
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
    var written = true;
    for (final key in await _recordKeys(provider, filePath)) {
      written &= await _save(
        provider,
        key,
        stat.modified.millisecondsSinceEpoch,
        0,
        stat.size,
        fileHash: hash,
      );
    }
    return written;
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
  /// Returns whether a record was written, and every one found: false when
  /// there was none, or a write failed or was skipped.
  static Future<bool> markChangedOnBothSides(
    String provider,
    String filePath,
  ) async {
    var found = false;
    var written = true;
    for (final key in await _recordKeys(provider, filePath)) {
      final record = await getSyncState(provider, key);
      if (record == null) continue;
      found = true;
      written &= await _save(
        provider,
        key,
        0,
        0,
        (record['file_size'] as int?) ?? 0,
      );
    }
    return found && written;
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
  static Future<bool> knownNeverSynced(String provider, String filePath) async {
    final paths = {filePath, p.normalize(p.absolute(filePath))};
    if (provider != _neoSync) {
      return SqliteService.hasNoSyncState(provider, paths);
    }
    try {
      for (final path in paths) {
        if (await _NeoSyncRecords.read(path) != null) return false;
      }
      return true;
    } on SyncRecordException {
      return false;
    }
  }
}

/// NeoSync's records in the save-sync record, as [SyncRepository] reads and
/// writes them (see its notes).
class _NeoSyncRecords {
  static final _log = LoggerService.instance;

  static const String _provider = SyncRecordRepository.neoSync;

  /// The account to read and write under. [known] is false when a resolver
  /// is registered and can't tell it: nothing is written then. [scope] is
  /// null for unscoped.
  static Future<({bool known, SyncScope? scope})> _account() async {
    final resolver = SyncRepository._neoSyncAccount;
    if (resolver == null) return (known: true, scope: null);
    try {
      final scope = await resolver();
      if (scope != null && scope.provider != SyncScopeProvider.neoSync) {
        _log.w('NeoSync sync record: the account given is not NeoSync\'s');
        return (known: false, scope: null);
      }
      return (known: scope != null, scope: scope);
    } catch (e) {
      _log.w('NeoSync sync record: could not tell the account: $e');
      return (known: false, scope: null);
    }
  }

  /// The record of the file at [path] as the old row's map, or null when
  /// there is none. Throws a [SyncRecordException] when it can't be read.
  static Future<Map<String, dynamic>?> read(String path) async {
    final item = await SyncRecordRepository.findItemForSpelling(path);
    if (item == null) return null;
    final scope = (await _account()).scope;
    final remote =
        (scope == null
            ? null
            : await SyncRecordRepository.getRemote(
                item.id,
                _provider,
                scope,
              )) ??
        await SyncRecordRepository.getUnscopedRemote(item.id, _provider);
    if (remote == null) return null;
    return {
      'provider': _provider,
      'file_path': item.path,
      'local_modified_at': remote.syncedFileTime,
      'cloud_updated_at': remote.syncedCloudTime,
      'file_size': remote.syncedFileSize,
      'file_hash': remote.baseHash,
      'remote_revision': remote.baseRevision,
      'seen_cloud_hash': remote.seenHash,
      'seen_local_token': remote.seenLocalToken,
    };
  }

  /// Writes the record of the file at [path] under the account, which claims
  /// the unscoped remote when the account has none. Every field the old row
  /// held is replaced, as the old row was (an omitted revision or seen
  /// version is cleared); the server's id and the state are kept as they
  /// are, since only the engine sets them and these writes go on while the
  /// old provider code can still run beside it (phases D and E). Returns
  /// false, writing nothing, when the account can't be told, and when the
  /// write fails (logged).
  static Future<bool> save(
    String path,
    int localModifiedAt,
    int cloudUpdatedAt,
    int fileSize, {
    String? fileHash,
    int? remoteRevision,
    String? seenCloudHash,
    String? seenLocalToken,
  }) async {
    final account = await _account();
    if (!account.known) {
      _log.w(
        'NeoSync sync record not written: no NeoSync account is known '
        '(signed out, or not online since the app started)',
      );
      return false;
    }
    final scope = account.scope;
    try {
      final item = await SyncRecordRepository.findOrCreateItemForSpelling(path);
      // One transaction: the claim and the write, and only the old row's
      // fields, so an engine write in between is never undone.
      await SyncRecordRepository.saveProviderFields(
        SyncRemote(
          itemId: item.id,
          provider: _provider,
          scope: scope?.key ?? '',
          baseRevision: remoteRevision,
          baseHash: fileHash,
          seenHash: seenCloudHash,
          seenLocalToken: seenLocalToken,
          syncedFileTime: localModifiedAt,
          syncedFileSize: fileSize,
          syncedCloudTime: cloudUpdatedAt,
        ),
      );
      return true;
    } on SyncRecordException {
      // Logged by the record's repository. As before, a failed write is
      // not thrown.
      return false;
    }
  }
}
