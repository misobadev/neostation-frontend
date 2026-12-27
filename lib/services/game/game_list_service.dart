import 'package:path/path.dart' as path;
import 'package:neostation/services/logger_service.dart';

import '../../models/game_model.dart';
import '../../models/database_game_model.dart';
import '../../models/neo_sync_models.dart';
import '../../utils/kept_save_copy.dart';
import '../../models/system_model.dart';
import '../../repositories/game_repository.dart';
import '../collections/smart_collections_service.dart';
import '../../repositories/system_repository.dart';
import '../../constants/system_folder_names.dart';

/// Loads game lists/details and resolves their display names.
///
/// Owns the read side of the game catalogue: pulling [DatabaseGameModel]s from
/// the repositories, applying per-system naming preferences (extension/tag
/// stripping, scraped-title coalescing) via [_resolveListDisplayName], and
/// mapping them to UI [GameModel]s. Also the small pure list utilities
/// ([groupGamesByGenre]/[getFavoriteGames]/[getRecentlyPlayedGames]). Extracted
/// verbatim from [GameService], which now delegates its list/detail methods
/// here. Stateless aside from the shared logger and the name-cleanup regexes.
class GameListService {
  GameListService._();

  static final _log = LoggerService.instance;

  static final RegExp _parenthesesRegex = RegExp(r'\([^)]*\)');
  static final RegExp _bracketsRegex = RegExp(r'\[[^\]]*\]');
  static final RegExp _whitespaceRegex = RegExp(r'\s+');

  static bool _hasScreenscraperRealName(DatabaseGameModel dbGame) {
    final t = dbGame.screenscraperRealName?.trim();
    return t != null && t.isNotEmpty;
  }

  /// Sanitizes a filename for display in the UI based on user preferences.
  ///
  /// Optionally strips extensions, regional tags (parentheses), and technical
  /// tags (brackets).
  static String _formatListNameFromFilename(
    String filename,
    Set<String> validExtensionsSet, {
    required bool hideExtension,
    required bool hideParentheses,
    required bool hideBrackets,
  }) {
    String name = filename;
    if (hideExtension) {
      final extWithDot = path.extension(name).toLowerCase();
      if (extWithDot.isNotEmpty) {
        final ext = extWithDot.substring(1);
        if (validExtensionsSet.contains(ext)) {
          name = name.substring(0, name.length - extWithDot.length);
        }
      }
    }
    if (hideParentheses) {
      name = name.replaceAll(_parenthesesRegex, '');
    }
    if (hideBrackets) {
      name = name.replaceAll(_bracketsRegex, '');
    }
    name = name.replaceAll(_whitespaceRegex, ' ').trim();
    if (!hideExtension) {
      name = name.replaceAll(RegExp(r'\s+(?=\.[^.]+$)'), '');
    }
    return name;
  }

  static String _formatListNameFromScrapedTitle(String rawTitle) {
    String name = rawTitle.trim();
    name = name.replaceAll(_whitespaceRegex, ' ').trim();
    name = name.replaceAll(RegExp(r'\s+(?=\.[^.]+$)'), '');
    return name;
  }

  /// The name the game lists show for [dbGame] under a system's naming
  /// [settings] (a `user_system_settings` row) and lower-case [extensions].
  ///
  /// Pure, so smart-collection title rules can apply it in a worker isolate
  /// and match what the user actually sees.
  static String listDisplayName(
    DatabaseGameModel dbGame,
    Map<String, Object?> settings,
    Set<String> extensions,
  ) => _resolveListDisplayName(
    dbGame: dbGame,
    preferFileName: (settings['prefer_file_name'] ?? 0) == 1,
    hideExtension: (settings['hide_extension'] ?? 1) == 1,
    hideParentheses: (settings['hide_parentheses'] ?? 1) == 1,
    hideBrackets: (settings['hide_brackets'] ?? 1) == 1,
    validExtensionsSet: extensions,
  ).name;

