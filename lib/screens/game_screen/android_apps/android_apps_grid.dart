import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../../../l10n/app_locale.dart';
import '../../../models/game_model.dart';
import '../../../models/my_systems.dart';
import '../../../models/system_model.dart';
import '../../../providers/sqlite_config_provider.dart';
import '../../../responsive.dart';
import '../../../services/android_games_service.dart';
import '../../../services/game_service.dart';
import '../../../services/logger_service.dart';
import '../../../services/sfx_service.dart';
import '../../../utils/gamepad_nav.dart';
import '../../../widgets/android_apps_footer.dart';
import '../../../widgets/custom_notification.dart';
import '../../systems_screen/my_systems_section/my_systems_grid.dart';
import 'android_app_card.dart';
import 'android_options_dialog.dart';

/// The Android apps board, laid out with the Systems grid and cards.
///
/// There is no Recent card or other virtual entry here: the grid is exactly
/// the installed apps, with the app icon centred and its short name in the
/// footer where a system card puts its logo.
class AndroidAppsGrid extends StatefulWidget {
  final SystemModel system;

  /// Renders inside the root tab rather than as a pushed Systems route.
  final bool embedded;

  /// Tab actions supplied by the root host for the empty embedded board.
  final VoidCallback? onPreviousTab;
  final VoidCallback? onNextTab;

  const AndroidAppsGrid({
    super.key,
    required this.system,
    this.embedded = false,
    this.onPreviousTab,
    this.onNextTab,
  });

  @override
  State<AndroidAppsGrid> createState() => _AndroidAppsGridState();
}

