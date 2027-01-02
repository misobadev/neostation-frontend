import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/repositories/scraper_repository.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';

/// The link paths for ROMs that were already on disk before RomM was
/// connected: finding the local copy
/// by the shared filename rule, writing its mapping row exactly once, and
/// gating the browser's metadata import on the game having none.
///
/// [RommProvider.resolveSystem] is the only server-facing step in the probe,
/// so a subclass pins it to a fixed system and the rest runs against a real
/// temp directory and an in-memory database — the same filesystem the
/// "downloaded" badge probes, which is what makes the two agree.

const _snes = SystemModel(
  id: 'snes',
  folderName: 'snes',
  realName: 'Super Nintendo',
  iconImage: '',
  color: '#000000',
  folders: ['snes', 'sfc'],
);

class _PinnedSystem extends RommProvider {
  final SystemModel? system;
  _PinnedSystem(this.system);

  @override
  Future<SystemModel?> resolveSystem(RommRom rom) async => system;
}

RommRom _rom(int id, String fsName, {bool multiFile = false}) => RommRom(
  id: id,
  name: 'Game $id',
  platformId: 1,
  platformSlug: 'snes',
  fsName: fsName,
  fsNameNoExt: p.basenameWithoutExtension(fsName),
  fsExtension: p.extension(fsName).replaceFirst('.', ''),
  fsSizeBytes: 0,
  hasMultipleFiles: multiFile,
);

