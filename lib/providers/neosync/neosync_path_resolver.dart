part of '../neo_sync_provider.dart';

/// Centraliza la resolución de rutas para NeoSync
extension NeoSyncPathResolver on NeoSyncProvider {
  /// Resuelve una lista de rutas de sincronización para un sistema
  Future<List<String>> resolveUniversalPaths(
    SystemModel system, {
    GameModel? game,
    bool ensureExists = true,
  }) async {
    final folders = system.neosync.getFoldersForCurrentPlatform();
    final List<String> resolvedPaths = [];

    for (final folder in folders) {
      final resolved = await _resolveSinglePath(
        folder,
        system,
        game: game,
        ensureExists: ensureExists,
      );
      resolvedPaths.addAll(resolved);
    }

    // User-selected custom save folders (ARMSX2, ARMSX1, etc.) are stored per
    // system + emulator in the NeoSync module. Append every configured folder
    // for this system so custom emulator saves sync regardless of the JSON.
    final customFolders = await NeoSyncSaveFolderRepository.getFoldersForSystem(
      system.folderName,
    );
    final selectedEmulator = game?.emulatorName;
    if (system.folderName == 'xbox' &&
        HakuXSafSaveService.isHakuXEmulator(selectedEmulator)) {
      customFolders.removeWhere((emulator, _) => emulator != selectedEmulator);
    }
    if (customFolders.isNotEmpty) {
      for (final folderPath in customFolders.values) {
        if (!ensureExists || Directory(folderPath).existsSync()) {
          resolvedPaths.add(folderPath);
        }
      }
    }

    // Eliminar duplicados y rutas inexistentes si requireExists es true
    var result = resolvedPaths.toSet();
    if (ensureExists) {
      result = result.where((p) => Directory(p).existsSync()).toSet();
    }
    return result.toList();
  }

  /// Returns the configured custom save folder + emulator unique id that
  /// contains [file], or null when [file] does not live inside any of the
  /// system's custom folders.
  ///
  /// Standalone emulators are always synced through a user-selected custom
  /// folder (never auto-detected), so this is the single source of truth for
  /// deciding whether a local file is a standalone save and which emulator
  /// produced it. Nested configured folders win over their parent so the most
  /// specific root is used.
  Future<({String root, String emulatorUniqueId})?> customFolderForFile(
    SystemModel system,
    File file,
  ) async {
    final folders = await NeoSyncSaveFolderRepository.getFoldersForSystem(
      system.folderName,
    );
    final root = customRootForPath(folders, file.path);
    final emulator = customFolderEmulator(folders, root);
    if (root == null || emulator == null) return null;
    return (root: root, emulatorUniqueId: emulator);
  }

  /// The emulator whose custom folder in [folders] is [root] (the first of
  /// them, should two emulators share one folder), or null for no [root].
  String? customFolderEmulator(Map<String, String> folders, String? root) {
    if (root == null) return null;
    for (final entry in folders.entries) {
      if (entry.value == root) return entry.key;
    }
    return folders.keys.first;
  }

  /// Returns the custom folder root from [folders] that contains [filePath],
  /// preferring the most specific (longest) root, or null when none matches.
  String? customRootForPath(Map<String, String> folders, String filePath) {
    String? best;
    for (final root in folders.values) {
      if (path.equals(root, filePath) || path.isWithin(root, filePath)) {
        if (best == null || root.length > best.length) best = root;
      }
    }
    return best;
  }

  /// Resolves an absolute local file into the NeoSync v2 custom-folder metadata
  /// used by uploads: the on-disk path relative to the custom folder root, the
  /// system folder name and the emulator unique id. Returns null when [file] is
  /// not inside a configured custom folder.
  Future<
    ({String relativePath, String systemFolderName, String emulatorUniqueId})?
  >
  customFolderSyncInfo(SystemModel system, File file) async {
    final context = await customFolderForFile(system, file);
    if (context == null) return null;
    final relative = path
        .relative(file.path, from: context.root)
        .replaceAll('\\', '/');
    return (
      relativePath: relative,
      systemFolderName: system.folderName,
      emulatorUniqueId: context.emulatorUniqueId,
    );
  }

