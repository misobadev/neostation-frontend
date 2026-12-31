import 'dart:io';

import 'package:neostation/models/retroarch_config_model.dart';

import '../repositories/emulator_repository.dart';

import 'package:neostation/services/config_service.dart';
import 'package:path/path.dart' as path;
import 'package:flutter/foundation.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/utils/rom_tree.dart';

/// Service responsible for discovering, parsing, and resolving RetroArch
/// configuration settings across all supported platforms.
///
/// Locates `retroarch.cfg` by checking system-specific default paths and the
/// local application database. Resolves key directories for system files (BIOS),
/// save files, and save states, handling relative paths and platform-specific
/// environment variables.
class RetroArchConfigService {
  static final RetroArchConfigService _instance =
      RetroArchConfigService._internal();
  factory RetroArchConfigService() => _instance;
  RetroArchConfigService._internal();

  static final _log = LoggerService.instance;

  /// In-memory cache of the last successfully resolved configuration.
  RetroArchConfig? _cachedConfig;

  /// Signature of the last resolution written to the log, so the uncached
  /// fallback path does not repeat the same line on every call.
  String? _lastLoggedResolution;

  /// Flatpak app id RetroArch ships under; the same id EmuDeck installs.
  static const String _retroArchFlatpakId = 'org.libretro.RetroArch';

  /// Candidate `retroarch.cfg` locations on Linux, in probe order, for the case
  /// where no config sits beside the executable.
  ///
  /// A Flatpak RetroArch — which is what EmuDeck installs, and therefore what a
  /// Steam Deck actually runs — keeps its config under
  /// `~/.var/app/org.libretro.RetroArch/config/retroarch/`, not in
  /// `~/.config/retroarch/`. Neither install puts a `retroarch.cfg` next to the
  /// binary the launcher resolves (a Flatpak export wrapper or an EmuDeck
  /// `retroarch.sh`), so without the Flatpak candidate below discovery fell
  /// through to the `~/.config/retroarch/{saves,states}` *defaults* — a tree no
  /// RetroArch on the machine reads or writes. Saves then synced into a dead
  /// directory while real save data sat elsewhere, silently, with the sync
  /// reporting success.
  ///
  /// When both installs are present the resolved [exePath] breaks the tie, so
  /// the config that wins belongs to the RetroArch we actually launch.
  @visibleForTesting
  static List<String> linuxConfigCandidates({String? exePath}) {
    final home = ConfigService.getRealHomePath();
    final flatpakCfg = path.join(
      home,
      '.var',
      'app',
      _retroArchFlatpakId,
      'config',
      'retroarch',
      'retroarch.cfg',
    );
    final xdgCfg = path.join(home, '.config', 'retroarch', 'retroarch.cfg');

    // A Flatpak export wrapper or an EmuDeck launcher script both name the app
    // id in their path; treat either as "this machine runs the Flatpak".
    final looksFlatpak =
        exePath != null &&
        (exePath.contains(_retroArchFlatpakId) || exePath.contains('flatpak'));

    return looksFlatpak ? [flatpakCfg, xdgCfg] : [xdgCfg, flatpakCfg];
  }

  /// Where RetroArch keeps its own saves, states and system folders on Android
  /// when it can write to internal storage, as most devices let it: what it
  /// uses when its config leaves a folder at `default` (or names none). The
  /// saves and states folders are also what we fall back to when no config can
  /// be read.
  static const String _androidDefaultRoot = '/storage/emulated/0/RetroArch';

  static String get _androidRoot =>
      debugAndroidDefaultRoot ?? _androidDefaultRoot;
  static String get _androidDefaultSavesDir => '$_androidRoot/saves';
  static String get _androidDefaultStatesDir => '$_androidRoot/states';

  /// Where each RetroArch build for Android keeps its `retroarch.cfg`, in
  /// probe order.
  static const List<String> _androidConfigCandidates = [
    '/storage/emulated/0/Android/data/com.retroarch/files/retroarch.cfg',
    '/storage/emulated/0/Android/data/com.retroarch.aarch64/files/retroarch.cfg',
    '/storage/emulated/0/Android/data/com.retroarch.ra32/files/retroarch.cfg',
  ];

  /// Treats the host as Android when set, so the Android discovery can be
  /// tested on a desktop.
  @visibleForTesting
  static bool? debugAndroidOverride;

  /// Replaces [_androidConfigCandidates] when set, so a test can point
  /// discovery at a temporary folder.
  @visibleForTesting
  static List<String>? debugAndroidConfigCandidates;

