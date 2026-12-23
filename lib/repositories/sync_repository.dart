import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../data/datasources/sqlite_service.dart';
import '../models/sync_record.dart';
import '../services/logger_service.dart';
import '../sync/engine/sync_record_facts.dart';
import '../sync/engine/sync_scope.dart';
import 'romm_link_scope_repository.dart';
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
/// **Where the records are.** Both providers' are in the save-sync record
/// ([SyncRecordRepository]; NeoSync's since NEO-320, RomM's since NEO-321):
/// one item per file, found by its key, and a remote per provider and
/// account; `app_neo_sync_state` is no longer written for either. The calls
/// and the map they read stay as they were, so each provider's own logic is
/// unchanged; the map's keys are the old row's, from the remote:
/// `local_modified_at`, `file_size` and `cloud_updated_at` are its synced
/// file time, size and cloud time, `file_hash` and `remote_revision` its
/// base hash and revision, and `seen_cloud_hash`/`seen_local_token` its seen
/// hash and token. A
/// NeoSync write replaces those fields whole, as a row was replaced (an
/// omitted revision or seen version is cleared); it never touches the
/// item's own file check, nor the remote's server id, server time and
/// state, which only the engine sets. A RomM write differs in two ways: it
/// keeps the remote's server time in step with the cloud time it records
/// (that time, or none for 0, "download again"), as the copy into the record
/// set it; and it leaves the base revision and the seen hash and token
/// alone, as the engine's: RomM never kept them. A revision or seen version
/// given for RomM is not written.
///
/// **The save sync engine's rows.** A remote the engine left only to wait
/// (its state, on a save never synced) reads as no record for both providers.
/// Beside an unscoped remote, the account's own still decides, as whenever it
/// has one: the unscoped one is not read in its place. It may be another
/// account's, whose base could make this device's copy look like the newer
/// one and send it up over the server's; "never synced" claims nothing. The
/// next write goes to the account's own remote too.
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
///
/// For RomM:
///
/// - **Account.** A record is read from the remote under exactly the scope
///   RomM's account check last recorded (`app_romm_link_scope`, through
///   [RommLinkScopeRepository]), or, when that account has none, from the
///   remote made while no account was recorded; the next write by the
///   account claims that one. Only the exact scope: one without a creation
///   time would otherwise match every account with its id. The check gives
///   an account's remotes that exact scope, and unscoped ones their account
///   ([RommLinkScopeRepository.adopt]), together with recording it. With no
///   account recorded yet, records are read and written unscoped, and the
///   first check claims them. No transaction holds the account and the
///   record together: a read that an account check overtook (the account
///   recorded after it ends is not the one it began with) is made once more
///   under the new one. A write is made once more only when the check
///   recorded the same account in another form, or an account where none
///   was, so it lands where the account reads it; a write overtaken by
///   another account's sign-in stays with the account it began under. An
///   unscoped remote such a write left behind is read by no account while
///   the account has its own, and goes with the account at the next switch.
/// - **Spellings** and **errors**: as for NeoSync. A recorded account that
///   can't be read, or is not a RomM account, reads as no record (and not as
///   known never synced), and nothing is written.
class SyncRepository {
  static const String _neoSync = SyncRecordRepository.neoSync;
  static const String _romm = SyncRecordRepository.romm;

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

  /// Called by RomM's reads and writes after they read the account, before
  /// they touch the record: lets a test run an account check in between.
  @visibleForTesting
  static Future<void> Function()? debugRommAfterAccountRead;

