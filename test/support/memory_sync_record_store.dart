import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';

/// A [SyncRecordStore] held in memory, for the engine's tests: several can
/// stand for several devices.
///
/// Paths are keyed as [platform] keys them. One item under a key is surely
/// its path's file only when the two are spelt alike once normalised with
/// letter case kept; the disk is never asked. An item's identity is held on
/// its own row, as the record's columns will hold it.
///
/// [failNext] makes the next call fail as a database would. Every write is
/// made on a copy that only replaces the record once the call succeeds, so a
/// failed write changes nothing.
class MemorySyncRecordStore implements SyncRecordStore {
  MemorySyncRecordStore({this.platform = SavePathPlatform.linux});

  final SavePathPlatform platform;

  var _state = _State();
  var _failures = 0;

  /// Makes the next call fail: a read throws a [SyncRecordException], and a
  /// write throws one after its changes are made on the copy, so none
  /// reaches the record.
  void failNext() => _failures++;

  /// Adds an item for [path] beside any already under its key, as the
  /// record's copy and NeoSync's per-spelling items can, and returns it.
  Future<SyncItem> addItemBeside(String path) => _write((s) {
    final item = SyncItem(id: s.nextItemId++, path: path, pathKey: _key(path));
    s.rows[item.id] = _Row(item);
    return item;
  });

  /// Adds [remote] with its scope as given, one no connection spells
  /// included (a row set aside, say), and returns its id.
  Future<int> addRawRemote(SyncRemote remote) => _write((s) {
    if (!s.rows.containsKey(remote.itemId)) _noItem();
    final id = s.nextRemoteId++;
    s.remotes[id] = _withScope(remote, id, remote.scope);
    return id;
  });

  /// Every remote of item [itemId], whoever's, in the order added.
  List<SyncRemote> allRemotes(int itemId) => [
    for (final remote in _state.remotes.values)
      if (remote.itemId == itemId) remote,
  ];

  @override
  Future<SyncItemLookup> findItem(String path) =>
      _read((s) => _lookup(s, path));

  @override
  Future<SyncItemLookup> createItem(String path) => _write((s) {
    final found = _lookup(s, path);
    if (found is! SyncItemNone) return found;
    final item = SyncItem(id: s.nextItemId++, path: path, pathKey: _key(path));
    s.rows[item.id] = _Row(item);
    return SyncItemOne(item);
  });

  @override
  Future<bool> setIdentity(int itemId, SaveIdentity? identity) => _write((s) {
    final row = s.rows[itemId];
    if (row == null) return false;
    s.rows[itemId] = _Row(row.item, identity);
    return true;
  });

  @override
  Future<SaveIdentity?> identityOf(int itemId) =>
      _read((s) => s.rows[itemId]?.identity);

  @override
  Future<bool> setFileCheck(
    int itemId, {
    required int? fileTime,
    required int? fileSize,
    required String? fileHash,
  }) => _write((s) {
    final row = s.rows[itemId];
    if (row == null) return false;
    s.rows[itemId] = _Row(
      _item(
        row.item,
        path: row.item.path,
        pathKey: row.item.pathKey,
        fileTime: fileTime,
        fileSize: fileSize,
        fileHash: fileHash,
      ),
      row.identity,
    );
    return true;
  });

  @override
  Future<Map<SaveIdentity, List<SyncItem>>> itemsOfGame(GameKey game) =>
      _read((s) {
        final found = <SaveIdentity, List<SyncItem>>{};
        for (final row in s.rows.values) {
          final identity = row.identity;
          if (identity is GameSaveIdentity && identity.game == game) {
            found.putIfAbsent(identity, () => []).add(row.item);
          }
        }
        return found;
      });

  @override
  Future<List<SyncItem>> itemsOf(SaveIdentity identity) => _read(
    (s) => [
      for (final row in s.rows.values)
        if (row.identity == identity) row.item,
    ],
  );

