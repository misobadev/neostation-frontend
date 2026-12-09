import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/sync/providers/romm_provider.dart';

/// Guards the filter RomM applies to NeoSync's save locator.
///
/// The locator matches any file whose name *contains* the game name and applies
/// no extension filter. On a real device one play session of
/// `Extra Mario Bros. [Hacks]` produced four "save states" on the server, two of
/// which were RetroArch's `.png` thumbnails. The same `contains` match is
/// one-way: a game named `Extra Mario Bros.` matches
/// `Extra Mario Bros. [Hacks].state` and would sync a different title's saves
/// as its own.
///
/// The locator itself is deliberately left loose — shared PS2/Dreamcast memory
/// cards and Switch saves carry no game name at all — so the rules live here:
/// a file is the game's when its name starts with the game's name, or when it
/// is one of those (or sits in a folder named after the game).
void main() {
  LocalSaveFile file(
    String path, {
    String? relativePath,
    bool inRetroArchSystemFolder = false,
    String? customFolderEmulator,
  }) => LocalSaveFile(
    filePath: path,
    fileName: path.split('/').last,
    fileSize: 1,
    lastModified: DateTime.utc(2026, 8, 5),
    gameName: 'test',
    isSynced: false,
    relativePath: relativePath ?? 'states/${path.split('/').last}',
    inRetroArchSystemFolder: inRetroArchSystemFolder,
    customFolderEmulator: customFolderEmulator,
  );

  GameModel game(
    String romname, {
    String? system,
    String? titleId,
    String? romPath,
  }) => GameModel(
    romname: romname,
    realname: romname,
    name: romname,
    year: '',
    developer: '',
    publisher: '',
    genre: '',
    players: '',
    rating: 0,
    systemFolderName: system,
    titleId: titleId,
    romPath: romPath,
  );

  List<String> namesOf(List<LocalSaveFile> f) =>
      f.map((e) => e.filePath.split('/').last).toList();

  group('thumbnails', () {
    test('drops the .png RetroArch writes beside a state', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Extra Mario Bros. [Hacks].zip'),
        [
          file('/s/Extra Mario Bros. [Hacks].state'),
          file('/s/Extra Mario Bros. [Hacks].state.png'),
          file('/s/Extra Mario Bros. [Hacks].state.auto'),
          file('/s/Extra Mario Bros. [Hacks].state.auto.png'),
        ],
      );

      expect(namesOf(kept), [
        'Extra Mario Bros. [Hacks].state',
        'Extra Mario Bros. [Hacks].state.auto',
      ]);
    });

    test('keeps the autosave, which is real save data', () {
      final kept = RomMSyncProvider.syncableSaves(game('Game.zip'), [
        file('/s/Game.state.auto'),
      ]);

      expect(namesOf(kept), ['Game.state.auto']);
    });
  });

  group('longer-named titles', () {
    test("a shorter title does not claim a longer title's saves", () {
      // The exact pair observed on the device.
      final kept = RomMSyncProvider.syncableSaves(
        game('Extra Mario Bros..zip'),
        [
          file('/s/Extra Mario Bros..state'),
          file('/s/Extra Mario Bros. [Hacks].state'),
        ],
      );

      expect(namesOf(kept), ['Extra Mario Bros..state']);
    });

    test('a title ending in a period keeps its own saves', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Extra Mario Bros..zip'),
        [file('/s/Extra Mario Bros..state'), file('/s/Extra Mario Bros..srm')],
      );

      expect(namesOf(kept), [
        'Extra Mario Bros..state',
        'Extra Mario Bros..srm',
      ]);
    });

    test('rejects a sibling whose name merely starts the same', () {
      final kept = RomMSyncProvider.syncableSaves(game('Mario.zip'), [
        file('/s/Mario.srm'),
        file('/s/Mario Kart.srm'),
      ]);

      expect(namesOf(kept), ['Mario.srm']);
    });

    // NEO-300: every game now arrives with its file name, so a long extension
    // must go before the comparison, or nothing starts with the name and a
    // longer title's saves slip through.
    test('a game with a long extension rejects a longer title', () {
      final amiga = RomMSyncProvider.syncableSaves(game('Lemmings.fs-uae'), [
        file('/s/Lemmings.state'),
        file('/s/Lemmings 2.state'),
      ]);
      final arduboy = RomMSyncProvider.syncableSaves(game('Arcodia.arduboy'), [
        file('/s/Arcodia.srm'),
        file('/s/Arcodia 2.srm'),
      ]);

      expect(namesOf(amiga), ['Lemmings.state']);
      expect(namesOf(arduboy), ['Arcodia.srm']);
    });
  });

  // NEO-324: the locator takes any name that *contains* the game's name, so
  // "Pac-Man (USA)" found "Ms. Pac-Man (USA).srm" and RomM uploaded it under
  // Pac-Man. Only a name that starts with the game's name is the game's own.
  group("another game's saves", () {
    test('a game does not claim a save whose name only contains its name', () {
      final kept = RomMSyncProvider.syncableSaves(game('Pac-Man (USA).nes'), [
        file('/s/Pac-Man (USA).srm'),
        file('/s/Pac-Man (USA).state'),
        file('/s/Pac-Man (USA).state.auto'),
        file('/s/Ms. Pac-Man (USA).srm'),
        file('/s/Ms. Pac-Man (USA).state1'),
      ]);

      expect(namesOf(kept), [
        'Pac-Man (USA).srm',
        'Pac-Man (USA).state',
        'Pac-Man (USA).state.auto',
      ]);
    });

    test("another system's save in a flat saves folder is not claimed", () {
      // RetroArch's saves folder unsorted: the Mega Drive game's save sits
      // beside the SNES game's.
      final kept = RomMSyncProvider.syncableSaves(
        game('Street Fighter II (USA).sfc', system: 'snes'),
        [
          file('/s/Street Fighter II (USA).srm'),
          file('/s/Super Street Fighter II (USA).srm'),
        ],
      );

      expect(namesOf(kept), ['Street Fighter II (USA).srm']);
    });

    test('names are compared without regard to case', () {
      final kept = RomMSyncProvider.syncableSaves(game('Pac-Man (USA).nes'), [
        file('/s/PAC-MAN (USA).SRM'),
        file('/s/MS. PAC-MAN (USA).SRM'),
      ]);

      expect(namesOf(kept), ['PAC-MAN (USA).SRM']);
    });
  });

  group('paths the locator matches by other means', () {
    test('a PS2 card in RetroArch\'s system folder is kept', () {
      // PS2/DC cards carry no game name; rejecting them would break shared-card
      // sync and its hazard suite.
      final kept = RomMSyncProvider.syncableSaves(
        game('Final Fantasy X.iso', system: 'ps2'),
        [
          file(
            '/ra/system/pcsx2/memcards/Mcd001.ps2',
            relativePath: 'saves/Mcd001.ps2',
            inRetroArchSystemFolder: true,
          ),
        ],
      );

      expect(namesOf(kept), ['Mcd001.ps2']);
    });

    test('a PS2 card in the saves folder is kept', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Final Fantasy X.iso', system: 'ps2'),
        [file('/ra/saves/Mcd001.ps2', relativePath: 'saves/Mcd001.ps2')],
      );

      expect(namesOf(kept), ['Mcd001.ps2']);
    });

    test("a PS2 card in a standalone emulator's folder is kept", () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Final Fantasy X.iso', system: 'ps2'),
        [
          file(
            '/aethersx2/memcards/Mcd001.ps2',
            relativePath: 'Mcd001.ps2',
            customFolderEmulator: 'aethersx2',
          ),
        ],
      );

      expect(namesOf(kept), ['Mcd001.ps2']);
    });

    test('a Dreamcast VMU is kept', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Sonic Adventure (USA).chd', system: 'dc'),
        [
          file(
            '/ra/system/dc/vmu_save_A1.bin',
            relativePath: 'saves/vmu_save_A1.bin',
            inRetroArchSystemFolder: true,
          ),
        ],
      );

      expect(namesOf(kept), ['vmu_save_A1.bin']);
    });

    test('a card is not kept for a system whose games do not share cards', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Pac-Man (USA).nes', system: 'nes'),
        [file('/s/Mcd001.ps2'), file('/s/vmu_save_A1.bin')],
      );

      expect(kept, isEmpty);
    });

    LocalSaveFile switchSave() => file(
      '/ryujinx/save/0000000000000001/0100f2c0115b6000/0/save.dat',
      relativePath: '0000000000000001/0100f2c0115b6000/0/save.dat',
      customFolderEmulator: 'ryujinx',
    );

    test('a Switch save matched by title id is kept', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('A Short Hike.nsp', system: 'switch', titleId: '0100F2C0115B6000'),
        [switchSave()],
      );

      expect(namesOf(kept), ['save.dat']);
    });

    test('a title id counts only for a Switch game that has one', () {
      final otherSystem = RomMSyncProvider.syncableSaves(
        game('A Short Hike.nsp', system: 'nes', titleId: '0100F2C0115B6000'),
        [switchSave()],
      );
      final noTitleId = RomMSyncProvider.syncableSaves(
        game('A Short Hike.nsp', system: 'switch'),
        [switchSave()],
      );
      final emptyTitleId = RomMSyncProvider.syncableSaves(
        game('A Short Hike.nsp', system: 'switch', titleId: ''),
        [switchSave()],
      );
      final otherTitle = RomMSyncProvider.syncableSaves(
        game('A Short Hike.nsp', system: 'switch', titleId: '01006A800016E000'),
        [switchSave()],
      );

      expect(otherSystem, isEmpty);
      expect(noTitleId, isEmpty);
      expect(emptyTitleId, isEmpty);
      expect(otherTitle, isEmpty);
    });

    test('an Xbox save matched by title id is kept', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('NHL 07 (USA).iso', system: 'xbox', titleId: '454100A5'),
        [
          file(
            '/hakux/454100a5/TitleMeta.xbx',
            relativePath: '454100a5/TitleMeta.xbx',
            customFolderEmulator: 'xbox.com.rfandango.haku_x.debug',
          ),
          file(
            '/hakux/454100a5/save.dat',
            relativePath: '454100a5/save.dat',
            customFolderEmulator: 'xbox.com.rfandango.haku_x.debug',
          ),
        ],
      );

      expect(namesOf(kept), ['TitleMeta.xbx', 'save.dat']);
    });

    test('an Xbox title id is not accepted on another system', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Game.nes', system: 'nes', titleId: '454100A5'),
        [
          file(
            '/hakux/454100a5/save.dat',
            relativePath: '454100a5/save.dat',
            customFolderEmulator: 'xbox.com.rfandango.haku_x.debug',
          ),
        ],
      );

      expect(kept, isEmpty);
    });

    test('a save in a folder named after the game is kept', () {
      final kept = RomMSyncProvider.syncableSaves(game('Pac-Man (USA).nes'), [
        file(
          '/ra/saves/Nestopia/Pac-Man (USA)/battery.sav',
          relativePath: 'saves/Nestopia/Pac-Man (USA)/battery.sav',
        ),
        file(
          '/ra/states/pac-man (usa)/slot1.sav',
          relativePath: 'states/pac-man (usa)/slot1.sav',
        ),
        file(
          '/emu/saves/Pac-Man (USA)/data.bin',
          relativePath: 'Pac-Man (USA)/data.bin',
          customFolderEmulator: 'nestopia',
        ),
      ]);

      expect(namesOf(kept), ['battery.sav', 'slot1.sav', 'data.bin']);
    });

    test(
      'a folder whose name only contains the game\'s name does not count',
      () {
        final kept = RomMSyncProvider.syncableSaves(game('Pac-Man (USA).nes'), [
          file(
            '/ra/saves/Ms. Pac-Man (USA)/battery.sav',
            relativePath: 'saves/Ms. Pac-Man (USA)/battery.sav',
          ),
          file(
            '/ra/saves/Pac-Man (USA) [Hack]/battery.sav',
            relativePath: 'saves/Pac-Man (USA) [Hack]/battery.sav',
          ),
        ]);

        expect(kept, isEmpty);
      },
    );

    test('a folder above the save folder does not count', () {
      // Only the folders between the save folder and the file say whose save
      // it is.
      final kept = RomMSyncProvider.syncableSaves(game('Pac-Man (USA).nes'), [
        file(
          '/home/Pac-Man (USA)/saves/Ms. Pac-Man (USA).srm',
          relativePath: 'saves/Ms. Pac-Man (USA).srm',
        ),
      ]);

      expect(kept, isEmpty);
    });
  });

  group('refusals that stay', () {
    test('a longer-named title is refused even where an exception applies', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Pac-Man (USA).nes', system: 'nes'),
        [
          file('/s/Pac-Man (USA)_1.srm'),
          file('/s/Pac-Man (USA) [Hack].srm'),
          file(
            '/ra/saves/Pac-Man (USA)/Pac-Man (USA)_1.srm',
            relativePath: 'saves/Pac-Man (USA)/Pac-Man (USA)_1.srm',
          ),
        ],
      );

      expect(kept, isEmpty);
    });

    test('kept copies and thumbnails are refused', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Pac-Man (USA).nes', system: 'nes'),
        [
          file('/s/Pac-Man (USA).srm.neosync.bak'),
          file('/s/Pac-Man (USA).srm.romm-local-2026-08-05_10-00-00'),
          file('/s/Pac-Man (USA).state.png'),
          file(
            '/ra/saves/Pac-Man (USA)/battery.sav.neosync.bak',
            relativePath: 'saves/Pac-Man (USA)/battery.sav.neosync.bak',
          ),
        ],
      );
      final card = RomMSyncProvider.syncableSaves(
        game('Final Fantasy X.iso', system: 'ps2'),
        [
          file(
            '/ra/system/pcsx2/memcards/Mcd001.ps2.romm-first-2026-08-05_10-00-00',
            relativePath: 'saves/Mcd001.ps2.romm-first-2026-08-05_10-00-00',
            inRetroArchSystemFolder: true,
          ),
        ],
      );

      expect(kept, isEmpty);
      expect(card, isEmpty);
    });
  });

  // A title may end where another's continues with a dot: "Super Mario Bros"
  // and "Super Mario Bros. 3". Only extensions may follow the game's name.
  group('a name that continues with a dot', () {
    test('a longer title after a dot and a space is refused', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Super Mario Bros.nes', system: 'nes'),
        [
          file('/s/Super Mario Bros.srm'),
          file('/s/Super Mario Bros. 3.srm'),
          file('/s/Super Mario Bros. 3.state.auto'),
        ],
      );

      expect(namesOf(kept), ['Super Mario Bros.srm']);
    });

    test('every extension an emulator writes after the name is kept', () {
      const endings = [
        '.srm',
        '.rtc',
        '.state',
        '.state1',
        '.state.auto',
        '.zip.eeprom',
        '.1.mcr',
        '.pure.zip',
        '.fs',
        '.hi',
        '.eep',
        '.sra',
        '.fla',
        '.mpk',
        '.bcr',
        '.ps2',
      ];
      final kept = RomMSyncProvider.syncableSaves(game('Game.zip'), [
        for (final ending in endings) file('/s/Game$ending'),
      ]);

      expect(namesOf(kept), [for (final ending in endings) 'Game$ending']);
    });
  });

  // RetroArch sorting saves by content folder names the folder after the one
  // the ROM is in, which may be named like a game: a ROM in `roms/nes/Pac-Man/`
  // puts every game of that folder in `saves/Pac-Man/`.
  group("RetroArch's content folder", () {
    const romPath = '/roms/nes/Pac-Man/Pac-Man.nes';

    test('does not make another game\'s save the game\'s', () {
      final kept = RomMSyncProvider.syncableSaves(
        game('Pac-Man.nes', system: 'nes', romPath: romPath),
        [
          file(
            '/ra/saves/Pac-Man/Pac-Man.srm',
            relativePath: 'saves/Pac-Man/Pac-Man.srm',
          ),
          file(
            '/ra/saves/Pac-Man/Ms. Pac-Man.srm',
            relativePath: 'saves/Pac-Man/Ms. Pac-Man.srm',
          ),
          file(
            '/ra/states/pac-man/FCEUmm/Ms. Pac-Man.state',
            relativePath: 'states/pac-man/FCEUmm/Ms. Pac-Man.state',
          ),
        ],
      );

      expect(namesOf(kept), ['Pac-Man.srm']);
    });

    test('is read from an Android content URI and a Windows path', () {
      final saf = RomMSyncProvider.syncableSaves(
        game(
          'Pac-Man.nes',
          system: 'nes',
          romPath:
              'content://com.android.externalstorage.documents/tree/'
              'primary%3Aroms/document/primary%3Aroms%2Fnes%2FPac-Man%2F'
              'Pac-Man.nes',
        ),
        [
          file(
            '/ra/saves/Pac-Man/Ms. Pac-Man.srm',
            relativePath: 'saves/Pac-Man/Ms. Pac-Man.srm',
          ),
        ],
      );
      final windows = RomMSyncProvider.syncableSaves(
        game(
          'Pac-Man.nes',
          system: 'nes',
          romPath: r'C:\roms\nes\Pac-Man\Pac-Man.nes',
        ),
        [
          file(
            '/ra/saves/Pac-Man/Ms. Pac-Man.srm',
            relativePath: 'saves/Pac-Man/Ms. Pac-Man.srm',
          ),
        ],
      );

      expect(saf, isEmpty);
      expect(windows, isEmpty);
    });

    test("a core's own folder named after the game, further down, still "
        'counts', () {
      final kept = RomMSyncProvider.syncableSaves(
        game(
          'pacman.zip',
          system: 'arcade',
          romPath: '/roms/arcade/pacman/pacman.zip',
        ),
        [
          file(
            '/ra/saves/pacman/MAME/nvram/pacman/eeprom',
            relativePath: 'saves/pacman/MAME/nvram/pacman/eeprom',
          ),
          file(
            '/ra/saves/pacman/MAME/nvram/mspacman/eeprom',
            relativePath: 'saves/pacman/MAME/nvram/mspacman/eeprom',
          ),
        ],
      );

      expect(kept.map((f) => f.relativePath), [
        'saves/pacman/MAME/nvram/pacman/eeprom',
      ]);
    });

    test(
      "a standalone emulator's folder named after the game still counts",
      () {
        final kept = RomMSyncProvider.syncableSaves(
          game('Pac-Man.nes', system: 'nes', romPath: romPath),
          [
            file(
              '/emu/Pac-Man/battery.sav',
              relativePath: 'Pac-Man/battery.sav',
              customFolderEmulator: 'nestopia',
            ),
          ],
        );

        expect(namesOf(kept), ['battery.sav']);
      },
    );
  });

  // NEO-324: a server save under this game whose name is another game's is not
  // brought down. Only the server's name is known, so the folder and title-id
  // matches of the way up can't be told from it.
  group('server saves', () {
    bool isGames(GameModel g, String localName) =>
        RomMSyncProvider.remoteSaveIsGames(g, localName);

    test("the game's own saves and states come down", () {
      final pacMan = game('Pac-Man (USA).nes', system: 'nes');

      expect(isGames(pacMan, 'Pac-Man (USA).srm'), isTrue);
      expect(isGames(pacMan, 'Pac-Man (USA).state'), isTrue);
      expect(isGames(pacMan, 'Pac-Man (USA).state.auto'), isTrue);
      expect(isGames(pacMan, 'PAC-MAN (USA).SRM'), isTrue);
      expect(isGames(pacMan, 'Pac-Man (USA)'), isTrue);
    });

    test('a save RomM tagged with a time comes down under its own name', () {
      final asset = RommAsset(
        id: 1,
        fileName: 'Pac-Man (USA) [2026-07-24_01-20-16].srm',
        fileSizeBytes: 1,
        isState: false,
        updatedAt: DateTime.utc(2026, 7, 24),
      );

      expect(
        isGames(
          game('Pac-Man (USA).nes', system: 'nes'),
          RomMSyncProvider.localNameForAsset(asset),
        ),
        isTrue,
      );
    });

    test('a time-tagged save of another game does not come down', () {
      final asset = RommAsset(
        id: 1,
        fileName: 'Ms. Pac-Man (USA) [2026-07-24_01-20-16].srm',
        fileSizeBytes: 1,
        isState: false,
        updatedAt: DateTime.utc(2026, 7, 24),
      );

      expect(
        isGames(
          game('Pac-Man (USA).nes', system: 'nes'),
          RomMSyncProvider.localNameForAsset(asset),
        ),
        isFalse,
      );
    });

    test('a longer title after a dot and a space does not come down', () {
      final smb = game('Super Mario Bros.nes', system: 'nes');

      expect(isGames(smb, 'Super Mario Bros.srm'), isTrue);
      expect(isGames(smb, 'Super Mario Bros. 3.srm'), isFalse);
      expect(isGames(smb, 'Super Mario Bros. 3.state'), isFalse);
    });

    test("another game's save does not come down", () {
      final pacMan = game('Pac-Man (USA).nes', system: 'nes');

      expect(isGames(pacMan, 'Ms. Pac-Man (USA).srm'), isFalse);
      expect(isGames(pacMan, 'Ms. Pac-Man (USA).state1'), isFalse);
      expect(isGames(pacMan, 'Pac-Man (USA)_1.srm'), isFalse);
      expect(isGames(pacMan, 'Pac-Man (USA) [Hack].srm'), isFalse);
    });

    test('a shared memory card comes down for a system that shares them', () {
      final ps2 = game('Final Fantasy X.iso', system: 'ps2');
      final dc = game('Sonic Adventure (USA).chd', system: 'dc');

      expect(isGames(ps2, 'Mcd001.ps2'), isTrue);
      expect(isGames(ps2, 'Kingdom Hearts.ps2'), isTrue);
      expect(isGames(dc, 'vmu_save_A1.bin'), isTrue);
    });

    test('a card does not come down for a system that does not share them', () {
      final nes = game('Pac-Man (USA).nes', system: 'nes');

      expect(isGames(nes, 'Mcd001.ps2'), isFalse);
      expect(isGames(nes, 'vmu_save_A1.bin'), isFalse);
    });

    test('a Switch game with a title id takes any name, as before', () {
      // Its saves sit under a title-id folder and go up by file name alone.
      expect(
        isGames(
          game(
            'A Short Hike.nsp',
            system: 'switch',
            titleId: '0100F2C0115B6000',
          ),
          'save.dat',
        ),
        isTrue,
      );
    });

    test('a title id counts only for a Switch game that has one', () {
      expect(
        isGames(game('A Short Hike.nsp', system: 'switch'), 'save.dat'),
        isFalse,
      );
      expect(
        isGames(
          game('A Short Hike.nsp', system: 'switch', titleId: ''),
          'save.dat',
        ),
        isFalse,
      );
      expect(
        isGames(
          game('A Short Hike.nsp', system: 'nes', titleId: '0100F2C0115B6000'),
          'save.dat',
        ),
        isFalse,
      );
    });
  });
}
