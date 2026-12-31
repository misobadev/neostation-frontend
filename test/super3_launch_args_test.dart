import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/launcher_service.dart';

/// Super3 (https://github.com/izzy2lost/Super3) plays Sega Model 1, 2 and 3.
/// It picks the right core itself from the ROM name, so all three systems
/// launch it the same way.
void main() {
  for (final system in ['model1', 'model2', 'model3']) {
    test('$system: Super3 receives the game as its data URI', () {
      final json = jsonDecode(
        File('assets/systems/$system.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final super3 = (json['emulators'] as List)
          .cast<Map<String, dynamic>>()
          .singleWhere((e) => e['unique_id'] == '$system.com.izzy2lost.super3');

      // An alternative: each system keeps the default it already had.
      expect(super3['default_core'], isNot(true));
      final android = (super3['platforms'] as Map)['android'] as Map;
      expect(LauncherService.splitArgs(android['launch_arguments'] as String), [
        '-n',
        'com.izzy2lost.super3/.MainActivity',
        '-d',
        '{file.uri}',
      ]);
    });
  }
}