  @override
  Future<Map<FolderFileIdentity, List<SyncItem>>> itemsOfFolder(
    String emulator,
  ) => _read((s) {
    final folder = emulator.toLowerCase();
    final found = <FolderFileIdentity, List<SyncItem>>{};
    for (final row in s.rows.values) {
      final identity = row.identity;
      if (identity is FolderFileIdentity && identity.emulator == folder) {
        found.putIfAbsent(identity, () => []).add(row.item);
      }
    }
    return found;
  });

  @override
  Future<List<({SyncItem item, SaveIdentity? identity})>> itemsUnder(
    Iterable<String> folders,
  ) => _read((s) {
    final prefixes = [
      for (final folder in folders)
        ?savePathKeyPrefix(folder, platform: platform),
    ];
    bool under(String key) => prefixes.any(
      (prefix) => key.length > prefix.length && key.startsWith(prefix),
    );
    return [
      for (final row in s.rows.values)
        if (under(row.item.pathKey)) (item: row.item, identity: row.identity),
    ];
  });

  @override
  Future<List<({SyncItem item, SyncRemote? remote})>> remotesUnder(
    Iterable<String> folders,
    SyncConnection connection,
  ) async => [
    for (final (:item, identity: _) in await itemsUnder(folders))
      (item: item, remote: _remoteOf(_state, item.id, connection)),
  ];

  @override
  Future<SyncRemote?> remoteOf(int itemId, SyncConnection connection) =>
      _read((s) => _remoteOf(s, itemId, connection));

  @override
  Future<List<SyncRemote>> otherRemotes(
    int itemId,
    SyncConnection connection,
  ) => _read((s) {
    final own = _remoteOf(s, itemId, connection);
    return [
      for (final remote in s.remotes.values)
        if (remote.itemId == itemId && remote.id != own?.id) remote,
    ];
  });

  @override
  Future<int> saveRemote(SyncConnection connection, SyncRemote remote) {
    if (remote.provider != connection.provider ||
        remote.scope != connection.scopeKey) {
      throw ArgumentError('Not the connection\'s remote', 'remote');
    }
    return _write((s) {
      if (!s.rows.containsKey(remote.itemId)) _noItem();
      final read = s.remotes[remote.id];
      if (read != null &&
          read.itemId == remote.itemId &&
          read.scope.isNotEmpty &&
          read.scope != remote.scope) {
        throw const SyncRecordException('The remote is another account\'s now');
      }
      final current = _remoteOf(s, remote.itemId, connection);
      final id = current?.id ?? s.nextRemoteId++;
      // Taking the connection's scope claims an unscoped remote.
      s.remotes[id] = _withScope(remote, id, remote.scope);
      if (remote.scope.isNotEmpty) {
        // An unscoped remote left beside the account's own is set aside, so
        // no account reads it through the fallback any more.
        final leftover = _unscoped(s, remote.itemId, remote.provider);
        if (leftover != null) {
          s.remotes[leftover.id!] = _withScope(
            leftover,
            leftover.id!,
            '$setAsideScopePrefix${leftover.id}',
          );
        }
      }
      return id;
    });
  }

  @override
  Future<RemoteDrop> dropRemote(int itemId, SyncConnection connection) =>
      _write((s) {
        final own = _remoteOf(s, itemId, connection);
        if (own == null) return RemoteDrop.none;
        s.remotes.remove(own.id);
        if (s.remotes.values.any((r) => r.itemId == itemId)) {
          return RemoteDrop.remote;
        }
        s.rows.remove(itemId);
        return RemoteDrop.remoteAndItem;
      });

  @override
  Future<SyncItemMove> moveItem(int itemId, String newPath) => _write((s) {
    final row = s.rows[itemId];
    if (row == null) return const SyncItemMoveNoItem();
    final key = _key(newPath);
    final others = [
      for (final other in s.rows.values)
        if (other.item.id != itemId && other.item.pathKey == key) other.item,
    ];
    if (others.isNotEmpty) return SyncItemMoveRefused(others);
    // The file check belonged to the old file, so it goes.
    final moved = _item(row.item, path: newPath, pathKey: key);
    s.rows[itemId] = _Row(moved, row.identity);
    return SyncItemMoved(moved);
  });

