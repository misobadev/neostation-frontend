import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_config_service.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/emulator_model.dart';
import 'package:neostation/repositories/emulator_repository.dart';
import 'package:neostation/services/game/game_launch_service.dart';

import 'database_test_helper.dart';

void main() {
  final dbHelper = DatabaseTestHelper();
  late dynamic db;

  setUp(() async {
    db = await dbHelper.setUp();
    // Seed all common OS entries
    await db.execute("INSERT INTO app_os (id, name) VALUES (1, 'windows')");
    await db.execute("INSERT INTO app_os (id, name) VALUES (2, 'android')");
    await db.execute("INSERT INTO app_os (id, name) VALUES (3, 'linux')");
    await db.execute("INSERT INTO app_os (id, name) VALUES (4, 'macos')");
  });

  tearDown(() async {
    await dbHelper.tearDown();
  });

  group('EmulatorRepository', () {
    test('getEmulatorPath returns null when no config exists', () async {
      final path = await EmulatorRepository.getEmulatorPath(
        '%ra%',
        '%RetroArch%',
      );
      expect(path, isNull);
    });

    test('getEmulatorPath resolves path via JOIN', () async {
      await db.execute(
        "INSERT INTO app_emulators (system_id, os_id, name, unique_identifier) VALUES ('nes', 1, 'RetroArch', 'retroarch.nes')",
      );
      await db.execute(
        "INSERT INTO user_emulator_config (emulator_unique_id, emulator_path, is_user_default) VALUES ('retroarch.nes', 'C:/emu/retroarch.exe', 1)",
      );

      final path = await EmulatorRepository.getEmulatorPath(
        '%ra%',
        '%RetroArch%',
      );
      expect(path, 'C:/emu/retroarch.exe');
    });

    test('getRetroArchExecutablePath excludes citra', () async {
      await db.execute(
        "INSERT INTO app_emulators (system_id, os_id, name, unique_identifier) VALUES ('3ds', 1, 'Citra', 'citra.3ds')",
      );
      await db.execute(
        "INSERT INTO user_emulator_config (emulator_unique_id, emulator_path, is_user_default) VALUES ('citra.3ds', 'C:/emu/citra.exe', 1)",
      );

      final path = await EmulatorRepository.getRetroArchExecutablePath();
      expect(path, isNull);
    });

    test('getRetroArchExecutablePath finds RetroArch', () async {
      await db.execute(
        "INSERT INTO app_emulators (system_id, os_id, name, unique_identifier) VALUES ('nes', 1, 'RetroArch', 'retroarch.nes')",
      );
      await db.execute(
        "INSERT INTO user_emulator_config (emulator_unique_id, emulator_path, is_user_default) VALUES ('retroarch.nes', 'C:/retroarch/retroarch.exe', 1)",
      );

      final path = await EmulatorRepository.getRetroArchExecutablePath();
      expect(path, 'C:/retroarch/retroarch.exe');
    });

    test(
      'saveDetectedEmulatorPath persists RetroArch path under ra unique id',
      () async {
        await EmulatorRepository.saveDetectedEmulatorPath(
          emulatorName: 'RetroArch',
          emulatorPath: '/usr/bin/retroarch',
        );

        final detected = await EmulatorRepository.getUserDetectedEmulators();
        expect(detected['RetroArch'], isNotNull);
        expect(detected['RetroArch']!.path, '/usr/bin/retroarch');
      },
    );

    test(
      'saveDetectedEmulatorPath updates an existing RetroArch path',
      () async {
        await EmulatorRepository.saveDetectedEmulatorPath(
          emulatorName: 'RetroArch',
          emulatorPath: '/old/path/RetroArch.AppImage',
        );
        await EmulatorRepository.saveDetectedEmulatorPath(
          emulatorName: 'RetroArch',
          emulatorPath: '/usr/bin/retroarch',
        );

        final detected = await EmulatorRepository.getUserDetectedEmulators();
        expect(detected['RetroArch']!.path, '/usr/bin/retroarch');
      },
    );

    test(
      'auto-detected standalone paths do not change the system default',
      () async {
        await db.execute(
          "INSERT INTO app_emulators (system_id, os_id, name, unique_identifier, is_standalone) VALUES ('ps2', 3, 'PCSX2', 'ps2.pcsx2', 1)",
        );

        await EmulatorRepository.setStandaloneEmulatorPath(
          'ps2.pcsx2',
          '/usr/bin/pcsx2',
          setAsDefault: false,
        );

        final configured = await db.query(
          'user_emulator_config',
          where: 'emulator_unique_id = ?',
          whereArgs: ['ps2.pcsx2'],
        );
        expect(configured.single['emulator_path'], '/usr/bin/pcsx2');
        expect(configured.single['is_user_default'], 0);
      },
    );

    test('getUserDetectedEmulators prefers ra entry over standalone RetroArch entry', () async {
      await db.execute(
        "INSERT INTO app_emulators (system_id, os_id, name, unique_identifier, is_standalone) VALUES ('snes', 3, 'RetroArch', 'retroarch.snes', 1)",
      );
      await db.execute(
        "INSERT INTO user_emulator_config (emulator_unique_id, emulator_path) VALUES ('retroarch.snes', '/home/user/Applications/RetroArch-Linux-x86_64.AppImage')",
      );
      await EmulatorRepository.saveDetectedEmulatorPath(
        emulatorName: 'RetroArch',
        emulatorPath: '/usr/bin/retroarch',
      );

      final detected = await EmulatorRepository.getUserDetectedEmulators();
      expect(detected['RetroArch']!.path, '/usr/bin/retroarch');
    });

    test(
      'getSystemsWithStandaloneEmulators throws when OS is missing',
      () async {
        // Clear OS table so current OS cannot be resolved
        await db.execute('DELETE FROM app_os');

        expect(
          () => EmulatorRepository.getSystemsWithStandaloneEmulators(),
          throwsA(isA<Exception>()),
        );
      },
    );

    test('getSystemsWithStandaloneEmulators returns systems with standalone emulators', () async {
      final currentOs = Platform.operatingSystem;
      final osRow = await db.rawQuery("SELECT id FROM app_os WHERE name = ?", [
        currentOs,
      ]);
      final osId = int.tryParse(osRow.first['id'].toString()) ?? 1;

      await db.execute(
        "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('psx', 'PlayStation', 'psx')",
      );
      await db.execute(
        "INSERT INTO app_emulators (system_id, os_id, name, unique_identifier, is_standalone) VALUES ('psx', ?, 'DuckStation', 'duckstation.psx', 1)",
        [osId],
      );

      final systems =
          await EmulatorRepository.getSystemsWithStandaloneEmulators();
      expect(systems.length, 1);
      expect(systems.first['folder_name'], 'psx');
      expect(systems.first['emulator_count'], 1);
    });

    // NEO-372: a custom save folder's emulator, by the unique id the folder
    // keeps, told by its Android packages.
    group('getAndroidPackagesForEmulator', () {
      Future<void> emulator(String id, int os, String? package) => db.execute(
        'INSERT INTO app_emulators (system_id, os_id, name, '
        'unique_identifier, android_package_name) VALUES (?, ?, ?, ?, ?)',
        ['gc', os, 'Dolphin', id, package],
      );

      test('gives the Android packages of that unique id only, each once, '
          'leaving out rows with none', () async {
        await emulator('gc.org.dolphinemu.dolphinemu', 2, 'org.dolphin.a');
        await emulator('gc.org.dolphinemu.dolphinemu', 2, 'org.dolphin.a');
        await emulator('gc.org.dolphinemu.dolphinemu', 2, 'org.dolphin.b');
        await emulator('gc.org.dolphinemu.dolphinemu', 2, null);
        await emulator('gc.org.dolphinemu.dolphinemu', 2, '');
        await emulator('gc.org.dolphinemu.dolphinemu', 3, 'org.on.linux');
        await emulator('gc.ra64.dolphin', 2, 'com.retroarch.aarch64');

        final packages = await EmulatorRepository.getAndroidPackagesForEmulator(
          'gc.org.dolphinemu.dolphinemu',
        );

        expect(packages, unorderedEquals(['org.dolphin.a', 'org.dolphin.b']));
      });

      test('is empty for an emulator with no Android package', () async {
        await emulator('gc.no.package', 2, null);
        await emulator('gc.no.package', 1, 'org.on.windows');

        expect(
          await EmulatorRepository.getAndroidPackagesForEmulator(
            'gc.no.package',
          ),
          isEmpty,
        );
        expect(
          await EmulatorRepository.getAndroidPackagesForEmulator('gc.unknown'),
          isEmpty,
        );
      });
    });

    group('same-named standalone emulators (#1020)', () {
      Future<int> currentOsId() async {
        final osRow = await db.rawQuery(
          'SELECT id FROM app_os WHERE name = ?',
          [Platform.operatingSystem],
        );
        return int.parse(osRow.first['id'].toString());
      }

      Future<void> seedSameNamedStandalones() async {
        final osId = await currentOsId();
        await db.execute(
          'INSERT INTO app_emulators (system_id, os_id, name, unique_identifier, is_standalone) '
          "VALUES ('ds', ?, 'Standalone FullDex', 'ds.standalone.fulldex', 1)",
          [osId],
        );
        await db.execute(
          'INSERT INTO app_emulators (system_id, os_id, name, unique_identifier, is_standalone) '
          "VALUES ('gba', ?, 'Standalone FullDex', 'gba.standalone.fulldex', 1)",
          [osId],
        );
      }

      test('getUserDetectedEmulators keeps distinct paths keyed by unique_identifier', () async {
        await seedSameNamedStandalones();
        await EmulatorRepository.setStandaloneEmulatorPath(
          'ds.standalone.fulldex',
          '/path/ds-launcher',
          setAsDefault: false,
        );
        await EmulatorRepository.setStandaloneEmulatorPath(
          'gba.standalone.fulldex',
          '/path/gba-launcher',
          setAsDefault: false,
        );

        final detected = await EmulatorRepository.getUserDetectedEmulators();
        expect(detected['ds.standalone.fulldex']?.path, '/path/ds-launcher');
        expect(detected['gba.standalone.fulldex']?.path, '/path/gba-launcher');
      });

      test('saveDetectedEmulatorPath with uniqueId does not overwrite same-named sibling', () async {
        await seedSameNamedStandalones();
        await EmulatorRepository.saveDetectedEmulatorPath(
          emulatorName: 'Standalone FullDex',
          emulatorPath: '/path/ds-launcher',
          uniqueId: 'ds.standalone.fulldex',
        );
        await EmulatorRepository.saveDetectedEmulatorPath(
          emulatorName: 'Standalone FullDex',
          emulatorPath: '/path/gba-launcher',
          uniqueId: 'gba.standalone.fulldex',
        );

        // Updating one must leave the sibling untouched.
        await EmulatorRepository.saveDetectedEmulatorPath(
          emulatorName: 'Standalone FullDex',
          emulatorPath: '/path/gba-launcher-v2',
          uniqueId: 'gba.standalone.fulldex',
        );

        final detected = await EmulatorRepository.getUserDetectedEmulators();
        expect(detected['ds.standalone.fulldex']?.path, '/path/ds-launcher');
        expect(
          detected['gba.standalone.fulldex']?.path,
          '/path/gba-launcher-v2',
        );
      });

      test(
        'SqliteConfigService loadConfig and saveConfig preserve distinct paths',
        () async {
          await seedSameNamedStandalones();
          await EmulatorRepository.setStandaloneEmulatorPath(
            'ds.standalone.fulldex',
            '/path/ds-launcher',
            setAsDefault: false,
          );
          await EmulatorRepository.setStandaloneEmulatorPath(
            'gba.standalone.fulldex',
            '/path/gba-launcher',
            setAsDefault: false,
          );

          final config = await SqliteConfigService.loadConfig();
          await SqliteConfigService.saveConfig(config);

          final detected = await EmulatorRepository.getUserDetectedEmulators();
          expect(detected['ds.standalone.fulldex']?.path, '/path/ds-launcher');
          expect(
            detected['gba.standalone.fulldex']?.path,
            '/path/gba-launcher',
          );
        },
      );

      test(
        'getAvailableEmulators keeps distinct entries with the same name',
        () async {
          await seedSameNamedStandalones();

          final available = await SqliteService.getAvailableEmulators();
          expect(
            available['ds.standalone.fulldex']?.name,
            'Standalone FullDex',
          );
          expect(
            available['gba.standalone.fulldex']?.name,
            'Standalone FullDex',
          );
        },
      );

      test('resolveDetectedStandalonePath resolves strictly by uniqueId when present', () async {
        await seedSameNamedStandalones();
        await EmulatorRepository.setStandaloneEmulatorPath(
          'ds.standalone.fulldex',
          '/path/ds-launcher',
          setAsDefault: false,
        );
        await EmulatorRepository.setStandaloneEmulatorPath(
          'gba.standalone.fulldex',
          '/path/gba-launcher',
          setAsDefault: false,
        );

        final detected = await EmulatorRepository.getUserDetectedEmulators();

        expect(
          GameLaunchService.resolveDetectedStandalonePath(
            detected,
            uniqueId: 'gba.standalone.fulldex',
            playerName: 'Standalone FullDex',
          ),
          '/path/gba-launcher',
        );
        expect(
          GameLaunchService.resolveDetectedStandalonePath(
            detected,
            uniqueId: 'ds.standalone.fulldex',
            playerName: 'Standalone FullDex',
          ),
          '/path/ds-launcher',
        );
        // Unconfigured sibling with the same display name must not hijack
        // another system's executable.
        expect(
          GameLaunchService.resolveDetectedStandalonePath(
            detected,
            uniqueId: 'gbc.standalone.fulldex',
            playerName: 'Standalone FullDex',
          ),
          isNull,
        );
        // Legacy fallback when no unique_id is provided still resolves by name.
        expect(
          GameLaunchService.resolveDetectedStandalonePath(
            detected,
            playerName: 'Standalone FullDex',
          ),
          isNotNull,
        );
      });

      test('EmulatorModel preserves name in JSON round-trip and distinguishes uniqueId', () {
        const ds = EmulatorModel(
          name: 'Standalone FullDex',
          path: '/path/ds-launcher',
          detected: true,
          uniqueId: 'ds.standalone.fulldex',
        );
        const gba = EmulatorModel(
          name: 'Standalone FullDex',
          path: '/path/gba-launcher',
          detected: true,
          uniqueId: 'gba.standalone.fulldex',
        );

        expect(ds, isNot(equals(gba)));

        final restored = EmulatorModel.fromJson(
          'gba.standalone.fulldex',
          gba.toJson(),
        );
        expect(restored.name, 'Standalone FullDex');
        expect(restored.uniqueId, 'gba.standalone.fulldex');
        expect(restored.path, '/path/gba-launcher');
        expect(restored, equals(gba));
      });
    });
  });
}