  /// The account RomM's records are written under now: `key` is the scope
  /// RomM's account check recorded (`RommAccount.scope`), or null while none
  /// is (records are then unscoped). `known` is false when it can't be read,
  /// or is not a RomM account: nothing is written then. A launch download
  /// records `key` when `known`, and the check of launch downloads acts on
  /// it only under that account (another form of its time only when both
  /// forms have one).
  static Future<({bool known, String? key})> rommRecordAccount() async {
    try {
      final scope = await _RommRecords._account();
      return (known: true, key: scope?.key);
    } on SyncRecordException {
      return (known: false, key: null);
    }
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
  /// the write failed (logged) or was skipped as the account can't be told
  /// (for NeoSync, none is known; for RomM, the one recorded can't be read).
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
  }) => switch (provider) {
    _neoSync => _NeoSyncRecords.save(
      filePath,
      localModifiedAt,
      cloudUpdatedAt,
      fileSize,
      fileHash: fileHash,
      remoteRevision: remoteRevision,
      seenCloudHash: seenCloudHash,
      seenLocalToken: seenLocalToken,
    ),
    _romm => _RommRecords.save(
      filePath,
      localModifiedAt,
      cloudUpdatedAt,
      fileSize,
      fileHash: fileHash,
    ),
    _ => SqliteService.saveSyncState(
      provider,
      filePath,
      localModifiedAt,
      cloudUpdatedAt,
      fileSize,
      fileHash: fileHash,
      remoteRevision: remoteRevision,
      seenCloudHash: seenCloudHash,
      seenLocalToken: seenLocalToken,
    ),
  };

  /// Retrieves the recorded synchronization state for [provider]'s copy of a
  /// specific file path. Null when there is none, and when it can't be read.
  ///
  /// It is found by the file's key, so any spelling of the file finds it
  /// (see the class's notes).
  static Future<Map<String, dynamic>?> getSyncState(
    String provider,
    String filePath,
  ) async {
    try {
      switch (provider) {
        case _neoSync:
          return await _NeoSyncRecords.read(filePath);
        case _romm:
          return await _RommRecords.read(filePath);
        default:
          return await SqliteService.getSyncState(provider, filePath);
      }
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
    final Future<Map<String, dynamic>?> Function(String path) read;
    switch (provider) {
      case _neoSync:
        read = _NeoSyncRecords.read;
      case _romm:
        read = _RommRecords.read;
      default:
        return SqliteService.hasNoSyncState(provider, paths);
    }
    try {
      for (final path in paths) {
        if (await read(path) != null) return false;
      }
      return true;
    } on SyncRecordException {
      return false;
    }
  }
}

/// The old row's map for [provider]'s [remote] of [item], as [SyncRepository]
/// reads a record (see its notes). Null when there is no remote, or only one
/// that waits ([_onlyWaits]).
Map<String, dynamic>? _recordMap(
  String provider,
  SyncItem item,
  SyncRemote? remote,
) => remote == null || _onlyWaits(remote)
    ? null
    : {
        'provider': provider,
        'file_path': item.path,
        'local_modified_at': remote.syncedFileTime,
        'cloud_updated_at': remote.syncedCloudTime,
        'file_size': remote.syncedFileSize,
        'file_hash': remote.baseHash,
        'remote_revision': remote.baseRevision,
        'seen_cloud_hash': remote.seenHash,
        'seen_local_token': remote.seenLocalToken,
      };

/// Whether [remote] says only that a save the engine has never synced waits
/// for a launch or an upload. To the code that reads records here, that save
/// was never synced: read as a record, the row would look like a save changed
/// on both sides, and a blank memory card would go up over the server's.
///
/// It holds the engine's state and nothing else. The blank records this
/// code writes itself stay visible: they hold no state, or a file size, a
/// version seen or a cloud time ([SyncRepository.markChangedOnBothSides],
/// [SyncRepository.recordCloudVersionSeen] with no record).
bool _onlyWaits(SyncRemote remote) =>
    remote.state != null &&
    remote.seenLocalToken == null &&
    remote.syncedCloudTime == 0 &&
    !recordFactsOf(remote).everSynced;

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
    return _recordMap(_provider, item, remote);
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

/// RomM's records in the save-sync record, as [SyncRepository] reads and
/// writes them (see its notes).
class _RommRecords {
  static final _log = LoggerService.instance;

  static const String _provider = SyncRecordRepository.romm;

