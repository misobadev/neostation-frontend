import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/system_aliases.dart';
import 'package:neostation/utils/cloud_path_builder.dart';

// NEO-317: the rule that says which save a file is, for the one save sync
// engine NeoSync and RomM will share. A save is its game, its kind and its
// suffix; folders are part of it only in a Switch save's suffix and in a
// standalone folder file's path. Nothing in lib/ uses it yet.

const _nesExtensions = ['nes', 'zip', '7z'];
const _bin = ['bin'];

SaveGame _game(
  String romFileName, {
  String system = 'nes',
  List<String> extensions = _nesExtensions,
  String? titleId,
}) => SaveGame(
  system: system,
  romFileName: romFileName,
  extensions: extensions,
  titleId: titleId,
);

SaveIdentity? _identify(
  String relativePath,
  List<SaveGame> games, {
  String system = 'nes',
  String? emulator,
}) => identifySave(
  SaveFile(relativePath, folderEmulator: emulator),
  system: system,
  games: games,
);

GameSaveIdentity _gameSave(SaveGame game, String suffix, {SaveKind? kind}) =>
    GameSaveIdentity(game.key, kind ?? SaveKind.save, suffix);

/// A matcher that takes every file for every game, ranked by [rankOf] (by
/// default, all alike).
class _EveryGame implements SaveMatcher {
  const _EveryGame({this.rankOf});

  final int Function(SaveGame game)? rankOf;

  @override
  SaveMatch? match(String relativePath, SaveGame game) =>
      SaveMatch(game.key, '.srm', rankOf?.call(game) ?? 1);
}

