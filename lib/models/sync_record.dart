/// One local save file in the save-sync record (`app_sync_items`, NEO-319),
/// whichever providers sync it.
class SyncItem {
  final int id;

  /// The path as found on disk: the file is always opened by this, never by
  /// [pathKey].
  final String path;

  /// `savePathKey(path)`: what the file is looked up by. Two items can share
  /// one, and such a key is ambiguous.
  final String pathKey;

  /// What the save is, once the engine has resolved it; null until then.
  final String? system;
  final String? game;
  final String? kind;
  final String? suffix;

  /// The file's time, size and MD5 when it was last read, so an unchanged
  /// file need not be hashed again. Null until the engine first reads it.
  /// Provider-free: not what any provider last synced.
  final int? fileTime;
  final int? fileSize;
  final String? fileHash;

  const SyncItem({
    required this.id,
    required this.path,
    required this.pathKey,
    this.system,
    this.game,
    this.kind,
    this.suffix,
    this.fileTime,
    this.fileSize,
    this.fileHash,
  });

  factory SyncItem.fromRow(Map<String, Object?> row) => SyncItem(
    id: row['id'] as int,
    path: row['path'] as String,
    pathKey: row['path_key'] as String,
    system: row['system'] as String?,
    game: row['game'] as String?,
    kind: row['kind'] as String?,
    suffix: row['suffix'] as String?,
    fileTime: row['file_time'] as int?,
    fileSize: row['file_size'] as int?,
    fileHash: row['file_hash'] as String?,
  );

  /// Names the id only: the path may be logged.
  @override
  String toString() => 'SyncItem($id)';
}

/// What one provider, under one account, last agreed with this device about
/// a [SyncItem] (`app_sync_remotes`, NEO-319).
class SyncRemote {
  /// The row's id; null for a remote not yet written.
  final int? id;
  final int itemId;

  /// [neoSync] or [romm], the ids `app_neo_sync_state` uses.
  final String provider;

  /// The providers a remote can belong to.
  static const String neoSync = 'neosync';
  static const String romm = 'romm';

  /// The account, `SyncScope.key`; empty while no account is known.
  final String scope;

  /// The save's id on the provider; null until a sync learns it.
  final String? serverId;

  /// The provider's revision, content hash and time of the version last
  /// synced (the base), for the engine. [serverTime] is the server's own
  /// time: null for a record copied from NeoSync, whose recorded time was a
  /// device's file time, and for RomM's 0 ("download again"), which is no
  /// time (see [syncedCloudTime]).
  final int? baseRevision;
  final String? baseHash;
  final int? serverTime;

  /// The engine's state for the pair; null until it sets one.
  final String? state;

  /// A server version this device looked at and left alone, and which core
  /// wrote this device's state then.
  final String? seenHash;
  final String? seenLocalToken;

  /// That version's row on the provider, and the provider's own time and
  /// size for it, for the engine: what the version is known by when the
  /// provider gives no hash. Only the engine sets them: NeoSync's old path
  /// clears them as it replaces [seenHash], and RomM's leaves them all as
  /// they are.
  final String? seenServerId;
  final int? seenServerTime;
  final int? seenServerSize;

  /// The provider's own record of the file's time and size at its last
  /// sync, as `app_neo_sync_state.local_modified_at`/`file_size`: kept for
  /// the old provider paths until phase G, and to be kept current by whoever
  /// writes a sync while those paths can still run. The engine reads the time
  /// too (`SyncRecordFacts.fileTime`), so it outlives them. Not the item's
  /// per-file check ([SyncItem.fileTime], [SyncItem.fileSize]).
  final int syncedFileTime;
  final int syncedFileSize;

  /// The provider's own recorded cloud time at its last sync, as
  /// `app_neo_sync_state.cloud_updated_at`, special values included (0:
  /// download again at the next launch). Interim like [syncedFileTime]: the
  /// old provider paths decide with it, the engine reads [serverTime].
  final int syncedCloudTime;

  const SyncRemote({
    this.id,
    required this.itemId,
    required this.provider,
    this.scope = '',
    this.serverId,
    this.baseRevision,
    this.baseHash,
    this.serverTime,
    this.state,
    this.seenHash,
    this.seenLocalToken,
    this.seenServerId,
    this.seenServerTime,
    this.seenServerSize,
    this.syncedFileTime = 0,
    this.syncedFileSize = 0,
    this.syncedCloudTime = 0,
  });

  factory SyncRemote.fromRow(Map<String, Object?> row) => SyncRemote(
    id: row['id'] as int,
    itemId: row['item_id'] as int,
    provider: row['provider'] as String,
    scope: row['scope'] as String,
    serverId: row['server_id'] as String?,
    baseRevision: row['base_revision'] as int?,
    baseHash: row['base_hash'] as String?,
    serverTime: row['server_time'] as int?,
    state: row['state'] as String?,
    seenHash: row['seen_hash'] as String?,
    seenLocalToken: row['seen_local_token'] as String?,
    seenServerId: row['seen_server_id'] as String?,
    seenServerTime: row['seen_server_time'] as int?,
    seenServerSize: row['seen_server_size'] as int?,
    syncedFileTime: row['synced_file_time'] as int,
    syncedFileSize: row['synced_file_size'] as int,
    syncedCloudTime: row['synced_cloud_time'] as int,
  );

  /// Names no account: the scope holds an account id, and this may be
  /// logged.
  @override
  String toString() => 'SyncRemote($id, item $itemId, $provider)';
}

/// The items the save-sync record holds under a file's key.
sealed class SyncItemLookup {
  const SyncItemLookup();
}

/// No item has the key.
class SyncItemNone extends SyncItemLookup {
  const SyncItemNone();
}

/// One item has the key and is surely this file: [item] (opened by its own
/// path).
class SyncItemOne extends SyncItemLookup {
  final SyncItem item;
  const SyncItemOne(this.item);
}

/// Which item a path means can't be told from the key: two or more items
/// share it, or the one item there may be another file (its path differs in
/// letter case and the disk doesn't show them to be one). The engine leaves
/// them alone.
class SyncItemAmbiguous extends SyncItemLookup {
  final List<SyncItem> items;
  const SyncItemAmbiguous(this.items);
}

/// The save-sync record could not be read or written. A failed read is never
/// answered as "no record": the caller has to handle this.
class SyncRecordException implements Exception {
  final String message;
  final Object? cause;

  const SyncRecordException(this.message, [this.cause]);

  @override
  String toString() =>
      'SyncRecordException: $message'
      '${cause == null ? '' : ' ($cause)'}';
}

/// Two or more of a provider's remotes for an item match the account asked
/// for and none of them exactly, so which one is its record can't be told: a
/// RomM account named without a creation time matches every account with
/// its id, an old server's and a rebuilt one's alike. Nothing is read or
/// written for it.
class SyncRemoteAmbiguous extends SyncRecordException {
  const SyncRemoteAmbiguous()
    : super('Two or more remotes match the account, none exactly');
}
