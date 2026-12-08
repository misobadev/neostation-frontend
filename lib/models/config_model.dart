import 'dart:convert';

import 'custom_sfx.dart';

import 'package:neostation/constants/recent_card_sizes.dart';

import 'emulator_model.dart';

import 'package:neostation/utils/grid_sizes.dart';
import 'package:neostation/utils/romm_download_concurrency.dart';

String _normalizeGameListSize(String value) =>
    const {'S', 'M', 'L', 'XL'}.contains(value) ? value : 'S';

bool _parseBool(Object? value) {
  if (value is bool) return value;
  final text = value?.toString().toLowerCase();
  return text == '1' || text == 'true';
}

/// Reads the preview delay from the new integer key, falling back to the old
/// on/off boolean from builds before the setting became a delay.
int _parseVideoPreviewDelay(Map<String, dynamic> json) {
  final raw = json['videoPreviewDelay'] ?? json['video_preview_delay'];
  if (raw != null) {
    final parsed = int.tryParse(raw.toString());
    if (parsed != null) return parsed.clamp(-1, 5);
  }

  final legacy = json['videoPreviews'] ?? json['video_previews'];
  if (legacy == null) return 2;
  return [false, 0, '0', 'false'].contains(legacy) ? -1 : 2;
}

/// Represents the global application configuration and user preferences.
class ConfigModel {
  /// Maximum number of storable slots in the secondary "Now Playing" app dock.
  /// The dock always persists this many slots so assignments in higher slots
  /// survive when the user shrinks the visible count ([dockSlotCount]).
  static const int dockMaxSlots = 5;

  /// Normalizes a persisted grid size, defaulting to M.
  static String normalizeGridColumns(Object? value) =>
      GridSizes.normalize(value);

  /// Smallest and largest number of dock slots the user may choose to show.
  static const int dockMinSlotCount = 0;
  static const int dockMaxSlotCount = dockMaxSlots;

