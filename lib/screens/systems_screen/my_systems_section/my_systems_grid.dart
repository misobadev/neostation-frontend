import 'dart:io';
import 'dart:async';

import 'package:flutter/gestures.dart'
    show PointerPanZoomStartEvent, PointerPanZoomUpdateEvent;
import 'package:flutter/material.dart';
import 'package:neostation/constants/recent_card_sizes.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:neostation/responsive.dart';
import 'package:neostation/constants/system_folder_names.dart';
import 'package:neostation/models/my_systems.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/screens/app_screen.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:provider/provider.dart';

import '../../../utils/gamepad_nav.dart';
import '../../../utils/spring_scroller.dart';
import '../../../services/game_service.dart';
import '../../../utils/game_launch_utils.dart';
import 'system_card.dart';
import '../../../providers/sqlite_config_provider.dart';
import '../../../providers/sqlite_database_provider.dart';
import '../../../providers/file_provider.dart';
import '../../../providers/recent_games_cycler.dart';
import '../../game_screen/my_games_list.dart';

import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_staggered_animations/flutter_staggered_animations.dart';

import 'grid_geometry.dart';
import 'widgets/grid_loading_state.dart';
import 'widgets/grid_empty_state.dart';

import 'package:neostation/themes/corner_radii.dart';
import 'package:neostation/widgets/neo_glass.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/widgets/gooey_selector.dart';

import 'widgets/recent_card_cycle.dart';

import 'package:neostation/widgets/spring_selected_card.dart';

import 'my_systems_carousel.dart';

import 'package:neostation/widgets/custom_notification.dart';
import 'package:neostation/widgets/launch_failure_dialog.dart';
import 'package:neostation/widgets/systems_grid_footer.dart';
import 'package:neostation/widgets/system_emulator_settings_dialog.dart';
import 'package:neostation/sync/sync_manager.dart';
import 'package:neostation/providers/theme_provider.dart';

import '../../collections_screen/collections_browser_screen.dart';
import '../../search_screen/search_screen.dart';
import '../../game_screen/android_apps/android_apps_grid.dart';
import 'widgets/system_options_dialog.dart';

import 'package:neostation/services/logger_service.dart';
import 'package:neostation/models/secondary_display_state.dart';
import 'package:neostation/providers/neo_assets_provider.dart';
import 'package:neostation/providers/system_background_provider.dart';
import 'package:neostation/providers/retro_achievements_provider.dart';
import 'package:neostation/services/secondary_achievements_controller.dart';

import 'system_list_builder.dart';
import '../../../utils/user_data_move_guard.dart';

import 'package:neostation/utils/grid_sizes.dart';

part 'my_systems_grid/gamepad_grid_nav.dart';
part 'my_systems_grid/theme_background.dart';
part 'my_systems_grid/pull_to_refresh.dart';

/// Navigation-layer id the systems screen's own grid registers under.
///
/// A default, not a constant every caller shares: see
/// [SystemCardGridView.navLayerId].
const String kSystemsGridNavLayerId = 'my_systems_list';

/// Primary widget for the 'My Systems' view, supporting both Grid and Carousel layouts.
///
/// Orchestrates the selection and navigation of gaming systems, including handling
/// of 'Recent Games', 'Android Apps', and logical collections like 'All Games'.
class MySystems extends StatelessWidget {
  const MySystems({super.key, this.selectedIndex = 0, this.onCardTapped});

  static final _log = LoggerService.instance;

  /// Static lock to prevent race conditions during heavy navigation transitions.
  static bool isNavigating = false;

  /// Guards the Options panel against a second Start press landing before the
  /// dialog's own navigation layer is registered.
  ///
  /// Without it a quick double Start opened two stacked dialogs; closing the
  /// top one exposed the other for a frame and could leave the screen black.
  static bool _optionsDialogOpen = false;

  /// Notifier to hide the systems grid while a game launch dialog is active.
  static final gridLaunchNotifier = ValueNotifier<bool>(false);

  /// Currently selected system index in the active layout (Grid or Carousel).
  final int selectedIndex;

  /// Callback for system selection via pointer interaction.
  final Function(int index)? onCardTapped;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false, // Maintain application flow by preventing raw hardware back navigation.
      child: Consumer2<SqliteConfigProvider, SqliteDatabaseProvider>(
        builder: (context, configProvider, dbProvider, child) {
          // The recent card's game comes from the shared cycler, so this host
          // (and the footer it builds) repaints whenever the card moves on.
          final cycler = context.watch<RecentGamesCycler?>();

          // PHASE 1: Blocking Initialization.
          // If a high-priority system scan is active (e.g., first run), show a blocking status.
          if (configProvider.isGlobalScanning) {
            return const GridLoadingState();
          }

          // PHASE 2: Empty Library State.
          if (!configProvider.hasDetectedSystems) {
            return GridEmptyState(configProvider: configProvider);
          }

          // PHASE 3: Content Presentation.
          // Dynamically toggle between Carousel and Grid layouts based on user preference.
          final Widget systemsWidget;
          if (configProvider.config.systemViewMode == 'carousel') {
            final allSystems = _buildAllSystems(context, configProvider);
            final currentSystem = selectedIndex < allSystems.length
                ? allSystems[selectedIndex]
                : allSystems[0];
            cycler?.setFocused(currentSystem.isGame);

            systemsWidget = Column(
              children: [
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(top: 56.r),
                    child: MySystemsCarousel(
                      selectedIndex: selectedIndex,
                      onCardTapped: onCardTapped,
                      onLeftTrigger: () =>
                          _cycleRecent(cycler, currentSystem, -1),
                      onRightTrigger: () =>
                          _cycleRecent(cycler, currentSystem, 1),
                      hideSystemLogos: configProvider.config.hideSystemLogos,
                      hideNameBar: configProvider.config.hideCarouselNameBar,
                      bindYButton: false,
                      onOptions: (index) {
                        final selected = index >= 0 && index < allSystems.length
                            ? allSystems[index]
                            : currentSystem;
                        _openSystemOptions(context, selected, configProvider);
                      },
                      onYPressed: () => _openSystemOptions(
                        context,
                        currentSystem,
                        configProvider,
                      ),
                      // Search on West, and on the button reported as X: on
                      // the AYN controller West is the button printed Y, and
                      // the header shows X for Search.
                      onWestPressed: () => _openSearch(context),
                      onXPressed: () => _openSearch(context),
                    ),
                  ),
                ),
                SystemsGridFooter(
                  system: currentSystem,
                  onEnter: () {
                    SfxService().playEnterSound();
                    _navigateToSystem(context, currentSystem, configProvider);
                  },
                  onOptions: () => _openSystemOptions(
                    context,
                    currentSystem,
                    configProvider,
                  ),
                ),
              ],
            );
          } else {
            systemsWidget = _buildSystemsGrid(context, configProvider);
          }

