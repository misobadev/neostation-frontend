import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_config_service.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/config_model.dart';
import 'package:sqlite3/sqlite3.dart';

import 'database_test_helper.dart';

void main() {
  final dbHelper = DatabaseTestHelper();

  setUp(() async => dbHelper.setUp());
  tearDown(() async => dbHelper.tearDown());

  test('defaults to three concurrent RomM downloads', () {
    expect(const ConfigModel().rommDownloadConcurrency, 3);
  });

  test('survives a config save and reload', () async {
    await SqliteConfigService.saveConfig(
      const ConfigModel(rommDownloadConcurrency: 6),
    );

    final loaded = await SqliteConfigService.loadConfig();

    expect(loaded.rommDownloadConcurrency, 6);
  });

  test('round-trips through camel and snake-case JSON keys', () {
    expect(
      ConfigModel.fromJson({'rommDownloadConcurrency': 5})
          .rommDownloadConcurrency,
      5,
    );
    expect(
      ConfigModel.fromJson({'romm_download_concurrency': 5})
          .rommDownloadConcurrency,
      5,
    );
    expect(
      const ConfigModel(rommDownloadConcurrency: 5)
          .toJson()['rommDownloadConcurrency'],
      5,
    );
  });

  test('clamps persisted values to the supported range', () {
    expect(
      ConfigModel.fromJson({'rommDownloadConcurrency': -4})
          .rommDownloadConcurrency,
      1,
    );
    expect(
      ConfigModel.fromJson({'rommDownloadConcurrency': 40})
          .rommDownloadConcurrency,
      8,
    );
  });

  test('migration v207 adds the setting idempotently', () async {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute('CREATE TABLE user_config (id INTEGER PRIMARY KEY)');

    await SqliteMigrations.migrateToVersion(db, 207);
    await SqliteMigrations.migrateToVersion(db, 207);

    final columns = db.select('PRAGMA table_info(user_config)');
    expect(
      columns
          .where((row) => row['name'] == 'romm_download_concurrency')
          .single['dflt_value'],
      '3',
    );
  });

  test('migration v207 repairs a database past old v204', () async {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute('CREATE TABLE user_config (id INTEGER PRIMARY KEY)');

    await SqliteMigrations.migrateToVersion(db, 207);

    expect(
      db
          .select('PRAGMA table_info(user_config)')
          .map((row) => row['name']),
      contains('romm_download_concurrency'),
    );
  });
}
