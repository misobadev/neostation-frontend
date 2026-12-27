import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_identity_columns.dart';

// What a save is, as the sync record's four columns store it.
void main() {
  final game = GameKey.stem('snes', 'Zelda');

  // The strings are spelt out, so a change to what records hold fails here.
  final stored = <String, (SaveIdentity, SaveIdentityColumns)>{
    'a game\'s save': (
      GameSaveIdentity(game, SaveKind.save, '.srm'),
      (system: 'snes', game: 'zelda', kind: 'save', suffix: '.srm'),
    ),
    'a game\'s state': (
      GameSaveIdentity(game, SaveKind.state, '.state1'),
      (system: 'snes', game: 'zelda', kind: 'state', suffix: '.state1'),
    ),
    'a shared card': (
      const SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2'),
      (system: 'ps2', game: 'retroarch', kind: 'card', suffix: 'mcd001.ps2'),
    ),
    'a folder\'s file': (
      const FolderFileIdentity('dolphin', 'gc/card a/gzle.gci'),
      (
        system: null,
        game: 'dolphin',
        kind: 'folder',
        suffix: 'gc/card a/gzle.gci',
      ),
    ),
    'a save with nothing after its game\'s name': (
      GameSaveIdentity(game, SaveKind.save, ''),
      (system: 'snes', game: 'zelda', kind: 'save', suffix: ''),
    ),
  };
  for (final MapEntry(key: what, value: (identity, columns))
      in stored.entries) {
    test('$what is stored as its columns and reads back', () {
      expect(saveIdentityColumns(identity), columns);
      expect(saveIdentityOfColumns(columns), identity);
    });
  }

  test('a backslash, U+FEFF and a lone surrogate are stored escaped, and '
      'nothing else is', () {
    const written = {
      r'a\b': r'a\\b',
      '\uFEFFa\uFEFF': r'\ufeffa\ufeff',
      '\uD800a\uDFFF': r'\ud800a\udfff',
      r'\ufeff': r'\\ufeff',
      '\u{1F600} %_\'"/é\uFFFD': '\u{1F600} %_\'"/é\uFFFD',
    };
    for (final MapEntry(key: name, value: text) in written.entries) {
      for (final (identity, columns) in [
        // A system's id is trimmed, of U+FEFF too.
        (
          GameSaveIdentity(
            GameKey.stem('x${name}x', name),
            SaveKind.save,
            name,
          ),
          (system: 'x${text}x', game: text, kind: 'save', suffix: text),
        ),
        (
          SharedCardIdentity('x${name}x', name, name),
          (system: 'x${text}x', game: text, kind: 'card', suffix: text),
        ),
        (
          FolderFileIdentity(name, name),
          (system: null, game: text, kind: 'folder', suffix: text),
        ),
      ]) {
        expect(saveIdentityColumns(identity), columns);
        expect(saveIdentityOfColumns(columns), identity);
      }
    }
  });

  for (final (what, text) in [
    ('that is cut short', r'a\'),
    ('of another letter', r'\n'),
    ('with too few digits', r'\ufef'),
    ('with no digits', r'\uzzzz'),
    ('of a character stored as it is', r'\u0041'),
    ('spelt in capitals', r'\uFEFF'),
    ('of both halves of one character', r'\ud83d\ude00'),
    ('left out', '\uFEFFa'),
  ]) {
    test('an escape $what reads as no identity', () {
      for (final columns in [
        (system: 'a', game: text, kind: 'save', suffix: 'b'),
        (system: 'a', game: 'b', kind: 'state', suffix: text),
        (system: text, game: 'b', kind: 'card', suffix: 'c'),
        (system: null, game: 'a', kind: 'folder', suffix: text),
      ]) {
        expect(saveIdentityOfColumns(columns), isNull);
      }
    });
  }

  test('columns no lookup would find again read as no identity: a system '
      'known by another id, or a name with capitals', () {
    for (final columns in [
      (system: 'md', game: 'a', kind: 'save', suffix: 'b'),
      (system: 'md', game: 'a', kind: 'card', suffix: 'b'),
      (system: 'nes', game: 'A', kind: 'save', suffix: 'b'),
    ]) {
      expect(saveIdentityOfColumns(columns), isNull);
    }
  });

  test('no identity is stored as nulls and reads back as none', () {
    const none = (system: null, game: null, kind: null, suffix: null);
    expect(saveIdentityColumns(null), none);
    expect(saveIdentityOfColumns(none), isNull);
  });

  test('identities of different types made of the same strings are stored '
      'apart', () {
    final key = GameKey.stem('ps2', 'a');
    final columns = [
      GameSaveIdentity(key, SaveKind.save, 'b'),
      GameSaveIdentity(key, SaveKind.state, 'b'),
      const SharedCardIdentity('ps2', 'a', 'b'),
      const FolderFileIdentity('a', 'b'),
    ].map(saveIdentityColumns);
    expect(columns.toSet(), hasLength(4));
  });

  final unreadable = <String, SaveIdentityColumns>{
    'an unknown kind': (system: 'a', game: 'b', kind: 'saves', suffix: 'c'),
    'no kind': (system: 'a', game: 'b', kind: null, suffix: 'c'),
    'a save with no system': (
      system: null,
      game: 'b',
      kind: 'save',
      suffix: 'c',
    ),
    'a state with no game': (
      system: 'a',
      game: null,
      kind: 'state',
      suffix: 'c',
    ),
    'a card with no name': (system: 'a', game: 'b', kind: 'card', suffix: null),
    'a folder\'s file with no path': (
      system: null,
      game: 'b',
      kind: 'folder',
      suffix: null,
    ),
    'a folder\'s file with a system': (
      system: 'a',
      game: 'b',
      kind: 'folder',
      suffix: 'c',
    ),
  };
  for (final MapEntry(key: what, value: columns) in unreadable.entries) {
    test('$what reads as no identity', () {
      expect(saveIdentityOfColumns(columns), isNull);
    });
  }
}
