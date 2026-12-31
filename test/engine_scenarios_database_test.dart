import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/database_sync_record_store.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';

import 'engine_scenarios_test.dart' as scenarios;
import 'support/database_sync_record.dart';
import 'support/engine_scenario_fakes.dart';

// Every scenario of engine_scenarios_test.dart again, each device's record
// in a database of its own.
void main() {
  final inMemory = newScenarioStore;
  setUp(() => newScenarioStore = _DatabaseScenarioStore.new);
  tearDown(() => newScenarioStore = inMemory);

  scenarios.main();
}

/// A [DatabaseSyncRecordStore] on its own database. The app has one
/// database, so each call first makes this store's the app's; the scenarios
/// never have two devices' calls under way at once.
class _DatabaseScenarioStore implements ScenarioStore {
  final _db = SyncRecordDatabase();

  @override
  int moves = 0;

  DatabaseSyncRecordStore get _store {
    _db.use();
    return const DatabaseSyncRecordStore(platform: SavePathPlatform.linux);
  }

  @override
  List<SyncRemote> allRemotes(int itemId) => _db.allRemotes(itemId);

  @override
  Future<int> addRawRemote(SyncRemote remote) => _db.addRawRemote(remote);

  @override
  Future<SyncItem> addItemBeside(String path) => _db.addItemBeside(path);

  @override
  Future<SyncItemLookup> findItem(String path) => _store.findItem(path);

  @override
  Future<SyncItemLookup> createItem(String path) => _store.createItem(path);

  @override
  Future<bool> setIdentity(int itemId, SaveIdentity? identity) =>
      _store.setIdentity(itemId, identity);

  @override
  Future<SaveIdentity?> identityOf(int itemId) => _store.identityOf(itemId);

  @override
  Future<bool> setFileCheck(
    int itemId, {
    required int? fileTime,
    required int? fileSize,
    required String? fileHash,
  }) => _store.setFileCheck(
    itemId,
    fileTime: fileTime,
    fileSize: fileSize,
    fileHash: fileHash,
  );

  @override
  Future<Map<SaveIdentity, List<SyncItem>>> itemsOfGame(GameKey game) =>
      _store.itemsOfGame(game);

  @override
  Future<List<SyncItem>> itemsOf(SaveIdentity identity) =>
      _store.itemsOf(identity);

  @override
  Future<Map<FolderFileIdentity, List<SyncItem>>> itemsOfFolder(
    String emulator,
  ) => _store.itemsOfFolder(emulator);

  @override
  Future<List<({SyncItem item, SaveIdentity? identity})>> itemsUnder(
    Iterable<String> folders,
  ) => _store.itemsUnder(folders);

  @override
  Future<List<({SyncItem item, SyncRemote? remote})>> remotesUnder(
    Iterable<String> folders,
    SyncConnection connection,
  ) => _store.remotesUnder(folders, connection);

  @override
  Future<SyncRemote?> remoteOf(int itemId, SyncConnection connection) =>
      _store.remoteOf(itemId, connection);

  @override
  Future<List<SyncRemote>> otherRemotes(
    int itemId,
    SyncConnection connection,
  ) => _store.otherRemotes(itemId, connection);

  @override
  Future<int> saveRemote(SyncConnection connection, SyncRemote remote) =>
      _store.saveRemote(connection, remote);

  @override
  Future<RemoteDrop> dropRemote(int itemId, SyncConnection connection) =>
      _store.dropRemote(itemId, connection);

  @override
  Future<SyncItemMove> moveItem(int itemId, String newPath) {
    moves++;
    return _store.moveItem(itemId, newPath);
  }
}
