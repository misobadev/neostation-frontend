import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/sync/engine/neosync_identity_fields.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/retroarch_save_identity.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

/// Which save an upload to NeoSync is, told to the server beside today's
/// fields (NEO-388). The server keeps what it is told until an upload tells
/// it otherwise, so a save that can't be told must say nothing.

GameSaveIdentity _of(
  String system,
  String game,
  String suffix, [
  bool? state,
]) => GameSaveIdentity(
  GameKey.stem(system, game),
  state ?? false ? SaveKind.state : SaveKind.save,
  suffix,
);

/// What one upload was called with, its [identity] as it was told.
typedef _Upload = ({
  String name,
  String folder,
  String? type,
  SaveIdentity? identity,
  bool asked,
});

class _FakeNeoSync extends NeoSyncService {
  final uploads = <_Upload>[];

  @override
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async =>
      {'success': true, 'files': <NeoSyncFile>[]};

  @override
  Future<Map<String, dynamic>> syncFile(
    File file,
    String gameName, {
    String? customFilename,
    String? systemId,
    String? emulatorId,
    String? gameHash,
    bool? isState,
    String? scope,
    String? type,
    SyncDeadline? Function()? deadline,
    Future<SaveIdentity?> Function()? identity,
  }) async {
    uploads.add((
      name: p.basename(file.path),
      folder: p.basename(file.parent.path),
      type: type,
      identity: await identity?.call(),
      asked: identity != null,
    ));
    return {'success': true};
  }
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  group('the fields', () {
    test('are the system, the game, the kind and the suffix', () {
      expect(
        neoSyncIdentityFields(
          _of('snes', 'Chrono Trigger (USA)', '.srm'),
          type: 'save',
        ),
        {
          'identity_system': 'snes',
          'identity_game': 'chrono trigger (usa)',
          'identity_kind': 'save',
          'identity_suffix': '.srm',
        },
      );
      expect(
        neoSyncIdentityFields(
          _of('snes', 'Game', '.state.auto', true),
          type: 'state',
        )['identity_kind'],
        'state',
      );
    });

    test('name one of two systems that are one console', () {
      for (final (system, kept) in [
        ('md', 'genesis'),
        ('sfc', 'snes'),
        ('FC', 'nes'),
        ('md-hacks', 'md-hacks'),
      ]) {
        expect(
          neoSyncIdentityFields(
            _of(system, 'Game', '.srm'),
            type: 'save',
          )['identity_system'],
          kept,
        );
      }
    });

    test('are none for no identity, a shared card and a folder\'s file', () {
      for (final identity in [
        null,
        const SharedCardIdentity('ps2', retroArchCardHome, 'mcd001.ps2'),
        const FolderFileIdentity('gc.dolphin', 'usa/card a/game.gci'),
      ]) {
        for (final type in ['save', 'state', 'shared', 'custom']) {
          expect(neoSyncIdentityFields(identity, type: type), isEmpty);
        }
      }
    });

    test('are none for a save told as a state, or a state as a save: '
        'RetroArch can keep both in one folder', () {
      for (final (suffix, isState) in [
        ('.srm', true),
        ('_1.srm', true),
        ('.state', false),
        ('.state1', false),
        ('.state.auto', false),
      ]) {
        expect(
          neoSyncIdentityFields(
            _of('nes', 'Game', suffix, isState),
            type: isState ? 'state' : 'save',
          ),
          isEmpty,
          reason: '$suffix, state: $isState',
        );
      }
    });

    test('are none in a row NeoSync keeps by path, or of another kind', () {
      for (final type in ['shared', 'custom', 'state', 'SAVE', '']) {
        expect(
          neoSyncIdentityFields(_of('psx', 'Game', '_1.mcd'), type: type),
          isEmpty,
          reason: type,
        );
      }
      expect(
        neoSyncIdentityFields(_of('psx', 'Game', '.state', true), type: 'save'),
        isEmpty,
      );
    });
  });