  /// Resuelve un string de ruta (con posibles placeholders) a una o más rutas absolutas
  Future<List<String>> _resolveSinglePath(
    String pathStr,
    SystemModel system, {
    GameModel? game,
    bool ensureExists = true,
  }) async {
    // 1. Placeholder {SYNC_DIR} (Saves y States de RetroArch)
    if (pathStr == '{SYNC_DIR}') {
      final List<String> paths = [];
      final saves = await _getRetroArchSavesPath();
      if (saves != null) paths.add(saves);
      final states = await _getRetroArchStatesPath();
      if (states != null) paths.add(states);
      return paths;
    }

    // 2. RetroArch Placeholders
    if (pathStr == '{RETROARCH_SAVES}') {
      final p = await _getRetroArchSavesPath();
      return p != null ? [p] : [];
    }
    if (pathStr == '{RETROARCH_STATES}') {
      final p = await _getRetroArchStatesPath();
      return p != null ? [p] : [];
    }
    if (pathStr == '{RETROARCH_SYSTEM}') {
      final p = await _getRetroArchSystemPath();
      return p != null ? [p] : [];
    }

    // 4. Resolución estándar vía ConfigService (Home, AppData, etc.)
    final resolved = ConfigService.resolvePath(pathStr);

    // Si es absoluta y existe, retornarla
    if (path.isAbsolute(resolved)) {
      if (!ensureExists || Directory(resolved).existsSync()) {
        return [resolved];
      }
      return [];
    }

    // Si es relativa, intentar resolverla respecto a carpetas del sistema
    // (Esto es para sistemas que definen carpetas de ROMs pero los saves están cerca)
    for (final sysFolder in system.folders) {
      final absPath = path.join(sysFolder, resolved);
      if (Directory(absPath).existsSync()) {
        return [absPath];
      }
    }

    if (!ensureExists && system.folders.isNotEmpty) {
      return [path.join(system.folders.first, resolved)];
    }

    return [];
  }

  /// Helper to calculate relative path for sync, with special handling for various systems
  Future<String?> _calculateSyncRelativePath(
    GameModel game,
    File file,
    String basePath, {
    bool isState = false,
    String? explicitSystemFolder,
  }) async {
    // A card RetroArch keeps in its system folder goes up under the same
    // fixed path as one in the saves folder, so every device's copy of the
    // card is one cloud file, wherever its core keeps it.
    final systemCard = await _retroArchSystemCardCloudPath(game, file);
    if (systemCard != null) return systemCard;

    // Try the NeoSync v2 standard path first. It carries system + emulator, so
    // the cloud always knows which emulator produced the save.
    final v2Path = await _buildV2CloudPath(
      game,
      file,
      basePath,
      isState: isState,
      explicitSystemFolder: explicitSystemFolder,
    );
    if (v2Path == null) {
      // Only RetroArch files whose core is unresolvable return null; skip the
      // upload rather than invent a legacy `saves/...` path or `retroarch.unknown`.
      NeoSyncProvider._log.i(
        'RA sync path: skipped ${file.path} (no resolvable core)',
      );
      return null;
    }
    if (v2Path.startsWith('v2/saves/') || v2Path.startsWith('v2/states/')) {
      return v2Path;
    }

    // Check for Dreamcast game
    bool isDreamcast =
        game.systemFolderName == 'dreamcast' || game.systemFolderName == 'dc';
    if (!isDreamcast) {
      try {
        final systemId = await GameRepository.getSystemIdForGame(game.romname);
        if (systemId != null) isDreamcast = systemId == '18';
      } catch (e) {
        NeoSyncProvider._log.e(
          'Error getting system ID for Dreamcast check (${game.romname}): $e',
        );
      }
    }

    if (isDreamcast) {
      final card = CloudPathBuilder.sharedCardPath(
        'dc',
        path.basename(file.path),
      );
      if (card != null) return card;
    }

    // Special handling for NetherSX2 on Android
    if (Platform.isAndroid && file.path.contains('xyz.aethersx2.android')) {
      return 'saves/NetherSX2/${path.basename(file.path)}';
    }

    // Special handling for PS2 (RetroArch/PCSX2)
    // Force structure: saves/PS2/filename.ps2 to match standard convention
    // (a game's sync matches the card by the same path).
    bool isPS2 = game.systemFolderName == 'ps2';
    if (!isPS2) {
      try {
        final systemId = await GameRepository.getSystemIdForGame(game.romname);
        if (systemId != null) isPS2 = systemId == '21';
      } catch (e) {
        NeoSyncProvider._log.e(
          'Error getting system ID for PS2 check (${game.romname}): $e',
        );
      }
    }

    if (isPS2) {
      final card = CloudPathBuilder.sharedCardPath(
        'ps2',
        path.basename(file.path),
      );
      if (card != null) return card;
    }

    return _calculateRelativePath(file, basePath, isState: isState);
  }

  /// Returns the canonical NeoSync file kind for [file].
  ///
  /// The kind is derived only from the file itself (never from the cloud
  /// namespace), so the same save is classified identically on every device and
  /// OS: `state` for save states, `shared` for memory cards / VMU that hold
  /// many games, `save` otherwise.
  String _syncTypeForFile(File file, {required bool isState}) =>
      CloudPathBuilder.syncTypeForPath(file.path, isState: isState);

