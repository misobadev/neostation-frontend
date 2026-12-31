/// Where one game's saves are on this device, for a game's pass of the save
/// sync engine: which files are the game's ([GameSaveLayout.saveFileOf]),
/// which of them the emulator it launches with reads
/// ([GameSaveLayout.readsOf]), and where a new one goes
/// ([GameSaveLayout.newSavePath]).
///
/// Pure rules: no files, database or network. Everything they need is
/// gathered before the pass, once, into [SaveLayoutFacts]
/// (`save_layout_gatherer.dart`). Nothing calls them yet.
///
/// **One rule for both providers:** this device's own settings and the
/// emulator the game launches with decide. What can't be told is
/// [EmulatorReads.unknown], never "not read": a lone file that is unknown is
/// still the save, a lone one that isn't read counts as no file here.
///
/// **A limit:** a core renamed after our table of names was made
/// (`retroarch_core.dart`) keeps its files in a folder the table doesn't have.
/// A lone save there is still the save, but a new one goes to the folder of
/// the older name, which that core doesn't read, until the table has the new.
library;

import 'package:path/path.dart' as p;

import '../../utils/kept_save_copy.dart' show sharesMemoryCards;
import '../../utils/retroarch_core.dart';
import '../../utils/rom_stem.dart';
import '../../utils/safe_path.dart';
import 'game_pass_seams.dart';
import 'save_identity.dart';
import 'save_pairing.dart';
import 'save_path_key.dart';
import 'system_aliases.dart';

/// Why a layout has no folders and no place for a new save.
enum SaveLayoutGap {
  /// The game launches with a standalone emulator that has no save folder
  /// set: the player has to set one before its saves sync.
  standaloneFolderNotSet,

  /// The game's system doesn't sync saves.
  systemNotSynced,

  /// What the layout needs couldn't be read (the database, say): nothing is
  /// synced in this pass, and another may well tell.
  couldNotTell,
}

/// The emulator the game launches with, as far as its saves go.
sealed class LaunchEmulator {
  const LaunchEmulator();
}

/// A RetroArch core; [core] is null when its name isn't surely known, and
/// then neither is its folder.
final class LaunchRetroArch extends LaunchEmulator {
  const LaunchRetroArch([this.core]);

  final RetroArchCore? core;
}

/// A standalone emulator: [id] as the custom save folders name it, and the
/// save [folder] set for it, if any.
final class LaunchStandalone extends LaunchEmulator {
  const LaunchStandalone(this.id, this.folder);

  final String id;
  final String? folder;
}

/// It can't be told which: no file is said to be read, and a new save has no
/// place.
final class LaunchNotKnown extends LaunchEmulator {
  const LaunchNotKnown();
}

/// Whether the RetroArch core that keeps its shared memory cards in
/// RetroArch's system folder is set up on this device.
enum CardCore { setUp, notSetUp, unknown }

/// RetroArch's folders and how it sorts them, on this device.
final class RetroArchSaves {
  const RetroArchSaves({
    this.savesFolder,
    this.statesFolder,
    this.savesSortingRead = false,
    this.statesSortingRead = false,
    this.savesByCore = false,
    this.savesByContent = false,
    this.statesByCore = false,
    this.statesByContent = false,
    this.savesElsewhere = false,
    this.statesElsewhere = false,
    this.savesMovedTo = const {},
    this.statesMovedTo = const {},
    this.cardFolder,
    this.cardCore = CardCore.notSetUp,
    this.savesInUse = const {},
    this.statesInUse = const {},
    this.savesUnderOtherName = const {},
    this.statesUnderOtherName = const {},
  });

  final String? savesFolder;
  final String? statesFolder;

  /// Whether the settings were read and say how saves, or states, are sorted:
  /// RetroArch's default for sorting by core differs between versions. If not,
  /// the two of the four below that are for that kind mean nothing.
  final bool savesSortingRead;
  final bool statesSortingRead;
  final bool savesByCore;
  final bool savesByContent;
  final bool statesByCore;
  final bool statesByContent;

  /// Whether something says the game's saves, or states, are not kept as the
  /// settings above say: they go beside the content, or an override of the
  /// core, the content folder or the game moves them ([savesMovedTo]).
  final bool savesElsewhere;
  final bool statesElsewhere;

  /// The folders those overrides name for them, if any: whatever such a folder
  /// is called, it is not another system's. No proof that the game's files are
  /// there, as another override may count.
  final Set<String> savesMovedTo;
  final Set<String> statesMovedTo;

  /// Where the system's core keeps its shared cards in RetroArch's system
  /// folder; null for a system with none, or when that folder isn't known.
  final String? cardFolder;
  final CardCore cardCore;

  /// The subfolders of [savesFolder] and [statesFolder] with something in
  /// them, as spelt on disk, with forward slashes: those of the first level
  /// and those of the game's content folder. Empty (`''`) for files in the
  /// folder itself, when they are more than what the app itself last left
  /// there. Needed only where the sorting wasn't read.
  final Set<String> savesInUse;
  final Set<String> statesInUse;

  /// Of the same, the launch core's folders under another name than its
  /// present one: one it had before a rename, with something in it and none
  /// under the present name beside it (the core here is from before); or the
  /// present name in other letter case, on a disk where the two are one
  /// folder though the platform tells letter case apart.
  final Set<String> savesUnderOtherName;
  final Set<String> statesUnderOtherName;

  /// The same folders for a core with no name, whose files RetroArch doesn't
  /// sort whatever its settings.
  RetroArchSaves unsorted() => RetroArchSaves(
    savesFolder: savesFolder,
    statesFolder: statesFolder,
    savesSortingRead: true,
    statesSortingRead: true,
    savesElsewhere: savesElsewhere,
    statesElsewhere: statesElsewhere,
    savesMovedTo: savesMovedTo,
    statesMovedTo: statesMovedTo,
    cardFolder: cardFolder,
    cardCore: cardCore,
  );

