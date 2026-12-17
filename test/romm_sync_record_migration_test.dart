import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:sqlite3/sqlite3.dart';

// NEO-321: migration v208 copies RomM's rows of app_neo_sync_state into the
// save-sync record, where RomM reads and writes them from now on: the live
// rows under the account recorded in app_romm_link_scope (unscoped when none
// is), and the rows set aside for other accounts under theirs. NeoSync's
// were copied by v205. Steps 206 and 207 belong to changes not merged yet
// and do nothing here.
void main() {
  late Database db;

  const accountA = 'romm-account:1@1700000000';
  const accountB = 'romm-account:2@1700000000';
  const accountC = 'romm-account:3@1700000000';

  setUp(() {
    SavePathPlatform.debugCurrentOverride = SavePathPlatform.linux;
    db = sqlite3.openInMemory();
    // The sync tables as v205 left them.
    db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    db.execute(SqliteMigrations.createAppRommLinkScopeTableSql);
    db.execute(SqliteMigrations.createAppRommParkedRowsTableSql);
    db.execute(SqliteMigrations.createAppSyncItemsTableSql);
    db.execute(SqliteMigrations.createAppSyncItemsPathKeyIndexSql);
    db.execute(SqliteMigrations.createAppSyncRemotesTableSql);
  });

  tearDown(() {
    SavePathPlatform.debugCurrentOverride = null;
    db.close();
  });

  void live(
    String provider,
    String path, {
    int modified = 100,
    int cloud = 200,
    int size = 300,
    String? hash = 'h',
  }) => db.execute(
    'INSERT INTO app_neo_sync_state (provider, file_path, local_modified_at, '
    'cloud_updated_at, file_size, file_hash) VALUES (?, ?, ?, ?, ?, ?)',
    [provider, path, modified, cloud, size, hash],
  );

  void parked(String scope, Map<String, Object?> row) => db.execute(
    'INSERT INTO app_romm_parked_rows (scope, source_table, row_json) '
    "VALUES (?, 'app_neo_sync_state', ?)",
    [scope, jsonEncode(row)],
  );

  void recordAccount(String scope) => db.execute(
    'INSERT INTO app_romm_link_scope (id, scope) VALUES (1, ?)',
    [scope],
  );

  Future<void> runV208() => SqliteMigrations.migrateToVersion(db, 208);

  List<SyncRemote> remotes() => [
    for (final row in db.select('SELECT * FROM app_sync_remotes ORDER BY id'))
      SyncRemote.fromRow(row),
  ];

  List<SyncItem> items() => [
    for (final row in db.select('SELECT * FROM app_sync_items ORDER BY id'))
      SyncItem.fromRow(row),
  ];

  String pathOf(SyncRemote remote) =>
      items().singleWhere((item) => item.id == remote.itemId).path;

  test("copies RomM's live rows under the account recorded, with the "
      'interim fields exact and the cloud time as server time', () async {
    recordAccount(accountA);
    live('romm', '/saves/Game.srm', hash: 'r1');

    await runV208();

    final remote = remotes().single;
    expect(remote.provider, 'romm');
    expect(remote.scope, accountA);
    expect(remote.syncedFileTime, 100);
    expect(remote.syncedCloudTime, 200);
    expect(remote.syncedFileSize, 300);
    expect(remote.baseHash, 'r1');
    expect(remote.serverTime, 200);
    expect(remote.baseRevision, isNull);
    expect(remote.seenHash, isNull);
    expect(remote.serverId, isNull);
    expect(remote.state, isNull);
  });

  test('copies them unscoped when no account is recorded', () async {
    live('romm', '/saves/Game.srm');

    await runV208();

    expect(remotes().single.scope, '');
  });

  test('copies the rows set aside under the account each was set aside for, '
      'beside the live ones', () async {
    recordAccount(accountA);
    live('romm', '/saves/Game.srm', hash: 'a');
    parked(accountB, {
      'id': 1,
      'provider': 'romm',
      'file_path': '/saves/Game.srm',
      'local_modified_at': 10,
      'cloud_updated_at': 20,
      'file_size': 30,
      'file_hash': 'b',
    });
    parked(accountC, {
      'id': 2,
      'provider': 'romm',
      'file_path': '/saves/Other.srm',
      'local_modified_at': 40,
      'cloud_updated_at': 0,
      'file_size': 60,
      'file_hash': 'c',
    });

    await runV208();

    final byHash = {for (final r in remotes()) r.baseHash: r};
    expect(byHash.keys, unorderedEquals(['a', 'b', 'c']));
    expect(byHash['a']!.scope, accountA);
    expect(byHash['b']!.scope, accountB);
    expect(byHash['b']!.syncedFileTime, 10);
    expect(byHash['b']!.serverTime, 20);
    expect(byHash['c']!.scope, accountC);
    expect(pathOf(byHash['c']!), '/saves/Other.srm');
    expect(
      byHash['a']!.itemId,
      byHash['b']!.itemId,
      reason: 'one file, two accounts: one item, two remotes',
    );
    expect(
      db.select('SELECT * FROM app_romm_parked_rows'),
      hasLength(2),
      reason: 'the rows set aside stay where they are',
    );
  });

  test('special values carry over unchanged', () async {
    // Download again: cloud time 0. Changed on both sides: file time 0, no
    // hash.
    live('romm', '/saves/Again.srm', cloud: 0, hash: 'again');
    live('romm', '/saves/Both.srm', modified: 0, hash: null);

    await runV208();

    final [again, both] = remotes();
    expect(again.syncedCloudTime, 0);
    expect(again.serverTime, isNull, reason: '0 is no time');
    expect(again.baseHash, 'again');
    expect(both.syncedFileTime, 0);
    expect(both.baseHash, isNull);
    expect(both.serverTime, 200);
  });

  test('two spellings of one file become one record, the row written '
      'last', () async {
    live('romm', '/saves/x/../Card.mcd', modified: 2000, hash: 'first');
    live('romm', '/saves/Card.mcd', modified: 1000, hash: 'last');

    await runV208();

    expect(items(), hasLength(1));
    expect(remotes().single.baseHash, 'last');
    expect(remotes().single.syncedFileTime, 1000);
  });

  test("does not copy NeoSync's rows again, and leaves every old row where "
      'it is', () async {
    live('neosync', '/saves/Game.srm');
    live('romm', '/saves/Game.srm');

    await runV208();

    expect(remotes().map((r) => r.provider), ['romm']);
    expect(db.select('SELECT * FROM app_neo_sync_state'), hasLength(2));
  });

  test('can run twice', () async {
    recordAccount(accountA);
    live('romm', '/saves/Game.srm');
    parked(accountB, {
      'id': 1,
      'provider': 'romm',
      'file_path': '/saves/Game.srm',
    });
    await runV208();
    final once = [
      for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
    ];

    await runV208();

    expect([
      for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
    ], once);
    expect(items(), hasLength(1));
  });

  test('creates the tables when v203 was missed', () async {
    db.execute('DROP TABLE app_sync_remotes');
    db.execute('DROP TABLE app_sync_items');
    live('romm', '/saves/Game.srm');

    await runV208();

    expect(remotes(), hasLength(1));
  });

  test('throws when the copy fails, leaving the record as it was', () async {
    live('neosync', '/saves/Game.srm');
    await SqliteMigrations.migrateToVersion(db, 205);
    final before = [
      for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
    ];
    live('romm', '/saves/Game.srm');
    live('romm', '/saves/Other.srm');
    db.execute(
      'CREATE TRIGGER fail_copy BEFORE INSERT ON app_sync_remotes '
      "WHEN NEW.provider = 'romm' AND NEW.item_id > 1 "
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );

    await expectLater(runV208(), throwsA(isA<SyncRecordException>()));
    expect(
      [
        for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
      ],
      before,
      reason: 'rolled back, the first RomM remote too',
    );
    expect(items(), hasLength(1));
  });

  test('steps 206 and 207 do nothing, and an upgrade from 205 runs '
      '208', () async {
    recordAccount(accountA);
    live('romm', '/saves/Game.srm');

    for (final version in [206, 207]) {
      await SqliteMigrations.migrateToVersion(db, version);
      expect(remotes(), isEmpty, reason: 'v$version');
    }
    await runV208();

    expect(remotes().single.scope, accountA);
  });
}