  /// Calcula la ruta relativa para sincronización
  String _calculateRelativePath(
    File file,
    String basePath, {
    bool isState = false,
  }) {
    var relative = path.relative(file.path, from: basePath);
    String root = isState ? 'states' : 'saves';

    // Si RetroArch está en la raíz o similar, 'parent' de basePath podría ser útil
    // Pero por consistencia, NeoSync guarda como 'root/relative' si no es absoluto
    if (!relative.startsWith('..')) {
      return path.join(root, relative).replaceAll('\\', '/');
    }

    // Si está fuera de basePath, usar solo el nombre del archivo
    return path.join(root, path.basename(file.path)).replaceAll('\\', '/');
  }

  /// Builds a NeoSync v2 cloud path for a game save/state.
  ///
  /// Uses the standard `saves|states/<system>/<emulator-slug>/<scope>/...`
  /// layout so the emulator that produced the save is always identifiable.
  /// When the emulator slug cannot be determined for a non-RetroArch file it
  /// falls back to the legacy relative path so existing flows keep working;
  /// for a RetroArch file it returns null so the caller skips the upload
  /// instead of inventing `retroarch.unknown`.
  Future<String?> _buildV2CloudPath(
    GameModel game,
    File file,
    String basePath, {
    bool isState = false,
    String? explicitSystemFolder,
  }) async {
    var system = await _getSystemForGame(game);

    // If the save lives under the RetroArch saves/states dir, prefer the core
    // folder as the emulator source of truth. RetroArch stores
    // `<savesPath>/<core>/<game>.srm`, and the game's emulator metadata may
    // point at a standalone app instead of the core that wrote the save.
    String? emulatorSlug;
    String? systemFolderFromCore;
    final savesPath = await _getRetroArchSavesPath();
    final statesPath = await _getRetroArchStatesPath();
    String? retroBase;
    if (savesPath != null && path.isWithin(savesPath, file.path)) {
      retroBase = savesPath;
    } else if (statesPath != null && path.isWithin(statesPath, file.path)) {
      retroBase = statesPath;
    }
    if (retroBase != null) {
      // RetroArch saves/states are stored under their original on-disk path
      // relative to the RetroArch save/state directory (the v1 convention:
      // `saves/FinalBurn Neo/fbneo/<file>` or `states/FinalBurn Neo/<file>`),
      // so the game-start flow produces the same file name as the auto-upload.
      return _calculateRelativePath(file, retroBase, isState: isState);
    }
    emulatorSlug ??= await _resolveEmulatorSlugForGame(game, system);
    // Priority: the caller's explicit system (from the games list context),
    // then the game's own system, then the core-derived fallback. Finally the
    // emulator is cross-checked so the save never lands under a system the
    // emulator doesn't support.
    var systemFolder =
        explicitSystemFolder ??
        game.systemFolderName ??
        system?.folderName ??
        systemFolderFromCore;
    systemFolder = await _reconcileEmulatorSystem(systemFolder, emulatorSlug);

    if (systemFolder == null || emulatorSlug == null) {
      return _calculateRelativePath(file, basePath, isState: isState);
    }

    final fileName = path.basename(file.path);

    // Memory-card style files are shared between games (PS2 .ps2 memcards,
    // Dreamcast VMU, etc.), so they go under the `shared` scope without a game
    // segment. Everything else is per-game. The game segment is the save base
    // name (not the game title) so it stays consistent with the auto-upload
    // flow, which only has the file path to derive it from; a save uploaded by
    // either flow must resolve to the same cloud path.
    final lowerName = fileName.toLowerCase();
    final isSharedCard =
        (systemFolder == 'ps2' && lowerName.endsWith('.ps2')) ||
        (systemFolder == 'dc' && lowerName.contains('vmu_save')) ||
        systemFolder == 'dreamcast' && lowerName.contains('vmu_save');

    final scope = isSharedCard ? 'shared' : 'game';

    return CloudPathBuilder.build(
      system: systemFolder,
      emulatorSlug: emulatorSlug,
      scope: scope,
      filePath: fileName,
      gameName: isSharedCard ? null : path.basenameWithoutExtension(file.path),
      isState: isState,
    );
  }