  /// Replaces [_androidDefaultRoot] when set, so a test can create it.
  @visibleForTesting
  static String? debugAndroidDefaultRoot;

  /// Puts the Android seams back and forgets which unreadable configs were
  /// already logged.
  @visibleForTesting
  static void debugResetAndroidSeams() {
    debugAndroidOverride = null;
    debugAndroidConfigCandidates = null;
    debugAndroidDefaultRoot = null;
    _instance._loggedConfigFailures.clear();
    _instance._loggedBothDefaultParents.clear();
  }

  static bool get _isAndroid => debugAndroidOverride ?? Platform.isAndroid;

  /// Config files that failed to read, each logged once: [getMergedConfig]
  /// runs often while nothing is cached.
  final Set<String> _loggedConfigFailures = {};

  /// App folders already logged as holding RetroArch's folders alongside
  /// internal storage ([_androidDefaultParent]), each logged once.
  final Set<String> _loggedBothDefaultParents = {};

  /// The `retroarch.cfg` files present on Android, in probe order.
  ///
  /// No storage permission check: on some devices (an AYN Thor on Android 13)
  /// the app can read RetroArch's config without All-files access, and save
  /// sync — which has no check of its own — would otherwise run against the
  /// default layout instead of the real one. Reading the file decides.
  Future<List<String>> detectAndroidConfigPaths() async {
    if (!_isAndroid) return const [];

    return [
      for (final p in debugAndroidConfigCandidates ?? _androidConfigCandidates)
        if (await _fileExists(p)) p,
    ];
  }

  /// Parses the `retroarch.cfg` file and extracts directory configurations.
  ///
  /// Targets `system_directory`, `savefile_directory`, and `savestate_directory`.
  Future<RetroArchConfig> parseConfig(String configPath) async {
    final file = File(configPath);
    if (!await file.exists()) {
      throw Exception('RetroArch config file not found at $configPath');
    }

    String? systemDir;
    String? saveDir;
    String? stateDir;
    var sortSaves = false;
    var sortStates = false;
    var hasSortSaves = false;
    var hasSortStates = false;
    var sortSavesByContent = false;
    var sortStatesByContent = false;
    var savesInContent = false;
    var statesInContent = false;
    String? overridesDir;

    // A read error is left to the caller, which logs it once per file.
    final lines = await file.readAsLines();

    for (final line in lines) {
      final timmedLine = line.trim();
      if (timmedLine.isEmpty || timmedLine.startsWith('#')) continue;

      if (timmedLine.startsWith('system_directory')) {
        systemDir = _extractValue(timmedLine);
      } else if (timmedLine.startsWith('savefile_directory')) {
        saveDir = _extractValue(timmedLine);
      } else if (timmedLine.startsWith('savestate_directory')) {
        stateDir = _extractValue(timmedLine);
      } else {
        // The sort settings by their exact key, so a longer key that
        // starts with one of these names never sets it.
        switch (_keyOf(timmedLine)) {
          case 'sort_savefiles_enable':
            sortSaves = _extractBool(timmedLine);
            hasSortSaves = _isBool(timmedLine);
          case 'sort_savestates_enable':
            sortStates = _extractBool(timmedLine);
            hasSortStates = _isBool(timmedLine);
          case 'sort_savefiles_by_content_enable':
            sortSavesByContent = _extractBool(timmedLine);
          case 'sort_savestates_by_content_enable':
            sortStatesByContent = _extractBool(timmedLine);
          case 'savefiles_in_content_dir':
            savesInContent = _extractBool(timmedLine);
          case 'savestates_in_content_dir':
            statesInContent = _extractBool(timmedLine);
          case 'rgui_config_directory':
            overridesDir = _extractValue(timmedLine);
        }
      }
    }

    final resolvedConfig = RetroArchConfig(
      configPath: configPath,
      systemDirectory: _normalizePath(systemDir, configPath),
      savefileDirectory: _normalizePath(saveDir, configPath),
      savestateDirectory: _normalizePath(stateDir, configPath),
      sortSavefilesByCore: sortSaves,
      sortSavestatesByCore: sortStates,
      sortSavefilesByContent: sortSavesByContent,
      sortSavestatesByContent: sortStatesByContent,
      settingsRead: true,
      hasSortSavefilesByCore: hasSortSaves,
      hasSortSavestatesByCore: hasSortStates,
      savefilesInContentDir: savesInContent,
      savestatesInContentDir: statesInContent,
      overridesDirectory: _normalizePath(overridesDir, configPath),
    );

    return resolvedConfig;
  }