  /// Resolves the optimal display name for a game considering scraped metadata
  /// and user-defined naming conventions.
  static ({String name, bool showRomFileNameSubtitle}) _resolveListDisplayName({
    required DatabaseGameModel dbGame,
    required bool preferFileName,
    required bool hideExtension,
    required bool hideParentheses,
    required bool hideBrackets,
    required Set<String> validExtensionsSet,
  }) {
    final filename = dbGame.filename;
    final scraped = _hasScreenscraperRealName(dbGame);
    final coalesced = dbGame.realName ?? dbGame.titleName ?? filename;

    if (preferFileName) {
      return (
        name: _formatListNameFromFilename(
          filename,
          validExtensionsSet,
          hideExtension: hideExtension,
          hideParentheses: hideParentheses,
          hideBrackets: hideBrackets,
        ),
        showRomFileNameSubtitle: false,
      );
    }
    if (scraped) {
      return (
        name: _formatListNameFromScrapedTitle(coalesced),
        showRomFileNameSubtitle: true,
      );
    }
    if (coalesced != filename) {
      return (name: coalesced, showRomFileNameSubtitle: false);
    }
    return (
      name: _formatListNameFromFilename(
        filename,
        validExtensionsSet,
        hideExtension: hideExtension,
        hideParentheses: hideParentheses,
        hideBrackets: hideBrackets,
      ),
      showRomFileNameSubtitle: false,
    );
  }

  /// Retrieves a list of games for a specific system, applying metadata formatting.
  ///
  /// If the 'all' system is requested, it aggregates games across all supported
  /// emulation systems (excluding Android and Music).
  ///
  /// For a smart collection, [smartPaths] are its already-evaluated matches
  /// (see [loadGamesForCollection]). Collection load failures propagate so
  /// the list can show an error instead of an empty collection.
  static Future<List<GameModel>> loadGamesForSystem(
    SystemModel system, {
    Set<String>? smartPaths,
  }) async {
    final collectionId = SystemFolderNames.collectionIdOf(system.folderName);
    if (collectionId != null) {
      return loadGamesForCollection(collectionId, smartPaths: smartPaths);
    }
    try {
      if (system.folderName == SystemFolderNames.favorites) {
        return await _loadFavoriteGames();
      }

      if (system.folderName == SystemFolderNames.all) {
        final databaseGames = (await GameRepository.getAllGames())
            .where(
              (dbGame) =>
                  !dbGame.isHidden &&
                  !SystemFolderNames.isAndroidApps(dbGame.systemFolderName) &&
                  dbGame.systemFolderName != 'music',
            )
            .toList();

        return await _mapAggregateGames(databaseGames);
      }

      if (system.id == null) {
        return [];
      }

      final databaseGames = (await GameRepository.getGamesBySystem(system.id!))
          .where((dbGame) => !dbGame.isHidden)
          .toList();
      final validExtensions = await SystemRepository.getExtensionsForSystem(
        system.id!,
      );

      final settings = await SystemRepository.getSystemSettings(system.id!);
      final preferFileName = (settings['prefer_file_name'] ?? 0) == 1;
      final hideExtension = (settings['hide_extension'] ?? 1) == 1;
      final hideParentheses = (settings['hide_parentheses'] ?? 1) == 1;
      final hideBrackets = (settings['hide_brackets'] ?? 1) == 1;

      final validExtensionsSet = validExtensions
          .map((e) => e.toLowerCase())
          .toSet();

      final games = databaseGames.map((dbGame) {
        final resolved = _resolveListDisplayName(
          dbGame: dbGame,
          preferFileName: preferFileName,
          hideExtension: hideExtension,
          hideParentheses: hideParentheses,
          hideBrackets: hideBrackets,
          validExtensionsSet: validExtensionsSet,
        );

        return GameModel(
          romname: dbGame.filename,
          realname: dbGame.realName ?? dbGame.filename,
          name: resolved.name,
          showRomFileNameSubtitle: resolved.showRomFileNameSubtitle,
          descriptions: dbGame.descriptions,
          videoUrl: dbGame.videoUrl,
          year: dbGame.year ?? '',
          developer: dbGame.developer ?? '',
          publisher: dbGame.publisher ?? '',
          genre: dbGame.genre ?? '',
          players: dbGame.players ?? '',
          rating: dbGame.rating ?? 0.0,
          isFavorite: dbGame.isFavorite,
          lastPlayed: dbGame.lastPlayed,
          playTime: dbGame.playTime,
          romPath: dbGame.romPath,
          emulatorName: dbGame.emulatorName,
          coreName: dbGame.coreName,
          raHash: dbGame.raHash,
          idRa: dbGame.idRa,
          systemRaId: dbGame.systemRaId,
          raNumAchievements: dbGame.raNumAchievements,
          systemId: dbGame.appSystemId,
          systemFolderName: system.folderName,
          cloudSyncEnabled: dbGame.cloudSyncEnabled,
          titleId: dbGame.titleId,
          titleName: dbGame.titleName,
        );
      }).toList();

      return games;
    } catch (e) {
      _log.e('Error loading games for ${system.realName}: $e');
      return [];
    }
  }