  /// Resolves the local RetroArch core folder name from an emulator slug.
  ///
  /// The v2 cloud path carries the derived slug (`retroarch.mgba`), but the
  /// on-disk layout uses the core folder name (`mgba`, `mednafen_psx_hw`, ...).
  /// Only returns a folder that actually exists under [baseFolder], because the
  /// per-core subfolder layout is what the upload encodes in the first place.
  /// When no matching core folder exists on disk the save is a flat-layout
  /// save (`<base>/<game>.srm`) and must be restored flat — returning null here
  /// is what keeps the download from inventing a `<base>/<core>/` subfolder
  /// that RetroArch would never read.
  /// Resolves the NeoSync v2 game hash (`ra_hash`) for an upload.
  ///
  /// The cloud `game_hash` identifies the actual ROM behind a save. It uses the
  /// RetroAchievements hash (the real content hash, which for ZIP ROMs reflects
  /// the file *inside* the archive) rather than the save file's own hash. If the
  /// hash is already cached in the local DB it is returned; otherwise it is
  /// generated and persisted by [RetroAchievementsHashService].
  Future<String?> _resolveGameHashForUpload(GameModel game) async {
    try {
      return await RetroAchievementsHashService.generateHashForGame(game);
    } catch (e) {
      NeoSyncProvider._log.w('Error resolving game hash for ${game.name}: $e');
      return null;
    }
  }

  /// Resolves the NeoSync v2 emulator slug for a RetroArch save/state file.
  ///
  /// Only a per-core subfolder layout (`<base>/<core>/<game>.srm`) encodes the
  /// core in the path; flat saves (`<base>/<game>.srm`) have a single segment
  /// that is the file itself. For flat saves the slug is only derived from the
  /// game's own emulator *iff* that emulator is itself a RetroArch core (e.g.
  /// `gba.ra.mgba` -> `retroarch.mgba`); a standalone emulator such as GBA Free
  /// must never be reported as the producer of a RetroArch save. Returns null
  /// when no core can be determined so callers skip the upload instead of
  /// inventing `retroarch.unknown`.
  Future<String?> _resolveRetroArchEmulatorSlug(
    File file,
    String retroArchBase,
  ) async {
    final coreName = _retroArchCoreFolderForFile(file, retroArchBase);
    if (coreName != null) {
      NeoSyncProvider._log.i('RA slug: core "$coreName" for ${file.path}');
      return CloudPathBuilder.retroArchCoreSlug(coreName);
    }

    final fileName = path.basenameWithoutExtension(file.path);
    try {
      final row = await GameRepository.findRomByFilenamePrefix('$fileName%');
      if (row == null) {
        NeoSyncProvider._log.w(
          'RA slug: no game matched flat save "$fileName"; skipping',
        );
        return null;
      }
      final game = _gameModelFromRomRow(row, fileName);
      final slug = _retroArchCoreSlugFromGame(game);
      NeoSyncProvider._log.i(
        slug == null
            ? 'RA slug: flat save "$fileName" has no RetroArch core '
                  '(emulator "${game.emulatorName ?? 'unknown'}"); skipping'
            : 'RA slug: flat save "$fileName" -> $slug',
      );
      return slug;
    } catch (e) {
      NeoSyncProvider._log.w('Error resolving emulator slug for $fileName: $e');
      return null;
    }
  }

  /// Returns the RetroArch core folder name when [file] lives in a per-core
  /// subfolder under [basePath] (`<base>/<core>/<game>.srm`), else null.
  String? _retroArchCoreFolderForFile(File file, String basePath) {
    final relativeToBase = path.relative(file.path, from: basePath);
    final segments = relativeToBase.split(RegExp(r'[/\\]'));
    if (segments.length > 1) {
      final coreName = segments.first;
      // Guard against a wrong base path that exposes the saves/states root as
      // the "core" folder, which produced a bogus `retroarch.saves` slug.
      final lower = coreName.toLowerCase();
      if (coreName.isNotEmpty && lower != 'saves' && lower != 'states') {
        return coreName;
      }
    }
    return null;
  }

  /// Derives a `retroarch.<core>` slug from [game]'s emulator, but ONLY when
  /// that emulator is itself a RetroArch core (`gba.ra.mgba`,
  /// `gba.ra64.mgba`, `gba.ra32.mgba` or a core name). A standalone emulator
  /// (GBA Free, DuckStation, AetherSX2...) may be selected for a game whose
  /// save was actually written by a RetroArch core, so it is never trusted for
  /// a RetroArch save. Returns null when no RetroArch core can be determined.
  String? _retroArchCoreSlugFromGame(GameModel game) {
    final uniqueId = game.emulatorName?.trim() ?? '';
    if (uniqueId.isNotEmpty) {
      final lower = uniqueId.toLowerCase();
      if (lower.contains('.ra.') ||
          lower.contains('.ra64.') ||
          lower.contains('.ra32.')) {
        return CloudPathBuilder.slugFromEmulatorUniqueId(uniqueId);
      }
    }
    if (game.coreName != null && game.coreName!.isNotEmpty) {
      return CloudPathBuilder.retroArchCoreSlug(game.coreName!);
    }
    return null;
  }

