import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/services/launcher_service.dart';
import 'package:neostation/utils/switch_title_extractor.dart';

import 'support/switch_cartridge.dart';

/// Peanuts Native and Asterwake play an `.nsp` or `.xci` as an entry of their
/// own library, found by Title ID, so the launch has to read the ID from the
/// file. A `.nup` or `.nutshell` still opens by path.
const _baseId = '01007EF00011E000';
const _updateId = '01007EF00011E800';

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('switch_title_id'));
  tearDown(() => root.deleteSync(recursive: true));

  String write(String name, List<int> bytes) =>
      (File('${root.path}/$name')..writeAsBytesSync(bytes)).path;

  group('SwitchTitleExtractor.launchTitleId', () {
    for (final extension in ['xci', 'xcz']) {
      test('reads the game from a cartridge image (.$extension)', () async {
        final path = write('Game.$extension', buildXci([_updateId, _baseId]));
        expect(await SwitchTitleExtractor.launchTitleId(path), _baseId);
      });
    }

    test('falls back to the Title ID in the file name', () async {
      final path = write('Game [$_baseId][v0].nsp', [1, 2, 3]);
      expect(await SwitchTitleExtractor.launchTitleId(path), _baseId);
    });

    test('gives nothing for an update, a .nup or an unreadable file', () async {
      for (final name in [
        'Game [$_updateId].nsp',
        'Game [$_baseId].nup',
        'Game.xci',
      ]) {
        final path = write(name, [1, 2, 3]);
        expect(
          await SwitchTitleExtractor.launchTitleId(path),
          isNull,
          reason: name,
        );
      }
    });
  });

  group('resolveAndroidLaunchFiles', () {
    Future<Map<String, String>> extrasFor(String path) async {
      final command = <String, dynamic>{
        'extras': [
          {'key': 'title_id', 'value': '{file.switch_title_id}'},
          {'key': 'game', 'value': path},
        ],
      };
      await LauncherService.instance.resolveAndroidLaunchFiles(
        command,
        GameModel(
          romname: 'Game',
          realname: 'Game',
          name: 'Game',
          year: '',
          developer: '',
          publisher: '',
          genre: '',
          players: '1',
          rating: 0,
          romPath: path,
        ),
      );
      return {
        for (final extra in command['extras'] as List)
          extra['key'] as String: extra['value'] as String,
      };
    }

    test('sends the Title ID of an .xci', () async {
      final path = write('Game.xci', buildXci([_baseId]));
      expect(await extrasFor(path), {'title_id': _baseId, 'game': path});
    });

    test('sends only the path of a .nup', () async {
      final path = write('Game [$_baseId].nup', [1]);
      expect(await extrasFor(path), {'game': path});
    });
  });
}
