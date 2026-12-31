import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../models/core_emulator_model.dart';
import '../models/game_model.dart';
import '../models/retroarch_config_model.dart';
import '../models/save_library_row.dart';
import '../models/sync_record.dart';
import '../models/system_model.dart';
import '../repositories/emulator_repository.dart';
import '../repositories/game_repository.dart';
import '../repositories/neosync_save_folder_repository.dart';
import '../repositories/system_repository.dart';
import '../services/game/game_launch_service.dart';
import '../services/logger_service.dart';
import '../services/retroarch_config_service.dart';
import '../utils/cloud_path_builder.dart';
import '../utils/kept_save_copy.dart' show sharesMemoryCards;
import '../utils/launch_save_placement.dart';
import '../utils/retroarch_core.dart';
import 'engine/game_save_layout.dart';
import 'engine/io_local_file_facts.dart';
import 'engine/local_file_facts.dart';
import 'engine/save_identity.dart';
import 'engine/save_path_key.dart';
import 'engine/sync_record_store.dart';
import 'engine/system_aliases.dart';

/// Gathers what a game's [GameSaveLayout] needs, once, before its pass: from
/// the library, the emulator the game launches with, RetroArch's settings, the
/// custom save folders, the sync record and the disk. Nothing calls it yet.
///
/// [gather] never throws. What can't be told becomes "unknown" in the facts,
/// or a layout with [SaveLayoutGap.couldNotTell] and no folders, whose saves
/// then read as unknown here, never as gone.
class SaveLayoutGatherer {
  /// With [store] and [connection], the record tells how a gone save was
  /// spelt and whether a copy changed since its last sync; without them, no
  /// copy has a record.
  SaveLayoutGatherer({
    this.store,
    this.connection,
    LocalFileFacts? files,
    Future<RetroArchConfig> Function()? retroArchConfig,
    Future<String?> Function(SystemModel system, GameModel game)?
    launchEmulatorId,
    this.platform,
    this.foldersIgnoreCase,
    @visibleForTesting this.lookLimit = const Duration(seconds: 1),
    @visibleForTesting Future<bool> Function(String a, String b)? isOneFolder,
  }) : _isOneFolder = isOneFolder ?? _sameFolder,
       _files = files ?? IoLocalFileFacts(),
       _retroArchConfig =
           retroArchConfig ??
           // Read afresh: RetroArch rewrites its settings when it closes.
           (() => RetroArchConfigService().getMergedConfig(forceRefresh: true)),
       _launchEmulatorId =
           launchEmulatorId ?? GameLaunchService.resolveLaunchEmulatorId;

  final SyncRecordStore? store;
  final SyncConnection? connection;

  /// The running platform's rules unless given ([SaveLayoutFacts]).
  final SavePathPlatform? platform;
  final bool? foldersIgnoreCase;

  /// How long the files of one folder may be looked through for one the app
  /// didn't put there, and how many of them read.
  final Duration lookLimit;
  static const maxFilesRead = 50;

  /// Whether two paths that differ in letter case are one folder on disk.
  final Future<bool> Function(String a, String b) _isOneFolder;

  final LocalFileFacts _files;
  final Future<RetroArchConfig> Function() _retroArchConfig;
  final Future<String?> Function(SystemModel system, GameModel game)
  _launchEmulatorId;

  static final _log = LoggerService.instance;

  bool? get _onAndroid =>
      platform == null ? null : platform == SavePathPlatform.android;

  /// Whether [a] and [b] name one folder.
  bool _sameName(String a, String b) =>
      foldersIgnoreCase ??
          (platform ?? SavePathPlatform.current) != SavePathPlatform.linux
      ? a.toLowerCase() == b.toLowerCase()
      : a == b;

  /// Whether [a] and [b] are one folder: two spellings, on a disk that
  /// ignores letter case.
  static Future<bool> _sameFolder(String a, String b) async {
    try {
      return await Directory(b).exists() &&
          await FileSystemEntity.identical(
            await Directory(a).resolveSymbolicLinks(),
            await Directory(b).resolveSymbolicLinks(),
          );
    } on FileSystemException {
      return false;
    }
  }

