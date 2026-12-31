import 'package:sqlite3/sqlite3.dart' show SqliteException;

import '../data/datasources/sqlite_service.dart';
import '../data/datasources/sync_record_copy.dart';
import '../models/romm_account.dart';
import '../models/sync_record.dart';
import '../services/logger_service.dart';
import '../sync/engine/save_path_key.dart';
import '../sync/engine/sync_record_store.dart'
    show
        RemoteDrop,
        SyncItemMove,
        SyncItemMoveNoItem,
        SyncItemMoveRefused,
        SyncItemMoved,
        setAsideScopePrefix;
import '../sync/engine/sync_scope.dart';

/// The save-sync record (`app_sync_items`, `app_sync_remotes`; NEO-319): the
/// only layer that reads or writes it.
///
/// An item is one local save file, found by its key ([savePathKey]); a
/// remote is what one provider, under one account, last agreed with this
/// device about it. NeoSync keeps its records here since NEO-320 and RomM
/// since NEO-321, both through `SyncRepository`, which keeps the old map
/// shape for them.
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
    return db.transaction((txn) => _create(txn, path, key, on));
  });

  static Future<SyncItemLookup> _create(
    DatabaseExecutorAdapter txn,
    String path,
    String key,
    SavePathPlatform platform,
  ) async {
    final found = await _lookup(txn, path, platform);
    if (found is! SyncItemNone) return found;
    final id = await txn.insert('app_sync_items', {
      'path': path,
      'path_key': key,
    });
    return SyncItemOne(SyncItem(id: id, path: path, pathKey: key));
  }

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
    (db) => _setIdentity(db, itemId, [system, game, kind, suffix]),
  );

  static Future<bool> _setIdentity(
    DatabaseExecutorAdapter db,
    int itemId,
    List<String?> identity,
  ) async =>
      await db.rawUpdate(
        'UPDATE app_sync_items SET system = ?, game = ?, kind = ?, '
        'suffix = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?',
        [...identity, itemId],
      ) >
      0;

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
    (db) => _setFileCheck(db, itemId, fileTime, fileSize, fileHash),
  );

  static Future<bool> _setFileCheck(
    DatabaseExecutorAdapter db,
    int itemId,
    int? fileTime,
    int? fileSize,
    String? fileHash,
  ) async =>
      await db.rawUpdate(
        'UPDATE app_sync_items SET file_time = ?, file_size = ?, '
        'file_hash = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?',
        [fileTime, fileSize, fileHash, itemId],
      ) >
      0;

  /// [provider]'s remote for item [itemId] under the account [scope], or
  /// null when there is none. A RomM account matches across its time-zone
  /// shifts ([SyncScope.sameAs]), and the exact key wins over a match. Throws
  /// [SyncRemoteAmbiguous] when two or more match and none exactly. The
  /// unscoped remote is never returned here: see [getUnscopedRemote].
  ///
  /// With [exactScope], only the remote under exactly [scope]'s key: RomM's
  /// records, whose account check gives an account's remotes the key it
  /// records (`RommLinkScopeRepository.adopt`). Matching there would let an
  /// account named without a creation time read every account with its id.
  static Future<SyncRemote?> getRemote(
    int itemId,
    String provider,
    SyncScope scope, {
    bool exactScope = false,
  }) {
    _checkScope(provider, scope);
    return _guard(
      'read a remote',
      (db) => _matching(db, itemId, provider, scope, exactScope: exactScope),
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
  ///
  /// Not for the save sync engine ([saveEngineRemote] claims as it writes):
  /// a RomM account is matched loosely here, and an unscoped remote beside
  /// the account's own is left for other accounts to read, not set aside.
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
  ///
  /// Not for the save sync engine ([saveEngineRemote]): a RomM account is
  /// matched loosely here, so another form of it can be written over, and an
  /// unscoped remote is neither claimed nor set aside.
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
          remote.seenServerId,
          remote.seenServerTime,
          remote.seenServerSize,
          remote.syncedFileTime,
          remote.syncedFileSize,
          remote.syncedCloudTime,
        ];
        if (current != null) {
          await txn.rawUpdate(
            'UPDATE app_sync_remotes SET scope = ?, server_id = ?, '
            'base_revision = ?, base_hash = ?, server_time = ?, state = ?, '
            'seen_hash = ?, seen_local_token = ?, seen_server_id = ?, '
            'seen_server_time = ?, seen_server_size = ?, synced_file_time = ?, '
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
          'seen_server_id, seen_server_time, seen_server_size, '
          'synced_file_time, synced_file_size, synced_cloud_time, item_id, '
          'provider) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [...values, remote.itemId, remote.provider],
        );
      }),
    );
  }

  /// Writes what today's provider code keeps for a save into [remote]'s
  /// item, provider and account, in one transaction: when the account has no
  /// remote yet, the unscoped one (copied from `app_neo_sync_state`) is
  /// claimed first; then the base revision and hash, the seen version (its
  /// hash and token, and the server's id, time and size for it) and the synced
  /// file time, size and cloud time are replaced as given (null clearing
  /// them, as the old row was replaced whole), and the server's id, the
  /// server time and the state are left as they are: only the engine sets
  /// those, and it may run beside the old provider code (phases D and E).
  /// The seen version's id, time and size are the engine's too, but that code
  /// gives none, so they are cleared: a seen hash it writes must not sit
  /// beside those of another version the engine saw. With no remote at all,
  /// one is added. Returns the row's id.
  ///
  /// Three options for RomM:
  ///
  /// - [exactScope]: the account's remote is the one under exactly its key,
  ///   as [getRemote] reads it with [exactScope].
  /// - [withServerTime]: the server time is replaced too, with [remote]'s.
  ///   RomM's recorded cloud time is the server's own time, so its writes
  ///   keep the server time in step with it, by the copy's rule.
  /// - [withRevisionAndSeen] false: the base revision and the whole seen
  ///   version are left as they are, as the engine's. RomM's old row never
  ///   held them.
  ///
  /// Throws an [ArgumentError] for a provider or an account that is not one,
  /// and [SyncRemoteAmbiguous] as [getRemote] does.
  static Future<int> saveProviderFields(
    SyncRemote remote, {
    bool exactScope = false,
    bool withServerTime = false,
    bool withRevisionAndSeen = true,
  }) {
    final scope = _scopeOf(remote);
    return _guard(
      'write a remote',
      (db) => db.transaction((txn) async {
        if (scope != null &&
            await _matching(
                  txn,
                  remote.itemId,
                  remote.provider,
                  scope,
                  exactScope: exactScope,
                ) ==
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
            : await _matching(
                txn,
                remote.itemId,
                remote.provider,
                scope,
                exactScope: exactScope,
              );
        final fields = <String, Object?>{
          if (withRevisionAndSeen) ...{
            'base_revision': remote.baseRevision,
            'seen_hash': remote.seenHash,
            'seen_local_token': remote.seenLocalToken,
            'seen_server_id': remote.seenServerId,
            'seen_server_time': remote.seenServerTime,
            'seen_server_size': remote.seenServerSize,
          },
          'base_hash': remote.baseHash,
          if (withServerTime) 'server_time': remote.serverTime,
          'synced_file_time': remote.syncedFileTime,
          'synced_file_size': remote.syncedFileSize,
          'synced_cloud_time': remote.syncedCloudTime,
        };
        if (current != null) {
          await txn.rawUpdate(
            'UPDATE app_sync_remotes SET '
            '${[for (final column in fields.keys) '$column = ?'].join(', ')}, '
            'updated_at = CURRENT_TIMESTAMP WHERE id = ?',
            [...fields.values, current.id],
          );
          return current.id!;
        }
        // A new remote: the fields left out are empty anyway.
        final columns = [...fields.keys, 'item_id', 'provider', 'scope'];
        return txn.rawInsert(
          'INSERT INTO app_sync_remotes (${columns.join(', ')}) '
          'VALUES (${List.filled(columns.length, '?').join(', ')})',
          [...fields.values, remote.itemId, remote.provider, remote.scope],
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

  // ── The save sync engine's own reads and writes ──────────────────────────
  // Behind `DatabaseSyncRecordStore`, beside the calls the provider code
  // uses. They differ in two ways: an account's remote is the one under its
  // exact key, else the unscoped one ([engineRemoteAmong]), never one a RomM
  // account only matches; and every write is one immediate transaction, so
  // what it read still holds as it writes. An item's identity is four plain
  // strings here.

  /// Item [itemId], or null when there is none.
  static Future<SyncItem?> itemById(int itemId) =>
      _guard('read an item', (db) => _item(db, itemId));

  /// The items whose identity has one of [kinds], [system] and [game] (and
  /// [suffix], when given) exactly, a null [system] included.
  static Future<List<SyncItem>> itemsOfKinds(
    List<String> kinds, {
    required String? system,
    required String game,
    String? suffix,
  }) => _guard('read the items of an identity', (db) async {
    final rows = await db.query(
      'app_sync_items',
      where:
          'system IS ? AND game = ? '
          'AND kind IN (${List.filled(kinds.length, '?').join(', ')})'
          '${suffix == null ? '' : ' AND suffix = ?'}',
      whereArgs: [system, game, ...kinds, ?suffix],
      orderBy: 'id',
    );
    return [for (final row in rows) SyncItem.fromRow(row)];
  });

  /// The items under one of [folders], by their keys ([savePathKeyPrefix]),
  /// each once. One read per folder, as a range of the key's index: a name
  /// can hold what `LIKE` takes for a wildcard.
  static Future<List<SyncItem>> itemsUnder(
    Iterable<String> folders, {
    SavePathPlatform? platform,
  }) => _guard('read the items under a folder', (db) async {
    final found = <int, SyncItem>{};
    for (final (start, end) in _keysUnder(folders, platform)) {
      for (final row in await db.query(
        'app_sync_items',
        // Not the prefix itself: a root's own key.
        where: 'path_key > ? AND path_key < ?',
        whereArgs: [start, end],
        orderBy: 'id',
      )) {
        final item = SyncItem.fromRow(row);
        found[item.id] = item;
      }
    }
    return [...found.values];
  });

  /// The remotes of the items [itemsUnder] gives for [folders], whoever's, by
  /// item: one query a folder.
  static Future<Map<int, List<SyncRemote>>> remotesUnder(
    Iterable<String> folders, {
    SavePathPlatform? platform,
  }) => _guard('read the remotes under a folder', (db) async {
    final found = <int, SyncRemote>{};
    for (final (start, end) in _keysUnder(folders, platform)) {
      for (final row in await db.rawQuery(
        'SELECT r.* FROM app_sync_items i '
        'JOIN app_sync_remotes r ON r.item_id = i.id '
        'WHERE i.path_key > ? AND i.path_key < ? ORDER BY r.id',
        [start, end],
      )) {
        final remote = SyncRemote.fromRow(row);
        found[remote.id!] = remote;
      }
    }
    final byItem = <int, List<SyncRemote>>{};
    for (final remote in found.values) {
      (byItem[remote.itemId] ??= []).add(remote);
    }
    return byItem;
  });

  /// For each of [folders], what the keys of the paths under it lie between.
  static List<(String, String)> _keysUnder(
    Iterable<String> folders,
    SavePathPlatform? platform,
  ) => [
    for (final prefix in {
      for (final folder in folders)
        ?savePathKeyPrefix(folder, platform: platform),
    })
      // To the first key after every one with the prefix: its last character,
      // a separator, one higher.
      (
        prefix,
        prefix.substring(0, prefix.length - 1) +
            String.fromCharCode(prefix.codeUnitAt(prefix.length - 1) + 1),
      ),
  ];

  /// Every remote of item [itemId], whoever's, with its scope as stored.
  static Future<List<SyncRemote>> remotesOf(int itemId) =>
      _guard('read an item\'s remotes', (db) => _remotes(db, itemId));

  /// The one of an item's [remotes] the engine reads for [provider] and the
  /// account of key [scopeKey] (`''` for none): the one under exactly that
  /// key, else the unscoped one, else null.
  static SyncRemote? engineRemoteAmong(
    Iterable<SyncRemote> remotes,
    String provider,
    String scopeKey,
  ) {
    SyncRemote? under(String scope) => remotes
        .where((r) => r.provider == provider && r.scope == scope)
        .firstOrNull;
    return under(scopeKey) ?? under('');
  }

  /// [createItem], for the engine.
  static Future<SyncItemLookup> createEngineItem(
    String path, {
    SavePathPlatform? platform,
  }) => _immediately('create an item', (txn) {
    final on = platform ?? SavePathPlatform.current;
    return _create(txn, path, savePathKey(path, platform: on), on);
  });

  /// [setIdentity], for the engine.
  static Future<bool> setEngineIdentity(
    int itemId, {
    required String? system,
    required String? game,
    required String? kind,
    required String? suffix,
  }) => _immediately(
    'set an item\'s identity',
    (txn) => _setIdentity(txn, itemId, [system, game, kind, suffix]),
  );

  /// [setFileCheck], for the engine.
  static Future<bool> setEngineFileCheck(
    int itemId, {
    required int? fileTime,
    required int? fileSize,
    required String? fileHash,
  }) => _immediately(
    'set an item\'s file check',
    (txn) => _setFileCheck(txn, itemId, fileTime, fileSize, fileHash),
  );

  /// Writes [remote] whole, for the engine, over the remote
  /// [engineRemoteAmong] gives for its provider and account, keeping that
  /// row's id and claiming it when it is the unscoped one; with none, one is
  /// added. An unscoped remote of the provider left beside an account's own
  /// is set aside ([setAsidePrefix]). Returns the row's id.
  ///
  /// Throws a [SyncRecordException], writing nothing, when the item is gone,
  /// or when [SyncRemote.id] names a remote of it that is now another
  /// account's or set aside (RomM's account check relabelled it since it was
  /// read). Throws an [ArgumentError] for a provider or an account that is
  /// not one.
  static Future<int> saveEngineRemote(SyncRemote remote) async {
    _scopeOf(remote);
    final saved = await _immediately('write a remote', (txn) async {
      if (await _item(txn, remote.itemId) == null) {
        return (id: null, refused: 'No such item');
      }
      final remotes = await _remotes(txn, remote.itemId);
      if (remotes.any(
        (r) =>
            r.id == remote.id && r.scope.isNotEmpty && r.scope != remote.scope,
      )) {
        return (id: null, refused: 'The remote is another account\'s now');
      }
      final current = engineRemoteAmong(remotes, remote.provider, remote.scope);
      final values = {
        'scope': remote.scope,
        'server_id': remote.serverId,
        'base_revision': remote.baseRevision,
        'base_hash': remote.baseHash,
        'server_time': remote.serverTime,
        'state': remote.state,
        'seen_hash': remote.seenHash,
        'seen_local_token': remote.seenLocalToken,
        'seen_server_id': remote.seenServerId,
        'seen_server_time': remote.seenServerTime,
        'seen_server_size': remote.seenServerSize,
        'synced_file_time': remote.syncedFileTime,
        'synced_file_size': remote.syncedFileSize,
        'synced_cloud_time': remote.syncedCloudTime,
      };
      if (current == null) {
        final id = await txn.insert('app_sync_remotes', {
          'item_id': remote.itemId,
          'provider': remote.provider,
          ...values,
        });
        return (id: id, refused: null);
      }
      await txn.rawUpdate(
        'UPDATE app_sync_remotes SET '
        '${[for (final column in values.keys) '$column = ?'].join(', ')}, '
        'updated_at = CURRENT_TIMESTAMP WHERE id = ?',
        [...values.values, current.id],
      );
      final leftover = engineRemoteAmong(remotes, remote.provider, '');
      if (leftover != null && leftover.id != current.id) {
        await _setScope(txn, leftover.id!, '$setAsidePrefix${leftover.id}');
      }
      return (id: current.id, refused: null);
    });
    if (saved.refused case final why?) throw SyncRecordException(why);
    return saved.id!;
  }

  /// Deletes the remote of item [itemId] that [engineRemoteAmong] gives, for
  /// the engine, and the item too when it was its last.
  static Future<RemoteDrop> dropEngineRemote(
    int itemId,
    String provider,
    String scopeKey,
  ) => _immediately('drop a remote', (txn) async {
    final remotes = await _remotes(txn, itemId);
    final own = engineRemoteAmong(remotes, provider, scopeKey);
    if (own == null) return RemoteDrop.none;
    await txn.delete('app_sync_remotes', where: 'id = ?', whereArgs: [own.id]);
    if (remotes.length > 1) return RemoteDrop.remote;
    await txn.delete('app_sync_items', where: 'id = ?', whereArgs: [itemId]);
    return RemoteDrop.remoteAndItem;
  });

  /// Gives item [itemId] the path [newPath] and its key, for the engine, and
  /// clears its file check, which belonged to the old file. Refused when
  /// another item has the key.
  static Future<SyncItemMove> moveEngineItem(
    int itemId,
    String newPath, {
    SavePathPlatform? platform,
  }) => _immediately('move an item', (txn) async {
    if (await _item(txn, itemId) == null) return const SyncItemMoveNoItem();
    final key = savePathKey(newPath, platform: platform);
    final others = await txn.query(
      'app_sync_items',
      where: 'path_key = ? AND id != ?',
      whereArgs: [key, itemId],
      orderBy: 'id',
    );
    if (others.isNotEmpty) {
      return SyncItemMoveRefused([
        for (final row in others) SyncItem.fromRow(row),
      ]);
    }
    await txn.rawUpdate(
      'UPDATE app_sync_items SET path = ?, path_key = ?, file_time = NULL, '
      'file_size = NULL, file_hash = NULL, updated_at = CURRENT_TIMESTAMP '
      'WHERE id = ?',
      [newPath, key, itemId],
    );
    return SyncItemMoved((await _item(txn, itemId))!);
  });

  static Future<SyncItem?> _item(DatabaseExecutorAdapter db, int itemId) async {
    final rows = await db.query(
      'app_sync_items',
      where: 'id = ?',
      whereArgs: [itemId],
    );
    return rows.isEmpty ? null : SyncItem.fromRow(rows.first);
  }

  static Future<List<SyncRemote>> _remotes(
    DatabaseExecutorAdapter db,
    int itemId,
  ) async => [
    for (final row in await db.query(
      'app_sync_remotes',
      where: 'item_id = ?',
      whereArgs: [itemId],
      orderBy: 'id',
    ))
      SyncRemote.fromRow(row),
  ];

  /// [_guard] with [action] in one immediate transaction.
  ///
  /// An expected answer, a refusal included, is to be returned, not thrown:
  /// a write another task makes meanwhile without a transaction of its own
  /// joins this one, and throwing would roll it back. And [action] is to use
  /// `txn` alone: a call that fetched the database again would, once a
  /// user-data move had opened another, wait for good for the lock this one
  /// holds.
  static Future<T> _immediately<T>(
    String what,
    Future<T> Function(DatabaseExecutorAdapter txn) action,
  ) => _guard(what, (db) => db.transaction(action, immediate: true));

  /// The scope given to a remote no account may read any more: `set-aside:`
  /// and the remote's own id, so it is unique. No account has it
  /// ([SyncScope.parse] reads no account in it) and it is not the unscoped
  /// one, so it is kept but read by no one. See [planRommClaim] and
  /// [planRommRelabel].
  static const String setAsidePrefix = setAsideScopePrefix;

  /// The scope each unscoped RomM remote takes when its records go to the
  /// account [scope] (a `RommAccount.scope`, as `app_romm_link_scope`
  /// records it), for RomM's account check (`RommLinkScopeRepository.adopt`)
  /// inside its transaction [txn]: at the first check, the account checked;
  /// when another account signs in, the account leaving, as its rows went
  /// with it when they were set aside. Only read here: [applyRommScopes]
  /// writes the plan.
  ///
  /// An item that already has a remote under exactly [scope] keeps that one:
  /// the account read it, not the unscoped one. The unscoped one is then set
  /// aside ([setAsidePrefix]) rather than left for the next account to read
  /// through its fallback. Nothing is deleted. Throws a
  /// [SyncRecordException] when the record can't be read, which fails the
  /// check.
  static Future<List<({int id, String scope})>> planRommClaim(
    DatabaseExecutorAdapter txn,
    String scope,
  ) => _guardIn(txn, 'plan the claim of the unscoped RomM remotes', (db) async {
    final plan = <({int id, String scope})>[];
    for (final remotes in (await _rommRemotesByItem(db)).values) {
      final unscoped = remotes.where((r) => r.scope.isEmpty).firstOrNull;
      if (unscoped == null) continue;
      final owned = remotes.any((r) => r.scope == scope);
      plan.add((
        id: unscoped.id,
        scope: owned ? '$setAsidePrefix${unscoped.id}' : scope,
      ));
    }
    return plan;
  });

  /// The scope each RomM remote of the account [to] takes so that the
  /// account, recorded now in that form, reads it by its exact key, for
  /// RomM's account check (`RommLinkScopeRepository.adopt`) inside its
  /// transaction [txn]. Only read here: [applyRommScopes] writes the plan.
  ///
  /// Which remotes are the account's: those whose scope is
  /// [RommAccount.sameAccount] with [to] and, when [from] is given (the same
  /// account recorded before in another form), with [from] too, since an
  /// account without a creation time matches every account with its id.
  /// Per item, one of them takes [to]: the one under [from] (what the
  /// account read until now), else none when one is already under [to],
  /// else the oldest (the first copied, as the old code brought back the
  /// row set aside first). When the one under [from] moves and another is
  /// already under [to], that other is set aside ([setAsidePrefix]): kept,
  /// read by no one. Remotes under other forms stay under them, read by no
  /// one while this form is recorded. Nothing is deleted. Throws a
  /// [SyncRecordException] when the record can't be read, which fails the
  /// check.
  static Future<List<({int id, String scope})>> planRommRelabel(
    DatabaseExecutorAdapter txn, {
    required String to,
    String? from,
  }) => _guardIn(txn, 'plan the relabel of the RomM remotes', (db) async {
    final plan = <({int id, String scope})>[];
    for (final remotes in (await _rommRemotesByItem(db)).values) {
      final owned = [
        for (final remote in remotes)
          if (remote.scope.isNotEmpty &&
              RommAccount.sameAccount(remote.scope, to) &&
              (from == null || RommAccount.sameAccount(remote.scope, from)))
            remote,
      ];
      if (owned.isEmpty) continue;
      final atTo = owned.where((r) => r.scope == to).firstOrNull;
      final atFrom = owned.where((r) => r.scope == from).firstOrNull;
      // Oldest first: [_rommRemotesByItem] reads them by id.
      final moving = atFrom ?? (atTo == null ? owned.first : null);
      if (moving == null) continue;
      if (atTo != null) {
        plan.add((id: atTo.id, scope: '$setAsidePrefix${atTo.id}'));
      }
      plan.add((id: moving.id, scope: to));
    }
    return plan;
  });

  /// Writes the scopes [planRommClaim] and [planRommRelabel] planned, inside
  /// the account check's transaction [txn]. Every statement is issued before
  /// the first is waited for: the adapter runs a statement when it is
  /// called, so nothing else on the connection (a RomM read between its
  /// statements) sees some records moved and others not. Throws a
  /// [SyncRecordException] when one can't be written, which fails the check.
  static Future<void> applyRommScopes(
    DatabaseExecutorAdapter txn,
    List<({int id, String scope})> plan,
  ) => _guardIn(
    txn,
    'relabel the RomM remotes',
    (db) => Future.wait([
      for (final (:id, :scope) in plan) _setScope(db, id, scope),
    ]),
  );

  /// Whether the save sync engine has ever written this record: any remote
  /// holds a state, or any item says what its save is.
  ///
  /// Those two alone, because only the engine writes them: today's provider
  /// code and the migrations that copied the older records leave both empty.
  /// Times, sizes, hashes, revisions and seen versions are no proof, as they
  /// come from either. Any value counts, not only a state this build knows: a
  /// newer build's engine may have run here.
  ///
  /// Throws a [SyncRecordException] when the record can't be read, which must
  /// not be taken for a yes or a no.
  static Future<bool> engineHasRun() =>
      _guard('tell whether the engine has run', (db) async {
        final rows = await db.rawQuery(
          'SELECT EXISTS (SELECT 1 FROM app_sync_remotes '
          'WHERE state IS NOT NULL) OR EXISTS (SELECT 1 FROM app_sync_items '
          'WHERE kind IS NOT NULL) AS has_run',
        );
        return rows.single['has_run'] == 1;
      });

  /// RomM's remotes, by item: id and scope.
  static Future<Map<int, List<({int id, String scope})>>> _rommRemotesByItem(
    DatabaseExecutorAdapter db,
  ) async {
    final byItem = <int, List<({int id, String scope})>>{};
    for (final row in await db.query(
      'app_sync_remotes',
      columns: ['id', 'item_id', 'scope'],
      where: 'provider = ?',
      whereArgs: [romm],
      orderBy: 'id',
    )) {
      (byItem[row['item_id'] as int] ??= []).add((
        id: row['id'] as int,
        scope: row['scope'] as String,
      ));
    }
    return byItem;
  }

  static Future<void> _setScope(
    DatabaseExecutorAdapter db,
    int remoteId,
    String scope,
  ) => db.rawUpdate(
    'UPDATE app_sync_remotes SET scope = ?, updated_at = CURRENT_TIMESTAMP '
    'WHERE id = ?',
    [scope, remoteId],
  );

  /// Runs [action] on [txn], a caller's transaction, turning any failure
  /// into a [SyncRecordException].
  static Future<T> _guardIn<T>(
    DatabaseExecutorAdapter txn,
    String what,
    Future<T> Function(DatabaseExecutorAdapter db) action,
  ) async {
    try {
      return await action(txn);
    } catch (e, stackTrace) {
      final cause = describeError(e);
      _log.e('Sync record: could not $what: $cause', stackTrace: stackTrace);
      throw SyncRecordException('Could not $what', cause);
    }
  }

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
  /// in SQL: [SyncScope.sameAs] allows RomM's time-zone shifts. With
  /// [exactScope], the remote under exactly [scope]'s key.
  static Future<SyncRemote?> _matching(
    DatabaseExecutorAdapter db,
    int itemId,
    String provider,
    SyncScope scope, {
    bool exactScope = false,
  }) async {
    if (exactScope) {
      final rows = await db.query(
        'app_sync_remotes',
        where: 'item_id = ? AND provider = ? AND scope = ?',
        whereArgs: [itemId, provider, scope.key],
      );
      return rows.isEmpty ? null : SyncRemote.fromRow(rows.first);
    }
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
