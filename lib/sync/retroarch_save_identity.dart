import 'package:path/path.dart' as p;

import '../repositories/emulator_repository.dart';
import '../repositories/game_repository.dart';
import '../repositories/system_repository.dart';
import '../services/retroarch_config_service.dart';
import '../utils/retroarch_core.dart';
import 'engine/save_identity.dart';
import 'engine/system_aliases.dart';

/// Which save the file at [savePath] is, under [root], RetroArch's save
/// folder (or its state folder, [isState]): what the save-sync engine's rule
/// says ([identifySave]), for today's sync.
///
/// What is said stays with NeoSync, so this says nothing where it can see two
/// answers. Null for:
/// * a file named after no game in this device's library;
/// * one named after games of two consoles, unless its folder says which: the
///   core it is named after plays only one of them, or it is named after the
///   console's own folder. Today's sync finds a game's saves by name in every
///   core's folder, so it can't say: a save of the SNES game "Aladdin" it
///   sends may be the Mega Drive game's;
/// * one named after two files of one console in the library. They may be two
///   games, each with a save of that name;
/// * a Switch game, told by title ids, which this doesn't read.
///
/// What it can't see is a game that is gone: a save left by one, in a folder
/// that names neither core nor console, is told as the library's game of that
/// name.
///
/// The library is read off the UI isolate where the database allows it
/// ([GameRepository.readRuleLibrary]), for a file about to be uploaded.
Future<SaveIdentity?> retroArchSaveIdentity(
  String savePath, {
  required String root,
  required bool isState,
}) async {
  final name = p.basename(savePath);
  // Part of a name outside Windows, and a folder to the rule.
  if (name.contains(r'\')) return null;
  final systems = await _systemsOfFolders(
    p.isWithin(root, savePath)
        ? p.split(p.relative(p.dirname(savePath), from: root))
        : const [],
  );
  return GameRepository.readRuleLibrary(
    _identifier(name, isState: isState, systems: systems),
  );
}

/// The systems a save can be of by the [folders] it is in, or null when none
/// of them says.
///
/// RetroArch sorts saves by the folder their game is in, then by core. What
/// is inside a core's folder is the core's own affair, and so is a folder a
/// core makes for itself ([isCoreOwnFolder]): FB Alpha's `fba` is no sign of
/// the system that goes by that name too.
Future<Set<String>?> _systemsOfFolders(List<String> folders) async {
  if (folders.every((folder) => folder == '.')) return null;
  final systems = await SystemRepository.getAllSystems();
  final systemOfId = {
    for (final system in systems)
      system.id: canonicalSaveSystem(system.folderName),
  };
  final ofCore = <String, Set<String>>{};
  for (final emulator in await EmulatorRepository.getEmulatorCoresCurrentOs()) {
    final system = systemOfId[emulator.systemId];
    if (system == null) continue;
    final core = switch (emulator.coreFile) {
      final file? => retroArchCoreOf(file),
      null => null,
    };
    for (final name in [
      ?RetroArchConfigService.coreFolderName(emulator.name),
      ?core?.libraryName,
      ...?core?.olderNames,
      ...?core?.formerNames,
    ]) {
      if (name.isNotEmpty) (ofCore[name.toLowerCase()] ??= {}).add(system);
    }
  }

  bool isCore(String folder) =>
      ofCore.containsKey(folder.toLowerCase()) || isCoreFolder(folder);
  bool isOwn(String folder) => isCoreOwnFolder(folder, ignoreCase: true);

  Set<String>? found;
  for (final (i, folder) in folders.indexed) {
    final name = folder.toLowerCase();
    final own = isOwn(folder);
    final here = {
      ...?ofCore[name],
      for (final system in systems)
        if ([
          system.folderName,
          if (!own) ...system.folders,
        ].any((known) => known.toLowerCase() == name))
          canonicalSaveSystem(system.folderName),
    };
    if (here.isNotEmpty) found = found?.intersection(here) ?? here;
    // A game's folder can be named like a core ("Race"): the core's own
    // folder then comes next.
    final next = i + 1 < folders.length ? folders[i + 1] : null;
    final coreNext = next != null && isCore(next) && !isOwn(next);
    if ((own || isCore(folder)) && !coreNext) break;
  }
  return found;
}

/// [_identify] for the other isolate: made here, it takes these values along
/// and nothing else.
SaveIdentity? Function(RuleLibraryRows) _identifier(
  String name, {
  required bool isState,
  required Set<String>? systems,
}) =>
    (rows) => _identify(rows, name, isState: isState, systems: systems);

SaveIdentity? _identify(
  RuleLibraryRows rows,
  String name, {
  required bool isState,
  required Set<String>? systems,
}) {
  final library = <String, List<SaveGame>>{};
  // Hidden games too, or a save could be taken for a shorter-named game's.
  for (final row in rows.games) {
    final folderName = row['system_folder_name'].toString();
    final system = canonicalSaveSystem(folderName);
    if (systems != null && !systems.contains(system)) continue;
    (library[system] ??= []).add(
      SaveGame(
        system: folderName,
        romFileName: row['filename'].toString(),
        extensions: rows.extensions[row['system_id'].toString()] ?? const {},
      ),
    );
  }

  // Of the path, the rule reads the root, which tells a state from a save,
  // and the name.
  final file = SaveFile('${isState ? 'states' : 'saves'}/$name');
  GameSaveIdentity? found;
  for (final MapEntry(key: system, value: games) in library.entries) {
    final identity = identifySave(file, system: system, games: games);
    if (identity is! GameSaveIdentity) continue;
    if (found != null) return null;
    if (games.where((game) => game.key == identity.game).length > 1) {
      return null;
    }
    found = identity;
  }
  return found?.game.system == 'switch' ? null : found;
}
