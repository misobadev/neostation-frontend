import 'package:neostation/utils/xiso_duplicates.dart';
import 'package:test/test.dart';

/// Issue #661: HakuX writes `Game.xiso.iso` next to `Game.iso` on first boot,
/// and the library listed the game twice.
void main() {
  List<String> keep(List<String> paths) => dropIsosShadowedByXiso(
    paths,
    pathOf: (path) => path,
    nameOf: (path) => Uri.decodeComponent(path.split('/').last).split('/').last,
  );

  test('keeps the xiso and drops the iso it was made from', () {
    expect(
      keep([
        '/roms/xbox/Grand Theft Auto III (USA).iso',
        '/roms/xbox/Grand Theft Auto III (USA).xiso.iso',
        '/roms/xbox/Halo 2 (USA).iso',
      ]),
      [
        '/roms/xbox/Grand Theft Auto III (USA).xiso.iso',
        '/roms/xbox/Halo 2 (USA).iso',
      ],
    );
  });

  test('ignores case in names and extensions', () {
    expect(keep(['/roms/xbox/Game.ISO', '/roms/xbox/game.XISO.iso']), [
      '/roms/xbox/game.XISO.iso',
    ]);
  });

  test('an iso in another folder is a different game', () {
    expect(keep(['/roms/xbox/a/Game.iso', '/roms/xbox/b/Game.xiso.iso']), [
      '/roms/xbox/a/Game.iso',
      '/roms/xbox/b/Game.xiso.iso',
    ]);
  });

  test('a lone xiso is kept', () {
    expect(keep(['/roms/xbox/Game.xiso.iso']), ['/roms/xbox/Game.xiso.iso']);
  });

  test('other extensions with the same name are left alone', () {
    expect(keep(['/roms/xbox/Game.cso', '/roms/xbox/Game.xiso.iso']), [
      '/roms/xbox/Game.cso',
      '/roms/xbox/Game.xiso.iso',
    ]);
  });

  group('SAF URIs', () {
    const tree =
        'content://com.android.externalstorage.documents/tree/'
        'primary%3AEmulation%2FROMs/document/';

    String doc(String documentPath) =>
        tree + Uri.encodeComponent('primary:Emulation/ROMs/$documentPath');

    test('match by the folder inside the document id', () {
      expect(
        keep([doc('xbox/Game (USA).iso'), doc('xbox/Game (USA).xiso.iso')]),
        [doc('xbox/Game (USA).xiso.iso')],
      );
    });

    test('files in different folders of one tree stay apart', () {
      // Every document URI of a tree shares the same URI path up to the
      // encoded id, so splitting the URI itself on '/' would put them all in
      // one folder.
      expect(keep([doc('xbox/a/Game.iso'), doc('xbox/b/Game.xiso.iso')]), [
        doc('xbox/a/Game.iso'),
        doc('xbox/b/Game.xiso.iso'),
      ]);
    });
  });
}
