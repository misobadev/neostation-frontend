import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:sqlite3/sqlite3.dart';

// NEO-319: migration v203 adds the save-sync record's two tables, empty.
// Nothing is copied into them here: each provider's rows are copied when that
// provider moves to the record (NEO-320, NEO-321).
void main() {
  late Database db;

  setUp(() {
    db = sqlite3.openInMemory();
    // The sync tables as v202 left them, with a row in each.
    db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    db.execute(SqliteMigrations.createAppRommLinkScopeTableSql);
    db.execute(SqliteMigrations.createAppRommParkedRowsTableSql);
    db.execute(
      "INSERT INTO app_neo_sync_state (provider, file_path, local_modified_at, "
      "cloud_updated_at, file_size, file_hash) "
      "VALUES ('neosync', '/saves/Game.srm', 1, 2, 3, 'h')",
    );
  });

  tearDown(() => db.close());

  Future<void> runV203() => SqliteMigrations.migrateToVersion(db, 203);

  List<String> columnsOf(Database database, String table) => database
      .select('PRAGMA table_info($table)')
      .map((c) => c['name'].toString())
      .toList();

  Set<String> indexesOf(String table) => {
    for (final row in db.select('PRAGMA index_list($table)'))
      row['name'] as String,
  };

  const itemColumns = [
    'id',
    'path',
    'path_key',
    'system',
    'game',
    'kind',
    'suffix',
    'file_time',
    'file_size',
    'file_hash',
    'updated_at',
  ];
  const remoteColumns = [
    'id',
    'item_id',
    'provider',
    'scope',
    'server_id',
    'base_revision',
    'base_hash',
    'server_time',
    'state',
    'seen_hash',
    'seen_local_token',
    'synced_file_time',
    'synced_file_size',
    'synced_cloud_time',
    'updated_at',
  ];

  test('creates both tables, empty, on an old database', () async {
    await runV203();

    expect(columnsOf(db, 'app_sync_items'), itemColumns);
    expect(columnsOf(db, 'app_sync_remotes'), remoteColumns);
    expect(db.select('SELECT * FROM app_sync_items'), isEmpty);
    expect(db.select('SELECT * FROM app_sync_remotes'), isEmpty);
    expect(indexesOf('app_sync_items'), contains('idx_sync_items_path_key'));
  });

  test('copies nothing and leaves the old record alone', () async {
    final before = db.select('SELECT * FROM app_neo_sync_state').toList();

    await runV203();

    expect(db.select('SELECT * FROM app_neo_sync_state').toList(), before);
  });

  test('running it again changes nothing', () async {
    await runV203();
    db.execute(
      "INSERT INTO app_sync_items (path, path_key) VALUES ('/a', '/a')",
    );
    db.execute(
      "INSERT INTO app_sync_remotes (item_id, provider) VALUES (1, 'romm')",
    );

    await runV203();

    expect(db.select('SELECT path FROM app_sync_items').single['path'], '/a');
    expect(db.select('SELECT * FROM app_sync_remotes'), hasLength(1));
  });

  test('a path is unique, a key is not', () async {
    await runV203();
    db.execute(
      "INSERT INTO app_sync_items (path, path_key) VALUES ('/s/A.srm', '/s/a.srm')",
    );
    db.execute(
      "INSERT INTO app_sync_items (path, path_key) VALUES ('/s/a.srm', '/s/a.srm')",
    );

    expect(
      () => db.execute(
        "INSERT INTO app_sync_items (path, path_key) VALUES ('/s/a.srm', '/x')",
      ),
      throwsA(isA<SqliteException>()),
    );
  });

  test('one remote per item, provider and scope; the scope defaults to '
      'empty', () async {
    await runV203();
    db.execute(
      "INSERT INTO app_sync_items (path, path_key) VALUES ('/a', '/a')",
    );
    db.execute(
      "INSERT INTO app_sync_remotes (item_id, provider) VALUES (1, 'romm')",
    );
    db.execute(
      "INSERT INTO app_sync_remotes (item_id, provider) VALUES (1, 'neosync')",
    );
    db.execute(
      "INSERT INTO app_sync_remotes (item_id, provider, scope) "
      "VALUES (1, 'romm', 'romm-account:1')",
    );

    final remote = db
        .select("SELECT * FROM app_sync_remotes WHERE scope = ''")
        .first;
    expect(remote['synced_file_time'], 0);
    expect(remote['synced_file_size'], 0);
    expect(remote['state'], isNull);
    expect(
      () => db.execute(
        "INSERT INTO app_sync_remotes (item_id, provider) VALUES (1, 'romm')",
      ),
      throwsA(isA<SqliteException>()),
    );
  });

  test('with foreign keys on, an item with remotes is never deleted by a '
      'cascade', () async {
    await runV203();
    db.execute('PRAGMA foreign_keys = ON');
    db.execute(
      "INSERT INTO app_sync_items (path, path_key) VALUES ('/a', '/a')",
    );
    db.execute(
      "INSERT INTO app_sync_remotes (item_id, provider) VALUES (1, 'romm')",
    );

    expect(
      () => db.execute('DELETE FROM app_sync_items WHERE id = 1'),
      throwsA(isA<SqliteException>()),
    );
    expect(db.select('SELECT * FROM app_sync_remotes'), hasLength(1));
  });

  group('fresh install', () {
    // `_onCreate` never runs migrations: a new database gets its tables from
    // the list in `_createAppTables`. Read from the source, as the other
    // fresh-install checks do.
    final service = File('lib/data/datasources/sqlite_service.dart')
        .readAsStringSync();

    test('creates both tables and the index', () {
      for (final constant in [
        'createAppSyncItemsTableSql',
        'createAppSyncItemsPathKeyIndexSql',
        'createAppSyncRemotesCurrentTableSql',
      ]) {
        expect(
          service,
          contains('SqliteMigrations.$constant,'),
          reason: '$constant is not in the fresh-install list',
        );
      }
    });

    test('the database version reaches v203', () {
      final version = int.parse(
        RegExp(r'static const int _databaseVersion = (\d+);')
            .firstMatch(service)!
            .group(1)!,
      );
      expect(version, greaterThanOrEqualTo(203));
    });
  });
}
