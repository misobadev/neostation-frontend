import 'package:path/path.dart' as p;

import '../../utils/kept_save_copy.dart';
import '../../utils/rom_stem.dart';
import 'system_aliases.dart';

/// Which save a file is, for the one save sync engine NeoSync and RomM will
/// share. Pure rules: no files, database or Flutter.
///
/// **A save is identified by its game, its kind and its suffix. Folders are
/// never part of the identity**, with two exceptions: a Switch save found by
/// its title id keeps the path from the folder above the title id as its
/// suffix ([SwitchTitleIdMatcher]), and a [FolderFileIdentity] is its path
/// in the emulator's folder. `saves/Game.srm` and `saves/FCEUmm/Game.srm`
/// are one save, so one identity can have several files on a device, and
/// nothing here assumes an identity is unique per file.
///
/// * The game ([GameKey]): the system, with [saveSystemAliases] folded, and
///   the ROM's name without its extension, compared ignoring case; for a
///   Switch game with a title id, the title id ([SaveGame.key]).
/// * The kind ([SaveKind]): which of RetroArch's two roots the file is in.
/// * The suffix: what follows the game's name in the file's name, in lower
///   case ([saveSuffix]).
///
/// Outside any game: a memory card every game of its system shares
/// ([SharedCardIdentity]), and a file of a standalone emulator's folder that
/// is no game's ([FolderFileIdentity]).
///
/// Kept copies of saves, RetroArch's thumbnails and Flycast's per-game VMUs
/// are never saves ([isNeverASave], [isFlycastPerGameVmuName]):
/// [identifySave] filters them itself and gives them no identity, so callers
/// need not.
///
/// A file's identity depends on the library of the device naming it (see
/// [identifySave]): a limit to be handled when the engine is wired.
///
/// The system list is in `system_aliases.dart`, beside this file.
sealed class SaveIdentity {
  const SaveIdentity();
}

/// A save of one game: [game], [kind] and [suffix] (lower case, such as
/// `.srm`, `.state1`, `.state.auto` or `_1.mcd`; for a Switch save found by
/// its title id, the path from the folder above the title id, which holds a
/// `/` as no name's suffix can).
final class GameSaveIdentity extends SaveIdentity {
  const GameSaveIdentity(this.game, this.kind, this.suffix);

  final GameKey game;
  final SaveKind kind;
  final String suffix;

  @override
  bool operator ==(Object other) =>
      other is GameSaveIdentity &&
      other.game == game &&
      other.kind == kind &&
      other.suffix == suffix;

  @override
  int get hashCode => Object.hash(game, kind, suffix);

  @override
  String toString() => 'GameSaveIdentity($game, ${kind.name}, $suffix)';
}

/// Where a memory card lives when RetroArch keeps it, for
/// [SharedCardIdentity.home].
const String retroArchCardHome = 'retroarch';

/// A memory card every game of [system] shares (a PS2 `.ps2` card, a
/// Dreamcast `vmu_save*.bin`; see [isSystemMemoryCard]), by where it lives
/// and its name.
///
/// [home] keeps apart the cards NeoSync keeps apart today: RetroArch's
/// ([retroArchCardHome]), in its saves folder or its system folder alike, or
/// a standalone emulator's card format ([memoryCardFormatOf]), so two
/// emulators that write one format (AetherSX2 and NetherSX2) share a card and
/// two that don't never do. [system] is the canonical id
/// ([canonicalSaveSystem]) and [cardName] the card's file name in lower case,
/// as [identifySave] gives them.
final class SharedCardIdentity extends SaveIdentity {
  const SharedCardIdentity(this.system, this.home, this.cardName);

  final String system;
  final String home;
  final String cardName;

  @override
  bool operator ==(Object other) =>
      other is SharedCardIdentity &&
      other.system == system &&
      other.home == home &&
      other.cardName == cardName;

  @override
  int get hashCode => Object.hash(SharedCardIdentity, system, home, cardName);

  @override
  String toString() => 'SharedCardIdentity($system, $home, $cardName)';
}

/// A file of a standalone emulator's save folder that is no game's (a
/// Dolphin `.gci`, a PSP `SAVEDATA` file), synced per folder: [emulator] and
/// [path], the file's path inside the folder with forward slashes. Both are
/// in lower case, as [identifySave] gives them, so every OS names a file
/// alike, as NeoSync's `CloudPathBuilder.canonicalSaveKey` does.
final class FolderFileIdentity extends SaveIdentity {
  const FolderFileIdentity(this.emulator, this.path);

