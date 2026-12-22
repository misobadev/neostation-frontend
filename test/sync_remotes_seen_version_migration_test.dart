import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/sync_remotes_v209.dart';

/// Tests for migration v212, which adds `app_sync_remotes.seen_server_id`,
/// `seen_server_time` and `seen_server_size`: the server row, time and size of
/// a state version this device looked at and left alone.
void main() {
  late Database db;

  setUp(() => db = sqlite3.openInMemory());

  tearDown(() => db.close());

  Future<void> runV212() => SqliteMigrations.migrateToVersion(db, 212);

  Map<String, String> columns() => {
    for (final column in db.select('PRAGMA table_info(app_sync_remotes)'))
      column['name'] as String: column['type'] as String,
  };

  List<Map<String, Object?>> rows() => [
    for (final row in db.select('SELECT * FROM app_sync_remotes ORDER BY id'))
      {...row},
  ];

  /// The record as v209 left it, with a NeoSync remote holding a version seen
  /// and a RomM one, each column set where its provider sets it.
  void createAtV209() {
    db.execute(SqliteMigrations.createAppSyncItemsTableSql);
    db.execute(createAppSyncRemotesTableAtV209Sql);
    db.execute(
      'INSERT INTO app_sync_items (id, path, path_key) '
      "VALUES (3, '/saves/Game.state', '/saves/game.state')",
    );
    db.execute(
      'INSERT INTO app_sync_remotes VALUES '
      "(5, 3, 'neosync', 'neosync-user:a', 'file-7', 4, 'base', NULL, "
      "'synced', 'seen', 'core', 10, 20, 30, '2026-01-02 03:04:05'), "
      "(9, 3, 'romm', '', NULL, NULL, 'other', 40, NULL, NULL, NULL, 11, 21, "
      "40, '2026-01-02 03:04:06')",
    );
  }

  test("v203's definition is still the one devices have", () async {
    db.execute(createAppSyncRemotesTableAtV209Sql);
    final onDevices = db.select('PRAGMA table_info(app_sync_remotes)').rows;
    db.execute('DROP TABLE app_sync_remotes');
    db.execute(SqliteMigrations.createAppSyncRemotesTableSql);

    expect(db.select('PRAGMA table_info(app_sync_remotes)').rows, onDevices);
  });

  group('migration v212', () {
    test(
      'adds the three columns, null, and keeps every row as it was',
      () async {
        createAtV209();
        final before = rows();
        expect(before, hasLength(2));
        expect(columns().keys, isNot(contains('seen_server_id')));
        expect(columns().keys, isNot(contains('seen_server_time')));
        expect(columns().keys, isNot(contains('seen_server_size')));

        await runV212();

        expect(columns()['seen_server_id'], 'TEXT');
        expect(columns()['seen_server_time'], 'INTEGER');
        expect(columns()['seen_server_size'], 'INTEGER');
        expect(rows(), [
          for (final row in before)
            {
              ...row,
              'seen_server_id': null,
              'seen_server_time': null,
              'seen_server_size': null,
            },
        ]);
      },
    );

    test('running it again changes nothing', () async {
      createAtV209();
      await runV212();
      db.execute(
        "UPDATE app_sync_remotes SET seen_server_id = '8', "
        'seen_server_time = 50, seen_server_size = 60 WHERE id = 5',
      );
      final before = rows();
      final columnsBefore = columns();

      await runV212();

      expect(columns(), columnsBefore);
      expect(rows(), before);
    });

    test('adds only the columns that are missing', () async {
      createAtV209();
      db.execute('ALTER TABLE app_sync_remotes ADD COLUMN seen_server_id TEXT');

      await runV212();

      expect(columns()['seen_server_time'], 'INTEGER');
      expect(columns()['seen_server_size'], 'INTEGER');
    });

    test('leaves a fresh install\'s table as it is', () async {
      db.execute(SqliteMigrations.createAppSyncRemotesCurrentTableSql);
      final before = columns();
      expect(
        before.keys,
        containsAll(['seen_server_id', 'seen_server_time', 'seen_server_size']),
      );

      await runV212();

      expect(columns(), before);
    });

    test('does nothing when there is no record table', () async {
      await runV212();

      expect(db.select('SELECT name FROM sqlite_master'), isEmpty);
    });
  });
}