class _AndroidAppsGridState extends State<AndroidAppsGrid>
    with WidgetsBindingObserver {
  static final _log = LoggerService.instance;

  /// The systems grid pops the layer it pushed by id; a unique id keeps two
  /// live instances (the tab and a pushed route) from unregistering each
  /// other.
  static int _navLayerSeq = 0;
  late final String _navLayerId = 'android_apps_grid#${++_navLayerSeq}';

  List<GameModel> _apps = [];

  /// Packages marked as games during this visit. They stay listed (badged)
  /// until the grid is left so a mistake can be undone.
  final Set<String> _markedGames = {};
  bool _isLoading = true;
  int _selectedIndex = 0;

  bool _canPop = false;
  bool _isNavigatingBack = false;

  /// Guards a second launch while the previous handoff is still in flight.
  bool _isLaunching = false;
  DateTime? _lastLaunchTime;
  static const Duration _launchCooldown = Duration(milliseconds: 1500);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Show what the database already has at once, then pick up apps installed
    // or removed since the last scan.
    _loadApps().then((_) => _refreshInstalledApps());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Returning from the Play Store or system settings is when an app has
    // most likely been installed or removed.
    if (state == AppLifecycleState.resumed) _refreshInstalledApps();
  }

  /// Re-reads the installed apps and reloads the grid if an app was added,
  /// removed or renamed.
  Future<void> _refreshInstalledApps() async {
    if (!mounted) return;
    final changed = await context
        .read<SqliteConfigProvider>()
        .refreshAndroidApps();
    if (changed && mounted) await _loadApps();
  }

  /// Reloads after an app is hidden or restored, along with the Android
  /// system itself, whose card count leaves hidden apps out.
  Future<void> _onAppsChanged() async {
    final configProvider = context.read<SqliteConfigProvider>();
    await _loadApps();
    await configProvider.refreshSystem(widget.system);
  }

  /// Populates the grid by loading detected Android packages from the database.
  ///
  /// Focus follows the focused app rather than its index, so an app added
  /// ahead of it or hidden from the list doesn't move the cursor elsewhere.
  /// Apps marked as games during this visit stay listed (see [_toggleGame]):
  /// the database list leaves them out, so a reload would otherwise take away
  /// the card its undo needs.
  Future<void> _loadApps() async {
    try {
      final focusedPackage = _apps.isEmpty
          ? null
          : _apps[_selectedIndex.clamp(0, _apps.length - 1)].romPath;
      final apps = keepMarkedAndroidApps(
        previous: _apps,
        loaded: await GameService.loadGamesForSystem(widget.system),
        marked: _markedGames,
      );
      if (mounted) {
        setState(() {
          _apps = apps;
          _selectedIndex = androidAppsFocusIndex(
            apps,
            focusedPackage,
            _selectedIndex,
          );
          _isLoading = false;
        });
      }
    } catch (e) {
      _log.e('Error loading Android apps: $e');
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  void _onCardTapped(int index) {
    if (index == _selectedIndex) return;
    setState(() => _selectedIndex = index);
  }

  /// Launches the focused app the way the games lists do, without their
  /// launch dialog: the play is recorded and a session runs until NeoStation
  /// is back, so Played, Last played and play time count launches from the
  /// board as well.
  ///
  /// A launch hands the foreground to another app, so a second dispatch that
  /// arrives before the handoff is always a duplicate.
  Future<void> _launchSelectedApp() async {
    if (_apps.isEmpty || _isLaunching) return;
    if (_lastLaunchTime != null &&
        DateTime.now().difference(_lastLaunchTime!) < _launchCooldown) {
      return;
    }

    final app = _apps[_selectedIndex];
    final packageName = app.romPath;
    if (packageName == null) return;

    _isLaunching = true;
    _lastLaunchTime = DateTime.now();
    try {
      _log.i('Launching Android app: $packageName');
      final result = await GameService.launchGame(context, widget.system, app);
      if (!result.success && mounted) {
        final message = result.errorMessage;
        if (message != null && message.isNotEmpty) {
          AppNotification.showNotification(
            context,
            message,
            type: NotificationType.error,
          );
        }
      }
    } finally {
      _isLaunching = false;
      _lastLaunchTime = DateTime.now();
    }
  }

  /// Y: files the focused app under "Android Games", or takes it back out.
  ///
  /// The app stays in this grid, badged, until the grid is left: a game lives
  /// in the Games system and not here, but pulling the card away the instant it
  /// is marked would leave a slip with no way to undo it. Reopening the grid
  /// loads the list without the games.
  Future<void> _toggleGame() async {
    if (_apps.isEmpty || _isLaunching) return;
    final packageName = _apps[_selectedIndex].romPath;
    if (packageName == null) return;

    final makeGame = !_markedGames.contains(packageName);
    SfxService().playNavSound();
    try {
      await AndroidGamesService.setIsGame(packageName, makeGame);
    } catch (e) {
      _log.e('Could not update game flag for $packageName: $e');
      return;
    }
    if (!mounted) return;
    setState(() {
      makeGame
          ? _markedGames.add(packageName)
          : _markedGames.remove(packageName);
    });
    // The Games system appears with its first game and its count follows.
    await context.read<SqliteConfigProvider>().refreshAndroidGamesSystem();
  }

  /// Standard exit handler for the pushed route.
  void _goBack() {
    if (_isNavigatingBack) return;
    _isNavigatingBack = true;
    SfxService().playBackSound();

    setState(() => _canPop = true);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        Navigator.of(context).pop();
        Future.delayed(const Duration(milliseconds: 500), () {
          if (mounted) _isNavigatingBack = false;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final config = context.watch<SqliteConfigProvider>().config;
    final crossAxisCount = Responsive.getSystemsCrossAxisCountFromSize(
      config.androidGridColumns,
    );
    final selectedIndex = _apps.isEmpty
        ? 0
        : _selectedIndex.clamp(0, _apps.length - 1);
    final cards = [
      for (final app in _apps)
        SystemInfo(
          title: app.name,
          shortName: app.name,
          folderName: 'android',
          primaryFolderName: 'android',
          gameModel: app,
        ),
    ];

    return PopScope(
      canPop: _canPop,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || widget.embedded) return;
        _goBack();
      },
      child: Scaffold(
        backgroundColor: theme.scaffoldBackgroundColor,
        body: Column(
          children: [
            // The global header floats above embedded tab content.
            if (widget.embedded) SizedBox(height: 46.r),
            if (!widget.embedded) _buildCompactHeader(context),
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : _apps.isEmpty
                  ? _EmptyBoardNav(
                      navLayerId: _navLayerId,
                      onOptions: () => showAndroidOptionsDialog(
                        context,
                        system: widget.system,
                        focusedApp: null,
                        onAppsChanged: _onAppsChanged,
                      ),
                      onBack: widget.embedded ? null : _goBack,
                      onPreviousTab: widget.embedded
                          ? widget.onPreviousTab
                          : null,
                      onNextTab: widget.embedded ? widget.onNextTab : null,
                      child: _buildEmptyState(),
                    )
                  : Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6.r),
                      child: SystemCardGridView(
                        crossAxisCount: crossAxisCount,
                        // Same card shape as the Systems grid.
                        childAspectRatio: 0.80,
                        selectedIndex: selectedIndex,
                        systems: cards,
                        navLayerId: _navLayerId,
                        onCardTapped: _onCardTapped,
                        onEnterPressed: _launchSelectedApp,
                        onBackPressed: widget.embedded ? null : _goBack,
                        onEscapePressed: () => showAndroidOptionsDialog(
                          context,
                          system: widget.system,
                          focusedApp: _apps.isEmpty
                              ? null
                              : _apps[selectedIndex],
                          onAppsChanged: _onAppsChanged,
                        ),
                        // Y marks the focused app as a game (or takes
                        // it back out). The card below binds the touch
                        // long-press itself, since it replaces the grid's.
                        onYPressed: _toggleGame,
                        enableTabBumpers: widget.embedded,
                        enablePullToRescan: false,
                        // Pinch changes the Android board's own size, leaving
                        // the Systems grid's density alone.
                        enablePinchResize: true,
                        pinchSize: config.androidGridColumns,
                        onPinchSizeChanged: (size) => context
                            .read<SqliteConfigProvider>()
                            .updateAndroidGridColumns(size),
                        crossAxisCountForSize:
                            Responsive.getSystemsCrossAxisCountFromSize,
                        enableSecondaryDisplay: false,
                        enableThemeAssets: false,
                        cardOverrideBuilder:
                            (context, index, info, isSelected, onTap) {
                              return AndroidAppCard(
                                app: _apps[index],
                                isGame: _markedGames.contains(
                                  _apps[index].romPath,
                                ),
                                isSelected: isSelected,
                                onTap: onTap,
                                onLongPress: () {
                                  _onCardTapped(index);
                                  _toggleGame();
                                },
                              );
                            },
                      ),
                    ),
            ),
            AndroidAppsFooter(
              appName: _apps.isEmpty ? '' : _apps[selectedIndex].name,
              onLaunch: () {
                SfxService().playEnterSound();
                _launchSelectedApp();
              },
              onToggleGame: _apps.isEmpty ? null : _toggleGame,
              onBack: widget.embedded ? null : _goBack,
              showBack: !widget.embedded,
            ),
          ],
        ),
      ),
    );
  }

  /// Minimal header for the pushed route. The tab uses the global header.
  Widget _buildCompactHeader(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(top: 12.r, left: 16.r, right: 16.r, bottom: 4.r),
      child: Row(
        children: [
          Opacity(
            opacity: 0.8,
            child: Icon(
              Symbols.grid_view_rounded,
              size: 16.r,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
          SizedBox(width: 8.r),
          Text(
            AppLocale.androidApps.getString(context).toUpperCase(),
            style: TextStyle(
              fontSize: 12.r,
              fontWeight: FontWeight.w900,
              letterSpacing: 2.0,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
            ),
          ),
          const Spacer(),
          Text(
            '${_apps.length} ${AppLocale.apps.getString(context)}'
                .toUpperCase(),
            style: TextStyle(
              fontSize: 9.r,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
              fontWeight: FontWeight.w800,
              letterSpacing: 1.0,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Opacity(
        opacity: 0.2,
        child: Icon(
          Symbols.apps_rounded,
          size: 48.r,
          color: Theme.of(context).colorScheme.onSurface,
        ),
      ),
    );
  }
}

/// The board's controller layer while it lists no apps.
///
/// [SystemCardGridView] owns the layer when there are cards; without one the
/// board would have none, so Start (the way to the hidden apps) would do
/// nothing and, opened from Systems, the pad would drive the grid underneath.
/// Uses the grid's layer id: only one of the two is ever mounted.
class _EmptyBoardNav extends StatefulWidget {
  const _EmptyBoardNav({
    required this.navLayerId,
    required this.onOptions,
    required this.onBack,
    required this.onPreviousTab,
    required this.onNextTab,
    required this.child,
  });

  final String navLayerId;
  final VoidCallback onOptions;
  final VoidCallback? onBack;
  final VoidCallback? onPreviousTab;
  final VoidCallback? onNextTab;
  final Widget child;

  @override
  State<_EmptyBoardNav> createState() => _EmptyBoardNavState();
}

class _EmptyBoardNavState extends State<_EmptyBoardNav> {
  late final GamepadNavigation _gamepadNav;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onSettings: () => widget.onOptions(),
      onBack: widget.onBack == null ? null : () => widget.onBack?.call(),
      onPreviousTab: widget.onPreviousTab,
      onNextTab: widget.onNextTab,
      onLeftBumper: widget.onPreviousTab,
      onRightBumper: widget.onNextTab,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      // The last app is usually hidden from the options dialog, which is still
      // open: slot in beneath it rather than taking the controller from it.
      final isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
      GamepadNavigationManager.pushLayer(
        widget.navLayerId,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
        background: !isCurrentRoute,
      );
    });
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(widget.navLayerId);
    _gamepadNav.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The reloaded app list with the apps marked as games during this visit put
/// back where they were.
///
/// A marked app leaves the database's Android list at once, but the board
/// keeps its card until the board is left so the mark can be undone. Each one
/// missing from [loaded] is taken from [previous] and put back right after
/// the app it followed there, or first if none of those is still listed.
@visibleForTesting
List<GameModel> keepMarkedAndroidApps({
  required List<GameModel> previous,
  required List<GameModel> loaded,
  required Set<String> marked,
}) {
  if (marked.isEmpty) return loaded;
  final result = [...loaded];
  for (var index = 0; index < previous.length; index++) {
    final app = previous[index];
    if (!marked.contains(app.romPath)) continue;
    if (result.any((listed) => listed.romPath == app.romPath)) continue;
    var at = 0;
    for (var before = index - 1; before >= 0; before--) {
      final anchor = result.indexWhere(
        (listed) => listed.romPath == previous[before].romPath,
      );
      if (anchor != -1) {
        at = anchor + 1;
        break;
      }
    }
    result.insert(at, app);
  }
  return result;
}

/// Where the focus goes after the app list reloads: back onto
/// [focusedPackage] if it is still listed, otherwise as close to
/// [previousIndex] as the new list allows.
@visibleForTesting
int androidAppsFocusIndex(
  List<GameModel> apps,
  String? focusedPackage,
  int previousIndex,
) {
  if (apps.isEmpty) return 0;
  if (focusedPackage != null) {
    final index = apps.indexWhere((app) => app.romPath == focusedPackage);
    if (index != -1) return index;
  }
  return previousIndex.clamp(0, apps.length - 1);
}
