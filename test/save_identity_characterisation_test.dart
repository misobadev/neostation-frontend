import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/retroarch_config_model.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/utils/cloud_path_builder.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

// NEO-317: what today's code answers beside the new save identity rule
// (lib/sync/engine/save_identity.dart), so phases D and E know what changes
// when NeoSync and RomM start using it. Today's answers are pinned as they
// are: they document the code, they are not goals. A change to one of them
// is a change in behaviour to be made on purpose.
//
// The question asked of each: is this file a save of this game?
//
// * NeoSync: its save finder (`_findGameSaveFiles`, through
//   `NeoSyncProvider.locateGameSaveFiles`) over the folder holding the file:
//   a standalone emulator's custom save folder, or RetroArch's saves and
//   states folders where a row says so. Its name test, `_saveBelongsToRom`,
//   takes any file whose name or whole path contains the game's name followed
//   by `.`, `_`, a space, `[`, `(` or `/`.
// * RomM up: `RomMSyncProvider.syncableSaves`, the filter RomM applies to
//   what that finder found, before uploading.
// * RomM down: `RomMSyncProvider.remoteSaveIsGames`, for a server save of the
//   game that no local file pairs with, by its file name alone.
// * New rule: `identifySave` with the game as the only candidate. "yes" is a
//   GameSaveIdentity of the game.
//
// | File (game)                                    | NeoSync | RomM up | RomM down | New rule                         |
// |------------------------------------------------|---------|---------|-----------|----------------------------------|
// | Contra.srm (Tetris), a control                 | no      | no      | no        | no                               |
// | Super Tetris.srm (Tetris)                      | yes     | no      | no        | no                               |
// | Ms. Pac-Man (USA).srm (Pac-Man (USA))          | yes     | no      | no        | no                               |
// | Game_1.srm (Game)                              | yes     | no      | no        | yes, suffix `_1.srm`             |
// | Game, the name alone (Game)                    | yes     | yes     | yes       | no                               |
// | Super Mario Bros. 3.srm (Super Mario Bros)     | yes     | no      | no        | no                               |
// | Super Mario Bros. 3.srm (Super Mario Bros. 3)  | yes     | yes     | yes       | yes, suffix `.srm`               |
// | FCEUmm/Pac-Man (USA).srm, a subfolder copy     | yes     | yes     | yes       | yes, the root copy's identity    |
// | Pac-Man (USA)/battery.sav, a folder named      | yes     | yes     | no        | no: a file of the emulator's     |
// |   after the game                               |         |         |           |   folder (FolderFileIdentity)    |
// | RetroArch: saves/FCEUmm/Pac-Man (USA).srm      | yes     | yes     | yes       | yes, kind save                   |
// | RetroArch: states/Pac-Man (USA).state1         | yes     | yes     | yes       | yes, kind state                  |
// | RetroArch: saves/Super Tetris.srm (Tetris)     | yes     | no      | no        | no                               |
// | RetroArch: states/Pac-Man (USA).state.png,     | yes     | no      | yes       | no: never a save                 |
// |   a thumbnail                                  |         |         |           |                                  |
// | Sonic.srm (Sonic, on `md` and on `genesis`)    | yes,    | yes,    | yes,      | yes, one game for both systems   |
// |                                                | both    | both    | both      |                                  |
// | Mcd001.ps2 (Final Fantasy X, PS2)              | yes     | yes     | yes       | no: the system's shared card     |
// |                                                |         |         |           |   (SharedCardIdentity)           |
// | Mcd001.ps2 in RetroArch's saves and in         | keyed   | -       | -         | two cards: `retroarch` and       |
// |   AetherSX2's folder                           | apart   |         |           |   `pcsx2`                        |
// | Game.A1.bin, Flycast's per-game VMU (Game, dc) | no      | yes     | yes       | no: never a save                 |
// | <user>/<title id>/save.dat (Switch game)       | yes     | yes     | yes       | yes, keyed by the title id       |
// | RetroArch: saves/MAME/nvram/pacman/eeprom      | yes     | yes     | no        | no identity                      |
// |   (pacman), a folder named after the game      |         |         |           |                                  |
//
// Where they differ:
// * NeoSync's finder takes another game's save whose name contains this
//   game's (Super Tetris, Ms. Pac-Man, Super Mario Bros. 3 for Super Mario
//   Bros) and RetroArch's thumbnails. RomM and the new rule refuse them.
// * `Game_1.srm` (a per-game file such as DuckStation's `Game_1.mcd`) is
//   refused by RomM both ways and taken by the new rule, which allows a
//   suffix that starts with `_` and digits. The finder takes it too.
// * A file named the game's name alone: every answer today takes it; the new
//   rule asks for a suffix.
// * A folder named after the game: the finder and RomM's upload take a file
//   in it by the folder alone; RomM won't bring one down; the new rule never
//   looks at folders, so the file is no save of the game.
// * RetroArch's thumbnail: RomM refuses it on the way up but its name passes
//   on the way down (`.state.png` is extensions only); the new rule refuses
//   it both ways. An image in a standalone emulator's folder is not filtered
//   by the new rule (a PSP save's `ICON0.PNG` is part of the save).
// * `md` and `genesis`: every answer today takes the file for both games, but
//   NeoSync keeps each system's copy under its own cloud path
//   (`v2/saves/<system>/...`) and RomM under each platform's own ROM, so the
//   two games are two saves. The new rule makes them one game.
// * A shared PS2 card: today it is every game's save, synced with each game;
//   the new rule gives it an identity of its own outside any game: the
//   system, where the card lives (RetroArch, or a standalone emulator's card
//   format) and its name. NeoSync keeps those apart today too: a RetroArch
//   card goes up under its system's fixed path, a standalone one under its
//   folder's, and only cards of one format are matched to each other.
// * Flycast's per-game VMU: NeoSync leaves it alone (Flycast deletes one
//   named after the ROM; NEO-264), RomM syncs it, the new rule leaves it
//   alone.
// * Switch: every answer takes a save under the game's title id; the new rule
//   keys the game by its title id, not the ROM's name, and keeps the path
//   from the folder above the title id as the suffix.
// * A RetroArch core's folder named after the game (MAME's nvram): the
//   finder and RomM's upload take its files by the folder; the new rule
//   gives them no identity (still to be designed).