  /// Whether the override file at [overridePath] moves saves, or states,
  /// from where [config] keeps them: it names another folder, or sorts them
  /// otherwise. With it the folder it names for each, null for none (or for
  /// RetroArch's own). A read error is left to the caller.
  Future<({bool saves, bool states, String? savesFolder, String? statesFolder})>
  overrideMoves(String overridePath, RetroArchConfig config) async {
    var saves = false;
    var states = false;
    String? savesFolder, statesFolder;
    String? folder(String line) =>
        _normalizePath(_extractValue(line), config.configPath);
    for (final raw in await File(overridePath).readAsLines()) {
      final line = raw.trim();
      switch (_keyOf(line)) {
        case 'savefile_directory':
          savesFolder = folder(line);
          saves |= savesFolder != config.savefileDirectory;
        case 'savestate_directory':
          statesFolder = folder(line);
          states |= statesFolder != config.savestateDirectory;
        case 'sort_savefiles_enable':
          saves |= _extractBool(line) != config.sortSavefilesByCore;
        case 'sort_savefiles_by_content_enable':
          saves |= _extractBool(line) != config.sortSavefilesByContent;
        case 'savefiles_in_content_dir':
          saves |= _extractBool(line) != config.savefilesInContentDir;
        case 'sort_savestates_enable':
          states |= _extractBool(line) != config.sortSavestatesByCore;
        case 'sort_savestates_by_content_enable':
          states |= _extractBool(line) != config.sortSavestatesByContent;
        case 'savestates_in_content_dir':
          states |= _extractBool(line) != config.savestatesInContentDir;
      }
    }
    return (
      saves: saves,
      states: states,
      savesFolder: savesFolder,
      statesFolder: statesFolder,
    );
  }

  /// The key of a `key = value` line.
  static String _keyOf(String line) {
    final eq = line.indexOf('=');
    return (eq == -1 ? line : line.substring(0, eq)).trim();
  }

  /// Reads a RetroArch boolean setting, which the config file writes as a
  /// quoted `"true"`/`"false"` rather than a bare literal.
  bool _extractBool(String line) =>
      _extractValue(line)?.trim().toLowerCase() == 'true';

  /// Whether [_extractBool] reads [line] as it is meant.
  bool _isBool(String line) => const {
    'true',
    'false',
  }.contains(_extractValue(line)?.trim().toLowerCase());

  /// RetroArch's per-core subfolder name for the emulator display name
  /// [emulatorName], or null when the emulator is not a RetroArch core.
  ///
  /// With `sort_savefiles_enable`/`sort_savestates_enable` on, RetroArch files
  /// saves under the core's own name — `FCEUmm`, `Mesen-S`, `Beetle PSX HW`.
  /// Our emulator entries name the same cores as `RetroArch <Core>` (or
  /// `RetroArch64 <Core>` on Android), so dropping that prefix reproduces the
  /// folder for some cores only: many call themselves something else
  /// (`PCSX-ReARMed`, `FinalBurn Neo`). So this is only for a core whose own
  /// name isn't known (`retroArchCoreOf`).
  ///
  /// On Android the stored name also carries the RetroArch build as a
  /// ` (64-bit)`/` (32-bit)` suffix (see `SqliteService`), which is ours, not
  /// the core's: keeping it sent RomM downloads to `saves/FCEUmm (64-bit)/`,
  /// a folder RetroArch never reads (issue #511).
  static String? coreFolderName(String? emulatorName) {
    if (emulatorName == null) return null;
    final match = RegExp(
      r'^RetroArch(?:32|64)?\s+(.+?)(?:\s+\((?:32|64)-bit\))?$',
    ).firstMatch(emulatorName.trim());
    final core = match?.group(1)?.trim();
    return (core == null || core.isEmpty) ? null : core;
  }

  /// The subfolder of RetroArch's saves or states folder that a game's files
  /// go in when RetroArch sorts them: the name of the folder the content is
  /// in ([contentDir]), then the core's ([core]), each only when given.
  /// Empty for the folder itself.
  ///
  /// The order is RetroArch's own (`path_set_redirect` in `runloop.c`): it
  /// appends the content folder first and the core's library name after it.
  static String saveSubfolder({String? contentDir, String? core}) => [
    if (contentDir != null && contentDir.isNotEmpty) contentDir,
    if (core != null && core.isNotEmpty) core,
  ].join('/');

