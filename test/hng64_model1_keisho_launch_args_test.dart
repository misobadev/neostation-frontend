import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/launcher_service.dart';

/// Hyper Neo Geo 64, Sega Model 1, and the Keisho emulator
/// (https://github.com/Keisho-Emu/Keisho), which plays Sega Model 1, 2 and 3.
void main() {
  Map<String, dynamic> read(String path) =>
      jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

  List<Map<String, dynamic>> emulators(String system) =>
      (read('assets/systems/$system.json')['emulators'] as List)
          .cast<Map<String, dynamic>>();

  List<String> androidArgs(Map<String, dynamic> emulator) {
    final android = (emulator['platforms'] as Map)['android'] as Map;
    return LauncherService.splitArgs(android['launch_arguments'] as String);
  }

  // The app only downloads the systems the manifest names.
  test('the manifest lists both new systems', () {
    final ids = (read('assets/manifest.json')['systems'] as List)
        .cast<String>();
    expect(ids, containsAll(['hng64', 'model1']));
  });

  test('the folder names people already use are scanned', () {
    List<String> folders(String system) =>
        ((read('assets/systems/$system.json')['system'] as Map)['folders']
                as List)
            .cast<String>();
    expect(folders('model1'), containsAll(['model1', 'sm1']));
    // RomM calls it hyper-neo-geo-64, RetroBat neogeo64.
    expect(
      folders('hng64'),
      containsAll(['hng64', 'hyper-neo-geo-64', 'neogeo64']),
    );
  });

  // FBNeo marks every Model 1 game as working; MAME does not yet run Virtua
  // Fighter. FBNeo has no Hyper Neo Geo 64 driver at all.
  test('Model 1 defaults to FBNeo and Hyper Neo Geo 64 to MAME', () {
    for (final (system, core) in [('model1', 'fbneo'), ('hng64', 'mame')]) {
      final defaults = emulators(system)
          .where((e) => e['default_core'] == true)
          .toList();
      expect(defaults, hasLength(3), reason: system);
      for (final emulator in defaults) {
        expect(
          androidArgs(emulator),
          containsAllInOrder(['--es', 'LIBRETRO', core]),
          reason: emulator['unique_id'] as String,
        );
      }
    }
  });

  for (final system in ['model1', 'model2', 'model3']) {
    test('$system: Keisho receives the game as its rom extra', () {
      final keisho = emulators(system).singleWhere(
        (e) => e['unique_id'] == '$system.io.github.keisho_emu.keisho',
      );
      expect(
        androidArgs(keisho),
        containsAllInOrder([
          '-n',
          'io.github.keisho_emu.keisho/.KeishoActivity',
          '--es',
          'rom',
          '{file.path}',
        ]),
      );
    });
  }
}