          // No scan progress of its own here: a scan puts the library back
          // behind the centred NeoStation splash (see SystemContent), which
          // already shows the progress. A second panel up here only flashed
          // over the header while the splash faded in.
          return systemsWidget;
        },
      ),
    );
  }

  /// Aggregates all logical systems (recent games + detected systems) into a unified list.
  List<SystemInfo> _buildAllSystems(
    BuildContext context,
    SqliteConfigProvider configProvider,
  ) {
    final fileProvider = Provider.of<FileProvider>(context, listen: false);
    final dbProvider = Provider.of<SqliteDatabaseProvider>(context);
    return buildSystemsList(
      context: context,
      configProvider: configProvider,
      dbProvider: dbProvider,
      fileProvider: fileProvider,
    );
  }

  /// Builds the high-density grid layout for system selection.
  Widget _buildSystemsGrid(
    BuildContext context,
    SqliteConfigProvider configProvider,
  ) {
    final allSystems = _buildAllSystems(context, configProvider);

    // Bound check the selected index for safety.
    final currentSystem = selectedIndex < allSystems.length
        ? allSystems[selectedIndex]
        : allSystems[0];
    final cycler = Provider.of<RecentGamesCycler?>(context, listen: false);
    cycler?.setFocused(currentSystem.isGame);

    return Column(
      children: [
        Expanded(
          child: Padding(
            // Room for the selected card, which grows past its slot, to
            // stay clear of the screen's edges and the header dock.
            padding: EdgeInsets.only(left: 16.r, right: 16.r, top: 52.r),
            child: SystemCardGridView(
              crossAxisCount: Responsive.getSystemsCrossAxisCountFromSize(
                configProvider.config.systemGridColumns,
              ),
              childAspectRatio: configProvider.config.hideSystemLogos
                  ? 1.0
                  : 0.80,
              recentCardSize: configProvider.config.recentCardSize,
              selectedIndex: selectedIndex,
              onCardTapped: onCardTapped,
              systems: allSystems,
              bindYButton: false,
              onLeftTrigger: () => _cycleRecent(cycler, currentSystem, -1),
              onRightTrigger: () => _cycleRecent(cycler, currentSystem, 1),
              onYPressed: () =>
                  _openSystemOptions(context, currentSystem, configProvider),
              // Search on West, and on the button reported as X (see the
              // carousel above).
              onWestPressed: () => _openSearch(context),
              onXPressed: () => _openSearch(context),
              onEnterPressed: () {
                final current = selectedIndex < allSystems.length
                    ? allSystems[selectedIndex]
                    : allSystems[0];
                _navigateToSystem(context, current, configProvider);
              },
              onEscapePressed: () {
                final current = selectedIndex < allSystems.length
                    ? allSystems[selectedIndex]
                    : allSystems[0];
                _openSystemOptions(context, current, configProvider);
              },
            ),
          ),
        ),
        // Sticky footer displaying active system metadata and secondary actions.
        SystemsGridFooter(
          system: currentSystem,
          onEnter: () {
            SfxService().playEnterSound();
            _navigateToSystem(context, currentSystem, configProvider);
          },
          onOptions: () =>
              _openSystemOptions(context, currentSystem, configProvider),
        ),
      ],
    );
  }

  /// LT/RT: steps the recent card through the last few played games, but only
  /// while it is the focused card. Elsewhere the triggers do nothing, as they
  /// did before the card cycled.
  static void _cycleRecent(
    RecentGamesCycler? cycler,
    SystemInfo current,
    int delta,
  ) {
    if (!current.isGame) return;
    cycler?.step(delta);
  }

  /// Opens the centered Options dialog for [system].
  ///
  /// Start and the footer's Options control both land here, and the touch
  /// long-press uses the same route. The dialog itself owns the library
  /// display and sorting changes; it reports back only the two actions that
  /// need this screen's navigation, Game Settings and Search.
  Future<void> _openSystemOptions(
    BuildContext context,
    SystemInfo system,
    SqliteConfigProvider configProvider,
  ) async {
    if (_optionsDialogOpen) return;
    _optionsDialogOpen = true;

    SfxService().playNavSound();

    SystemOptionsAction? action;
    try {
      action = await showSystemOptionsDialog(context: context, system: system);
    } finally {
      _optionsDialogOpen = false;
    }

    if (action == null || !context.mounted) return;

    switch (action) {
      case SystemOptionsAction.gameSettings:
        _openSystemSettings(context, system, configProvider);
      case SystemOptionsAction.search:
        // A recent-game card is not a system, so it searches everything.
        await _openSearch(
          context,
          systemFolder: system.isGame ? null : system.folderName,
        );
    }
  }

  /// Opens the library search from the Options dialog, or library-wide from
  /// the West face button.
  ///
  /// The same hand-off [_navigateToSystem] makes for the Search card, minus
  /// its secondary-display refresh: that would repaint the second screen for
  /// the Search card while the cursor sits on a different one.
  Future<void> _openSearch(BuildContext context, {String? systemFolder}) async {
    if (MySystems.isNavigating) return;
    MySystems.isNavigating = true;
    try {
      await openSearch(context, systemFolder: systemFolder);
    } finally {
      MySystems.isNavigating = false;
    }
  }

  /// Opens the emulator configuration dialog for a specific system.
  ///
  /// A recent-game card carries a game rather than a system, so it resolves
  /// through [SystemInfo.settingsFolderName] — the same hop [_navigateToSystem]
  /// makes to launch it. Without that the card's folder name matches nothing in
  /// `detectedSystems`, the lookup throws, and the catch below turns a real
  /// action into a "not available" notice.
  void _openSystemSettings(
    BuildContext context,
    SystemInfo system,
    SqliteConfigProvider configProvider,
  ) async {
    if (MySystems.isNavigating) return;
    MySystems.isNavigating = true;

    try {
      final String? folderName = system.settingsFolderName;

      final selectedSystem = folderName == 'all'
          ? _createAllGamesSystem(context, configProvider.detectedSystems)
          : configProvider.detectedSystems.firstWhere(
              (s) => s.folderName == folderName,
            );

      await Future.delayed(const Duration(milliseconds: 50));

      if (context.mounted) {
        await showDialog(
          context: context,
          builder: (context) =>
              SystemEmulatorSettingsDialog(system: selectedSystem),
        );
      }

      await Future.delayed(const Duration(milliseconds: 100));
    } catch (e) {
      if (context.mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.systemSettingsNotAvailable.getString(context),
          type: NotificationType.info,
        );
      }
    } finally {
      MySystems.isNavigating = false;
    }
  }

  /// Orchestrates navigation to a system games list or direct game launch.
  void _navigateToSystem(
    BuildContext context,
    SystemInfo systemInfo,
    SqliteConfigProvider configProvider,
  ) async {
    if (MySystems.isNavigating) return;
    MySystems.isNavigating = true;

    // SCENARIO A: Direct Game Launch (from Recent Games card).
    if (systemInfo.isGame && systemInfo.gameModel != null) {
      final gameSystemModel = configProvider.detectedSystems
          .cast<SystemModel?>()
          .firstWhere(
            (sys) => sys?.folderName == systemInfo.gameModel!.systemFolderName,
            orElse: () => null,
          );

      if (gameSystemModel == null) {
        if (context.mounted) {
          AppNotification.showNotification(
            context,
            AppLocale.errorSystemNotFound.getString(context),
            type: NotificationType.error,
          );
        }
        MySystems.isNavigating = false;
        return;
      }

      // Refused during a user-data move: a zipped game unpacks into the user
      // data's temp folder, which the move is copying.
      if (refuseWhileUserDataMoves()) {
        MySystems.isNavigating = false;
        return;
      }

      try {
        GamepadNavigationManager.deactivateAll();
        GamepadNavigationManager.rememberFocusOwner('my_systems_list');
        MySystems.gridLaunchNotifier.value = true;

        final fileProvider = Provider.of<FileProvider>(context, listen: false);
        final syncProvider = context.read<SyncManager>().active!;
        // Read now: this screen may be gone when the game closes.
        final databaseProvider = context.read<SqliteDatabaseProvider>();

        // Free maximum RAM before handing off to the emulator.
        imageCache.clear();
        imageCache.clearLiveImages();
        if (context.mounted) {
          context.read<SystemBackgroundProvider>().clear();
        }

        // Drive the in-game RetroAchievements panel on the secondary display.
        // This launch path lives on the stateless [MySystems] widget, so the
        // controller is scoped to this session: the periodic poll keeps itself
        // alive via the event loop, and the onGameClosed/onLaunchFailed
        // callbacks stop it. The app-lifetime shared state lives on the config
        // provider (the grid/footer have no per-widget instance of their own).
        final achievementsController = SecondaryAchievementsController();
        // ignore: unawaited_futures
        achievementsController.pushForLaunch(
          state: configProvider.secondaryDisplayState,
          provider: context.read<RetroAchievementsProvider>(),
          game: systemInfo.gameModel!,
          systemFolderName: gameSystemModel.primaryFolderName,
          boxartPath: SecondaryAchievementsController.resolveBoxart(
            systemInfo.gameModel!,
            gameSystemModel.primaryFolderName,
            fileProvider,
          ),
        );

        await launchGameWithDialog(
          context: context,
          game: systemInfo.gameModel!,
          system: gameSystemModel,
          fileProvider: fileProvider,
          syncProvider: syncProvider,
          onGameClosed: () {
            // Stop the poll and hide the panel so it fades back to the art.
            achievementsController.stop(hidePanel: true);
            MySystems.gridLaunchNotifier.value = false;
            GamepadNavigationManager.restoreFocusOwner();
            databaseProvider.refresh();
          },
          onLaunchFailed: (ctx, r) async {
            achievementsController.stop(hidePanel: true);
            MySystems.gridLaunchNotifier.value = false;
            if (ctx.mounted) {
              await LaunchFailureDialog.show(
                ctx,
                title: AppLocale.launchGameFailed.getString(ctx),
                intro: AppLocale.unableToLaunch
                    .getString(ctx)
                    .replaceFirst(
                      '{name}',
                      systemInfo.gameModel?.name ?? systemInfo.title ?? '',
                    ),
                message: r.errorMessage?.isNotEmpty == true
                    ? r.errorMessage!
                    : AppLocale.unknownError.getString(ctx),
                details: r.errorDetails,
              );
            }
            GamepadNavigationManager.restoreFocusOwner();
          },
        );
      } catch (e) {
        MySystems.gridLaunchNotifier.value = false;
        if (context.mounted) {
          AppNotification.showNotification(
            context,
            AppLocale.errorLaunchingGame
                .getString(context)
                .replaceFirst('{error}', e.toString()),
            type: NotificationType.error,
          );
        }
        GamepadNavigationManager.restoreFocusOwner();
      } finally {
        MySystems.isNavigating = false;
      }
      return;
    }

    // SCENARIO B: System Library Navigation.
    final fileProvider = Provider.of<FileProvider>(context, listen: false);
    GamepadNavigationManager.deactivateAll();

    try {
      if (systemInfo.folderName == 'all') {
        final allGamesSystem = _createAllGamesSystem(
          context,
          configProvider.detectedSystems,
        );
        final targetScreen = SystemGamesList(
          system: allGamesSystem,
          fileProvider: fileProvider,
        );

        if (context.mounted) {
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (context) => targetScreen),
          );
        }
      } else if (systemInfo.folderName == SystemFolderNames.search) {
        if (context.mounted) await openSearch(context);
      } else if (systemInfo.folderName == SystemFolderNames.collections) {
        // Collections are user data, not `app_systems` rows, so there is no
        // SystemModel to open: the browser screen lists them and synthesizes
        // one per collection on the way into the games list.
        if (context.mounted) {
          await Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => const CollectionsBrowserScreen(),
            ),
          );
        }
      } else if (systemInfo.folderName == 'android') {
        final systemMeta = configProvider.detectedSystems.firstWhere(
          (system) => system.folderName == 'android',
        );
        if (context.mounted) {
          await Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => AndroidAppsGrid(system: systemMeta),
            ),
          );
        }
      } else {
        final systemMeta = configProvider.detectedSystems.firstWhere(
          (system) => system.folderName == systemInfo.folderName,
          orElse: () =>
              throw Exception('System not found: ${systemInfo.folderName}'),
        );
        final targetScreen = SystemGamesList(
          system: systemMeta,
          fileProvider: fileProvider,
        );

        if (context.mounted) {
          await Navigator.push(
            context,
            MaterialPageRoute(builder: (context) => targetScreen),
          );
        }
      }
    } catch (e) {
      _log.e('MySystems: Navigation lifecycle error', error: e);
    } finally {
      MySystems.isNavigating = false;
      GamepadNavigationManager.reactivate();

      // Ensure the secondary display is synchronized with the current system state upon return.
      if (context.mounted) {
        await _updateSecondaryScreenForSystem(context, systemInfo);
      }

      if (context.mounted) {
        Provider.of<SqliteDatabaseProvider>(context, listen: false).refresh();
      }
    }
  }

  /// Synchronizes metadata and visual assets with external display hardware.
  static Future<void> _updateSecondaryScreenForSystem(
    BuildContext context,
    SystemInfo system,
  ) async {
    if (!Platform.isAndroid) return;

    final secondaryState = Provider.of<SqliteConfigProvider>(
      context,
      listen: false,
    ).secondaryDisplayState;
    if (secondaryState == null) return;
    final folder = system.primaryFolderName ?? system.folderName ?? 'all';

    final neoAssets = Provider.of<NeoAssetsProvider>(context, listen: false);

    final String? customLogo = system.customLogoPath?.isNotEmpty == true
        ? system.customLogoPath
        : null;
    final String? systemLogo = system.isGame
        ? system.customWheelImage
        : (customLogo ?? 'assets/images/logos/$folder.webp');
    final bool isLogoAsset = !system.isGame && customLogo == null;

    final String? customBg = system.customBackgroundPath;
    final bool hasCustomBg = customBg != null && customBg.isNotEmpty;
    final String? themeBg = hasCustomBg
        ? null
        : neoAssets.getBackgroundForSystemSync(folder);
    final String? systemBackground = hasCustomBg ? customBg : themeBg;
    final bool isBackgroundAsset = false;

    final themeProvider = Provider.of<ThemeProvider>(context, listen: false);
    final isOled = themeProvider.isOled;

    secondaryState.updateState(
      systemName: system.title ?? "NEOSTATION",
      backgroundColor: Theme.of(context).scaffoldBackgroundColor.toARGB32(),
      systemLogo: systemLogo,
      isLogoAsset: isLogoAsset,
      systemBackground: systemBackground,
      clearSystemBackground: systemBackground == null,
      isBackgroundAsset: isBackgroundAsset,
      useShader: systemBackground == null,
      shaderColor1: system.color1AsColor?.toARGB32(),
      shaderColor2: system.color2AsColor?.toARGB32(),
      isGameSelected: false,
      clearFanart: true,
      clearScreenshot: true,
      clearWheel: true,
      clearVideo: true,
      clearImageBytes: true,
      clearGameId: true,
      useFluidShader: false,
      isOled: isOled,
    );
  }
}

