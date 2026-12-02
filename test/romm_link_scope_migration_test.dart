import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:sqlite3/sqlite3.dart';

// NEO-311: migration v201 adds the RomM account the links belong to and the
// table rows of another account are set aside in. Existing links stay where
// they are; the first account that signs in adopts them.
void main() {
  late Database db;

  setUp(() {
    db = sqlite3.openInMemory();
    db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    db.execute(
      "INSERT INTO app_romm_rom_map (romname, system_folder, romm_rom_id) "
      "VALUES ('Chrono Trigger.sfc', 'snes', 7)",
    );
  });

  tearDown(() => db.close());

  Set<String> tables() => {
    for (final row in db.select(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    ))
      row['name'] as String,
  };

  test('creates the scope and parked-rows tables', () async {
    await SqliteMigrations.migrateToVersion(db, 201);

    expect(
      tables(),
      containsAll(['app_romm_link_scope', 'app_romm_parked_rows']),
    );
    expect(db.select('SELECT * FROM app_romm_link_scope'), isEmpty);
  });

  test('leaves existing links alone', () async {
    await SqliteMigrations.migrateToVersion(db, 201);

    expect(
      db
          .select('SELECT romm_rom_id FROM app_romm_rom_map')
          .single['romm_rom_id'],
      7,
    );
  });

  test('running it again changes nothing', () async {
    await SqliteMigrations.migrateToVersion(db, 201);
    db.execute(
      "INSERT INTO app_romm_link_scope (id, scope) VALUES (1, 'romm-account:1@1')",
    );

    await SqliteMigrations.migrateToVersion(db, 201);

    expect(
      db.select('SELECT scope FROM app_romm_link_scope').single['scope'],
      'romm-account:1@1',
    );
  });
}