  String _key(String path) => savePathKey(path, platform: platform);

  SyncItemLookup _lookup(_State s, String path) {
    final key = _key(path);
    final items = [
      for (final row in s.rows.values)
        if (row.item.pathKey == key) row.item,
    ];
    return switch (items) {
      [] => const SyncItemNone(),
      [final item] when _spelling(item.path) == _spelling(path) => SyncItemOne(
        item,
      ),
      _ => SyncItemAmbiguous(items),
    };
  }

  String _spelling(String path) =>
      savePathKey(path, platform: platform, foldCase: false);

  /// The remote under the connection's key exactly, else the unscoped one.
  static SyncRemote? _remoteOf(
    _State s,
    int itemId,
    SyncConnection connection,
  ) {
    for (final remote in s.remotes.values) {
      if (remote.itemId == itemId &&
          remote.provider == connection.provider &&
          remote.scope == connection.scopeKey) {
        return remote;
      }
    }
    return _unscoped(s, itemId, connection.provider);
  }

  static SyncRemote? _unscoped(_State s, int itemId, String provider) {
    for (final remote in s.remotes.values) {
      if (remote.itemId == itemId &&
          remote.provider == provider &&
          remote.scope.isEmpty) {
        return remote;
      }
    }
    return null;
  }

  Never _noItem() => throw const SyncRecordException('No such item');

  Future<T> _read<T>(T Function(_State s) action) async {
    _failIfAsked();
    return action(_state);
  }

  Future<T> _write<T>(T Function(_State s) action) async {
    final copy = _state.copy();
    final result = action(copy);
    _failIfAsked();
    _state = copy;
    return result;
  }

  void _failIfAsked() {
    if (_failures == 0) return;
    _failures--;
    throw const SyncRecordException('Could not reach the record');
  }

  /// [i] at [path] and [pathKey], with the file check given (none by
  /// default).
  static SyncItem _item(
    SyncItem i, {
    required String path,
    required String pathKey,
    int? fileTime,
    int? fileSize,
    String? fileHash,
  }) => SyncItem(
    id: i.id,
    path: path,
    pathKey: pathKey,
    system: i.system,
    game: i.game,
    kind: i.kind,
    suffix: i.suffix,
    fileTime: fileTime,
    fileSize: fileSize,
    fileHash: fileHash,
  );

  static SyncRemote _withScope(SyncRemote r, int id, String scope) =>
      SyncRemote(
        id: id,
        itemId: r.itemId,
        provider: r.provider,
        scope: scope,
        serverId: r.serverId,
        baseRevision: r.baseRevision,
        baseHash: r.baseHash,
        serverTime: r.serverTime,
        state: r.state,
        seenHash: r.seenHash,
        seenLocalToken: r.seenLocalToken,
        seenServerId: r.seenServerId,
        seenServerTime: r.seenServerTime,
        seenServerSize: r.seenServerSize,
        syncedFileTime: r.syncedFileTime,
        syncedFileSize: r.syncedFileSize,
        syncedCloudTime: r.syncedCloudTime,
      );
}

/// One item and what its save is.
class _Row {
  const _Row(this.item, [this.identity]);

  final SyncItem item;
  final SaveIdentity? identity;
}

class _State {
  _State();

  int nextItemId = 1;
  int nextRemoteId = 1;
  Map<int, _Row> rows = {};
  Map<int, SyncRemote> remotes = {};

  _State copy() => _State()
    ..nextItemId = nextItemId
    ..nextRemoteId = nextRemoteId
    ..rows = Map.of(rows)
    ..remotes = Map.of(remotes);
}
