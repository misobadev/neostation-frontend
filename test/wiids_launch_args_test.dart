import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/launcher_service.dart';

/// WiiDS (https://github.com/Maddex712/WiiDS) runs a fixed set of Wii and
/// GameCube games natively on the AYN Thor, with a companion on the bottom
/// screen. Its public entry point is `FrontendLaunchActivity` (package
/// `io.github.maddex712.wiids`, classes under `com.driftdroid.android`, read
/// from the v2.0.0 APK). Sent the `PLAY` action with a disc's `content://`
/// URI, it reads the disc header, picks the matching game and opens it,
/// refusing discs it does not support (docs/FRONTEND_LAUNCHING.md).
///
/// WiiDS only plays a handful of discs, so it is listed after every Dolphin:
/// an installed Dolphin stays the system's automatic default.
void main() {
  const component =
      'io.github.maddex712.wiids/com.driftdroid.android.FrontendLaunchActivity';

  for (final systemId in ['wii', 'gc']) {
    group('$systemId.json', () {
      late List<Map<String, dynamic>> emulators;
      late Map<String, dynamic> wiids;

      setUpAll(() {
        final json = jsonDecode(
          File('assets/systems/$systemId.json').readAsStringSync(),
        ) as Map<String, dynamic>;
        emulators = (json['emulators'] as List).cast<Map<String, dynamic>>();
        wiids = emulators.singleWhere(
          (e) => e['unique_id'] == '$systemId.io.github.maddex712.wiids',
        );
      });

      test('WiiDS gets the disc URI through its frontend entry point', () {
        final platforms = wiids['platforms'] as Map<String, dynamic>;
        final android = platforms['android'] as Map<String, dynamic>;
        final args = LauncherService.splitArgs(
          android['launch_arguments'] as String,
        );

        expect(
          args,
          containsAllInOrder([
            '-n',
            component,
            '-a',
            'io.github.maddex712.wiids.action.PLAY',
            '-d',
            '{file.localuri}',
          ]),
        );
        expect(android['keep_saf_uri'], isTrue);
        expect(platforms.keys, ['android'], reason: 'WiiDS is Android-only');
      });

      test('every Dolphin comes before WiiDS', () {
        final wiidsIndex = emulators.indexOf(wiids);
        final lastDolphin = emulators.lastIndexWhere(
          (e) => (e['name'] as String).contains('Dolphin'),
        );
        expect(wiidsIndex, greaterThan(lastDolphin));
      });
    });
  }
}