const _nes = ['nes', 'zip', '7z'];
const _md = ['md', 'bin', 'gen', 'zip'];
const _ps2 = ['iso', 'chd'];
const _dc = ['chd', 'cdi', 'gdi'];
const _switch = ['nsp', 'xci'];
const _mame = ['zip', '7z'];

const _emulatorOf = {
  'nes': 'mesen',
  'md': 'genplus',
  'genesis': 'genplus',
  'ps2': 'aethersx2',
  'dc': 'flycast',
  'switch': 'eden',
  'mame': 'mame',
};

const _extensionsOf = {
  'nes': _nes,
  'md': _md,
  'genesis': _md,
  'ps2': _ps2,
  'dc': _dc,
  'switch': _switch,
  'mame': _mame,
};

const _titleId = '01007EF00011E000';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  final dbHelper = DatabaseTestHelper();
  late Directory temp;

  GameModel game(String romname, String system, {String? titleId}) => GameModel(
    romname: romname,
    realname: romname,
    name: romname,
    year: '',
    developer: '',
    publisher: '',
    genre: '',
    players: '',
    rating: 0,
    romPath: '/roms/$system/$romname',
    systemFolderName: system,
    titleId: titleId,
    cloudSyncEnabled: true,
  );

  SaveGame candidate(GameModel g) => SaveGame(
    system: g.systemFolderName!,
    romFileName: g.romname,
    extensions: _extensionsOf[g.systemFolderName]!,
    titleId: g.titleId,
  );

  setUp(() async {
    final db = await dbHelper.setUp();
    // Every system syncs RetroArch's saves and states folders, as the
    // systems files ask with `{SYNC_DIR}`, and the custom folders below.
    const neosync =
        '{"sync": true, "linux_sync_folder": ["{SYNC_DIR}"], '
        '"windows_sync_folder": ["{SYNC_DIR}"], '
        '"macos_sync_folder": ["{SYNC_DIR}"], '
        '"android_sync_folder": ["{SYNC_DIR}"]}';
    for (final (id, name) in [
      ('nes', 'NES'),
      ('md', 'Mega Drive'),
      ('genesis', 'Genesis'),
      ('ps2', 'PlayStation 2'),
      ('dc', 'Dreamcast'),
      ('switch', 'Switch'),
      ('mame', 'MAME'),
    ]) {
      await db.execute(
        'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
        "VALUES ('$id', '$name', '$id', '$neosync')",
      );
      await db.execute(
        'INSERT INTO user_detected_systems (app_system_id, actual_folder_name) '
        "VALUES ('$id', '$id')",
      );
      for (final extension in _extensionsOf[id]!) {
        await db.execute(
          'INSERT INTO app_system_extensions (system_id, extension) '
          "VALUES ('$id', '$extension')",
        );
      }
    }
    temp = await Directory.systemTemp.createTemp('save_identity_');
    // RetroArch's folders, here: without them the finder looks for this
    // machine's own RetroArch config.
    final retroArch = p.join(temp.path, 'retroarch');
    await Directory(p.join(retroArch, 'saves')).create(recursive: true);
    await Directory(p.join(retroArch, 'states')).create(recursive: true);
    RetroArchConfigService().debugSetConfig(
      RetroArchConfig(
        configPath: p.join(retroArch, 'retroarch.cfg'),
        savefileDirectory: p.join(retroArch, 'saves'),
        savestateDirectory: p.join(retroArch, 'states'),
        settingsRead: true,
      ),
    );
  });

  tearDown(() async {
    RetroArchConfigService().clearCache();
    await temp.delete(recursive: true);
    await dbHelper.tearDown();
  });

  Future<void> write(String folder, String relativePath) async {
    final file = File(p.joinAll([folder, ...relativePath.split('/')]));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(const [1, 2, 3, 4]);
  }

  Future<List<LocalSaveFile>> locate(GameModel g) =>
      NeoSyncProvider(NeoSyncService()).locateGameSaveFiles(g);

  /// Writes [relativePath] into [g]'s system's standalone save folder or,
  /// with [retroArch], RetroArch's folders (the path starting with `saves/`
  /// or `states/`), then whether NeoSync's finder takes it for [g]'s.
  Future<bool> neoSyncFinds(
    GameModel g,
    String relativePath, {
    bool retroArch = false,
  }) async {
    final system = g.systemFolderName!;
    if (retroArch) {
      await write(p.join(temp.path, 'retroarch'), relativePath);
    } else {
      final folder = p.join(temp.path, 'folder');
      await NeoSyncSaveFolderRepository.saveFolder(
        system,
        _emulatorOf[system]!,
        folder,
      );
      await write(folder, relativePath);
    }
    final found = await locate(g);
    return found.any((f) => f.relativePath == relativePath);
  }

  LocalSaveFile local(
    GameModel g,
    String relativePath, {
    bool retroArch = false,
  }) => LocalSaveFile(
    filePath: p.posix.join(retroArch ? '/ra' : '/folder', relativePath),
    fileName: p.posix.basename(relativePath),
    fileSize: 4,
    lastModified: DateTime.utc(2026, 12, 4),
    gameName: g.name,
    isSynced: false,
    relativePath: relativePath,
    customFolderEmulator: retroArch ? null : _emulatorOf[g.systemFolderName],
  );

  bool rommUploads(
    GameModel g,
    String relativePath, {
    bool retroArch = false,
  }) => RomMSyncProvider.syncableSaves(g, [
    local(g, relativePath, retroArch: retroArch),
  ]).isNotEmpty;

  bool rommDownloads(GameModel g, String relativePath) =>
      RomMSyncProvider.remoteSaveIsGames(g, p.posix.basename(relativePath));

  SaveIdentity? newRule(
    GameModel g,
    String relativePath, {
    bool retroArch = false,
    String? emulator,
  }) => identifySave(
    SaveFile(
      relativePath,
      folderEmulator: retroArch
          ? null
          : emulator ?? _emulatorOf[g.systemFolderName],
    ),
    system: g.systemFolderName!,
    games: [candidate(g)],
  );

  bool newRuleSays(GameModel g, String path, {bool retroArch = false}) {
    final identity = newRule(g, path, retroArch: retroArch);
    return identity is GameSaveIdentity && identity.game == candidate(g).key;
  }

  // (file, game) → NeoSync finder, RomM up, RomM down, new rule, for files
  // in a standalone emulator's folder.
  final table = <(String, String, bool, bool, bool, bool)>[
    // A control: no answer takes an unrelated game's save.
    ('Contra.srm', 'Tetris.nes', false, false, false, false),
    ('Super Tetris.srm', 'Tetris.nes', true, false, false, false),
    ('Ms. Pac-Man (USA).srm', 'Pac-Man (USA).nes', true, false, false, false),
    ('Game_1.srm', 'Game.nes', true, false, false, true),
    ('Game', 'Game.nes', true, true, true, false),
    (
      'Super Mario Bros. 3.srm',
      'Super Mario Bros.nes',
      true,
      false,
      false,
      false,
    ),
    (
      'Super Mario Bros. 3.srm',
      'Super Mario Bros. 3.nes',
      true,
      true,
      true,
      true,
    ),
    ('FCEUmm/Pac-Man (USA).srm', 'Pac-Man (USA).nes', true, true, true, true),
    (
      'Pac-Man (USA)/battery.sav',
      'Pac-Man (USA).nes',
      true,
      true,
      false,
      false,
    ),
  ];

  for (final (file, romname, neoSync, rommUp, rommDown, rule) in table) {
    test('$file for $romname', () async {
      final g = game(romname, 'nes');

      expect(await neoSyncFinds(g, file), neoSync, reason: 'NeoSync finder');
      expect(rommUploads(g, file), rommUp, reason: 'RomM up');
      expect(rommDownloads(g, file), rommDown, reason: 'RomM down');
      expect(newRuleSays(g, file), rule, reason: 'new rule');
    });
  }

  // The same, for files in RetroArch's saves and states folders.
  final retroArchTable = <(String, String, bool, bool, bool, bool)>[
    (
      'saves/FCEUmm/Pac-Man (USA).srm',
      'Pac-Man (USA).nes',
      true,
      true,
      true,
      true,
    ),
    (
      'states/Pac-Man (USA).state1',
      'Pac-Man (USA).nes',
      true,
      true,
      true,
      true,
    ),
    ('saves/Super Tetris.srm', 'Tetris.nes', true, false, false, false),
    (
      'states/Pac-Man (USA).state.png',
      'Pac-Man (USA).nes',
      true,
      false,
      true,
      false,
    ),
  ];

  for (final (file, romname, neoSync, rommUp, rommDown, rule)
      in retroArchTable) {
    test('RetroArch: $file for $romname', () async {
      final g = game(romname, 'nes');

      expect(
        await neoSyncFinds(g, file, retroArch: true),
        neoSync,
        reason: 'NeoSync finder',
      );
      expect(rommUploads(g, file, retroArch: true), rommUp, reason: 'RomM up');
      expect(rommDownloads(g, file), rommDown, reason: 'RomM down');
      expect(newRuleSays(g, file, retroArch: true), rule, reason: 'new rule');
    });
  }

  test("RetroArch's root gives the kind", () {
    final g = game('Pac-Man (USA).nes', 'nes');
    final key = candidate(g).key;

    expect(
      newRule(g, 'saves/FCEUmm/Pac-Man (USA).srm', retroArch: true),
      GameSaveIdentity(key, SaveKind.save, '.srm'),
    );
    expect(
      newRule(g, 'states/Pac-Man (USA).state1', retroArch: true),
      GameSaveIdentity(key, SaveKind.state, '.state1'),
    );
  });

  test('Game_1.srm has the suffix _1.srm', () {
    expect(
      newRule(game('Game.nes', 'nes'), 'Game_1.srm'),
      GameSaveIdentity(
        GameKey.of('nes', 'Game.nes', extensions: _nes),
        SaveKind.save,
        '_1.srm',
      ),
    );
  });

  test("a subfolder copy is the root copy's save", () {
    final g = game('Pac-Man (USA).nes', 'nes');

    expect(
      newRule(g, 'FCEUmm/Pac-Man (USA).srm'),
      newRule(g, 'Pac-Man (USA).srm'),
    );
  });

  test("a folder named after the game is the emulator's folder file", () {
    expect(
      newRule(game('Pac-Man (USA).nes', 'nes'), 'Pac-Man (USA)/battery.sav'),
      const FolderFileIdentity('mesen', 'pac-man (usa)/battery.sav'),
    );
  });

  test('Sonic on md and on genesis', () async {
    final onMd = game('Sonic.md', 'md');
    final onGenesis = game('Sonic.md', 'genesis');

    // Today: every answer takes the file for both games...
    for (final g in [onMd, onGenesis]) {
      expect(await neoSyncFinds(g, 'Sonic.srm'), isTrue);
      expect(rommUploads(g, 'Sonic.srm'), isTrue);
      expect(rommDownloads(g, 'Sonic.srm'), isTrue);
    }
    // ...but NeoSync keeps each system's copy under its own cloud path.
    String cloudPath(String system) => CloudPathBuilder.build(
      system: system,
      emulatorSlug: 'genplus',
      scope: 'game',
      gameName: 'Sonic',
      filePath: 'Sonic.srm',
    );
    expect(cloudPath('md'), isNot(cloudPath('genesis')));

    // The new rule: one game, one save.
    expect(newRuleSays(onMd, 'Sonic.srm'), isTrue);
    expect(newRuleSays(onGenesis, 'Sonic.srm'), isTrue);
    expect(newRule(onMd, 'Sonic.srm'), newRule(onGenesis, 'Sonic.srm'));
  });

  test('a PS2 memory card', () async {
    final ffx = game('Final Fantasy X.iso', 'ps2');

    // Today: every game's save.
    expect(await neoSyncFinds(ffx, 'Mcd001.ps2'), isTrue);
    expect(rommUploads(ffx, 'Mcd001.ps2'), isTrue);
    expect(rommDownloads(ffx, 'Mcd001.ps2'), isTrue);

    // The new rule: no game's, the card of the system and of AetherSX2's
    // card format.
    expect(newRuleSays(ffx, 'Mcd001.ps2'), isFalse);
    expect(
      newRule(ffx, 'Mcd001.ps2'),
      const SharedCardIdentity('ps2', 'pcsx2', 'mcd001.ps2'),
    );
  });

  test(
    "RetroArch's card and a standalone emulator's card stay apart",
    () async {
      final ffx = game('Final Fantasy X.iso', 'ps2');
      await neoSyncFinds(ffx, 'saves/Mcd001.ps2', retroArch: true);
      await neoSyncFinds(ffx, 'Mcd001.ps2');

      // Today: NeoSync finds both, keyed apart. RetroArch's goes up under its
      // system's fixed path; AetherSX2's under its folder's path, matched only
      // to cards of its card format.
      final cards = await locate(ffx);
      final retroArch = cards.singleWhere(
        (c) => c.customFolderEmulator == null,
      );
      final standalone = cards.singleWhere(
        (c) => c.customFolderEmulator == 'aethersx2',
      );
      expect(retroArch.cloudPath, 'saves/PS2/Mcd001.ps2');
      expect(standalone.cloudPath, isNull);
      expect(standalone.relativePath, 'Mcd001.ps2');
      expect(
        CloudPathBuilder.sameMemoryCardFormat('aethersx2', 'nethersx2'),
        isTrue,
      );
      expect(
        CloudPathBuilder.sameMemoryCardFormat('aethersx2', 'emucorex'),
        isFalse,
      );

      // The new rule: two cards, and one for emulators of one card format.
      final ofRetroArch = newRule(ffx, 'saves/Mcd001.ps2', retroArch: true);
      expect(
        ofRetroArch,
        const SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2'),
      );
      expect(newRule(ffx, 'Mcd001.ps2'), isNot(ofRetroArch));
      expect(
        newRule(ffx, 'Mcd001.ps2', emulator: 'nethersx2'),
        newRule(ffx, 'Mcd001.ps2'),
      );
      expect(
        newRule(ffx, 'Mcd001.ps2', emulator: 'emucorex'),
        isNot(newRule(ffx, 'Mcd001.ps2')),
      );
    },
  );

  test("Flycast's per-game VMU", () async {
    final g = game('Game.chd', 'dc');

    expect(await neoSyncFinds(g, 'Game.A1.bin'), isFalse);
    expect(rommUploads(g, 'Game.A1.bin'), isTrue);
    expect(rommDownloads(g, 'Game.A1.bin'), isTrue);
    expect(newRule(g, 'Game.A1.bin'), isNull);
  });

  test('a Switch save under its title id', () async {
    final zelda = game('Zelda.nsp', 'switch', titleId: _titleId);
    const path = '0000000000000000/ABCDEF0123456789/$_titleId/save.dat';

    expect(await neoSyncFinds(zelda, path), isTrue);
    expect(rommUploads(zelda, path), isTrue);
    expect(rommDownloads(zelda, path), isTrue);
    expect(newRuleSays(zelda, path), isTrue);
    expect(candidate(zelda).key, GameKey.stem('switch', _titleId));
    expect(
      newRule(zelda, path),
      GameSaveIdentity(
        GameKey.stem('switch', _titleId),
        SaveKind.save,
        'abcdef0123456789/01007ef00011e000/save.dat',
      ),
    );
  });

  test("RetroArch: a save in a folder named after the game", () async {
    final pacman = game('pacman.zip', 'mame');
    const path = 'saves/MAME/nvram/pacman/eeprom';

    expect(await neoSyncFinds(pacman, path, retroArch: true), isTrue);
    expect(rommUploads(pacman, path, retroArch: true), isTrue);
    expect(rommDownloads(pacman, path), isFalse);
    expect(newRuleSays(pacman, path, retroArch: true), isFalse);
    expect(newRule(pacman, path, retroArch: true), isNull);
  });
}
