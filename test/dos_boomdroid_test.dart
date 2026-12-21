import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/core_emulator_model.dart';
import 'package:neostation/services/game/game_launch_service.dart';
import 'package:neostation/services/launcher_service.dart';

/// BoomDroid (https://github.com/ItsRetroPup/BoomDroid) is an Android launcher
/// for Doom and its mods. Its games are PC games, so it lives in the MS-DOS
/// system and is scraped from the PC Dos catalogs.
///
/// A BoomDroid game is a profile, not a file: BoomDroid keeps one
/// `<profile name>.boomdroid` file per profile in its folder's `shortcuts/`
/// directory, holding the profile id. Its `MainActivity` has a VIEW filter for
/// `content://` and `file://` `.boomdroid` files and reads the id through the
/// content resolver, falling back to the file name (the profile name), so it
/// gets the original SAF URI (`keep_saf_uri`) with the read grant.
void main() {
  late Map<String, dynamic> system;
  late List<Map<String, dynamic>> emulators;

  setUpAll(() {
    final dos = jsonDecode(
      File('assets/systems/dos.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    system = dos['system'] as Map<String, dynamic>;
    emulators = (dos['emulators'] as List).cast<Map<String, dynamic>>();
  });

  const boomdroidId = 'dos.io.github.itsretropup.boomdroid';

  test('MS-DOS picks up BoomDroid shortcuts from its folders', () {
    expect(system['extensions'], contains('boomdroid'));
    expect(system['folders'], containsAll(['boomdroid', 'doom']));
    expect((system['ids'] as Map)['screenscraper'], 135);
  });

  test('BoomDroid opens the shortcut SAF URI through MainActivity', () {
    final boomdroid = emulators.singleWhere(
      (e) => e['unique_id'] == boomdroidId,
    );
    expect(boomdroid['extensions'], ['boomdroid']);

    final platforms = boomdroid['platforms'] as Map<String, dynamic>;
    expect(platforms.keys, ['android'], reason: 'BoomDroid is Android-only');
    final android = platforms['android'] as Map<String, dynamic>;
    expect(
      LauncherService.splitArgs(android['launch_arguments'] as String),
      containsAllInOrder([
        '-n',
        'io.github.itsretropup.boomdroid/.MainActivity',
        '-a',
        'android.intent.action.VIEW',
        '-d',
        '{file.localuri}',
      ]),
    );
    expect(android['keep_saf_uri'], isTrue);
  });

  test('every other DOS emulator keeps every DOS format but .boomdroid', () {
    final dosFormats = (system['extensions'] as List)
        .where((e) => e != 'boomdroid')
        .toList();
    for (final emulator in emulators.where(
      (e) => e['unique_id'] != boomdroidId,
    )) {
      expect(emulator['extensions'], dosFormats, reason: emulator['unique_id']);
    }
  });

  group('launch picks the emulator by format', () {
    List<CoreEmulatorModel> models() => [
      for (final e in emulators)
        CoreEmulatorModel(
          uniqueId: e['unique_id'] as String,
          osId: 1,
          systemId: 'dos',
          name: e['name'] as String,
          isStandalone: e['unique_id'] == boomdroidId,
          isDefault: e['default_core'] == true,
          isretroAchievementsCompatible: false,
          isInstalled: true,
          supportedExtensions: (e['extensions'] as List).cast<String>().toSet(),
        ),
    ];

    test('a .boomdroid shortcut goes to BoomDroid, not the DOSBox default', () {
      final result = GameLaunchService.selectEmulatorForExtension(
        extension: 'boomdroid',
        emulators: models(),
        preferredId: 'dos.ra64.dosbox_pure',
        explicitChoice: false,
      );
      expect(result.uniqueId, boomdroidId);
      expect(result.unsupported, isFalse);
    });

    test('a DOS game still goes to the DOSBox default', () {
      for (final ext in ['zip', 'exe', '7z', 'conf']) {
        final result = GameLaunchService.selectEmulatorForExtension(
          extension: ext,
          emulators: models(),
          preferredId: 'dos.ra64.dosbox_pure',
          explicitChoice: false,
        );
        expect(result.uniqueId, 'dos.ra64.dosbox_pure', reason: ext);
      }
    });

    test('a DOS game skips BoomDroid when it is the automatic default', () {
      // An installed standalone becomes the automatic system default, so with
      // BoomDroid installed every DOS game starts out preferring it.
      final result = GameLaunchService.selectEmulatorForExtension(
        extension: 'zip',
        emulators: models(),
        preferredId: boomdroidId,
        explicitChoice: false,
      );
      expect(result.uniqueId, 'dos.ra64.dosbox_pure');
    });
  });
}
