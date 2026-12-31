import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

import '../models/system_model.dart';
import '../models/custom_emulator_model.dart';
import '../models/game_model.dart';
import '../repositories/emulator_repository.dart';
import '../repositories/game_repository.dart';
import '../utils/disc/disc_paths.dart';
import '../utils/disc/m3u_playlist.dart';
import 'logger_service.dart';
import 'config_service.dart';
import 'systems_update_service.dart';

/// Service responsible for mapping system and game metadata to platform-specific
/// launch commands and intent arguments.
///
/// Leverages external JSON configuration files to support a wide variety of
/// emulators and native applications across Android, Windows, Linux, and macOS.
class LauncherService {
  static final LauncherService _instance = LauncherService._internal();
  static LauncherService get instance => _instance;

  /// Cached system configurations keyed by system folder name.
  final Map<String, Map<String, dynamic>> _configs = {};

  LauncherService._internal();

  /// Forces the platform [getLaunchCommand] resolves against.
  ///
  /// Tests use it to exercise a platform's JSON block (e.g. Linux discovery
  /// hints) on any CI host, macOS included, without a Linux machine.
  @visibleForTesting
  static String? platformOverride;

  /// The host platform name, or [platformOverride] under test.
  static String get _platform {
    final override = platformOverride;
    if (override != null) return override;
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  /// Loads a system-specific JSON configuration from the application assets.
  ///
  /// Returns true if the configuration was successfully loaded and cached.
  Future<bool> loadSystemConfig(String jsonFileName) async {
    try {
      // Prefer locally cached version downloaded from GitHub (newer than bundled).
      String jsonString;
      final cachedPath = await SystemsUpdateService.getCachedSystemPath(
        jsonFileName,
      );
      if (cachedPath != null) {
        jsonString = await File(cachedPath).readAsString();
      } else {
        jsonString = await rootBundle.loadString(
          'assets/systems/$jsonFileName',
        );
      }
      final config = jsonDecode(jsonString) as Map<String, dynamic>;

      final systemId = config['system']['id'].toString();
      await _addCustomEmulators(systemId, config);
      _configs[systemId] = config;

      LoggerService.instance.log(
        'Loaded configuration for $systemId',
        level: LogLevel.debug,
      );
      return true;
    } catch (e) {
      LoggerService.instance.log(
        'Could not load config $jsonFileName (might not exist)',
        level: LogLevel.debug,
        error: e,
      );
      return false;
    }
  }

  /// Appends the user's own emulators to a freshly decoded systems [config], in
  /// the same shape as the shipped ones, so nothing after this point has to
  /// know the difference.
  Future<void> _addCustomEmulators(
    String systemId,
    Map<String, dynamic> config,
  ) async {
    try {
      final custom = await EmulatorRepository.getCustomEmulators(systemId);
      if (custom.isEmpty) return;
      final key = config['emulators'] == null && config['players'] != null
          ? 'players'
          : 'emulators';
      config[key] = [
        ...(config[key] as List? ?? const []),
        for (final emulator in custom) emulator.toSystemsJsonEntry(),
      ];
    } catch (e) {
      // The shipped emulators must still launch without them.
      LoggerService.instance.w(
        'Could not load custom emulators for $systemId: $e',
      );
    }
  }

  /// The shipped emulators of a loaded system that can launch a game on this
  /// platform, with their platform block: the launches a custom emulator can
  /// be modelled on.
  List<({String uniqueId, String name, Map<String, dynamic> config})>
  getShippedLaunchConfigs(String systemId) {
    final config = _configs[systemId];
    final players =
        (config?['emulators'] ?? config?['players'] ?? const []) as List;
    return [
      for (final player in players.cast<Map<String, dynamic>>())
        if (!CustomEmulatorModel.isCustomId(player['unique_id'].toString()))
          if ((player['platforms'] as Map?)?[_platform]
              case final Map<String, dynamic> block)
            (
              uniqueId: player['unique_id'].toString(),
              name: player['name'].toString(),
              config: block,
            ),
    ];
  }

  /// Retrieves the detailed configuration for a specific player (emulator)
  /// within a system.
  Map<String, dynamic>? getPlayerConfig(String systemId, String uniqueId) {
    final config = _configs[systemId];
    if (config == null) return null;

    final List players =
        (config['emulators'] ?? config['players'] ?? []) as List;
    return players.firstWhere(
      (p) => p['unique_id'] == uniqueId,
      orElse: () => null,
    );
  }

  /// Returns the Linux discovery hints for one emulator, or `null` when the
  /// system config isn't loaded or the emulator declares no Linux block.
  ///
  /// The map holds `executable` plus the optional `flatpak` / `emudeck_launcher`
  /// hints — everything [LinuxEmulatorDiscovery] needs to decide whether an
  /// emulator is actually present. It exists so the *emulator list* can answer
  /// "is this installed?" without a game in hand, which `getLaunchCommand`
  /// requires. Keeping the platform-block shape known to this class alone means
  /// callers never learn the JSON layout.
  Map<String, String>? getLinuxDiscoveryHints(
    String systemId,
    String uniqueId,
  ) {
    final player = getPlayerConfig(systemId, uniqueId);
    if (player == null) return null;
    final platforms = player['platforms'] as Map<String, dynamic>?;
    final linux = platforms?['linux'] as Map<String, dynamic>?;
    if (linux == null) return null;

    final executable = linux['executable']?.toString();
    if (executable == null || executable.isEmpty) return null;

    return {
      'executable': executable,
      if (linux['flatpak'] != null) 'flatpak': linux['flatpak'].toString(),
      if (linux['emudeck_launcher'] != null)
        'emudeck_launcher': linux['emudeck_launcher'].toString(),
    };
  }

  /// Generates a comprehensive launch command or intent specification for a game.
  ///
  /// Resolves placeholders, platform-specific arguments, and Android intent
  /// extras based on the preferred player (emulator).
  ///
  /// Returns a map containing keys such as 'executable', 'args', 'package',
  /// 'activity', 'data', and 'extras'.
  Map<String, dynamic> getLaunchCommand(
    SystemModel system,
    GameModel game,
    String? preferredPlayerId,
  ) {
    Map<String, dynamic>? config = _configs[system.folderName];

    if (config == null) {
      for (final c in _configs.values) {
        if (c['system']['id'] == system.folderName) {
          config = c;
          break;
        }
      }
    }

    if (config == null) {
      LoggerService.instance.log(
        'No configuration loaded for ${system.folderName}',
        level: LogLevel.warning,
      );
      return {};
    }

    final List players =
        (config['emulators'] ?? config['players'] ?? []) as List;
    if (players.isEmpty) return {};

    Map<String, dynamic>? player;
    if (preferredPlayerId != null) {
      player = players.firstWhere(
        (p) => p['unique_id'] == preferredPlayerId,
        orElse: () => null,
      );

      player ??= players.firstWhere(
        (p) => p['name'] == preferredPlayerId,
        orElse: () => null,
      );

      if (player == null) {
        // A specific emulator was requested but it no longer exists in the
        // current systems config — typically a per-game override left stale by
        // a systems update that renamed the emulator's unique_id. Do NOT fall
        // through to players.first: the JSON is RetroArch-first for some
        // systems (e.g. 3DS), so that silently launches a *different*,
        // possibly-uninstalled emulator (RetroArch) and surfaces a misleading
        // ACTIVITY_NOT_FOUND. Return empty so the caller falls back to the
        // user-selected standalone default instead.
        LoggerService.instance.log(
          'Requested emulator "$preferredPlayerId" not found in '
          '${system.folderName} config; falling back to system default '
          '(stale per-game override?)',
          level: LogLevel.warning,
        );
        return {};
      }
    }

    player ??= players.first;

    final platforms = player!['platforms'] as Map<String, dynamic>?;
    if (platforms == null) return {};

    Map<String, dynamic>? platformConfig;
    final platform = _platform;
    if (platform == 'android') {
      platformConfig = platforms['android'];
    } else if (platform == 'windows') {
      platformConfig = platforms['windows'];
    } else if (platform == 'macos') {
      platformConfig = platforms['macos'];
    } else if (platform == 'linux') {
      platformConfig = platforms['linux'];
    }

    if (platformConfig == null) {
      LoggerService.instance.log(
        'No config for this platform in player ${player['name']}',
        level: LogLevel.warning,
      );
      return {};
    }

    final result = <String, dynamic>{'player_name': player['name']};

    if (platform == 'android') {
      // Per-emulator opt-out: emulators that need the original SAF content:// URI
      // (instead of our FileProvider rewrap) declare `"keep_saf_uri": true` in
      // their android config. Keeps the launcher free of hardcoded package names.
      result['keep_saf_uri'] = platformConfig['keep_saf_uri'] == true;
      // Emulators that cannot open an `.m3u` handed over SAF declare
      // `"m3u_first_disc": true` and are launched on the playlist's first disc
      // instead (see [resolveAndroidLaunchFiles]).
      result['m3u_first_disc'] = platformConfig['m3u_first_disc'] == true;
      if (platformConfig['directory_launch_arguments'] is String) {
        result['directory_launch_arguments'] =
            platformConfig['directory_launch_arguments'];
      }

      if (platformConfig.containsKey('launch_arguments')) {
        final args = platformConfig['launch_arguments'].toString();
        final parsed = _parseLaunchArguments(args);

        result.addAll(parsed);

        if (result.containsKey('data')) {
          result['data'] = resolvePlaceholdersAndroid(result['data'], game);
        }

        if (result.containsKey('extras')) {
          final extras = result['extras'] as List;
          for (var i = 0; i < extras.length; i++) {
            final extra = extras[i] as Map<String, dynamic>;
            final rawValue = extra['value'].toString();
            final resolvedValue = resolvePlaceholdersAndroid(rawValue, game);

            extra['value'] = resolvedValue;
          }
        }
      } else {
        result['package'] = platformConfig['package'];
        if (platformConfig.containsKey('activity')) {
          result['activity'] = platformConfig['activity'];
        }
        if (platformConfig.containsKey('action')) {
          result['action'] = platformConfig['action'];
        }
        if (platformConfig.containsKey('category')) {
          result['category'] = platformConfig['category'];
        }
        if (platformConfig.containsKey('type')) {
          result['type'] = platformConfig['type'];
        }

        if (platformConfig.containsKey('data')) {
          result['data'] = resolvePlaceholdersAndroid(
            platformConfig['data'],
            game,
          );
        }

        if (platformConfig.containsKey('extras')) {
          final extrasObj = platformConfig['extras'];
          if (extrasObj is List) {
            final resolvedExtras = extrasObj.map((e) {
              final map = e as Map<String, dynamic>;
              final val = map['value'].toString();
              return {
                'key': map['key'],
                'value': resolvePlaceholdersAndroid(val, game),
                'type': map['type'] ?? 'string',
              };
            }).toList();
            result['extras'] = resolvedExtras;
          }
        }
      }
    } else {
      if (platformConfig.containsKey('executable')) {
        result['executable'] = resolveDesktopExecutable(
          platformConfig['executable'].toString(),
          game,
        );
      }

      final launchMode = platformConfig['launch_mode']
          ?.toString()
          .trim()
          .toLowerCase();
      if (launchMode != null && launchMode.isNotEmpty) {
        result['launch_mode'] = launchMode;
      }
      final rawWorkingDirectory =
          platformConfig['working_directory']?.toString().trim() ?? '';
      if (rawWorkingDirectory.isNotEmpty) {
        result['working_directory'] = resolveDesktopWorkingDirectory(
          rawWorkingDirectory,
          game,
        );
      }

      // Linux discovery hints. These let the launcher find a Flatpak or an
      // EmuDeck-installed emulator without the user pointing a file picker at
      // it, and they live in the systems JSON so a systems update can correct
      // an app id without an app release. Absent on other platforms.
      if (platformConfig.containsKey('flatpak')) {
        result['flatpak'] = platformConfig['flatpak'];
      }
      if (platformConfig.containsKey('emudeck_launcher')) {
        result['emudeck_launcher'] = platformConfig['emudeck_launcher'];
      }
      if (platformConfig.containsKey('launch_via_open')) {
        result['launch_via_open'] = platformConfig['launch_via_open'] == true;
      }

      if (player.containsKey('unique_id')) {
        result['unique_id'] = player['unique_id'];
      }

      final rawArgs = platformConfig['args']?.toString() ?? '';
      var resolvedArgs = resolvePlaceholdersDesktop(rawArgs, game);
      // What the desktop launch actually runs: see [buildDesktopArgs].
      final argv = buildDesktopArgs(rawArgs, game);

      if (platform == 'macos' &&
          (result['executable']?.toString())?.toLowerCase().contains(
                'retroarch',
              ) ==
              true) {
        final home = ConfigService.getRealHomePath();

        if (home.isNotEmpty) {
          final corePath = '$home/Library/Application Support/RetroArch/cores/';
          final coreRegex = RegExp(r'-L\s+(?:cores[\\/])?([\w\-\.]+\.dylib)');

          if (coreRegex.hasMatch(resolvedArgs)) {
            resolvedArgs = resolvedArgs.replaceAllMapped(
              coreRegex,
              (match) => '-L "$corePath${match.group(1)}"',
            );
          }
          final coreToken = RegExp(r'^(?:cores[\\/])?([\w\-\.]+\.dylib)$');
          for (var i = 0; i + 1 < argv.length; i++) {
            if (argv[i] != '-L') continue;
            final match = coreToken.firstMatch(argv[i + 1]);
            if (match != null) argv[i + 1] = '$corePath${match.group(1)}';
          }
        }
      }

      result['args'] = resolvedArgs;
      result['argv'] = argv;
    }

    return result;
  }

  /// Tokenizes a command line argument string into an Android Intent extras map.
  ///
  /// Supports common flags used in frontend launchers like `-n`, `-a`, `-d`,
  /// and type-specific extras (`--es`, `--ez`, `--ei`, etc.).
  Map<String, dynamic> _parseLaunchArguments(String args) {
    final result = <String, dynamic>{'extras': <Map<String, dynamic>>[]};
    final parts = splitArgs(args);

    for (int i = 0; i < parts.length; i++) {
      final part = parts[i];

      if (part == '-n' && i + 1 < parts.length) {
        final component = parts[++i];
        final split = component.split('/');
        result['package'] = split[0];
        if (split.length > 1) {
          var activity = split[1];
          if (activity.startsWith('.')) {
            activity = '${split[0]}$activity';
          }
          result['activity'] = activity;
        }
      } else if (part == '-a' && i + 1 < parts.length) {
        result['action'] = parts[++i];
      } else if (part == '-d' && i + 1 < parts.length) {
        result['data'] = parts[++i];
      } else if (part == '-t' && i + 1 < parts.length) {
        result['type'] = parts[++i];
      } else if (part == '-c' && i + 1 < parts.length) {
        result['category'] = parts[++i];
      } else if ((part == '--es' || part == '-e') && i + 2 < parts.length) {
        (result['extras'] as List).add({
          'key': parts[++i],
          'value': parts[++i],
          'type': 'string',
        });
      } else if (part == '--ez' && i + 2 < parts.length) {
        (result['extras'] as List).add({
          'key': parts[++i],
          'value': parts[++i],
          'type': 'bool',
        });
      } else if (part == '--ei' && i + 2 < parts.length) {
        (result['extras'] as List).add({
          'key': parts[++i],
          'value': parts[++i],
          'type': 'int',
        });
      } else if (part == '--el' && i + 2 < parts.length) {
        (result['extras'] as List).add({
          'key': parts[++i],
          'value': parts[++i],
          'type': 'long',
        });
      } else if (part == '--ef' && i + 2 < parts.length) {
        (result['extras'] as List).add({
          'key': parts[++i],
          'value': parts[++i],
          'type': 'float',
        });
      } else if (part == '--esa' && i + 2 < parts.length) {
        (result['extras'] as List).add({
          'key': parts[++i],
          'value': parts[++i],
          'type': 'string_array',
        });
      } else if (part.startsWith('--activity-')) {
        final flagName = part.substring('--activity-'.length);
        if (result['activity_flags'] == null) {
          result['activity_flags'] = <String>[];
        }
        (result['activity_flags'] as List<String>).add(flagName);
      }
    }
    return result;
  }

  /// Splits a command line string into a list of discrete arguments, respecting
  /// double quotes.
  static List<String> splitArgs(String args) {
    final List<String> result = [];
    final regex = RegExp(r'[^\s"]+|"([^"]*)"');
    final matches = regex.allMatches(args);
    for (final match in matches) {
      if (match.group(1) != null) {
        result.add(match.group(1)!);
      } else {
        result.add(match.group(0)!);
      }
    }
    return result;
  }

  /// Resolves file-backed values after building the intent and before launching
  /// it: an `.m3u` becomes its first disc for emulators that declare
  /// `m3u_first_disc`, and standalone ScummVM gets its registered target ID
  /// instead of the descriptor URI.
  Future<void> resolveAndroidLaunchFiles(
    Map<String, dynamic> command,
    GameModel game,
  ) async {
    await _resolveDirectoryLaunch(command, game);
    await _resolveM3uFirstDisc(command, game);
    await _resolveScummVmTarget(command, game);
  }

  /// Keeps emulator-specific ISO/folder differences in the systems JSON,
  /// instead of Kotlin package checks.
  Future<void> _resolveDirectoryLaunch(
    Map<String, dynamic> command,
    GameModel game,
  ) async {
    final template = command['directory_launch_arguments'];
    final location = game.romPath;
    if (template is! String || template.isEmpty || location == null) return;
    if (!await GameRepository.isLaunchDirectory(location)) return;
    final directoryCommand = _parseLaunchArguments(template);
    if (directoryCommand['data'] is String) {
      directoryCommand['data'] = resolvePlaceholdersAndroid(
        directoryCommand['data'] as String,
        game,
      );
    }
    final extras = directoryCommand['extras'];
    if (extras is List) {
      for (final extra in extras) {
        if (extra is Map) {
          extra['value'] = resolvePlaceholdersAndroid(
            extra['value'].toString(),
            game,
          );
        }
      }
    }
    for (final key in [
      'package',
      'activity',
      'action',
      'category',
      'data',
      'type',
      'extras',
      'activity_flags',
    ]) {
      command.remove(key);
    }
    command.addAll(directoryCommand);
  }

  /// Swaps a multi-disc `.m3u` launch for the playlist's first disc.
  ///
  /// Android Dolphin resolves playlist entries by cutting the playlist path at
  /// its last `/`, which on a SAF document URI (one `%2F`-encoded component)
  /// yields a path that does not exist; the PCSX2 family has no playlist
  /// support at all and drops to its main menu. Both boot the disc directly.
  /// When the playlist cannot be read the launch keeps the playlist, which is
  /// no worse than before.
  Future<void> _resolveM3uFirstDisc(
    Map<String, dynamic> command,
    GameModel game,
  ) async {
    if (command['m3u_first_disc'] != true) return;
    final playlist = game.romPath;
    if (playlist == null || !playlist.toLowerCase().endsWith('.m3u')) return;

    final String contents;
    try {
      contents = await GameRepository.readLaunchDescriptor(playlist);
    } catch (e) {
      LoggerService.instance.w(
        'm3u first disc: cannot read $playlist ($e); launching the playlist',
      );
      return;
    }
    final disc = m3uFirstDisc(playlist, contents);
    if (disc == null) {
      LoggerService.instance.w('m3u first disc: empty playlist $playlist');
      return;
    }

    final data = command['data'];
    if (data is String) {
      command['data'] = swapPlaylistForDisc(data, playlist, disc);
    }
    final extras = (command['extras'] as List?) ?? const [];
    for (final extra in extras) {
      final value = extra['value'];
      if (value is String) {
        extra['value'] = swapPlaylistForDisc(value, playlist, disc);
      }
    }
    LoggerService.instance.i('m3u first disc: launching $disc');
  }

  /// The first disc of the playlist at [playlistPath] with [contents],
  /// resolved beside the playlist (a `%2F`-encoded SAF sibling on Android), or
  /// null when the playlist names no disc.
  @visibleForTesting
  static String? m3uFirstDisc(String playlistPath, String contents) {
    final entries = parseM3uEntries(contents);
    if (entries.isEmpty) return null;
    return resolveDiscSibling(playlistPath, entries.first);
  }

  /// [value], a built launch value, with the playlist swapped for [disc].
  ///
  /// The placeholders embed the playlist verbatim (`{file.path}` and
  /// `{file.localuri}` markers, a `content://` `{file.uri}`) or, for a bare
  /// path, as a `file://` URI. The `file://` form is swapped first, so its
  /// encoded path is not half-replaced by the verbatim pass; a `content://`
  /// playlist has no `file://` form, so that pass is skipped.
  ///
  /// This replaces every occurrence. That is right for the shipped templates,
  /// which carry the playlist as a whole value or a whole marker payload. A
  /// template embedding it inside a longer string would have that occurrence
  /// rewritten too.
  @visibleForTesting
  static String swapPlaylistForDisc(
    String value,
    String playlist,
    String disc,
  ) {
    var swapped = value;
    if (!playlist.startsWith('content://')) {
      swapped = swapped.replaceAll(
        Uri.file(playlist).toString(),
        Uri.file(disc).toString(),
      );
    }
    return swapped.replaceAll(playlist, disc);
  }

  /// Standalone ScummVM expects a registered target ID, not the descriptor URI.
  Future<void> _resolveScummVmTarget(
    Map<String, dynamic> command,
    GameModel game,
  ) async {
    const placeholder = '{tags.scummvm_id}';
    final extras = (command['extras'] as List?) ?? const [];
    bool needsId(Object? value) =>
        value is String && value.contains(placeholder);
    if (!needsId(command['data']) &&
        !extras.any((extra) => needsId(extra['value']))) {
      return;
    }
    final location = game.romPath;
    if (location == null || location.isEmpty) {
      throw const FormatException('ScummVM launch descriptor is missing');
    }
    final contents = await GameRepository.readLaunchDescriptor(location);
    final target = contents.replaceFirst(RegExp(r'^\uFEFF'), '').trim();
    // ScummVM configuration domains use letters, digits, underscores and
    // hyphens. Reject options, multiple lines and engine:game detection IDs:
    // this intent must name a game already configured in standalone ScummVM.
    if (!RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_-]*$').hasMatch(target)) {
      throw const FormatException(
        'Invalid ScummVM target in launch descriptor',
      );
    }
    if (needsId(command['data'])) {
      command['data'] = (command['data'] as String).replaceAll(
        placeholder,
        target,
      );
    }
    for (final extra in extras) {
      if (needsId(extra['value'])) {
        extra['value'] = (extra['value'] as String).replaceAll(
          placeholder,
          target,
        );
      }
    }
    LoggerService.instance.i('ScummVM launch target: $target');
  }