  static Future<List<GameModel>> _loadFavoriteGames() async {
    final databaseGames = (await GameRepository.getFavoriteGames())
        .where((dbGame) => !dbGame.isHidden)
        .toList();

    return _mapAggregateGames(databaseGames);
  }

  /// Loads the games of one collection, in the same display-ready shape as the
  /// favourites list.
  ///
  /// The repository query already joins `app_systems`, so every game carries
  /// its `systemFolderName`/`systemRealName` — the aggregate-view code path
  /// (launch, details card, secondary display) branches on those being present.
  /// Hidden ROMs are filtered here rather than in SQL, exactly as
  /// [_loadFavoriteGames] does. A smart collection given [smartPaths] reads
  /// only those rows rather than re-evaluating its rules.
  ///
  /// Throws on a database failure: an empty list would read as "no games
  /// match", which is a different thing to tell the user.
  static Future<List<GameModel>> loadGamesForCollection(
    String collectionId, {
    Set<String>? smartPaths,
  }) async {
    try {
      final databaseGames = (await SmartCollectionsService.gamesFor(
        collectionId,
        smartPaths: smartPaths,
      )).where((dbGame) => !dbGame.isHidden).toList();

      return await _mapAggregateGames(databaseGames);
    } catch (e) {
      _log.e('Error loading games for collection $collectionId: $e');
      rethrow;
    }
  }

  /// Maps games drawn from several systems at once into display-ready
  /// [GameModel]s.
  ///
  /// Shared by the `all` view, favourites and collections: each of those pulls
  /// rows spanning many systems, so the per-system naming settings and valid
  /// extensions are prefetched once per distinct system rather than once per
  /// game. Callers filter hidden ROMs before handing the list over.
  static Future<List<GameModel>> _mapAggregateGames(
    List<DatabaseGameModel> databaseGames,
  ) async {
    final (:settingsBySystem, :extensionsBySystem) = await _namingBySystem(
      databaseGames,
    );

    return databaseGames.map((dbGame) {
      final sid = dbGame.appSystemId ?? '';
      final settings = settingsBySystem[sid] ?? {};
      final preferFileName = (settings['prefer_file_name'] ?? 0) == 1;
      final hideExtension = (settings['hide_extension'] ?? 1) == 1;
      final hideParentheses = (settings['hide_parentheses'] ?? 1) == 1;
      final hideBrackets = (settings['hide_brackets'] ?? 1) == 1;
      final extSet = extensionsBySystem[sid] ?? {};

      final resolved = _resolveListDisplayName(
        dbGame: dbGame,
        preferFileName: preferFileName,
        hideExtension: hideExtension,
        hideParentheses: hideParentheses,
        hideBrackets: hideBrackets,
        validExtensionsSet: extSet,
      );

      return GameModel(
        romname: dbGame.filename,
        realname: dbGame.realName ?? dbGame.filename,
        name: resolved.name,
        showRomFileNameSubtitle: resolved.showRomFileNameSubtitle,
        descriptions: dbGame.descriptions,
        videoUrl: dbGame.videoUrl,
        year: dbGame.year ?? '',
        developer: dbGame.developer ?? '',
        publisher: dbGame.publisher ?? '',
        genre: dbGame.genre ?? '',
        players: dbGame.players ?? '',
        rating: dbGame.rating ?? 0.0,
        isFavorite: dbGame.isFavorite,
        lastPlayed: dbGame.lastPlayed,
        playTime: dbGame.playTime,
        romPath: dbGame.romPath,
        emulatorName: dbGame.emulatorName,
        coreName: dbGame.coreName,
        raHash: dbGame.raHash,
        idRa: dbGame.idRa,
        systemRaId: dbGame.systemRaId,
        raNumAchievements: dbGame.raNumAchievements,
        systemId: dbGame.appSystemId,
        systemFolderName: dbGame.systemFolderName,
        systemRealName: dbGame.systemRealName,
        cloudSyncEnabled: dbGame.cloudSyncEnabled,
        titleId: dbGame.titleId,
        titleName: dbGame.titleName,
      );
    }).toList();
  }

  /// The name each of [databaseGames] shows in a list, by `rom_path`, under
  /// its own system's naming settings.
  static Future<Map<String, String>> listDisplayNames(
    List<DatabaseGameModel> databaseGames,
  ) async {
    final (:settingsBySystem, :extensionsBySystem) = await _namingBySystem(
      databaseGames,
    );
    return {
      for (final dbGame in databaseGames)
        dbGame.romPath: listDisplayName(
          dbGame,
          settingsBySystem[dbGame.appSystemId ?? ''] ?? const {},
          extensionsBySystem[dbGame.appSystemId ?? ''] ?? const {},
        ),
    };
  }