  /// Coerces an arbitrary value into a fixed-length [dockMaxSlots] list of
  /// package-name strings, accepting either a `List` or a JSON-encoded string.
  static List<String> normalizeDock(dynamic raw) {
    List<dynamic> list;
    if (raw is List) {
      list = raw;
    } else if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        list = decoded is List ? decoded : const [];
      } catch (_) {
        list = const [];
      }
    } else {
      list = const [];
    }
    final out = List<String>.filled(dockMaxSlots, '');
    for (var i = 0; i < dockMaxSlots && i < list.length; i++) {
      out[i] = list[i]?.toString() ?? '';
    }
    return out;
  }

  /// List of absolute paths to directories containing game ROMs.
  final List<String> romFolders;

  /// List of platform identifiers for the emulated systems detected during the last scan.
  final List<String> detectedSystems;

  /// Timestamp of the last successful ROM folder synchronization.
  final DateTime? lastScan;

  /// Map of emulator configurations, keyed by their unique identifier.
  final Map<String, EmulatorModel> emulators;

  /// Preferred display mode for the game list (e.g., 'list', 'grid', 'carousel').
  final String gameViewMode;

  /// Preferred display mode for the system list (e.g., 'grid', 'list').
  final String systemViewMode;

  /// Whether to display detailed game metadata by default.
  final bool showGameInfo;

  /// Whether the application should run in exclusive fullscreen mode.
  final bool isFullscreen;

  /// Whether the device should shut down immediately upon exiting the application (optimized for bartop/cabinets).
  final bool bartopExitPoweroff;

  /// Whether to automatically trigger a ROM scan when the application starts.
  final bool scanOnStartup;

  /// Whether hidden files/folders (dot-prefixed) should be ignored during ROM scan.
  final bool ignoreHiddenFiles;

  /// Ignore leading English articles when ordering game titles.
  final bool ignoreArticlesInGameSort;

  /// Preview video delay in seconds: -1 disables previews, 0 plays as soon as
  /// the decoder is ready, and 1..5 holds the screenshot for that long.
  final int videoPreviewDelay;

  /// Whether the initial onboarding/setup process has been finished.
  final bool setupCompleted;

  /// Whether to hide the secondary screen interface (useful for dual-monitor setups).
  final bool hideBottomScreen;

  /// Whether the main interface is shown on the secondary (bottom) screen and
  /// the secondary interface on the main one. Android 10+ dual-screen devices.
  final bool swapScreens;

  /// Whether to play background audio/music from game preview videos.
  final bool videoSound;

  /// Whether UI sound effects (navigation, clicks) are enabled.
  final bool sfxEnabled;

  /// Playback volume for UI sound effects, from silent (0.0) to full (0.75).
  final double sfxVolume;
  final Map<SfxAction, CustomSfx> customSfx;

  /// Whether the header clock should use a 12-hour format with AM/PM (false = 24-hour).
  final bool use12HourClock;

  /// The property used to sort the system list (e.g., 'alphabetical', 'release_year').
  final String systemSortBy;

  /// The sort direction for the system list ('asc' or 'desc').
  final String systemSortOrder;

  /// How the collections browser orders its cards: `name`, `date_added` or
  /// `game_count`. Separate from [systemSortBy] on purpose — the two screens
  /// list different things.
  final String collectionSortBy;

  /// Direction for [collectionSortBy]: `asc` or `desc`.
  final String collectionSortOrder;

  /// The ISO language code for the application interface (e.g., 'en', 'es').
  final String appLanguage;

  /// Whether to hide the "Recently Played" card from the main dashboard.
  final bool hideRecentCard;

  /// Cell span of the "Recently Played" card in the systems grid: `'default'`
  /// (3x2) or `'2x1'`. Ignored by the carousel, where every card is one slot.
  final String recentCardSize;

  /// The game details card tab the user last selected with L1/R1, stored as the
  /// `DetailTab` enum name (e.g. 'wheel', 'box2d', 'screenshotVideo').
  ///
  /// Persisting it keeps the choice across games, systems and restarts. A tab
  /// that is unavailable for the current game (no achievements, for instance)
  /// falls back to the wheel for display only — the preference is kept so it
  /// comes back on a game that supports it.
  final String gameDetailsTab;

  /// Whether the Sync navigation tab is hidden from the header strip and the
  /// L1/R1 tab cycle.
  ///
  /// Stored as "hidden" rather than "shown" so the default (`false`) is
  /// visible: a tab added in a future version appears for upgrading users
  /// instead of silently staying hidden. See `NavTab` in utils/nav_tabs.dart.
  final bool hideTabSync;

  /// Whether the Achievements navigation tab is hidden. See [hideTabSync].
  final bool hideTabAchievements;

  /// Whether the Scraper navigation tab is hidden. See [hideTabSync].
  final bool hideTabScraper;

  /// Whether the RomM navigation tab is hidden. See [hideTabSync].
  final bool hideTabRomm;

  /// Whether the Search card is left off the systems screen. Hidden unless
  /// the user turns it on in Systems settings (`user_config.hide_search_card`,
  /// migration v158); search stays reachable from every card's Y menu.
  final bool hideSearchCard;

  /// Whether the Discovery navigation tab is hidden. See [hideTabSync].
  final bool hideTabDiscovery;

  /// Seconds of inactivity before the secondary "Now Playing" panel dims, or `0`
  /// to never dim. Only meaningful when a secondary display is active.
  final int nowPlayingDimDelay;

  /// How dark the secondary "Now Playing" panel goes when it dims, as a
  /// percentage 0–100 (0 = no dim, 100 = pure black).
  final int nowPlayingDimLevel;

  /// How much the game fanart/background art is dimmed behind the logo on the
  /// secondary screen, as a percentage 0–100 (0 = off/full brightness). Keeps
  /// the logo at full brightness so it stands out against busy fanart.
  final int fanartDimLevel;

  /// Package names occupying the secondary "Now Playing" app dock, one entry
  /// per slot. Always [dockMaxSlots] long; an empty string marks a free slot.
  final List<String> dockApps;

  /// Whether the secondary "Now Playing" app dock is shown at all.
  final bool dockEnabled;

  /// Whether the secondary display hides the system logo while browsing,
  /// showing only the background art (no logo or system name). Separate from
  /// [hideSystemLogos], which only affects the main screen's system cards.
  final bool secondaryHideSystemLogo;

  /// How many dock slots are visible, from [dockMinSlotCount] to
  /// [dockMaxSlotCount]. Slots beyond this stay persisted but hidden.
  final int dockSlotCount;

  /// ID of the active sync provider (matches [ISyncProvider.providerId]).
  final String activeSyncProvider;

  /// Whether to automatically check and prompt for new app versions on startup.
  final bool autoUpdateApp;

  /// Whether to automatically check and prompt for system/emulator config updates on startup.
  final bool autoUpdateSystems;

  /// Preferred grid column density for the systems grid (see [GridSizes]).
  final String systemGridColumns;

  /// Preferred grid column density for the Discovery board (see
  /// [GridSizes]). Discovery uses the same scale as the systems grid.
  final String discoveryGridColumns;

  /// Discovery layout: `'grid'` or `'carousel'`.
  final String discoveryViewMode;

  /// Preferred grid column density for the Android apps board (see
  /// [GridSizes]).
  final String androidGridColumns;

  /// Preferred grid column density for the games grid (see [GridSizes]).
  final String gameGridColumns;

  /// Preferred text and row size for the game list ('S', 'M', 'L', 'XL').
  final String gameListSize;

  /// Preferred card style for the game carousel ('fanart' or 'box').
  final String gameCarouselCardStyle;

  /// Absolute path to the user's ES-DE application folder (the one containing
  /// `gamelists/` and `downloaded_media/`), or empty if not configured. Used
  /// by the ES-DE import and read-time fallback artwork resolution.
  final String esdeFolderPath;

  /// Whether library tiles show the RetroAchievements achievement count.
  ///
  /// Off by default: the badge only appears on ROMs matched to a
  /// RetroAchievements game, so before the match tool has run it would be
  /// missing from nearly every tile and read as a broken feature rather than an
  /// empty one.
  final bool showAchievementsBadge;

  /// Whether the game views draw the cloud-save status mark.
  ///
  /// On by default: the mark already hides itself for everyone it has nothing
  /// to say to — sync off for the system, signed out, no ScreenScraper id — so
  /// the only people who see it are the ones it reports on, and defaulting it
  /// off would hide a live readout from exactly them. This is for the user who
  /// syncs and still wants the row clean.
  final bool showCloudSyncIcon;

  /// Whether the startup folder scan is followed by a RetroAchievements match
  /// pass over whatever it just added.
  ///
  /// Off by default: on a library that has never been matched the first run is
  /// a long one, and that is not a cost to impose on a user who has not asked
  /// for it.
  final bool raMatchOnStartup;

  /// The remembered Settings > General "Show Subfolders" master choice.
  ///
  /// Not what the game list reads — flipping the switch stamps every system's
  /// own subfolder setting, and the per-system toggle stays free to differ
  /// afterwards. This is the value the switch shows, and the one a system added
  /// by a later systems update inherits.
  final bool subfolderViewAll;

  /// Whether system cards hide their logo strip and render as a square.
  ///
  /// Some System Art backgrounds already include the console logo, so the
  /// card's own logo would appear twice. When enabled, the card drops the logo
  /// footer and becomes a 1:1 tile.
  final bool hideSystemLogos;

  /// Whether the app trades visual effects for speed on modest hardware.
  ///
  /// This is a render-time override, not a change to the user's saved visual
  /// preferences: turning it off restores their theme, glass, animation and
  /// image-quality choices untouched.
  final bool performanceMode;

  /// Gaussian blur sigma of the frosted-glass chrome (NeoGlass), clamped to
  /// 0–2. `0` (the default) disables the blur entirely (flat translucent
  /// panel, cheapest). Higher values are only smooth on a powerful GPU.
  final int neoglassBlur;

  /// Transparency of the frosted-glass chrome on a 0–30 scale, stepped by 10
  /// (0, 10, 20, 30): `0` means no transparency (the tint is fully opaque),
  /// `30` means the maximum transparency — a 50% see-through tint. The scale
  /// deliberately never reaches full transparency, so the glass always stays
  /// readable against the backdrop.
  final int neoglassTransparency;

  /// Width of the frosted-glass specular rim stroke. Controls the size of the
  /// glass border.
  final double neoglassBorderWidth;

  /// Number of ROM transfers a RomM bulk sync may run at once.
  final int rommDownloadConcurrency;

  /// How round corners are drawn in every theme: 0 square, then
  /// extra small, small, medium (the default), large and extra large.
  final int cornerRadius;

  const ConfigModel({
    this.romFolders = const [],
    this.detectedSystems = const [],
    this.lastScan,
    this.emulators = const {},
    this.gameViewMode = 'list',
    this.systemViewMode = 'grid',
    this.showGameInfo = false,
    this.isFullscreen = true,
    this.bartopExitPoweroff = false,
    this.scanOnStartup = true,
    this.ignoreHiddenFiles = true,
    this.ignoreArticlesInGameSort = false,
    this.videoPreviewDelay = 2,
    this.setupCompleted = false,
    this.hideBottomScreen = false,
    this.swapScreens = false,
    this.videoSound = false,
    this.sfxEnabled = true,
    this.sfxVolume = 0.75,
    this.customSfx = const {},
    this.use12HourClock = false,
    this.systemSortBy = 'alphabetical',
    this.systemSortOrder = 'asc',
    this.collectionSortBy = 'name',
    this.collectionSortOrder = 'asc',
    this.appLanguage = 'es',
    this.hideRecentCard = false,
    this.recentCardSize = RecentCardSizes.twoByOne,
    this.gameDetailsTab = 'wheel',
    this.hideTabSync = false,
    this.hideTabAchievements = false,
    this.hideTabScraper = false,
    this.hideTabRomm = false,
    this.hideSearchCard = true,
    this.hideTabDiscovery = false,
    this.activeSyncProvider = 'neosync',
    this.autoUpdateApp = true,
    this.autoUpdateSystems = true,
    this.systemGridColumns = 'M',
    this.discoveryGridColumns = 'M',
    this.discoveryViewMode = 'grid',
    this.androidGridColumns = 'M',
    this.gameGridColumns = 'M',
    this.gameListSize = 'S',
    this.gameCarouselCardStyle = 'fanart',
    this.nowPlayingDimDelay = 3,
    this.nowPlayingDimLevel = 100,
    this.fanartDimLevel = 25,
    this.dockApps = const ['', '', '', '', ''],
    this.dockEnabled = true,
    this.secondaryHideSystemLogo = true,
    this.dockSlotCount = 3,
    this.esdeFolderPath = '',
    this.showAchievementsBadge = false,
    this.showCloudSyncIcon = true,
    this.raMatchOnStartup = false,
    this.subfolderViewAll = false,
    this.hideSystemLogos = false,
    this.performanceMode = false,
    this.neoglassBlur = 0,
    this.neoglassTransparency = 10,
    this.neoglassBorderWidth = 2,
    this.rommDownloadConcurrency = RommDownloadConcurrency.defaultValue,
    this.cornerRadius = 3,
  });

  /// Convenience getter that returns the primary ROM folder, if any are configured.
  String? get romFolder => romFolders.isNotEmpty ? romFolders.first : null;

  /// Creates a [ConfigModel] from a JSON-compatible map.
  factory ConfigModel.fromJson(Map<String, dynamic> json) {
    final Map<String, dynamic> emulatorsJson;
    if (json['emulators'] is Map) {
      emulatorsJson = Map<String, dynamic>.from(json['emulators']);
    } else {
      emulatorsJson = {};
    }

    final emulators = <String, EmulatorModel>{};

    for (final entry in emulatorsJson.entries) {
      if (entry.value is Map) {
        emulators[entry.key.toString()] = EmulatorModel.fromJson(
          entry.key.toString(),
          Map<String, dynamic>.from(entry.value),
        );
      }
    }

    return ConfigModel(
      romFolders:
          (json['romFolders'] as List?)?.map((e) => e.toString()).toList() ??
          [],
      detectedSystems:
          (json['detectedSystems'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          [],
      lastScan: json['lastScan'] != null
          ? DateTime.tryParse(json['lastScan'].toString())
          : null,
      emulators: emulators,
      gameViewMode: (json['gameViewMode'] ?? 'list').toString(),
      systemViewMode: (json['systemViewMode'] ?? 'grid').toString(),
      showGameInfo:
          (json['showGameInfo'] ?? false).toString().toLowerCase() == 'true',
      isFullscreen:
          (json['isFullscreen'] ?? true).toString().toLowerCase() == 'true',
      bartopExitPoweroff:
          (json['bartopExitPoweroff'] ?? false).toString().toLowerCase() ==
          'true',
      scanOnStartup:
          (json['scanOnStartup'] ?? true).toString().toLowerCase() == 'true',
      ignoreHiddenFiles:
          ((json['ignoreHiddenFiles'] ?? json['ignore_hidden_files'] ?? 1)
                  .toString() ==
              '1') ||
          (json['ignoreHiddenFiles'] ?? true).toString().toLowerCase() ==
              'true',
      setupCompleted:
          (json['setupCompleted'] ?? false).toString().toLowerCase() ==
              'true' ||
          (json['setup_completed'] ?? false).toString().toLowerCase() == 'true',
      hideBottomScreen:
          (json['hideBottomScreen'] ?? false).toString().toLowerCase() ==
          'true',
      swapScreens:
          (json['swapScreens'] ?? false).toString().toLowerCase() == 'true' ||
          (json['swap_screens'] ?? 0).toString() == '1',
      videoSound:
          (json['videoSound'] ?? false).toString().toLowerCase() == 'true' ||
          (json['video_sound'] ?? 0).toString() == '1' ||
          (json['video_sound'] ?? 'off').toString() == 'on',
      customSfx: CustomSfx.decode(json['customSfx'] ?? json['custom_sfx']),
      sfxEnabled:
          (json['sfxEnabled'] ?? true).toString().toLowerCase() == 'true' ||
          (json['sfx_enabled'] ?? 1).toString() == '1',
      sfxVolume:
          (double.tryParse(
                    (json['sfxVolume'] ?? json['sfx_volume'] ?? 0.75)
                        .toString(),
                  ) ??
                  0.75)
              .clamp(0.0, 0.75)
              .toDouble(),
      use12HourClock:
          (json['use12HourClock'] ?? json['use_12_hour_clock'] ?? 0)
                  .toString() ==
              '1' ||
          (json['use12HourClock'] ?? false).toString().toLowerCase() == 'true',
      systemSortBy:
          (json['systemSortBy'] ?? json['system_sort_by'] ?? 'alphabetical')
              .toString(),
      systemSortOrder:
          (json['systemSortOrder'] ?? json['system_sort_order'] ?? 'asc')
              .toString(),
      ignoreArticlesInGameSort: [true, 1, '1', 'true'].contains(
        json['ignoreArticlesInGameSort'] ??
            json['ignore_articles_in_game_sort'],
      ),
      videoPreviewDelay: _parseVideoPreviewDelay(json),
      collectionSortBy:
          (json['collectionSortBy'] ?? json['collection_sort_by'] ?? 'name')
              .toString(),
      collectionSortOrder:
          (json['collectionSortOrder'] ??
                  json['collection_sort_order'] ??
                  'asc')
              .toString(),
      appLanguage: (json['appLanguage'] ?? json['app_language'] ?? 'en')
          .toString(),
      hideRecentCard:
          (json['hideRecentCard'] ?? json['hide_recent_card'] ?? 0)
                  .toString() ==
              '1' ||
          (json['hideRecentCard'] ?? false).toString().toLowerCase() == 'true',
      recentCardSize:
          (json['recentCardSize'] ??
                  json['recent_card_size'] ??
                  RecentCardSizes.twoByOne)
              .toString(),
      gameDetailsTab:
          (json['gameDetailsTab'] ?? json['game_details_tab'] ?? 'wheel')
              .toString(),
      // Absent key => false => tab visible. Keeps a config written by an older
      // build (or restored from cloud sync) from hiding tabs it never knew about.
      hideTabSync:
          (json['hideTabSync'] ?? json['hide_tab_sync'] ?? 0).toString() ==
              '1' ||
          (json['hideTabSync'] ?? false).toString().toLowerCase() == 'true',
      hideTabAchievements:
          (json['hideTabAchievements'] ?? json['hide_tab_achievements'] ?? 0)
                  .toString() ==
              '1' ||
          (json['hideTabAchievements'] ?? false).toString().toLowerCase() ==
              'true',
      hideTabScraper:
          (json['hideTabScraper'] ?? json['hide_tab_scraper'] ?? 0)
                  .toString() ==
              '1' ||
          (json['hideTabScraper'] ?? false).toString().toLowerCase() == 'true',
      hideTabRomm:
          (json['hideTabRomm'] ?? json['hide_tab_romm'] ?? 0).toString() ==
              '1' ||
          (json['hideTabRomm'] ?? false).toString().toLowerCase() == 'true',
      hideSearchCard:
          (json['hideSearchCard'] ?? json['hide_search_card'] ?? 1)
                  .toString() ==
              '1' ||
          (json['hideSearchCard'] ?? false).toString().toLowerCase() == 'true',
      hideTabDiscovery:
          (json['hideTabDiscovery'] ?? json['hide_tab_discovery'] ?? 0)
                  .toString() ==
              '1' ||
          (json['hideTabDiscovery'] ?? false).toString().toLowerCase() ==
              'true',
      activeSyncProvider:
          (json['activeSyncProvider'] ??
                  json['active_sync_provider'] ??
                  'neosync')
              .toString(),
      autoUpdateApp:
          (json['autoUpdateApp'] ?? json['auto_update_app'] ?? 1).toString() ==
              '1' ||
          (json['autoUpdateApp'] ?? true).toString().toLowerCase() == 'true',
      autoUpdateSystems:
          (json['autoUpdateSystems'] ?? json['auto_update_systems'] ?? 1)
                  .toString() ==
              '1' ||
          (json['autoUpdateSystems'] ?? true).toString().toLowerCase() ==
              'true',
      systemGridColumns:
          (json['systemGridColumns'] ?? json['system_grid_columns'] ?? 'M')
              .toString(),
      discoveryGridColumns: normalizeGridColumns(
        json['discoveryGridColumns'] ?? json['discovery_grid_columns'],
      ),
      discoveryViewMode:
          (json['discoveryViewMode'] ?? json['discovery_view_mode'] ?? 'grid')
                  .toString() ==
              'carousel'
          ? 'carousel'
          : 'grid',
      androidGridColumns: normalizeGridColumns(
        json['androidGridColumns'] ?? json['android_grid_columns'],
      ),
      gameGridColumns:
          (json['gameGridColumns'] ?? json['game_grid_columns'] ?? 'M')
              .toString(),
      gameListSize: _normalizeGameListSize(
        (json['gameListSize'] ?? json['game_list_size'] ?? 'S').toString(),
      ),
      gameCarouselCardStyle:
          (json['gameCarouselCardStyle'] ??
                  json['game_carousel_card_style'] ??
                  'fanart')
              .toString(),
      nowPlayingDimDelay:
          int.tryParse(
            (json['nowPlayingDimDelay'] ?? json['now_playing_dim_delay'] ?? 3)
                .toString(),
          ) ??
          3,
      nowPlayingDimLevel:
          int.tryParse(
            (json['nowPlayingDimLevel'] ?? json['now_playing_dim_level'] ?? 100)
                .toString(),
          ) ??
          100,
      fanartDimLevel:
          int.tryParse(
            (json['fanartDimLevel'] ?? json['fanart_dim_level'] ?? 25)
                .toString(),
          ) ??
          25,
      dockApps: normalizeDock(json['dockApps'] ?? json['dock_apps']),
      dockEnabled:
          (json['dockEnabled'] ?? true).toString().toLowerCase() == 'true' ||
          (json['dock_enabled'] ?? 1).toString() == '1',
      // Absent => 1 => logo hidden (the default).
      secondaryHideSystemLogo:
          (json['secondaryHideSystemLogo'] ??
                      json['secondary_hide_system_logo'] ??
                      1)
                  .toString() ==
              '1' ||
          (json['secondaryHideSystemLogo'] ?? true).toString().toLowerCase() ==
              'true',
      dockSlotCount:
          (int.tryParse(
                    (json['dockSlotCount'] ?? json['dock_slot_count'] ?? 3)
                        .toString(),
                  ) ??
                  3)
              .clamp(dockMinSlotCount, dockMaxSlotCount),
      esdeFolderPath: (json['esdeFolderPath'] ?? json['esde_folder_path'] ?? '')
          .toString(),
      // Absent key => 0 => off, which is also the column default: a config
      // written before the badge existed leaves the feature opt-in.
      showAchievementsBadge:
          (json['showAchievementsBadge'] ??
                      json['show_achievements_badge'] ??
                      0)
                  .toString() ==
              '1' ||
          (json['showAchievementsBadge'] ?? false).toString().toLowerCase() ==
              'true',
      // Absent key => 1 => on, matching the column default: the mark predates
      // this setting, so a config written before it must keep showing it.
      showCloudSyncIcon:
          (json['showCloudSyncIcon'] ?? json['show_cloud_sync_icon'] ?? 1)
                  .toString() ==
              '1' ||
          (json['showCloudSyncIcon'] ?? false).toString().toLowerCase() ==
              'true',
      // Same reasoning: absent => 0 => off, matching the column default.
      raMatchOnStartup:
          (json['raMatchOnStartup'] ?? json['ra_match_on_startup'] ?? 0)
                  .toString() ==
              '1' ||
          (json['raMatchOnStartup'] ?? false).toString().toLowerCase() ==
              'true',
      // Same reasoning: absent => 0 => off, matching the column default.
      subfolderViewAll:
          (json['subfolderViewAll'] ?? json['subfolder_view_all'] ?? 0)
                  .toString() ==
              '1' ||
          (json['subfolderViewAll'] ?? false).toString().toLowerCase() ==
              'true',
      // Absent => 0 => logos shown (the default).
      hideSystemLogos:
          (json['hideSystemLogos'] ?? json['hide_system_logos'] ?? 0)
                  .toString() ==
              '1' ||
          (json['hideSystemLogos'] ?? false).toString().toLowerCase() == 'true',
      // Absent => 0 => off: upgrades keep the existing visual behaviour.
      performanceMode: _parseBool(
        json['performanceMode'] ?? json['performance_mode'],
      ),
      // Absent => 0 => blur off (the default). The frosted blur is only smooth
      // on a powerful GPU, so it starts disabled.
      neoglassBlur:
          (int.tryParse(
                    (json['neoglassBlur'] ?? json['neoglass_blur'] ?? 0)
                        .toString(),
                  ) ??
                  0)
              .clamp(0, 2),
      // Absent => 10 => the default transparency. Accepts the pre-release
      // `neoglassOpacity` (0.0–1.0) as a fallback, converting it to the 0–30
      // scale so a config written by an earlier build is not reset.
      neoglassTransparency: _parseNeoglassTransparency(json),
      // Absent => 2 => the feature's default rim stroke width.
      neoglassBorderWidth:
          (double.tryParse(
                    (json['neoglassBorderWidth'] ??
                            json['neoglass_border_width'] ??
                            2)
                        .toString(),
                  ) ??
                  2)
              .clamp(0.0, 2.0),
      rommDownloadConcurrency: RommDownloadConcurrency.normalize(
        int.tryParse(
              (json['rommDownloadConcurrency'] ??
                      json['romm_download_concurrency'] ??
                      RommDownloadConcurrency.defaultValue)
                  .toString(),
            ) ??
            RommDownloadConcurrency.defaultValue,
      ),
      cornerRadius:
          (int.tryParse(
                    (json['cornerRadius'] ?? json['corner_radius'] ?? 3)
                        .toString(),
                  ) ??
                  3)
              .clamp(0, 5),
    );
  }

  /// Parses the NeoGlass transparency (0–30) from a config map, falling back to
  /// the pre-release `neoglassOpacity` (0.0–1.0) when only that key is present.
  ///
  /// The 0–30 scale caps the tint at 50% transparency (30 = 50% see-through),
  /// so the legacy opacity maps onto it with `(1 - opacity) * 60`.
  static int _parseNeoglassTransparency(Map<String, dynamic> json) {
    final raw = json['neoglassTransparency'] ?? json['neoglass_transparency'];
    if (raw != null) {
      return (int.tryParse(raw.toString()) ?? 10).clamp(0, 30);
    }
    final legacy = json['neoglassOpacity'] ?? json['neoglass_opacity'];
    if (legacy != null) {
      final opacity = double.tryParse(legacy.toString());
      if (opacity != null) {
        return ((1.0 - opacity) * 60).round().clamp(0, 30);
      }
    }
    return 10;
  }

  /// Converts the configuration model into a JSON-compatible map.
  Map<String, dynamic> toJson() {
    final emulatorsJson = <String, dynamic>{};
    for (final entry in emulators.entries) {
      emulatorsJson[entry.key] = entry.value.toJson();
    }

    return {
      'romFolders': romFolders,
      'detectedSystems': detectedSystems,
      if (lastScan != null) 'lastScan': lastScan!.toIso8601String(),
      'emulators': emulatorsJson,
      'gameViewMode': gameViewMode,
      'systemViewMode': systemViewMode,
      'showGameInfo': showGameInfo,
      'isFullscreen': isFullscreen,
      'bartopExitPoweroff': bartopExitPoweroff,
      'scanOnStartup': scanOnStartup,
      'ignoreHiddenFiles': ignoreHiddenFiles,
      'ignoreArticlesInGameSort': ignoreArticlesInGameSort,
      'videoPreviewDelay': videoPreviewDelay,
      'videoPreviews': videoPreviewDelay >= 0,
      'setupCompleted': setupCompleted,
      'hideBottomScreen': hideBottomScreen,
      'swapScreens': swapScreens,
      'videoSound': videoSound,
      'sfxEnabled': sfxEnabled,
      'sfxVolume': sfxVolume,
      'customSfx': jsonDecode(CustomSfx.encode(customSfx)),
      'use12HourClock': use12HourClock,
      'systemSortBy': systemSortBy,
      'systemSortOrder': systemSortOrder,
      'collectionSortBy': collectionSortBy,
      'collectionSortOrder': collectionSortOrder,
      'appLanguage': appLanguage,
      'hideRecentCard': hideRecentCard,
      'recentCardSize': recentCardSize,
      'gameDetailsTab': gameDetailsTab,
      'hideTabSync': hideTabSync,
      'hideTabAchievements': hideTabAchievements,
      'hideTabScraper': hideTabScraper,
      'hideTabRomm': hideTabRomm,
      'hideSearchCard': hideSearchCard,
      'hideTabDiscovery': hideTabDiscovery,
      'activeSyncProvider': activeSyncProvider,
      'autoUpdateApp': autoUpdateApp,
      'autoUpdateSystems': autoUpdateSystems,
      'systemGridColumns': systemGridColumns,
      'discoveryGridColumns': discoveryGridColumns,
      'discoveryViewMode': discoveryViewMode,
      'androidGridColumns': androidGridColumns,
      'gameGridColumns': gameGridColumns,
      'gameListSize': gameListSize,
      'gameCarouselCardStyle': gameCarouselCardStyle,
      'nowPlayingDimDelay': nowPlayingDimDelay,
      'nowPlayingDimLevel': nowPlayingDimLevel,
      'fanartDimLevel': fanartDimLevel,
      'dockApps': dockApps,
      'dockEnabled': dockEnabled,
      'secondaryHideSystemLogo': secondaryHideSystemLogo,
      'dockSlotCount': dockSlotCount,
      'esdeFolderPath': esdeFolderPath,
      'showAchievementsBadge': showAchievementsBadge,
      'showCloudSyncIcon': showCloudSyncIcon,
      'raMatchOnStartup': raMatchOnStartup,
      'subfolderViewAll': subfolderViewAll,
      'hideSystemLogos': hideSystemLogos,
      'performanceMode': performanceMode,
      'neoglassBlur': neoglassBlur,
      'neoglassTransparency': neoglassTransparency,
      'neoglassBorderWidth': neoglassBorderWidth,
      'rommDownloadConcurrency': rommDownloadConcurrency,
      'cornerRadius': cornerRadius,
    };
  }

  /// Returns a new [ConfigModel] with updated fields.
  ConfigModel copyWith({
    List<String>? romFolders,
    List<String>? detectedSystems,
    DateTime? lastScan,
    Map<String, EmulatorModel>? emulators,
    String? gameViewMode,
    String? systemViewMode,
    bool? showGameInfo,
    bool? isFullscreen,
    bool? bartopExitPoweroff,
    bool? scanOnStartup,
    bool? ignoreHiddenFiles,
    bool? ignoreArticlesInGameSort,
    int? videoPreviewDelay,
    bool? setupCompleted,
    bool? hideBottomScreen,
    bool? swapScreens,
    bool? videoSound,
    bool? sfxEnabled,
    double? sfxVolume,
    Map<SfxAction, CustomSfx>? customSfx,
    bool? use12HourClock,
    String? systemSortBy,
    String? systemSortOrder,
    String? collectionSortBy,
    String? collectionSortOrder,
    String? appLanguage,
    bool? hideRecentCard,
    String? recentCardSize,
    String? gameDetailsTab,
    bool? hideTabSync,
    bool? hideTabAchievements,
    bool? hideTabScraper,
    bool? hideTabRomm,
    bool? hideSearchCard,
    bool? hideTabDiscovery,
    String? activeSyncProvider,
    bool? autoUpdateApp,
    bool? autoUpdateSystems,
    String? systemGridColumns,
    String? discoveryGridColumns,
    String? discoveryViewMode,
    String? androidGridColumns,
    String? gameGridColumns,
    String? gameListSize,
    String? gameCarouselCardStyle,
    int? nowPlayingDimDelay,
    int? nowPlayingDimLevel,
    int? fanartDimLevel,
    List<String>? dockApps,
    bool? dockEnabled,
    bool? secondaryHideSystemLogo,
    int? dockSlotCount,
    String? esdeFolderPath,
    bool? showAchievementsBadge,
    bool? showCloudSyncIcon,
    bool? raMatchOnStartup,
    bool? subfolderViewAll,
    bool? hideSystemLogos,
    bool? performanceMode,
    int? neoglassBlur,
    int? neoglassTransparency,
    double? neoglassBorderWidth,
    int? rommDownloadConcurrency,
    int? cornerRadius,
  }) {
    return ConfigModel(
      romFolders: romFolders ?? this.romFolders,
      detectedSystems: detectedSystems ?? this.detectedSystems,
      lastScan: lastScan ?? this.lastScan,
      emulators: emulators ?? this.emulators,
      gameViewMode: gameViewMode ?? this.gameViewMode,
      systemViewMode: systemViewMode ?? this.systemViewMode,
      showGameInfo: showGameInfo ?? this.showGameInfo,
      isFullscreen: isFullscreen ?? this.isFullscreen,
      bartopExitPoweroff: bartopExitPoweroff ?? this.bartopExitPoweroff,
      scanOnStartup: scanOnStartup ?? this.scanOnStartup,
      ignoreHiddenFiles: ignoreHiddenFiles ?? this.ignoreHiddenFiles,
      ignoreArticlesInGameSort:
          ignoreArticlesInGameSort ?? this.ignoreArticlesInGameSort,
      videoPreviewDelay: videoPreviewDelay ?? this.videoPreviewDelay,
      setupCompleted: setupCompleted ?? this.setupCompleted,
      hideBottomScreen: hideBottomScreen ?? this.hideBottomScreen,
      swapScreens: swapScreens ?? this.swapScreens,
      videoSound: videoSound ?? this.videoSound,
      sfxEnabled: sfxEnabled ?? this.sfxEnabled,
      sfxVolume: sfxVolume ?? this.sfxVolume,
      customSfx: customSfx ?? this.customSfx,
      use12HourClock: use12HourClock ?? this.use12HourClock,
      systemSortBy: systemSortBy ?? this.systemSortBy,
      systemSortOrder: systemSortOrder ?? this.systemSortOrder,
      collectionSortBy: collectionSortBy ?? this.collectionSortBy,
      collectionSortOrder: collectionSortOrder ?? this.collectionSortOrder,
      appLanguage: appLanguage ?? this.appLanguage,
      hideRecentCard: hideRecentCard ?? this.hideRecentCard,
      recentCardSize: recentCardSize ?? this.recentCardSize,
      gameDetailsTab: gameDetailsTab ?? this.gameDetailsTab,
      hideTabSync: hideTabSync ?? this.hideTabSync,
      hideTabAchievements: hideTabAchievements ?? this.hideTabAchievements,
      hideTabScraper: hideTabScraper ?? this.hideTabScraper,
      hideTabRomm: hideTabRomm ?? this.hideTabRomm,
      hideSearchCard: hideSearchCard ?? this.hideSearchCard,
      hideTabDiscovery: hideTabDiscovery ?? this.hideTabDiscovery,
      activeSyncProvider: activeSyncProvider ?? this.activeSyncProvider,
      autoUpdateApp: autoUpdateApp ?? this.autoUpdateApp,
      autoUpdateSystems: autoUpdateSystems ?? this.autoUpdateSystems,
      systemGridColumns: systemGridColumns ?? this.systemGridColumns,
      discoveryGridColumns: discoveryGridColumns ?? this.discoveryGridColumns,
      discoveryViewMode: discoveryViewMode ?? this.discoveryViewMode,
      androidGridColumns: androidGridColumns ?? this.androidGridColumns,
      gameGridColumns: gameGridColumns ?? this.gameGridColumns,
      gameListSize: gameListSize ?? this.gameListSize,
      gameCarouselCardStyle:
          gameCarouselCardStyle ?? this.gameCarouselCardStyle,
      nowPlayingDimDelay: nowPlayingDimDelay ?? this.nowPlayingDimDelay,
      nowPlayingDimLevel: nowPlayingDimLevel ?? this.nowPlayingDimLevel,
      fanartDimLevel: fanartDimLevel ?? this.fanartDimLevel,
      dockApps: dockApps ?? this.dockApps,
      dockEnabled: dockEnabled ?? this.dockEnabled,
      secondaryHideSystemLogo:
          secondaryHideSystemLogo ?? this.secondaryHideSystemLogo,
      dockSlotCount: dockSlotCount ?? this.dockSlotCount,
      esdeFolderPath: esdeFolderPath ?? this.esdeFolderPath,
      showAchievementsBadge:
          showAchievementsBadge ?? this.showAchievementsBadge,
      showCloudSyncIcon: showCloudSyncIcon ?? this.showCloudSyncIcon,
      raMatchOnStartup: raMatchOnStartup ?? this.raMatchOnStartup,
      subfolderViewAll: subfolderViewAll ?? this.subfolderViewAll,
      hideSystemLogos: hideSystemLogos ?? this.hideSystemLogos,
      performanceMode: performanceMode ?? this.performanceMode,
      neoglassBlur: neoglassBlur ?? this.neoglassBlur,
      neoglassTransparency: neoglassTransparency ?? this.neoglassTransparency,
      neoglassBorderWidth: neoglassBorderWidth ?? this.neoglassBorderWidth,
      rommDownloadConcurrency:
          rommDownloadConcurrency ?? this.rommDownloadConcurrency,
      cornerRadius: cornerRadius ?? this.cornerRadius,
    );
  }

  /// Static instance representing a default, empty configuration.
  static const empty = ConfigModel();

  @override
  String toString() {
    return 'ConfigModel(romFolders: ${romFolders.length}, detectedSystems: ${detectedSystems.length}, emulators: ${emulators.length}, showGameInfo: $showGameInfo, isFullscreen: $isFullscreen, bartopExitPoweroff: $bartopExitPoweroff, scanOnStartup: $scanOnStartup, ignoreHiddenFiles: $ignoreHiddenFiles, setupCompleted: $setupCompleted, hideBottomScreen: $hideBottomScreen, videoSound: $videoSound)';
  }
}