  String? root(SaveKind kind) =>
      kind == SaveKind.state ? statesFolder : savesFolder;
  bool byCore(SaveKind kind) =>
      kind == SaveKind.state ? statesByCore : savesByCore;
  bool byContent(SaveKind kind) =>
      kind == SaveKind.state ? statesByContent : savesByContent;
  bool sortingRead(SaveKind kind) =>
      kind == SaveKind.state ? statesSortingRead : savesSortingRead;
  bool elsewhere(SaveKind kind) =>
      kind == SaveKind.state ? statesElsewhere : savesElsewhere;
  Set<String> movedTo(SaveKind kind) =>
      kind == SaveKind.state ? statesMovedTo : savesMovedTo;

  /// Whether the settings tell where RetroArch writes the files of [kind].
  /// Where they don't, neither our records nor our own downloads do.
  bool tellsPlace(SaveKind kind) => sortingRead(kind) && !elsewhere(kind);
  Set<String> inUse(SaveKind kind) =>
      kind == SaveKind.state ? statesInUse : savesInUse;
  Set<String> underOtherName(SaveKind kind) =>
      kind == SaveKind.state ? statesUnderOtherName : savesUnderOtherName;
}

/// Whether a file's bytes are still those its last sync recorded.
enum SinceRecord {
  unchanged,
  changed,

  /// Never synced with this connection.
  noRecord,

  /// It can't be told.
  unknown,
}

/// A file of the game the gatherer found where RetroArch may keep it.
final class KnownSave {
  const KnownSave(
    this.path, {
    this.modifiedMs,
    this.sinceRecord = SinceRecord.noRecord,
  });

  final String path;

  /// Its time, in milliseconds since the epoch; null when it can't be told.
  /// Needed only where RetroArch's sorting wasn't read, for a file in a former
  /// place ([GameSaveLayout.isInFormerPlace]) and for the save's other copies.
  /// [sinceRecord] is needed there too, and for a file in RetroArch's folder
  /// itself while the settings don't tell the place
  /// ([RetroArchSaves.tellsPlace]).
  final int? modifiedMs;
  final SinceRecord sinceRecord;
}

/// Everything [GameSaveLayout] needs, as plain values.
final class SaveLayoutFacts {
  SaveLayoutFacts({
    required this.system,
    required this.game,
    required this.library,
    required this.launch,
    this.gap,
    this.retroArch,
    this.customFolders = const {},
    this.contentDir,
    this.ownCores = const {},
    this.otherSystemsCores = const {},
    this.otherSystemsFolders = const {},
    this.knownSaves = const [],
    this.knownSavesComplete = true,
    this.recordedPaths = const [],
    SavePathPlatform? platform,
    bool? foldersIgnoreCase,
  }) : platform = platform ?? SavePathPlatform.current,
       foldersIgnoreCase =
           foldersIgnoreCase ??
           (platform ?? SavePathPlatform.current) != SavePathPlatform.linux;

  /// The game's system folder name.
  final String system;

  /// The game launched, and every library game of its system and of those
  /// that count as it ([systemsCountingAs]), the game included.
  final SaveGame game;
  final List<SaveGame> library;

  final LaunchEmulator launch;

  /// Set when the gatherer already knows there is nothing to lay out.
  final SaveLayoutGap? gap;

  /// Null when the system keeps no saves in RetroArch's folders.
  final RetroArchSaves? retroArch;

  /// The system's custom save folders, by standalone emulator id.
  final Map<String, String> customFolders;

  /// The name RetroArch gives the folder the ROM is in
  /// (`RetroArchConfigService.contentDirName`).
  final String? contentDir;

  /// RetroArch's folder names for the system's own cores, ours for them
  /// included, for the cores only other systems have, and the names other
  /// systems' ROM folders go by. All in lower case.
  final Set<String> ownCores;

  final Set<String> otherSystemsCores;
  final Set<String> otherSystemsFolders;

  /// The game's files found where RetroArch may keep them, and whether every
  /// such folder could be looked in.
  final List<KnownSave> knownSaves;
  final bool knownSavesComplete;

  /// Paths this device recorded for the game's saves and its system's cards,
  /// for their spelling: the files may be gone.
  final List<String> recordedPaths;

  final SavePathPlatform platform;

  /// Whether folder names that differ in letter case alone are one folder.
  final bool foldersIgnoreCase;
}

/// Whether RetroArch reads a folder for the game, before the game's other
/// files are looked at.
enum _Folder {
  /// Where its settings put the game's files; without them, where they may.
  reads,

  /// Perhaps where they do: a core folder whose name can't be told to be the
  /// launch core's or not. The save, when it is the only copy there.
  maybe,

  unknown,

  /// Not where they do, as far as we know, but where an old download or an
  /// older core may have put the file: under a wrong name of ours, beside the
  /// folder the core keeps such a save in, or under a name the core had. Told
  /// by whether something has written the file since ([_amongCopies]).
  former,

  doesNotRead,
}

/// A file as [GameSaveLayout] places it.
final class _Placed {
  const _Placed(this.file, this.folder, {this.sub});

  final SaveFile file;
  final _Folder folder;

  /// A RetroArch file's folder inside its root, without the folder the core
  /// makes itself; null for any other file, a shared card's included.
  final List<String>? sub;
}

/// One game's saves on this device ([SaveLayoutFacts]). Every answer is
/// worked out from the facts alone, so it stays the same during a pass.
final class GameSaveLayout implements LocalLayout {
  GameSaveLayout(this.facts)
    : _p = facts.platform == SavePathPlatform.windows ? p.windows : p.posix;

  final SaveLayoutFacts facts;
  final p.Context _p;

  /// Why there are no [folders], for the message to the player; null when
  /// there is nothing to say.
  late final SaveLayoutGap? gap =
      facts.gap ??
      switch (facts.launch) {
        LaunchStandalone(folder: null || '') =>
          SaveLayoutGap.standaloneFolderNotSet,
        _ => null,
      };

