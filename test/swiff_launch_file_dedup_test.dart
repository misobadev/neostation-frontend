import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_database_service.dart';

/// Swiff's Frontend sync writes `Game.swiffid` beside `Game.swf`. Opening the
/// `.swiffid` plays the game; opening the `.swf` only imports it again, so the
/// scan keeps one entry per game: the one that plays.
void main() {
  List<String> kept(List<String> paths) => [
    for (final e in SqliteDatabaseService.filterDeduplicatedRoms([
      for (final p in paths) RomEntry(path: p, filename: p.split('/').last),
    ]))
      e.filename,
  ];

  test('a synced game is listed once, by its .swiffid', () {
    expect(
      kept([
        '/roms/flash/Fills and Lines.swf',
        '/roms/flash/Fills and Lines.swiffid',
      ]),
      ['Fills and Lines.swiffid'],
    );
  });

  test('matching ignores case', () {
    expect(kept(['/roms/flash/Game.SWF', '/roms/flash/game.swiffid']), [
      'game.swiffid',
    ]);
  });

  test('a .swf without a .swiffid stays, as on desktop', () {
    expect(
      kept([
        '/roms/flash/Synced.swf',
        '/roms/flash/Synced.swiffid',
        '/roms/flash/Loose.swf',
      ]),
      ['Synced.swiffid', 'Loose.swf'],
    );
  });

  test('a .swiffid only hides the .swf in its own folder', () {
    expect(
      kept(['/roms/flash/a/Game.swiffid', '/roms/flash/b/Game.swf']),
      unorderedEquals(['Game.swiffid', 'Game.swf']),
    );
  });

  test('disc images still collapse to their cue sheet', () {
    expect(kept(['/roms/psx/Game.cue', '/roms/psx/Game.bin']), ['Game.cue']);
  });
}
