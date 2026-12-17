import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';

import 'database_test_helper.dart';

// NEO-300: every game now carries its ROM's file name with the extension, so
// RomM's link lookup is asked for "Game.sfc" where Last Played, search and
// the upload sweep used to ask for "Game". A link row stored under the short
// name (the link picker writes one for a game with no ROM path) must still be
// found, or save sync and playtime quietly stop for that game.
void main() {
  final helper = DatabaseTestHelper();

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
  });

  tearDown(() async => helper.tearDown());

  Future<void> stored(String romname, int id) =>
      RommSaveMapRepository.putManualMapping(
        romname: romname,
        systemFolder: 'snes',
        rommRomId: id,
      );

  test('a row stored with the extension is found by the full name', () async {
    await stored('Chrono Trigger.sfc', 7);

    expect(
      await RommSaveMapRepository.getRommRomId('Chrono Trigger.sfc', 'snes'),
      7,
    );
  });

  test(
    'a row stored without the extension is found by the full name',
    () async {
      await stored('Chrono Trigger', 7);

      expect(
        await RommSaveMapRepository.getRommRomId('Chrono Trigger.sfc', 'snes'),
        7,
      );
    },
  );

  test(
    'a row stored with the extension is still found by the short name',
    () async {
      await stored('Super Mario Bros. 3.sfc', 9);

      expect(
        await RommSaveMapRepository.getRommRomId('Super Mario Bros. 3', 'snes'),
        9,
      );
    },
  );

  test(
    'a row stored without a long extension is found by the full name',
    () async {
      await stored('Arcodia', 4);

      expect(
        await RommSaveMapRepository.getRommRomId('Arcodia.arduboy', 'snes'),
        4,
      );
    },
  );

  test('a title that only starts the same is not found', () async {
    await stored('Super Mario Bros', 5);

    expect(
      await RommSaveMapRepository.getRommRomId(
        'Super Mario Bros. 3.sfc',
        'snes',
      ),
      isNull,
    );
  });
}
