import 'package:sqlite3/sqlite3.dart' show SqliteException;

import '../data/datasources/sqlite_service.dart';
import '../data/datasources/sync_record_copy.dart';
import '../models/sync_record.dart';
import '../services/logger_service.dart';
import '../sync/engine/save_path_key.dart';
import '../sync/engine/sync_scope.dart';

/// The save-sync record (`app_sync_items`, `app_sync_remotes`; NEO-319): the
/// only layer that reads or writes it.
///
/// An item is one local save file, found by its key ([savePathKey]); a
/// remote is what one provider, under one account, last agreed with this
/// device about it. NeoSync keeps its records here since NEO-320 (through
/// `SyncRepository`, which keeps the old map shape for it); RomM moves in
/// NEO-321.
///
/// Every call throws a [SyncRecordException] when the database can't be
/// read or written. A failed read is never answered as "no record", which
/// would make a synced file look never synced. The exception and the log
/// name what failed, never a path or an account: SQLite's own exception
/// lists the statement's values, so only its message and code are kept.
class SyncRecordRepository {
  static final _log = LoggerService.instance;

  /// The providers a remote can belong to: the ids `app_neo_sync_state`
  /// uses.
  static const String neoSync = 'neosync';
  static const String romm = 'romm';

  /// The item for [path] on [platform] (the running one by default), found
  /// by its key: none; one, when one item has the key and is surely this
  /// file; or ambiguous, which the engine leaves alone. Ambiguous when two or
  /// more items share the key (even when one of them has exactly this path),
  /// and when the one item there may be another file: its path differs from
  /// [path] in letter case and the disk doesn't show them to be one file
  /// (on a case-sensitive volume, such as an ext4 SD card, `A.srm` and
  /// `a.srm` are two files under one key).
  static Future<SyncItemLookup> findItem(
    String path, {
    SavePathPlatform? platform,
  }) => _guard(
    'find the item for a path',
    (db) => _lookup(db, path, platform ?? SavePathPlatform.current),
  );

  /// The item for [path]: created under its key when the key has none, or
  /// the one item already there when [findItem] would find it. Refuses with
  /// [SyncItemAmbiguous], creating nothing, when [findItem] would answer
  /// that. Never answers [SyncItemNone].
  static Future<SyncItemLookup> createItem(
    String path, {
    SavePathPlatform? platform,
  }) => _guard('create an item', (db) async {
    final on = platform ?? SavePathPlatform.current;
    final key = savePathKey(path, platform: on);
    return db.transaction((txn) async {
      final found = await _lookup(txn, path, on);
      if (found is! SyncItemNone) return found;
      final id = await txn.insert('app_sync_items', {
        'path': path,
        'path_key': key,
      });
      return SyncItemOne(SyncItem(id: id, path: path, pathKey: key));
    });
  });

  /// The item holding [path] as spelt, for a provider that keeps a record per
  /// spelling where the key can't tell files apart (NeoSync, NEO-320), or
  /// null when there is none. The item [findItem] finds when it finds one;
  /// under an ambiguous key, the item whose path is [path] once both are
  /// normalised with letter case kept (`savePathKey(…, foldCase: false)`).
  static Future<SyncItem?> findItemForSpelling(
    String path, {
    SavePathPlatform? platform,
  }) => _guard('find the item for a spelling', (db) async {
    final on = platform ?? SavePathPlatform.current;
    return _spelling(await _lookup(db, path, on), path, on);
  });

  /// The item [findItemForSpelling] finds for [path], or, when there is
  /// none, a new item for [path], in one transaction: under a key with no
  /// item, as [createItem] creates it; under an ambiguous key, beside the
  /// items already there (the key stays ambiguous, so the engine still
  /// leaves them alone). Unlike [createItem], never refuses.
  static Future<SyncItem> findOrCreateItemForSpelling(
    String path, {
    SavePathPlatform? platform,
  }) => _guard('find or create the item for a spelling', (db) async {
    final on = platform ?? SavePathPlatform.current;
    final key = savePathKey(path, platform: on);
    return db.transaction((txn) async {
      final found = _spelling(await _lookup(txn, path, on), path, on);
      if (found != null) return found;
      final id = await txn.insert('app_sync_items', {
        'path': path,
        'path_key': key,
      });
      return SyncItem(id: id, path: path, pathKey: key);
    });
  });

