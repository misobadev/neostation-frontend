import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_database_service.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/system_model.dart';

import 'database_test_helper.dart';

/// The Android board now refreshes its apps every time it opens, so the
/// installed-apps sync runs far more often than the ROM scan used to run it.
/// A failed package query comes back as an empty list, and syncing that would
/// delete every app along with its hidden flag and play time.
void main() {
  final dbHelper = DatabaseTestHelper();
  late dynamic db;

  const androidSystem = SystemModel(
    id: 'android',
    realName: 'Android',
    folderName: 'android',
    iconImage: '',
    color: '#000000',
  );

  Map<String, dynamic> app(String package, String name) => {
    'package': package,
    'name': name,
  };

  setUp(() async {
    db = await dbHelper.setUp();
    // The collections tables (v139) and their smart columns (v163).
    await SqliteMigrations.migrateToVersion(db.rawDb, 139);
    await SqliteMigrations.migrateToVersion(db.rawDb, 163);
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) "
      "VALUES ('android', 'Android', 'android')",
    );
  });

  tearDown(() async {
    await dbHelper.tearDown();
  });

  Future<List<Map<String, Object?>>> appRows() async {
    return await db.rawQuery(
      "SELECT rom_path, title_name, is_hidden, play_time FROM user_roms "
      "WHERE app_system_id = 'android' ORDER BY rom_path",
    );
  }

  test('adds new packages and drops uninstalled ones', () async {
    await SqliteDatabaseService.syncInstalledApps(androidSystem, 'android', [
      app('com.a', 'A'),
      app('com.b', 'B'),
    ]);

    final synced = await SqliteDatabaseService.syncInstalledApps(
      androidSystem,
      'android',
      [app('com.b', 'B'), app('com.c', 'C')],
    );

    expect(synced, (added: 1, removed: 1, renamed: 0));
    expect((await appRows()).map((r) => r['rom_path']), ['com.b', 'com.c']);
  });

  test(
    'keeps the hidden flag and play time of an app still installed',
    () async {
      await SqliteDatabaseService.syncInstalledApps(androidSystem, 'android', [
        app('com.a', 'A'),
      ]);
      await db.execute(
        "UPDATE user_roms SET is_hidden = 1, play_time = 42 "
        "WHERE rom_path = 'com.a'",
      );

      await SqliteDatabaseService.syncInstalledApps(androidSystem, 'android', [
        app('com.a', 'A renamed'),
      ]);

      expect(await appRows(), [
        {
          'rom_path': 'com.a',
          'title_name': 'A renamed',
          'is_hidden': 1,
          'play_time': 42,
        },
      ]);
    },
  );

  test('an empty listing leaves the stored apps untouched', () async {
    await SqliteDatabaseService.syncInstalledApps(androidSystem, 'android', [
      app('com.a', 'A'),
      app('com.b', 'B'),
    ]);
    await db.execute(
      "UPDATE user_roms SET is_hidden = 1 WHERE rom_path = 'com.b'",
    );
    final before = await appRows();

    final synced = await SqliteDatabaseService.syncInstalledApps(
      androidSystem,
      'android',
      [],
    );

    expect(synced, isNull);
    expect(await appRows(), before);
  });

  test('a listing with no usable package leaves them untouched too', () async {
    await SqliteDatabaseService.syncInstalledApps(androidSystem, 'android', [
      app('com.a', 'A'),
    ]);

    final synced = await SqliteDatabaseService.syncInstalledApps(
      androidSystem,
      'android',
      [
        {'package': null, 'name': 'Broken'},
      ],
    );

    expect(synced, isNull);
    expect((await appRows()).map((r) => r['rom_path']), ['com.a']);
  });

  test('a refresh with nothing new writes nothing', () async {
    await SqliteDatabaseService.syncInstalledApps(androidSystem, 'android', [
      app('com.a', 'A'),
      app('com.b', 'B'),
    ]);
    // Every user_roms write bumps the smart-collection revision; an unchanged
    // listing must not, or each open re-evaluates every smart collection.
    await db.execute(
      'CREATE TABLE writes (n INTEGER); INSERT INTO writes VALUES (0);',
    );
    await db.execute(
      'CREATE TRIGGER count_writes AFTER UPDATE ON user_roms '
      'BEGIN UPDATE writes SET n = n + 1; END',
    );

    final synced = await SqliteDatabaseService.syncInstalledApps(
      androidSystem,
      'android',
      [app('com.a', 'A'), app('com.b', 'B renamed')],
    );

    expect(synced, (added: 0, removed: 0, renamed: 1));
    expect((await db.rawQuery('SELECT n FROM writes')).single['n'], 1);
  });

  group(
    'the quiet refresh keeps a missing app the user did something with',
    () {
      Future<List<Object?>> paths() async =>
          (await appRows()).map((r) => r['rom_path']).toList();

      for (final (state, sql) in [
        (
          'hidden',
          "UPDATE user_roms SET is_hidden = 1 WHERE rom_path = 'com.b'",
        ),
        (
          'a favorite',
          "UPDATE user_roms SET is_favorite = 1 WHERE rom_path = 'com.b'",
        ),
        (
          'played',
          "UPDATE user_roms SET play_time = 5 WHERE rom_path = 'com.b'",
        ),
        (
          'marked as a game',
          "UPDATE user_roms SET is_android_game = 1 WHERE rom_path = 'com.b'",
        ),
        (
          'in a collection',
          "INSERT INTO user_collections (id, name, collection_type) "
              "VALUES ('c1', 'Couch', 'manual'); "
              "INSERT INTO user_collection_items (collection_id, rom_path) "
              "VALUES ('c1', 'com.b')",
        ),
      ]) {
        test(state, () async {
          await SqliteDatabaseService.syncInstalledApps(
            androidSystem,
            'android',
            [app('com.a', 'A'), app('com.b', 'B'), app('com.c', 'C')],
          );
          await db.execute(sql);

          // b is disabled, or on storage that isn't mounted; c is uninstalled.
          final synced = await SqliteDatabaseService.syncInstalledApps(
            androidSystem,
            'android',
            [app('com.a', 'A')],
            keepUserState: true,
          );

          expect(synced, (added: 0, removed: 1, renamed: 0));
          expect(await paths(), ['com.a', 'com.b']);
        });
      }

      test('a full scan still removes it', () async {
        await SqliteDatabaseService.syncInstalledApps(
          androidSystem,
          'android',
          [app('com.a', 'A'), app('com.b', 'B')],
        );
        await db.execute(
          "UPDATE user_roms SET is_favorite = 1 WHERE rom_path = 'com.b'",
        );

        await SqliteDatabaseService.syncInstalledApps(
          androidSystem,
          'android',
          [app('com.a', 'A')],
        );

        expect(await paths(), ['com.a']);
      });
    },
  );
}