  /// Replaces placeholders in Android-specific launch templates with game data.
  ///
  /// Supported placeholders:
  /// - `{file.path}`     — best-effort real filesystem path; resolves SAF content://
  ///                       directly when possible, falls back to a local cache copy
  ///                       for network/NAS providers. Use for emulators that need a
  ///                       real path (RetroArch, DuckStation, AetherSX2, Dolphin…).
  /// - `{file.uri}`      — URI: content:// passes through as-is, bare paths → file://.
  ///                       Use for emulators that accept content:// natively (-d flag).
  /// - `{file.localuri}` — keeps a content:// SAF URI as-is (so the launch can grant
  ///                       read access to it); a bare path becomes a file:// URI.
  String resolvePlaceholdersAndroid(String template, GameModel game) {
    if (template.isEmpty) return template;

    String result = template;
    if (game.romPath != null) {
      final String romPath = game.romPath!;

      // {file.path} and {file.localuri} use marker-based resolution: Kotlin's
      // EmulatorLauncher detects these prefixes and resolves SAF content:// at
      // launch time — no package-name checks needed in the launcher.
      result = result.replaceAll('{file.path}', 'neostation-realpath:$romPath');
      result = result.replaceAll(
        '{file.localuri}',
        'neostation-localuri:$romPath',
      );

      // {file.uri}: content:// and file:// pass through; bare paths → file://.
      final String uri =
          (romPath.startsWith('content://') || romPath.startsWith('file://'))
          ? romPath
          : Uri.file(romPath).toString();
      result = result.replaceAll('{file.uri}', uri);

      if (game.titleId != null) {
        result = result.replaceAll('{tags.steamappid}', game.titleId!);
        result = result.replaceAll('{tags.localgameid}', game.titleId!);
        result = result.replaceAll('{tags.vita_game_id}', game.titleId!);
        result = result.replaceAll('{tags.gog}', game.titleId!);
        result = result.replaceAll('{tags.epicgame}', game.titleId!);
        result = result.replaceAll('{tags.customgame}', game.titleId!);
        result = result.replaceAll('{tags.amazon}', game.titleId!);
      }
    }
    return result;
  }