  final String emulator;
  final String path;

  @override
  bool operator ==(Object other) =>
      other is FolderFileIdentity &&
      other.emulator == emulator &&
      other.path == path;

  @override
  int get hashCode => Object.hash(FolderFileIdentity, emulator, path);

  @override
  String toString() => 'FolderFileIdentity($emulator, $path)';
}

/// Whether a game's file is a save or a save state.
enum SaveKind {
  save,
  state;

  /// The kind of a RetroArch file by the root its [relativePath] starts with,
  /// as `LocalSaveFile.relativePath` gives it: `states/` is a state; `saves/`,
  /// or any other start, a save (NeoSync files a RetroArch file outside both
  /// roots under `saves/`).
  static SaveKind ofRetroArchPath(String relativePath) =>
      _normalisePath(relativePath).toLowerCase().startsWith('states/')
      ? SaveKind.state
      : SaveKind.save;
}

/// A game, as saves know it: its system ([canonicalSaveSystem], so `md` and
/// `genesis` are one) and [name], in lower case: its ROM's name without its
/// extension or, for a Switch save found by its title id, the title id.
final class GameKey {
  const GameKey._(this.system, this.name);

  /// The game of the ROM file [romFileName] on [system].
  ///
  /// [romFileName] is the ROM's whole file name, extension included
  /// (`Pokemon v1.1.gba`), and [extensions] the system's (as
  /// `SystemModel.extensions` lists them): [romStem] removes the longest of
  /// them the name ends with, as NeoSync's save finder does. A name already
  /// cut is cut again (`Pokemon v1.1` would lose `.1`), so one in hand goes
  /// to [GameKey.stem].
  factory GameKey.of(
    String system,
    String romFileName, {
    required Iterable<String> extensions,
  }) => GameKey.stem(system, romStem(romFileName, extensions: extensions));

  /// The game named [stem] on [system]: a ROM's name already without its
  /// extension (a server's record of a game), or a title id. Taken as it is,
  /// in lower case.
  factory GameKey.stem(String system, String stem) =>
      GameKey._(canonicalSaveSystem(system), stem.toLowerCase());

  final String system;
  final String name;

  @override
  bool operator ==(Object other) =>
      other is GameKey && other.system == system && other.name == name;

  @override
  int get hashCode => Object.hash(system, name);

  @override
  String toString() => 'GameKey($system, $name)';
}

/// A game a file may belong to: what the rule needs of a library game.
class SaveGame {
  SaveGame({
    required this.system,
    required this.romFileName,
    required this.extensions,
    this.titleId,
  });

  /// The game's system folder name, as `GameModel.systemFolderName`.
  final String system;

  /// The ROM's whole file name, extension included ([GameKey.of]), as
  /// `GameModel.romname` gives it. Not `DatabaseGameModel.romname`, which is
  /// already cut at its last dot: "Pokemon v1.1" would lose ".1".
  final String romFileName;

  /// The system's extensions, as `SystemModel.extensions` ([GameKey.of]).
  final Iterable<String> extensions;

  /// The game's title id, which [SwitchTitleIdMatcher] or
  /// [XboxTitleIdMatcher] matches by.
  final String? titleId;

  /// The ROM's name without its extension, in lower case: what a save named
  /// after the game starts with ([NameSaveMatcher]).
  late final String romName = romStem(
    romFileName,
    extensions: extensions,
  ).toLowerCase();

  /// The game's key: for a Switch or Xbox game with a valid title id, the title
  /// id for every match, so differently named ROMs of the same game share an
  /// identity. Otherwise it is the ROM's name ([GameKey.of]).
  late final GameKey key = switch (canonicalSaveSystem(system)) {
    'switch' when switchTitleIdOf(titleId) != null => GameKey.stem(
      system,
      switchTitleIdOf(titleId)!,
    ),
    'xbox' when xboxTitleIdOf(titleId) != null => GameKey.stem(
      system,
      xboxTitleIdOf(titleId)!,
    ),
    _ => GameKey.stem(system, romName),
  };
}

/// [titleId] trimmed and in lower case when it is a Switch title id (sixteen
/// hexadecimal digits), else null.
String? switchTitleIdOf(String? titleId) {
  final id = titleId?.trim().toLowerCase();
  return id != null && _titleIdPattern.hasMatch(id) ? id : null;
}