  /// The item of [found] that holds [path] as spelt; see
  /// [findItemForSpelling].
  static SyncItem? _spelling(
    SyncItemLookup found,
    String path,
    SavePathPlatform platform,
  ) {
    switch (found) {
      case SyncItemNone():
        return null;
      case SyncItemOne(:final item):
        return item;
      case SyncItemAmbiguous(:final items):
        final spelling = savePathKey(path, platform: platform, foldCase: false);
        for (final item in items) {
          if (savePathKey(item.path, platform: platform, foldCase: false) ==
              spelling) {
            return item;
          }
        }
        return null;
    }
  }

  /// Sets what the save of item [itemId] is, all four at once (null clears).
  /// False when there is no such item.
  static Future<bool> setIdentity(
    int itemId, {
    String? system,
    String? game,
    String? kind,
    String? suffix,
  }) => _guard(
    'set an item\'s identity',
    (db) async =>
        await db.rawUpdate(
          'UPDATE app_sync_items SET system = ?, game = ?, kind = ?, '
          'suffix = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?',
          [system, game, kind, suffix, itemId],
        ) >
        0,
  );

  /// Records the file's time, size and MD5 as item [itemId]'s file holds
  /// them now, read just before, all three at once. False when there is no
  /// such item.
  static Future<bool> setFileCheck(
    int itemId, {
    required int? fileTime,
    required int? fileSize,
    required String? fileHash,
  }) => _guard(
    'set an item\'s file check',
    (db) async =>
        await db.rawUpdate(
          'UPDATE app_sync_items SET file_time = ?, file_size = ?, '
          'file_hash = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?',
          [fileTime, fileSize, fileHash, itemId],
        ) >
        0,
  );

  /// [provider]'s remote for item [itemId] under the account [scope], or
  /// null when there is none. A RomM account matches across its time-zone
  /// shifts ([SyncScope.sameAs]), and the exact key wins over a match. Throws
  /// [SyncRemoteAmbiguous] when two or more match and none exactly. The
  /// unscoped remote is never returned here: see [getUnscopedRemote].
  static Future<SyncRemote?> getRemote(
    int itemId,
    String provider,
    SyncScope scope,
  ) {
    _checkScope(provider, scope);
    return _guard(
      'read a remote',
      (db) => _matching(db, itemId, provider, scope),
    );
  }

  /// [provider]'s remote for item [itemId] made while no account was known
  /// (scope `''`), or null when there is none.
  static Future<SyncRemote?> getUnscopedRemote(int itemId, String provider) {
    _checkProvider(provider);
    return _guard(
      'read an unscoped remote',
      (db) => _unscoped(db, itemId, provider),
    );
  }

  /// Gives [provider]'s unscoped remote for item [itemId] the account
  /// [scope]. False, changing nothing, when there is no unscoped remote or
  /// the account already has one for the item (the caller decides which to
  /// keep). Throws [SyncRemoteAmbiguous] as [getRemote] does.
  static Future<bool> claimRemote(
    int itemId,
    String provider,
    SyncScope scope,
  ) {
    _checkScope(provider, scope);
    return _guard(
      'claim a remote',
      (db) => db.transaction((txn) async {
        final unscoped = await _unscoped(txn, itemId, provider);
        if (unscoped == null) return false;
        if (await _matching(txn, itemId, provider, scope) != null) return false;
        await txn.rawUpdate(
          'UPDATE app_sync_remotes SET scope = ?, '
          'updated_at = CURRENT_TIMESTAMP WHERE id = ?',
          [scope.key, unscoped.id],
        );
        return true;
      }),
    );
  }