  /// Where [game]'s saves are on this device now. What it says is not
  /// refreshed: gather again for a new pass, and after a long wait.
  Future<GameSaveLayout> gather(GameModel game) async {
    try {
      return GameSaveLayout(await _gather(game));
    } catch (e) {
      _log.w('Save layout: could not gather: ${e.runtimeType}');
      final alone = SaveGame(
        system: game.systemFolderName ?? '',
        romFileName: game.romname,
        extensions: const [],
        titleId: game.titleId,
      );
      return GameSaveLayout(
        _factsWithGap(alone, [alone], SaveLayoutGap.couldNotTell),
      );
    }
  }

  SaveLayoutFacts _factsWithGap(
    SaveGame game,
    List<SaveGame> library,
    SaveLayoutGap gap,
  ) => SaveLayoutFacts(
    system: game.system,
    game: game,
    library: library,
    launch: const LaunchNotKnown(),
    gap: gap,
    platform: platform,
    foldersIgnoreCase: foldersIgnoreCase,
  );

  Future<SaveLayoutFacts> _gather(GameModel game) async {
    final folderName = game.systemFolderName ?? '';
    final system = await SystemRepository.getSystemByFolderName(folderName);
    final systemId = system?.id;
    if (system == null || systemId == null) {
      throw StateError('system "$folderName" not found');
    }
    final library = saveGamesOf(
      await GameRepository.getSaveLibraryRows(
        systemsCountingAs(system.folderName),
      ),
    );
    final launched =
        library
            .where(
              (g) =>
                  g.system == system.folderName &&
                  g.romFileName == game.romname,
            )
            .firstOrNull ??
        SaveGame(
          system: system.folderName,
          romFileName: game.romname,
          extensions: system.extensions,
          titleId: game.titleId,
        );
    if (!library.contains(launched)) library.add(launched);
    if (!system.neosync.sync) {
      return _factsWithGap(launched, library, SaveLayoutGap.systemNotSynced);
    }

    final customFolders = {
      for (final MapEntry(:key, :value)
          in (await NeoSyncSaveFolderRepository.getFoldersForSystem(
            system.folderName,
          )).entries)
        if (value.isNotEmpty) key: value,
    };
    final launch = await _launch(system, systemId, game, customFolders);
    if (launch is LaunchStandalone) {
      return SaveLayoutFacts(
        system: system.folderName,
        game: launched,
        library: library,
        launch: launch,
        customFolders: customFolders,
        recordedPaths: await _recordedPaths(
          launched.key,
          memoryCardFormatOf(launch.id),
        ),
        platform: platform,
        foldersIgnoreCase: foldersIgnoreCase,
      );
    }

    final names = await _names(system, systemId);
    final disk = await _RetroArchDisk.look(
      this,
      config: await _retroArchConfig(),
      system: system,
      game: launched,
      library: library,
      launch: launch,
      contentDir: RetroArchConfigService.contentDirName(game.romPath),
      ownCores: names.ownCores,
      othersNames: {...names.otherCores, ...names.otherFolders},
    );
    final facts = SaveLayoutFacts(
      system: system.folderName,
      game: launched,
      library: library,
      launch: launch,
      retroArch: disk.saves,
      customFolders: customFolders,
      contentDir: disk.contentDir,
      ownCores: names.ownCores,
      otherSystemsCores: names.otherCores,
      otherSystemsFolders: names.otherFolders,
      knownSaves: disk.known,
      knownSavesComplete: disk.complete,
      recordedPaths: await _recordedPaths(launched.key, retroArchCardHome),
      platform: platform,
      foldersIgnoreCase: foldersIgnoreCase,
    );
    // Whether a file where only an old download or core would have put it was
    // written since: the rules say which those are, from the same facts.
    // The save's other copies are asked for as well, to tell the app's own;
    // they may be spelt in another letter case. So is a file in RetroArch's
    // folder itself, where only one the app didn't put there shows that
    // RetroArch writes there; and one an override may have left behind.
    final places = GameSaveLayout(facts);
    final asked = {
      for (final known in disk.known)
        if (places.isInFormerPlace(known.path))
          p.basename(known.path).toLowerCase(),
    };
    final untoldRoots = {
      for (final kind in SaveKind.values)
        if (!(disk.saves?.tellsPlace(kind) ?? true)) ?disk.saves?.root(kind),
    };
    final leftRoots = {
      for (final kind in SaveKind.values)
        if (disk.saves?.movedTo(kind).isNotEmpty ?? false)
          ?disk.saves?.root(kind),
    };
    for (final (i, known) in disk.known.indexed.toList()) {
      if (asked.contains(p.basename(known.path).toLowerCase()) ||
          untoldRoots.any((root) => p.equals(root, p.dirname(known.path))) ||
          leftRoots.any((root) => p.isWithin(root, known.path))) {
        disk.known[i] = await _withRecord(known.path);
      }
    }
    return facts;
  }