  late final RetroArchSaves? _ra = facts.launch is LaunchStandalone
      ? null
      : _core?.libraryName == ''
      ? facts.retroArch?.unsorted()
      : facts.retroArch;

  late final RetroArchCore? _core = switch (facts.launch) {
    LaunchRetroArch(:final core?)
        when core.libraryName.isEmpty || isSafeFileName(core.libraryName) =>
      core,
    _ => null,
  };

  /// The library's entries of the launched game, itself first: one ROM under
  /// two system ids, or two ROMs of one title id, are one game.
  late final List<SaveGame> _own = [
    facts.game,
    for (final other in facts.library)
      if (!identical(other, facts.game) && other.key == facts.game.key) other,
  ];

  /// Every folder is kept, a missing one too: left out, a card that isn't
  /// mounted would read as scanned in full. Folders inside one another are
  /// kept as well, for the same reason; the plan counts a file found twice
  /// once.
  @override
  late final List<LayoutFolder> folders = () {
    if (gap != null) return const <LayoutFolder>[];
    final found = <String, LayoutFolder>{};
    void add(String? path, {bool recursive = true}) {
      if (path == null || path.isEmpty) return;
      final key = _key(path);
      if (found[key]?.recursive ?? false) return;
      found[key] = LayoutFolder(_normal(path), recursive: recursive);
    }

    if (facts.launch case LaunchStandalone(:final folder)) {
      add(folder);
    } else {
      add(_ra?.savesFolder);
      add(_ra?.statesFolder);
      if (_ra?.cardCore != CardCore.notSetUp) {
        add(_ra?.cardFolder, recursive: false);
      }
      if (facts.launch is LaunchNotKnown) {
        facts.customFolders.values.forEach(add);
      }
    }
    return List<LayoutFolder>.unmodifiable(found.values);
  }();

  /// The file at [path] when it may be the game's save or a card its system
  /// shares, else null.
  ///
  /// Only the game's own names are asked here, so that a pass doesn't match
  /// every file of the folders against the whole library. The pairing then
  /// matches what is left against all of it. No save of the game is lost to
  /// this: a file the full rule gives the game is named as the game's.
  @override
  SaveFile? saveFileOf(String path) {
    final file = _place(path)?.file;
    return file == null || _identityOf(file) == null ? null : file;
  }

  @override
  EmulatorReads readsOf(String path) {
    final placed = _place(path);
    if (placed == null) return EmulatorReads.unknown;
    final identity = _identityOf(placed.file);
    if (identity == null) return EmulatorReads.unknown;
    final reads = placed.sub == null
        ? _plain(placed.folder)
        : _amongCopies(path, placed, identity);
    // Another file than the emulator's, where letter case tells them apart.
    return reads == EmulatorReads.reads &&
            (facts.launch is LaunchNotKnown || !_isSpeltAsRom(path, identity))
        ? EmulatorReads.unknown
        : reads;
  }

  static EmulatorReads _plain(_Folder folder) => switch (folder) {
    _Folder.reads => EmulatorReads.reads,
    _Folder.maybe || _Folder.unknown || _Folder.former => EmulatorReads.unknown,
    _Folder.doesNotRead => EmulatorReads.doesNotRead,
  };

  bool _isSpeltAsRom(String path, SaveIdentity identity) =>
      facts.foldersIgnoreCase ||
      identity is! GameSaveIdentity ||
      !_isName(identity.suffix) ||
      _own.any((game) => _p.basename(path).startsWith(_stemOf(game)));

  /// Exactly where the emulator writes a new save of [identity], or null when
  /// that isn't sure: the engine takes nothing being there as proof that the
  /// save isn't on this device. [readsOf] says it is read.
  ///
  /// The server's own path for the save would come in here, as an optional
  /// hint for its names only: a card named freely, whose letter case the
  /// identity has lost, and a save kept under a title id's folder. Until
  /// then both have a place only when this device recorded one.
  @override
  String? newSavePath(SaveIdentity identity) {
    final path = _newPath(identity);
    return path != null && readsOf(path) == EmulatorReads.reads ? path : null;
  }

  final Map<SaveIdentity, String?> _newPaths = {};

  String? _newPath(SaveIdentity identity) => _newPaths.putIfAbsent(
    identity,
    () => _surePath(identity) ?? _shownPath(identity),
  );

  /// The place of [identity]'s file by the rules, or null when they don't
  /// tell it.
  String? _surePath(SaveIdentity identity) {
    if (gap != null || facts.launch is LaunchNotKnown) return null;
    if (identity is GameSaveIdentity && !_isName(identity.suffix)) return null;
    final (root, sub) = _newSaveFolder(identity) ?? (null, '');
    if (root == null || root.isEmpty) return null;
    for (final name in _namesOf(identity)) {
      final path = safeJoin(
        root,
        sub.isEmpty ? name : '$sub/$name',
        context: _p,
      );
      if (path != null && _isPlaceOf(path, identity)) return path;
    }
    return null;
  }

  /// Where [identity]'s file is, or was as this device recorded it, for a
  /// save whose place the rules don't tell; null when that is nowhere, or
  /// several places. Named as the emulator would name it now.
  ///
  /// Where RetroArch's settings don't tell the place, a record proves only
  /// what is inside the folder RetroArch is seen to use: a title id's folder,
  /// or one inside a core's own.
  String? _shownPath(SaveIdentity identity) {
    if (gap != null || facts.launch is LaunchNotKnown) return null;
    Map<String, String> of(Iterable<String> paths) {
      final found = <String, String>{};
      for (final shown in paths) {
        if (!_isPlaceOf(shown, identity)) continue;
        var path = _normal(shown);
        if (identity is! GameSaveIdentity || _isName(identity.suffix)) {
          final name = _namesOf(identity).firstOrNull;
          if (name != null) path = _p.join(_p.dirname(path), name);
        }
        found[_key(path)] = path;
      }
      return found;
    }

    if (!facts.knownSavesComplete) return null;
    var found = of([for (final known in facts.knownSaves) known.path]);
    if (found.isEmpty) {
      found = of(facts.recordedPaths.where(_isWhereRetroArchWrites));
    } else if (of([
      for (final known in facts.knownSaves)
        if (_showsPlace(known)) known.path,
    ]).isEmpty) {
      return null;
    }
    return found.length == 1 ? found.values.single : null;
  }