/// An original-Xbox save directory is named with the eight-digit hexadecimal
/// title ID hakuX exposes below E:\UDATA.
String? xboxTitleIdOf(String? titleId) {
  final id = titleId?.trim().toLowerCase();
  return id != null && _xboxTitleIdPattern.hasMatch(id) ? id : null;
}

final RegExp _titleIdPattern = RegExp(r'^[0-9a-f]{16}$');
final RegExp _xboxTitleIdPattern = RegExp(r'^[0-9a-f]{8}$');

/// A file as the rule sees it.
class SaveFile {
  const SaveFile(this.relativePath, {this.folderEmulator});

  /// For a RetroArch file, its path under RetroArch's save folders, starting
  /// with its root (`saves/` or `states/`), as `LocalSaveFile.relativePath`
  /// gives it. For a standalone emulator's file, its path inside that
  /// emulator's save folder. Either separator.
  final String relativePath;

  /// The emulator whose standalone save folder the file is in (as
  /// `LocalSaveFile.customFolderEmulator`), or null for a RetroArch file.
  final String? folderEmulator;

  /// A RetroArch file's kind by its root ([SaveKind.ofRetroArchPath]). A
  /// standalone emulator's file is a save, whatever folders its path has: the
  /// folder has no RetroArch roots, and its states are told apart by their
  /// suffix.
  SaveKind get kind => folderEmulator == null
      ? SaveKind.ofRetroArchPath(relativePath)
      : SaveKind.save;
}

/// That a file is a game's save, as a [SaveMatcher] found it.
class SaveMatch {
  const SaveMatch(this.key, this.suffix, this.rank);

  /// The game the file is a save of.
  final GameKey key;

  /// The identity's suffix, in lower case.
  final String suffix;

  /// Of several games a file matches, the one with the highest rank owns it
  /// ([identifySave]). [NameSaveMatcher] ranks by the length of the game's
  /// name, so the longer name wins; [SwitchTitleIdMatcher] ranks a title id
  /// above any name.
  final int rank;
}

/// How a system's files are told to be a game's.
abstract interface class SaveMatcher {
  /// [game]'s match for the file at [relativePath] (forward slashes), or
  /// null when the file isn't [game]'s.
  SaveMatch? match(String relativePath, SaveGame game);
}

/// The rule for every system without its own ([saveMatcherFor]): a file is
/// a game's when its name, ignoring case, is the game's name followed by a
/// suffix ([saveSuffix]). Only the file's name counts, never its folders.
class NameSaveMatcher implements SaveMatcher {
  const NameSaveMatcher();

  @override
  SaveMatch? match(String relativePath, SaveGame game) {
    final name = game.romName;
    final suffix = saveSuffix(p.posix.basename(relativePath), name);
    return suffix == null ? null : SaveMatch(game.key, suffix, name.length);
  }
}

/// Switch: a file is a game's when one of the folders in its path is the
/// game's title id (sixteen hexadecimal digits, ignoring case), as emulators
/// keep a game's saves under its title id, below the user's own folders.
///
/// Such a save is keyed by the title id ([SaveGame.key]), not the ROM's
/// name, so devices whose ROMs are named differently pair it. Its suffix is
/// the file's path from the folder just above the title id (the user's), in
/// lower case with forward slashes: two users' saves of one game stay apart,
/// and the folders above, which depend on where each device's save folder is
/// set (`nand/user/save/` or `nand/user/save/0000000000000000/`), don't count.
/// A save folder set to the user's own folder leaves no user folder above the
/// title id, so the suffix starts at the title id and differs from the one a
/// device with the folder set higher works out: a known limit. A game
/// without a valid title id ([switchTitleIdOf]), or a file in no title id's
/// folder, falls back to [NameSaveMatcher]; a title id outranks any name.
///
/// Only the path inside the save folder is looked at: a save folder set to a
/// title id's own folder hides the title id. A Switch game's save folder as a
/// whole belongs to the step of unification that syncs saves kept in folders
/// by title id; this matcher names its files until then.
class SwitchTitleIdMatcher implements SaveMatcher {
  const SwitchTitleIdMatcher();

  /// Above any name's length.
  static const int titleIdRank = 1 << 30;