  /// The file at [path] with its time and whether it changed since its last
  /// sync.
  Future<KnownSave> _withRecord(String path) async => KnownSave(
    path,
    modifiedMs: switch (await _files.check(path)) {
      FileChecked(:final fileTime) => fileTime,
      _ => null,
    },
    sinceRecord: await _sinceRecord(path),
  );

  /// The emulator [game] launches with, looked up once: on Android each
  /// emulator of the system costs calls to the platform.
  Future<LaunchEmulator> _launch(
    SystemModel system,
    String systemId,
    GameModel game,
    Map<String, String> customFolders,
  ) async {
    final id = await _launchEmulatorId(system, game);
    if (id == null) return const LaunchNotKnown();
    // Only names are needed, not whether each is installed.
    final emulators = await EmulatorRepository.getEmulatorsForSystemCurrentOs(
      systemId,
    );
    final standalone = standaloneSaveFolderFor(
      uniqueId: id,
      emulators: emulators,
      folders: customFolders,
    );
    return standalone.standalone
        ? LaunchStandalone(id, standalone.folder)
        : launchRetroArchFor(id, emulators, onAndroid: _onAndroid);
  }

  /// The folder names of the system's cores and of other systems': RetroArch's
  /// where known, older ones included, and ours unless they are surely wrong
  /// ([isFormerCoreFolder]); and the names other systems' ROM folders go by.
  /// In lower case. A system under two ids is one.
  Future<
    ({Set<String> ownCores, Set<String> otherCores, Set<String> otherFolders})
  >
  _names(SystemModel system, String systemId) async {
    final own = systemsCountingAs(system.folderName).toSet();
    final folders = await SystemRepository.getSystemFolderNames();
    final ownCores = <String>{}, otherCores = <String>{};
    for (final e in await EmulatorRepository.getEmulatorCoresCurrentOs()) {
      final core = switch (e.coreFile) {
        final file? => retroArchCoreOf(file, onAndroid: _onAndroid),
        null => null,
      };
      final isOwn =
          e.systemId == systemId || own.contains(e.systemId.toLowerCase());
      (isOwn ? ownCores : otherCores).addAll([
        for (final name in [
          ?RetroArchConfigService.coreFolderName(e.name),
          ?core?.libraryName,
          ...?core?.olderNames,
        ])
          if (name.isNotEmpty && !isFormerCoreFolder(name, ignoreCase: false))
            name.toLowerCase(),
      ]);
    }
    final ownFolders = {
      for (final f in folders)
        if (own.contains(f.systemFolder.toLowerCase())) f.name.toLowerCase(),
    };
    return (
      ownCores: ownCores,
      otherCores: otherCores.difference(ownCores),
      otherFolders: {for (final f in folders) f.name.toLowerCase()}
          .difference(ownFolders),
    );
  }

  /// The paths recorded for [game]'s saves, and for the cards the cores name
  /// themselves, of [cardHome]. None when the record can't be read: they
  /// only say how a name was spelt.
  Future<List<String>> _recordedPaths(GameKey game, String cardHome) async {
    final store = this.store;
    if (store == null) return const [];
    try {
      return [
        for (final items in (await store.itemsOfGame(game)).values)
          for (final item in items) item.path,
        for (final card in _coreCards[game.system] ?? const <String>[])
          for (final item in await store.itemsOf(
            SharedCardIdentity(game.system, cardHome, card),
          ))
            item.path,
      ];
    } on SyncRecordException catch (e) {
      _log.w('Save layout: could not read the record: ${e.runtimeType}');
      return const [];
    }
  }

