import '../../models/sync_record.dart';
import 'save_identity.dart';
import 'sync_scope.dart';

/// One provider, under one account or none: whose record the engine reads
/// and writes.
///
/// [scopeKey] is what a remote of this connection stores as its scope: the
/// account's key exactly, or `''` when no account is known.
final class SyncConnection {
  const SyncConnection._(this.provider, this.account);

  /// A NeoSync connection, signed in as [account] or, with none, a record
  /// carried over from before accounts were kept.
  ///
  /// Throws an [ArgumentError] when [account] is not a NeoSync account.
  factory SyncConnection.neoSync([SyncScope? account]) =>
      SyncConnection._checked(SyncRemote.neoSync, account);

  /// A RomM connection, as [SyncConnection.neoSync] is for NeoSync.
  ///
  /// Throws an [ArgumentError] when [account] is not a RomM account.
  factory SyncConnection.romm([SyncScope? account]) =>
      SyncConnection._checked(SyncRemote.romm, account);

  factory SyncConnection._checked(String provider, SyncScope? account) {
    final expected = provider == SyncRemote.romm
        ? SyncScopeProvider.romm
        : SyncScopeProvider.neoSync;
    if (account != null && account.provider != expected) {
      // The account is left out: it may be logged.
      throw ArgumentError('Not a $provider account', 'account');
    }
    return SyncConnection._(provider, account);
  }

  /// [SyncRemote.neoSync] or [SyncRemote.romm].
  final String provider;

  /// The account, or null when none is known.
  final SyncScope? account;

  /// The scope this connection's remotes store: the account's key, or `''`.
  String get scopeKey => account?.key ?? '';

  @override
  bool operator ==(Object other) =>
      other is SyncConnection &&
      other.provider == provider &&
      other.scopeKey == scopeKey;

  @override
  int get hashCode => Object.hash(provider, scopeKey);

  /// Names the provider only: the key holds an account id, and this may be
  /// logged.
  @override
  String toString() => 'SyncConnection($provider)';
}

/// What a set-aside remote's scope starts with: `set-aside:` and the
/// remote's own id. No account spells it ([SyncScope.parse] reads none in
/// it) and it is not the unscoped one, so the remote is kept but read by no
/// connection. The sync record's repository sets a remote aside under the
/// same prefix.
const String setAsideScopePrefix = 'set-aside:';

/// What [SyncRecordStore.dropRemote] did.
enum RemoteDrop {
  /// The connection had no remote of the item, or there was no such item.
  none,

  /// The remote went; the item has others, and stays.
  remote,

  /// The remote went, and the item with it: it was the item's last remote.
  remoteAndItem,
}

/// What [SyncRecordStore.moveItem] did.
sealed class SyncItemMove {
  const SyncItemMove();
}

/// The item now holds the new path, under its key, and has no file check.
final class SyncItemMoved extends SyncItemMove {
  const SyncItemMoved(this.item);

  final SyncItem item;
}

/// Nothing moved: other items already hold the new path's key, so it would
/// become ambiguous.
final class SyncItemMoveRefused extends SyncItemMove {
  const SyncItemMoveRefused(this.others);

  /// The items already under the key.
  final List<SyncItem> others;
}

/// Nothing moved: there is no such item.
final class SyncItemMoveNoItem extends SyncItemMove {
  const SyncItemMoveNoItem();
}

/// The sync record as the save sync engine sees it: the items (local save
/// files) and, for each, the remotes (what one provider under one account
/// last agreed with this device). The engine never reads the database
/// itself.
///
/// **Errors.** A read that fails throws a [SyncRecordException]: it is never
/// answered as "no record", which would make a synced save look never
/// synced. A write that fails throws one too, and changes nothing.
///
/// **Accounts.** A connection's remote is the one under its account's key
/// exactly, else the unscoped one (a record carried over from before
/// accounts were kept), never one of another account. A RomM account named
/// with a creation time and the same account named without one are two keys
/// here: telling them to be one account is not the store's job.
///
/// **Paths.** An item is found by its path's key (`savePathKey`), which the
/// store computes: the caller always passes paths.
abstract interface class SyncRecordStore {
  /// The item for [path]: none, one, or ambiguous (two or more items under
  /// its key, or one whose path may be another file), which the engine
  /// leaves alone.
  Future<SyncItemLookup> findItem(String path);

  /// The item for [path]: the one [findItem] finds, or a new one when its
  /// key has none. Refuses with [SyncItemAmbiguous], creating nothing, where
  /// [findItem] answers that. Never answers [SyncItemNone].
  Future<SyncItemLookup> createItem(String path);