  /// A bare drive (`C:`), which is no folder name.
  static final RegExp _drive = RegExp(r'^[A-Za-z]:$');

  /// The name RetroArch gives the content folder of the game at [romPath]
  /// when it sorts saves by content folder: the name of the folder the ROM is
  /// in. Null when there is none, or it isn't a plain folder name.
  ///
  /// RetroArch gets a real path; on Android NeoStation holds a content URI,
  /// whose document id carries the same path.
  static String? contentDirName(String? romPath) {
    if (romPath == null || romPath.isEmpty) return null;
    final parts = normalizeRomPath(romPath).split('/');
    if (parts.length < 2) return null;
    final name = parts[parts.length - 2];
    // The user's own folder, not a name from a server: only a real folder
    // name is needed, whatever the platform would refuse from a server.
    return name.isEmpty ||
            name == '.' ||
            name == '..' ||
            name.contains('\\') ||
            _drive.hasMatch(name)
        ? null
        : name;
  }

  /// Extracts the configuration value from a line, stripping quotes and
  /// whitespace.
  String? _extractValue(String line) {
    if (!line.contains('=')) return null;

    final parts = line.split('=');
    if (parts.length < 2) return null;

    var value = parts[1].trim();

    if (value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    } else if (value.startsWith("'") && value.endsWith("'")) {
      value = value.substring(1, value.length - 1);
    }

    if (value == 'default' || value.isEmpty) return null;

    return value;
  }

  /// Normalizes a directory path string.
  ///
  /// Handles home directory expansion (`~`) and Windows-specific relative paths
  /// (`:\` or `:/`).
  String? _normalizePath(String? dirPath, String configPath) {
    if (dirPath == null) return null;

    var normalized = dirPath;

    if ((Platform.isMacOS || Platform.isLinux) && normalized.startsWith('~')) {
      final home = ConfigService.getRealHomePath();
      normalized = normalized.replaceFirst('~', home);
    }

    if (normalized.startsWith(':\\') || normalized.startsWith(':/')) {
      final parentDir = File(configPath).parent.path;
      return path.join(parentDir, normalized.substring(2));
    }

    if (normalized == 'default') return null;

    return normalized;
  }

