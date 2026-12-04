import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/launcher_service.dart';

/// Joey64 (https://github.com/JoeysRetroHandhelds/Joey64) is an N64 emulator
/// for Android. Frontends start a game with an explicit VIEW intent on
/// `MainActivity` whose data is the game's `content://` URI.
///
/// It must get the original SAF URI (`keep_saf_uri`): Joey64 has no storage
/// permission, so it reads the game only through the URI granted with the
/// intent, and it names saves, states and per-game settings after the file
/// name that URI resolves to. It ignores extras from other apps.
void main() {
  test('Joey64 opens N64 games through MainActivity with the SAF URI', () {
    final json = jsonDecode(
      File('assets/systems/n64.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final emulators = (json['emulators'] as List).cast<Map<String, dynamic>>();
    final joey = emulators.singleWhere(
      (e) => e['unique_id'] == 'n64.com.joeysretro.joey64',
    );

    final platforms = joey['platforms'] as Map<String, dynamic>;
    final android = platforms['android'] as Map<String, dynamic>;
    final args = LauncherService.splitArgs(
      android['launch_arguments'] as String,
    );

    expect(args, [
      '-n',
      'com.joeysretro.joey64/.MainActivity',
      '-a',
      'android.intent.action.VIEW',
      '-d',
      '{file.localuri}',
    ]);
    expect(android['keep_saf_uri'], isTrue);
    expect(platforms.keys, ['android'], reason: 'Joey64 is Android-only');
    expect(joey['default_core'], isNull, reason: 'not the default emulator');
  });

  test('N64 scans 64DD .d64 disks as well as .ndd', () {
    final json = jsonDecode(
      File('assets/systems/n64.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final extensions = (json['system'] as Map<String, dynamic>)['extensions'];
    expect(extensions, containsAll(['ndd', 'd64']));
  });
}