  /// Writes [remote] whole: every field as given, null clearing it, like
  /// today's `saveSyncState`. It replaces the remote [getRemote] (or, for an
  /// empty scope, [getUnscopedRemote]) would read for its item, provider and
  /// account, keeping that row's id and taking [remote]'s form of the
  /// account; otherwise it is added. [SyncRemote.id] is not used. Returns
  /// the row's id. Throws [SyncRemoteAmbiguous], writing nothing, as
  /// [getRemote] does.
  ///
  /// Throws an [ArgumentError] for a provider or an account that is not one.
  static Future<int> saveRemote(SyncRemote remote) {
    final scope = _scopeOf(remote);
    return _guard(
      'write a remote',
      (db) => db.transaction((txn) async {
        final current = scope == null
            ? await _unscoped(txn, remote.itemId, remote.provider)
            : await _matching(txn, remote.itemId, remote.provider, scope);
        final values = [
          remote.scope,
          remote.serverId,
          remote.baseRevision,
          remote.baseHash,
          remote.serverTime,
          remote.state,
          remote.seenHash,
          remote.seenLocalToken,
          remote.syncedFileTime,
          remote.syncedFileSize,
          remote.syncedCloudTime,
        ];
        if (current != null) {
          await txn.rawUpdate(
            'UPDATE app_sync_remotes SET scope = ?, server_id = ?, '
            'base_revision = ?, base_hash = ?, server_time = ?, state = ?, '
            'seen_hash = ?, seen_local_token = ?, synced_file_time = ?, '
            'synced_file_size = ?, synced_cloud_time = ?, '
            'updated_at = CURRENT_TIMESTAMP '
            'WHERE id = ?',
            [...values, current.id],
          );
          return current.id!;
        }
        return txn.rawInsert(
          'INSERT INTO app_sync_remotes (scope, server_id, base_revision, '
          'base_hash, server_time, state, seen_hash, seen_local_token, '
          'synced_file_time, synced_file_size, synced_cloud_time, item_id, '
          'provider) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [...values, remote.itemId, remote.provider],
        );
      }),
    );
  }

  /// Writes what today's provider code keeps for a save into [remote]'s
  /// item, provider and account, in one transaction: when the account has no
  /// remote yet, the unscoped one (copied from `app_neo_sync_state`) is
  /// claimed first; then the base revision and hash, the seen hash and token
  /// and the synced file time, size and cloud time are replaced as given
  /// (null clearing them, as the old row was replaced whole), and the
  /// server's id, the server time and the state are left as they are: only
  /// the engine sets those, and it may run beside the old provider code
  /// (phases D and E). With no remote at all, one is added. Returns the
  /// row's id.
  ///
  /// Throws an [ArgumentError] for a provider or an account that is not one,
  /// and [SyncRemoteAmbiguous] as [getRemote] does.
  static Future<int> saveProviderFields(SyncRemote remote) {
    final scope = _scopeOf(remote);
    return _guard(
      'write a remote',
      (db) => db.transaction((txn) async {
        if (scope != null &&
            await _matching(txn, remote.itemId, remote.provider, scope) ==
                null) {
          final unscoped = await _unscoped(txn, remote.itemId, remote.provider);
          if (unscoped != null) {
            await txn.rawUpdate(
              'UPDATE app_sync_remotes SET scope = ?, '
              'updated_at = CURRENT_TIMESTAMP WHERE id = ?',
              [scope.key, unscoped.id],
            );
          }
        }
        final current = scope == null
            ? await _unscoped(txn, remote.itemId, remote.provider)
            : await _matching(txn, remote.itemId, remote.provider, scope);
        final fields = [
          remote.baseRevision,
          remote.baseHash,
          remote.seenHash,
          remote.seenLocalToken,
          remote.syncedFileTime,
          remote.syncedFileSize,
          remote.syncedCloudTime,
        ];
        if (current != null) {
          await txn.rawUpdate(
            'UPDATE app_sync_remotes SET base_revision = ?, base_hash = ?, '
            'seen_hash = ?, seen_local_token = ?, synced_file_time = ?, '
            'synced_file_size = ?, synced_cloud_time = ?, '
            'updated_at = CURRENT_TIMESTAMP WHERE id = ?',
            [...fields, current.id],
          );
          return current.id!;
        }
        return txn.rawInsert(
          'INSERT INTO app_sync_remotes (base_revision, base_hash, seen_hash, '
          'seen_local_token, synced_file_time, synced_file_size, '
          'synced_cloud_time, item_id, provider, scope) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [...fields, remote.itemId, remote.provider, remote.scope],
        );
      }),
    );
  }

  /// Deletes item [itemId] and every remote of it, in one transaction. The
  /// remotes go first: the foreign key has no cascade.
  static Future<void> deleteItem(int itemId) => _guard(
    'delete an item',
    (db) => db.transaction((txn) async {
      await txn.delete(
        'app_sync_remotes',
        where: 'item_id = ?',
        whereArgs: [itemId],
      );
      await txn.delete('app_sync_items', where: 'id = ?', whereArgs: [itemId]);
    }),
  );