/// Creates a virtual 'All Games' system model by aggregating metadata from all detected systems.
SystemModel _createAllGamesSystem(
  BuildContext context,
  List<dynamic> detectedSystems,
) {
  // Resolve settings from an existing 'all' entry if available in persistence.
  final existingAll = detectedSystems.cast<SystemModel?>().firstWhere(
    (s) => s?.folderName == 'all',
    orElse: () => null,
  );

  return SystemModel(
    id: 'all',
    folderName: 'all',
    realName: existingAll?.realName ?? AppLocale.allSystems.getString(context),
    iconImage: existingAll?.iconImage ?? '/images/icons/folder-bulk.png',
    color: existingAll?.color ?? '#ff006a',
    customBackgroundPath: existingAll?.customBackgroundPath,
    customLogoPath: existingAll?.customLogoPath,
    hideLogo: existingAll?.hideLogo ?? false,
    imageVersion: existingAll?.imageVersion ?? 0,
    romCount: detectedSystems.fold<int>(
      0,
      (sum, system) => sum + (system.romCount as num).toInt(),
    ),
    detected: true,
  );
}

/// A stateful grid view optimized for system selection with mixed-size components.
///
/// Implements a 'Virtual Grid' algorithm to handle span-based items (e.g., large
/// 'Recent Game' cards occupying 3x2 slots) and standard 1x1 system cards.
class SystemCardGridView extends StatefulWidget {
  const SystemCardGridView({
    super.key,
    required this.crossAxisCount,
    this.childAspectRatio = 1,
    this.aspectRatios,
    this.selectedIndex = 0,
    this.onCardTapped,
    this.onEnterPressed,
    this.onLeftTrigger,
    this.onRightTrigger,
    this.onEscapePressed,
    this.onYPressed,
    this.onBackPressed,
    this.onXPressed,
    this.onWestPressed,
    this.bindYButton = true,
    this.systems = const [],
    this.recentCardSize = RecentCardSizes.defaultSize,
    this.navLayerId = kSystemsGridNavLayerId,
    this.cardOverrideBuilder,
    this.enableTabBumpers = true,
    this.enablePullToRescan = true,
    this.enablePinchResize = true,
    this.pinchSizes = GridSizes.values,
    this.pinchSize,
    this.onPinchSizeChanged,
    this.crossAxisCountForSize,
    this.enableSecondaryDisplay = true,
    this.enableThemeAssets = true,
    this.selectedItemKey,
  });

