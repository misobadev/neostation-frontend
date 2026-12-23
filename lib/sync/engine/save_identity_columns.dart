import 'save_identity.dart';
import 'system_aliases.dart';

/// A [SaveIdentity] as the sync record stores it: the four text columns of
/// `app_sync_items`.
///
/// | Save | system | game | kind | suffix |
/// |---|---|---|---|---|
/// | a game's | [GameKey.system] | [GameKey.name] | [gameSaveKind], [gameStateKind] | the suffix |
/// | a shared card | the system | the card's home | [sharedCardKind] | the card's name |
/// | a folder's file | null | the emulator | [folderFileKind] | the path |
///
/// The kind tells the types apart, so a game named like a card's home never
/// meets the card. A null kind is no identity. Every value is stored as the
/// identity holds it, but for the few characters [storedSaveText] escapes,
/// and is to be compared exactly.
///
/// **What is stored must not change** without a migration of the records
/// that hold it: a record stored another way is no longer found. That goes
/// for the kinds, for the escaping, and for how the values are worked out: a
/// new system alias (`saveSystemAliases`), another name for a card's home
/// ([SharedCardIdentity.home]), or another rule for a game's name or a
/// save's suffix is such a change.
typedef SaveIdentityColumns = ({
  String? system,
  String? game,
  String? kind,
  String? suffix,
});

/// The stored kinds, spelt out here, apart from any enum's names.
const String gameSaveKind = 'save';
const String gameStateKind = 'state';
const String sharedCardKind = 'card';
const String folderFileKind = 'folder';

/// [text] as the columns store it, for every value but the kind.
///
/// The database doesn't give every string back: `package:sqlite3` drops a
/// leading U+FEFF as it reads, and stores a lone surrogate (half a
/// character, which a Windows file name can hold) as U+FFFD, so two names
/// could become one. Both are stored as `\uXXXX`, in lower case, and a
/// backslash as `\\`; everything else is stored as it is.
String storedSaveText(String text) => text.replaceAllMapped(
  _escaped,
  (match) => match[0] == r'\'
      ? r'\\'
      : '\\u${match[0]!.codeUnitAt(0).toRadixString(16)}',
);

/// A backslash, U+FEFF, or a surrogate that is no half of a pair (`unicode`
/// takes a pair as one character).
final RegExp _escaped = RegExp(r'[\\\uFEFF\uD800-\uDFFF]', unicode: true);

/// The text [storedSaveText] stored as [stored]. A malformed escape is
/// answered with some text that isn't stored so: [saveIdentityOfColumns]
/// checks.
String _readSaveText(String stored) => stored.replaceAllMapped(
  _escape,
  (match) => match[1] == null
      ? r'\'
      : String.fromCharCode(int.parse(match[1]!, radix: 16)),
);

final RegExp _escape = RegExp(r'\\(?:\\|u([0-9a-f]{4}))');

/// The columns that store [identity]; all null for none.
SaveIdentityColumns saveIdentityColumns(SaveIdentity? identity) =>
    switch (identity) {
      null => (system: null, game: null, kind: null, suffix: null),
      GameSaveIdentity(:final game, :final kind, :final suffix) => (
        system: storedSaveText(game.system),
        game: storedSaveText(game.name),
        kind: switch (kind) {
          SaveKind.save => gameSaveKind,
          SaveKind.state => gameStateKind,
        },
        suffix: storedSaveText(suffix),
      ),
      SharedCardIdentity(:final system, :final home, :final cardName) => (
        system: storedSaveText(system),
        game: storedSaveText(home),
        kind: sharedCardKind,
        suffix: storedSaveText(cardName),
      ),
      FolderFileIdentity(:final emulator, :final path) => (
        system: null,
        game: storedSaveText(emulator),
        kind: folderFileKind,
        suffix: storedSaveText(path),
      ),
    };

/// The identity [columns] store, or null for none: a null kind, or columns
/// [saveIdentityColumns] never writes (an unknown kind, a missing field, a
/// malformed escape, a system known by another id), which no lookup by the
/// identity would find.
SaveIdentity? saveIdentityOfColumns(SaveIdentityColumns columns) {
  final (:system, :game, :kind, :suffix) = columns;
  if (game == null || suffix == null) return null;
  final name = _readSaveText(game);
  final rest = _readSaveText(suffix);
  final on = system == null ? null : _readSaveText(system);
  final identity = switch ((kind, on)) {
    (gameSaveKind, final on?) => GameSaveIdentity(
      GameKey.stem(on, name),
      SaveKind.save,
      rest,
    ),
    (gameStateKind, final on?) => GameSaveIdentity(
      GameKey.stem(on, name),
      SaveKind.state,
      rest,
    ),
    (sharedCardKind, final on?) => SharedCardIdentity(
      canonicalSaveSystem(on),
      name,
      rest,
    ),
    (folderFileKind, null) => FolderFileIdentity(name, rest),
    _ => null,
  };
  return saveIdentityColumns(identity) == columns ? identity : null;
}
