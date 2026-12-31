import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/core_emulator_model.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/retroarch_config_model.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/game_repository.dart';
import 'package:neostation/sync/engine/game_save_layout.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/system_aliases.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/sync/save_layout_gatherer.dart';
import 'package:neostation/utils/retroarch_core.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';
import 'support/memory_sync_record_store.dart';

void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory tmp;
  late RetroArchConfig config;
  String? launchId;
  var launchLookups = 0;

  String at(String relative) => p.joinAll([tmp.path, ...relative.split('/')]);
  File write(String relative, [String text = 'x', DateTime? time]) {
    final file = File(at(relative))
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
    if (time != null) file.setLastModifiedSync(time);
    return file;
  }

  GameModel gameOf(String rom, {String system = 'md', String? romPath}) =>
      GameModel(
        romname: rom,
        realname: rom,
        name: rom,
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '',
        rating: 0,
        romPath: romPath ?? '/roms/megadrive/$rom',
        systemFolderName: system,
      );

  Future<void> addRom(
    String system,
    String filename, {
    bool hidden = false,
    String? titleId,
  }) => db.execute(
    'INSERT INTO user_roms (filename, rom_path, app_system_id, is_hidden, '
    'title_id) VALUES (?, ?, ?, ?, ?)',
    [filename, '/roms/$system/$filename', system, hidden ? 1 : 0, titleId],
  );

  SaveLayoutGatherer gatherer({
    SyncRecordStore? store,
    SyncConnection? connection,
    Future<RetroArchConfig> Function()? retroArchConfig,
    bool launchFails = false,
    bool? ignoreCase,
  }) => SaveLayoutGatherer(
    foldersIgnoreCase: ignoreCase,
    store: store,
    connection: connection,
    retroArchConfig: retroArchConfig ?? () async => config,
    launchEmulatorId: (_, _) async {
      launchLookups++;
      if (launchFails) throw StateError('no platform');
      return launchId;
    },
  );

  void useConfig({
    bool read = true,
    bool byCore = false,
    bool byContent = false,
    String? saves,
    String? system,
  }) => config = RetroArchConfig(
    configPath: '',
    savefileDirectory: saves ?? at('saves'),
    savestateDirectory: at('states'),
    systemDirectory: system,
    sortSavefilesByCore: byCore,
    sortSavefilesByContent: byContent,
    settingsRead: read,
    hasSortSavefilesByCore: read,
    hasSortSavestatesByCore: read,
  );

  setUp(() async {
    db = await helper.setUp();
    tmp = await Directory.systemTemp.createTemp('save_layout_gatherer_');
    Directory(at('saves')).createSync();
    Directory(at('states')).createSync();
    useConfig();
    launchId = 'md.ra.picodrive';
    launchLookups = 0;
    await db.execute(
      "INSERT INTO app_os (id, name) VALUES (1, '${SqliteService.getCurrentOs()}')",
    );
    for (final (id, sync) in [
      ('md', '"sync": true'),
      ('genesis', '"sync": true'),
      ('ps2', '"sync": true'),
      ('dc', '"sync": true'),
      ('gba', '"sync": true'),
      ('steam', '"sync": false'),
    ]) {
      await db.execute(
        'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
        'VALUES (?, ?, ?, ?)',
        [
          id,
          id,
          id,
          '{$sync, "android_sync_folder": ["{SYNC_DIR}"], '
              '"windows_sync_folder": ["{SYNC_DIR}"], '
              '"linux_sync_folder": ["{SYNC_DIR}"], '
              '"macos_sync_folder": ["{SYNC_DIR}"]}',
        ],
      );
    }
    for (final (system, name) in [
      ('md', 'megadrive'),
      ('genesis', 'Sega Genesis'),
      ('gba', 'Game Boy Advance'),
    ]) {
      await db.execute(
        'INSERT INTO app_system_folders (system_id, folder_name) '
        'VALUES (?, ?)',
        [system, name],
      );
    }
    for (final (system, extension) in [
      ('md', 'MD'),
      ('genesis', 'gen'),
      ('gba', 'gba'),
      ('ps2', 'iso'),
    ]) {
      await db.execute(
        'INSERT INTO app_system_extensions (system_id, extension) '
        'VALUES (?, ?)',
        [system, extension],
      );
    }
    for (final (system, id, name, standalone, core) in [
      (
        'md',
        'md.ra.picodrive',
        'RetroArch Picodrive',
        0,
        'picodrive_libretro_android.so',
      ),
      (
        'genesis',
        'genesis.ra.blastem',
        'RetroArch BlastEm',
        0,
        'blastem_libretro.so',
      ),
      ('gba', 'gba.ra.mgba', 'RetroArch mGBA', 0, 'mgba_libretro.so'),
      ('md', 'md.standalone', 'Standalone MD', 1, null),
      ('ps2', 'ps2.ra.lrps2', 'RetroArch LRPS2', 0, 'pcsx2_libretro.so'),
    ]) {
      await db.execute(
        'INSERT INTO app_emulators (system_id, os_id, name, '
        'unique_identifier, is_standalone, core_filename) '
        'VALUES (?, 1, ?, ?, ?, ?)',
        [system, name, id, standalone, core],
      );
    }
    await addRom('md', 'Sonic.md');
    await addRom('genesis', 'Sonic 2.gen', hidden: true);
    await addRom('gba', 'Sonic Advance.gba');
    await addRom('ps2', 'Game.iso', titleId: 'SLUS-1');
  });

  tearDown(() async {
    await helper.tearDown();
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['-R', 'u+rwx', tmp.path]);
    }
    await tmp.delete(recursive: true);
  });

  group('the library', () {
    test('has the games of a console\'s two ids, hidden ones too', () async {
      final rows = await GameRepository.getSaveLibraryRows(
        systemsCountingAs('md'),
      );
      expect(
        {for (final r in rows) (r.filename, r.systemFolder)},
        {('Sonic.md', 'md'), ('Sonic 2.gen', 'genesis')},
      );
      expect(rows.first.extensions, {'md'});
      expect(rows.last.extensions, {'gen'});
    });

    test(
      'has the title id, and asks for a system in any letter case',
      () async {
        final rows = await GameRepository.getSaveLibraryRows(['PS2']);
        expect(rows.single.titleId, 'SLUS-1');
        expect(await GameRepository.getSaveLibraryRows([]), isEmpty);
        expect(await GameRepository.getSaveLibraryRows(['none']), isEmpty);
      },
    );

    test('names a hidden game\'s save as that game\'s', () async {
      final layout = await gatherer().gather(gameOf('Sonic.md'));
      final hidden = layout.facts.library.singleWhere(
        (g) => g.romFileName == 'Sonic 2.gen',
      );
      expect(
        identifySave(
          const SaveFile('saves/Sonic 2.srm'),
          system: 'md',
          games: layout.facts.library,
        ),
        GameSaveIdentity(hidden.key, SaveKind.save, '.srm'),
      );
      expect(layout.saveFileOf(at('saves/Sonic 2.srm')), isNull);
      expect(layout.facts.game, same(layout.facts.library.first));
    });

    test('of 10,000 games is read whole', () async {
      await db.transaction((txn) async {
        for (var i = 0; i < 10000; i++) {
          await txn.rawInsert(
            'INSERT INTO user_roms (filename, rom_path, app_system_id) '
            'VALUES (?, ?, ?)',
            ['Some Game $i.gba', '/roms/gba/$i.gba', 'gba'],
          );
        }
      });
      final rows = await GameRepository.getSaveLibraryRows(['gba']);
      expect(rows, hasLength(10001));
      expect(saveGamesOf(rows), hasLength(10001));
    });
  });

  group('never throws', () {
    Future<void> tellsNothing(
      SaveLayoutGatherer gatherer, [
      GameModel? game,
    ]) async {
      final layout = await gatherer.gather(game ?? gameOf('Sonic.md'));
      expect(layout.gap, SaveLayoutGap.couldNotTell);
      expect(layout.folders, isEmpty);
      expect(
        layout.newSavePath(
          GameSaveIdentity(layout.facts.game.key, SaveKind.save, '.srm'),
        ),
        isNull,
      );
    }

    test('a launch emulator lookup that fails', () async {
      await tellsNothing(gatherer(launchFails: true));
    });

    test('settings that fail to load', () async {
      await tellsNothing(
        gatherer(retroArchConfig: () async => throw StateError('no')),
      );
    });

    test('a table that can\'t be read', () async {
      await db.execute('DROP TABLE user_custom_save_folders');
      await tellsNothing(gatherer());
    });

    test('a system that isn\'t known, or none', () async {
      await tellsNothing(gatherer(), gameOf('Sonic.md', system: 'nope'));
    });

    test('a record that can\'t be read: no recorded names', () async {
      final store = MemorySyncRecordStore()..failNext();
      final layout = await gatherer(
        store: store,
        connection: SyncConnection.romm(),
      ).gather(gameOf('Sonic.md'));
      expect(layout.gap, isNull);
      expect(layout.facts.recordedPaths, isEmpty);
    });
  });

  test('a system that doesn\'t sync says so, with no folders', () async {
    final layout = await gatherer().gather(gameOf('G.exe', system: 'steam'));
    expect(layout.gap, SaveLayoutGap.systemNotSynced);
    expect(layout.folders, isEmpty);
    expect(launchLookups, 0);
  });

  test('the launch emulator is looked up once', () async {
    await gatherer().gather(gameOf('Sonic.md'));
    expect(launchLookups, 1);
  });

  test('a standalone emulator: its own folder, set or not', () async {
    launchId = 'md.standalone';
    var layout = await gatherer().gather(gameOf('Sonic.md'));
    expect(layout.gap, SaveLayoutGap.standaloneFolderNotSet);

    await db.execute(
      'INSERT INTO user_custom_save_folders (system_folder_name, '
      'emulator_slug, folder_path) VALUES (?, ?, ?)',
      ['md', 'md.standalone', at('sa')],
    );
    layout = await gatherer().gather(gameOf('Sonic.md'));
    expect(layout.gap, isNull);
    // Not there (an unmounted card, say), and still listed.
    expect([for (final f in layout.folders) f.path], [at('sa')]);
  });

  test('a saves folder that isn\'t there stays in the list', () async {
    useConfig(saves: at('card/saves'));
    final layout = await gatherer().gather(gameOf('Sonic.md'));
    expect(
      [for (final f in layout.folders) f.path],
      [at('card/saves'), at('states')],
    );
  });

  test('own cores, other systems\' cores and folders: both ids of a console '
      'are its own', () async {
    final facts = (await gatherer().gather(gameOf('Sonic.md'))).facts;
    expect(facts.ownCores, {'picodrive', 'blastem'});

    // Its older names too.
    expect(facts.otherSystemsCores, {'mgba', 'parallel ps2', 'lrps2', 'pcsx2'});
    expect(
      facts.otherSystemsFolders,
      containsAll(['gba', 'game boy advance', 'ps2']),
    );
    expect(
      facts.otherSystemsFolders.intersection({
        'md',
        'megadrive',
        'genesis',
        'sega genesis',
      }),
      isEmpty,
    );
    expect(facts.contentDir, 'megadrive');
  });

  test('on Android the content folder is read from the ROM\'s SAF URI', () async {
    useConfig(byContent: true);
    final layout = await gatherer().gather(
      gameOf(
        'Sonic.md',
        romPath:
            'content://com.android.externalstorage.documents/tree/'
            'primary%3Aroms/document/primary%3Aroms%2FMega%20Drive%2FSonic.md',
      ),
    );
    expect(layout.facts.contentDir, 'Mega Drive');
    expect(
      layout.newSavePath(
        GameSaveIdentity(layout.facts.game.key, SaveKind.save, '.srm'),
      ),
      at('saves/Mega Drive/Sonic.srm'),
    );
  });

  group('what is on disk', () {
    Set<String> known(GameSaveLayout layout) => {
      for (final k in layout.facts.knownSaves)
        p.relative(k.path, from: tmp.path).replaceAll('\\', '/'),
    };

    test('is looked for only where the game\'s files may be', () async {
      for (final path in [
        'saves/Sonic.srm',
        'saves/megadrive/Sonic.srm',
        'saves/PicoDrive/Sonic.srm',
        'saves/megadrive/PicoDrive/Sonic.srm',
        'saves/Other/Sonic.srm',
        'saves/mGBA/Sonic.srm',
        'saves/Sonic 2.srm',
        'saves/PicoDrive/deep/Sonic.srm',
        'states/Sonic.state',
      ]) {
        write(path);
      }
      var layout = await gatherer().gather(gameOf('Sonic.md'));
      const places = {
        'saves/Sonic.srm',
        'saves/megadrive/Sonic.srm',
        'saves/PicoDrive/Sonic.srm',
        'saves/megadrive/PicoDrive/Sonic.srm',
        'states/Sonic.state',
      };
      expect(known(layout), places);
      expect(layout.facts.retroArch!.savesInUse, {
        '',
        'megadrive',
        'PicoDrive',
        'megadrive/PicoDrive',
      });
      // By core, a folder no other system has may be this game's core's.
      useConfig(byCore: true);
      layout = await gatherer().gather(gameOf('Sonic.md'));
      expect(known(layout), {...places, 'saves/Other/Sonic.srm'});
    });

    test('a link to a folder is a folder', () async {
      write('elsewhere/Sonic.srm');
      Link(at('saves/PicoDrive')).createSync(at('elsewhere'));
      final layout = await gatherer().gather(gameOf('Sonic.md'));
      expect(known(layout), {'saves/PicoDrive/Sonic.srm'});
    }, skip: Platform.isWindows);

    test('a folder that can\'t be listed makes it incomplete', () async {
      write('saves/PicoDrive/Sonic.srm');
      await Process.run('chmod', ['000', at('saves/PicoDrive')]);
      final layout = await gatherer().gather(gameOf('Sonic.md'));
      expect(layout.facts.knownSavesComplete, isFalse);
      expect(layout.gap, isNull);
    }, skip: Platform.isWindows);
  });

  group('settings not read, two copies', () {
    final old = DateTime.now().subtract(const Duration(days: 2));
    final connection = SyncConnection.romm();

    Future<List<EmulatorReads>> verdicts(SyncRecordStore? store) async {
      useConfig(read: false);
      write('saves/Sonic.srm', 'OLD', old);
      write('saves/megadrive/Sonic.srm', 'NEW');
      final layout = await gatherer(
        store: store,
        connection: connection,
      ).gather(gameOf('Sonic.md'));
      return [
        layout.readsOf(at('saves/Sonic.srm')),
        layout.readsOf(at('saves/megadrive/Sonic.srm')),
      ];
    }

    Future<SyncRecordStore> recorded(SyncRemote Function(int id) remote) async {
      final store = MemorySyncRecordStore();
      final item =
          (await store.createItem(at('saves/Sonic.srm')) as SyncItemOne).item;
      await store.saveRemote(connection, remote(item.id));
      return store;
    }

    const newest = [EmulatorReads.doesNotRead, EmulatorReads.reads];
    const neither = [EmulatorReads.unknown, EmulatorReads.unknown];

    test('no record: the newest', () async {
      expect(await verdicts(null), newest);
      expect(await verdicts(MemorySyncRecordStore()), newest);
    });

    test('the older one as last synced, or changed since', () async {
      for (final (text, expected) in [('OLD', newest), ('BEFORE', neither)]) {
        final store = await recorded(
          (id) => SyncRemote(
            itemId: id,
            provider: SyncRemote.romm,
            baseHash: md5.convert(text.codeUnits).toString().toUpperCase(),
          ),
        );
        expect(await verdicts(store), expected, reason: text);
      }
    });

    test('recorded with no hash: by its time and size', () async {
      final time = write(
        'saves/Sonic.srm',
        'OLD',
        old,
      ).lastModifiedSync().millisecondsSinceEpoch;
      for (final (size, fileTime, expected) in [
        (3, time, newest),
        (4, time, neither),
        (3, time - 5000, neither),
        (0, 0, neither),
      ]) {
        final store = await recorded(
          (id) => SyncRemote(
            itemId: id,
            provider: SyncRemote.romm,
            syncedFileSize: size,
            syncedFileTime: fileTime,
          ),
        );
        expect(await verdicts(store), expected, reason: '$size $fileTime');
      }
    });

    test('a record that can\'t be read tells nothing', () async {
      expect(await verdicts(_NoLookups()), neither);
    });
  });

  test('a gone save, and a gone card, come back as they were spelt, where '
      'letter case doesn\'t count', () async {
    final store = MemorySyncRecordStore();
    Future<void> record(String path, SaveIdentity identity) async {
      final item = (await store.createItem(path) as SyncItemOne).item;
      await store.setIdentity(item.id, identity);
    }

    final save = GameSaveIdentity(
      GameKey.stem('md', 'sonic'),
      SaveKind.save,
      '.srm',
    );
    const card = SharedCardIdentity('ps2', retroArchCardHome, 'mcd001.ps2');
    await record(at('saves/SONIC.Srm'), save);
    await record(at('saves/MCD001.ps2'), card);
    final all = gatherer(
      store: store,
      connection: SyncConnection.romm(),
      ignoreCase: true,
    );
    expect(
      (await all.gather(gameOf('Sonic.md'))).newSavePath(save),
      at('saves/SONIC.Srm'),
    );
    launchId = 'ps2.ra.lrps2';
    expect(
      (await all.gather(gameOf('Game.iso', system: 'ps2'))).newSavePath(card),
      at('saves/MCD001.ps2'),
    );
  });

  test('the card core: set up, not set up, or it can\'t be told', () async {
    launchId = 'ps2.ra.lrps2';
    Future<CardCore> core(String? system) async {
      useConfig(system: system);
      final layout = await gatherer().gather(gameOf('Game.iso', system: 'ps2'));
      return layout.facts.retroArch!.cardCore;
    }

    expect(await core(null), CardCore.notSetUp);
    Directory(at('system')).createSync();
    expect(await core(at('system')), CardCore.notSetUp);
    Directory(at('system/pcsx2')).createSync();
    expect(await core(at('system')), CardCore.setUp);
    if (!Platform.isWindows) {
      // On a card that isn't mounted.
      expect(await core('/mnt/no-such-card/system'), CardCore.unknown);
    }
  });

  group('launchRetroArchFor', () {
    LaunchEmulator launch(String id, {String? file}) => launchRetroArchFor(id, [
      CoreEmulatorModel(
        uniqueId: id,
        osId: 1,
        systemId: 'x',
        name: 'RetroArch Some Name',
        isStandalone: false,
        isDefault: false,
        isretroAchievementsCompatible: false,
        coreFilename: file,
      ),
    ]);
    RetroArchCore? core(String id, {String? file}) =>
        (launch(id, file: file) as LaunchRetroArch).core;

    test('names the core by its file, else by its id', () {
      expect(
        core('ps1.ra.x', file: 'pcsx_rearmed_libretro.so')!.libraryName,
        'PCSX-ReARMed',
      );
      expect(core('ps1.ra64.pcsx_rearmed')!.libraryName, 'PCSX-ReARMed');
      // The file decides: this id's core is another.
      expect(core('snes.ra.snes9x', file: 'nope_libretro.so'), isNull);
    });

    test('an emulator that is no core, and isn\'t listed: not known', () {
      expect(launchRetroArchFor('ps2.some.app', []), isA<LaunchNotKnown>());
    });
  });

  group('RetroArch\'s settings', () {
    final srm = GameSaveIdentity(
      GameKey.stem('md', 'sonic'),
      SaveKind.save,
      '.srm',
    );

    test(
      'are read afresh for each gather, whatever the app has kept',
      () async {
        final exe = write('ra/retroarch');
        await db.execute(
          'INSERT INTO user_emulator_config (emulator_unique_id, '
          'emulator_path, is_user_default) VALUES (?, ?, 1)',
          ['md.ra.picodrive', exe.path],
        );
        void settings(bool byContent) => write(
          'ra/retroarch.cfg',
          'savefile_directory = "${at('saves')}"\n'
              'sort_savefiles_enable = "false"\n'
              'sort_savefiles_by_content_enable = "$byContent"\n',
        );
        addTearDown(RetroArchConfigService().clearCache);
        final all = SaveLayoutGatherer(
          launchEmulatorId: (_, _) async => 'md.ra.picodrive',
        );
        settings(false);
        await RetroArchConfigService().getMergedConfig(forceRefresh: true);
        expect(
          (await all.gather(gameOf('Sonic.md'))).newSavePath(srm),
          at('saves/Sonic.srm'),
        );
        settings(true);
        expect(
          (await all.gather(gameOf('Sonic.md'))).newSavePath(srm),
          at('saves/megadrive/Sonic.srm'),
        );
      },
      skip: Platform.isMacOS || Platform.isWindows,
    );

    Future<(bool, bool)> elsewhere({String rom = 'Sonic.md'}) async {
      final ra = (await gatherer().gather(gameOf(rom))).facts.retroArch!;
      return (ra.savesElsewhere, ra.statesElsewhere);
    }

    test('are overridden by the core\'s, the content folder\'s and the '
        'game\'s files', () async {
      config = config.copyWith(configPath: at('ra/retroarch.cfg'));
      expect(await elsewhere(), (false, false));
      const byCore = 'sort_savefiles_enable = "true"';
      for (final (path, text, expected) in [
        ('PicoDrive/PicoDrive.cfg', byCore, (true, false)),
        ('PicoDrive/megadrive.cfg', byCore, (true, false)),
        ('PicoDrive/Sonic.cfg', byCore, (true, false)),
        ('PicoDrive/Sonic.cfg', 'savestate_directory = "/x"', (false, true)),
        ('PicoDrive/Sonic.cfg', 'savefile_directory = "/x"', (true, false)),
        (
          'PicoDrive/Sonic.cfg',
          'savefiles_in_content_dir = "true"\n'
              'sort_savestates_by_content_enable = "true"',
          (true, true),
        ),
        // The same as the settings; another game's; another core's.
        (
          'PicoDrive/Sonic.cfg',
          'sort_savefiles_enable = "false"\n'
              'savefile_directory = "${at('saves')}"',
          (false, false),
        ),
        ('PicoDrive/Sonic 2.cfg', byCore, (false, false)),
        ('BlastEm/Sonic.cfg', byCore, (false, false)),
      ]) {
        for (final folder in ['ra/config', 'config']) {
          final file = write('$folder/$path', text);
          expect(await elsewhere(), expected, reason: '$path: $text');
          file.deleteSync();
        }
      }
      // Where the settings say the overrides are, and only there.
      config = config.copyWith(overridesDirectory: at('mine'));
      write('config/PicoDrive/Sonic.cfg', byCore);
      expect(await elsewhere(), (false, false));
      write('mine/PicoDrive/Sonic.cfg', byCore);
      expect(await elsewhere(), (true, false));
    });

    test('are overridden, for a core whose name isn\'t known, by any '
        'core\'s but other systems\'', () async {
      launchId = 'md.ra.goosestation';
      await db.execute(
        "INSERT INTO app_emulators (system_id, os_id, name, "
        "unique_identifier, is_standalone, core_filename) VALUES "
        "('md', 1, 'RetroArch GooseStation', 'md.ra.goosestation', 0, "
        "'goosestation_libretro.so')",
      );
      const byCore = 'sort_savefiles_enable = "true"';
      final other = write('config/mGBA/Sonic.cfg', byCore);
      expect(await elsewhere(), (false, false));
      other.deleteSync();
      write('config/Blast 3m/Sonic.cfg', byCore);
      expect(await elsewhere(), (true, false));
    });

    test(
      'with no config folder set, an override beside the settings',
      () async {
        config = config.copyWith(configPath: at('ra/retroarch.cfg'));
        write('ra/BlastEm/Sonic.cfg', 'sort_savefiles_enable = "true"');
        expect(await elsewhere(), (false, false));
        write('ra/PicoDrive/Sonic.cfg', 'sort_savefiles_enable = "true"');
        expect(await elsewhere(), (true, false));
        // Set, and so only there.
        config = config.copyWith(overridesDirectory: at('mine'));
        expect(await elsewhere(), (false, false));
      },
    );

    test('beside settings whose folder can\'t be listed', () async {
      config = config.copyWith(configPath: at('ra/retroarch.cfg'));
      write('ra/PicoDrive/Sonic.cfg', 'savefile_directory = "/x"');
      await Process.run('chmod', ['311', at('ra')]);
      expect(await elsewhere(), (true, false));
      File(at('ra/PicoDrive/Sonic.cfg')).deleteSync();
      expect(await elsewhere(), (false, false));
    }, skip: Platform.isWindows);

    test('an override\'s folder is told, the game\'s before the core\'s, and '
        'its files are found there', () async {
      final core = write(
        'config/PicoDrive/PicoDrive.cfg',
        'savefile_directory = "${at('saves/gba')}"',
      );
      final srmPath = write('saves/gba/Sonic.srm').path;
      Future<GameSaveLayout> gathered() =>
          gatherer().gather(gameOf('Sonic.md'));
      var layout = await gathered();
      expect(layout.facts.retroArch!.savesMovedTo, {at('saves/gba')});
      expect(layout.facts.retroArch!.statesMovedTo, isEmpty);
      expect([for (final k in layout.facts.knownSaves) k.path], [srmPath]);
      expect(layout.readsOf(srmPath), EmulatorReads.reads);
      expect(layout.newSavePath(srm), srmPath);

      write(
        'config/PicoDrive/Sonic.cfg',
        'savefile_directory = "${at('saves/mine')}"\n'
            'savestate_directory = "${at('states/gba')}"',
      );
      write('states/gba/Sonic.state');
      layout = await gathered();
      expect(layout.facts.retroArch!.savesMovedTo, {at('saves/mine')});
      expect(layout.facts.retroArch!.statesMovedTo, {at('states/gba')});
      expect(layout.readsOf(srmPath), EmulatorReads.doesNotRead);
      expect(layout.readsOf(at('states/gba/Sonic.state')), EmulatorReads.reads);

      // With no override, the namesake is another system's.
      core.deleteSync();
      File(at('config/PicoDrive/Sonic.cfg')).deleteSync();
      expect((await gathered()).readsOf(srmPath), EmulatorReads.doesNotRead);
    });

    test('without a sort key: that kind\'s sorting isn\'t read', () async {
      for (final (keys, saves, states) in [
        ('', false, false),
        ('sort_savefiles_enable = "false"', true, false),
        ('sort_savestates_enable = "true"', false, true),
        (
          'sort_savefiles_enable = "true"\nsort_savestates_enable = "false"',
          true,
          true,
        ),
        ('sort_savefiles_enable = "1"', false, false),
        // Longer keys, and a value we can't read.
        (
          'sort_savefiles_by_content_enable = "false"\n'
              'sort_savestates_enable = ""',
          false,
          false,
        ),
      ]) {
        final cfg = write(
          'cfg/retroarch.cfg',
          'savefile_directory = "${at('saves')}"\n'
              'savestate_directory = "${at('states')}"\n$keys\n',
        );
        final read = await RetroArchConfigService().parseConfig(cfg.path);
        // What the app has always gone by.
        expect(read.settingsRead, isTrue);
        expect(read.sortSavefilesByCore, keys.contains('files_enable = "true'));
        expect(
          read.sortSavestatesByCore,
          keys.contains('states_enable = "true'),
        );
        final kept = RetroArchConfig.fromJson(read.toJson());
        for (final config in [read, kept, read.copyWith()]) {
          expect(
            [config.hasSortSavefilesByCore, config.hasSortSavestatesByCore],
            [saves, states],
            reason: keys,
          );
        }
        config = read;
        final ra = (await gatherer().gather(gameOf('Sonic.md')))
            .facts
            .retroArch!;
        expect(
          [ra.savesSortingRead, ra.statesSortingRead],
          [saves, states],
          reason: keys,
        );
      }
      // The disk then tells: as with no settings at all.
      config = config.copyWith(
        hasSortSavefilesByCore: false,
        hasSortSavestatesByCore: true,
      );
      Future<String?> place() async =>
          (await gatherer().gather(gameOf('Sonic.md'))).newSavePath(srm);
      expect(await place(), isNull);
      write('saves/PicoDrive/x.srm');
      expect(await place(), at('saves/PicoDrive/Sonic.srm'));
      final old = write('saves/Sonic.srm', 'OLD', DateTime(2020));
      final now = write('saves/PicoDrive/Sonic.srm');
      final layout = await gatherer().gather(gameOf('Sonic.md'));
      expect(layout.readsOf(old.path), EmulatorReads.doesNotRead);
      expect(layout.readsOf(now.path), EmulatorReads.reads);
    });

    test('that can\'t be told to be overridden or not: both may be', () async {
      write('config/PicoDrive/x.cfg');
      await Process.run('chmod', ['000', at('config')]);
      expect(await elsewhere(), (true, true));
      await Process.run('chmod', ['755', at('config')]);
    }, skip: Platform.isWindows);

    test('say whether saves go beside the content, and where overrides '
        'are', () async {
      final file = write(
        'ra/retroarch.cfg',
        'savefiles_in_content_dir = "true"\n'
            'rgui_config_directory = "/overrides"\n',
      );
      final read = await RetroArchConfigService().parseConfig(file.path);
      expect(read.savefilesInContentDir, isTrue);
      expect(read.savestatesInContentDir, isFalse);
      expect(read.overridesDirectory, '/overrides');
    });

    test('that keep saves beside the content', () async {
      config = config.copyWith(savefilesInContentDir: true);
      expect(await elsewhere(), (true, false));
      config = config.copyWith(
        savefilesInContentDir: false,
        savestatesInContentDir: true,
      );
      expect(await elsewhere(), (false, true));
    });
  });

  test('a renamed core\'s older folder, where it is the one in use', () async {
    await db.execute(
      "INSERT INTO app_emulators (system_id, os_id, name, "
      "unique_identifier, is_standalone, core_filename) VALUES "
      "('md', 1, 'RetroArch LRPS2', 'md.ra.pcsx2', 0, 'pcsx2_libretro.so')",
    );
    launchId = 'md.ra.pcsx2';
    Future<List<Set<String>>> older() async {
      final ra = (await gatherer(ignoreCase: false).gather(gameOf('Sonic.md')))
          .facts
          .retroArch!;
      return [ra.savesUnderOtherName, ra.statesUnderOtherName];
    }

    for (final read in [true, false]) {
      useConfig(read: read, byCore: true);
      // Nothing in it: no sign.
      Directory(at('saves/LRPS2')).createSync();
      expect(await older(), [isEmpty, isEmpty]);
      write('saves/pcsx2/x.srm');
      write('saves/megadrive/LRPS2/x.srm');
      write('states/LRPS2/x.state');
      expect(await older(), [
        {'pcsx2', 'megadrive/LRPS2'},
        {'LRPS2'},
      ]);
      write('saves/LRPS2/x.srm');
      expect(await older(), [
        {'LRPS2', 'megadrive/LRPS2'},
        {'LRPS2'},
      ]);
      // The present one is there, if empty: RetroArch has made it.
      Directory(at('saves/ParaLLEl PS2')).createSync();
      expect(await older(), [
        {'megadrive/LRPS2'},
        {'LRPS2'},
      ]);
      Directory(at('saves')).deleteSync(recursive: true);
      Directory(at('states')).deleteSync(recursive: true);
      Directory(at('saves')).createSync();
    }
    // Its overrides are under that name too.
    useConfig(byCore: true);
    write('config/LRPS2/Sonic.cfg', 'savefile_directory = "/x"');
    final ra = (await gatherer().gather(gameOf('Sonic.md'))).facts.retroArch!;
    expect(ra.savesElsewhere, isTrue);
  });

  group('a copy in a former place', () {
    final connection = SyncConnection.romm();

    Future<EmulatorReads> reads(
      String path, {
      String? synced,
      bool otherToo = false,
    }) async {
      useConfig(byCore: true);
      final file = write(path, 'PLAYED');
      if (otherToo) write('saves/PicoDrive/${p.basename(path)}');
      final store = MemorySyncRecordStore();
      if (synced != null) {
        final item = (await store.createItem(file.path) as SyncItemOne).item;
        await store.saveRemote(
          connection,
          SyncRemote(
            itemId: item.id,
            provider: SyncRemote.romm,
            baseHash: md5.convert(synced.codeUnits).toString(),
          ),
        );
      }
      final layout = await gatherer(
        store: store,
        connection: connection,
      ).gather(gameOf('Sonic.md'));
      return layout.readsOf(file.path);
    }

    test('counts unless it is as its last sync left it', () async {
      const path = 'saves/PCSX ReARMed/Sonic.srm';
      expect(await reads(path), EmulatorReads.unknown);
      expect(await reads(path, synced: 'BEFORE'), EmulatorReads.unknown);
      expect(await reads(path, synced: 'PLAYED'), EmulatorReads.doesNotRead);
      expect(
        await reads(path, synced: 'BEFORE', otherToo: true),
        EmulatorReads.doesNotRead,
      );
    });

    test('is asked of the record with the save\'s other copies, and nothing '
        'else is', () async {
      useConfig(byCore: true);
      write('saves/PicoDrive/Sonic.srm');
      write('saves/PicoDrive/Sonic.rtc');
      final store = _CountingLookups();
      final all = gatherer(store: store, connection: connection);
      await all.gather(gameOf('Sonic.md'));
      expect(store.asked, isEmpty);
      write('saves/PCSX ReARMed/Sonic.srm');
      await all.gather(gameOf('Sonic.md'));
      expect(store.asked, {
        at('saves/PicoDrive/Sonic.srm'),
        at('saves/PCSX ReARMed/Sonic.srm'),
      });
    });

    test(
      'changed, is the save only when written after the one there',
      () async {
        useConfig(byCore: true);
        final store = MemorySyncRecordStore();
        Future<void> synced(File file, String text) async {
          final item = (await store.createItem(file.path) as SyncItemOne).item;
          await store.saveRemote(
            connection,
            SyncRemote(
              itemId: item.id,
              provider: SyncRemote.romm,
              baseHash: md5.convert(text.codeUnits).toString(),
            ),
          );
        }

        // Spelt otherwise, and still the same save.
        final there = write(
          'saves/PicoDrive/SONIC.srm',
          'OURS',
          DateTime(2024),
        );
        final former = write('saves/PCSX ReARMed/Sonic.srm', 'PLAYED');
        await synced(there, 'OURS');
        await synced(former, 'OURS');
        for (final (year, expected) in [
          (2025, [EmulatorReads.reads, EmulatorReads.doesNotRead]),
          (2023, [EmulatorReads.doesNotRead, EmulatorReads.reads]),
        ]) {
          former.setLastModifiedSync(DateTime(year));
          final layout = await gatherer(
            store: store,
            connection: connection,
            ignoreCase: true,
          ).gather(gameOf('Sonic.md'));
          expect(
            [layout.readsOf(former.path), layout.readsOf(there.path)],
            expected,
            reason: '$year',
          );
        }
      },
    );

    test('is found with sorting off too', () async {
      useConfig();
      final file = write('saves/PCSX ReARMed/Sonic.srm');
      final layout = await gatherer().gather(gameOf('Sonic.md'));
      expect([for (final k in layout.facts.knownSaves) k.path], [file.path]);
    });
  });

  // Ours for the core until now, and real only until 2020.
  test('an older Mupen64Plus-Next folder counts when it holds more than our '
      'downloads', () async {
    await db.execute(
      "INSERT INTO app_emulators (system_id, os_id, name, "
      "unique_identifier, is_standalone, core_filename) VALUES "
      "('md', 1, 'RetroArch Mupen64Plus-Next GLES3', 'md.ra.mupen', 0, "
      "'mupen64plus_next_gles3')",
    );
    launchId = 'md.ra.mupen';
    useConfig(byCore: true);
    final connection = SyncConnection.romm();
    final store = MemorySyncRecordStore();
    const folder = 'saves/Mupen64Plus-Next GLES3';
    final other = write('$folder/Other.srm', 'DOWNLOADED');
    write('$folder/Other.srm.neosync.bak', 'kept');
    write('$folder/Other.state.png', 'thumbnail');
    final item = (await store.createItem(other.path) as SyncItemOne).item;
    await store.saveRemote(
      connection,
      SyncRemote(
        itemId: item.id,
        provider: SyncRemote.romm,
        baseHash: md5.convert('DOWNLOADED'.codeUnits).toString(),
      ),
    );
    final srm = GameSaveIdentity(
      GameKey.stem('md', 'sonic'),
      SaveKind.save,
      '.srm',
    );
    Future<String?> place() async => (await gatherer(
      store: store,
      connection: connection,
    ).gather(gameOf('Sonic.md'))).newSavePath(srm);
    expect(await place(), at('saves/Mupen64Plus-Next/Sonic.srm'));
    write('$folder/Other.srm', 'PLAYED');
    expect(await place(), at('$folder/Sonic.srm'));
    write('$folder/Other.srm', 'DOWNLOADED');
    write('$folder/Third.srm');
    expect(await place(), at('$folder/Sonic.srm'));
  });

  // exFAT under Linux: two spellings, one folder, listed under one of them.
  test('the core\'s folder in other letter case, where both are one', () async {
    useConfig(byCore: true);
    write('saves/Picodrive/Sonic.srm');
    write('saves/megadrive/x.srm');
    // Another core's: none of this one's concern.
    write('saves/Swanstation/x.srm');
    final rtc = GameSaveIdentity(
      GameKey.stem('md', 'sonic'),
      SaveKind.save,
      '.rtc',
    );
    for (final one in [false, true]) {
      final asked = <(String, String)>[];
      final layout = await SaveLayoutGatherer(
        retroArchConfig: () async => config,
        launchEmulatorId: (_, _) async => launchId,
        foldersIgnoreCase: false,
        isOneFolder: (a, b) async {
          asked.add((a, b));
          return one;
        },
      ).gather(gameOf('Sonic.md'));
      expect(asked, [(at('saves/Picodrive'), at('saves/PicoDrive'))]);
      final folder = one ? 'Picodrive' : 'PicoDrive';
      expect(layout.newSavePath(rtc), at('saves/$folder/Sonic.rtc'));
      expect(
        layout.readsOf(at('saves/Picodrive/Sonic.srm')),
        one ? EmulatorReads.reads : EmulatorReads.unknown,
      );
    }
    // Asked of the disk: here, two folders.
    if (Platform.isLinux) {
      final layout = await gatherer(ignoreCase: false)
          .gather(gameOf('Sonic.md'));
      expect(layout.facts.retroArch!.savesUnderOtherName, isEmpty);
    }
  });

  test('without the settings, the folders in use are told', () async {
    useConfig(read: false);
    write('saves/gba/x.srm');
    write('saves/PSP/x');
    Directory(at('saves/empty')).createSync();
    write('saves/PicoDrive/x.srm');
    write('states/x.state');
    final ra = (await gatherer().gather(gameOf('Sonic.md'))).facts.retroArch!;
    expect(ra.savesInUse, {'gba', 'PSP', 'PicoDrive'});
    expect(ra.statesInUse, {''});
  });

  test('without the settings, files we put in the folder itself are no sign '
      'of RetroArch', () async {
    useConfig(read: false);
    final connection = SyncConnection.romm();
    final store = MemorySyncRecordStore();
    Future<void> synced(
      File file, {
      String? hash,
      int size = 0,
      int time = 0,
    }) async {
      final item = (await store.createItem(file.path) as SyncItemOne).item;
      await store.saveRemote(
        connection,
        SyncRemote(
          itemId: item.id,
          provider: SyncRemote.romm,
          baseHash: hash,
          syncedFileSize: size,
          syncedFileTime: time,
        ),
      );
    }

    String hashOf(String text) => md5.convert(text.codeUnits).toString();
    final own = write('saves/Sonic.srm', 'OURS');
    final other = write('saves/Other.srm', 'OURS');
    write('saves/Other.srm.neosync.bak', 'kept');
    await synced(own, hash: hashOf('OURS'));
    // The hash isn't even looked at where size and time are as they were.
    await synced(
      other,
      hash: hashOf('SOMETHING'),
      size: 4,
      time: other.lastModifiedSync().millisecondsSinceEpoch,
    );
    final rtc = GameSaveIdentity(
      GameKey.stem('md', 'sonic'),
      SaveKind.save,
      '.rtc',
    );
    Future<(Set<String>, String?)> seen() async {
      final layout = await gatherer(
        store: store,
        connection: connection,
      ).gather(gameOf('Sonic.md'));
      expect(layout.readsOf(own.path), EmulatorReads.reads);
      return (layout.facts.retroArch!.savesInUse, layout.newSavePath(rtc));
    }

    void isSign((Set<String>, String?) seen) {
      expect(seen.$1, {''});
      expect(seen.$2, at('saves/Sonic.rtc'));
    }

    void isNone((Set<String>, String?) seen) {
      expect(seen.$1, isEmpty);
      expect(seen.$2, isNull);
    }

    isNone(await seen());
    write('saves/Other.srm', 'PLAYED');
    isSign(await seen());
    write('saves/Other.srm', 'OURS');
    await synced(other, hash: hashOf('OURS'));
    isNone(await seen());
    // Never synced; and the game's own, played.
    final third = write('saves/Third.srm');
    isSign(await seen());
    third.deleteSync();
    write('saves/Sonic.srm', 'PLAYED');
    isSign(await seen());
  });

  group('the look through RetroArch\'s folder itself', () {
    final connection = SyncConnection.romm();
    late _CountingLookups store;
    late _CountingFiles files;
    final md5Of = md5.convert('OURS'.codeUnits).toString();

    setUp(() {
      store = _CountingLookups();
      files = _CountingFiles();
      useConfig(read: false);
    });

    /// [count] files as last synced, their times as recorded or [moved].
    Future<void> synced(int count, {bool moved = false}) async {
      for (var i = 0; i < count; i++) {
        final file = write('saves/Other $i.srm', 'OURS');
        final item = (await store.createItem(file.path) as SyncItemOne).item;
        await store.saveRemote(
          connection,
          SyncRemote(
            itemId: item.id,
            provider: SyncRemote.romm,
            baseHash: md5Of,
            syncedFileSize: 4,
            syncedFileTime: moved
                ? 1
                : file.lastModifiedSync().millisecondsSinceEpoch,
          ),
        );
      }
    }

    Future<bool> shown({Duration limit = const Duration(minutes: 1)}) async {
      store.asked.clear();
      store.folders.clear();
      files.checked = files.hashed = 0;
      final layout = await SaveLayoutGatherer(
        store: store,
        connection: connection,
        files: files,
        lookLimit: limit,
        retroArchConfig: () async => config,
        launchEmulatorId: (_, _) async => launchId,
      ).gather(gameOf('Sonic.md'));
      return layout.facts.retroArch!.savesInUse.contains('');
    }

    test(
      'asks the record once, and reads no file of its synced time',
      () async {
        await synced(200);
        expect(await shown(), isFalse);
        expect(store.folders, [at('saves')]);
        expect(store.asked, isEmpty);
        expect([files.checked, files.hashed], [200, 0]);
        // One with no record tells before any is looked at.
        write('saves/Never.srm');
        expect(await shown(), isTrue);
        expect([files.checked, files.hashed], [0, 0]);
      },
    );

    test('reads those of another time, up to a limit', () async {
      const limit = SaveLayoutGatherer.maxFilesRead;
      await synced(limit, moved: true);
      expect(await shown(), isFalse);
      expect(files.hashed, limit);
      write('saves/Other 0.srm', 'PLAYED');
      expect(await shown(), isTrue);
      write('saves/Other 0.srm', 'OURS');
      // One more than may be read: whatever it is, not told.
      await synced(limit + 1, moved: true);
      expect(await shown(), isFalse);
      expect(files.hashed, limit);
    });

    test('goes by what was last read of a file the same since', () async {
      await synced(1, moved: true);
      final file = File(at('saves/Other 0.srm'));
      final item = (await store.findItem(file.path) as SyncItemOne).item;
      for (final (hash, isShown) in [(md5Of, false), ('played', true)]) {
        await store.setFileCheck(
          item.id,
          fileTime: file.lastModifiedSync().millisecondsSinceEpoch,
          fileSize: 4,
          fileHash: hash,
        );
        expect(await shown(), isShown);
        expect(files.hashed, 0);
      }
    });

    test('stops at its time limit: not told', () async {
      await synced(3, moved: true);
      write('saves/Other 0.srm', 'PLAYED');
      expect(await shown(), isTrue);
      expect(await shown(limit: Duration.zero), isFalse);
      expect([files.checked, files.hashed], [0, 0]);
    });

    test('a record that can\'t be read tells nothing', () async {
      await synced(1);
      write('saves/Never.srm');
      store.failFolders = true;
      expect(await shown(), isFalse);
    });

    test('is not made while a folder of a sorting is in use, or where its '
        'answer isn\'t used', () async {
      await synced(1);
      write('saves/Never.srm');
      for (final folder in ['PicoDrive', 'BlastEm', 'megadrive', 'mGBA']) {
        final other = write('saves/$folder/x.srm');
        expect(await shown(), isFalse, reason: folder);
        expect(store.folders, isEmpty, reason: folder);
        other.parent.deleteSync(recursive: true);
      }
      config = config.copyWith(savefilesInContentDir: true);
      await shown();
      expect(store.folders, isEmpty);
      useConfig();
      await shown();
      expect(store.folders, isEmpty);
      // An empty one, or one that is no sorting's, says nothing.
      useConfig(read: false);
      Directory(at('saves/PicoDrive')).createSync();
      write('saves/PSP/x');
      expect(await shown(), isTrue);
    });
  });

  test('a copy an override left behind, anywhere in RetroArch\'s folder, is '
      'told by its record', () async {
    final connection = SyncConnection.romm();
    final store = MemorySyncRecordStore();
    useConfig(byContent: true);
    final left = write('saves/megadrive/Sonic.srm', 'OURS');
    final item = (await store.createItem(left.path) as SyncItemOne).item;
    await store.saveRemote(
      connection,
      SyncRemote(
        itemId: item.id,
        provider: SyncRemote.romm,
        baseHash: md5.convert('OURS'.codeUnits).toString(),
      ),
    );
    write(
      'config/PicoDrive/Sonic.cfg',
      'savefile_directory = "${at('saves/gba')}"',
    );
    final real = write('saves/gba/megadrive/Sonic.srm', 'REAL');
    Future<List<EmulatorReads>> reads() async {
      final layout = await gatherer(
        store: store,
        connection: connection,
      ).gather(gameOf('Sonic.md'));
      return [layout.readsOf(left.path), layout.readsOf(real.path)];
    }

    expect(await reads(), [EmulatorReads.doesNotRead, EmulatorReads.reads]);
    left.writeAsStringSync('PLAYED');
    expect(await reads(), [EmulatorReads.unknown, EmulatorReads.unknown]);
  });

  test('saves moved by an override: our download in the folder itself is no '
      'proof, nor a record', () async {
    final connection = SyncConnection.romm();
    final store = MemorySyncRecordStore();
    final file = write('saves/Sonic.srm', 'OURS');
    final item = (await store.createItem(file.path) as SyncItemOne).item;
    final srm = GameSaveIdentity(
      GameKey.stem('md', 'sonic'),
      SaveKind.save,
      '.srm',
    );
    await store.setIdentity(item.id, srm);
    await store.saveRemote(
      connection,
      SyncRemote(
        itemId: item.id,
        provider: SyncRemote.romm,
        baseHash: md5.convert('OURS'.codeUnits).toString(),
      ),
    );
    write('config/PicoDrive/Sonic.cfg', 'savefile_directory = "/x"');
    Future<String?> place() async => (await gatherer(
      store: store,
      connection: connection,
    ).gather(gameOf('Sonic.md'))).newSavePath(srm);
    expect(await place(), isNull);
    write('saves/Sonic.srm', 'PLAYED');
    expect(await place(), file.path);
    file.deleteSync();
    expect(await place(), isNull);
  });

  test('a core\'s own folder is looked in, and those in it', () async {
    await db.execute(
      "INSERT INTO app_emulators (system_id, os_id, name, "
      "unique_identifier, is_standalone, core_filename) VALUES "
      "('md', 1, 'RetroArch FBNeo', 'md.ra.fbneo', 0, 'fbneo_libretro.so')",
    );
    launchId = 'md.ra.fbneo';
    for (final path in [
      'saves/fbneo/Sonic.fs',
      'saves/fbneo/nvram/Sonic.nv',
      'saves/FinalBurn Neo/fbneo/nvram/Sonic.cfg',
      'saves/fbneo/nvram/deep/Sonic.hi',
    ]) {
      write(path);
    }
    final layout = await gatherer().gather(gameOf('Sonic.md'));
    // By its real name alone: ours, FBNeo, is no core's.
    expect(layout.facts.ownCores, {'picodrive', 'finalburn neo', 'blastem'});
    expect(
      {for (final k in layout.facts.knownSaves) p.basename(k.path)},
      {'Sonic.fs', 'Sonic.nv', 'Sonic.cfg'},
    );
  });

  test(
    '5,000 files on disk and a library of 3,000: gathered and scanned',
    () async {
      await db.transaction((txn) async {
        for (var i = 0; i < 3000; i++) {
          await txn.rawInsert(
            'INSERT INTO user_roms (filename, rom_path, app_system_id) '
            'VALUES (?, ?, ?)',
            ['Some Game $i.md', '/roms/md/$i.md', 'md'],
          );
        }
      });
      for (var i = 0; i < 5000; i++) {
        write('saves/Some Game $i.srm');
      }
      write('saves/Sonic.srm');
      final layout = await gatherer().gather(gameOf('Sonic.md'));
      // Only the game's own file is kept of those listed.
      expect(layout.facts.knownSaves, hasLength(1));
      var kept = 0;
      for (final folder in layout.folders) {
        final scan = await IoLocalFileFacts().scan(folder.path);
        kept += scan.files
            .where((f) => layout.saveFileOf(f.path) != null)
            .length;
      }
      expect(kept, 1);
    },
  );
}

/// How many files were looked at, and read.
class _CountingFiles extends IoLocalFileFacts {
  int checked = 0, hashed = 0;
  @override
  Future<FileCheck> check(String path) {
    checked++;
    return super.check(path);
  }

  @override
  Future<FileHash> md5(String path) {
    hashed++;
    return super.md5(path);
  }
}

/// Which paths, and folders, the record was asked for.
class _CountingLookups extends MemorySyncRecordStore {
  final asked = <String>{};
  final folders = <String>[];
  bool failFolders = false;
  @override
  Future<List<({SyncItem item, SyncRemote? remote})>> remotesUnder(
    Iterable<String> folders,
    SyncConnection connection,
  ) {
    this.folders.addAll(folders);
    if (failFolders) throw const SyncRecordException('unreadable');
    return super.remotesUnder(folders, connection);
  }

  @override
  Future<SyncItemLookup> findItem(String path) {
    asked.add(path);
    return super.findItem(path);
  }
}

/// A record whose lookups by path fail.
class _NoLookups extends MemorySyncRecordStore {
  @override
  Future<SyncItemLookup> findItem(String path) =>
      throw SyncRecordException('unreadable');
}