  final int crossAxisCount;
  final double childAspectRatio;

  /// Cell span the 'Recent Games' card takes — a [RecentCardSizes] value.
  final String recentCardSize;

  /// Optional per-card aspect ratios. When supplied, each card is laid out with
  /// its own height (width / aspectRatio). This is used to render systems with
  /// hidden logos as perfect 1:1 squares while keeping the logo footer space
  /// for the rest.
  final List<double>? aspectRatios;

  final int selectedIndex;
  final Function(int index)? onCardTapped;
  final VoidCallback? onEnterPressed;

  /// LT and RT. Read on every press, like [onYPressed], so the host can rebind
  /// them around the currently selected card.
  final VoidCallback? onLeftTrigger;
  final VoidCallback? onRightTrigger;

  /// Start. Opens the centered Options dialog on the systems screen; the
  /// collections browser opens its card menu with it.
  final VoidCallback? onEscapePressed;

  /// Options entry point for pad Y (when [bindYButton]) and the touch
  /// long-press. The systems screen binds only the long-press now that Options
  /// moved to Start; the collections browser still uses Y for its menu.
  final VoidCallback? onYPressed;

  /// B. Unbound on the systems screen, which is a root tab and has nothing to
  /// go back to. A pushed host (the collections browser) pops itself here.
  final VoidCallback? onBackPressed;

  /// X. Search on the systems screen (with West, for AYN pads, whose West is
  /// the button printed Y); the collections browser opens its view picker
  /// with it.
  final VoidCallback? onXPressed;

  /// The West face button (X on an Xbox pad, Y on a Nintendo-style one). The
  /// systems screen opens the library search with it.
  final VoidCallback? onWestPressed;

  /// Whether the gamepad's Y button fires [onYPressed].
  ///
  /// The systems screen turns this off now that Options moved to Start. The
  /// callback itself stays bound to the touch long-press route, which is why
  /// the two are separate.
  final bool bindYButton;

  final List<dynamic> systems;

  /// Identifier this view registers its [GamepadNavigationManager] layer under.
  ///
  /// Caller-supplied and per-instance on purpose: `popLayer` resolves an id to
  /// the *first* match, so two live grids sharing one id unregister each
  /// other's layer and strand a dead one — the failure that had the Android
  /// apps grid launching several apps per press.
  final String navLayerId;

  /// Optional per-entry card override; see [SystemCardOverrideBuilder].
  final SystemCardOverrideBuilder? cardOverrideBuilder;

  /// Whether the shoulder buttons cycle the app's top-level tabs. Off for
  /// pushed screens, which are not part of the tab strip.
  final bool enableTabBumpers;