  @override
  SaveMatch? match(String relativePath, SaveGame game) {
    final titleId = switchTitleIdOf(game.titleId);
    return _matchTitleId(relativePath, game, titleId);
  }
}

/// Xbox: hakuX stores each game's saves below its eight-digit title ID.
class XboxTitleIdMatcher implements SaveMatcher {
  const XboxTitleIdMatcher();

  @override
  SaveMatch? match(String relativePath, SaveGame game) {
    return _matchTitleId(relativePath, game, xboxTitleIdOf(game.titleId));
  }
}

SaveMatch? _matchTitleId(String relativePath, SaveGame game, String? titleId) {
  final path = _normalisePath(relativePath).toLowerCase();
  if (titleId != null && path.isNotEmpty) {
    final parts = p.posix.split(path);
    // Folders only: never the file's own name.
    final at = parts.sublist(0, parts.length - 1).indexOf(titleId);
    if (at >= 0) {
      return SaveMatch(
        game.key,
        parts.sublist(at > 0 ? at - 1 : 0).join('/'),
        SwitchTitleIdMatcher.titleIdRank,
      );
    }
  }
  return const NameSaveMatcher().match(relativePath, game);
}

/// The matcher for [system]'s files, or [NameSaveMatcher] for systems without
/// a title-id folder convention.
SaveMatcher saveMatcherFor(String system) =>
    switch (canonicalSaveSystem(system)) {
      'switch' => const SwitchTitleIdMatcher(),
      'xbox' => const XboxTitleIdMatcher(),
      _ => const NameSaveMatcher(),
    };

/// The suffix [fileName] has after the game's name [stem] (lower case, as
/// [GameKey.name]), in lower case, or null when [fileName] isn't named as one
/// of that game's files.
///
/// [fileName], ignoring case, must start with [stem] and continue with a
/// suffix made of extension-like parts only: optionally an `_` and digits (a
/// slot or card number: DuckStation's `_1.mcd`, Mesen's `_1.mss`), then one
/// or more parts, each a `.` and one or more of `a`-`z`, `0`-`9`, `_` and
/// `-`:
///
/// `^(_[0-9]+)?(\.[a-z0-9_-]+)+$`
///
/// So `.srm`, `.state.auto`, `.zip.eeprom`, `.1.mcr` and `_1.mcd` are
/// suffixes; ` 3.srm` (`Super Mario Bros. 3.srm` after `Super Mario Bros`),
/// ` [Hack].srm`, `_europe.srm` (`Game_Europe.srm` after `Game`), `-1.srm`,
/// `_1` without an extension, an empty one and anything with a space or
/// other mark in it are not.
String? saveSuffix(String fileName, String stem) {
  if (stem.isEmpty) return null;
  final lower = fileName.toLowerCase();
  if (!lower.startsWith(stem)) return null;
  final suffix = lower.substring(stem.length);
  return _suffix.hasMatch(suffix) ? suffix : null;
}

final RegExp _suffix = RegExp(r'^(_[0-9]+)?(\.[a-z0-9_-]+)+$');

/// Extensions RetroArch writes beside a save state as its thumbnail, as
/// RomM's provider skips them.
const Set<String> _thumbnailExtensions = {'.png', '.jpg', '.jpeg', '.bmp'};

/// Whether [file] is never a save, whatever its name: a kept copy of a save
/// or a download not yet in place ([isKeptCopyPath]), in any folder; or, in
/// RetroArch's folders, a thumbnail RetroArch writes beside a state (`.png`,
/// `.jpg`, `.jpeg`, `.bmp`). An image in a standalone emulator's folder (a
/// PSP save's `ICON0.PNG`) is part of its save.
bool isNeverASave(SaveFile file) {
  final name = p.posix.basename(file.relativePath.replaceAll('\\', '/'));
  if (isKeptCopyPath(name)) return true;
  return file.folderEmulator == null &&
      _thumbnailExtensions.contains(p.posix.extension(name).toLowerCase());
}

/// Whether [fileName] is named like a per-game VMU of Flycast
/// (`<name>.A1.bin`). Flycast names one after the disc's product number and
/// deletes one named after the ROM, so NeoSync leaves them alone (NEO-264,
/// `_isFlycastPerGameVmuName` in `neosync_core.dart`): on Dreamcast,
/// [identifySave] gives them no identity.
bool isFlycastPerGameVmuName(String fileName) =>
    _flycastPerGameVmu.hasMatch(fileName);