  static final _coreCards = {
    'ps2': ['mcd001.ps2', 'mcd002.ps2'],
    'dc': [
      for (final port in ['a', 'b', 'c', 'd'])
        for (final slot in ['1', '2']) 'vmu_save_$port$slot.bin',
    ],
  };

  /// Whether a file has the size and time [remote] recorded at its last sync.
  static bool _isAsSynced(FileChecked check, SyncRemote remote) =>
      check.size == remote.syncedFileSize &&
      check.fileTime == remote.syncedFileTime;

  /// Whether the file at [path] still holds the bytes [connection] last
  /// synced.
  Future<SinceRecord> _sinceRecord(String path) async {
    final store = this.store, connection = this.connection;
    if (store == null || connection == null) return SinceRecord.noRecord;
    try {
      final found = await store.findItem(path);
      if (found is SyncItemNone) return SinceRecord.noRecord;
      if (found is! SyncItemOne) return SinceRecord.unknown;
      final remote = await store.remoteOf(found.item.id, connection);
      if (remote == null) return SinceRecord.noRecord;
      final base = remote.baseHash;
      if (base == null || base.isEmpty) {
        // Recorded without a hash: by its time and size, as it was then.
        return switch (await _files.check(path)) {
          final FileChecked check when _isAsSynced(check, remote) =>
            SinceRecord.unchanged,
          _ => SinceRecord.unknown,
        };
      }
      return switch (await _files.md5(path)) {
        FileHashed(:final md5) =>
          md5 == base.toLowerCase()
              ? SinceRecord.unchanged
              : SinceRecord.changed,
        _ => SinceRecord.unknown,
      };
    } on SyncRecordException {
      return SinceRecord.unknown;
    }
  }
}

/// The identity rule's games of [rows].
List<SaveGame> saveGamesOf(Iterable<SaveLibraryRow> rows) => [
  for (final row in rows)
    SaveGame(
      system: row.systemFolder,
      romFileName: row.filename,
      extensions: row.extensions,
      titleId: row.titleId,
    ),
];

/// The RetroArch core [uniqueId] is, by its core file among [emulators] (or
/// the last part of its id, when none is listed). Its name is known only when
/// [retroArchCoreOf] has it. [LaunchNotKnown] for an emulator that is no
/// RetroArch core: one this device doesn't list as standalone either.
LaunchEmulator launchRetroArchFor(
  String uniqueId,
  List<CoreEmulatorModel> emulators, {
  bool? onAndroid,
}) {
  if (!CloudPathBuilder.slugFromEmulatorUniqueId(uniqueId)
      .startsWith('retroarch.')) {
    return const LaunchNotKnown();
  }
  final file = emulators
      .where((e) => e.uniqueId == uniqueId)
      .firstOrNull
      ?.coreFilename;
  return LaunchRetroArch(
    retroArchCoreOf(
      file == null || file.isEmpty
          ? uniqueId.split(RegExp(r'\.ra(?:64|32)?\.')).last
          : file,
      onAndroid: onAndroid,
    ),
  );
}

/// Whether overrides move a game's saves, or states, and to which folders, as
/// far as they name one.
typedef _Overridden = ({
  bool saves,
  bool states,
  Set<String> savesTo,
  Set<String> statesTo,
});

/// What is directly in a folder, by name, whether that is anything, and
/// whether it could be listed.
typedef _Listed = ({
  List<String> folders,
  List<String> files,
  bool any,
  bool listed,
});

const _Overridden _notOverridden = (
  saves: false,
  states: false,
  savesTo: {},
  statesTo: {},
);

/// What is on disk in RetroArch's folders for one game: only the folders its
/// files may be in are listed, one level each.
class _RetroArchDisk {
  _RetroArchDisk._(this._gatherer, this._game, this._own, this.contentDir);

  final SaveLayoutGatherer _gatherer;
  final SaveGame _game;

  /// The library's entries of the game.
  final List<SaveGame> _own;
  final String? contentDir;

  late final RetroArchSaves? saves;
  final List<KnownSave> known = [];

  /// Whether every folder there is could be listed.
  bool complete = true;

  /// The launch core, when its name is known.
  RetroArchCore? _core;