  /// Returns the merged configuration by discovering the platform's standard
  /// config path and applying defaults for missing fields.
  ///
  /// Uses heuristics to find the installation directory based on user emulator
  /// settings in the local database.
  Future<RetroArchConfig> getMergedConfig({bool forceRefresh = false}) async {
    if (_cachedConfig != null && !forceRefresh) {
      return _cachedConfig!;
    }

    String? configPath;
    // On Android every build's config is tried in turn: one that can't be
    // read or parsed must not hide the next.
    var androidPaths = const <String>[];
    if (_isAndroid) {
      androidPaths = await detectAndroidConfigPaths();
      configPath = androidPaths.firstOrNull;
    } else if (Platform.isWindows) {
      try {
        final exePath = await EmulatorRepository.getRetroArchExecutablePath();
        if (exePath != null) {
          final dir = path.dirname(exePath);
          final possibleCfg = path.join(dir, 'retroarch.cfg');
          if (await File(possibleCfg).exists()) {
            configPath = possibleCfg;
          } else {
            _log.w('retroarch.cfg not found at: $possibleCfg');
          }
        } else {
          _log.w('No RetroArch emulator path found in user_emulator_config!');
        }
      } catch (e) {
        _log.e('Error checking database for RetroArch: $e');
      }

      if (configPath == null) {
        final possiblePaths = [
          'C:\\RetroArch-Win64\\retroarch.cfg',
          'C:\\RetroArch\\retroarch.cfg',
          path.join(
            Platform.environment['APPDATA'] ?? '',
            'RetroArch',
            'retroarch.cfg',
          ),
        ];
        for (final p in possiblePaths) {
          if (await File(p).exists()) {
            configPath = p;
            break;
          }
        }
      }
    } else if (Platform.isLinux) {
      String? linuxExePath;
      try {
        linuxExePath = await EmulatorRepository.getRetroArchExecutablePath();
        if (linuxExePath != null) {
          final dir = path.dirname(linuxExePath);
          final possibleCfg = path.join(dir, 'retroarch.cfg');
          if (await File(possibleCfg).exists()) {
            configPath = possibleCfg;
          }
        }
      } catch (e) {
        _log.e('Error checking database for RetroArch: $e');
      }

      if (configPath == null) {
        for (final p in linuxConfigCandidates(exePath: linuxExePath)) {
          if (await File(p).exists()) {
            configPath = p;
            break;
          }
        }
      }
    } else if (Platform.isMacOS) {
      try {
        final exePath = await EmulatorRepository.getRetroArchExecutablePath();
        if (exePath != null) {
          final dir = path.dirname(exePath);
          final possibleCfg = path.join(dir, 'retroarch.cfg');
          if (await File(possibleCfg).exists()) {
            configPath = possibleCfg;
          }
        }
      } catch (e) {
        _log.e('Error checking database for RetroArch: $e');
      }

      if (configPath == null) {
        final home = ConfigService.getRealHomePath();
        final possiblePaths = [
          path.join(
            home,
            'Library',
            'Application Support',
            'RetroArch',
            'config',
            'retroarch.cfg',
          ),
          path.join(home, 'Documents', 'RetroArch', 'retroarch.cfg'),
        ];
        for (final p in possiblePaths) {
          if (await File(p).exists()) {
            configPath = p;
            break;
          }
        }
      }
    }

    final candidates = _isAndroid ? androidPaths : [?configPath];
    for (final candidate in candidates) {
      RetroArchConfig parsed;
      try {
        parsed = await parseConfig(candidate);
      } catch (e) {
        // Not cached, so a file fixed or made readable later is read at once.
        if (_loggedConfigFailures.add(candidate)) {
          _log.e('Error parsing RetroArch config at $candidate: $e');
        }
        continue;
      }
      // Outside the read's error handling: a config read is never dropped for
      // what its folders turn out to be.
      if (_isAndroid) parsed = _withAndroidDefaultFolders(parsed);
      _cachedConfig = parsed;
      // Should it fail again later (after [clearCache]), that is news.
      _loggedConfigFailures.remove(candidate);
      _logResolution(parsed);
      return parsed;
    }

    var finalConfig = RetroArchConfig(
      configPath: configPath ?? '',
      systemDirectory: null,
      savefileDirectory: null,
      savestateDirectory: null,
    );

    // The Android seam outranks the host platform under test.
    if (!_isAndroid && Platform.isMacOS) {
      final home = ConfigService.getRealHomePath();
      final defaultSaveDir = path.join(home, 'Documents', 'RetroArch');

      String? saveDir = finalConfig.savefileDirectory;
      if (saveDir == null || !Directory(saveDir).existsSync()) {
        saveDir = defaultSaveDir;
      }

      String? stateDir = finalConfig.savestateDirectory;
      if (stateDir == null || !Directory(stateDir).existsSync()) {
        stateDir = defaultSaveDir;
      }

      finalConfig = RetroArchConfig(
        configPath: finalConfig.configPath,
        systemDirectory: finalConfig.systemDirectory,
        savefileDirectory: saveDir,
        savestateDirectory: stateDir,
      );
    }

    if (!_isAndroid && Platform.isLinux) {
      final home = ConfigService.getRealHomePath();
      final defaultSaveDir = path.join(home, '.config', 'retroarch', 'saves');
      final defaultStateDir = path.join(home, '.config', 'retroarch', 'states');

      String? saveDir = finalConfig.savefileDirectory;
      if (saveDir == null || !Directory(saveDir).existsSync()) {
        saveDir = defaultSaveDir;
      }

      String? stateDir = finalConfig.savestateDirectory;
      if (stateDir == null || !Directory(stateDir).existsSync()) {
        stateDir = defaultStateDir;
      }

      finalConfig = RetroArchConfig(
        configPath: finalConfig.configPath,
        systemDirectory: finalConfig.systemDirectory,
        savefileDirectory: saveDir,
        savestateDirectory: stateDir,
      );
    }

    if (_isAndroid) {
      String? saveDir = finalConfig.savefileDirectory;
      if (saveDir == null || !Directory(saveDir).existsSync()) {
        saveDir = _androidDefaultSavesDir;
      }

      String? stateDir = finalConfig.savestateDirectory;
      if (stateDir == null || !Directory(stateDir).existsSync()) {
        stateDir = _androidDefaultStatesDir;
      }

      finalConfig = RetroArchConfig(
        configPath: finalConfig.configPath,
        systemDirectory: finalConfig.systemDirectory,
        savefileDirectory: saveDir,
        savestateDirectory: stateDir,
      );
    }

    // Logged because this resolution is exactly where a save-sync failure hides:
    // when no config is found the directory *defaults* below are used, and if
    // those point somewhere no RetroArch actually reads, sync moves bytes into
    // a dead tree and still reports success. An empty `cfg=` in this line is
    // the tell.
    _logResolution(finalConfig);

    return finalConfig;
  }