  /// The game a NeoSync cloud [save] belongs to, as the system folder and ROM
  /// filename [GameRepository.updateCloudSyncEnabled] takes, or null unless
  /// exactly one game is found.
  ///
  /// The save's own system decides; every system is searched only when the
  /// row names none. A game matches when the save's `game_name` is a name an
  /// upload sends for it: the name the game lists show (a launch or selection
  /// from a list sends the list's game), the name [GameModel.fromDatabaseModel]
  /// gives (a launch from search), its ROM filename, or that filename without
  /// its extension (the automatic upload of the saves folder names a save's
  /// game after the save file). Of several matches, only those whose ROM
  /// filename without its extension is the save file's base name are kept.
  ///
  /// When no game matches and `game_name` is the save file's base name, the
  /// save is looked up as the automatic upload looks it up
  /// ([GameRepository.findRomForSaveName]: a RetroArch save is named after
  /// the content it loaded, so `Game (USA).srm` can belong to `Game.zip`),
  /// among the same games; only a single game found that way counts.
  ///
  /// A memory card that every game of its system shares belongs to no game,
  /// whichever game's sync uploaded it, so it matches none: a `shared` row,
  /// or a card in a standalone emulator's custom folder, which is uploaded as
  /// `custom` with the name of the game whose sync sent it.
  static Future<({String systemFolder, String filename})?> findGameForCloudSave(
    NeoSyncFile save,
  ) async {
    final gameName = save.gameName;
    final system = save.systemName;
    final searchAll = system == null || system.isEmpty;
    final where = searchAll ? 'any system' : system;
    ({String systemFolder, String filename})? none(String why) {
      _log.w(
        'Cloud save ${save.filePath} ("$gameName", $where): no game to turn '
        'cloud sync off for: $why',
      );
      return null;
    }

    if (save.type == 'shared') return none('a shared memory card');
    if (gameName.isEmpty) return none('the save names no game');
    final games = searchAll
        ? await GameRepository.getAllGames()
        : await GameRepository.loadGamesForSystem(system);
    if (games.isEmpty) return none('no games in $where');

    // Cloud paths use `/`, but a row uploaded from Windows may not.
    final savePath = save.filePath.replaceAll('\\', '/');
    final saveStem = path.posix.basenameWithoutExtension(savePath);
    final listNames = await listDisplayNames(games);
    var matches = games
        .where(
          (g) =>
              g.filename == gameName ||
              path.basenameWithoutExtension(g.filename) == gameName ||
              GameModel.fromDatabaseModel(g).name == gameName ||
              listNames[g.romPath] == gameName,
        )
        .toList();
    final byName = matches.length;
    if (byName > 1) {
      matches = matches
          .where((g) => path.basenameWithoutExtension(g.filename) == saveStem)
          .toList();
      if (matches.length != 1) {
        return none(
          '$byName games match by name, ${matches.length} of them named '
          'after the save file',
        );
      }
    } else if (byName == 0) {
      if (gameName != saveStem) return none('no game matches');
      matches = _gamesForSaveName(games, saveStem);
      if (matches.length != 1) {
        return none(
          'no game matches by name, and ${matches.length} by the save '
          "file's name",
        );
      }
    }

    final game = matches.single;
    final folder = game.systemFolderName;
    if (folder == null || folder.isEmpty) return none('the game has no system');
    // The game's own folder, not the row's name for it (an alias, or in
    // another case), is what knows whether the system shares its cards.
    if (isSystemMemoryCard(folder, savePath)) {
      return none('a memory card every game of $folder shares');
    }
    return (systemFolder: folder, filename: game.filename);
  }

  /// The games among [games] that [GameRepository.findRomForSaveName] would
  /// take [saveBaseName] for: of the first of its names that any ROM
  /// filename starts with (ignoring case), every such game, so that a caller
  /// can tell one game from several.
  ///
  /// Of several, only those whose ROM filename without its extension is that
  /// name (ignoring case) are kept, when there are any: the lookup takes the
  /// shortest filename first, so `Mega Man (USA).srm` went to `Mega Man.zip`,
  /// not `Mega Man 2.zip`.
  static List<DatabaseGameModel> _gamesForSaveName(
    List<DatabaseGameModel> games,
    String saveBaseName,
  ) {
    for (final prefix in GameRepository.saveNamePrefixes(saveBaseName)) {
      final lower = prefix.toLowerCase();
      final found = games
          .where((g) => g.filename.toLowerCase().startsWith(lower))
          .toList();
      if (found.length > 1) {
        final exact = found
            .where(
              (g) =>
                  path.basenameWithoutExtension(g.filename).toLowerCase() ==
                  lower,
            )
            .toList();
        return exact.isEmpty ? found : exact;
      }
      if (found.isNotEmpty) return found;
    }
    return const [];
  }