  bool _same(String a, String? b) => b != null && _gatherer._sameName(a, b);

  static Future<_RetroArchDisk> look(
    SaveLayoutGatherer gatherer, {
    required RetroArchConfig config,
    required SystemModel system,
    required SaveGame game,
    required List<SaveGame> library,
    required LaunchEmulator launch,
    required String? contentDir,
    required Set<String> ownCores,
    required Set<String> othersNames,
  }) async {
    final own = [
      for (final other in library)
        if (other.key == game.key) other,
    ];
    final disk = _RetroArchDisk._(gatherer, game, own, contentDir);
    final folders = system.neosync.getFoldersForCurrentPlatform();
    String? root(String placeholder, String? path) =>
        path != null &&
            path.isNotEmpty &&
            (folders.contains('{SYNC_DIR}') || folders.contains(placeholder))
        ? p.absolute(path)
        : null;
    final savesFolder = root('{RETROARCH_SAVES}', config.savefileDirectory);
    final statesFolder = root('{RETROARCH_STATES}', config.savestateDirectory);
    if (savesFolder == null && statesFolder == null) {
      disk.saves = null;
      return disk;
    }
    final core = launch is LaunchRetroArch ? launch.core : null;
    disk._core = core;
    final moved = config.settingsRead
        ? await disk._overridden(config, core, game.romFileName, othersNames)
        : _notOverridden;
    // Without the sort key, the settings read don't say how files are sorted.
    final savesSortingRead =
        config.settingsRead && config.hasSortSavefilesByCore;
    final statesSortingRead =
        config.settingsRead && config.hasSortSavestatesByCore;
    final savesElsewhere = config.savefilesInContentDir || moved.saves;
    final statesElsewhere = config.savestatesInContentDir || moved.states;
    Future<({Set<String> inUse, Set<String> otherName})> list(
      String? root, {
      required String? ownFolder,
      required bool sortingRead,
      required bool elsewhere,
      required bool anyCore,
      Set<String> movedTo = const {},
    }) async => root == null
        ? const (inUse: <String>{}, otherName: <String>{})
        : disk._listRoot(
            root,
            movedTo: movedTo,
            ownFolder: ownFolder,
            lookForSigns: !sortingRead && !elsewhere,
            ofASorting: (name) =>
                disk._same(name, contentDir) ||
                disk._same(name, core?.libraryName) ||
                ownCores.contains(name.toLowerCase()) ||
                othersNames.contains(name.toLowerCase()),
            wanted: (name) =>
                ownCores.contains(name.toLowerCase()) ||
                disk._same(name, core?.libraryName) ||
                isFormerCoreFolder(name, ignoreCase: true) ||
                anyCore && !othersNames.contains(name.toLowerCase()),
          );
    final saves = await list(
      savesFolder,
      ownFolder: core?.ownFolder,
      sortingRead: savesSortingRead,
      elsewhere: savesElsewhere,
      anyCore:
          !savesSortingRead || config.sortSavefilesByCore || savesElsewhere,
      movedTo: moved.savesTo,
    );
    final states = await list(
      statesFolder,
      ownFolder: null,
      sortingRead: statesSortingRead,
      elsewhere: statesElsewhere,
      anyCore:
          !statesSortingRead || config.sortSavestatesByCore || statesElsewhere,
      movedTo: moved.statesTo,
    );
    if (!savesSortingRead || !statesSortingRead) await disk._addTimes();
    final (cardFolder, cardCore) = await disk._cards(
      system.folderName,
      config.systemDirectory,
    );
    disk.saves = RetroArchSaves(
      savesFolder: savesFolder,
      statesFolder: statesFolder,
      savesSortingRead: savesSortingRead,
      statesSortingRead: statesSortingRead,
      savesByCore: config.sortSavefilesByCore,
      savesByContent: config.sortSavefilesByContent,
      statesByCore: config.sortSavestatesByCore,
      statesByContent: config.sortSavestatesByContent,
      savesElsewhere: savesElsewhere,
      statesElsewhere: statesElsewhere,
      savesMovedTo: moved.savesTo,
      statesMovedTo: moved.statesTo,
      cardFolder: cardFolder,
      cardCore: cardCore,
      savesInUse: saves.inUse,
      statesInUse: states.inUse,
      savesUnderOtherName: saves.otherName,
      statesUnderOtherName: states.otherName,
    );
    return disk;
  }