final RegExp _flycastPerGameVmu = RegExp(
  r'\.[a-d]\d\.bin$',
  caseSensitive: false,
);

/// The memory-card format the emulator [emulator] (an emulator slug or
/// unique id) writes, for [SharedCardIdentity.home]: `pcsx2` for the PCSX2
/// family, `flycast` for Flycast and Reicast, else the emulator's own id in
/// lower case.
///
/// A copy of `CloudPathBuilder.memoryCardFormat`, which can't be imported
/// here (its library pulls in Flutter); a test keeps the two in step.
String memoryCardFormatOf(String emulator) {
  final id = emulator.toLowerCase();
  const pcsx2 = ['pcsx2', 'aethersx2', 'nethersx2', 'armsx2', 'lrps2'];
  if (pcsx2.any(id.contains)) return 'pcsx2';
  if (id.contains('flycast') || id.contains('reicast')) return 'flycast';
  return id;
}

/// Which save [file] of [system] is, of the candidate [games], or null when
/// it is none.
///
/// [games] must hold every library game of [system] and of the systems that
/// count as it ([saveSystemAliases]): a file's game is the best of the
/// candidates, so a file of a game left out may be taken for a shorter-named
/// game's (`Game_1.srm` for "Game" without "Game_1").
///
/// So a file's identity depends on this device's library, a known limit to
/// be handled when the engine is wired: a Switch save is keyed by a title id
/// only where the game's title id is known; a standalone folder's file is a
/// game's save where the library has the game and a [FolderFileIdentity]
/// where it hasn't; a RetroArch file of no library game has no identity.
///
/// In order:
/// 1. An empty path, or a file that is never a save ([isNeverASave]), has no
///    identity.
/// 2. A memory card every game of [system] shares ([sharesMemoryCards],
///    [isSystemMemoryCard]) is a [SharedCardIdentity], wherever it is.
/// 3. On Dreamcast, Flycast's per-game VMU ([isFlycastPerGameVmuName]) has
///    no identity.
/// 4. Of [games] on [system] ([canonicalSaveSystem]; games of other systems
///    are skipped), the match that ranks highest ([SaveMatch.rank]) owns the
///    file: a [GameSaveIdentity] of its game, the file's kind
///    ([SaveFile.kind]) and its suffix. [matcher] is [system]'s
///    ([saveMatcherFor]) unless given. When two different games share the
///    highest rank, the file is ambiguous and has no identity at all.
/// 5. A standalone emulator's file of no game is a [FolderFileIdentity].
/// 6. Any other file (a RetroArch file of no game) has none.
SaveIdentity? identifySave(
  SaveFile file, {
  required String system,
  Iterable<SaveGame> games = const [],
  SaveMatcher? matcher,
}) {
  final relativePath = _normalisePath(file.relativePath);
  final name = p.posix.basename(relativePath);
  if (relativePath.isEmpty || relativePath.endsWith('/') || name.isEmpty) {
    return null;
  }
  if (isNeverASave(file)) return null;

  final canonical = canonicalSaveSystem(system);
  if (sharesMemoryCards(canonical) && isSystemMemoryCard(canonical, name)) {
    final emulator = file.folderEmulator;
    return SharedCardIdentity(
      canonical,
      emulator == null ? retroArchCardHome : memoryCardFormatOf(emulator),
      name.toLowerCase(),
    );
  }
  if (canonical == 'dc' && isFlycastPerGameVmuName(name)) return null;

  final rule = matcher ?? saveMatcherFor(canonical);
  SaveMatch? best;
  var tied = false;
  for (final game in games) {
    if (canonicalSaveSystem(game.system) != canonical) continue;
    final match = rule.match(relativePath, game);
    if (match == null) continue;
    if (best == null || match.rank > best.rank) {
      best = match;
      tied = false;
    } else if (match.rank == best.rank && match.key != best.key) {
      tied = true;
    }
  }
  if (tied) return null;
  if (best != null) {
    return GameSaveIdentity(best.key, file.kind, best.suffix);
  }

  final emulator = file.folderEmulator;
  if (emulator != null) {
    return FolderFileIdentity(
      emulator.toLowerCase(),
      relativePath.toLowerCase(),
    );
  }
  return null;
}

/// [path] with forward slashes and no leading slash, as the rule reads every
/// path.
String _normalisePath(String path) =>
    path.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '');
