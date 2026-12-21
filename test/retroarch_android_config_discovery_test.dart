import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:path/path.dart' as p;

/// NEO-306: reading RetroArch's `retroarch.cfg` on Android.
///
/// Discovery used to give up unless the app held All-files access, yet on some
/// devices (an AYN Thor on Android 13) the app can read RetroArch's config and
/// its saves folders without it. Save sync, which has no permission check of
/// its own, then ran against RetroArch's default layout instead of the real
/// one: a custom saves or states folder went unseen, memory cards in the
/// system folder weren't synced, and sort-by-core was ignored.
///
/// A config that leaves a folder at `default` (or empty) also lost that folder
/// altogether, so the RetroArch saves path came out null and saves stopped
/// syncing. RetroArch itself uses its own folders for `default`.
void main() {
  // RetroArch's own folders on Android (under internal storage), used when its
  // config doesn't name one. The root is a folder of the test's, missing
  // unless a test creates it, so nothing on this machine decides the result.
  late String androidRoot;
  late String androidSaves;
  late String androidStates;
  late String androidSystem;

  final service = RetroArchConfigService();
  final log = LoggerService.instance;
  late Directory tmp;
  // One per RetroArch build, in the order discovery probes them: com.retroarch,
  // com.retroarch.aarch64, com.retroarch.ra32.
  late List<String> candidates;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ra_android_cfg_test');
    candidates = [
      for (final pkg in [
        'com.retroarch',
        'com.retroarch.aarch64',
        'com.retroarch.ra32',
      ])
        p.join(tmp.path, pkg, 'files', 'retroarch.cfg'),
    ];
    androidRoot = p.join(tmp.path, 'internal', 'RetroArch');
    androidSaves = p.join(androidRoot, 'saves');
    androidStates = p.join(androidRoot, 'states');
    androidSystem = p.join(androidRoot, 'system');
    RetroArchConfigService.debugAndroidOverride = true;
    RetroArchConfigService.debugAndroidConfigCandidates = candidates;
    RetroArchConfigService.debugAndroidDefaultRoot = androidRoot;
    service.clearCache();
  });

  tearDown(() async {
    log.takeCapture();
    RetroArchConfigService.debugResetAndroidSeams();
    service.clearCache();
    // Give an unreadable file its permissions back so it can be deleted.
    if (!Platform.isWindows) {
      for (final c in candidates) {
        if (File(c).existsSync()) {
          await Process.run('chmod', ['644', c]);
        }
      }
    }
    await tmp.delete(recursive: true);
  });

  File writeCfg(int index, String body) => File(candidates[index])
    ..createSync(recursive: true)
    ..writeAsStringSync(body);

  /// A file that exists but cannot be decoded as text, so reading it throws.
  File writeGarbage(int index) => File(candidates[index])
    ..createSync(recursive: true)
    ..writeAsBytesSync([0xC3, 0x28, 0xFF, 0xFE, 0x0A]);

  const customCfg = '''
savefile_directory = "/storage/emulated/0/MySaves"
savestate_directory = "/storage/emulated/0/MyStates"
system_directory = "/storage/emulated/0/MyBios"
sort_savefiles_enable = "true"
sort_savestates_enable = "true"
''';

  test('reads a readable config without All-files access', () async {
    // The Thor case: the 64-bit build's config is readable although the app
    // was never granted All-files access. Nothing asks for that permission
    // any more; reading the file is what decides.
    writeCfg(1, customCfg);

    final cfg = await service.getMergedConfig(forceRefresh: true);

    expect(cfg.configPath, candidates[1]);
    expect(cfg.settingsRead, isTrue);
    expect(cfg.savefileDirectory, '/storage/emulated/0/MySaves');
    expect(cfg.savestateDirectory, '/storage/emulated/0/MyStates');
    expect(cfg.systemDirectory, '/storage/emulated/0/MyBios');
    expect(cfg.sortSavefilesByCore, isTrue);
    expect(cfg.sortSavestatesByCore, isTrue);
  });

  group('which candidate is used', () {
    test('the first one, when it can be read', () async {
      writeCfg(0, 'savefile_directory = "/first"\n');
      writeCfg(1, 'savefile_directory = "/second"\n');

      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.configPath, candidates[0]);
      expect(cfg.savefileDirectory, '/first');
    });

    test('the second, when the first is missing', () async {
      writeCfg(1, 'savefile_directory = "/second"\n');
      writeCfg(2, 'savefile_directory = "/third"\n');

      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.configPath, candidates[1]);
      expect(cfg.savefileDirectory, '/second');
    });

    test(
      'the next one, when the first cannot be read',
      skip: Platform.isWindows ? 'no chmod on Windows' : false,
      () async {
        writeCfg(0, 'savefile_directory = "/first"\n');
        await Process.run('chmod', ['000', candidates[0]]);
        try {
          File(candidates[0]).readAsStringSync();
          markTestSkipped('this user can read a file with no read permission');
          return;
        } on FileSystemException {
          // Unreadable, as intended.
        }
        writeCfg(1, customCfg);

        final cfg = await service.getMergedConfig(forceRefresh: true);

        expect(cfg.configPath, candidates[1]);
        expect(cfg.settingsRead, isTrue);
        expect(cfg.savefileDirectory, '/storage/emulated/0/MySaves');
      },
    );

    test('the next one, when the first is not valid text', () async {
      writeGarbage(0);
      writeCfg(1, customCfg);

      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.configPath, candidates[1]);
      expect(cfg.settingsRead, isTrue);
      expect(cfg.savestateDirectory, '/storage/emulated/0/MyStates');
    });

    test(
      'the next one, when a folder sits where the first should be',
      () async {
        Directory(candidates[0]).createSync(recursive: true);
        writeCfg(2, customCfg);

        final cfg = await service.getMergedConfig(forceRefresh: true);

        expect(cfg.configPath, candidates[2]);
        expect(cfg.settingsRead, isTrue);
      },
    );

    test('none: RetroArch\'s default folders, as before', () async {
      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.configPath, '');
      expect(cfg.settingsRead, isFalse);
      expect(cfg.savefileDirectory, androidSaves);
      expect(cfg.savestateDirectory, androidStates);
      expect(cfg.systemDirectory, isNull);
      expect(cfg.sortSavefilesByCore, isFalse);
    });

    test('none readable: the default folders, naming the file found', () async {
      writeGarbage(1);

      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.configPath, candidates[1]);
      expect(cfg.settingsRead, isFalse);
      expect(cfg.savefileDirectory, androidSaves);
      expect(cfg.savestateDirectory, androidStates);
    });
  });

  group('a folder left to RetroArch', () {
    for (final (form, value) in [('"default"', '"default"'), ('empty', '""')]) {
      test('$form: RetroArch\'s own Android folder', () async {
        writeCfg(1, '''
savefile_directory = $value
savestate_directory = $value
system_directory = $value
sort_savefiles_enable = "true"
sort_savestates_by_content_enable = "true"
''');

        final cfg = await service.getMergedConfig(forceRefresh: true);

        expect(cfg.savefileDirectory, androidSaves);
        expect(cfg.savestateDirectory, androidStates);
        expect(cfg.systemDirectory, androidSystem);
        // Everything else still comes from the file.
        expect(cfg.configPath, candidates[1]);
        expect(cfg.settingsRead, isTrue);
        expect(cfg.sortSavefilesByCore, isTrue);
        expect(cfg.sortSavestatesByContent, isTrue);
      });
    }

    test('not set at all: RetroArch\'s own Android folders', () async {
      writeCfg(1, 'sort_savestates_enable = "true"\n');

      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.savefileDirectory, androidSaves);
      expect(cfg.savestateDirectory, androidStates);
      expect(cfg.systemDirectory, androidSystem);
      expect(cfg.sortSavestatesByCore, isTrue);
      expect(cfg.settingsRead, isTrue);
    });

    test('only the folders left to RetroArch are filled in', () async {
      writeCfg(1, '''
savefile_directory = "/storage/emulated/0/MySaves"
savestate_directory = "default"
system_directory = "/storage/emulated/0/NotThere"
''');

      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.savefileDirectory, '/storage/emulated/0/MySaves');
      expect(cfg.savestateDirectory, androidStates);
      // A named folder is kept even when it doesn't exist.
      expect(cfg.systemDirectory, '/storage/emulated/0/NotThere');
    });

    // RetroArch keeps its own folders in its app folder (beside its config)
    // when it can't write to internal storage.
    test('in RetroArch\'s app folder, when only that one holds its folders, '
        'all three there together', () async {
      writeCfg(1, 'savefile_directory = "default"\n');
      final appFolder = p.dirname(candidates[1]);
      // Saves made, no state yet: RetroArch keeps all three in one place.
      Directory(p.join(appFolder, 'saves')).createSync(recursive: true);

      final cfg = await service.getMergedConfig(forceRefresh: true);

      expect(cfg.savefileDirectory, p.join(appFolder, 'saves'));
      expect(cfg.savestateDirectory, p.join(appFolder, 'states'));
      expect(cfg.systemDirectory, p.join(appFolder, 'system'));
    });

    test(
      'a folder that refuses even a look counts as missing, and the '
      'config read is kept',
      skip: Platform.isWindows ? 'no chmod on Windows' : false,
      () async {
        writeCfg(1, 'sort_savefiles_enable = "true"\n');
        Directory(androidRoot).createSync(recursive: true);
        await Process.run('chmod', ['000', androidRoot]);
        addTearDown(() => Process.run('chmod', ['755', androidRoot]));
        try {
          Directory(androidSaves).existsSync();
          markTestSkipped('this user can look inside a folder with no access');
          return;
        } on FileSystemException {
          // Refused, as on another app's folder.
        }

        final cfg = await service.getMergedConfig(forceRefresh: true);

        expect(cfg.settingsRead, isTrue);
        expect(cfg.configPath, candidates[1]);
        expect(cfg.sortSavefilesByCore, isTrue);
        expect(cfg.savefileDirectory, androidSaves);
      },
    );

    test('in internal storage, when both exist', () async {
      final root = androidRoot;
      Directory(p.join(root, 'saves')).createSync(recursive: true);
      writeCfg(1, 'savefile_directory = "default"\n');
      Directory(p.join(p.dirname(candidates[1]), 'saves'))
          .createSync(recursive: true);

      log.startCapture();

      final cfg = await service.getMergedConfig(forceRefresh: true);
      await service.getMergedConfig(forceRefresh: true);

      expect(cfg.savefileDirectory, p.join(root, 'saves'));
      // One of the two is likely left from another install: said once, naming
      // both.
      final both = log.takeCapture().where(
        (l) =>
            l.contains('hold its folders') &&
            l.contains(root) &&
            l.contains(p.dirname(candidates[1])),
      );
      expect(both, hasLength(1));
    });

    test('says nothing of a second folder when only one holds them', () async {
      Directory(p.join(androidRoot, 'saves')).createSync(recursive: true);
      writeCfg(1, 'savefile_directory = "default"\n');
      log.startCapture();

      await service.getMergedConfig(forceRefresh: true);

      expect(
        log.takeCapture().where((l) => l.contains('hold its folders')),
        isEmpty,
      );
    });
  });

  group('a config that cannot be read', () {
    test('is tried again on the next call, not cached', () async {
      writeGarbage(1);
      final before = await service.getMergedConfig();
      expect(before.settingsRead, isFalse);

      // Fixed, or access granted, after the first look.
      writeCfg(1, customCfg);
      final after = await service.getMergedConfig();

      expect(after.settingsRead, isTrue);
      expect(after.savefileDirectory, '/storage/emulated/0/MySaves');
    });

    test('is logged once, not on every call', () async {
      writeGarbage(0);
      log.startCapture();

      await service.getMergedConfig();
      await service.getMergedConfig();
      await service.getMergedConfig();

      final lines = log.takeCapture().where(
        (line) => line.contains(candidates[0]) && line.contains('RetroArch'),
      );
      expect(lines.where((l) => !l.contains('resolved')), hasLength(1));
    });

    test('is logged again when it breaks after being read', () async {
      writeGarbage(0);
      await service.getMergedConfig();
      writeCfg(0, customCfg);
      expect((await service.getMergedConfig()).settingsRead, isTrue);
      service.clearCache();
      writeGarbage(0);
      log.startCapture();

      await service.getMergedConfig();

      final lines = log.takeCapture().where(
        (line) => line.contains(candidates[0]) && line.contains('Error'),
      );
      expect(lines, hasLength(1));
    });
  });

  test('a successful read is cached', () async {
    writeCfg(1, customCfg);
    await service.getMergedConfig();

    writeCfg(1, 'savefile_directory = "/changed"\n');
    final cfg = await service.getMergedConfig();

    expect(cfg.savefileDirectory, '/storage/emulated/0/MySaves');
  });
}