  /// Whether the recorded [path] is in the folder RetroArch keeps such files
  /// in, as far as that must be shown by something other than the record.
  bool _isWhereRetroArchWrites(String path) {
    final placed = _place(path);
    final sub = placed?.sub;
    if (sub == null || _ra!.tellsPlace(placed!.file.kind)) return true;
    return _same(sub.join('/'), _newSubfolder(placed.file.kind));
  }

  /// Whether a file found at [known] says where RetroArch writes. While its
  /// settings don't, one in its folder itself that is as last synced may be
  /// our own download.
  bool _showsPlace(KnownSave known) {
    final placed = _place(known.path);
    final sub = placed?.sub;
    return sub == null ||
        sub.isNotEmpty ||
        known.sinceRecord != SinceRecord.unchanged ||
        _ra!.tellsPlace(placed!.file.kind);
  }

  bool _isPlaceOf(String path, SaveIdentity identity) {
    final placed = _place(path);
    return placed != null &&
        placed.folder != _Folder.doesNotRead &&
        placed.folder != _Folder.former &&
        _identityOf(placed.file) == identity &&
        !_isLeftBehind(path, placed, identity);
  }

  /// Whether the file at [path] is where an old download or an older core may
  /// have put it, so that [KnownSave.sinceRecord] is needed to tell whether
  /// it counts.
  bool isInFormerPlace(String path) => _place(path)?.folder == _Folder.former;

  // ── Which file is it? ─────────────────────────────────────────────────────

  String _normal(String path) =>
      path.contains('://') ? path : _p.normalize(path);

  String _key(String path) => savePathKey(path, platform: facts.platform);

  late final Map<String, String> _rootKeys = {};

  /// [path]'s parts inside [root], as [path] spells them, or null when it is
  /// not inside. Compared by the paths' keys.
  List<String>? _inside(String? root, String path, String pathKey) {
    if (root == null || root.isEmpty) return null;
    final rootKey = _rootKeys[root] ??= _key(root);
    if (!_p.isWithin(rootKey, pathKey)) return null;
    final depth = _p.split(_p.relative(pathKey, from: rootKey)).length;
    final parts = _p.split(_normal(path));
    return parts.sublist(parts.length - depth);
  }

  SaveIdentity? _identityOf(SaveFile file) =>
      switch (identifySave(file, system: facts.system, games: _own)) {
        FolderFileIdentity() => null,
        final identity => identity,
      };

  final Map<String, _Placed?> _places = {};

  _Placed? _place(String path) =>
      gap != null ? null : _places[path] ??= _placeAt(path);

  _Placed? _placeAt(String path) {
    final key = _key(path);
    final custom = _customFolderOf(path, key);
    if (facts.launch case LaunchStandalone(:final id, :final folder)) {
      // Outside the emulator's own folder nothing is the pass's.
      if (custom == null || _inside(folder, path, key) == null) return null;
      return _Placed(
        SaveFile(custom.parts.join('/'), folderEmulator: custom.emulator),
        custom.emulator == id ? _Folder.reads : _Folder.doesNotRead,
      );
    }
    final file = _retroArchFile(path, key);
    if (custom == null) return file;
    // RetroArch's own folder is RetroArch's, even set as a custom one too.
    // A custom folder further inside it is another emulator's, unless it is
    // where RetroArch reads this game's saves.
    if (file != null &&
        (file.folder == _Folder.reads ||
            custom.parts.length >=
                _p.split(file.file.relativePath).length - 1)) {
      return file;
    }
    // Not launched, so not read; and only looked at inside RetroArch's.
    final launchKnown = facts.launch is! LaunchNotKnown;
    if (file == null && launchKnown) return null;
    return _Placed(
      SaveFile(custom.parts.join('/'), folderEmulator: custom.emulator),
      launchKnown ? _Folder.doesNotRead : _Folder.unknown,
    );
  }

  /// The innermost custom folder [path] is in. Of two emulators sharing one,
  /// the one the game launches with, else the first.
  ({String emulator, List<String> parts})? _customFolderOf(
    String path,
    String key,
  ) {
    ({String emulator, List<String> parts})? best;
    void take(String emulator, String? folder) {
      final parts = _inside(folder, path, key);
      if (parts == null) return;
      if (parts.length < (best?.parts.length ?? parts.length + 1)) {
        best = (emulator: emulator, parts: parts);
      }
    }

    if (facts.launch case LaunchStandalone(:final id, :final folder)) {
      take(id, folder);
    }
    facts.customFolders.forEach(take);
    return best;
  }