  /// Sets what item [itemId]'s save is ([identity]; null clears it). False
  /// when there is no such item. An item's identity is read only through
  /// [identityOf], [itemsOf], [itemsOfGame], [itemsOfFolder] and
  /// [itemsUnder], never from the [SyncItem]'s own fields, which a store need
  /// not fill.
  Future<bool> setIdentity(int itemId, SaveIdentity? identity);

  /// What item [itemId]'s save is, as [setIdentity] last set it; null when
  /// none is set or there is no such item.
  Future<SaveIdentity?> identityOf(int itemId);

  /// Records the time (milliseconds since the epoch), size and MD5 of item
  /// [itemId]'s file as just read, all three at once (null clears them),
  /// so an unchanged file need not be hashed again. Record one only when
  /// the file's time was at least `fileTimeStep` older than the moment it
  /// was hashed: a newer one can hide a second write within the same step
  /// of the file's time (`FileChecked`). False when there is no such item.
  Future<bool> setFileCheck(
    int itemId, {
    required int? fileTime,
    required int? fileSize,
    required String? fileHash,
  });

  /// The items whose save is one of [game]'s ([GameSaveIdentity]), by
  /// identity. One identity can have several items: a save can have
  /// several files on a device.
  Future<Map<SaveIdentity, List<SyncItem>>> itemsOfGame(GameKey game);

  /// The items whose save is [identity]: a memory card's, say.
  Future<List<SyncItem>> itemsOf(SaveIdentity identity);

  /// The items whose save is a file of [emulator]'s standalone save folder
  /// ([FolderFileIdentity], its emulator compared in lower case, as the
  /// identity holds it), by identity, for a folder's pass. The identity
  /// keeps no folder or system: every folder of the emulator's files come,
  /// and the caller keeps those under the folder it syncs. One identity can
  /// have several items.
  Future<Map<FolderFileIdentity, List<SyncItem>>> itemsOfFolder(
    String emulator,
  );

  /// Every item whose path is under one of [folders], at any depth, each
  /// once, with what its save is (null when none is set). "Under" goes by the
  /// paths' keys (`savePathKeyPrefix`), so an item spelt another way than the
  /// folder is found too; a folder itself is not under it, and nothing is
  /// under an empty path.
  Future<List<({SyncItem item, SaveIdentity? identity})>> itemsUnder(
    Iterable<String> folders,
  );

  /// The items [itemsUnder] gives for [folders], each with [connection]'s
  /// remote of it ([remoteOf]), null when it has none: for a look through a
  /// whole folder, which would otherwise ask once or twice a file.
  Future<List<({SyncItem item, SyncRemote? remote})>> remotesUnder(
    Iterable<String> folders,
    SyncConnection connection,
  );

  /// [connection]'s remote of item [itemId]: the one under its account's
  /// key exactly, else the unscoped one; with no account, only the unscoped
  /// one. Null when there is none.
  Future<SyncRemote?> remoteOf(int itemId, SyncConnection connection);

  /// Every remote of item [itemId] except [connection]'s ([remoteOf]):
  /// other providers', other accounts', and scopes no account spells (a row
  /// set aside, say), each with its scope as stored.
  Future<List<SyncRemote>> otherRemotes(int itemId, SyncConnection connection);

  /// Writes [remote] whole as [connection]'s remote of its item, every field
  /// as given (null clearing it), the provider's own file time, size and
  /// cloud time included. It replaces [remoteOf]'s remote, keeping its id;
  /// when that is the unscoped one, the account claims it in the same step.
  /// With none, one is added. Returns the remote's id.
  ///
  /// An unscoped remote of the provider left beside the account's own is set
  /// aside in the same step ([setAsideScopePrefix]): kept, but no account
  /// reads it through the fallback any more, this one included once its own
  /// remote is dropped. So after a write with an account, no unscoped remote
  /// of the provider is left.
  ///
  /// Throws an [ArgumentError] when [remote]'s provider or scope is not
  /// [connection]'s, and a [SyncRecordException], writing nothing, when
  /// there is no such item, or when [SyncRemote.id] names a remote of the
  /// item whose scope is now neither empty nor [connection]'s: the record
  /// the caller read was given to another account, or set aside, since
  /// (RomM's account check can do so during a pass).
  Future<int> saveRemote(SyncConnection connection, SyncRemote remote);

  /// Removes [connection]'s remote of item [itemId] ([remoteOf]), and the
  /// item too when that was its last remote. Other providers' and accounts'
  /// remotes stay.
  Future<RemoteDrop> dropRemote(int itemId, SyncConnection connection);

  /// Moves item [itemId] to [newPath], keeping its identity and remotes,
  /// and clears its file check (the time, size and hash last read), which
  /// belonged to the old file. Refused when another item already has
  /// [newPath]'s key.
  Future<SyncItemMove> moveItem(int itemId, String newPath);
}