  /// The account RomM's account check last recorded, or null while none is.
  /// Throws a [SyncRecordException] when it can't be read or is not a RomM
  /// account. Neither the log nor the exception names it.
  static Future<SyncScope?> _account() async {
    final String? key;
    try {
      key = await RommLinkScopeRepository.currentScope();
    } catch (e) {
      final cause = SyncRecordRepository.describeError(e);
      _log.e('RomM sync record: could not read the account: $cause');
      throw SyncRecordException('Could not read the RomM account', cause);
    }
    if (key == null) return null;
    final scope = SyncScope.parse(key);
    if (scope == null || scope.provider != SyncScopeProvider.romm) {
      _log.e('RomM sync record: the account recorded is not a RomM account');
      throw const SyncRecordException('The RomM account recorded is not one');
    }
    return scope;
  }

  /// Runs [action] under the account, and once more under the account
  /// recorded when it ends if an account check changed it meanwhile (it
  /// records the account and moves the records at once, between two of
  /// [action]'s statements). A read is then made again where the records
  /// are now. A write is made again only when it began with no account
  /// recorded, or the check recorded the same account in another form: it
  /// then lands where the account reads it. A write overtaken by another
  /// account's sign-in stays with the account it was made under, and is
  /// never copied into the new account's record. (Two checks inside one
  /// write, recording a first account and then another, would put it under
  /// the second: not guarded, as two sign-ins can't complete in the time of
  /// one write.) No transaction: one would hold every RomM read behind
  /// the long ones (a scan's batches). Throws a [SyncRecordException] when
  /// anything fails (logged).
  static Future<T> _underAccount<T>(
    Future<T> Function(SyncScope? scope) action, {
    bool isWrite = false,
  }) async {
    final before = await _account();
    await SyncRepository.debugRommAfterAccountRead?.call();
    final result = await action(before);
    final after = await _account();
    if (after == before) return result;
    final sameAccount =
        before == null || (after != null && before.sameAs(after));
    if (isWrite && !sameAccount) return result;
    return action(after);
  }

  /// The record of the file at [path] as the old row's map, or null when
  /// there is none: the account's remote (under exactly its key), else the
  /// unscoped one. Throws a [SyncRecordException] when it can't be read.
  static Future<Map<String, dynamic>?> read(String path) =>
      _underAccount((scope) async {
        final item = await SyncRecordRepository.findItemForSpelling(path);
        if (item == null) return null;
        final remote =
            (scope == null
                ? null
                : await SyncRecordRepository.getRemote(
                    item.id,
                    _provider,
                    scope,
                    exactScope: true,
                  )) ??
            await SyncRecordRepository.getUnscopedRemote(item.id, _provider);
        return _recordMap(_provider, item, remote);
      });

  /// Writes the record of the file at [path] under the account (unscoped
  /// while none is recorded), which claims the unscoped remote when the
  /// account has none under exactly its key. The fields RomM's row held are
  /// replaced, and the server time follows the cloud time: [cloudUpdatedAt],
  /// or none for 0 ("download again"), as the copy into the record set it.
  /// The server's id, the state, the base revision and the seen version are
  /// kept: they are the engine's. Returns false when the write fails
  /// (logged).
  static Future<bool> save(
    String path,
    int localModifiedAt,
    int cloudUpdatedAt,
    int fileSize, {
    String? fileHash,
  }) async {
    try {
      await _underAccount((scope) async {
        final item = await SyncRecordRepository.findOrCreateItemForSpelling(
          path,
        );
        await SyncRecordRepository.saveProviderFields(
          SyncRemote(
            itemId: item.id,
            provider: _provider,
            scope: scope?.key ?? '',
            baseHash: fileHash,
            serverTime: cloudUpdatedAt == 0 ? null : cloudUpdatedAt,
            syncedFileTime: localModifiedAt,
            syncedFileSize: fileSize,
            syncedCloudTime: cloudUpdatedAt,
          ),
          exactScope: true,
          withServerTime: true,
          withRevisionAndSeen: false,
        );
      }, isWrite: true);
      return true;
    } on SyncRecordException {
      // Logged where it failed. As before, a failed write is not thrown.
      return false;
    }
  }
}