  /// The card folder of [system]'s RetroArch core in RetroArch's system
  /// folder, and whether that core is set up: its own folder is there, as
  /// today's sync tells it (`retroArchSystemCardHome`).
  Future<(String?, CardCore)> _cards(
    String system,
    String? systemFolder,
  ) async {
    if (!sharesMemoryCards(system) ||
        systemFolder == null ||
        systemFolder.isEmpty) {
      return (null, CardCore.notSetUp);
    }
    final root = p.absolute(systemFolder);
    final folder = CloudPathBuilder.retroArchSystemCardFolder(system, root);
    final core = CloudPathBuilder.retroArchSystemCoreFolder(system, root);
    if (folder == null || core == null) return (null, CardCore.notSetUp);
    try {
      if (await Directory(core).exists()) return (folder, CardCore.setUp);
    } on FileSystemException {
      return (folder, CardCore.unknown);
    }
    return (
      folder,
      await _gatherer._files.presence(core) is FileAbsent
          ? CardCore.notSetUp
          : CardCore.unknown,
    );
  }

  /// Whether an override of the core, the content folder or the game moves
  /// its saves or states from where [config] keeps them. RetroArch reads them
  /// from `<overrides>/<core>/`, as `<core>.cfg`, `<content folder>.cfg` and
  /// `<game>.cfg`, each over the one before. Told with the folders they name,
  /// if any, not whether the game's files are there. With no name for the
  /// core, any core's folder counts but other systems'; what can't be read
  /// counts as moving both.
  Future<_Overridden> _overridden(
    RetroArchConfig config,
    RetroArchCore? core,
    String romFileName,
    Set<String> othersNames,
  ) async {
    final savesRoot = config.savefileDirectory;
    final besideSettings = config.configPath.isEmpty
        ? null
        : p.dirname(config.configPath);
    final folders = {
      if (config.overridesDirectory case final folder?)
        folder
      else ...[
        // RetroArch's own defaults: beside its settings or its saves; with
        // the setting empty, where its settings are.
        ?besideSettings,
        p.join(p.dirname(config.configPath), 'config'),
        if (savesRoot != null) p.join(p.dirname(savesRoot), 'config'),
      ],
    };
    var saves = false, states = false;
    final savesTo = <String>{}, statesTo = <String>{};
    try {
      for (final folder in folders) {
        final cores = <String>[];
        // That one is the app folder of another app on Android, which may let
        // its files be read but not listed.
        final known = folder == besideSettings ? core : null;
        try {
          if (known != null) {
            for (final name in [known.libraryName, ...known.olderNames]) {
              if (name.isNotEmpty) cores.add(p.join(folder, name));
            }
          } else {
            await for (final entity in Directory(folder).list()) {
              if (entity is Directory) cores.add(entity.path);
            }
          }
        } on PathNotFoundException {
          continue;
        }
        for (final path in cores) {
          final name = p.basename(path);
          if (core != null
              ? ![
                  core.libraryName,
                  ...core.olderNames,
                ].any((n) => _same(name, n))
              : othersNames.contains(name.toLowerCase())) {
            continue;
          }
          String? savesFolder, statesFolder;
          for (final file in {
            name,
            ?contentDir,
            p.basenameWithoutExtension(romFileName),
          }) {
            final override = p.join(path, '$file.cfg');
            if (!await File(override).exists()) continue;
            final by = await RetroArchConfigService().overrideMoves(
              override,
              config,
            );
            saves |= by.saves;
            states |= by.states;
            savesFolder = by.savesFolder ?? savesFolder;
            statesFolder = by.statesFolder ?? statesFolder;
          }
          if (savesFolder != null) savesTo.add(p.absolute(savesFolder));
          if (statesFolder != null) statesTo.add(p.absolute(statesFolder));
        }
      }
    } on FileSystemException catch (e) {
      SaveLayoutGatherer._log.w(
        'Save layout: could not read overrides: ${e.runtimeType}',
      );
      return (saves: true, states: true, savesTo: savesTo, statesTo: statesTo);
    }
    return (saves: saves, states: states, savesTo: savesTo, statesTo: statesTo);
  }