  /// Replaces placeholders in desktop launch templates with game data.
  ///
  /// Automatically applies quotes to paths containing spaces unless they are
  /// already quoted in the template.
  /// Builds the desktop argument list for [template].
  ///
  /// The template is split into arguments first and placeholders are filled
  /// in each argument afterwards, so a ROM path or tag value always stays
  /// inside exactly one argument, whatever characters it contains. (Filling
  /// the string first and splitting afterwards let a `"` in a file name end an
  /// argument early: such games failed to launch, and the rest of the name
  /// became extra arguments.)
  List<String> buildDesktopArgs(String template, GameModel game) {
    if (template.trim().isEmpty) return [];
    return [
      for (final token in splitArgs(template))
        // Profile paths are expanded before ROM names are inserted, which
        // can themselves contain literal placeholder text.
        _fillDesktopPlaceholders(ConfigService.resolvePath(token), game),
    ];
  }

  String _fillDesktopPlaceholders(String token, GameModel game) {
    final romPath = game.romPath;
    if (romPath == null) return token;
    var result = _fillDesktopFilePlaceholders(token, romPath, game);
    final titleId = game.titleId;
    if (titleId != null) {
      for (final tag in _titleIdTags) {
        result = result.replaceAll(tag, titleId);
      }
    }
    return result;
  }