  /// Builds a lightweight [GameModel] from a `findRomByFilenamePrefix` row so
  /// emulator/slug resolution can reuse the standard game metadata lookups.
  GameModel _gameModelFromRomRow(Map<String, dynamic> row, String fallback) {
    final romname = row['filename']?.toString() ?? fallback;
    final title = row['title_name']?.toString() ?? romname;
    return GameModel(
      name: title,
      realname: title,
      romname: romname,
      romPath: row['rom_path']?.toString(),
      systemFolderName: row['folder_name']?.toString(),
      emulatorName: row['emulator_name']?.toString(),
      year: '',
      developer: '',
      publisher: '',
      genre: '',
      players: '',
      rating: 0.0,
    );
  }

  /// Resolves the system folder name for a RetroArch save file.
  ///
  /// RetroArch organizes saves under `<base>/<core>/<game>.srm`. A core can
  /// serve several systems (e.g. `mgba` runs GBA, GB and GB-hacks), so the
  /// system is first resolved from the game by its ROM base name — the game
  /// belongs to exactly one system. Only if no game is found does it fall back
  /// to mapping the core via the emulators table. Returns null when neither
  /// matches.
  Future<String?> _systemFolderForRetroArchFile(
    File file,
    String retroArchBase,
  ) async {
    final fileName = path.basenameWithoutExtension(file.path);

    // The save base name usually matches the ROM name, so find the game by
    // prefix and use its system.
    try {
      final row = await GameRepository.findRomByFilenamePrefix('$fileName%');
      if (row != null) {
        final folder = row['folder_name']?.toString();
        if (folder != null && folder.isNotEmpty) return folder;
      }
    } catch (e) {
      NeoSyncProvider._log.w('Error resolving game system for $fileName: $e');
    }

    final relativeToBase = path.relative(file.path, from: retroArchBase);
    final segments = relativeToBase.split(RegExp(r'[/\\]'));
    // Only a per-core subfolder layout (<base>/<core>/<game>.srm) encodes the
    // core in the path. Flat saves (<base>/<game>.srm) have a single segment
    // that is the file itself, so there is no core folder to map back.
    if (segments.length <= 1) return null;
    final coreName = segments.first;
    if (coreName.isEmpty) return null;

    try {
      final rows = await SqliteService.findSystemByCoreName(coreName);
      if (rows == null || rows.isEmpty) return null;
      return rows.first['folder_name']?.toString();
    } catch (e) {
      NeoSyncProvider._log.w('Error mapping core $coreName to system: $e');
      return null;
    }
  }

  /// Resolves the NeoSync v2 emulator slug for a game.
  ///
  /// Tries, in order: the emulator's stored `neosync_slug`, a derivation from
  /// the game's emulator unique id (handles RetroArch cores collapsing
  /// RA/RA64/RA32), then the system's default standalone slug. Returns null
  /// when no emulator information is available.
  Future<String?> _resolveEmulatorSlugForGame(
    GameModel game,
    SystemModel? system,
  ) async {
    final uniqueId = game.emulatorName?.trim() ?? '';
    if (uniqueId.isNotEmpty) {
      return CloudPathBuilder.slugFromEmulatorUniqueId(uniqueId);
    }

    if (game.coreName != null && game.coreName!.isNotEmpty) {
      return CloudPathBuilder.retroArchCoreSlug(game.coreName!);
    }

    if (system == null) return null;
    try {
      final standalone = await SqliteService.getStandaloneEmulatorsBySystemId(
        system.id ?? system.folderName,
      );
      if (standalone.isNotEmpty) {
        final slug = standalone.first['neosync_slug']?.toString();
        if (slug != null && slug.isNotEmpty) return slug;
        final uniqueId = standalone.first['unique_identifier']?.toString();
        if (uniqueId != null && uniqueId.isNotEmpty) {
          return CloudPathBuilder.slugFromEmulatorUniqueId(uniqueId);
        }
      }
    } catch (e) {
      NeoSyncProvider._log.w('Error resolving emulator slug: $e');
    }
    return null;
  }

  /// Ensures [system] and [emulatorSlug] agree.
  ///
  /// A save must never be tagged with a system the emulator doesn't support.
  /// When the emulator is only registered for other systems (e.g. a NES core
  /// saving under a cps1 game that got mis-associated in the local DB) the
  /// first system the emulator actually supports is returned instead. When the
  /// pair is consistent, or the emulator is unknown, [system] is kept.
  Future<String?> _reconcileEmulatorSystem(
    String? system,
    String? emulatorSlug,
  ) async {
    if (system == null || emulatorSlug == null) return system;
    try {
      final systems = await SqliteService.findSystemsByEmulatorSlug(
        emulatorSlug,
      );
      if (systems.isEmpty || systems.contains(system)) return system;
      NeoSyncProvider._log.w(
        'Emulator $emulatorSlug is not registered for system $system; '
        'using ${systems.first} instead',
      );
      return systems.first;
    } catch (e) {
      NeoSyncProvider._log.w('Error reconciling emulator/system: $e');
      return system;
    }
  }