void main() {
  group('systems that are one console under two ids', () {
    const pairs = [
      ('genesis', 'md'),
      ('snes', 'sfc'),
      ('nes', 'fc'),
      ('pce', 'tg16'),
      ('pccd', 'tgcd'),
      ('scd', 'mcd'),
      ('sms', 'mark3'),
    ];

    for (final (kept, other) in pairs) {
      test('$other counts as $kept, the id kept for both', () {
        expect(canonicalSaveSystem(kept), kept);
        expect(canonicalSaveSystem(other), kept);
        expect(
          GameKey.of(other, 'Sonic.bin', extensions: _bin),
          GameKey.of(kept, 'Sonic.bin', extensions: _bin),
        );
      });

      test('a save on $other is the save of the same game on $kept, and '
          'the other way round', () {
        final onKept = _game('Sonic.bin', system: kept, extensions: _bin);
        final onOther = _game('Sonic.bin', system: other, extensions: _bin);

        expect(
          _identify('saves/Sonic.srm', [onKept], system: other),
          _gameSave(onKept, '.srm'),
        );
        expect(
          _identify('saves/Sonic.srm', [onOther], system: kept),
          _gameSave(onOther, '.srm'),
        );
        expect(onOther.key, onKept.key);
      });
    }

    const hacksOf = {
      'gen-hacks': 'genesis',
      'md-hacks': 'md',
      'snes-hacks': 'snes',
      'sfc-hacks': 'sfc',
      'nes-hacks': 'nes',
    };
    for (final MapEntry(key: hacks, value: parent) in hacksOf.entries) {
      test('$hacks stays its own system', () {
        expect(canonicalSaveSystem(hacks), hacks);
        expect(
          GameKey.of(hacks, 'Sonic.bin', extensions: _bin),
          isNot(GameKey.of(parent, 'Sonic.bin', extensions: _bin)),
        );
        expect(
          _identify('saves/Sonic.srm', [
            _game('Sonic.bin', system: parent, extensions: _bin),
          ], system: hacks),
          isNull,
        );
      });
    }

    test('the hacks of one console under two ids stay apart too', () {
      expect(
        GameKey.of('md-hacks', 'Sonic.bin', extensions: _bin),
        isNot(GameKey.of('gen-hacks', 'Sonic.bin', extensions: _bin)),
      );
      expect(
        GameKey.of('sfc-hacks', 'Mario.bin', extensions: _bin),
        isNot(GameKey.of('snes-hacks', 'Mario.bin', extensions: _bin)),
      );
    });

    test('other systems are never folded together', () {
      expect(
        GameKey.of('gb', 'Tetris.gb', extensions: ['gb']),
        isNot(GameKey.of('gbc', 'Tetris.gb', extensions: ['gb'])),
      );
      expect(canonicalSaveSystem('gba'), 'gba');
    });

    test('a system id is compared ignoring case', () {
      expect(canonicalSaveSystem('MD'), 'genesis');
      expect(
        GameKey.of('NES', 'Contra.nes', extensions: _nesExtensions),
        GameKey.of('nes', 'Contra.nes', extensions: _nesExtensions),
      );
    });
  });

  group('the game', () {
    test("is the ROM's name without its extension, ignoring case", () {
      expect(
        GameKey.of('nes', 'PAC-MAN (USA).NES', extensions: _nesExtensions),
        GameKey.of('nes', 'pac-man (usa).nes', extensions: _nesExtensions),
      );
      expect(
        GameKey.of('nes', 'Pac-Man (USA).nes', extensions: _nesExtensions).name,
        'pac-man (usa)',
      );
    });

    test("removes an extension by the system's list, however long", () {
      expect(
        GameKey.of(
          'ard',
          'Arcodia.arduboy',
          extensions: ['hex', 'arduboy'],
        ).name,
        'arcodia',
      );
    });

    test('keeps a dot that belongs to the title', () {
      expect(
        GameKey.of('gba', 'Pokemon v1.1.gba', extensions: ['gba']).name,
        'pokemon v1.1',
      );
      expect(
        GameKey.of(
          'nes',
          'Super Mario Bros. 3.nes',
          extensions: _nesExtensions,
        ).name,
        'super mario bros. 3',
      );
    });

    test('a name already in hand is taken as it is', () {
      expect(
        GameKey.stem('gba', 'Pokemon v1.1'),
        GameKey.of('gba', 'Pokemon v1.1.gba', extensions: ['gba']),
      );
      expect(GameKey.stem('gba', 'Pokemon v1.1').name, 'pokemon v1.1');
      expect(GameKey.stem('MD', 'Sonic'), GameKey.stem('genesis', 'sonic'));
    });

    test('a file is matched ignoring case', () {
      final pacMan = _game('Pac-Man (USA).nes');

      expect(
        _identify('saves/PAC-MAN (USA).SRM', [pacMan]),
        _gameSave(pacMan, '.srm'),
      );
      expect(
        _identify('saves/pac-man (usa).State.Auto', [pacMan]),
        _gameSave(pacMan, '.state.auto'),
      );
    });

    test('a game with no name has no saves', () {
      expect(_identify('saves/.srm', [_game('')]), isNull);
    });

    test('an empty path is no file', () {
      for (final path in ['', '/', 'saves/']) {
        expect(_identify(path, [_game('Game.nes')]), isNull);
        expect(_identify(path, const [], emulator: 'mesen'), isNull);
      }
    });

    test('a leading slash is no part of the path', () {
      expect(
        _identify('/SAVEDATA/x.bin', const [], system: 'psp', emulator: 'a'),
        const FolderFileIdentity('a', 'savedata/x.bin'),
      );
    });
  });

  group('the suffix', () {
    const accepted = [
      '.srm',
      '.state',
      '.state1',
      '.state.auto',
      '.zip.eeprom',
      '.1.mcr',
      '.pure.zip',
      '_1.mcd',
      '_1.srm',
      '_1.mss',
      '_12.sav',
      '.rtc',
      '.sav',
      '.ss1',
      '.state_1',
    ];
    for (final ending in accepted) {
      test('"$ending" follows a game\'s name', () {
        expect(saveSuffix('Game$ending', 'game'), ending);
        final game = _game('Game.nes');
        expect(_identify('saves/Game$ending', [game]), _gameSave(game, ending));
      });
    }

    const refused = [
      ' 3.srm',
      ' [Hack].srm',
      '.srm ',
      '. 3.srm',
      '',
      '.',
      '_',
      '_1',
      '_europe.srm',
      '_a1.srm',
      '_1_2.srm',
      '_.srm',
      '..srm',
      '.srm.',
      '.srm~',
      '-1.srm',
      ' (1).srm',
      '.sr m',
    ];
    for (final ending in refused) {
      test('"$ending" is not a save of the game', () {
        expect(saveSuffix('Game$ending', 'game'), isNull);
        expect(_identify('saves/Game$ending', [_game('Game.nes')]), isNull);
      });
    }

    test('is kept in lower case', () {
      expect(saveSuffix('Game.State.AUTO', 'game'), '.state.auto');
      expect(saveSuffix('Game_1.MCD', 'game'), '_1.mcd');
    });

    test("a name that doesn't start with the game's is another game's", () {
      expect(saveSuffix('Ms. Pac-Man (USA).srm', 'pac-man (usa)'), isNull);
      expect(saveSuffix('Super Tetris.srm', 'tetris'), isNull);
      expect(
        _identify('saves/Ms. Pac-Man (USA).srm', [_game('Pac-Man (USA).nes')]),
        isNull,
      );
    });

    test('a longer title after a dot and a space is not the game', () {
      expect(saveSuffix('Super Mario Bros. 3.srm', 'super mario bros'), isNull);
      expect(
        _identify('saves/Super Mario Bros. 3.srm', [
          _game('Super Mario Bros.nes'),
        ]),
        isNull,
      );
    });

    test('a longer title after an underscore is not the game', () {
      expect(
        _identify('saves/Super_Mario_World.srm', [_game('Super_Mario.zip')]),
        isNull,
      );
      expect(_identify('saves/Game_Europe.srm', [_game('Game.zip')]), isNull);
    });

    test('a title that ends with a dot keeps its own saves', () {
      final extra = _game('Extra Mario Bros..nes');

      expect(
        _identify('saves/Extra Mario Bros..srm', [
          _game('Extra Mario Bros.nes'),
          extra,
        ]),
        _gameSave(extra, '.srm'),
      );
    });
  });

  group('the longer name wins', () {
    final game = _game('Game.nes');
    final game1 = _game('Game_1.nes');
    final doom = _game('Doom.zip');
    final doomWad = _game('Doom.wad.zip');

    test('of two games whose names both fit, in either order', () {
      for (final games in [
        [game, game1],
        [game1, game],
      ]) {
        expect(_identify('saves/Game_1.srm', games), _gameSave(game1, '.srm'));
        expect(_identify('saves/Game.srm', games), _gameSave(game, '.srm'));
      }
      for (final games in [
        [doom, doomWad],
        [doomWad, doom],
      ]) {
        expect(
          _identify('saves/Doom.wad.srm', games),
          _gameSave(doomWad, '.srm'),
        );
      }
    });

    test('the shorter name keeps the file when the longer game is absent', () {
      expect(_identify('saves/Game_1.srm', [game]), _gameSave(game, '_1.srm'));
    });

    test('Super Mario Bros. 3 owns its save, never Super Mario Bros', () {
      final smb = _game('Super Mario Bros.nes');
      final smb3 = _game('Super Mario Bros. 3.nes');

      for (final games in [
        [smb, smb3],
        [smb3, smb],
      ]) {
        expect(
          _identify('saves/Super Mario Bros. 3.srm', games),
          _gameSave(smb3, '.srm'),
        );
        expect(
          _identify('saves/Super Mario Bros.srm', games),
          _gameSave(smb, '.srm'),
        );
      }
    });

    test('a game of another system is never a candidate', () {
      expect(
        _identify('saves/Tetris.srm', [
          _game('Tetris.gb', system: 'gb', extensions: ['gb']),
        ]),
        isNull,
      );
    });

    test('two ROMs of one game are not a tie', () {
      expect(
        _identify('saves/Game.srm', [game, _game('Game.zip')]),
        _gameSave(game, '.srm'),
      );
    });

    test('a tie between two games gives no identity', () {
      expect(
        identifySave(
          const SaveFile('Game.srm', folderEmulator: 'mesen'),
          system: 'nes',
          games: [game, _game('Other.nes')],
          matcher: const _EveryGame(),
        ),
        isNull,
      );
      expect(
        identifySave(
          const SaveFile('saves/Game.srm'),
          system: 'nes',
          games: [game],
          matcher: const _EveryGame(),
        ),
        _gameSave(game, '.srm'),
      );
    });

    test('a higher rank after a tie owns the file', () {
      final longer = _game('Longer.nes');

      expect(
        identifySave(
          const SaveFile('saves/Game.srm'),
          system: 'nes',
          games: [game, _game('Other.nes'), longer],
          matcher: _EveryGame(rankOf: (g) => g == longer ? 2 : 1),
        ),
        _gameSave(longer, '.srm'),
      );
    });
  });

  group('Switch', () {
    const titleId = '01007EF00011E000';
    const otherId = '0100000000010000';
    final zeldaKey = GameKey.stem('switch', '01007ef00011e000');
    final zelda = _game(
      'Zelda.nsp',
      system: 'switch',
      extensions: ['nsp', 'xci'],
      titleId: titleId,
    );

    SaveIdentity? onSwitch(String path, List<SaveGame> games) =>
        _identify(path, games, system: 'switch', emulator: 'eden');

    test('is matched by the title id, its key, and the path from the folder '
        'above it', () {
      expect(
        onSwitch('0000000000000000/ABCDEF0123456789/$titleId/0/save.dat', [
          zelda,
        ]),
        GameSaveIdentity(
          zeldaKey,
          SaveKind.save,
          'abcdef0123456789/01007ef00011e000/0/save.dat',
        ),
      );
    });

    test('is one save whichever folder above the user folder the save folder '
        'is set to', () {
      final identity = onSwitch('UID0/$titleId/0/save.dat', [zelda]);

      expect(identity, isA<GameSaveIdentity>());
      expect(
        onSwitch('nand/user/save/0000000000000000/UID0/$titleId/0/save.dat', [
          zelda,
        ]),
        identity,
      );
      expect(
        _identify(
          'save/0000000000000000/UID0/$titleId/0/save.dat',
          [zelda],
          system: 'switch',
          emulator: 'ryujinx',
        ),
        identity,
      );
    });

    test('a game with a title id has one key, its title id', () {
      expect(zelda.key, zeldaKey);
      expect(
        onSwitch('Zelda.sav', [zelda]),
        GameSaveIdentity(zeldaKey, SaveKind.save, '.sav'),
      );
      expect(
        (onSwitch('UID0/$titleId/save.dat', [zelda])! as GameSaveIdentity).game,
        (onSwitch('Zelda.sav', [zelda])! as GameSaveIdentity).game,
      );
    });

    test('pairs one game whatever its ROM is named on each device', () {
      final renamed = _game(
        'The Legend of Zelda [01007EF00011E000].xci',
        system: 'switch',
        extensions: ['nsp', 'xci'],
        titleId: titleId,
      );

      expect(
        onSwitch('save/$titleId/save.dat', [renamed]),
        onSwitch('save/$titleId/save.dat', [zelda]),
      );
    });

    test("keeps two users' saves of one game apart", () {
      expect(
        onSwitch('0000000000000000/AAAA/$titleId/save.dat', [zelda]),
        isNot(onSwitch('0000000000000000/BBBB/$titleId/save.dat', [zelda])),
      );
    });

    test('the title id is compared ignoring case', () {
      expect(
        onSwitch(
          r'save\'
          '${titleId.toLowerCase()}'
          r'\Save.DAT',
          [zelda],
        ),
        GameSaveIdentity(
          zeldaKey,
          SaveKind.save,
          'save/01007ef00011e000/save.dat',
        ),
      );
    });

    test('a file named like the title id is not under it', () {
      expect(
        onSwitch('UID0/$titleId', [zelda]),
        const FolderFileIdentity('eden', 'uid0/01007ef00011e000'),
      );
    });

    test('the title id must be a whole folder name', () {
      expect(
        onSwitch('x$titleId/save.dat', [zelda]),
        const FolderFileIdentity('eden', 'x01007ef00011e000/save.dat'),
      );
    });

    test('by the name too, as on any other system', () {
      expect(onSwitch('Zelda.sav', [zelda]), _gameSave(zelda, '.sav'));
    });

    test('a title id beats a name', () {
      final other = _game('Other.nsp', system: 'switch', extensions: ['nsp']);

      expect(
        onSwitch('$titleId/Other.sav', [other, zelda]),
        GameSaveIdentity(zeldaKey, SaveKind.save, '01007ef00011e000/other.sav'),
      );
    });

    test('a path with two games\' title ids is no game\'s', () {
      final other = _game(
        'Other.nsp',
        system: 'switch',
        extensions: ['nsp'],
        titleId: otherId,
      );

      expect(onSwitch('$titleId/$otherId/save.dat', [zelda, other]), isNull);
      expect(onSwitch('$otherId/$titleId/save.dat', [other, zelda]), isNull);
    });

    test("another game's title id is not the game's", () {
      expect(
        onSwitch('$otherId/0/save.dat', [zelda]),
        const FolderFileIdentity('eden', '0100000000010000/0/save.dat'),
      );
    });

    test('a game without a valid title id is matched by its name only', () {
      final romKey = GameKey.of('switch', 'Zelda.nsp', extensions: ['nsp']);
      for (final id in [
        null,
        '',
        '  ',
        '0100',
        '01007EF00011E0000',
        '01007EF00011E00G',
      ]) {
        final game = _game(
          'Zelda.nsp',
          system: 'switch',
          extensions: ['nsp'],
          titleId: id,
        );

        expect(game.key, romKey, reason: 'title id "$id"');
        expect(
          onSwitch('Zelda.sav', [game]),
          GameSaveIdentity(romKey, SaveKind.save, '.sav'),
          reason: 'title id "$id"',
        );
        expect(
          onSwitch('$titleId/save.dat', [game]),
          const FolderFileIdentity('eden', '01007ef00011e000/save.dat'),
          reason: 'title id "$id"',
        );
        // Not even in a folder named like it.
        final folder = (id ?? '').trim();
        if (folder.isNotEmpty) {
          expect(
            onSwitch('$folder/save.dat', [game]),
            FolderFileIdentity('eden', '${folder.toLowerCase()}/save.dat'),
            reason: 'title id "$id"',
          );
        }
      }
    });

    test('a title id with spaces around it is the title id', () {
      final spaced = _game(
        'Zelda.nsp',
        system: 'switch',
        extensions: ['nsp'],
        titleId: ' $titleId ',
      );

      expect(
        onSwitch('$titleId/save.dat', [spaced]),
        onSwitch('$titleId/save.dat', [zelda]),
      );
    });

    test('a title id means nothing on another system', () {
      final nesGame = _game('Zelda.nes', titleId: titleId);

      expect(
        nesGame.key,
        GameKey.of('nes', 'Zelda.nes', extensions: _nesExtensions),
      );
      expect(_identify('saves/$titleId/save.dat', [nesGame]), isNull);
    });

    test('each system has its matcher', () {
      expect(saveMatcherFor('switch'), isA<SwitchTitleIdMatcher>());
      expect(saveMatcherFor('nes'), isA<NameSaveMatcher>());
      expect(saveMatcherFor('ps2'), isA<NameSaveMatcher>());
    });

    test('a matcher can be given in place of the system\'s', () {
      final zeldaOnNes = _game('Zelda.nes', titleId: titleId);
      final identity = identifySave(
        const SaveFile('saves/$titleId/save.dat'),
        system: 'nes',
        games: [zeldaOnNes],
        matcher: const SwitchTitleIdMatcher(),
      );

      expect(identity, isA<GameSaveIdentity>());
      // A game has one key, whichever matcher found the file.
      expect((identity! as GameSaveIdentity).game, zeldaOnNes.key);
    });
  });

  group('Xbox', () {
    const titleId = '454100A5';
    final game = _game(
      'NHL 07 (USA).iso',
      system: 'xbox',
      extensions: ['iso', 'xiso'],
      titleId: titleId,
    );

    SaveIdentity? identify(String path, List<SaveGame> games) => _identify(
      path,
      games,
      system: 'xbox',
      emulator: 'xbox.com.rfandango.haku_x',
    );

    test('matches files by title ID and keys the game by that ID', () {
      expect(game.key, GameKey.stem('xbox', '454100a5'));
      expect(
        identify('$titleId/SaveImage.xbx', [game]),
        GameSaveIdentity(game.key, SaveKind.save, '454100a5/saveimage.xbx'),
      );
    });

    test('pairs a renamed ROM with the same title ID', () {
      final renamed = _game(
        'Renamed.xiso',
        system: 'xbox',
        extensions: ['iso', 'xiso'],
        titleId: titleId.toLowerCase(),
      );

      expect(renamed.key, game.key);
      expect(
        identify('$titleId/SaveImage.xbx', [renamed]),
        identify('$titleId/SaveImage.xbx', [game]),
      );
    });

    test('requires a complete title-ID folder', () {
      expect(
        identify('x$titleId/SaveImage.xbx', [game]),
        const FolderFileIdentity(
          'xbox.com.rfandango.haku_x',
          'x454100a5/saveimage.xbx',
        ),
      );
      expect(
        identify('$titleId.backup/SaveImage.xbx', [game]),
        const FolderFileIdentity(
          'xbox.com.rfandango.haku_x',
          '454100a5.backup/saveimage.xbx',
        ),
      );
    });

    test('falls back to the ROM name without a valid title ID', () {
      final fallback = _game(
        'NHL 07 (USA).iso',
        system: 'xbox',
        extensions: ['iso', 'xiso'],
        titleId: '454100A',
      );

      expect(
        fallback.key,
        GameKey.of('xbox', 'NHL 07 (USA).iso', extensions: ['iso', 'xiso']),
      );
      expect(
        identify('NHL 07 (USA).save', [fallback]),
        GameSaveIdentity(fallback.key, SaveKind.save, '.save'),
      );
    });

    test('uses the Xbox matcher', () {
      expect(saveMatcherFor('xbox'), isA<XboxTitleIdMatcher>());
    });
  });

  group('shared memory cards', () {
    final ffx = _game(
      'Final Fantasy X.iso',
      system: 'ps2',
      extensions: ['iso', 'chd'],
    );

    test("a RetroArch card is RetroArch's, by its name, in any folder", () {
      const card = SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2');

      expect(_identify('saves/Mcd001.ps2', [ffx], system: 'ps2'), card);
      expect(_identify('saves/PS2/Mcd001.ps2', [ffx], system: 'ps2'), card);
      expect(_identify('saves/MCD001.PS2', const [], system: 'ps2'), card);
    });

    test("a standalone emulator's card is its card format's", () {
      SaveIdentity? card(String emulator) => _identify(
        'memcards/Mcd001.ps2',
        [ffx],
        system: 'ps2',
        emulator: emulator,
      );

      expect(
        card('aethersx2'),
        const SharedCardIdentity('ps2', 'pcsx2', 'mcd001.ps2'),
      );
      expect(card('NetherSX2'), card('aethersx2'));
      expect(card('aethersx2'), isNot(card('emucorex')));
      expect(
        card('aethersx2'),
        isNot(_identify('saves/Mcd001.ps2', [ffx], system: 'ps2')),
      );
    });

    test('a card named after a game is still a card every game shares', () {
      expect(
        _identify('saves/Final Fantasy X.ps2', [ffx], system: 'ps2'),
        const SharedCardIdentity('ps2', 'retroarch', 'final fantasy x.ps2'),
      );
    });

    test('a Dreamcast VMU is a card', () {
      expect(
        _identify('saves/dc/vmu_save_A1.bin', const [], system: 'dc'),
        const SharedCardIdentity('dc', 'retroarch', 'vmu_save_a1.bin'),
      );
      expect(
        _identify(
          'vmu_save_A1.bin',
          const [],
          system: 'dc',
          emulator: 'reicast',
        ),
        const SharedCardIdentity('dc', 'flycast', 'vmu_save_a1.bin'),
      );
    });

    test("a PS2 state is the game's own", () {
      expect(
        _identify('states/Final Fantasy X.state1', [ffx], system: 'ps2'),
        _gameSave(ffx, '.state1', kind: SaveKind.state),
      );
    });

    test('a card name on a system that shares no cards is a game save', () {
      final game = _game('Game.nes');

      expect(_identify('saves/Game.ps2', [game]), _gameSave(game, '.ps2'));
      expect(_identify('saves/vmu_save_A1.bin', const []), isNull);
      expect(
        _identify('saves/vmu_save_A1.bin', const [], system: 'ps2'),
        isNull,
      );
    });

    test("card formats are NeoSync's", () {
      for (final emulator in [
        'pcsx2',
        'AetherSX2',
        'nethersx2',
        'armsx2',
        'retroarch.lrps2',
        'retroarch.pcsx2',
        'flycast',
        'Reicast',
        'retroarch.flycast',
        'emucorex',
        'duckstation',
        'Dolphin',
        'ps2.xyz.aethersx2.android',
        'ps2.net.pcsx2.android',
        'ps2.com.sbro.emucorex',
        'dc.com.reicast.emulator',
      ]) {
        expect(
          memoryCardFormatOf(emulator),
          CloudPathBuilder.memoryCardFormat(emulator),
          reason: emulator,
        );
      }
    });
  });

  group("Flycast's per-game VMUs", () {
    final game = _game('Game.chd', system: 'dc', extensions: ['chd', 'cdi']);

    test('are never saves', () {
      for (final (path, emulator) in [
        ('saves/Game.A1.bin', null),
        ('saves/GAME.d4.BIN', null),
        ('Game.B2.bin', 'flycast'),
      ]) {
        expect(
          _identify(path, [game], system: 'dc', emulator: emulator),
          isNull,
          reason: path,
        );
      }
    });

    test('only on Dreamcast', () {
      final ps1 = _game('Game.chd', system: 'ps1', extensions: ['chd']);

      expect(
        _identify('saves/Game.A1.bin', [ps1], system: 'ps1'),
        _gameSave(ps1, '.a1.bin'),
      );
    });

    test('a Dreamcast save of another name is a save', () {
      expect(
        _identify('saves/Game.srm', [game], system: 'dc'),
        _gameSave(game, '.srm'),
      );
    });
  });

  group("files in a standalone emulator's folder", () {
    test('with no game are the emulator and the path in the folder', () {
      expect(
        _identify(
          r'GC\USA\Card A\01-GALE-SSBM.gci',
          const [],
          system: 'gc',
          emulator: 'Dolphin',
        ),
        const FolderFileIdentity('dolphin', 'gc/usa/card a/01-gale-ssbm.gci'),
      );
    });

    test("another emulator's file of that path is another file", () {
      expect(
        _identify('SAVEDATA/x.bin', const [], system: 'psp', emulator: 'a'),
        isNot(
          _identify('SAVEDATA/x.bin', const [], system: 'psp', emulator: 'b'),
        ),
      );
    });

    test("one named after a game is the game's save", () {
      final game = _game(
        'Pokemon Emerald.gba',
        system: 'gba',
        extensions: ['gba'],
      );

      expect(
        _identify(
          'Pokemon Emerald.sav',
          [game],
          system: 'gba',
          emulator: 'mgba',
        ),
        _gameSave(game, '.sav'),
      );
    });

    test('a RetroArch file of no game is no save', () {
      expect(_identify('saves/Other.srm', [_game('Game.nes')]), isNull);
    });
  });

  group('the kind', () {
    test("is a state in RetroArch's states folder, else a save", () {
      expect(SaveKind.ofRetroArchPath('states/Game.state1'), SaveKind.state);
      expect(SaveKind.ofRetroArchPath(r'states\Game.state'), SaveKind.state);
      expect(SaveKind.ofRetroArchPath('States/Game.state'), SaveKind.state);
      expect(SaveKind.ofRetroArchPath('saves/Game.srm'), SaveKind.save);
      expect(SaveKind.ofRetroArchPath('saves/states/Game.srm'), SaveKind.save);
      expect(SaveKind.ofRetroArchPath('Game.srm'), SaveKind.save);
      expect(SaveKind.ofRetroArchPath('/states/Game.state1'), SaveKind.state);
      expect(SaveKind.ofRetroArchPath(r'\states\Game.state1'), SaveKind.state);
    });

    test('is read after a leading slash, as the match is', () {
      final game = _game('Game.nes');

      expect(
        _identify('/states/Game.state1', [game]),
        _gameSave(game, '.state1', kind: SaveKind.state),
      );
      expect(const SaveFile('/states/Game.state1').kind, SaveKind.state);
    });

    test('tells a save and a state of one name apart', () {
      final game = _game('Game.nes');

      expect(
        _identify('states/Game.state', [game]),
        _gameSave(game, '.state', kind: SaveKind.state),
      );
      expect(_identify('saves/Game.state', [game]), _gameSave(game, '.state'));
      expect(
        _identify('states/Game.state', [game]),
        isNot(_identify('saves/Game.state', [game])),
      );
    });

    test("a standalone folder's file is a save, whatever its folders", () {
      final game = _game('Game.nes');

      expect(
        const SaveFile('states/Game.ss1', folderEmulator: 'mesen').kind,
        SaveKind.save,
      );
      expect(
        _identify('states/Game.ss1', [game], emulator: 'mesen'),
        _gameSave(game, '.ss1'),
      );
    });
  });

  group('one identity, several files', () {
    final pacMan = _game('Pac-Man (USA).nes');

    test("a root copy and a core folder's copy are one save", () {
      final root = _identify('saves/Pac-Man (USA).srm', [pacMan]);
      final core = _identify('saves/FCEUmm/Pac-Man (USA).srm', [pacMan]);
      final backslashes = _identify(r'saves\FCEUmm\Pac-Man (USA).srm', [
        pacMan,
      ]);
      final standalone = _identify('battery/Pac-Man (USA).srm', [
        pacMan,
      ], emulator: 'mesen');

      expect(root, _gameSave(pacMan, '.srm'));
      expect(core, root);
      expect(backslashes, root);
      expect(standalone, root);
      expect(core.hashCode, root.hashCode);
      expect({root, core, backslashes, standalone}, hasLength(1));
    });

    test('a folder named after the game says nothing', () {
      expect(_identify('saves/Pac-Man (USA)/battery.sav', [pacMan]), isNull);
    });
  });

  group('never a save', () {
    const keptCopies = [
      'Game.srm.neosync.bak',
      'Game.srm.cloud-20260701-101010.neosync.bak',
      'Game.srm.romm-conflict-2026-08-05_10-00-00',
      'Game.srm.romm-local-last',
      'Game.srm.neosync-partial',
    ];
    for (final name in keptCopies) {
      test('$name, in any folder', () {
        expect(isNeverASave(SaveFile('saves/$name')), isTrue);
        expect(isNeverASave(SaveFile(name, folderEmulator: 'mesen')), isTrue);
        expect(_identify('saves/$name', [_game('Game.nes')]), isNull);
        expect(_identify(name, [_game('Game.nes')], emulator: 'mesen'), isNull);
        expect(_identify(name, const [], emulator: 'mesen'), isNull);
      });
    }

    const thumbnails = [
      'Game.state.png',
      'Game.state.auto.PNG',
      'Game.state1.jpg',
      'Game.state.jpeg',
      'Game.state.bmp',
    ];
    for (final name in thumbnails) {
      test("$name, RetroArch's thumbnail", () {
        expect(isNeverASave(SaveFile('states/$name')), isTrue);
        expect(_identify('states/$name', [_game('Game.nes')]), isNull);
      });
    }

    test("an image in a standalone emulator's folder is its file", () {
      for (final name in ['ICON0.PNG', 'PIC1.PNG', 'SND0.jpg']) {
        final path = 'SAVEDATA/ULUS10041DATA00/$name';
        expect(isNeverASave(SaveFile(path, folderEmulator: 'ppsspp')), isFalse);
        expect(
          _identify(path, const [], system: 'psp', emulator: 'ppsspp'),
          FolderFileIdentity('ppsspp', path.toLowerCase()),
        );
      }
    });

    test('a kept copy of a card is no card', () {
      expect(
        _identify(
          'saves/Mcd001.ps2.romm-first-2026-08-05_10-00-00',
          const [],
          system: 'ps2',
        ),
        isNull,
      );
    });

    test('a save is one', () {
      expect(isNeverASave(const SaveFile('saves/Game.srm')), isFalse);
      expect(isNeverASave(const SaveFile('states/Game.state.auto')), isFalse);
    });
  });

  // Known limits, to be handled when the engine is wired: a file's identity
  // depends on the library of the device that names it.
  group("a Switch save's identity depends on the save folder's setting", () {
    final zelda = _game(
      'Zelda.nsp',
      system: 'switch',
      extensions: ['nsp'],
      titleId: '01007EF00011E000',
    );

    test('set to the user folder itself, the user is lost: a known limit', () {
      final fromParent = _identify('UID0/01007ef00011e000/0/save.dat', [
        zelda,
      ], system: 'switch');
      final fromUserFolder = _identify('01007ef00011e000/0/save.dat', [
        zelda,
      ], system: 'switch');

      expect(fromParent, isA<GameSaveIdentity>());
      expect(fromUserFolder, isA<GameSaveIdentity>());
      expect(fromUserFolder, isNot(fromParent));
    });

    test('the matcher reads an empty or rooted path safely', () {
      const matcher = SwitchTitleIdMatcher();

      expect(matcher.match('', zelda), isNull);
      expect(
        matcher.match('/UID0/01007EF00011E000/save.dat', zelda)?.suffix,
        'uid0/01007ef00011e000/save.dat',
      );
      expect(
        matcher.match(r'UID0\01007EF00011E000\save.dat', zelda)?.suffix,
        'uid0/01007ef00011e000/save.dat',
      );
    });
  });

  group("an identity depends on this device's library", () {
    test('a title id known on one device and not on the other', () {
      const path = 'UID0/01007EF00011E000/save.dat';
      final withId = _game(
        'Zelda.nsp',
        system: 'switch',
        extensions: ['nsp'],
        titleId: '01007EF00011E000',
      );
      final withoutId = _game(
        'Zelda.nsp',
        system: 'switch',
        extensions: ['nsp'],
      );

      expect(
        _identify(path, [withId], system: 'switch', emulator: 'eden'),
        isA<GameSaveIdentity>(),
      );
      expect(
        _identify(path, [withoutId], system: 'switch', emulator: 'eden'),
        const FolderFileIdentity('eden', 'uid0/01007ef00011e000/save.dat'),
      );
    });

    test("a standalone folder's file whose game one library lacks", () {
      final game = _game('Game.gba', system: 'gba', extensions: ['gba']);

      expect(
        _identify('Game.sav', [game], system: 'gba', emulator: 'mgba'),
        _gameSave(game, '.sav'),
      );
      expect(
        _identify('Game.sav', const [], system: 'gba', emulator: 'mgba'),
        const FolderFileIdentity('mgba', 'game.sav'),
      );
    });

    test('a RetroArch file whose game one library lacks', () {
      final game = _game('Game.nes');

      expect(_identify('saves/Game.srm', [game]), _gameSave(game, '.srm'));
      expect(_identify('saves/Game.srm', const []), isNull);
    });
  });

  group('value types', () {
    test('compare by value', () {
      final key = GameKey.of('nes', 'Game.nes', extensions: _nesExtensions);

      expect(key, GameKey.of('fc', 'GAME.NES', extensions: _nesExtensions));
      expect(key, GameKey.stem('nes', 'game'));
      expect(key.system, 'nes');
      expect(key.name, 'game');
      expect(
        GameSaveIdentity(key, SaveKind.save, '.srm'),
        GameSaveIdentity(GameKey.stem('nes', 'game'), SaveKind.save, '.srm'),
      );
      expect(
        GameSaveIdentity(key, SaveKind.save, '.srm'),
        isNot(GameSaveIdentity(key, SaveKind.save, '.sav')),
      );
      expect(
        const SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2'),
        isNot(const SharedCardIdentity('ps2', 'pcsx2', 'mcd001.ps2')),
      );
      expect(
        const FolderFileIdentity('a', 'x').hashCode,
        const FolderFileIdentity('a', 'x').hashCode,
      );
    });
  });
}
