import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/screens/game_screen/game_settings_dialog/game_settings_scrapping_tab.dart';
import 'package:path/path.dart' as p;

/// Changing a game's art by hand (Scrapping › Media): the picked image
/// replaces the art already there even when that file can't be written to,
/// as on Android when it belongs to another owner (an earlier install, or a
/// copy made over USB): only its folder has to be writable.
void main() {
  late Directory dir;
  late String source;
  late String target;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('replace_artwork_');
    source = p.join(dir.path, 'picked.png');
    await File(source).writeAsBytes([1, 2, 3, 4]);
    target = p.join(dir.path, 'box2d', 'Game.png');
  });

  tearDown(() async {
    final old = File(target);
    if (await old.exists()) await Process.run('chmod', ['644', target]);
    await dir.delete(recursive: true);
  });

  Future<void> leaveReadOnlyArt() async {
    await File(target).create(recursive: true);
    await File(target).writeAsBytes([9, 9]);
    await Process.run('chmod', ['444', target]);
  }

  test('art the app cannot write to is still replaced', () async {
    await leaveReadOnlyArt();
    // The file can't be opened for writing, which is how Android refused the
    // copy that used to put the art there ("Permission denied", errno 13).
    await expectLater(
      File(target).writeAsBytes([0]),
      throwsA(isA<FileSystemException>()),
    );

    await replaceArtworkFile(source, target);

    expect(await File(target).readAsBytes(), [1, 2, 3, 4]);
  }, testOn: '!windows');

  test('a game with no art yet gets its folder and file', () async {
    await replaceArtworkFile(source, target);

    expect(await File(target).readAsBytes(), [1, 2, 3, 4]);
  });

  test('nothing is left beside the art', () async {
    await leaveReadOnlyArt();
    await replaceArtworkFile(source, target);

    expect(
      Directory(p.dirname(target)).listSync().map((e) => p.basename(e.path)),
      ['Game.png'],
    );
  }, testOn: '!windows');
}