  _Placed? _retroArchFile(String path, String key) {
    final ra = _ra;
    if (ra == null) return null;
    final name = _p.basename(path);
    final systemCard = isRetroArchSystemCard(facts.system, name);
    if (systemCard &&
        ra.cardCore != CardCore.notSetUp &&
        _inside(ra.cardFolder, path, key)?.length == 1) {
      return _Placed(
        SaveFile('saves/$name'),
        ra.cardCore == CardCore.setUp ? _Folder.reads : _Folder.unknown,
      );
    }
    final saves = _inside(ra.savesFolder, path, key);
    final states = _inside(ra.statesFolder, path, key);
    if (saves == null && states == null) return null;
    // The innermost of the two roots; where they are one folder, the name.
    final isState = saves == null
        ? true
        : states == null
        ? false
        : states.length == saves.length
        ? _stateName.hasMatch(name)
        : states.length < saves.length;
    final parts = isState ? states! : saves;
    final kind = isState ? SaveKind.state : SaveKind.save;
    final file = SaveFile([isState ? 'states' : 'saves', ...parts].join('/'));
    if (systemCard && !isState && ra.cardCore != CardCore.notSetUp) {
      // The core reads its shared cards from the card folder alone.
      return _Placed(
        file,
        ra.cardCore == CardCore.setUp ? _Folder.doesNotRead : _Folder.unknown,
      );
    }
    final sub = parts.sublist(0, parts.length - 1);
    if (kind == SaveKind.state) {
      return _Placed(file, _folderOf(sub, kind), sub: sub);
    }
    // A save the core writes itself may go in a folder of its own.
    final suffix = _suffixOf(file);
    final inside = _insideOf(suffix);
    final byRetroArch = isRetroArchsOwnSave(suffix);
    final beside = switch (_folderOf(sub, kind, byRetroArch: byRetroArch)) {
      _Folder.reads when inside == null => _Folder.maybe,
      _Folder.reads when inside != '' => _Folder.former,
      final folder => folder,
    };
    final own = _core?.ownFolder;
    final at = own == null
        ? -1
        : sub.lastIndexWhere((part) => _same(part, own));
    if (beside == _Folder.reads || at < 0) {
      return _Placed(file, beside, sub: sub);
    }
    final outer = sub.sublist(0, at);
    return _Placed(file, switch (_folderOf(outer, kind)) {
      // Another kind's folder, or a kind whose folder isn't known.
      _Folder.reads when !_same(sub.sublist(at).join('/'), inside) =>
        _Folder.unknown,
      final folder => folder,
    }, sub: outer);
  }

  /// The folder the launch core makes itself that a save with [suffix] goes
  /// to: empty for none, null when that isn't known.
  String? _insideOf(String suffix) =>
      (_core ?? _unknownCore).saveFolder(suffix);

  /// A core that isn't known may keep any save but RetroArch's own in a
  /// folder we can't name.
  static const _unknownCore = RetroArchCore('', ownFolder: '?');

  /// The suffix of [file] as a save of the game; that of a shared card, which
  /// no core puts in a folder of its own, reads as RetroArch's.
  String _suffixOf(SaveFile file) => switch (_identityOf(file)) {
    GameSaveIdentity(:final suffix) => suffix,
    _ => '.srm',
  };

  bool _same(String a, String? b) =>
      b != null &&
      (facts.foldersIgnoreCase ? a.toLowerCase() == b.toLowerCase() : a == b);

  bool _isContentDir(String folder) => _same(folder, facts.contentDir);
  bool _isOwnCore(String folder) =>
      _same(folder, _core?.libraryName) ||
      facts.ownCores.contains(folder.toLowerCase());
  bool _isCore(String folder) =>
      _isOwnCore(folder) ||
      facts.otherSystemsCores.contains(folder.toLowerCase());

  /// Whether [folder] is known to be another system's: a core only others
  /// have, or a name their ROM folders go by.
  bool _isOtherSystems(String folder) =>
      !_isContentDir(folder) &&
      !_isOwnCore(folder) &&
      (facts.otherSystemsCores.contains(folder.toLowerCase()) ||
          facts.otherSystemsFolders.contains(folder.toLowerCase()));

  /// The name of the folder RetroArch keeps the launch core's files of [kind]
  /// in, inside [outer] (the root, or the content folder in it): the core's
  /// name, or the one it had where that is the folder in use. Null when the
  /// name isn't known.
  String? _launchFolder(List<String> outer, SaveKind kind) {
    for (final other in _ra!.underOtherName(kind)) {
      final parts = other.split('/');
      if (parts.length == outer.length + 1 &&
          _same(parts.sublist(0, outer.length).join('/'), outer.join('/'))) {
        return parts.last;
      }
    }
    return _core?.libraryName;
  }

  /// Whether [folder] has a name NeoStation once gave a core wrongly. Not a
  /// folder a core makes itself, which can be called the same where letter
  /// case doesn't count (FBNeo's `fbneo`): in the content folder
  /// ([inContent]) it is the core's, and in the root only RetroArch's own
  /// files ([byRetroArch]) are not.
  bool _isFormer(
    List<String> folder, {
    required bool inContent,
    required bool byRetroArch,
  }) {
    final name = folder.join('/');
    final ignoreCase = facts.foldersIgnoreCase;
    return isFormerCoreFolder(name, ignoreCase: ignoreCase) &&
        !(isCoreOwnFolder(name, ignoreCase: ignoreCase) &&
            (inContent || !byRetroArch));
  }

  /// [sub] from the folder an override names for files of [kind] on, when it
  /// is in one; else all of it.
  List<String> _insideOverride(List<String> sub, SaveKind kind) {
    var rest = sub;
    for (final folder in _ra!.movedTo(kind)) {
      final at = _inside(_ra.root(kind), folder, _key(folder));
      if (at != null &&
          at.length <= sub.length &&
          sub.length - at.length < rest.length &&
          _same(sub.sublist(0, at.length).join('/'), at.join('/'))) {
        rest = sub.sublist(at.length);
      }
    }
    return rest;
  }

  /// What the core folder [name] inside [outer] is, where RetroArch sorts by
  /// core.
  _Folder _coreFolder(List<String> outer, String name, SaveKind kind) {
    if (_same(name, _launchFolder(outer, kind))) return _Folder.reads;
    // The launch core's under its older name, or its present one: whichever
    // isn't in use.
    final core = _core;
    if (core != null &&
        [core.libraryName, ...core.olderNames].any((n) => _same(name, n))) {
      return _Folder.former;
    }
    // Another core of the system, one RetroArch has renamed, or the launch
    // core's under a name we don't know.
    return _isOtherSystems(name) ? _Folder.doesNotRead : _Folder.maybe;
  }

