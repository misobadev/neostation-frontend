import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/repositories/game_repository.dart';
import 'package:neostation/services/game/game_list_service.dart';

import 'database_test_helper.dart';

/// Finding the game a NeoSync cloud save belongs to, so "Also disable
/// NeoSync" on deleting the save switches off that game and no other.
void main() {
  final dbHelper = DatabaseTestHelper();
  late dynamic db;

  setUp(() async {
    db = await dbHelper.setUp();
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('snes', 'Super Nintendo', 'snes')",
    );
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('nes', 'Nintendo', 'nes')",
    );
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('ps2', 'PlayStation 2', 'ps2')",
    );
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('dc', 'Dreamcast', 'dc')",
    );
    for (final (system, alias) in [
      ('snes', 'snesna'),
      ('ps2', 'PlayStation 2'),
      ('dc', 'dreamcast'),
    ]) {
      await db.execute(
        'INSERT INTO app_system_folders (system_id, folder_name) VALUES (?, ?)',
        [system, alias],
      );
    }
    await db.execute(
      "INSERT INTO app_system_extensions (system_id, extension) VALUES ('snes', 'sfc')",
    );
    await db.execute(
      "INSERT INTO app_system_extensions (system_id, extension) VALUES ('nes', 'nes')",
    );
  });

  tearDown(() async {
    await dbHelper.tearDown();
  });

  Future<void> rom(
    String system,
    String filename, {
    String? scrapedName,
    String? titleName,
    bool hidden = false,
  }) async {
    await db.execute(
      'INSERT INTO user_roms (filename, rom_path, app_system_id, title_name, '
      'is_hidden, cloud_sync_enabled) VALUES (?, ?, ?, ?, ?, 1)',
      [filename, '/roms/$system/$filename', system, titleName, hidden ? 1 : 0],
    );
    if (scrapedName != null) {
      await db.execute(
        'INSERT INTO user_screenscraper_metadata (app_system_id, filename, '
        'real_name) VALUES (?, ?, ?)',
        [system, filename, scrapedName],
      );
    }
  }

  NeoSyncFile cloudSave({
    required String gameName,
    required String filePath,
    String? systemName,
    String type = 'save',
  }) => NeoSyncFile(
    id: 'save-1',
    fileName: filePath,
    filePath: filePath,
    fileSize: 1,
    gameName: gameName,
    uploadedAt: DateTime.utc(2026),
    userId: 'user-1',
    systemName: systemName,
    type: type,
  );

  Future<({String systemFolder, String filename})?> find(NeoSyncFile save) =>
      GameListService.findGameForCloudSave(save);

  group('findGameForCloudSave', () {
    test('finds a scraped game by its title in its system', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'snes9x/alpha-quest-usa.srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'alpha-quest-usa.sfc'));
    });

    test('finds an unscraped game by the name the game list shows', () async {
      await rom('snes', 'Beta Run (USA) [!].sfc');

      final game = await find(
        cloudSave(
          gameName: 'Beta Run',
          filePath: 'snes9x/Beta Run (USA) [!].srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'Beta Run (USA) [!].sfc'));
    });

    test('finds a game by the title a launch from search sends', () async {
      // Unscraped, so the list shows the filename, but the model a search
      // launch builds is named after the stored title.
      await rom('snes', 'zeta-tactics.sfc', titleName: 'Zeta Tactics');

      final game = await find(
        cloudSave(
          gameName: 'Zeta Tactics',
          filePath: 'snes9x/zeta-tactics.srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'zeta-tactics.sfc'));
    });

    test('still finds a game by its ROM filename', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'alpha-quest-usa.sfc',
          filePath: 'snes9x/alpha-quest-usa.srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'alpha-quest-usa.sfc'));
    });

    test('finds a game by its ROM filename without the extension, as the '
        'saves folder upload names it', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'alpha-quest-usa',
          filePath: 'snes9x/alpha-quest-usa.srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'alpha-quest-usa.sfc'));
    });

    test('finds a hidden game, whose cloud sync setting is kept', () async {
      await rom(
        'snes',
        'alpha-quest-usa.sfc',
        scrapedName: 'Alpha Quest',
        hidden: true,
      );

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'snes9x/alpha-quest-usa.srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'alpha-quest-usa.sfc'));
    });

    test("takes only the save's system's game when another system has the "
        'same title', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
      await rom('nes', 'alpha-quest-usa.nes', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'nestopia/alpha-quest-usa.srm',
          systemName: 'nes',
        ),
      );

      expect(game, (systemFolder: 'nes', filename: 'alpha-quest-usa.nes'));
    });

    test('picks the game whose ROM is named after the save file when one '
        'system has the title twice', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
      await rom('snes', 'alpha-quest-eur.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'snes9x/alpha-quest-eur.srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'alpha-quest-eur.sfc'));
    });

    test('reads a save path with backslashes for the tie-break', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
      await rom('snes', 'alpha-quest-eur.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: r'snes9x\alpha-quest-usa.srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'alpha-quest-usa.sfc'));
    });

    test('finds nothing when the tie-break leaves several games', () async {
      await rom('snes', 'alpha-quest.sfc', scrapedName: 'Alpha Quest');
      await rom('snes', 'alpha-quest.smc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'snes9x/alpha-quest.srm',
          systemName: 'snes',
        ),
      );

      expect(game, isNull);
    });

    test('finds nothing when the tie-break leaves no game', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
      await rom('snes', 'alpha-quest-eur.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'snes9x/alpha-quest.srm',
          systemName: 'snes',
        ),
      );

      expect(game, isNull);
    });

    test('finds nothing when no game matches', () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Gamma Force',
          filePath: 'snes9x/gamma-force.srm',
          systemName: 'snes',
        ),
      );

      expect(game, isNull);
    });

    test("finds nothing in a system other than the save's", () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
      await rom('nes', 'delta-drift.nes', scrapedName: 'Delta Drift');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'nestopia/alpha-quest-usa.srm',
          systemName: 'nes',
        ),
      );

      expect(game, isNull);
    });

    test(
      'searches every system when the save names none, for a unique match',
      () async {
        await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
        await rom('nes', 'delta-drift.nes', scrapedName: 'Delta Drift');

        final game = await find(
          cloudSave(gameName: 'Delta Drift', filePath: 'delta-drift.srm'),
        );

        expect(game, (systemFolder: 'nes', filename: 'delta-drift.nes'));
      },
    );

    test(
      'finds nothing when the save names no system and two systems match',
      () async {
        await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
        await rom('nes', 'alpha-quest-usa.nes', scrapedName: 'Alpha Quest');

        final game = await find(
          cloudSave(gameName: 'Alpha Quest', filePath: 'alpha-quest-usa.srm'),
        );

        expect(game, isNull);
      },
    );

    for (final systemName in ['SNES', 'snesna']) {
      test('reads the system "$systemName" as the system it names', () async {
        await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
        await rom('nes', 'alpha-quest-usa.nes', scrapedName: 'Alpha Quest');

        final game = await find(
          cloudSave(
            gameName: 'Alpha Quest',
            filePath: 'snes9x/alpha-quest-usa.srm',
            systemName: systemName,
          ),
        );

        expect(game, (systemFolder: 'snes', filename: 'alpha-quest-usa.sfc'));
      });
    }

    test('finds a zipped game by the save name RetroArch gave it, as the '
        'saves folder upload does', () async {
      // RetroArch names the save after the content inside the zip.
      await rom('snes', 'Alpha Quest.zip');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest (USA)',
          filePath: 'Snes9x/Alpha Quest (USA).srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'Alpha Quest.zip'));
    });

    test('finds a zipped game by the save name in any system when the save '
        'names none', () async {
      await rom('nes', 'Alpha Quest.zip');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest (USA)',
          filePath: 'Alpha Quest (USA).srm',
        ),
      );

      expect(game, (systemFolder: 'nes', filename: 'Alpha Quest.zip'));
    });

    test('takes the game named exactly after the save name when several start '
        'with it, as the saves folder upload took the shortest', () async {
      await rom('snes', 'Mega Blaster.zip');
      await rom('snes', 'Mega Blaster 2.zip');

      final game = await find(
        cloudSave(
          gameName: 'Mega Blaster (USA)',
          filePath: 'Snes9x/Mega Blaster (USA).srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'Mega Blaster.zip'));
    });

    test('finds nothing by the save name when several games start with it and '
        'none is named exactly after it', () async {
      await rom('snes', 'Alpha Quest DX.zip');
      await rom('snes', 'Alpha Quest Plus.zip');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest (USA)',
          filePath: 'Snes9x/Alpha Quest (USA).srm',
          systemName: 'snes',
        ),
      );

      expect(game, isNull);
    });

    test('finds a zipped game by the save name in another case', () async {
      await rom('snes', 'Alpha Quest.zip');

      final game = await find(
        cloudSave(
          gameName: 'alpha quest (USA)',
          filePath: 'Snes9x/alpha quest (USA).srm',
          systemName: 'snes',
        ),
      );

      expect(game, (systemFolder: 'snes', filename: 'Alpha Quest.zip'));
    });

    test(
      "finds nothing by the save name in a system other than the save's",
      () async {
        await rom('nes', 'Alpha Quest.zip');
        await rom('snes', 'delta-drift.sfc', scrapedName: 'Delta Drift');

        final game = await find(
          cloudSave(
            gameName: 'Alpha Quest (USA)',
            filePath: 'Snes9x/Alpha Quest (USA).srm',
            systemName: 'snes',
          ),
        );

        expect(game, isNull);
      },
    );

    test("looks a game up by the save name only when the save is named after "
        'its game', () async {
      await rom('snes', 'Alpha Quest.zip');

      final game = await find(
        cloudSave(
          gameName: 'Gamma Force',
          filePath: 'Snes9x/Alpha Quest (USA).srm',
          systemName: 'snes',
        ),
      );

      expect(game, isNull);
    });

    for (final (systemName, cardPath) in [
      ('ps2', 'memcards/Mcd001.ps2'),
      ('PlayStation 2', 'memcards/Mcd001.ps2'),
      ('dreamcast', 'data/vmu_save_A1.bin'),
      ('dc', r'data\vmu_save_A1.bin'),
    ]) {
      test('finds no game for a memory card in a custom folder ($systemName, '
          '$cardPath)', () async {
        // A game's own sync uploads the card as `custom`, named after the
        // game.
        final system = ['dreamcast', 'dc'].contains(systemName) ? 'dc' : 'ps2';
        await rom(system, 'omega-saga.iso', scrapedName: 'Omega Saga');

        final game = await find(
          cloudSave(
            gameName: 'Omega Saga',
            filePath: cardPath,
            systemName: systemName,
            type: 'custom',
          ),
        );

        expect(game, isNull);
      });
    }

    test('finds a game for its own save on a system that shares its memory '
        'cards', () async {
      await rom('ps2', 'omega-saga.iso', scrapedName: 'Omega Saga');

      final game = await find(
        cloudSave(
          gameName: 'Omega Saga',
          filePath: 'sstates/omega-saga.p2s',
          systemName: 'ps2',
          type: 'custom',
        ),
      );

      expect(game, (systemFolder: 'ps2', filename: 'omega-saga.iso'));
    });

    test('finds no game for a shared memory card', () async {
      // Uploaded during a game's own sync, a card carries that game's name.
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'Mcd001.ps2',
          systemName: 'snes',
          type: 'shared',
        ),
      );

      expect(game, isNull);
    });

    test("switching the found game's cloud sync off leaves the other "
        "system's game of the same title on", () async {
      await rom('snes', 'alpha-quest-usa.sfc', scrapedName: 'Alpha Quest');
      await rom('nes', 'alpha-quest-usa.nes', scrapedName: 'Alpha Quest');

      final game = await find(
        cloudSave(
          gameName: 'Alpha Quest',
          filePath: 'nestopia/alpha-quest-usa.srm',
          systemName: 'nes',
        ),
      );
      await GameRepository.updateCloudSyncEnabled(
        game!.systemFolder,
        game.filename,
        false,
      );

      expect(
        await GameRepository.isCloudSyncEnabled('nes', 'alpha-quest-usa.nes'),
        isFalse,
      );
      expect(
        await GameRepository.isCloudSyncEnabled('snes', 'alpha-quest-usa.sfc'),
        isTrue,
      );
    });
  });
}