void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory root;
  late List<String> romFolders;

  setUp(() async {
    db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    // A root file only counts as a copy in a format the system launches.
    for (final ext in ['sfc', 'm3u']) {
      await db.execute('INSERT INTO app_system_extensions VALUES (?, ?)', [
        'snes',
        ext,
      ]);
    }
    root = await Directory.systemTemp.createTemp('romm_link_');
    romFolders = [root.path];
  });

  tearDown(() async {
    await helper.tearDown();
    await root.delete(recursive: true);
  });

  Future<File> put(String folder, String name) async {
    final f = File(p.join(root.path, folder, name));
    await f.create(recursive: true);
    return f;
  }

  group('a board RomM 5.5 files under Arcade', () {
    // RomM 5.5 gives CPS2 the slug `arcade`; before NeoStation read the
    // folder it was scanned from, its games were downloaded into Arcade.
    const cps2 = SystemModel(
      id: 'cps2',
      folderName: 'cps2',
      realName: 'CP System II',
      iconImage: '',
      color: '#000000',
      folders: ['cps2'],
    );
    RommRom arcadeRom(String fsName, {String? fsSlug = 'cps2'}) =>
        RommRom.fromJson({
          'id': 9,
          'name': 'Board Game',
          'platform_id': 3,
          'platform_slug': 'arcade',
          'platform_fs_slug': ?fsSlug,
          'fs_name': fsName,
          'fs_name_no_ext': p.basenameWithoutExtension(fsName),
          'fs_extension': p.extension(fsName).replaceFirst('.', ''),
        });

    setUp(() async {
      await db.execute(
        "INSERT OR IGNORE INTO app_systems (id, folder_name) VALUES ('arc', 'arcade')",
      );
      for (final system in ['cps2', 'arc']) {
        await db.execute('INSERT INTO app_system_extensions VALUES (?, ?)', [
          system,
          'zip',
        ]);
      }
    });

    test('its copy in the CPS2 folder is found there', () async {
      await put('cps2', 'sf2.zip');
      final provider = _PinnedSystem(cps2);
      addTearDown(provider.dispose);

      final copy = await provider.findLocalCopy(
        arcadeRom('sf2.zip'),
        romFolders,
      );

      expect(copy?.system.folderName, 'cps2');
    });

    test('a copy downloaded into Arcade is still found', () async {
      await put('arcade', 'sf2.zip');
      final provider = _PinnedSystem(cps2);
      addTearDown(provider.dispose);

      final copy = await provider.findLocalCopy(
        arcadeRom('sf2.zip'),
        romFolders,
      );

      expect(copy?.system.folderName, 'arcade');
      expect(copy?.directory, p.join(root.path, 'arcade'));
      expect(
        await provider.isDownloaded(arcadeRom('sf2.zip'), romFolders),
        isTrue,
      );
    });

    test('nothing in either folder is no copy', () async {
      final provider = _PinnedSystem(cps2);
      addTearDown(provider.dispose);

      expect(
        await provider.findLocalCopy(arcadeRom('sf2.zip'), romFolders),
        isNull,
      );
    });

    test(
      'a ROM of another arcade folder is not looked for in Arcade',
      () async {
        // A RomM 5.4 MAME folder also has the slug `arcade`; its games have
        // always resolved to Arcade, so there is no second place to look.
        await put('arcade', 'sf2.zip');
        final provider = _PinnedSystem(cps2);
        addTearDown(provider.dispose);

        expect(
          await provider.findLocalCopy(
            arcadeRom('sf2.zip', fsSlug: 'mame'),
            romFolders,
          ),
          isNull,
        );
      },
    );
  });

  group('findLocalCopy', () {
    test(
      'a root file in a format the system does not launch is no copy',
      () async {
        // An archive kept after a failed install, say: it is not the game.
        await put('snes', 'a.zip');
        final provider = _PinnedSystem(_snes);
        addTearDown(provider.dispose);
        expect(
          await provider.findLocalCopy(_rom(1, 'a.zip'), romFolders),
          isNull,
        );
      },
    );

    test('returns the directory and on-disk name of a matching file', () async {
      await put('snes', 'Chrono Trigger (USA).sfc');
      final provider = _PinnedSystem(_snes);

      final copy = await provider.findLocalCopy(
        _rom(7, 'Chrono Trigger (USA).sfc'),
        romFolders,
      );

      expect(copy, isNotNull);
      expect(copy!.system.folderName, 'snes');
      expect(copy.directory, p.join(root.path, 'snes'));
      expect(copy.filename, 'Chrono Trigger (USA).sfc');
      expect(copy.romname, 'Chrono Trigger (USA)');
    });

    test('agrees with isDownloaded', () async {
      await put('snes', 'a.sfc');
      final provider = _PinnedSystem(_snes);
      final present = _rom(1, 'a.sfc');
      final absent = _rom(2, 'b.sfc');

      expect(await provider.isDownloaded(present, romFolders), isTrue);
      expect(await provider.findLocalCopy(present, romFolders), isNotNull);
      expect(await provider.isDownloaded(absent, romFolders), isFalse);
      expect(await provider.findLocalCopy(absent, romFolders), isNull);
    });

    test('finds a copy under a folder alias', () async {
      await put('sfc', 'a.sfc');
      final provider = _PinnedSystem(_snes);

      final copy = await provider.findLocalCopy(_rom(1, 'a.sfc'), romFolders);

      expect(copy?.directory, p.join(root.path, 'sfc'));
      expect(
        copy?.system.folderName,
        'snes',
        reason: 'the mapping is keyed by the canonical folder, not the alias',
      );
    });

    test('finds a multi-disc game by its playlist', () async {
      await put('snes', 'Game (USA).m3u');
      final provider = _PinnedSystem(_snes);

      final copy = await provider.findLocalCopy(
        _rom(1, 'Game (USA)', multiFile: true),
        romFolders,
      );

      expect(copy?.filename, 'Game (USA).m3u');
    });

    // #907: ES-DE keeps a multi-disc game in a folder named like its
    // playlist, `Game (USA).m3u/`, with the playlist and discs inside. RomM
    // reads that folder as one multi-file ROM whose fsName is the folder's.
    test('finds an ES-DE folder named like its playlist (#907)', () async {
      await put('snes', p.join('Game (USA).m3u', 'Game (USA).m3u'));
      await put('snes', p.join('Game (USA).m3u', 'Game (USA) (Disc 1).sfc'));
      await put('snes', p.join('Game (USA).m3u', 'Game (USA) (Disc 2).sfc'));
      final provider = _PinnedSystem(_snes);
      final rom = _rom(1, 'Game (USA).m3u', multiFile: true);

      final copy = await provider.findLocalCopy(rom, romFolders);

      expect(copy?.filename, 'Game (USA).m3u');
      expect(copy?.directory, p.join(root.path, 'snes', 'Game (USA).m3u'));
      expect(await provider.isDownloaded(rom, romFolders), isTrue);
    });

    test('a memoised copy is reused while the file is still there', () async {
      final file = await put('snes', 'a.sfc');
      final provider = _PinnedSystem(_snes);
      final rom = _rom(1, 'a.sfc');

      expect(await provider.isDownloadedCached(rom, romFolders), isTrue);
      final copy = await provider.findLocalCopy(rom, romFolders);
      expect(copy, isNotNull);
      expect(copy!.filename, 'a.sfc');
      expect(file.existsSync(), isTrue);

      provider.invalidateDownloadedCache();
      await file.delete();
      expect(
        await provider.findLocalCopy(rom, romFolders),
        isNull,
        reason: 'invalidation drops the copy along with the flag',
      );
      expect(await provider.isDownloadedCached(rom, romFolders), isFalse);
    });

    test('a memoised copy whose file has gone is not handed out', () async {
      // This test used to assert the opposite — that the memo wins over the
      // disk — on the reasoning that the second look must not cost a probe.
      // That is how a game deleted in NeoStation between its tile rendering
      // and A being pressed got a permanent `auto` mapping row pointing at a
      // file that was not there, and a "linked" toast instead of a download.
      // Confirming a known path costs one stat; a wrong row nothing repairs
      // costs more.
      final file = await put('snes', 'a.sfc');
      final provider = _PinnedSystem(_snes);
      final rom = _rom(1, 'a.sfc');

      expect(await provider.isDownloadedCached(rom, romFolders), isTrue);
      await file.delete();

      expect(await provider.findLocalCopy(rom, romFolders), isNull);
      expect(
        await provider.isDownloadedCached(rom, romFolders),
        isFalse,
        reason: 'the stale badge goes with the stale copy',
      );
    });

    test('forgetting an unlinked local file drops its memo', () async {
      // `forgetLocalDownload` learns the rom id from the mapping row it
      // removes, so a local file the grid spotted but never linked has none —
      // and the early return on a null id left the memo in place.
      final file = await put('snes', 'a.sfc');
      final provider = _PinnedSystem(_snes);
      final rom = _rom(1, 'a.sfc');

      expect(await provider.isDownloadedCached(rom, romFolders), isTrue);
      await file.delete();
      await provider.forgetLocalDownload(romname: 'a', systemFolder: 'snes');

      expect(await provider.findLocalCopy(rom, romFolders), isNull);
    });

    test('a miss is not memoised as a copy', () async {
      final provider = _PinnedSystem(_snes);
      final rom = _rom(1, 'a.sfc');

      expect(await provider.isDownloadedCached(rom, romFolders), isFalse);
      await put('snes', 'a.sfc');

      expect(
        await provider.findLocalCopy(rom, romFolders),
        isNotNull,
        reason: 'only hits are memoised; a miss probes again',
      );
    });

    test('is null when the platform resolves to no local system', () async {
      await put('snes', 'a.sfc');
      final provider = _PinnedSystem(null);

      expect(
        await provider.findLocalCopy(_rom(1, 'a.sfc'), romFolders),
        isNull,
      );
    });
  });

  group('linkLocalCopy', () {
    test(
      'writes one row keyed by the on-disk name, then never again',
      () async {
        await put('snes', 'a.sfc');
        final provider = _PinnedSystem(_snes);
        final rom = _rom(42, 'a.sfc');
        final copy = (await provider.findLocalCopy(rom, romFolders))!;

        expect(
          await provider.linkLocalCopy(rom, copy),
          RommMappingWriteResult.written,
        );
        expect(await RommSaveMapRepository.getRommRomId('a.sfc', 'snes'), 42);
        expect(
          await RommSaveMapRepository.getRommRomId('a', 'snes'),
          42,
          reason:
              'resolvable from the extension-stripped GameModel.romname too',
        );

        expect(
          await provider.linkLocalCopy(rom, copy),
          RommMappingWriteResult.kept,
          reason: 'a second confirm is "already downloaded", not a rewrite',
        );
      },
    );

    test('never overwrites a row that points elsewhere', () async {
      await put('snes', 'a.sfc');
      await RommSaveMapRepository.putMapping(
        source: RommLinkSource.download,
        romname: 'a.sfc',
        systemFolder: 'snes',
        rommRomId: 1,
      );
      final provider = _PinnedSystem(_snes);
      final rom = _rom(2, 'a.sfc');
      final copy = (await provider.findLocalCopy(rom, romFolders))!;

      expect(
        await provider.linkLocalCopy(rom, copy),
        RommMappingWriteResult.kept,
      );
      expect(await RommSaveMapRepository.getRommRomId('a.sfc', 'snes'), 1);
    });
  });

  group('importMetadataIfMissing', () {
    // Renamed: there are two gates now, not one. The row write and the artwork
    // import overwrite different things — `saveGameMetadata` is a whole-row
    // writer that replaces a curated row, and `_saveRommMedia` overwrites the
    // asset and deletes its other extensions — so a single "has a metadata
    // row" gate ran both or neither. A game scraped by ScreenScraper but
    // carrying no metadata row used to lose its art to an A press.
    test('leaves curated metadata alone when a row already exists', () async {
      await put('snes', 'a.sfc');
      await ScraperRepository.saveGameMetadata({
        'filename': 'a.sfc',
        'real_name': 'Curated by hand',
      }, 'snes');
      final provider = _PinnedSystem(_snes);
      final rom = _rom(1, 'a.sfc');
      final copy = (await provider.findLocalCopy(rom, romFolders))!;

      // The call may still run the media half — this fixture has no artwork on
      // disk — so the return value is not what is under test here. What must
      // hold is that the row is untouched.
      await provider.importMetadataIfMissing(rom, copy, FileProvider());

      final row = await ScraperRepository.getGameMetadata('snes', 'a.sfc');
      expect(
        row?['real_name'],
        'Curated by hand',
        reason: 'the metadata gate is the row, and the row exists',
      );
    });
  });

  group('Switch multi-file bundle folders with dlc/ and update/', () {
    const sw = SystemModel(
      id: 'switch',
      folderName: 'switch',
      realName: 'Nintendo Switch',
      iconImage: '',
      color: '#000000',
      folders: ['switch', 'Nintendo Switch'],
    );

    RommRom switchRom(int id, String fsName) => RommRom(
      id: id,
      name: fsName,
      platformId: 2,
      platformSlug: 'switch',
      fsName: fsName,
      fsNameNoExt: fsName,
      fsExtension: '',
      fsSizeBytes: 0,
      hasMultipleFiles: true,
    );

    setUp(() async {
      for (final ext in ['nsp', 'nsz', 'xci', 'xcz']) {
        await db.execute('INSERT INTO app_system_extensions VALUES (?, ?)', [
          'switch',
          ext,
        ]);
      }
    });

    test('recognizes pre-existing <Game>/<rom>.nsp alongside dlc/ and update/ subfolders', () async {
      await put('switch', p.join('Mario', 'game.nsp'));
      await put('switch', p.join('Mario', 'dlc', 'booster.nsp'));
      await put('switch', p.join('Mario', 'update', 'v1.2.nsp'));
      final provider = _PinnedSystem(sw);
      addTearDown(provider.dispose);
      final rom = switchRom(101, 'Mario');

      final copy = await provider.findLocalCopy(rom, romFolders);

      expect(copy, isNotNull);
      expect(copy!.directory, p.join(root.path, 'switch', 'Mario'));
      expect(copy.filename, 'game.nsp');
      expect(copy.nestedPath, isNull);
      expect(await provider.isDownloaded(rom, romFolders), isTrue);

      expect(
        await provider.linkLocalCopy(rom, copy),
        RommMappingWriteResult.written,
      );
      expect(
        await RommSaveMapRepository.getRommRomId('game.nsp', 'switch'),
        101,
      );
    });

    test(
      'picks base ROM over sibling update/DLC tagged or Title-ID files',
      () async {
        await put('switch', p.join('Zelda', 'A_Update [01007EF00011E800].nsp'));
        await put('switch', p.join('Zelda', 'A_DLC [DLC].nsp'));
        await put('switch', p.join('Zelda', 'Z_Base [01007EF00011E000].nsp'));
        final provider = _PinnedSystem(sw);
        addTearDown(provider.dispose);

        final copy = await provider.findLocalCopy(
          switchRom(102, 'Zelda'),
          romFolders,
        );

        expect(copy?.filename, 'Z_Base [01007EF00011E000].nsp');
      },
    );

    test(
      'does not treat a dlc/update-only folder as a downloaded game',
      () async {
        await put('switch', p.join('Metroid', 'dlc', 'pack.nsp'));
        await put('switch', p.join('Metroid', 'update', 'v1.1.nsp'));
        await put(
          'switch',
          p.join('Metroid', 'Metroid [01007EF00011E800].nsp'),
        );
        final provider = _PinnedSystem(sw);
        addTearDown(provider.dispose);

        expect(
          await provider.findLocalCopy(switchRom(103, 'Metroid'), romFolders),
          isNull,
        );
      },
    );

    test(
      'ignores a bundle folder whose install record belongs to another ROM',
      () async {
        await put('switch', p.join('Kirby', 'game.nsp'));
        final manifest = await put(
          'switch',
          p.join('Kirby', '.romm_installed'),
        );
        await manifest.writeAsString('# romm-rom-id: 999\ngame.nsp\n');
        final provider = _PinnedSystem(sw);
        addTearDown(provider.dispose);

        expect(
          await provider.findLocalCopy(switchRom(104, 'Kirby'), romFolders),
          isNull,
        );
      },
    );

    test('recorded nested lookup prefers a match outside dlc/ over a same-named file inside dlc/', () async {
      await put('switch', p.join('Pikmin', 'dlc', 'base.nsp'));
      await put('switch', p.join('Pikmin', 'base', 'base.nsp'));
      await RommSaveMapRepository.putMapping(
        source: RommLinkSource.download,
        romname: 'base.nsp',
        systemFolder: 'switch',
        rommRomId: 105,
        fsName: 'Pikmin',
      );
      final provider = _PinnedSystem(sw);
      addTearDown(provider.dispose);

      final copy = await provider.findLocalCopy(
        switchRom(105, 'Pikmin'),
        romFolders,
      );

      expect(copy?.filename, 'base.nsp');
      expect(
        copy?.nestedPath,
        p.join(root.path, 'switch', 'Pikmin', 'base', 'base.nsp'),
      );
    });
  });
}