  /// Whether RetroArch reads this game's files of [kind] in the folder [sub]
  /// of its root (a folder the core makes itself already taken off).
  /// [byRetroArch] is whether RetroArch writes the file, not the core.
  _Folder _folderOf(
    List<String> sub,
    SaveKind kind, {
    bool byRetroArch = true,
  }) {
    final ra = _ra!;
    final contentDir = facts.contentDir;
    final inContent = sub.isNotEmpty && _isContentDir(sub.first);
    if (ra.elsewhere(kind)) {
      final named = _insideOverride(sub, kind);
      final inContent = named.isNotEmpty && _isContentDir(named.first);
      final rest = inContent ? named.sublist(1) : named;
      if (rest.isNotEmpty && _isOtherSystems(rest.first)) {
        return _Folder.doesNotRead;
      }
      return _isFormer(rest, inContent: inContent, byRetroArch: byRetroArch)
          ? _Folder.former
          : _Folder.unknown;
    }
    if (!ra.sortingRead(kind)) {
      final rest = inContent ? sub.sublist(1) : sub;
      if (rest.isNotEmpty && _isOtherSystems(rest.first)) {
        return _Folder.doesNotRead;
      }
      if (_isFormer(rest, inContent: inContent, byRetroArch: byRetroArch)) {
        return _Folder.former;
      }
      if (rest.isEmpty) return _Folder.reads;
      if (rest.length > 1) return _Folder.unknown;
      // With no name for the launch core, any core's folder may be its.
      final outer = sub.sublist(0, sub.length - 1);
      final core = _coreFolder(outer, rest.single, kind);
      return core == _Folder.maybe &&
              _core == null &&
              facts.launch is LaunchRetroArch &&
              _isOwnCore(rest.single)
          ? _Folder.reads
          : core;
    }
    final byContent = ra.byContent(kind);
    final byCore = ra.byCore(kind);
    if (byContent && contentDir == null) {
      return sub.any(_isOtherSystems) ? _Folder.doesNotRead : _Folder.unknown;
    }
    // The root, from before this sorting, or another content folder: another
    // game's.
    if (byContent && !inContent) return _Folder.doesNotRead;
    final rest = byContent ? sub.sublist(1) : sub;
    if (rest.isEmpty) return byCore ? _Folder.doesNotRead : _Folder.reads;
    final outer = byContent ? [sub.first] : const <String>[];
    if (byCore &&
        rest.length == 1 &&
        _same(rest.single, _launchFolder(outer, kind))) {
      return _Folder.reads;
    }
    if (_isOtherSystems(rest.first)) return _Folder.doesNotRead;
    // Folders another sorting made: the content folder, a core's, or both.
    final left = !byContent && inContent ? rest.sublist(1) : rest;
    if (left.isEmpty) return _Folder.doesNotRead;
    if (_isFormer(left, inContent: inContent, byRetroArch: byRetroArch)) {
      return _Folder.former;
    }
    if (left.length > 1) return _Folder.unknown;
    if (byCore && left.length == rest.length) {
      return _coreFolder(outer, left.single, kind);
    }
    return _isCore(left.single) ? _Folder.doesNotRead : _Folder.unknown;
  }

  // ── Several copies ────────────────────────────────────────────────────────

  /// The copies the gatherer found of each save in folders RetroArch reads,
  /// or may.
  late final Map<SaveIdentity, Map<String, (KnownSave, _Placed)>> _copies = () {
    final found = <SaveIdentity, Map<String, (KnownSave, _Placed)>>{};
    for (final known in facts.knownSaves) {
      final placed = _place(known.path);
      if (placed?.sub == null ||
          placed!.folder != _Folder.reads && placed.folder != _Folder.maybe) {
        continue;
      }
      final identity = _identityOf(placed.file);
      if (identity == null) continue;
      (found[identity] ??= {})[_key(known.path)] = (known, placed);
    }
    return found;
  }();

  /// [placed], of [identity], against the save's other copies in RetroArch's
  /// folders.
  EmulatorReads _amongCopies(
    String path,
    _Placed placed,
    SaveIdentity identity,
  ) {
    const reads = EmulatorReads.reads;
    const unknown = EmulatorReads.unknown;
    if (placed.folder == _Folder.doesNotRead) return EmulatorReads.doesNotRead;
    if (_isLeftBehind(path, placed, identity)) return EmulatorReads.doesNotRead;
    final copies = _copies[identity] ?? const {};
    final key = _key(path);
    final inReadPlace = [
      for (final MapEntry(:key, :value) in copies.entries)
        if (value.$2.folder == _Folder.reads) key,
    ];
    // The app's own copies where RetroArch reads say nothing against one that
    // something has written elsewhere since: that one is the save. Unless it
    // was written before them: then it is progress from before what they hold,
    // and must not go up over it.
    final live = <String, bool?>{
      if (inReadPlace.every((k) => _sinceRecordOf[k] == SinceRecord.unchanged))
        for (final known in _changedInFormerPlace[identity] ?? <KnownSave>[])
          _key(known.path): _isLaterThan(known, [
            for (final k in inReadPlace) copies[k]!.$1,
          ]),
    }..removeWhere((_, later) => later == false);
    if (placed.folder == _Folder.former) {
      final since = _sinceRecordOf[key];
      if (since == SinceRecord.unchanged) return EmulatorReads.doesNotRead;
      if (inReadPlace.isEmpty) return unknown;
      if (!live.containsKey(key)) return EmulatorReads.doesNotRead;
      return live.length == 1 && live[key] == true ? reads : unknown;
    }
    if (live.isNotEmpty && inReadPlace.contains(key)) {
      return live.containsValue(true) ? EmulatorReads.doesNotRead : unknown;
    }
    final sortingRead = _ra!.sortingRead(placed.file.kind);
    final newPath = _newPath(identity);
    final isNewPlace =
        newPath != null && _key(_p.dirname(newPath)) == _p.dirname(key);
    if (isNewPlace && (sortingRead || copies.isEmpty)) return reads;
    final alone =
        copies.length == 1 &&
        copies.containsKey(key) &&
        facts.knownSavesComplete;
    if (sortingRead || placed.folder != _Folder.reads) {
      return placed.folder == _Folder.reads ||
              placed.folder == _Folder.maybe && alone
          ? reads
          : unknown;
    }
    final plausible = {
      for (final MapEntry(:key, :value) in copies.entries)
        if (value.$2.folder == _Folder.reads) key: value,
    };
    if (plausible.isEmpty) return reads;
    if (!facts.knownSavesComplete || !plausible.containsKey(key)) {
      return unknown;
    }
    if (plausible.length == 1) return reads;
    final newest = _newestOf[identity] ??= _newest(plausible);
    if (newest.isEmpty) return unknown;
    return newest == key ? reads : EmulatorReads.doesNotRead;
  }