  /// Naming settings and lower-cased valid extensions, read once per distinct
  /// system among [databaseGames].
  static Future<
    ({
      Map<String, Map<String, dynamic>> settingsBySystem,
      Map<String, Set<String>> extensionsBySystem,
    })
  >
  _namingBySystem(List<DatabaseGameModel> databaseGames) async {
    final systemIds = databaseGames
        .map((g) => g.appSystemId)
        .whereType<String>()
        .toSet();

    final settingsBySystem = await SystemRepository.getSystemSettingsMap(
      systemIds,
    );
    final extensionsBySystem =
        await SystemRepository.getExtensionsMapForSystems(systemIds);
    return (
      settingsBySystem: settingsBySystem,
      extensionsBySystem: extensionsBySystem,
    );
  }

  /// Fetches detailed metadata for a specific game instance.
  static Future<GameModel?> getGameDetails(
    SystemModel system,
    String romName,
  ) async {
    try {
      if (system.id == null) return null;

      final dbGame = await GameRepository.getSingleGame(system.id!, romName);
      if (dbGame == null) return null;

      final settings = await SystemRepository.getSystemSettings(system.id!);
      final preferFileName = (settings['prefer_file_name'] ?? 0) == 1;
      final hideExtension = (settings['hide_extension'] ?? 1) == 1;
      final hideParentheses = (settings['hide_parentheses'] ?? 1) == 1;
      final hideBrackets = (settings['hide_brackets'] ?? 1) == 1;
      final validExtensions = await SystemRepository.getExtensionsForSystem(
        system.id!,
      );
      final validExtensionsSet = validExtensions
          .map((e) => e.toLowerCase())
          .toSet();

      final resolved = _resolveListDisplayName(
        dbGame: dbGame,
        preferFileName: preferFileName,
        hideExtension: hideExtension,
        hideParentheses: hideParentheses,
        hideBrackets: hideBrackets,
        validExtensionsSet: validExtensionsSet,
      );

      return GameModel(
        romname: dbGame.filename,
        realname: dbGame.realName ?? dbGame.filename,
        name: resolved.name,
        showRomFileNameSubtitle: resolved.showRomFileNameSubtitle,
        descriptions: dbGame.descriptions,
        videoUrl: dbGame.videoUrl,
        year: dbGame.year ?? '',
        developer: dbGame.developer ?? '',
        publisher: dbGame.publisher ?? '',
        genre: dbGame.genre ?? '',
        players: dbGame.players ?? '',
        rating: dbGame.rating ?? 0.0,
        isFavorite: dbGame.isFavorite,
        lastPlayed: dbGame.lastPlayed,
        playTime: dbGame.playTime,
        romPath: dbGame.romPath,
        emulatorName: dbGame.emulatorName,
        coreName: dbGame.coreName,
        raHash: dbGame.raHash,
        idRa: dbGame.idRa,
        systemRaId: dbGame.systemRaId,
        raNumAchievements: dbGame.raNumAchievements,
        systemId: dbGame.appSystemId,
        systemFolderName: system.folderName,
        cloudSyncEnabled: dbGame.cloudSyncEnabled,
        titleId: dbGame.titleId,
        titleName: dbGame.titleName,
      );
    } catch (e) {
      _log.e('Error loading game details for $romName: $e');
      return null;
    }
  }

  /// Groups a list of games by their genre metadata.
  static Map<String, List<GameModel>> groupGamesByGenre(List<GameModel> games) {
    Map<String, List<GameModel>> grouped = {};

    for (var game in games) {
      final genre = game.genre.isEmpty ? 'Unknown' : game.genre;
      if (!grouped.containsKey(genre)) {
        grouped[genre] = [];
      }
      grouped[genre]!.add(game);
    }

    return grouped;
  }

  /// Filters a list of games to return only those marked as favorites.
  static List<GameModel> getFavoriteGames(List<GameModel> games) {
    return games.where((game) => game.isFavorite ?? false).toList();
  }

  /// Filters and sorts a list of games to return the 10 most recently played instances.
  static List<GameModel> getRecentlyPlayedGames(List<GameModel> games) {
    final playedGames = games.where((game) => game.lastPlayed != null).toList();
    playedGames.sort((a, b) => b.lastPlayed!.compareTo(a.lastPlayed!));
    return playedGames.take(10).toList();
  }
}