  /// Runs [action] on the database, turning any failure into a
  /// [SyncRecordException].
  static Future<T> _guard<T>(
    String what,
    Future<T> Function(DatabaseAdapter db) action,
  ) async {
    try {
      return await action(await SqliteService.getDatabase());
    } on SyncRecordException {
      rethrow;
    } catch (e, stackTrace) {
      final cause = describeError(e);
      _log.e('Sync record: could not $what: $cause', stackTrace: stackTrace);
      throw SyncRecordException('Could not $what', cause);
    }
  }

  /// [error] without the values a statement was given: a [SqliteException]
  /// lists them (paths, accounts), so only its message and code are kept.
  static Object describeError(Object error) => error is SqliteException
      ? 'SqliteException(${error.extendedResultCode}): ${error.message}'
      : error;

  static Future<SyncItemLookup> _lookup(
    DatabaseExecutorAdapter db,
    String path,
    SavePathPlatform platform,
  ) async {
    final rows = await db.query(
      'app_sync_items',
      where: 'path_key = ?',
      whereArgs: [savePathKey(path, platform: platform)],
      orderBy: 'id',
    );
    final items = [for (final row in rows) SyncItem.fromRow(row)];
    return switch (items) {
      [] => const SyncItemNone(),
      [final item] when _surelyOneFile(item.path, path, platform) =>
        SyncItemOne(item),
      _ => SyncItemAmbiguous(items),
    };
  }

  /// Whether [a] and [b], which share a key, are surely one file: the same
  /// spelling once normalised with letter case kept, or one file on disk.
  /// The same test the copy merges records by ([SyncRecordCopy]).
  static bool _surelyOneFile(String a, String b, SavePathPlatform platform) =>
      savePathKey(a, platform: platform, foldCase: false) ==
          savePathKey(b, platform: platform, foldCase: false) ||
      SyncRecordCopy.identicalFiles(a, b);

  static Future<SyncRemote?> _unscoped(
    DatabaseExecutorAdapter db,
    int itemId,
    String provider,
  ) async {
    final rows = await db.query(
      'app_sync_remotes',
      where: "item_id = ? AND provider = ? AND scope = ''",
      whereArgs: [itemId, provider],
    );
    return rows.isEmpty ? null : SyncRemote.fromRow(rows.first);
  }

  /// The remote [getRemote] describes. The account match is made here, not
  /// in SQL: [SyncScope.sameAs] allows RomM's time-zone shifts.
  static Future<SyncRemote?> _matching(
    DatabaseExecutorAdapter db,
    int itemId,
    String provider,
    SyncScope scope,
  ) async {
    final rows = await db.query(
      'app_sync_remotes',
      where: "item_id = ? AND provider = ? AND scope != ''",
      whereArgs: [itemId, provider],
      orderBy: 'id',
    );
    final matches = <SyncRemote>[];
    for (final row in rows) {
      final key = row['scope'] as String;
      if (key == scope.key) return SyncRemote.fromRow(row);
      if (SyncScope.parse(key)?.sameAs(scope) ?? false) {
        matches.add(SyncRemote.fromRow(row));
      }
    }
    if (matches.length > 1) throw const SyncRemoteAmbiguous();
    return matches.isEmpty ? null : matches.single;
  }

  static void _checkProvider(String provider) {
    if (provider != neoSync && provider != romm) {
      throw ArgumentError.value(provider, 'provider', 'Not a sync provider');
    }
  }

  /// Throws an [ArgumentError] unless [scope] is an account of [provider].
  static void _checkScope(String provider, SyncScope scope) {
    _checkProvider(provider);
    final expected = provider == romm
        ? SyncScopeProvider.romm
        : SyncScopeProvider.neoSync;
    if (scope.provider != expected) {
      throw ArgumentError('Not a $provider account', 'scope');
    }
  }

  /// [remote]'s account, or null for none (`''`). Throws an [ArgumentError]
  /// when its provider or account is not one. The error leaves the account
  /// out, since it may be logged.
  static SyncScope? _scopeOf(SyncRemote remote) {
    _checkProvider(remote.provider);
    if (remote.scope.isEmpty) return null;
    final scope = SyncScope.parse(remote.scope);
    if (scope == null) throw ArgumentError('Not an account', 'scope');
    _checkScope(remote.provider, scope);
    return scope;
  }
}