  /// Fills the ROM's own placeholders in [text]. A desktop path is never a
  /// content:// URI, so `{file.localuri}` is the same file:// URI as `{file.uri}`.
  String _fillDesktopFilePlaceholders(
    String text,
    String romPath,
    GameModel game,
  ) {
    final uri = Uri.file(romPath).toString();
    return text
        .replaceAll('{file.path}', romPath)
        .replaceAll('{file.dir}', _gameDirectory(game))
        .replaceAll('{file.uri}', uri)
        .replaceAll('{file.localuri}', uri);
  }

  static const List<String> _titleIdTags = [
    '{tags.vita_game_id}',
    '{tags.steamappid}',
    '{tags.localgameid}',
    '{tags.gog}',
    '{tags.epicgame}',
    '{tags.customgame}',
    '{tags.amazon}',
  ];

  String resolvePlaceholdersDesktop(String template, GameModel game) {
    if (template.isEmpty) return template;

    // Expand profile paths before inserting ROM names, which can themselves
    // contain literal placeholder text. HOME uses the real macOS user home,
    // not the frontend's sandbox container.
    String result = ConfigService.resolvePath(template);
    if (game.romPath != null) {
      if (game.romPath!.contains(' ') && !template.contains('"{file.path}"')) {
        result = result.replaceAll('{file.path}', '"${game.romPath!}"');
      } else {
        result = result.replaceAll('{file.path}', game.romPath!);
      }

      final directory = _gameDirectory(game);
      if (directory.contains(' ') && !template.contains('"{file.dir}"')) {
        result = result.replaceAll('{file.dir}', '"$directory"');
      } else {
        result = result.replaceAll('{file.dir}', directory);
      }

      final uri = Uri.file(game.romPath!).toString();
      result = result.replaceAll('{file.uri}', uri);
      result = result.replaceAll('{file.localuri}', uri);

      if (game.titleId != null) {
        result = result.replaceAll('{tags.vita_game_id}', game.titleId!);
        result = result.replaceAll('{tags.steamappid}', game.titleId!);
        result = result.replaceAll('{tags.localgameid}', game.titleId!);
        result = result.replaceAll('{tags.gog}', game.titleId!);
        result = result.replaceAll('{tags.epicgame}', game.titleId!);
        result = result.replaceAll('{tags.customgame}', game.titleId!);
        result = result.replaceAll('{tags.amazon}', game.titleId!);
      }
    }
    return result;
  }

