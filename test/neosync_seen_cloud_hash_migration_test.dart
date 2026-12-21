import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';

/// Migration v202 adds `app_neo_sync_state.seen_cloud_hash`, the cloud
/// version of a save state this device looked at and left alone because
/// another core wrote it, and `seen_local_token`, the core that wrote this
/// device's state then (NEO-284).
void main() {
  late Database db;

  setUp(() {
    db = sqlite3.openInMemory();
    // The table as v199 left it.
    db.execute('''
      CREATE TABLE app_neo_sync_state (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        provider TEXT NOT NULL DEFAULT 'neosync',
        file_path TEXT NOT NULL,
        local_modified_at INTEGER NOT NULL,
        cloud_updated_at INTEGER NOT NULL,
        file_size INTEGER NOT NULL,
        file_hash TEXT,
        remote_revision INTEGER,
        UNIQUE(provider, file_path)
      )
    ''');
    db.execute(
      "INSERT INTO app_neo_sync_state (provider, file_path, local_modified_at, "
      "cloud_updated_at, file_size, file_hash, remote_revision) "
      "VALUES ('neosync', '/states/Game.state', 1, 2, 3, 'h', 4)",
    );
  });

  tearDown(() => db.close());

  Future<void> runV202() => SqliteMigrations.migrateToVersion(db, 202);

  List<String> columns() => db
      .select('PRAGMA table_info(app_neo_sync_state)')
      .map((c) => c['name'].toString())
      .toList();

  test(
    'adds seen_cloud_hash and seen_local_token when they are missing',
    () async {
      await runV202();

      expect(columns(), containsAll(['seen_cloud_hash', 'seen_local_token']));
    },
  );

  test('adds seen_local_token where only seen_cloud_hash is there', () async {
    db.execute(
      'ALTER TABLE app_neo_sync_state ADD COLUMN seen_cloud_hash TEXT',
    );

    await runV202();

    expect(columns(), contains('seen_local_token'));
  });

  test('running it again changes nothing', () async {
    await runV202();
    await runV202();

    expect(columns().where((c) => c == 'seen_cloud_hash'), hasLength(1));
    expect(columns().where((c) => c == 'seen_local_token'), hasLength(1));
  });

  test('existing rows keep their data, with nothing seen', () async {
    await runV202();

    final row = db.select('SELECT * FROM app_neo_sync_state').single;
    expect(row['file_path'], '/states/Game.state');
    expect(row['local_modified_at'], 1);
    expect(row['cloud_updated_at'], 2);
    expect(row['file_size'], 3);
    expect(row['file_hash'], 'h');
    expect(row['remote_revision'], 4);
    expect(row['seen_cloud_hash'], isNull);
    expect(row['seen_local_token'], isNull);
  });

  test('a database without the table is left alone', () async {
    db.execute('DROP TABLE app_neo_sync_state');

    await runV202();

    expect(columns(), isEmpty);
  });

  test('a fresh install has the column', () {
    final fresh = sqlite3.openInMemory();
    addTearDown(fresh.close);
    fresh.execute(SqliteMigrations.createAppNeoSyncStateTableSql);

    final names = fresh
        .select('PRAGMA table_info(app_neo_sync_state)')
        .map((c) => c['name'].toString());
    expect(names, containsAll(['seen_cloud_hash', 'seen_local_token']));
  });
}