  /// Whether pulling the grid past its top edge rescans the ROM folders.
  final bool enablePullToRescan;

  /// Whether a two-finger pinch changes `config.systemGridColumns`. Shared with
  /// the systems screen, so a host that reads the same setting keeps it.
  final bool enablePinchResize;

  /// Sizes the pinch gesture cycles through. Hosts that persist their own
  /// scale pass their own list; the default is the systems grid's S/M/L/XL.
  final List<String> pinchSizes;

  /// The stored value the pinch starts from. When null the systems grid's
  /// `config.systemGridColumns` is used.
  final String? pinchSize;

  /// Persists a pinch result. When null the systems grid's column setting is
  /// updated; Discovery passes its own setter.
  final ValueChanged<String>? onPinchSizeChanged;

  /// Column count for a pinch size, used to lay the grid out on the same
  /// frame. When null the systems mapping is used.
  final int Function(String size)? crossAxisCountForSize;

  /// Whether the selection is pushed to a dual-screen device's second display.
  /// Off for hosts whose entries are not systems: the secondary screen shows
  /// the system the *systems* screen has selected.
  final bool enableSecondaryDisplay;

  /// Whether per-system theme artwork is resolved and cached for the cards.
  /// Off where the entries have no theme assets to resolve.
  final bool enableThemeAssets;

  /// Anchor for a menu opened on the selected card.
  ///
  /// Attached to the card at [selectedIndex] so a context menu hangs off the
  /// card it acts on rather than off the footer button that opened it. Only
  /// the selected card carries it, so the key is never attached twice.
  final GlobalKey? selectedItemKey;

  @override
  State<SystemCardGridView> createState() => _SystemCardGridViewState();
}

