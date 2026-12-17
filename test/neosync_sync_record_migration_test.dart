import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:sqlite3/sqlite3.dart';

// NEO-320: migration v205 copies NeoSync's rows of app_neo_sync_state into
// the save-sync record, where NeoSync reads and writes them from now on.
// RomM's rows stay for its own step (NEO-321).
void main() {
  late Database db;

  setUp(() {
    SavePathPlatform.debugCurrentOverride = SavePathPlatform.linux;
    db = sqlite3.openInMemory();
    // The sync tables as v203 left them.
    db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    db.execute(SqliteMigrations.createAppRommLinkScopeTableSql);
    db.execute(SqliteMigrations.createAppRommParkedRowsTableSql);
    db.execute(SqliteMigrations.createAppSyncItemsTableSql);
    db.execute(SqliteMigrations.createAppSyncItemsPathKeyIndexSql);
    db.execute(SqliteMigrations.createAppSyncRemotesTableSql);
    for (final (provider, path, hash, revision) in [
      ('neosync', '/saves/Game.srm', 'n1', 4),
      ('neosync', '/saves/Other.state', null, null),
      ('romm', '/saves/Game.srm', 'r1', null),
    ]) {
      db.execute(
        'INSERT INTO app_neo_sync_state (provider, file_path, '
        'local_modified_at, cloud_updated_at, file_size, file_hash, '
        'remote_revision, seen_cloud_hash, seen_local_token) '
        'VALUES (?, ?, 100, 200, 300, ?, ?, ?, ?)',
        [
          provider,
          path,
          hash,
          revision,
          hash == null ? null : 'seen',
          hash == null ? null : 'tok',
        ],
      );
    }
  });

  tearDown(() {
    SavePathPlatform.debugCurrentOverride = null;
    db.close();
  });

  Future<void> runV205() => SqliteMigrations.migrateToVersion(db, 205);

  List<SyncRemote> remotes() => [
    for (final row in db.select('SELECT * FROM app_sync_remotes ORDER BY id'))
      SyncRemote.fromRow(row),
  ];

  List<SyncItem> items() => [
    for (final row in db.select('SELECT * FROM app_sync_items ORDER BY id'))
      SyncItem.fromRow(row),
  ];

  test("copies NeoSync's rows, unscoped, with the interim fields exact and "
      'no server time', () async {
    await runV205();

    expect(items().map((item) => item.path), [
      '/saves/Game.srm',
      '/saves/Other.state',
    ]);
    final [game, other] = remotes();
    expect(game.provider, 'neosync');
    expect(game.scope, '');
    expect(game.syncedFileTime, 100);
    expect(game.syncedCloudTime, 200);
    expect(game.syncedFileSize, 300);
    expect(game.baseHash, 'n1');
    expect(game.baseRevision, 4);
    expect(game.seenHash, 'seen');
    expect(game.seenLocalToken, 'tok');
    expect(game.serverTime, isNull);
    expect(other.baseHash, isNull);
    expect(other.baseRevision, isNull);
    expect(other.serverTime, isNull);
  });

  test("leaves RomM's rows for its own step, and every old row where it "
      'is', () async {
    await runV205();

    expect(remotes().where((r) => r.provider == 'romm'), isEmpty);
    expect(db.select('SELECT * FROM app_neo_sync_state'), hasLength(3));
  });

  test('can run twice', () async {
    await runV205();
    final once = [
      for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
    ];

    await runV205();

    expect([
      for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
    ], once);
    expect(items(), hasLength(2));
  });

  test('creates the tables when v203 was missed', () async {
    db.execute('DROP TABLE app_sync_remotes');
    db.execute('DROP TABLE app_sync_items');

    await runV205();

    expect(remotes(), hasLength(2));
  });

  test('throws when the copy fails, leaving the record as it was', () async {
    db.execute(
      'CREATE TRIGGER fail_copy BEFORE INSERT ON app_sync_remotes '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );

    await expectLater(runV205(), throwsA(isA<SyncRecordException>()));
    expect(items(), isEmpty, reason: 'rolled back');
    expect(remotes(), isEmpty);
  });
}