  /// Resuelve la ruta local para un archivo de la nube para un juego específico
  /// Resuelve la ruta local para un archivo de la nube para un juego específico
  /// Puede retornar múltiples rutas si el sistema lo requiere (ej. múltiples emuladores Switch)
  ///
  /// With [includeSystemCards] false, a card never goes into RetroArch's
  /// system folder: RomM places those itself ([retroArchSystemCardTarget]).
  Future<List<String>> resolveCloudFileToLocalPath(
    GameModel game,
    NeoSyncFile cloudFile, {
    bool includeSystemCards = true,
  }) async {
    final system = await _getSystemForGame(game);
    if (system == null) return [];

    final resolvedFolders = await resolveUniversalPaths(
      system,
      game: game,
      ensureExists:
          false, // Permitir carpetas que aún no existen para descargar
    );
    if (resolvedFolders.isEmpty) return [];

    // The backend stores the real on-disk path (relative to the emulator's
    // save/state directory) in file_path, e.g. `FinalBurn Neo/fbneo/<file>`
    // for RetroArch or `eden/<game>/<file>` for Switch. The kind (save, state,
    // custom, shared) is carried by the `type` column, so placement no longer
    // has to infer it from the path.
    final isState = cloudFile.type == 'state';
    final relativeName = cloudFile.filePath.isNotEmpty
        ? cloudFile.filePath
        : cloudFile.fileName;

    // Buscar la carpeta más apropiada.
    String targetFolder = resolvedFolders.first;

    // Prefer the configured custom folder for standalone emulators and shared
    // memory cards (type shared/custom), e.g. ARMSX2 .ps2, DuckStation memcards.
    // Custom folders are only offered for standalone emulators, so RetroArch
    // saves (no matching custom folder) fall through to the standard
    // resolution below.
    if (cloudFile.emulator != null && cloudFile.emulator!.isNotEmpty) {
      final customFolder = await NeoSyncSaveFolderRepository.getFolder(
        system.folderName,
        cloudFile.emulator!,
      );
      if (customFolder != null && customFolder.isNotEmpty) {
        // Standalone saves are stored under `v2/custom/<emulator>/<relative>`
        // in R2; strip that namespace so the file lands under the custom folder.
        var rel = relativeName;
        final prefix = 'v2/custom/${cloudFile.emulator}/';
        if (rel.startsWith(prefix)) {
          rel = rel.substring(prefix.length);
        } else {
          final m = RegExp(r'^v2/custom/[^/]+/(.+)$').firstMatch(rel);
          if (m != null) rel = m.group(1)!;
        }
        final target = safeJoin(customFolder, rel);
        if (target == null) {
          NeoSyncProvider._log.w(
            'Download: refusing ${cloudFile.filePath}: it would land outside '
            'the custom folder',
          );
          return [];
        }
        NeoSyncProvider._log.i(
          'Download: ${cloudFile.filePath} -> custom folder $target',
        );
        return [target];
      }
    }

    // A standalone emulator's save belongs in that emulator's custom folder.
    // Without one here it stays in the cloud: placed in RetroArch's saves
    // folder, it was uploaded again as RetroArch's, and RetroArch got a save
    // it never asked for.
    if (cloudFile.type == 'custom') {
      NeoSyncProvider._log.d(
        'Download: not placing ${cloudFile.filePath}: no custom folder here '
        'for ${cloudFile.emulator ?? 'its emulator'}',
      );
      return const [];
    }

    // A card every game of the system shares goes where the RetroArch core
    // keeps it, in the system folder, on a device where that core is set up.
    if (includeSystemCards && !isState) {
      final systemCard = await _retroArchSystemCardTarget(
        system.folderName,
        relativeName,
      );
      if (systemCard != null) return systemCard;
    }

    if (isState) {
      final statesPath = await _getRetroArchStatesPath();
      if (statesPath != null) {
        targetFolder = statesPath;
      } else {
        // Fallback: buscar carpeta que parezca de states
        for (final folder in resolvedFolders) {
          if (folder.toLowerCase().contains('state') ||
              folder.toLowerCase().contains('sstates')) {
            targetFolder = folder;
            break;
          }
        }
      }
    } else {
      final savesPath = await _getRetroArchSavesPath();
      if (savesPath != null) {
        targetFolder = savesPath;
      } else {
        // Fallback: buscar carpeta que parezca de saves
        for (final folder in resolvedFolders) {
          if (folder.toLowerCase().contains('save') ||
              folder.toLowerCase().contains('memcards')) {
            targetFolder = folder;
            break;
          }
        }
      }
    }

    // relativeName is the server's file_path: keep it inside the folder.
    final target = safeJoin(targetFolder, relativeName);
    if (target == null) {
      NeoSyncProvider._log.w(
        'Download: refusing $relativeName: it would land outside $targetFolder',
      );
      return [];
    }
    return [target];
  }