class _SystemCardGridViewState extends State<SystemCardGridView>
    with SingleTickerProviderStateMixin {
  final ScrollController _scrollController = ScrollController();

  /// Keeps a card in view as the selection moves, on a spring that carries
  /// its speed from one press to the next (see [SpringScroller]).
  late final SpringScroller _springScroller = SpringScroller(
    _scrollController,
    this,
  );

  /// Orchestrator for hardware input.
  late GamepadNavigation _gamepadNav;

  /// Effective column count — synced from widget on parent rebuild,
  /// updated immediately on pinch for real-time responsiveness.
  late int _cols;

  /// Throttling mechanism for pointer-based navigation events.
  DateTime? _lastNavigationTime;

  /// Local state to optimize animation curves during high-speed navigation.
  bool _isNavigatingFast = false;

  /// Internal flag tracking the origin of navigation events.
  final bool _gamepadNavigationActive = false;

  /// Pinch gesture tracking for touch-based density changes (raw pointer events).
  final Map<int, Offset> _activePointers = {};
  double? _lastPinchDistance;
  DateTime? _lastPinchTime;

  /// The trackpad pinch's scale at its last size step.
  double _panZoomBase = 1.0;

  /// Pull-to-refresh progress notifier (0.0 to 1.0).
  final ValueNotifier<double> _pullProgress = ValueNotifier(0.0);

  /// How far the grid is pulled past its top, in pixels: the gap the pull
  /// opens above the cards, which the rescan pill sits in.
  final ValueNotifier<double> _pullExtent = ValueNotifier(0.0);

  /// Set when a release triggers the rescan, so the pill does not come back
  /// while the grid springs back to the top. Cleared when that scroll ends.
  bool _pullTriggered = false;
  static const double _maxPull = 75.0;
  bool _pullReady = false;

  /// Floating card size label shown briefly after pinch-to-zoom.
  final ValueNotifier<String?> _cardSizeLabel = ValueNotifier(null);
  Timer? _cardSizeLabelTimer;

  SecondaryDisplayState? _secondaryDisplayState;

  final Map<String, String?> _themeBackgrounds = {};
  String _lastThemeFolder = '';

  List<List<int>>? _cachedVirtualGrid;
  int? _cachedGridCols;
  int? _cachedGridSystemCount;
  String? _cachedGridRecentSize;

  /// Cached conversion of widget.systems to SystemInfo list, rebuilt only on systems change.
  late List<SystemInfo> _systemCards;

  /// The card the selection left on the latest move. Only this card runs the
  /// settle animation; all earlier cards snap back to rest.
  int? _previousSelectedIndex;

  /// Set from the config in build; disables decorative effects at render time.
  bool _performanceMode = false;

  /// The liquid selection's motion, shared by its layers behind and on top of
  /// the cards.
  final GooeyMotion _gooeyMotion = GooeyMotion();

  /// Cached ThemeData with scrollbar overrides — rebuilt only in didChangeDependencies.
  ThemeData? _cachedThemeData;
  ScrollBehavior? _cachedScrollBehavior;

  List<SystemInfo> _toSystemCards(List<dynamic> systems) => systems.map((s) {
    if (s is SystemInfo) return s;
    return SystemInfo.fromSystemMetadata(s);
  }).toList();

  /// Bridge so extension parts can request a rebuild
  /// (`State.setState` is `@protected`).
  void rebuild(VoidCallback fn) => setState(fn);

  /// Touch route to Options: select the pressed card, then open the dialog a
  /// frame later.
  ///
  /// The wait is not cosmetic. The host resolves the dialog's system from its
  /// selected index, and that index only moves once the selection has been
  /// rebuilt, so opening in the same frame would show the previous card's
  /// system.
  void _openMenuFor(int index) {
    widget.onCardTapped?.call(index);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.onYPressed?.call();
    });
  }

  @override
  void initState() {
    super.initState();
    _systemCards = _toSystemCards(widget.systems);
    _cols = widget.crossAxisCount;
    _initializeGamepad();

    if (Platform.isAndroid && widget.enableSecondaryDisplay) {
      _secondaryDisplayState = SecondaryDisplayState.instance;
      _secondaryDisplayState!.addListener(_onSecondaryStateChanged);
    }

    // Ensure focus and visibility are synchronized after the first layout pass.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        _ensureSelectedItemVisibleUniversal();
      }
      _loadThemeAssetsForSystems();
      _onSecondaryStateChanged();
      _updateSecondaryScreenName();
      _precacheSystemBackgrounds();
    });
  }

  bool _prevIsSecondaryActive = false;
  // Tracks the scan-active state across builds so we can re-push the settled
  // selection to the secondary display exactly when the initial scan finishes.
  bool _wasScanning = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final theme = Theme.of(context);
    _cachedThemeData = theme.copyWith(
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStateProperty.all(
          theme.colorScheme.onSurface.withValues(alpha: 0.1),
        ),
        trackColor: WidgetStateProperty.all(
          theme.colorScheme.onSurface.withValues(alpha: 0.05),
        ),
        thickness: WidgetStateProperty.all(6),
        radius: Radius.circular(3.r),
      ),
    );
    _cachedScrollBehavior = ScrollConfiguration.of(context)
        .copyWith(scrollbars: false);
  }

  @override
  void didUpdateWidget(SystemCardGridView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _cols = widget.crossAxisCount;
    if (oldWidget.systems != widget.systems ||
        oldWidget.crossAxisCount != widget.crossAxisCount ||
        oldWidget.recentCardSize != widget.recentCardSize) {
      _cachedVirtualGrid = null;
      _systemCards = _toSystemCards(widget.systems);
    }
    if (oldWidget.selectedIndex != widget.selectedIndex) {
      _previousSelectedIndex = oldWidget.selectedIndex;
      if (mounted && _scrollController.hasClients) {
        _ensureSelectedItemVisibleUniversal();
      }
      _updateSecondaryScreenName();
    } else if (_selectedGamePath(oldWidget) != _selectedGamePath(widget)) {
      // Same slot, different game: the recent card cycled while focused.
      _updateSecondaryScreenName();
    }
  }

  /// ROM path of the game on the selected card, or null for a system card.
  static String? _selectedGamePath(SystemCardGridView view) {
    final i = view.selectedIndex;
    if (i < 0 || i >= view.systems.length) return null;
    final item = view.systems[i];
    return item is SystemInfo ? item.gameModel?.romPath : null;
  }

  @override
  void dispose() {
    _cardSizeLabelTimer?.cancel();
    _cardSizeLabel.dispose();
    // Shared singleton — detach our listener, never dispose the instance.
    _secondaryDisplayState?.removeListener(_onSecondaryStateChanged);
    _cleanupGamepad();
    _springScroller.dispose();
    _scrollController.dispose();
    _gooeyMotion.dispose();
    super.dispose();
  }

  /// Generates a logical 2D representation of the grid to resolve complex
  /// directional navigation across items with varying spans.
  ///
  /// Returns a matrix where each cell [row][col] points to the item index.
  /// Memoized wrapper around the pure [buildVirtualGrid]: caches the last
  /// packed grid so repeated navigation/scroll passes over an unchanged card
  /// set skip the recompute.
  List<List<int>> _buildVirtualGrid(List<SystemInfo> cards, int cols) {
    if (_cachedVirtualGrid != null &&
        _cachedGridCols == cols &&
        _cachedGridSystemCount == cards.length &&
        _cachedGridRecentSize == widget.recentCardSize) {
      return _cachedVirtualGrid!;
    }

    final grid = buildVirtualGrid(
      cards,
      cols,
      recentCardSize: widget.recentCardSize,
    );

    _cachedVirtualGrid = grid;
    _cachedGridCols = cols;
    _cachedGridSystemCount = cards.length;
    _cachedGridRecentSize = widget.recentCardSize;
    return grid;
  }

  /// Resolves the live viewport width (net of the outer inset) and delegates to
  /// the pure [calculateGridDimensions]. [customWidth], when supplied (e.g. from
  /// a `LayoutBuilder`'s constraints), is used as-is without the inset.
  Map<String, double> _calculateGridDimensions([double? customWidth]) {
    final screenWidth =
        customWidth ?? (MediaQuery.of(context).size.width - 12.0.r);
    return calculateGridDimensions(
      screenWidth: screenWidth,
      cols: _cols,
      childAspectRatio: widget.childAspectRatio,
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: MySystems.gridLaunchNotifier,
      builder: (context, isLaunching, child) {
        if (isLaunching) return const SizedBox.shrink();

        final neoThemeFolder = context.select<NeoAssetsProvider, String>(
          (p) => p.activeThemeFolder,
        );
        final isScanning = context.select<SqliteConfigProvider, bool>(
          (p) => p.isScanning,
        );
        _performanceMode = context.select<SqliteConfigProvider, bool>(
          (p) => p.config.performanceMode,
        );
        if (neoThemeFolder != _lastThemeFolder) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _loadThemeAssetsForSystems();
            // Theme assets (and thus _themeBackgrounds) have only just resolved.
            // Re-push the current selection so the secondary display picks up the
            // now-available background — otherwise the initially-settled system
            // (e.g. the 'All' virtual system) stays blank on the secondary until
            // the user navigates and triggers a push.
            // Skip while scanning so the background doesn't pop in over the scan
            // display; the scan-settle branch below re-pushes once the scan ends.
            if (!isScanning) _updateSecondaryScreenName();
          });
        }
        // When the initial scan settles, re-push the settled selection so the
        // secondary display reveals its background at the same moment the primary
        // screen settles — not partway through the scan.
        if (_wasScanning && !isScanning) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _loadThemeAssetsForSystems();
            _updateSecondaryScreenName();
          });
        }
        _wasScanning = isScanning;

        Widget grid = Theme(
          data: _cachedThemeData ?? Theme.of(context),
          child: ScrollConfiguration(
            behavior:
                _cachedScrollBehavior ??
                ScrollConfiguration.of(context).copyWith(scrollbars: false),
            child: _buildWideCardGrid(context, _systemCards),
          ),
        );

        if (Platform.isAndroid && widget.enablePullToRescan) {
          grid = NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              if (notification is ScrollUpdateNotification) {
                final pixels = notification.metrics.pixels;
                if (_pullTriggered) {
                  // Springing back after a rescan was triggered.
                } else if (pixels < 0) {
                  final progress = (-pixels / _maxPull).clamp(0.0, 1.0);
                  if (progress >= 1.0) _pullReady = true;
                  // Once armed it stays armed until release, so the pill
                  // keeps saying "release" rather than flipping back.
                  _pullProgress.value = _pullReady ? 1.0 : progress;
                  _pullExtent.value = -pixels;
                } else {
                  if (_pullProgress.value > 0 && !_pullReady) {
                    _pullProgress.value = 0.0;
                  }
                  _pullExtent.value = 0.0;
                }
              } else if (notification is ScrollEndNotification) {
                _pullReady = false;
                _pullTriggered = false;
                _pullProgress.value = 0.0;
                _pullExtent.value = 0.0;
              }
              return false;
            },
            child: grid,
          );
        }

        // A finger on the grid takes the scroll over from the spring at once,
        // before it has moved anything, so the two never fight over it.
        grid = Listener(
          onPointerDown: (_) => _springScroller.stop(),
          behavior: HitTestBehavior.translucent,
          child: grid,
        );

        // The pointer listener drives both gestures: the pinch directly, and
        // the pull's release edge (the pull only ever arms itself through the
        // scroll notifier above, so a host with rescan off can keep the pinch
        // without the pull arming).
        // The pinch works wherever there is a touchscreen or a trackpad; the
        // pull to rescan stays on Android.
        if (widget.enablePinchResize ||
            (Platform.isAndroid && widget.enablePullToRescan)) {
          final cards = grid;
          // The whole space the grid is given takes the gesture, not only
          // its rows: with a few cards (a new collection list) those are one
          // strip at the top, and a pinch below them did nothing.
          grid = LayoutBuilder(
            builder: (context, constraints) => Listener(
              onPointerDown: _handlePointerDown,
              onPointerMove: _handlePointerMove,
              onPointerUp: _handlePointerUp,
              onPointerCancel: _handlePointerCancel,
              onPointerPanZoomStart: _handlePanZoomStart,
              onPointerPanZoomUpdate: _handlePanZoomUpdate,
              behavior: HitTestBehavior.translucent,
              child: constraints.hasBoundedWidth && constraints.hasBoundedHeight
                  ? ConstrainedBox(
                      constraints: BoxConstraints(
                        minWidth: constraints.maxWidth,
                        minHeight: constraints.maxHeight,
                      ),
                      child: cards,
                    )
                  : cards,
            ),
          );
        }

        return Stack(
          children: [
            grid,
            // The rescan pill sits centred in the gap the pull opens above
            // the cards, so it travels with them instead of floating over
            // them, and fades in only once the gap is tall enough to hold it.
            ValueListenableBuilder<double>(
              valueListenable: _pullExtent,
              builder: (context, extent, child) {
                if (extent <= 0) return const SizedBox.shrink();
                final pillHeight = 32.r;
                final ready = _pullProgress.value >= 1.0;
                final colors = Theme.of(context).colorScheme;
                return Positioned(
                  top: ((extent - pillHeight) / 2).clamp(0.0, double.infinity),
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    child: Opacity(
                      opacity: ((extent - pillHeight) / pillHeight).clamp(
                        0.0,
                        1.0,
                      ),
                      child: Center(
                        child: NeoGlass(
                          cornerRadius:
                              Theme.of(context)
                                  .extension<CornerRadii>()
                                  ?.radiusExternalRadius ??
                              14.r,
                          tint: colors.surface,
                          padding: EdgeInsets.symmetric(
                            horizontal: 14.r,
                            vertical: 6.r,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Turns with the pull, one full turn to armed.
                              Transform.rotate(
                                angle: _pullProgress.value * 2 * 3.14159265,
                                child: Icon(
                                  Symbols.refresh_rounded,
                                  size: 16.r,
                                  color: ready
                                      ? colors.primary
                                      : colors.onSurface,
                                ),
                              ),
                              SizedBox(width: 6.r),
                              Text(
                                (ready
                                        ? AppLocale.releaseToRescan
                                        : AppLocale.pullToRescan)
                                    .getString(context),
                                style: TextStyle(
                                  color: colors.onSurface,
                                  fontSize: 12.r,
                                  fontWeight: FontWeight.w500,
                                  letterSpacing: 0.3.r,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            ValueListenableBuilder<String?>(
              valueListenable: _cardSizeLabel,
              builder: (context, label, child) {
                return AnimatedOpacity(
                  opacity: label != null ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 200),
                  child: IgnorePointer(
                    child: Center(
                      child: label != null
                          ? Container(
                              padding: EdgeInsets.symmetric(
                                horizontal: 20.r,
                                vertical: 10.r,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(context).colorScheme.primary
                                    .withValues(alpha: 0.9),
                                borderRadius: BorderRadius.circular(24.r),
                              ),
                              child: Text(
                                label,
                                style: TextStyle(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onPrimary,
                                  fontSize: 18.r,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 2.r,
                                ),
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                );
              },
            ),
          ],
        );
      },
    );
  }

  /// Renders a non-linear grid by manually positioning components according to their spans.
  ///
  /// System cards can now have per-card aspect ratios (e.g. 1:1 when the system
  /// logo is hidden). Each row's height is derived from the tallest card in that
  /// row, eliminating empty footer space inside the card itself.
  Widget _buildCardNode({
    required Widget cardWidget,
    required SystemInfo card,
    required int cardIdx,
    required bool cardIsSelected,
  }) {
    // The liquid selector draws the frame of the selected card, and of the
    // card it is leaving, behind them; everywhere else the card draws its own.
    final liquid =
        !_performanceMode &&
        (cardIsSelected || cardIdx == _previousSelectedIndex);
    final drag = _performanceMode
        ? null
        : cardIsSelected
        ? true
        : cardIdx == _previousSelectedIndex
        ? false
        : null;
    return GooeyCardDrag(
      motion: _gooeyMotion,
      role: drag,
      child: GooeyCardChrome(
        enabled: !_performanceMode,
        liquid: liquid,
        selected: cardIsSelected,
        child: SpringSelectedCard(
          key: ValueKey('spring_card_${card.title}_$cardIdx'),
          selected: cardIsSelected,
          previouslySelected: cardIdx == _previousSelectedIndex,
          animate: !_performanceMode,
          child: RepaintBoundary(
            // The anchor is a sibling overlay, never a wrapper around the card.
            // Wrapping only the selected card changes that card's subtree shape as
            // the selection travels, which remounts `SystemCard` and reloads its
            // artwork — a visible flicker on every D-pad press. Here the tree is
            // identical for every card and only the `SizedBox`'s key moves; a
            // `SizedBox` has no state to lose. `passthrough` hands the card exactly
            // the constraints it had before the Stack existed.
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                cardWidget,
                Positioned.fill(
                  child: IgnorePointer(
                    child: SizedBox.expand(
                      key: cardIsSelected ? widget.selectedItemKey : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The liquid selection behind the cards. Each card sits in its slot inside
  /// a 2.r padding, and the selected one is raised by [SpringSelectedCard], so
  /// the frames are the slots inset by that padding, the selected one scaled
  /// up the same way.
  Widget _buildGooeySelector(BuildContext context, Map<int, Rect> slots) {
    final slot = slots[widget.selectedIndex];
    if (slot == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final radius = theme.extension<CornerRadii>()?.radiusExternalRadius ?? 14.r;
    Rect frame(Rect slot) => slot.deflate(2.r);
    Rect raised(Rect rect) => Rect.fromCenter(
      center: rect.center,
      width: rect.width * SpringSelectedCard.raisedScale,
      height: rect.height * SpringSelectedCard.raisedScale,
    );
    final previous = _previousSelectedIndex == null
        ? null
        : slots[_previousSelectedIndex];
    return Positioned.fill(
      child: IgnorePointer(
        child: GooeySelector(
          motion: _gooeyMotion,
          selection: widget.selectedIndex,
          target: raised(frame(slot)),
          color: theme.colorScheme.secondary,
          baseColor: theme.colorScheme.surface,
          radius: radius * SpringSelectedCard.raisedScale,
          baseRects: [frame(slot), if (previous != null) frame(previous)],
        ),
      ),
    );
  }

  /// The liquid ring on top of the cards while the selection travels. Its
  /// width is the selected card's visible frame: the card's inset around its
  /// artwork.
  Widget _buildGooeyRing(BuildContext context) {
    final theme = Theme.of(context);
    final radius = theme.extension<CornerRadii>()?.radiusExternalRadius ?? 14.r;
    return Positioned.fill(
      child: GooeySelectorRing(
        motion: _gooeyMotion,
        color: theme.colorScheme.secondary,
        radius: radius * SpringSelectedCard.raisedScale,
        ringWidth: 4.r * SpringSelectedCard.raisedScale,
      ),
    );
  }

  Widget _buildWideCardGrid(
    BuildContext context,
    List<SystemInfo> systemCards,
  ) {
    final cols = _cols;
    final grid = _buildVirtualGrid(systemCards, cols);

    return LayoutBuilder(
      builder: (context, constraints) {
        final dims = _calculateGridDimensions(constraints.maxWidth);
        final colWidth = dims['itemWidth']!;
        final spX = dims['crossAxisSpacing']!;
        final spY = dims['mainAxisSpacing']!;

        /// Resolves the aspect ratio for a card, falling back to the widget default.
        double cardAspectRatio(int index) {
          final ratios = widget.aspectRatios;
          if (ratios != null && index >= 0 && index < ratios.length) {
            return ratios[index];
          }
          return widget.childAspectRatio;
        }

        /// Computes the item height for each row based on the tallest occupant.
        final rowItemHeights = List<double>.filled(grid.length, 0);
        final rowHeights = List<double>.filled(grid.length, 0);
        for (int r = 0; r < grid.length; r++) {
          final seen = <int>{};
          double maxHeight = 0;
          for (int c = 0; c < grid[r].length; c++) {
            final cardIdx = grid[r][c];
            if (cardIdx == -1 || seen.contains(cardIdx)) continue;
            seen.add(cardIdx);
            final height = colWidth / cardAspectRatio(cardIdx);
            if (height > maxHeight) maxHeight = height;
          }
          rowItemHeights[r] = maxHeight;
          rowHeights[r] = maxHeight + spY;
        }

        /// Accumulated top offset for a given row.
        double rowTop(int row) {
          double top = 0;
          for (int i = 0; i < row; i++) {
            top += rowHeights[i];
          }
          return top;
        }

        /// Total scrollable height (last row doesn't add trailing spacing).
        final totalHeight = rowHeights.isEmpty
            ? 0.0
            : rowHeights.reduce((a, b) => a + b) - spY;

        final (recentW, recentH) = recentCardSpan(widget.recentCardSize, cols);

        final List<Widget> cardWidgets = [];
        final Map<int, Rect> slots = {};
        final Set<int> placedIndices = {};
        var animationPosition = 0;

        for (int r = 0; r < grid.length; r++) {
          for (int c = 0; c < grid[r].length; c++) {
            final cardIdx = grid[r][c];
            if (cardIdx == -1 || placedIndices.contains(cardIdx)) continue;

            final card = systemCards[cardIdx];
            final spanW = card.isGame ? recentW : 1;
            final spanH = card.isGame ? recentH : 1;

            final left = c * (colWidth + spX);
            final width = spanW * colWidth + (spanW - 1) * spX;

            double cardHeight;
            double top;
            if (card.isGame) {
              cardHeight = 0;
              for (int i = 0; i < spanH && r + i < rowItemHeights.length; i++) {
                cardHeight += rowItemHeights[r + i];
              }
              cardHeight += (spanH - 1) * spY;
              top = rowTop(r);
            } else {
              cardHeight = colWidth / cardAspectRatio(cardIdx);
              // Center the card vertically inside the row band.
              final rowItemHeight = rowItemHeights[r];
              top = rowTop(r) + (rowItemHeight - cardHeight) / 2;
            }

            final bool cardIsSelected = cardIdx == widget.selectedIndex;
            void handleTap() {
              // Touch users have no A button: tapping the card that is
              // already selected enters it, so reaching for the footer
              // is only ever optional. (SystemCard plays the sound.)
              if (cardIsSelected) {
                widget.onEnterPressed?.call();
                return;
              }

              if (_gamepadNavigationActive) {
                return;
              }
              final now = DateTime.now();
              if (_lastNavigationTime != null &&
                  now.difference(_lastNavigationTime!).inMilliseconds < 60) {
                return;
              }

              _lastNavigationTime = now;
              widget.onCardTapped?.call(cardIdx);
            }

            final Widget cardWidget =
                widget.cardOverrideBuilder?.call(
                  context,
                  cardIdx,
                  card,
                  cardIsSelected,
                  handleTap,
                ) ??
                SystemCard(
                  key: ValueKey('system_card_${card.title}_$cardIdx'),
                  info: card,
                  isSelected: cardIsSelected,
                  showShadow: false,
                  isCompact:
                      card.isGame &&
                      widget.recentCardSize == RecentCardSizes.twoByOne,
                  onTap: handleTap,
                  onLongPress: widget.onYPressed == null
                      ? null
                      : () => _openMenuFor(cardIdx),
                );
            // The recent card slides between the last few played games. Only
            // on the systems screen, the one host that binds the triggers:
            // other hosts (Discovery's Game of the Week) also have game cards.
            final Widget shownCard =
                card.isGame && widget.onRightTrigger != null
                ? RecentCardCycle(
                    gameKey: card.gameModel?.romPath,
                    card: cardWidget,
                  )
                : cardWidget;

            slots[cardIdx] = Rect.fromLTWH(left, top, width, cardHeight);
            cardWidgets.add(
              Positioned(
                left: left,
                top: top,
                width: width,
                height: cardHeight,
                child: _performanceMode
                    ? _buildCardNode(
                        cardWidget: shownCard,
                        card: card,
                        cardIdx: cardIdx,
                        cardIsSelected: cardIsSelected,
                      )
                    : AnimationConfiguration.staggeredGrid(
                        position: animationPosition,
                        columnCount: cols,
                        duration: const Duration(milliseconds: 360),
                        delay: const Duration(milliseconds: 32),
                        child: FadeInAnimation(
                          duration: const Duration(milliseconds: 360),
                          child: SlideAnimation(
                            verticalOffset: 18.r,
                            child: ScaleAnimation(
                              scale: 0.97,
                              child: _buildCardNode(
                                cardWidget: shownCard,
                                card: card,
                                cardIdx: cardIdx,
                                cardIsSelected: cardIsSelected,
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            );

            placedIndices.add(cardIdx);
            animationPosition++;
          }
        }

        return AnimationLimiter(
          child: SingleChildScrollView(
            controller: _scrollController,
            clipBehavior: Clip.none,
            physics: const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
            child: SizedBox(
              height: totalHeight,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  if (!_performanceMode) _buildGooeySelector(context, slots),
                  ...cardWidgets,
                  if (!_performanceMode) _buildGooeyRing(context),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