  group('a library', () {
    final helper = DatabaseTestHelper();
    late DatabaseAdapter db;
    late Directory root;

    Future<void> system(String id, List<String> extensions) async {
      await db.execute(
        'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
        'VALUES (?, ?, ?, ?)',
        [
          id,
          id,
          id,
          '{"sync": true, "android_sync_folder": ["{SYNC_DIR}"], '
              '"windows_sync_folder": ["{SYNC_DIR}"], '
              '"linux_sync_folder": ["{SYNC_DIR}"], '
              '"macos_sync_folder": ["{SYNC_DIR}"]}',
        ],
      );
      for (final extension in extensions) {
        await db.execute(
          'INSERT INTO app_system_extensions (system_id, extension) '
          'VALUES (?, ?)',
          [id, extension],
        );
      }
    }

    Future<void> rom(String system, String name, {bool hidden = false}) =>
        db.execute(
          'INSERT INTO user_roms '
          '(app_system_id, filename, rom_path, is_hidden, cloud_sync_enabled) '
          'VALUES (?, ?, ?, ?, 1)',
          [system, name, '/roms/$system/$name', hidden ? 1 : 0],
        );

    Future<void> core(String system, String name, String file) => db.execute(
      'INSERT INTO app_emulators (system_id, os_id, name, core_filename) '
      'VALUES (?, 1, ?, ?)',
      [system, name, file],
    );

    setUp(() async {
      db = await helper.setUp();
      root = await Directory.systemTemp.createTemp('neosync_identity_');
      await system('nes', ['nes', 'zip']);
      await system('fc', ['nes', 'zip']);
      await system('gb', ['gb', 'zip']);
      await system('genesis', ['md']);
      await system('sms', ['sms']);
      await system('switch', ['nsp']);
      await db.execute('INSERT INTO app_os (id, name) VALUES (1, ?)', [
        SqliteService.getCurrentOs(),
      ]);
      await core('nes', 'RetroArch FCEUmm', 'fceumm_libretro.so');
      await core('fc', 'RetroArch FCEUmm', 'fceumm_libretro.so');
      await core('gb', 'RetroArch Gambatte', 'gambatte_libretro.so');
      for (final system in ['genesis', 'sms']) {
        await core(
          system,
          'RetroArch Genesis GX',
          'genesis_plus_gx_libretro.so',
        );
      }
    });

    tearDown(() async {
      await helper.tearDown();
      await root.delete(recursive: true);
    });

    /// What is told of the file at [path], under RetroArch's folder.
    Future<SaveIdentity?> ask(String path, {bool isState = false}) =>
        retroArchSaveIdentity(
          p.joinAll(['/ra/saves', ...path.split('/')]),
          root: '/ra/saves',
          isState: isState,
        );

    test('tells a game\'s saves and states by its ROM\'s name', () async {
      await rom('nes', 'Game v1.1 (USA).nes');

      expect(
        await ask('Game v1.1 (USA).srm'),
        _of('nes', 'game v1.1 (usa)', '.srm'),
      );
      expect(
        await ask('GAME V1.1 (usa).STATE1', isState: true),
        _of('nes', 'game v1.1 (usa)', '.state1', true),
      );
    });

    test('gives a save to the longest name, hidden games and the console\'s '
        'other system included', () async {
      await rom('nes', 'Game.nes');
      await rom('nes', 'Game_1.nes', hidden: true);
      await rom('fc', 'Game_2.nes');

      expect(await ask('Game.srm'), _of('nes', 'game', '.srm'));
      expect(await ask('Game_1.srm'), _of('nes', 'game_1', '.srm'));
      expect(await ask('Game_2.srm'), _of('nes', 'game_2', '.srm'));
      expect(await ask('Game_3.srm'), _of('nes', 'game', '_3.srm'));
    });

    test('knows the extensions of a system, however unusual', () async {
      await system('amiga', ['fs-uae']);
      await rom('amiga', 'Lemmings.fs-uae');

      expect(await ask('Lemmings.srm'), _of('amiga', 'lemmings', '.srm'));
    });

    test('says nothing for a save of no game', () async {
      await rom('nes', 'Game.nes');

      expect(await ask('Game II.srm'), isNull);
      expect(await ask('Game.state.png', isState: true), isNull);
      expect(await ask('Game.srm.neosync.bak'), isNull);
    });

    group('a name two consoles have', () {
      setUp(() async {
        await rom('nes', 'Tetris.nes');
        await rom('gb', 'Tetris.gb');
      });

      test('is told by the core\'s folder, the console\'s, or both', () async {
        final nes = _of('nes', 'tetris', '.srm');
        final gb = _of('gb', 'tetris', '.srm');
        for (final (path, identity) in [
          ('FCEUmm/Tetris.srm', nes),
          ('Gambatte/Tetris.srm', gb),
          ('gambatte/Tetris.srm', gb),
          ('gb/Tetris.srm', gb),
          ('fc/Tetris.srm', nes),
          ('gb/Gambatte/Tetris.srm', gb),
          ('USA/Gambatte/Tetris.srm', gb),
          // What a core keeps inside its folder isn't a console's name.
          ('FCEUmm/gb/Tetris.srm', nes),
        ]) {
          expect(await ask(path), identity, reason: path);
        }
      });

      test('is not told where nothing says which, or two folders '
          'disagree', () async {
        for (final path in [
          'Tetris.srm',
          'USA/Tetris.srm',
          'gb/FCEUmm/Tetris.srm',
          'Genesis Plus GX/Tetris.srm',
          // A core no system here lists: what is inside is still its own.
          'FB Alpha/gb/Tetris.srm',
          'fba/gb/Tetris.srm',
        ]) {
          expect(await ask(path), isNull, reason: path);
        }
      });

      test('is not told by a core that plays both', () async {
        await rom('genesis', 'Sonic.md');
        await rom('nes', 'Sonic.nes');
        // Ours is "Genesis GX": the folder has the name the core gives itself.
        expect(
          await ask('Genesis Plus GX/Sonic.srm'),
          _of('genesis', 'sonic', '.srm'),
        );

        await rom('sms', 'Sonic.sms');
        expect(await ask('Genesis Plus GX/Sonic.srm'), isNull);
        expect(
          await ask('sms/Genesis Plus GX/Sonic.srm'),
          _of('sms', 'sonic', '.srm'),
        );
      });
    });

    group('an arcade set two systems hold', () {
      setUp(() async {
        await system('cps1', ['zip']);
        await system('fbneo', ['zip']);
        await db.execute(
          'INSERT INTO app_system_folders (system_id, folder_name) '
          "VALUES ('fbneo', 'fba')",
        );
        await rom('cps1', 'sf2.zip');
        await rom('fbneo', 'sf2.zip');
        await rom('cps1', 'strider.zip');
      });

      test('is not told by a core\'s own folder that a system is named '
          'after', () async {
        expect(await ask('fba/sf2.fs'), isNull);
        // FB Alpha is a core no system here lists.
        expect(await ask('FB Alpha/fba/sf2.fs'), isNull);
        expect(await ask('fba/strider.fs'), _of('cps1', 'strider', '.fs'));
        expect(
          await ask('cps1/FB Alpha/fba/sf2.fs'),
          _of('cps1', 'sf2', '.fs'),
        );
      });
    });

    test('a game\'s folder named like a core is not the core\'s', () async {
      await system('ngp', ['ngp']);
      await core('ngp', 'RetroArch RACE', 'race_libretro.so');
      await rom('ngp', 'Sonic.ngp');
      await rom('genesis', 'Sonic.md');

      expect(await ask('RACE/Sonic.srm'), _of('ngp', 'sonic', '.srm'));
      expect(await ask('Race/Genesis Plus GX/Sonic.srm'), isNull);
    });

    test('a save left by another console\'s game, no longer in the library, '
        'is not this one\'s', () async {
      await rom('nes', 'Tetris.nes');

      expect(await ask('Gambatte/Tetris.srm'), isNull);
      expect(await ask('gb/Tetris.srm'), isNull);
      expect(await ask('FCEUmm/Tetris.srm'), _of('nes', 'tetris', '.srm'));
    });

    test('says nothing where one console has two files of the name: they may '
        'be two games', () async {
      await rom('nes', 'Game.nes');
      await rom('nes', 'Game.zip');
      await rom('nes', 'Other.nes');
      await rom('fc', 'Other.nes');

      expect(await ask('FCEUmm/Game.srm'), isNull);
      expect(await ask('FCEUmm/Other.srm'), isNull);
    });

    test('says nothing for a Switch game, told by title ids', () async {
      await rom('switch', 'Game.nsp');

      expect(await ask('Game.sav'), isNull);
    });

    test('a backslash in a name is no folder', () async {
      await rom('nes', 'Game.nes');

      expect(await ask(r'Disc\Game.srm'), isNull);
    }, skip: Platform.isWindows ? 'no file name there has one' : false);

    group('and a session in RetroArch:', () {
      late Directory saves;
      late Directory states;
      late _FakeNeoSync service;
      late NeoSyncProvider provider;

      GameModel game(String system, String name) => GameModel(
        romname: name,
        realname: name,
        name: 'A scraped title',
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '',
        rating: 0,
        romPath: '/roms/$system/$name',
        systemFolderName: system,
        cloudSyncEnabled: true,
      );

      setUp(() async {
        saves = await Directory(p.join(root.path, 'saves')).create();
        states = await Directory(p.join(root.path, 'states')).create();
        final retroArch = await Directory(p.join(root.path, 'retroarch'))
            .create();
        File(p.join(retroArch.path, 'retroarch.cfg')).writeAsStringSync(
          'savefile_directory = "${saves.path}"\n'
          'savestate_directory = "${states.path}"\n'
          'sort_savefiles_enable = "false"\n'
          'sort_savestates_enable = "false"\n',
        );
        await db.execute(
          'INSERT INTO user_emulator_config '
          '(emulator_unique_id, emulator_path, is_user_default) '
          'VALUES (?, ?, 1)',
          ['nes.ra.fceumm', p.join(retroArch.path, 'retroarch')],
        );
        RetroArchConfigService().clearCache();
        service = _FakeNeoSync();
        provider = NeoSyncProvider(service)..setAuthService(_SignedIn());
      });

      tearDown(() => RetroArchConfigService().clearCache());

      test('its save and its state are told', () async {
        await rom('nes', 'Game.nes');
        File(p.join(saves.path, 'Game.srm')).writeAsStringSync('save');
        File(p.join(states.path, 'Game.state')).writeAsStringSync('state');

        await provider.syncGameSavesAfterClose(game('nes', 'Game.nes'));

        expect(
          {for (final u in service.uploads) u.name: (u.type, u.identity)},
          {
            'Game.srm': ('save', _of('nes', 'game', '.srm')),
            'Game.state': ('state', _of('nes', 'game', '.state', true)),
          },
        );
      });

      // Today's sync finds a game's saves by name, in every core's folder.
      test('another console\'s save of the name, sent with it, is told as its '
          'own', () async {
        await rom('nes', 'Tetris.nes');
        await rom('gb', 'Tetris.gb');
        for (final core in ['FCEUmm', 'Gambatte']) {
          File(p.join(saves.path, core, 'Tetris.srm'))
            ..createSync(recursive: true)
            ..writeAsStringSync(core);
        }

        await provider.syncGameSavesAfterClose(game('nes', 'Tetris.nes'));

        expect(
          {for (final u in service.uploads) u.folder: u.identity},
          {
            'FCEUmm': _of('nes', 'tetris', '.srm'),
            'Gambatte': _of('gb', 'tetris', '.srm'),
          },
        );
      });

      test('a save in a standalone emulator\'s folder is not asked '
          'about', () async {
        await rom('nes', 'Game.nes');
        final folder = await Directory(p.join(root.path, 'mesen')).create();
        File(p.join(folder.path, 'Game.sav')).writeAsStringSync('save');
        await NeoSyncSaveFolderRepository.saveFolder(
          'nes',
          'nes.mesen',
          folder.path,
        );

        await provider.syncGameSavesAfterClose(game('nes', 'Game.nes'));

        final upload = service.uploads.firstWhere((u) => u.name == 'Game.sav');
        expect(upload.type, 'custom');
        expect(upload.asked, isFalse);
      });
    });
  });
}