  /// Whether an override left the file at [path] behind: the save is in the
  /// folder the override names, and nothing has written this one, outside it,
  /// since its last sync.
  bool _isLeftBehind(String path, _Placed placed, SaveIdentity identity) =>
      placed.sub != null &&
      _sinceRecordOf[_key(path)] == SinceRecord.unchanged &&
      _whereOverrideSays.contains(identity) &&
      !_isInOverridesFolder(path, placed.file.kind);

  /// The saves with a file in a folder an override names for them.
  late final Set<SaveIdentity> _whereOverrideSays = {
    for (final known in facts.knownSaves)
      if (_place(known.path) case _Placed(:final file, sub: _?, :final folder)
          when folder != _Folder.doesNotRead &&
              _isInOverridesFolder(known.path, file.kind))
        ?_identityOf(file),
  };

  bool _isInOverridesFolder(String path, SaveKind kind) {
    final key = _key(path);
    return _ra!.elsewhere(kind) &&
        _ra.movedTo(kind).any((f) => _inside(f, path, key) != null);
  }

  /// Whether [known] was written later than each of [others]; null when that
  /// can't be told.
  static bool? _isLaterThan(KnownSave known, List<KnownSave> others) {
    var told = true;
    for (final other in others) {
      final time = known.modifiedMs, otherTime = other.modifiedMs;
      if (time == null || otherTime == null) {
        told = false;
      } else if (time <= otherTime) {
        return false;
      }
    }
    return told ? true : null;
  }

  /// Of each save, the copies in a former place that changed since their
  /// record.
  late final Map<SaveIdentity, List<KnownSave>> _changedInFormerPlace = () {
    final found = <SaveIdentity, List<KnownSave>>{};
    for (final known in facts.knownSaves) {
      final placed = _place(known.path);
      if (placed?.folder != _Folder.former ||
          known.sinceRecord != SinceRecord.changed) {
        continue;
      }
      final identity = _identityOf(placed!.file);
      if (identity == null) continue;
      (found[identity] ??= []).add(known);
    }
    return found;
  }();

  late final Map<String, SinceRecord> _sinceRecordOf = {
    for (final known in facts.knownSaves) _key(known.path): known.sinceRecord,
  };

  final Map<SaveIdentity, String> _newestOf = {};

  /// The key of the copy RetroArch uses, when its settings don't say: the
  /// newest, unless an older one changed since its last sync. Empty when that
  /// can't be told.
  String _newest(Map<String, (KnownSave, _Placed)> copies) {
    final byTime = [
      for (final MapEntry(:key, value: (known, _)) in copies.entries)
        (key: key, time: known.modifiedMs, since: known.sinceRecord),
    ];
    if (byTime.any((c) => c.time == null)) return '';
    byTime.sort((a, b) => b.time!.compareTo(a.time!));
    final [newest, ...older] = byTime;
    final told =
        // Two seconds: the step of a FAT32 card's file times.
        newest.time! - older.first.time! > 2000 &&
        older.every(
          (c) =>
              c.since == SinceRecord.unchanged ||
              c.since == SinceRecord.noRecord,
        );
    return told ? newest.key : '';
  }

  // ── A new save ────────────────────────────────────────────────────────────

  /// The root a new save of [identity] goes under and the folder inside it.
  (String?, String)? _newSaveFolder(SaveIdentity identity) {
    if (facts.launch case LaunchStandalone(:final folder)) return (folder, '');
    final ra = _ra;
    if (ra == null) return null;
    final SaveKind kind;
    final String? inside;
    switch (identity) {
      case SharedCardIdentity(:final cardName):
        // While that can't be told, no place reads as the card's.
        if (isRetroArchSystemCard(facts.system, cardName) &&
            ra.cardCore == CardCore.setUp) {
          return (ra.cardFolder, '');
        }
        kind = SaveKind.save;
        inside = '';
      case GameSaveIdentity(kind: SaveKind.state):
        kind = SaveKind.state;
        inside = '';
      case GameSaveIdentity(:final suffix):
        kind = SaveKind.save;
        inside = _insideOf(suffix);
      case FolderFileIdentity():
        return null;
    }
    final sub = inside == null ? null : _newSubfolder(kind);
    return sub == null
        ? null
        : (ra.root(kind), retroArchSubfolder(contentDir: sub, core: inside));
  }

  /// The folder RetroArch gives this game's files of [kind], inside its root;
  /// null when neither its settings nor the game's own files tell it.
  String? _newSubfolder(SaveKind kind) {
    final ra = _ra!;
    if (ra.elsewhere(kind)) return null;
    if (!ra.sortingRead(kind)) {
      final shown = _shownFolder(kind), seen = _seenSubfolder(kind);
      return shown == null || seen == null || shown == seen
          ? shown ?? seen
          : null;
    }
    if (ra.byContent(kind) && facts.contentDir == null) return null;
    if (ra.byCore(kind) && _core == null) return _shownFolder(kind);
    return retroArchSubfolder(
      contentDir: ra.byContent(kind) ? facts.contentDir : null,
      core: ra.byCore(kind)
          ? _launchFolder([if (ra.byContent(kind)) facts.contentDir!], kind)
          : null,
    );
  }

