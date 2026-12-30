import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/launcher_service.dart';

/// Package and activity names were read from each app's released APK:
/// BoxForever 3.2.4, WatermelonU 2.6.097020d-0.0.1, Fractal v0.3-beta and
/// Asterwake 2.0.4.
void main() {
  List<String> argsOf(String system, String uniqueId) {
    final json = jsonDecode(
      File('assets/systems/$system.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final emulator = (json['emulators'] as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((e) => e['unique_id'] == uniqueId);
    final platforms = emulator['platforms'] as Map<String, dynamic>;
    expect(platforms.keys, ['android'], reason: 'Android-only');
    return LauncherService.splitArgs(
      platforms['android']['launch_arguments'] as String,
    );
  }

  test('BoxForever gets the real path in rom_path', () {
    // Its activity keeps hakuX's class name under a package of its own.
    expect(argsOf('xbox', 'xbox.io.github.wannamingo.boxforever'), [
      '-n',
      'io.github.wannamingo.boxforever/com.rfandango.haku_x.LauncherActivity',
      '-a',
      'android.intent.action.VIEW',
      '-e',
      'rom_path',
      '{file.path}',
    ]);
  });

  test('Xbox scans the compressed images BoxForever plays', () {
    final json = jsonDecode(
      File('assets/systems/xbox.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(json['system']['extensions'], containsAll(['cci', 'cso', 'chd']));
  });

  const cemuForks = {
    'wiiu.info.cemu.cemu.watermelonu':
        'info.cemu.cemu.watermelonu/info.cemu.cemu.emulation.EmulationActivity',
    'wiiu.dev.dfd.fractal': 'dev.dfd.fractal/.emulation.EmulationActivity',
  };
  for (final MapEntry(key: id, value: component) in cemuForks.entries) {
    test('$id opens the game like the other Cemu ports', () {
      expect(argsOf('wiiu', id), [
        '-n',
        component,
        '-a',
        'android.intent.action.VIEW',
        '-d',
        '{file.uri}',
        '--activity-clear-task',
        '--activity-clear-top',
      ]);
    });
  }

  test('Asterwake starts through its Launch alias and comes back on Stop', () {
    expect(argsOf('switch', 'switch.dev.asterwake.android'), [
      '-n',
      'dev.asterwake.android/dev.asterwake.android.Launch',
      '-e',
      'return_to_frontend',
      'true',
      '-e',
      'title_id',
      '{file.switch_title_id}',
      '-e',
      'game',
      '{file.path}',
    ]);
  });
}