  // =========================================
  // RETROARCH PATH HELPERS (Centralized)
  // =========================================

  Future<String?> _getRetroArchSavesPath() async {
    try {
      final config = await RetroArchConfigService().getMergedConfig();
      return config.savefileDirectory;
    } catch (e) {
      NeoSyncProvider._log.e('Error getting RetroArch saves path: $e');
      return null;
    }
  }

  Future<String?> _getRetroArchStatesPath() async {
    try {
      final config = await RetroArchConfigService().getMergedConfig();
      return config.savestateDirectory;
    } catch (e) {
      NeoSyncProvider._log.e('Error getting RetroArch states path: $e');
      return null;
    }
  }

  Future<String?> _getRetroArchSystemPath() async {
    try {
      final config = await RetroArchConfigService().getMergedConfig();
      return config.systemDirectory;
    } catch (e) {
      NeoSyncProvider._log.e('Error getting RetroArch system path: $e');
      return null;
    }
  }

  /// The folder of RetroArch's system folder where the RetroArch core of
  /// [systemFolder] keeps the memory cards its games share
  /// ([CloudPathBuilder.retroArchSystemCardFolder]), normalised so the
  /// listing, placement and sync records all name a card the same way. Null
  /// when RetroArch's system folder isn't known (no retroarch.cfg read, or, off
  /// Android, `system_directory` unset or "default"), or for a system whose
  /// games don't share cards.
  Future<String?> _retroArchSystemCardFolder(String? systemFolder) async {
    if (!_sharesMemoryCards(systemFolder)) return null;
    final systemDirectory = await _getRetroArchSystemPath();
    if (systemDirectory == null || systemDirectory.isEmpty) return null;
    final folder = CloudPathBuilder.retroArchSystemCardFolder(
      systemFolder,
      systemDirectory,
    );
    return folder == null ? null : path.normalize(path.absolute(folder));
  }

  /// [systemFolder]'s card folder ([_retroArchSystemCardFolder]) when the
  /// RetroArch core that uses it is set up on this device (its own folder is
  /// in the system folder): there, the system folder is where the system's
  /// shared cards live. Null otherwise.
  Future<String?> _retroArchSystemCardHome(String? systemFolder) async {
    final folder = await _retroArchSystemCardFolder(systemFolder);
    final systemDirectory = await _getRetroArchSystemPath();
    if (folder == null || systemDirectory == null) return null;
    final core = CloudPathBuilder.retroArchSystemCoreFolder(
      systemFolder,
      systemDirectory,
    );
    try {
      if (core == null || !await Directory(core).exists()) return null;
    } on FileSystemException catch (e) {
      // e.g. a system folder in another app's private storage.
      NeoSyncProvider._log.w('Could not check $core: $e');
      return null;
    }
    return folder;
  }

  /// The folders of RetroArch's system folder that hold cards shared by a
  /// system's games, whether or not they exist yet. Only their top level
  /// holds cards: Flycast keeps textures in subfolders of its own.
  Future<List<String>> _retroArchSystemCardFolders() async => [
    for (final system in const ['ps2', 'dc'])
      ?await _retroArchSystemCardFolder(system),
  ];

  /// The cards directly in [folder], [system]'s card folder of RetroArch's
  /// system folder, named like the cards the core keeps there
  /// ([CloudPathBuilder.isRetroArchSystemCardName]). Not its subfolders, nor
  /// a link, which would point the sync at a file elsewhere.
  Future<List<String>> _listRetroArchSystemCards(
    SystemModel system,
    String folder, {
    required int maxFileSize,
  }) async {
    final cards = <String>[];
    try {
      if (!await Directory(folder).exists()) return const [];
      await for (final entity in Directory(folder).list(followLinks: false)) {
        if (entity is! File ||
            !CloudPathBuilder.isRetroArchSystemCardName(
              system.folderName,
              path.basename(entity.path),
            )) {
          continue;
        }
        try {
          if (await entity.length() > maxFileSize) continue;
        } on FileSystemException {
          continue;
        }
        cards.add(entity.path);
      }
    } on FileSystemException catch (e) {
      NeoSyncProvider._log.w('Could not list the cards in $folder: $e');
    }
    return cards;
  }