  /// Directory the game lives in: the folder itself for folder games, otherwise
  /// the file's parent.
  static String _gameDirectory(GameModel game) {
    final romPath = game.romPath ?? '';
    if (romPath.isEmpty) return '';
    try {
      if (FileSystemEntity.isDirectorySync(romPath)) return romPath;
    } catch (_) {
      // Fall through to the parent path.
    }
    return path.dirname(romPath);
  }

  /// Resolves an executable template without adding argument quotes.
  String resolveDesktopExecutable(String template, GameModel game) {
    if (template.isEmpty) return template;
    var result = ConfigService.resolvePath(template);
    final romPath = game.romPath;
    if (romPath != null && romPath.isNotEmpty) {
      result = _fillDesktopFilePlaceholders(result, romPath, game);
    }
    return result;
  }

  /// Resolves a working-directory template without adding argument quotes.
  String resolveDesktopWorkingDirectory(String template, GameModel game) {
    if (template.isEmpty) return template;
    var result = ConfigService.resolvePath(template);
    final romPath = game.romPath;
    if (romPath != null && romPath.isNotEmpty) {
      result = _fillDesktopFilePlaceholders(result, romPath, game);
    }
    return result;
  }

  /// Replaces `{file.content}` in a resolved launch command with the contents of
  /// a small text descriptor (the PS3 serial file).
  ///
  /// Throws [FormatException] when the descriptor is not a PS3 file, cannot be
  /// read, or does not contain a serial-shaped value.
  Future<void> resolveLaunchContent(
    Map<String, dynamic> command,
    GameModel game,
  ) async {
    final placeholder = '{file.content}';
    if (!_commandContains(command, placeholder)) return;

    final descriptor = game.romPath;
    if (descriptor == null || !descriptor.toLowerCase().endsWith('.ps3')) {
      throw const FormatException('{file.content} needs a .ps3 descriptor');
    }

    final String contents;
    try {
      contents = await GameRepository.readLaunchDescriptor(descriptor);
    } catch (error) {
      throw FormatException('Cannot read launch descriptor: $error');
    }
    final content = contents.replaceFirst(RegExp(r'^\uFEFF'), '').trim();
    if (!RegExp(r'^[A-Za-z0-9]{4,32}$').hasMatch(content)) {
      throw const FormatException('Invalid PS3 serial in launch descriptor');
    }
    _replaceInCommand(command, placeholder, content);
  }

  static bool _commandContains(Map<String, dynamic> command, String needle) {
    bool has(Object? value) {
      if (value is String) return value.contains(needle);
      if (value is List) return value.any(has);
      if (value is Map) return value.values.any(has);
      return false;
    }

    return has(command);
  }

  static void _replaceInCommand(
    Map<String, dynamic> command,
    String needle,
    String replacement,
  ) {
    Object? replace(Object? value) {
      if (value is String) return value.replaceAll(needle, replacement);
      if (value is List) return value.map(replace).toList();
      if (value is Map) {
        for (final key in value.keys.toList()) {
          value[key] = replace(value[key]);
        }
        return value;
      }
      return value;
    }

    for (final key in command.keys.toList()) {
      command[key] = replace(command[key]);
    }
  }
}
