import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/android_service.dart';
import 'package:neostation/utils/custom_emulator_launch.dart';

LaunchTemplate _android(String id, String arguments, [Map? extra]) => (
  uniqueId: id,
  name: id,
  config: {'launch_arguments': arguments, ...?extra},
);

AppActivity _activity(
  String name, {
  bool launcher = false,
  bool opens = false,
}) => (name: name, isLauncher: launcher, opensFiles: opens);

void main() {
  final ppsspp = _android(
    'psp.ppsspp',
    '-n org.ppsspp.ppsspp/org.ppsspp.ppsspp.PpssppActivity\n'
        '  -a android.intent.action.VIEW\n  -d "{file.uri}"',
    {'keep_saf_uri': true},
  );
  final relative = _android(
    'gba.duo',
    '-n com.gba.duo/.library.LaunchActivity -d "{file.localuri}"',
  );
  final core = _android(
    'psp.ra64.ppsspp',
    '-n com.retroarch.aarch64/com.retroarch.Future --es ROM "{file.path}" '
        '--es LIBRETRO "ppsspp"',
  );

  group('Android', () {
    test('a fork that kept the activity class is recognised and launched '
        'like the original', () {
      final activities = [
        _activity('org.fork.Home', launcher: true),
        _activity('org.ppsspp.ppsspp.PpssppActivity'),
      ];
      final template = CustomEmulatorLaunch.suggestTemplate([
        relative,
        ppsspp,
      ], activities);
      expect(template?.uniqueId, 'psp.ppsspp');

      final config = CustomEmulatorLaunch.androidConfig(
        package: 'org.ppsspp.duo',
        activity: CustomEmulatorLaunch.resolveActivity(
          template,
          activities,
          'org.ppsspp.duo',
        ),
        arguments: CustomEmulatorLaunch.argumentsFor(
          template,
          isAndroid: true,
          package: 'org.ppsspp.duo',
        ),
        template: template,
      );
      expect(config, {
        'keep_saf_uri': true,
        'launch_arguments':
            '-n org.ppsspp.duo/org.ppsspp.ppsspp.PpssppActivity '
            '-a android.intent.action.VIEW -d "{file.uri}"',
      });
    });

    test('a class that moved with the package is found', () {
      expect(
        CustomEmulatorLaunch.resolveActivity(relative, [
          _activity('com.new.gba.Home', launcher: true),
          _activity('com.new.gba.library.LaunchActivity'),
        ], 'com.new.gba'),
        'com.new.gba.library.LaunchActivity',
      );
    });

    test(
      'without a template, a screen that opens files beats the launcher',
      () {
        final launcher = _activity('a.Home', launcher: true);
        expect(
          CustomEmulatorLaunch.resolveActivity(null, [
            launcher,
            _activity('a.Play', opens: true),
          ], 'a'),
          'a.Play',
        );
        expect(
          CustomEmulatorLaunch.resolveActivity(null, [launcher], 'a'),
          'a.Home',
        );
        expect(CustomEmulatorLaunch.resolveActivity(null, [], 'a'), isNull);
      },
    );

    test('RetroArch sees its own cores and other apps never do', () {
      final all = [ppsspp, relative, core];
      List<String> ids(String target) => [
        for (final t in CustomEmulatorLaunch.templatesFor(
          target,
          all,
          isAndroid: true,
        ))
          t.uniqueId,
      ];
      expect(ids('com.retroarch.aarch64'), ['psp.ra64.ppsspp']);
      expect(ids('com.retroarch'), isEmpty);
      expect(ids('org.fork'), ['psp.ppsspp', 'gba.duo']);
    });

    test('package names inside arguments follow the new app, class names '
        'do not', () {
      final template = _android(
        'x',
        '-n com.old/com.old.Main --es cfg "/data/com.old/files" '
            '--es cls "com.old.Main"',
      );
      expect(
        CustomEmulatorLaunch.argumentsFor(
          template,
          isAndroid: true,
          package: 'com.new',
        ),
        '--es cfg "/data/com.new/files" --es cls "com.old.Main"',
      );
    });

    test('a -n written by the user wins over the screen that was found', () {
      final config = CustomEmulatorLaunch.androidConfig(
        package: 'a',
        activity: 'a.Home',
        arguments: '-n a/a.Other -d "{file.uri}"',
      );
      expect(config['launch_arguments'], '-n a/a.Other -d "{file.uri}"');
    });

    test('folder launches are readdressed too', () {
      final config = CustomEmulatorLaunch.androidConfig(
        package: 'com.new',
        activity: 'com.old.Main',
        arguments: '-d "{file.uri}"',
        template: _android('x', '-n com.old/.Main -d "{file.uri}"', {
          'directory_launch_arguments':
              '-n com.old/.Main --es dir "{file.path}"',
        }),
      );
      expect(
        config['directory_launch_arguments'],
        '-n com.new/com.old.Main --es dir "{file.path}"',
      );
    });
  });

  group('desktop', () {
    test("keeps the original's arguments but not its install hints", () {
      final LaunchTemplate dolphin = (
        uniqueId: 'gc.dolphin',
        name: 'Dolphin',
        config: {
          'executable': 'dolphin-emu',
          'flatpak': 'org.DolphinEmu.dolphin-emu',
          'emudeck_launcher': 'dolphin.sh',
          'args': '-b -e "{file.path}"',
        },
      );
      expect(
        CustomEmulatorLaunch.desktopConfig(
          executable: '/opt/fork/dolphin',
          arguments: CustomEmulatorLaunch.argumentsFor(
            dolphin,
            isAndroid: false,
          ),
          template: dolphin,
        ),
        {'executable': '/opt/fork/dolphin', 'args': '-b -e "{file.path}"'},
      );
    });
  });

  test('arguments that never mention the game are caught', () {
    expect(CustomEmulatorLaunch.passesGame('--fullscreen'), isFalse);
    expect(CustomEmulatorLaunch.passesGame('-e "{file.path}"'), isTrue);
    expect(CustomEmulatorLaunch.passesGame('{tags.vita_game_id}'), isTrue);
  });
}
