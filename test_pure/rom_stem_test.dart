import 'package:neostation/utils/rom_stem.dart';
import 'package:test/test.dart';

/// NEO-285: a game list names a game by its file name, a library row
/// without the extension; per-game matches and keys go by the stem.
void main() {
  test('strips a file extension', () {
    expect(romStem('Game.gb'), 'Game');
    expect(romStem('Game (Disc 1).cue'), 'Game (Disc 1)');
    expect(romStem('Game.7z'), 'Game');
  });

  test('keeps a period that is part of the title', () {
    expect(romStem('Super Mario Bros. 3'), 'Super Mario Bros. 3');
    expect(romStem('Mr. Do.'), 'Mr. Do.');
    expect(romStem('Dr. Mario'), 'Dr. Mario');
    expect(romStem('Game'), 'Game');
    expect(romStem('.hidden'), '.hidden');
  });

  // NEO-300: save sync matches saves by the stem, so stripping too much makes
  // a game take another game's saves ("Super Mario Bros. 3" as "Super Mario
  // Bros"), and stripping too little makes it miss its own ("Game.arduboy").
  group('with the system\'s extensions', () {
    test('an extension longer than five characters is removed', () {
      expect(
        romStem('Arcodia.arduboy', extensions: ['hex', 'arduboy']),
        'Arcodia',
      );
    });

    test('an extension with a hyphen is removed', () {
      expect(
        romStem('Lemmings.fs-uae', extensions: ['adf', 'fs-uae']),
        'Lemmings',
      );
    });

    test('the extension is matched ignoring case', () {
      // Longer than five letters, so the rule without the list can't strip it.
      expect(romStem('Arcodia.ARDUBOY', extensions: ['arduboy']), 'Arcodia');
      expect(romStem('Arcodia.arduboy', extensions: ['ARDUBOY']), 'Arcodia');
    });

    test('a dot inside the title stays', () {
      expect(
        romStem('F-Zero X v1.1.z64', extensions: ['z64', 'n64']),
        'F-Zero X v1.1',
      );
      expect(
        romStem('Super Mario Bros. 3.nes', extensions: ['nes']),
        'Super Mario Bros. 3',
      );
    });

    test('a name that already lost its extension is left whole', () {
      expect(
        romStem('Super Mario Bros. 3', extensions: ['nes', 'zip']),
        'Super Mario Bros. 3',
      );
    });

    test('only one extension is removed', () {
      expect(romStem('Game.nes.nes', extensions: ['nes']), 'Game.nes');
    });

    test('the longest matching extension wins', () {
      expect(
        romStem('Celeste.p8.png', extensions: ['png', 'p8.png']),
        'Celeste',
      );
    });

    test('a leading dot in the list is accepted', () {
      expect(romStem('Zelda.nes', extensions: ['.nes']), 'Zelda');
    });

    test('an extension the system doesn\'t list falls back to the rule '
        'without the list', () {
      // The scanner can index an archive a system doesn't list.
      expect(romStem('Crash.zip', extensions: ['cue', 'chd']), 'Crash');
    });

    test('a name that is only an extension stays', () {
      expect(romStem('.nes', extensions: ['nes']), '.nes');
      // Never cut down to nothing.
      expect(romStem('.p8.png', extensions: ['p8.png']), isNotEmpty);
    });
  });

  // NEO-300: the library's short form of a name is the file name cut at its
  // last dot. cutExtension makes it from a full file name whatever the
  // extension's length, and leaves a dot that belongs to the title.
  group('cutExtension', () {
    test('removes an extension of any length', () {
      expect(cutExtension('Zelda.nes'), 'Zelda');
      expect(cutExtension('Arcodia.arduboy'), 'Arcodia');
      expect(cutExtension('Lemmings.fs-uae'), 'Lemmings');
      expect(cutExtension('F-Zero X v1.1.z64'), 'F-Zero X v1.1');
    });

    test('keeps a dot followed by a space or nothing', () {
      expect(cutExtension('Super Mario Bros. 3'), 'Super Mario Bros. 3');
      expect(cutExtension('Dr. Mario'), 'Dr. Mario');
      expect(cutExtension('Mr. Do.'), 'Mr. Do.');
    });

    test('keeps a name with no dot or only a leading one', () {
      expect(cutExtension('Zelda'), 'Zelda');
      expect(cutExtension('.nes'), '.nes');
    });

    test('removes only the last part', () {
      expect(cutExtension('Celeste.p8.png'), 'Celeste.p8');
    });
  });
}