  /// Lists [root], the game's content folder and the core folders its files
  /// may be in ([wanted], by name), adding the game's files to [known].
  /// Returns the folders with something in them
  /// ([RetroArchSaves.savesInUse]), the others' only to [lookForSigns] of how
  /// RetroArch sorts, and those of them the launch core uses under another
  /// name ([RetroArchSaves.savesUnderOtherName]). The folders overrides move
  /// files to ([movedTo]) are looked in as [root] is, for the game's files
  /// alone.
  Future<({Set<String> inUse, Set<String> otherName})> _listRoot(
    String root, {
    required String? ownFolder,
    required bool lookForSigns,
    required bool Function(String name) wanted,
    required bool Function(String name) ofASorting,
    Set<String> movedTo = const {},
  }) async {
    final inUse = <String>{}, otherName = <String>{};
    Future<void> level(String sub, List<String> folders) async {
      for (final name in folders) {
        final at = sub.isEmpty ? name : '$sub/$name';
        final path = p.join(root, p.joinAll(at.split('/')));
        final isContent = sub.isEmpty && _same(name, contentDir);
        final isOwn = _same(name, ownFolder);
        if (!isContent && !isOwn && !wanted(name)) {
          if (lookForSigns && await _isInUse(path)) inUse.add(at);
          continue;
        }
        final inside = await _list(path);
        if (inside.any) inUse.add(at);
        if (isContent) await level(at, inside.folders);
        // The folder the core makes itself, and those in it.
        for (final deeper in inside.folders) {
          if (isOwn) {
            await _list(p.join(path, deeper));
          } else if (_same(deeper, ownFolder)) {
            final own = await _list(p.join(path, deeper));
            for (final kind in own.folders) {
              await _list(p.join(path, deeper, kind));
            }
          }
        }
      }
      final core = _core;
      if (core == null || folders.any((f) => _same(f, core.libraryName))) {
        return;
      }
      final parent = p.join(root, sub);
      for (final f in folders) {
        if (coreNameInOtherCase(f) == core.libraryName &&
            await _gatherer._isOneFolder(
              p.join(parent, f),
              p.join(parent, core.libraryName),
            )) {
          otherName.add(sub.isEmpty ? f : '$sub/$f');
          return;
        }
      }
      for (final name in core.olderNames) {
        final there = folders
            .where((f) => _same(f, name))
            .map((f) => sub.isEmpty ? f : '$sub/$f')
            .where(inUse.contains)
            .firstOrNull;
        if (there == null ||
            core.olderNamesNeedProof &&
                // Not told: taken for an old core's, as an unreadable one.
                !(await _holdsMoreThanSynced(p.join(root, there)) ?? true)) {
          continue;
        }
        otherName.add(there);
        break;
      }
    }

    final top = await _list(root);
    await level('', top.folders);
    // The files in it are a sign only while no folder of a sorting is in use
    // ([GameSaveLayout.newSavePath]), and one that takes a while to tell.
    if (top.files.isNotEmpty &&
        (!lookForSigns ||
            otherName.isEmpty &&
                !inUse.any(ofASorting) &&
                (await _holdsMoreThanSynced(root) ?? false))) {
      inUse.add('');
    }
    for (final folder in movedTo) {
      if (!p.isWithin(root, folder)) continue;
      await _listRoot(
        folder,
        ownFolder: ownFolder,
        lookForSigns: false,
        wanted: wanted,
        ofASorting: ofASorting,
      );
    }
    return (inUse: inUse, otherName: otherName);
  }

