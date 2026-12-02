import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/launcher_service.dart';

/// Flash games (`.swf`) run on Swiff (https://github.com/NaviVani-dev/Swiff)
/// on Android and on Ruffle (https://github.com/ruffle-rs/ruffle) on desktop.
///
/// Swiff is closed source; its manifest (v1.4.1) declares `MainActivity` with a
/// VIEW filter for `content://…/*.swf` and `application/x-shockwave-flash`, so
/// it gets the original SAF URI (`keep_saf_uri`) with the read grant attached.
/// A raw `.swf` sent to Swiff is imported into its library rather than played;
/// the `.swiffid` its Frontend sync writes beside it is what plays.
/// Ruffle's CLI takes the movie as its positional `FILE`, plus `--fullscreen`
/// and `--no-gui` (hides its menu bar).
void main() {
  late Map<String, dynamic> flash;
  late List<Map<String, dynamic>> emulators;

  setUpAll(() {
    flash = jsonDecode(
      File('assets/systems/flash.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    emulators = (flash['emulators'] as List).cast<Map<String, dynamic>>();
  });

  Map<String, dynamic> emulator(String id) =>
      emulators.singleWhere((e) => e['unique_id'] == id);

  test('the system picks up .swf files from the usual folders', () {
    final system = flash['system'] as Map<String, dynamic>;

    expect(system['id'], 'flash');
    // .swiffid is the launch file Swiff's Frontend sync writes per game.
    expect(system['extensions'], ['swf', 'swiffid']);
    expect(system['folders'], contains('flash'));
  });

  test('Swiff opens the SAF URI through MainActivity', () {
    final platforms =
        emulator('flash.io.navivani.swiff')['platforms']
            as Map<String, dynamic>;
    final android = platforms['android'] as Map<String, dynamic>;
    final args = LauncherService.splitArgs(
      android['launch_arguments'] as String,
    );

    expect(
      args,
      containsAllInOrder([
        '-n',
        'io.navivani.swiff/.MainActivity',
        '-a',
        'android.intent.action.VIEW',
        '-d',
        '{file.localuri}',
        '-t',
        'application/x-shockwave-flash',
      ]),
    );
    expect(android['keep_saf_uri'], isTrue);
    expect(platforms.keys, ['android'], reason: 'Swiff is Android-only');
  });

  test('Ruffle starts the movie fullscreen on every desktop', () {
    final platforms =
        emulator('flash.rs.ruffle.ruffle')['platforms'] as Map<String, dynamic>;

    expect(platforms.keys, unorderedEquals(['windows', 'linux', 'macos']));
    expect(platforms['windows']['executable'], 'ruffle.exe');
    expect(platforms['linux']['executable'], 'ruffle');
    expect(platforms['linux']['flatpak'], 'rs.ruffle.Ruffle');
    expect(platforms['macos']['executable'], 'Ruffle.app');

    expect(
      emulator('flash.rs.ruffle.ruffle')['description'],
      isNot(contains('swiffid')),
      reason: 'a .swiffid is a Swiff library id, not a movie Ruffle can open',
    );

    for (final platform in platforms.values.cast<Map<String, dynamic>>()) {
      expect(LauncherService.splitArgs(platform['args'] as String), [
        '--fullscreen',
        '--no-gui',
        '{file.path}',
      ]);
    }
  });

  test('the manifest ships the new system over the air', () {
    final manifest = jsonDecode(
      File('assets/manifest.json').readAsStringSync(),
    ) as Map<String, dynamic>;

    expect(manifest['systems'], contains('flash'));
  });
}