  /// The one folder all the game's files of [kind] are in, else the one they
  /// were recorded in, if RetroArch's settings were read; null when that is
  /// none or several, or a folder couldn't be looked in, or only our own
  /// downloads may have put them there ([_showsPlace]).
  String? _shownFolder(SaveKind kind) {
    Set<String> of(Iterable<String> paths) => {
      for (final path in paths)
        if (_place(path) case _Placed(:final sub?, :final file, :final folder)
            when file.kind == kind &&
                // With the launch core's name known, another core's folder
                // shows nothing.
                (folder == _Folder.reads ||
                    folder == _Folder.maybe && _core == null) &&
                _identityOf(file) is GameSaveIdentity)
          sub.join('/'),
    };
    if (!facts.knownSavesComplete) return null;
    var found = of([for (final known in facts.knownSaves) known.path]);
    if (found.isEmpty) {
      if (_ra!.tellsPlace(kind)) found = of(facts.recordedPaths);
    } else if (of([
      for (final known in facts.knownSaves)
        if (_showsPlace(known)) known.path,
    ]).isEmpty) {
      return null;
    }
    return found.length == 1 ? found.single : null;
  }

  /// Where RetroArch seems to put the game's files of [kind] when its
  /// sorting wasn't read, from what it has done with other games': the
  /// launch core's folder when it uses one, in the game's content folder
  /// first; its own folder when files are there and it uses no folder that a
  /// sorting makes. Null when the disk shows neither.
  String? _seenSubfolder(SaveKind kind) {
    final inUse = _ra!.inUse(kind);
    String? inContent, plain;
    var sorted = false;
    for (final folder in inUse) {
      final parts = folder.split('/');
      if (parts.length == 1) {
        sorted |=
            folder.isNotEmpty &&
            (_isCore(folder) ||
                _isContentDir(folder) ||
                _isOtherSystems(folder));
        if (_same(folder, _launchFolder(const [], kind))) plain ??= folder;
      } else if (_isContentDir(parts.first) &&
          _same(parts.last, _launchFolder([parts.first], kind))) {
        inContent ??= folder;
      }
    }
    return inContent ?? plain ?? (inUse.contains('') && !sorted ? '' : null);
  }

  /// Whether [suffix] follows a ROM's name, rather than being a path.
  static bool _isName(String suffix) => saveSuffix('x$suffix', 'x') == suffix;

  /// The names a new file of [identity] may have, best first. Where letter
  /// case doesn't count: as a file of it here is spelt, as this device
  /// recorded it, then as the emulator spells it. Where it does, the
  /// emulator's comes first, since any other names another file.
  Iterable<String> _namesOf(SaveIdentity identity) {
    final seen = [
      for (final path in [
        for (final known in facts.knownSaves) known.path,
        ...facts.recordedPaths,
      ])
        if (_isNamed(_p.basename(path), identity)) _p.basename(path),
    ];
    final written = _writtenNames(identity);
    return facts.foldersIgnoreCase
        ? [...seen, ...written]
        : [...written, ...seen];
  }

  /// The names the emulator gives a file of [identity].
  Iterable<String> _writtenNames(SaveIdentity identity) sync* {
    switch (identity) {
      case GameSaveIdentity(:final suffix):
        for (final game in _own) {
          yield '${_stemOf(game)}$suffix';
        }
      case SharedCardIdentity(:final cardName):
        final known = retroArchCardSpelling(cardName);
        if (known != null) yield known;
        for (final game in _own) {
          final name = '${_stemOf(game)}${p.posix.extension(cardName)}';
          if (name.toLowerCase() == cardName) yield name;
        }
        // Spelt as the identity has it, which only names the same file where
        // letter case doesn't count.
        if (facts.foldersIgnoreCase) yield cardName;
      case FolderFileIdentity():
    }
  }

  bool _isNamed(String name, SaveIdentity identity) => switch (identity) {
    GameSaveIdentity(:final suffix) => _own.any(
      (game) => saveSuffix(name, game.romName) == suffix,
    ),
    SharedCardIdentity(:final cardName) => name.toLowerCase() == cardName,
    FolderFileIdentity() => false,
  };

  static String _stemOf(SaveGame game) =>
      romStem(game.romFileName, extensions: game.extensions);
}

/// A save state's name, where one folder holds saves and states alike.
final RegExp _stateName = RegExp(r'\.state(\d*|\.auto)$', caseSensitive: false);

/// The folder inside RetroArch's saves or states folder for a content folder
/// and a core, each only when given.
///
/// A copy of `RetroArchConfigService.saveSubfolder`, which can't be imported
/// here (it reaches the database); a test keeps the two in step.
String retroArchSubfolder({String? contentDir, String? core}) => [
  if (contentDir != null && contentDir.isNotEmpty) contentDir,
  if (core != null && core.isNotEmpty) core,
].join('/');

/// Whether [fileName] is named like a card [system]'s RetroArch core keeps in
/// RetroArch's system folder: `Mcd001.ps2`, `vmu_save_A1.bin`.
///
/// A copy of `CloudPathBuilder.isRetroArchSystemCardName`, which can't be
/// imported here (its library pulls in Flutter); a test keeps the two in step.
bool isRetroArchSystemCard(String system, String fileName) {
  final canonical = canonicalSaveSystem(system);
  if (!sharesMemoryCards(canonical)) return false;
  return (canonical == 'ps2' ? _ps2Card : _vmuCard).hasMatch(fileName);
}

final RegExp _ps2Card = RegExp(r'^mcd(\d+)\.ps2$', caseSensitive: false);
final RegExp _vmuCard = RegExp(
  r'^vmu_save_([a-d]\d)\.bin$',
  caseSensitive: false,
);

/// How the cores (and the standalone emulators they come from) spell the
/// shared card [cardName], or null for one they don't name themselves.
String? retroArchCardSpelling(String cardName) {
  final ps2 = _ps2Card.firstMatch(cardName);
  if (ps2 != null) return 'Mcd${ps2.group(1)}.ps2';
  final vmu = _vmuCard.firstMatch(cardName);
  return vmu == null ? null : 'vmu_save_${vmu.group(1)!.toUpperCase()}.bin';
}