  /// Whether [folder] holds a save changed since its last sync, or never
  /// synced: something other than the app writes there. Null when that can't
  /// be told, or not within the limits: a folder can hold thousands, and the
  /// game waits.
  ///
  /// Asked from the cheapest: a file with no record needs no look at it, one
  /// of its synced time and size no reading, and nor does one read before and
  /// the same since.
  Future<bool?> _holdsMoreThanSynced(String folder) async {
    final listed = await _list(folder);
    if (!listed.listed) return null;
    final paths = [
      for (final name in listed.files)
        if (!isNeverASave(SaveFile('saves/$name'))) p.join(folder, name),
    ];
    if (paths.isEmpty) return false;
    final store = _gatherer.store, connection = _gatherer.connection;
    if (store == null || connection == null) return true;
    final elapsed = Stopwatch()..start();
    String keyOf(String path) =>
        savePathKey(path, platform: _gatherer.platform);
    final records = <String, List<({SyncItem item, SyncRemote? remote})>>{};
    try {
      for (final record in await store.remotesUnder([folder], connection)) {
        (records[keyOf(record.item.path)] ??= []).add(record);
      }
    } on SyncRecordException catch (e) {
      SaveLayoutGatherer._log.w(
        'Save layout: could not read the record: ${e.runtimeType}',
      );
      return null;
    }
    final synced = <(String, SyncItem, SyncRemote)>[];
    for (final path in paths) {
      switch (records[keyOf(path)]) {
        case [(:final item, :final remote?)]:
          synced.add((path, item, remote));
        case null || [(item: _, remote: null)]:
          return true;
        case _:
          // Two records of one file say nothing sure of it.
          return null;
      }
    }
    final toRead = <(String, String)>[];
    for (final (path, item, remote) in synced) {
      if (elapsed.elapsed >= _gatherer.lookLimit) return null;
      final check = await _gatherer._files.check(path);
      if (check is! FileChecked) return null;
      if (SaveLayoutGatherer._isAsSynced(check, remote)) continue;
      final base = remote.baseHash?.toLowerCase() ?? '';
      if (base.isEmpty) return null;
      final before = item.fileHash?.toLowerCase();
      if (before != null &&
          check.size == item.fileSize &&
          check.fileTime == item.fileTime) {
        if (before != base) return true;
        continue;
      }
      toRead.add((path, base));
    }
    for (final (i, (path, base)) in toRead.indexed) {
      if (i >= SaveLayoutGatherer.maxFilesRead ||
          elapsed.elapsed >= _gatherer.lookLimit) {
        return null;
      }
      final hash = await _gatherer._files.md5(path);
      if (hash is! FileHashed) return null;
      if (hash.md5 != base) return true;
    }
    return false;
  }

  Future<bool> _isInUse(String folder) async {
    try {
      return !await Directory(folder).list().isEmpty;
    } on FileSystemException {
      return true;
    }
  }

  final Map<String, _Listed> _listed = {};

  /// The folders directly in [folder], with links to folders among them, and
  /// the files, by name. A missing folder has none; one that can't be listed
  /// has none that are known.
  Future<_Listed> _list(String folder) async {
    final before = _listed[folder];
    if (before != null) return before;
    final folders = <String>[];
    final files = <String>[];
    var listed = true;
    try {
      await for (final entity in Directory(folder).list()) {
        final name = p.basename(entity.path);
        if (entity is Directory) {
          folders.add(name);
        } else {
          files.add(name);
          if (_isGames(name)) known.add(KnownSave(entity.path));
        }
      }
    } on PathNotFoundException {
      // Not there (or its card isn't): the pass's own scan tells which.
    } on FileSystemException catch (e) {
      SaveLayoutGatherer._log.w(
        'Save layout: could not list a folder: ${e.runtimeType}',
      );
      complete = false;
      listed = false;
    }
    folders.sort();
    return _listed[folder] = (
      folders: folders,
      files: files,
      any: files.isNotEmpty || folders.isNotEmpty,
      listed: listed,
    );
  }

  bool _isGames(String name) =>
      identifySave(
        SaveFile('saves/$name'),
        system: _game.system,
        games: _own,
      ) !=
      null;

  /// Fills in the times of the files in [known], and, of a save with several,
  /// whether each changed since its last sync: what tells the copy RetroArch
  /// uses when its settings weren't read.
  Future<void> _addTimes() async {
    final byName = <String, int>{};
    for (final file in known) {
      final name = p.basename(file.path).toLowerCase();
      byName[name] = (byName[name] ?? 0) + 1;
    }
    for (var i = 0; i < known.length; i++) {
      final path = known[i].path;
      if (byName[p.basename(path).toLowerCase()] == 1) continue;
      known[i] = await _gatherer._withRecord(path);
    }
  }
}