  /// [cfg] with each folder its file leaves to RetroArch (`default`, empty or
  /// not set) filled in with RetroArch's own Android folder, as RetroArch
  /// itself does. Without this the saves folder came out null and RetroArch
  /// saves stopped syncing. A folder the file names is kept as it is.
  RetroArchConfig _withAndroidDefaultFolders(RetroArchConfig cfg) {
    if (cfg.savefileDirectory != null &&
        cfg.savestateDirectory != null &&
        cfg.systemDirectory != null) {
      return cfg;
    }
    final parent = _androidDefaultParent(cfg);
    return cfg.copyWith(
      savefileDirectory: cfg.savefileDirectory ?? path.join(parent, 'saves'),
      savestateDirectory: cfg.savestateDirectory ?? path.join(parent, 'states'),
      systemDirectory: cfg.systemDirectory ?? path.join(parent, 'system'),
    );
  }

  /// The folder RetroArch keeps its own saves, states and system folders in on
  /// Android, chosen once for all three as RetroArch does: under internal
  /// storage when it can write there (most devices), otherwise its app folder,
  /// the one holding [cfg]'s file (RetroArch's
  /// `INTERNAL_STORAGE_APPDIR_WRITABLE` case). Which one it chose isn't
  /// written down, so the one that holds any of those folders wins, internal
  /// storage first; with neither, internal storage. Both holding them is
  /// logged: one is likely left from another install.
  String _androidDefaultParent(RetroArchConfig cfg) {
    const names = ['saves', 'states', 'system'];
    final internal = _androidRoot;
    final appFolder = path.dirname(cfg.configPath);
    final inInternal = names.any((n) => _folderExists(path.join(internal, n)));
    final inAppFolder = names.any(
      (n) => _folderExists(path.join(appFolder, n)),
    );
    if (inInternal && inAppFolder && _loggedBothDefaultParents.add(appFolder)) {
      _log.w(
        'RetroArch config ${cfg.configPath} leaves folders to RetroArch, '
        'and both $internal and $appFolder hold its folders; using '
        '$internal',
      );
    }
    if (inInternal) return internal;
    if (inAppFolder) return appFolder;
    return internal;
  }

  /// Whether [filePath] is a file, false when it can't be told: another app's
  /// folder can refuse even a look.
  static Future<bool> _fileExists(String filePath) async {
    try {
      return await File(filePath).exists();
    } on FileSystemException {
      return false;
    }
  }

  /// Whether [folderPath] is a folder, false when it can't be told: another
  /// app's folder can refuse even a look (`existsSync` throws then).
  static bool _folderExists(String folderPath) {
    try {
      return Directory(folderPath).existsSync();
    } on FileSystemException {
      return false;
    }
  }

  /// Logs where RetroArch's directories were resolved to, de-duplicated so the
  /// uncached no-config-found path doesn't repeat it on every call.
  ///
  /// This resolution is exactly where a save-sync failure hides: when no config
  /// file is found the platform *defaults* are used, and if those point
  /// somewhere no RetroArch actually reads, sync moves bytes into a dead tree
  /// and still reports success. An empty `cfg=""` in this line is the tell.
  void _logResolution(RetroArchConfig cfg) {
    final signature =
        '${cfg.configPath}|${cfg.savefileDirectory}|${cfg.savestateDirectory}|'
        '${cfg.sortSavefilesByCore}|${cfg.sortSavestatesByCore}|'
        '${cfg.sortSavefilesByContent}|${cfg.sortSavestatesByContent}|'
        '${cfg.settingsRead}';
    if (signature == _lastLoggedResolution) return;
    _lastLoggedResolution = signature;
    _log.i(
      'RetroArch config resolved: cfg="${cfg.configPath}" '
      'saves="${cfg.savefileDirectory}" states="${cfg.savestateDirectory}" '
      'sortSaves=${cfg.sortSavefilesByCore} '
      'sortStates=${cfg.sortSavestatesByCore} '
      'sortSavesByContent=${cfg.sortSavefilesByContent} '
      'sortStatesByContent=${cfg.sortSavestatesByContent} '
      'settingsRead=${cfg.settingsRead}',
    );
  }

  /// Uses [config] as the resolved configuration until [clearCache].
  @visibleForTesting
  void debugSetConfig(RetroArchConfig config) => _cachedConfig = config;

  /// Clears the in-memory configuration cache.
  void clearCache() {
    _cachedConfig = null;
  }
}
