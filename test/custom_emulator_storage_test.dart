import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/custom_emulator_model.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_configuration.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/repositories/emulator_repository.dart';
import 'package:neostation/services/launcher_service.dart';
import 'package:sqlite3/sqlite3.dart';

import 'database_test_helper.dart';

/// Custom emulators have to outlive the systems sync, which deletes every
/// `app_emulators` row the systems JSON does not list along with the choices
/// that point at it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final dbHelper = DatabaseTestHelper();
  late DatabaseAdapter db;
  final os = SqliteService.getCurrentOs();
  const osId = 3;

  EmulatorDefinition shipped(String id) => EmulatorDefinition(
    name: id,
    uniqueId: id,
    description: '',
    platforms: {
      os: {'executable': id, 'args': '"{file.path}"'},
    },
  );

  CustomEmulatorModel custom({String name = 'My Fork', String? os_}) =>
      CustomEmulatorModel(
        uniqueId: '3ds.custom.my-fork-1',
        systemFolderName: '3ds',
        osName: os_ ?? os,
        name: name,
        launchConfig: const {
          'executable': '/opt/fork/run',
          'args': '--game "{file.path}"',
        },
      );

  setUp(() async {
    db = await dbHelper.setUp();
    await db.execute(
      "INSERT OR IGNORE INTO app_os (id, name) VALUES ($osId, '$os'), "
      "(9, 'other')",
    );
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) "
      "VALUES ('3ds', '3DS', '3ds')",
    );
  });

  tearDown(() async => dbHelper.tearDown());

  Future<void> sync(List<EmulatorDefinition> emulators) =>
      db.transaction((txn) async {
        await SqliteService.syncEmulatorsForTesting(txn, '3ds', emulators, {
          os: osId,
        });
      });

  Future<List<String>> emulatorIds() async => [
    for (final row in await db.query(
      'app_emulators',
      orderBy: 'unique_identifier',
    ))
      row['unique_identifier'].toString(),
  ];

  Future<List<Map<String, Object?>>> configRows() =>
      db.query('user_emulator_config');

  test('is usable as soon as it is saved', () async {
    await EmulatorRepository.saveCustomEmulator('3ds', custom());

    final rows = await EmulatorRepository.getStandaloneEmulatorsBySystemId(
      '3ds',
    );
    expect(rows.single['name'], 'My Fork');
    expect(rows.single['emulator_path'], '/opt/fork/run');
  });

  test('survives a manifest update, with the choices made about it', () async {
    await sync([shipped('3ds.a'), shipped('3ds.b')]);
    await EmulatorRepository.saveCustomEmulator('3ds', custom());
    await EmulatorRepository.setDefaultStandaloneEmulator(
      '3ds',
      custom().uniqueId,
    );
    await db.execute(
      'INSERT INTO user_roms (filename, rom_path, app_system_id, '
      'app_emulator_unique_id, app_emulator_os_id) '
      "VALUES ('g.3ds', '/g.3ds', '3ds', '${custom().uniqueId}', $osId)",
    );

    // The new manifest drops one emulator and adds another.
    await sync([shipped('3ds.a'), shipped('3ds.c')]);

    expect(await emulatorIds(), ['3ds.a', '3ds.c', '3ds.custom.my-fork-1']);
    final userDefault =
        await EmulatorRepository.getUserDefaultEmulatorForSystem('3ds');
    expect(userDefault?.uniqueId, custom().uniqueId);
    expect((await configRows()).single['emulator_path'], '/opt/fork/run');
    expect(
      (await db.query('user_roms')).single['app_emulator_unique_id'],
      custom().uniqueId,
    );
  });

  test('survives a manifest that lists no emulators for the system', () async {
    await EmulatorRepository.saveCustomEmulator('3ds', custom());
    await sync([]);
    expect(await emulatorIds(), [custom().uniqueId]);
  });

  test('comes back when the synced table was emptied', () async {
    await EmulatorRepository.saveCustomEmulator('3ds', custom());
    await db.execute('DELETE FROM app_emulators');
    await sync([shipped('3ds.a')]);
    expect(await emulatorIds(), ['3ds.a', custom().uniqueId]);
  });

  test('editing keeps the id and the default', () async {
    await EmulatorRepository.saveCustomEmulator('3ds', custom());
    await EmulatorRepository.setDefaultStandaloneEmulator(
      '3ds',
      custom().uniqueId,
    );
    await EmulatorRepository.saveCustomEmulator('3ds', custom(name: 'New'));

    final saved = await EmulatorRepository.getCustomEmulators('3ds');
    expect(saved.single.name, 'New');
    expect((await configRows()).single['is_user_default'], 1);
  });

  test('deleting removes every trace and picks a default again', () async {
    await sync([shipped('3ds.a')]);
    await EmulatorRepository.saveCustomEmulator('3ds', custom());
    await EmulatorRepository.setDefaultStandaloneEmulator(
      '3ds',
      custom().uniqueId,
    );
    await db.execute(
      'INSERT INTO user_roms (filename, rom_path, app_system_id, '
      'app_emulator_unique_id, app_emulator_os_id) '
      "VALUES ('g.3ds', '/g.3ds', '3ds', '${custom().uniqueId}', $osId)",
    );

    await EmulatorRepository.deleteCustomEmulator(custom().uniqueId);

    expect(await emulatorIds(), ['3ds.a']);
    expect(await configRows(), isEmpty);
    expect(
      (await db.query('user_roms')).single['app_emulator_unique_id'],
      isNull,
    );
    expect((await db.query('app_emulators')).single['is_default'], 1);
    await sync([shipped('3ds.a')]);
    expect(await emulatorIds(), ['3ds.a']);
  });

  test('shipped emulators cannot be deleted', () async {
    await sync([shipped('3ds.a')]);
    await expectLater(
      EmulatorRepository.deleteCustomEmulator('3ds.a'),
      throwsArgumentError,
    );
    expect(await emulatorIds(), ['3ds.a']);
  });

  test('one added on another platform is kept but not offered here', () async {
    await EmulatorRepository.saveCustomEmulator('3ds', custom(os_: 'other'));
    await sync([shipped('3ds.a')]);
    expect(await EmulatorRepository.getCustomEmulators('3ds'), isEmpty);
    expect(await emulatorIds(), contains(custom().uniqueId));
  });

  test('is never taken for RetroArch, whatever it is called', () async {
    await EmulatorRepository.saveCustomEmulator(
      '3ds',
      custom(name: 'RetroArch Hydra'),
    );
    expect(await EmulatorRepository.getRetroArchExecutablePath(), isNull);
  });

  test('auto-detecting a namesake leaves its program alone', () async {
    await EmulatorRepository.saveCustomEmulator('3ds', custom());
    await EmulatorRepository.saveDetectedEmulatorPath(
      emulatorName: 'My Fork',
      emulatorPath: '/usr/bin/other',
    );
    expect((await configRows()).single['emulator_path'], '/opt/fork/run');
  });

  test('launches through the systems JSON path like a shipped one', () async {
    await EmulatorRepository.saveCustomEmulator('3ds', custom());
    final launcher = LauncherService.instance;
    expect(await launcher.loadSystemConfig('3ds.json'), isTrue);

    final command = launcher.getLaunchCommand(
      const SystemModel(
        id: '3ds',
        folderName: '3ds',
        realName: '3DS',
        iconImage: '',
        color: '#000000',
      ),
      GameModel(
        romname: 'My "Game".3ds',
        name: 'My Game',
        realname: 'My Game',
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '1',
        rating: 0,
        romPath: '/roms/My "Game".3ds',
        systemId: '3ds',
        systemFolderName: '3ds',
      ),
      custom().uniqueId,
    );
    expect(command['executable'], '/opt/fork/run');
    expect(command['argv'], ['--game', '/roms/My "Game".3ds']);
    expect(
      launcher.getShippedLaunchConfigs('3ds').map((t) => t.uniqueId),
      isNot(contains(custom().uniqueId)),
    );
  });

  test('migration v215 creates the table once and keeps its rows', () async {
    final raw = sqlite3.openInMemory();
    addTearDown(raw.close);
    await SqliteMigrations.migrateToVersion(raw, 215);
    raw.execute(
      'INSERT INTO user_custom_emulators '
      '(unique_id, system_folder_name, os_name, name, launch_config) '
      "VALUES ('a', '3ds', 'android', 'A', '{}')",
    );
    await SqliteMigrations.migrateToVersion(raw, 215);
    expect(raw.select('SELECT * FROM user_custom_emulators'), hasLength(1));
  });
}