  /// The cloud path of [file] when it is a card in its system's card folder
  /// of RetroArch's system folder: the same fixed path as a card in the
  /// saves folder ([CloudPathBuilder.sharedCardPath]). Null otherwise.
  Future<String?> _retroArchSystemCardCloudPath(
    GameModel game,
    File file,
  ) async {
    final fileName = path.basename(file.path);
    // Most uploads are of other files: no lookup for those.
    if (!CloudPathBuilder.isRetroArchSystemCardName('ps2', fileName) &&
        !CloudPathBuilder.isRetroArchSystemCardName('dc', fileName)) {
      return null;
    }
    final system = await _getSystemForGame(game);
    final folder = await _retroArchSystemCardFolder(system?.folderName);
    if (folder == null ||
        !path.equals(path.normalize(path.absolute(file.parent.path)), folder)) {
      return null;
    }
    return CloudPathBuilder.sharedCardPath(system!.folderName, fileName);
  }

  // ── Public reuse hooks for other sync providers (e.g. RomM) ───────────────

  /// [systemFolder]'s card folder in RetroArch's system folder when the
  /// RetroArch core that keeps its shared cards there is set up on this
  /// device; null otherwise (see [_retroArchSystemCardHome]).
  Future<String?> retroArchSystemCardHome(String? systemFolder) =>
      _retroArchSystemCardHome(systemFolder);

  /// Where the card named [fileName] goes in [systemFolder]'s card folder of
  /// RetroArch's system folder: null when it doesn't go there (not named like
  /// the core's cards, or the core isn't set up here), empty when something is
  /// already in its place (see [_retroArchSystemCardTarget]).
  Future<List<String>?> retroArchSystemCardTarget(
    String systemFolder,
    String fileName,
  ) async {
    final cloudPath = CloudPathBuilder.sharedCardPath(systemFolder, fileName);
    if (cloudPath == null) return null;
    return _retroArchSystemCardTarget(systemFolder, cloudPath);
  }

  /// Where a cloud card at [cloudPath] goes in RetroArch's system folder: the
  /// card folder of [systemFolder]'s core, when the card is named like the
  /// cards the core keeps there and the core is set up on this device
  /// ([_retroArchSystemCardHome]). Null when it doesn't go there. Empty when
  /// it does but something is already in its place: a card the sync didn't
  /// list (too large, unreadable) is never written over, nor is a link
  /// written through.
  Future<List<String>?> _retroArchSystemCardTarget(
    String systemFolder,
    String cloudPath,
  ) async {
    final fileName = path.basename(cloudPath);
    final fixedPath = CloudPathBuilder.sharedCardPath(systemFolder, fileName);
    if (fixedPath == null ||
        !CloudPathBuilder.isRetroArchSystemCardName(systemFolder, fileName) ||
        CloudPathBuilder.canonicalSaveKey(cloudPath) !=
            CloudPathBuilder.canonicalSaveKey(fixedPath)) {
      return null;
    }
    final folder = await _retroArchSystemCardHome(systemFolder);
    if (folder == null) return null;
    final target = safeJoin(folder, fileName);
    if (target == null) return const [];
    try {
      if (await FileSystemEntity.type(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        // Every sync asks this for each cloud card, the cards already here
        // included, so not a warning.
        NeoSyncProvider._log.d(
          'Download: not placing $cloudPath: $target is already there',
        );
        return const [];
      }
    } on FileSystemException catch (e) {
      NeoSyncProvider._log.w('Download: not placing $cloudPath: $e');
      return const [];
    }
    NeoSyncProvider._log.i('Download: $cloudPath -> system folder $target');
    return [target];
  }

  // =========================================
  // HELPER METHODS (Restored/Moved)
  // =========================================

  /// Gets all save files recursively from a directory.
  ///
  /// NeoSync backup copies (`*.neosync.bak`) are excluded so the recovery
  /// safety net is never itself uploaded or synced. A subfolder that can't be
  /// read is skipped; the rest of the folder is still listed.
  Future<List<File>> _getSaveFiles(String directoryPath) async {
    final skipped = <String>[];
    try {
      final paths = await listSaveFilePaths([directoryPath], skipped: skipped);
      return paths.map(File.new).toList();
    } catch (e) {
      NeoSyncProvider._log.e('Error listing save files in $directoryPath: $e');
      return [];
    } finally {
      _logUnreadable(skipped);
    }
  }

  void _logUnreadable(List<String> folders) {
    for (final folder in folders) {
      NeoSyncProvider._log.w(
        'Save listing skipped an unreadable folder: $folder',
      );
    }
  }
}
