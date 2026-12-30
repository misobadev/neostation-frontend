import 'dart:io';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:file_picker/file_picker.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/app_themes.dart';
import 'package:provider/provider.dart';

import '../constants/system_folder_names.dart';
import '../models/core_emulator_model.dart';
import '../models/custom_emulator_model.dart';
import '../models/database_game_model.dart';
import '../models/standalone_emulator_model.dart';
import '../themes/corner_radii.dart';
import 'neo_glass.dart';
import 'system_emulator_settings_dialog/executable_picker_button.dart';
import 'system_emulator_settings_dialog/models/emulator_list_item.dart';
import '../models/system_model.dart';
import '../providers/discovery_provider.dart';
import '../providers/sqlite_config_provider.dart';
import '../providers/sqlite_database_provider.dart';
import '../repositories/system_repository.dart';
import '../repositories/emulator_repository.dart';
import '../repositories/game_repository.dart';
import '../services/config_service.dart';
import '../services/launch_display_service.dart';

import 'package:neostation/services/logger_service.dart';

import '../utils/gamepad_nav.dart';
import '../services/game_service.dart' show GamepadNavigationManager;
import '../utils/centered_scroll_controller.dart';
import '../utils/emulator_loader.dart';

import 'package:path/path.dart' as path;

import 'custom_emulator/custom_emulator_dialog.dart';
import 'custom_notification.dart';

import 'package:neostation/widgets/custom_toggle_switch.dart';

import '../widgets/shaders/shader_gif_widget.dart';
import '../utils/image_utils.dart';
import '../services/permission_service.dart';
import '../widgets/tv_directory_picker.dart';
import '../utils/user_data_move_guard.dart';

part 'system_emulator_settings_dialog/gamepad_nav.dart';
part 'system_emulator_settings_dialog/row_builders.dart';
part 'system_emulator_settings_dialog/chrome.dart';
part 'system_emulator_settings_dialog/tabs.dart';

/// Steam-style dialog to configure emulators/cores for a system
class SystemEmulatorSettingsDialog extends StatefulWidget {
  final SystemModel system;

  const SystemEmulatorSettingsDialog({super.key, required this.system});

  @override
  State<SystemEmulatorSettingsDialog> createState() =>
      _SystemEmulatorSettingsDialogState();
}

class _SystemEmulatorSettingsDialogState
    extends State<SystemEmulatorSettingsDialog> {
  List<EmulatorListItem> _displayItems = []; // Grouped items for display
  int _totalEmulators = 0;
  bool _isLoading = true;
  String? _errorMessage;
  int _selectedIndex = 0;
  late GamepadNavigation _gamepadNav; // Now includes keyboard on desktop
  late CenteredScrollController _centeredScrollController;
  late ScrollController _generalScrollController;

  static final _log = LoggerService.instance;

  // Tabs state
  int _currentTab = 0; // Default to General tab
  int _generalIndex = 0; // Index for General tab items
  int _appearanceIndex = 0; // Index for Appearance tab items
  // Hidden-games tab: the games this system (or the whole library, for the
  // virtual ones) has hidden, plus the row that restores them all at once.
  List<DatabaseGameModel> _hiddenGames = [];
  bool _isLoadingHiddenGames = true;
  int _hiddenIndex = 0;
  final Map<int, GlobalKey> _hiddenItemKeys = {};
  late ScrollController _hiddenScrollController;
  // Emulators tab: 0 = default/core action, 1 = executable picker, or the edit
  // button on a custom emulator.
  int _emulatorActionIndex = 0;
  // 0: Prefer filename, 1: Hide ext, 2: (), 3: [], 4: Recursive (only when
  // [_offersRecursiveScan]), 5: Show subfolders (only when
  // [_offersSubfolderView]), 6: Open games on the secondary screen (only when
  // [_offersLaunchDisplay]).
  late int _totalGeneralItems;

  /// Index of the "Open games on secondary screen" row in the General tab.
  static const int _launchDisplayIndex = 6;

  /// Set once the display lookup finds a second screen; the row stays hidden
  /// (and out of the gamepad cycle) on single-screen devices.
  bool _hasSecondaryDisplay = false;

  /// This system's launch screen setting: true = secondary screen.
  bool _openOnSecondary = false;
  late List<GlobalKey> _generalItemKeys;
  late List<GlobalKey> _appearanceItemKeys;

  late SystemModel _system;

  // Focus nodes for arrow key navigation blocking
  late final FocusNode _headerCloseButtonFocusNode;
  late final FocusNode _footerCloseButtonFocusNode;
  late List<FocusNode> _coreItemFocusNodes;
  late List<FocusNode> _setDefaultButtonFocusNodes;
  List<MenuController> _menuControllers = [];
  List<FocusNode> _menuFocusNodes = [];
  final Map<int, List<FocusNode>> _menuCoresFocusNodes =
      {}; // index -> list of FocusNodes for cores
  int _openMenuIndex = -1; // Index of the open MenuAnchor, -1 if none

  @override
  void initState() {
    super.initState();

    // Initialize focus nodes for arrow key navigation blocking
    _headerCloseButtonFocusNode = FocusNode(skipTraversal: true);
    _footerCloseButtonFocusNode = FocusNode(skipTraversal: true);
    _coreItemFocusNodes = [];
    _setDefaultButtonFocusNodes = [];

    // Initialize the centered scroll controller
    _centeredScrollController = CenteredScrollController(
      centerPosition: 0.5, // Center towards the top of the viewport
    );

    // Initialize local system state
    _system = widget.system;
    // Recursive scan + subfolder view (items 4/5) only mean something for a
    // system that owns a ROM directory. Aggregate libraries ('all',
    // 'favorites', 'collections', a single collection) own none, and a
    // collection's id has no `app_systems` row for the setting to be written
    // against at all.
    _totalGeneralItems = _baseGeneralItems;

    _generalScrollController = ScrollController();
    _hiddenScrollController = ScrollController();
    _generalItemKeys = List.generate(
      _launchDisplayIndex + 1,
      (index) => GlobalKey(
        debugLabel:
            'general_item_${_system.folderName}_${index}_${identityHashCode(this)}',
      ),
    );

    _appearanceItemKeys = List.generate(
      2,
      (index) => GlobalKey(
        debugLabel:
            'appearance_item_${_system.folderName}_${index}_${identityHashCode(this)}',
      ),
    );

    _loadCores();
    _loadHiddenGames();
    _loadLaunchDisplay();
    _initializeGamepad();
  }

  /// Reads whether a second screen exists and this system's launch screen.
  /// Async, so the row (and its gamepad slot) appears once both are known.
  Future<void> _loadLaunchDisplay() async {
    final hasSecondary = await LaunchDisplayService.hasSecondaryDisplay();
    if (!hasSecondary) return;
    final display = await LaunchDisplayService.getForSystem(_system.folderName);
    if (!mounted) return;
    setState(() {
      _hasSecondaryDisplay = true;
      _openOnSecondary = display == LaunchDisplay.secondary;
      _totalGeneralItems = _baseGeneralItems + (_offersLaunchDisplay ? 1 : 0);
    });
  }

  /// General-tab rows that do not depend on the display lookup.
  int get _baseGeneralItems =>
      4 + (_offersRecursiveScan ? 1 : 0) + (_offersSubfolderView ? 1 : 0);

  /// Whether the General tab offers "Open games on secondary screen".
  ///
  /// Needs a second screen, and a real system with its own games: the virtual
  /// libraries aggregate other systems, whose own setting already applies.
  /// Tied to both scan rows being present too, because the General tab's
  /// gamepad indices are fixed (this row is always index 6).
  bool get _offersLaunchDisplay =>
      _hasSecondaryDisplay && _offersRecursiveScan && _offersSubfolderView;

  Future<void> _toggleOpenOnSecondary(bool value) async {
    setState(() => _openOnSecondary = value);
    try {
      await LaunchDisplayService.setForSystem(
        _system.folderName,
        value ? LaunchDisplay.secondary : null,
      );
    } catch (e) {
      _log.e('Saving the launch screen failed: $e');
      if (mounted) setState(() => _openOnSecondary = !value);
    }
  }

  @override
  void dispose() {
    _cleanupGamepad();
    _centeredScrollController.dispose();
    _generalScrollController.dispose();
    _hiddenScrollController.dispose();
    // Dispose focus nodes
    _headerCloseButtonFocusNode.dispose();
    _footerCloseButtonFocusNode.dispose();
    for (final node in _coreItemFocusNodes) {
      node.dispose();
    }
    for (final node in _setDefaultButtonFocusNodes) {
      node.dispose();
    }
    for (final node in _menuFocusNodes) {
      node.dispose();
    }
    for (final nodesList in _menuCoresFocusNodes.values) {
      for (final node in nodesList) {
        node.dispose();
      }
    }
    super.dispose();
  }

  /// Bridge so `part`/`extension` files can trigger a rebuild — `State.setState`
  /// is `@protected` and can't be invoked from an extension.
  void rebuild(VoidCallback fn) => setState(fn);

  Future<void> _toggleRecursiveScan(bool value) async {
    setState(() {
      _system = _system.copyWith(recursiveScan: value);
    });

    // 1. Save to DB
    await SystemRepository.setRecursiveScan(widget.system.id!, value);

    // 2. Trigger automatic scan (Silent)
    try {
      // Ensure we use the updated recursiveScan flag for the scan
      final systemToScan = widget.system.copyWith(recursiveScan: value);

      if (!mounted) return;
      // Refused during a user-data move (the setting is saved and applies at
      // the next scan): an empty result would read as "no changes found".
      if (refuseWhileUserDataMoves()) return;

      // Perform silent scan via provider
      final summary = await context
          .read<SqliteConfigProvider>()
          .rescanSystemSilent(systemToScan);

      // 3. Refresh current system's game list in the provider
      if (mounted) {
        // Refresh current system's game list
        context.read<SqliteDatabaseProvider>().loadGamesForSystem(
          systemToScan.folderName,
        );
      }

      if (mounted) {
        String message = 'Scan complete for ${widget.system.realName}';
        if (summary.hasChanges) {
          message += ': ';
          if (summary.added > 0) message += '${summary.added} added';
          if (summary.added > 0 && summary.removed > 0) message += ', ';
          if (summary.removed > 0) message += '${summary.removed} removed';
        } else {
          message += '. No changes found.';
        }

        AppNotification.showNotification(
          context,
          message,
          type: summary.hasChanges
              ? NotificationType.success
              : NotificationType.info,
          notificationId: 'system_scan_${widget.system.id}',
        );
      }
    } catch (e) {
      _log.e('Error during auto-scan: $e');
      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.errorScanningSystem
              .getString(context)
              .replaceFirst('{error}', e.toString()),
          type: NotificationType.error,
          notificationId: 'system_scan_${widget.system.id}',
        );
      }
    }
  }

  Future<void> _togglePreferFileName(bool value) async {
    setState(() => _system = _system.copyWith(preferFileName: value));
    await SystemRepository.setPreferFileName(widget.system.id!, value);
    if (mounted) {
      await context.read<SqliteConfigProvider>().refreshSystem(_system);
      if (!mounted) return;
      context.read<SqliteDatabaseProvider>().loadGamesForSystem(
        widget.system.folderName,
      );
      AppNotification.showNotification(
        context,
        value
            ? AppLocale.romFileNamesUsed.getString(context)
            : AppLocale.scrapedTitlesUsed.getString(context),
        type: NotificationType.info,
      );
    }
  }

  Future<void> _toggleSubfolderView(bool value) async {
    setState(() => _system = _system.copyWith(subfolderView: value));
    await SystemRepository.setSubfolderView(widget.system.id!, value);
    if (mounted) {
      await context.read<SqliteConfigProvider>().refreshSystem(_system);
      if (!mounted) return;
      context.read<SqliteDatabaseProvider>().loadGamesForSystem(
        widget.system.folderName,
      );
      AppNotification.showNotification(
        context,
        (value
                ? AppLocale.subfolderViewEnabled
                : AppLocale.subfolderViewDisabled)
            .getString(context),
        type: NotificationType.info,
      );
    }
  }

  Future<void> _toggleHideExtension(bool value) async {
    setState(() => _system = _system.copyWith(hideExtension: value));
    await SystemRepository.setHideExtension(widget.system.id!, value);
    if (mounted) {
      await context.read<SqliteConfigProvider>().refreshSystem(_system);
      if (!mounted) return;
      context.read<SqliteDatabaseProvider>().loadGamesForSystem(
        widget.system.folderName,
      );
      AppNotification.showNotification(
        context,
        (value ? AppLocale.gameExtensionsHidden : AppLocale.gameExtensionsShown)
            .getString(context),
        type: NotificationType.info,
      );
    }
  }

  Future<void> _toggleHideParentheses(bool value) async {
    setState(() => _system = _system.copyWith(hideParentheses: value));
    await SystemRepository.setHideParentheses(widget.system.id!, value);
    if (mounted) {
      await context.read<SqliteConfigProvider>().refreshSystem(_system);
      if (!mounted) return;
      context.read<SqliteDatabaseProvider>().loadGamesForSystem(
        widget.system.folderName,
      );
      AppNotification.showNotification(
        context,
        (value ? AppLocale.parenthesesHidden : AppLocale.parenthesesShown)
            .getString(context),
        type: NotificationType.info,
      );
    }
  }

  Future<void> _toggleHideBrackets(bool value) async {
    setState(() => _system = _system.copyWith(hideBrackets: value));
    await SystemRepository.setHideBrackets(widget.system.id!, value);
    if (mounted) {
      await context.read<SqliteConfigProvider>().refreshSystem(_system);
      if (!mounted) return;
      context.read<SqliteDatabaseProvider>().loadGamesForSystem(
        widget.system.folderName,
      );
      AppNotification.showNotification(
        context,
        (value ? AppLocale.bracketsHidden : AppLocale.bracketsShown).getString(
          context,
        ),
        type: NotificationType.info,
      );
    }
  }

  // ── General tab rows ──────────────────────────────────────────────────────

  /// Whether this system offers the "Recursive Scan" row — see
  /// [SystemFolderNames.recursiveScanExcluded] for the systems that don't.
  ///
  /// A single collection (`collection:<uuid>`) is synthesized rather than read
  /// from `app_systems`, so it never appears in that set and is ruled out on
  /// its own: there is no row to write the setting against.
  bool get _offersRecursiveScan =>
      !SystemFolderNames.recursiveScanExcluded.contains(_system.folderName) &&
      !SystemFolderNames.isCollection(_system.folderName);

  /// Whether this system offers the "Show Subfolders" row.
  ///
  /// The games list resolves the flag through the same
  /// [SystemFolderNames.subfolderViewExcluded] set, so offering the switch on
  /// an excluded system (the virtual aggregates, the music library, the
  /// installed-apps grid) would only ever write a value nothing reads.
  /// A synthesized collection is ruled out for the same reason as in
  /// [_offersRecursiveScan].
  bool get _offersSubfolderView =>
      !SystemFolderNames.subfolderViewExcluded.contains(_system.folderName) &&
      !SystemFolderNames.isCollection(_system.folderName);

  // ── Hidden games ──────────────────────────────────────────────────────────

  /// True for the virtual libraries ('all', 'favorites', 'collections' and a
  /// single `collection:<uuid>`), which aggregate other systems and therefore
  /// list every hidden game rather than their own.
  ///
  /// Scoping the hidden list to a collection's id would query `app_systems` for
  /// a row that does not exist, so the tab could only ever come up empty.
  bool get _isVirtualLibrarySystem =>
      SystemFolderNames.isAggregate(_system.folderName);

  /// System to scope the hidden list to, or null for the whole library.
  String? get _hiddenScopeSystemId =>
      _isVirtualLibrarySystem ? null : _system.id;

  /// Tab indices this system offers, in strip order. Single source of truth for
  /// the strip, the LB/RB cycle and the body switch.
  List<int> get _availableTabs => [
    0,
    // Emulators belong to a hardware system. An aggregate library has none of
    // its own, so the tab could only ever render empty.
    if (!SystemFolderNames.isAggregate(_system.folderName) &&
        !SystemFolderNames.isAndroidApps(_system.folderName))
      1,
    2,
    // Every system can hide: games from the game settings dialog, installed
    // apps from the Android board's options panel.
    3,
  ];

  /// Rows in the Hidden tab: one per hidden game, plus a final "unhide all"
  /// row once there is more than one game to restore.
  int get _totalHiddenItems =>
      _hiddenGames.length + (_hiddenGames.length > 1 ? 1 : 0);

  bool get _hasUnhideAllRow => _hiddenGames.length > 1;

  Future<void> _loadHiddenGames() async {
    try {
      final games = await GameRepository.getHiddenGames(
        systemId: _hiddenScopeSystemId,
      );
      if (!mounted) return;
      setState(() {
        _hiddenGames = games;
        _isLoadingHiddenGames = false;
        if (_hiddenIndex >= _totalHiddenItems) {
          _hiddenIndex = _totalHiddenItems > 0 ? _totalHiddenItems - 1 : 0;
        }
      });
    } catch (e) {
      _log.e('Error loading hidden games: $e');
      if (mounted) setState(() => _isLoadingHiddenGames = false);
    }
  }

  /// Restores a single game to its system's list.
  Future<void> _unhideGame(DatabaseGameModel game) async {
    final folderName = game.systemFolderName ?? _system.folderName;
    final displayName = game.realName ?? game.filename;
    // Nullable: not every widget tree provides it (tests, for one).
    final discoveryProvider = context.read<DiscoveryProvider?>();
    try {
      await GameRepository.setGameHidden(folderName, game.filename, false);
      // Told straight after the write, so closing the dialog during the
      // refreshes below can't leave the game off Discovery for the week.
      discoveryProvider?.markStale();
    } catch (e) {
      _log.e('Error unhiding ${game.filename}: $e');
      return;
    }

    await _loadHiddenGames();
    if (!mounted) return;
    await _refreshSystemAfterHiddenChange({folderName});
    if (!mounted) return;

    AppNotification.showNotification(
      context,
      AppLocale.gameUnhidden
          .getString(context)
          .replaceFirst('{name}', displayName),
      type: NotificationType.success,
    );
  }

  /// Restores every game listed in the tab.
  Future<void> _unhideAllGames() async {
    final affectedFolders = _hiddenGames
        .map((g) => g.systemFolderName ?? _system.folderName)
        .toSet();
    // Nullable: not every widget tree provides it (tests, for one).
    final discoveryProvider = context.read<DiscoveryProvider?>();
    try {
      final scopeId = _hiddenScopeSystemId;
      if (scopeId == null) {
        await GameRepository.unhideAllGames();
      } else {
        await GameRepository.unhideAllGamesForSystem(scopeId);
      }
      // Told straight after the write, as in [_unhideGame].
      discoveryProvider?.markStale();
    } catch (e) {
      _log.e('Error unhiding all games: $e');
      return;
    }

    await _loadHiddenGames();
    if (!mounted) return;
    await _refreshSystemAfterHiddenChange(affectedFolders);
    if (!mounted) return;

    AppNotification.showNotification(
      context,
      AppLocale.allGamesUnhidden.getString(context),
      type: NotificationType.success,
    );
  }

  /// Re-reads the systems whose libraries just changed size so their ROM count
  /// and game list catch up with the restored games.
  Future<void> _refreshSystemAfterHiddenChange(
    Set<String> affectedFolders,
  ) async {
    if (!mounted) return;
    final configProvider = context.read<SqliteConfigProvider>();
    final databaseProvider = context.read<SqliteDatabaseProvider>();

    for (final folderName in affectedFolders) {
      SystemModel? system = folderName == _system.folderName ? _system : null;
      if (system == null) {
        try {
          system = await SystemRepository.getSystemByFolderName(folderName);
        } catch (e) {
          _log.w('Hidden-games refresh: unknown system $folderName ($e)');
        }
      }
      if (system != null) {
        await configProvider.refreshSystem(system);
      }
      await databaseProvider.loadGamesForSystem(folderName);
      if (!mounted) return;
    }
  }

  void _scrollToHiddenSelected() {
    final key = _hiddenItemKeys[_hiddenIndex];
    if (key?.currentContext != null) {
      Scrollable.ensureVisible(
        key!.currentContext!,
        alignment: 0.5,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  void _scrollToSelected({bool animate = true}) {
    _centeredScrollController.scrollToIndex(
      _selectedIndex,
      immediate: !animate,
    );
  }

  void _scrollToGeneralSelected() {
    final key = _generalItemKeys[_generalIndex];
    if (key.currentContext != null) {
      Scrollable.ensureVisible(
        key.currentContext!,
        alignment: 0.5,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  void _scrollToAppearanceSelected() {
    final key = _appearanceItemKeys[_appearanceIndex];
    if (key.currentContext != null) {
      Scrollable.ensureVisible(
        key.currentContext!,
        alignment: 0.5,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  void _setSelectedAsDefault() {
    if (_totalEmulators == 0 || _selectedIndex >= _totalEmulators) return;

    final item = _displayItems[_selectedIndex];
    if (item is EmulatorAddItem) {
      _openCustomEmulatorForm();
    } else if (item is EmulatorCoreItem) {
      _setAsDefault(item.core);
    } else if (item is EmulatorStandaloneItem) {
      final isConfigured = Platform.isAndroid
          ? item.isInstalled
          : item.standalone.isConfigured;
      if (isConfigured) {
        _setStandaloneAsDefault(item.standalone);
      }
    } else if (item is EmulatorGroupedCoreItem) {
      // Check if disabled (using same logic as UI)
      final isDisabled = Platform.isAndroid
          ? !item.isInstalled
          : !item.retroArchConfigured;

      if (!isDisabled && _selectedIndex < _menuControllers.length) {
        _menuControllers[_selectedIndex].open();
      }
    }
  }

  void _closeDialog() {
    // Limpiar gamepad antes de cerrar
    if (_openMenuIndex != -1) {
      if (_openMenuIndex < _menuControllers.length) {
        _menuControllers[_openMenuIndex].close();
      }
      return;
    }
    _cleanupGamepad();
    Navigator.of(context).pop();
  }

  /// Loads the emulator list, selecting [selectUniqueId] when it is in it and
  /// the system default otherwise.
  Future<void> _loadCores({String? selectUniqueId}) async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      if (widget.system.id == null) {
        throw Exception('System ID is null');
      }

      // Fetch fresh system settings to ensure we have custom logos/settings
      try {
        final freshSystem = await SystemRepository.getSystemByFolderName(
          widget.system.folderName,
        );
        if (freshSystem != null) _system = freshSystem;
      } catch (e) {
        _log.w(
          'System not found in DB: ${widget.system.folderName}. Using passed model.',
        );
        _system = widget.system;
      }

      await autoConfigureLinuxEmulatorsForSystem(_system);

      // Load both cores and standalone emulators
      final cores = await EmulatorRepository.getCoresBySystemId(
        widget.system.id!,
      );
      final standalonesData =
          await EmulatorRepository.getStandaloneEmulatorsBySystemId(
            widget.system.id!,
          );
      final standalones = standalonesData
          .map((e) => StandaloneEmulatorModel.fromMap(e))
          .toList();

      // Setup grouped items for display
      final displayItems = <EmulatorListItem>[];

      // Check if RetroArch is configured (for desktop platforms)
      bool retroArchConfigured = false;
      String? retroArchPath;
      if (!Platform.isAndroid) {
        try {
          final detectedEmus =
              await EmulatorRepository.getUserDetectedEmulators();
          if (detectedEmus.containsKey('RetroArch')) {
            retroArchConfigured = true;
            retroArchPath = detectedEmus['RetroArch']?.path;
          }
        } catch (e) {
          _log.e('Error checking RetroArch configuration: $e');
        }
      }

      // Group cores by variant (Package name on Android, generic on Desktop)
      final groupedCores = <String, List<CoreEmulatorModel>>{};
      for (final core in cores) {
        String groupKey;
        if (Platform.isAndroid) {
          groupKey = core.androidPackageName ?? 'com.retroarch';

          // Heuristic fallback if package name is missing but uniqueId exists
          if (core.androidPackageName == null ||
              core.androidPackageName!.isEmpty) {
            final uid = core.uniqueId;
            if (uid.contains('.ra64.')) {
              groupKey = 'com.retroarch.aarch64';
            } else if (uid.contains('.ra32.')) {
              groupKey = 'com.retroarch.ra32';
            } else if (uid.contains('.ra.')) {
              groupKey = 'com.retroarch';
            }
          }
        } else {
          groupKey = 'RetroArch'; // Unified on desktop
        }

        if (!groupedCores.containsKey(groupKey)) {
          groupedCores[groupKey] = [];
        }
        groupedCores[groupKey]!.add(core);
      }

      // 1. Add grouped RetroArch entries
      groupedCores.forEach((groupKey, groupCores) {
        String groupName = 'RetroArch';
        if (groupKey == 'com.retroarch.aarch64') {
          groupName = 'RetroArch 64';
        } else if (groupKey == 'com.retroarch.ra32') {
          groupName = 'RetroArch 32';
        } else if (groupKey == 'com.retroarch.a' ||
            groupKey == 'com.retroarch.plus') {
          groupName = 'RetroArch Plus';
        }

        // Check if ANY core in this group is installed (on Android)
        bool isInstalled = groupCores.any((c) => c.isInstalled);

        displayItems.add(
          EmulatorGroupedCoreItem(
            groupName: groupName,
            packageName: groupKey,
            cores: groupCores,
            isInstalled: isInstalled,
            retroArchConfigured: retroArchConfigured,
            retroArchPath: retroArchPath,
          ),
        );
      });

      // 2. Add Standalone emulators
      for (final standalone in standalones) {
        final isInstalled = await standalone.isInstalled;
        displayItems.add(
          EmulatorStandaloneItem(standalone, isInstalled: isInstalled),
        );
      }

      if (!mounted) return;
      setState(() {
        _displayItems = [
          EmulatorAddItem(),
          ...groupEmulatorsByAvailability(
            displayItems,
            isAndroid: Platform.isAndroid,
          ),
        ];
        _emulatorActionIndex = 0;
        _totalEmulators = _displayItems.length; // Now strictly UI items

        // Find selected index based on default
        _selectedIndex = 0;

        // Strategy: find the item that corresponds to the default
        int foundIndex = -1;

        // We iterate _displayItems to find the match
        for (int i = 0; i < _displayItems.length; i++) {
          final item = _displayItems[i];

          if (item is EmulatorStandaloneItem) {
            if (item.standalone.isUserDefault == true) {
              foundIndex = i;
              break;
            }
          } else if (item is EmulatorGroupedCoreItem) {
            if (item.cores.any((c) => c.isDefault)) {
              foundIndex = i;
              break;
            }
          } else if (item is EmulatorCoreItem) {
            if (item.core.isDefault) {
              foundIndex = i;
              break;
            }
          }
        }

        final requested = _displayItems.indexWhere(
          (item) =>
              item is EmulatorStandaloneItem &&
              item.standalone.uniqueIdentifier == selectUniqueId,
        );
        if (requested != -1) foundIndex = requested;

        if (foundIndex != -1) {
          _selectedIndex = foundIndex;
        } else if (_displayItems.isNotEmpty) {
          for (int i = 0; i < _displayItems.length; i++) {
            if (_displayItems[i] is! EmulatorHeaderItem &&
                _displayItems[i] is! EmulatorAddItem) {
              _selectedIndex = i;
              break;
            }
          }
        }
      });

      // Update focus nodes for the new emulators list
      _updateFocusNodes();

      // Inicializar el controller después de cargar emulators
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _centeredScrollController.initialize(
          context: context,
          initialIndex: _selectedIndex,
          totalItems: _totalEmulators,
        );
        // Actualizar el total de items después de inicializar
        _centeredScrollController.updateTotalItems(_totalEmulators);
      });
    } catch (e, stackTrace) {
      _log.e('ERROR loading cores: $e');
      _log.e('StackTrace: $stackTrace');

      setState(() {
        _errorMessage = 'Error loading cores: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  /// Update focus nodes when cores list changes
  void _updateFocusNodes() {
    // Dispose old focus nodes
    for (final node in _coreItemFocusNodes) {
      node.dispose();
    }
    for (final node in _setDefaultButtonFocusNodes) {
      node.dispose();
    }

    // Create new focus nodes for both cores and standalones
    _coreItemFocusNodes = List.generate(
      _totalEmulators,
      (_) => FocusNode(skipTraversal: true),
    );
    _setDefaultButtonFocusNodes = List.generate(
      _totalEmulators,
      (_) => FocusNode(skipTraversal: true),
    );

    // Initialize MenuControllers and FocusNodes
    _menuControllers = List.generate(_totalEmulators, (_) => MenuController());
    _menuFocusNodes = List.generate(_totalEmulators, (_) => FocusNode());

    // Dispose and clear core focus nodes
    for (final nodesList in _menuCoresFocusNodes.values) {
      for (final node in nodesList) {
        node.dispose();
      }
    }
    _menuCoresFocusNodes.clear();

    // Create new focus nodes for cores within menu
    for (int i = 0; i < _displayItems.length; i++) {
      final item = _displayItems[i];
      if (item is EmulatorGroupedCoreItem) {
        _menuCoresFocusNodes[i] = List.generate(
          item.cores.length,
          (_) => FocusNode(),
        );
      }
    }
  }

  Future<void> _setAsDefault(CoreEmulatorModel core) async {
    try {
      if (widget.system.id == null) {
        throw Exception('System ID is null');
      }

      await EmulatorRepository.setDefaultCore(
        widget.system.id!,
        core.uniqueId,
        core.osId,
      );

      // Reload cores to refresh UI and grouping
      await _loadCores();

      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.coreSetAsDefault
              .getString(context)
              .replaceFirst('{name}', core.name),
          type: NotificationType.success,
        );
      }
    } catch (e, stackTrace) {
      _log.e('Error setting default core: $e');
      _log.e('   Stack trace: $stackTrace');

      // Show user-friendly error message
      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.errorSettingDefault
              .getString(context)
              .replaceFirst('{name}', core.name),
          type: NotificationType.error,
        );
      }
    }
  }

  Future<void> _setStandaloneAsDefault(
    StandaloneEmulatorModel standalone,
  ) async {
    try {
      if (widget.system.id == null) {
        throw Exception('System ID is null');
      }

      await EmulatorRepository.setDefaultStandaloneEmulator(
        widget.system.id!,
        standalone.uniqueIdentifier,
      );

      // Reload cores to refresh UI and grouping
      await _loadCores();

      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.coreSetAsDefault
              .getString(context)
              .replaceFirst('{name}', standalone.name),
          type: NotificationType.success,
        );
      }
    } catch (e, stackTrace) {
      _log.e('Error setting default standalone emulator: $e');
      _log.e('   Stack trace: $stackTrace');

      // Show user-friendly error message
      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.errorSettingDefault
              .getString(context)
              .replaceFirst('{name}', standalone.name),
          type: NotificationType.error,
        );
      }
    }
  }

  /// Opens the custom emulator form: empty to add one, or on [standalone] to
  /// edit or delete it.
  Future<void> _openCustomEmulatorForm([
    StandaloneEmulatorModel? standalone,
  ]) async {
    if (_isLoading || _system.id == null) return;
    CustomEmulatorModel? existing;
    if (standalone != null) {
      final custom = await EmulatorRepository.getCustomEmulators(
        _system.folderName,
      );
      existing = custom
          .where((e) => e.uniqueId == standalone.uniqueIdentifier)
          .firstOrNull;
      if (existing == null || !mounted) return;
    }

    final result = await CustomEmulatorDialog.show(
      context,
      system: _system,
      existing: existing,
    );
    if (result == null || !mounted) return;

    await _loadCores(selectUniqueId: result.emulator.uniqueId);
    if (!mounted) return;
    AppNotification.showNotification(
      context,
      (result.deleted
              ? AppLocale.customEmulatorDeleted
              : AppLocale.customEmulatorSaved)
          .getString(context)
          .replaceFirst('{name}', result.emulator.name),
      type: NotificationType.success,
    );
  }

  Future<void> _configureStandalonePath(
    StandaloneEmulatorModel standalone,
  ) async {
    try {
      // Determine executable extension based on platform
      final extension = Platform.isWindows ? 'exe' : null;

      final selectedPath = Platform.isLinux
          ? await TvDirectoryPicker.showExecutablePicker(context)
          : (await FilePicker.pickFile(
              dialogTitle: AppLocale.selectEmulatorExecutable
                  .getString(context)
                  .replaceFirst('{name}', standalone.name),
              type: extension != null ? FileType.custom : FileType.any,
              allowedExtensions: extension != null ? [extension] : null,
              windowsOptions: const WindowsOptions(lockParentWindow: true),
            ))?.path;

      if (selectedPath == null) return;

      // Verify file exists
      bool exists = false;
      if (Platform.isMacOS && selectedPath.endsWith('.app')) {
        exists = await Directory(selectedPath).exists();
      } else {
        exists = await File(selectedPath).exists();
      }

      if (!exists) {
        if (mounted) {
          AppNotification.showNotification(
            context,
            AppLocale.selectedFileNotExist.getString(context),
            type: NotificationType.error,
          );
        }
        return;
      }

      // Save path to database
      await EmulatorRepository.setStandaloneEmulatorPath(
        standalone.uniqueIdentifier,
        Platform.isLinux
            ? TvDirectoryPicker.persistedExecutablePath(selectedPath)
            : selectedPath,
      );

      // Reload the full dialog to update UI (same as RetroArch)
      await _loadCores();

      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.emulatorPathConfigured
              .getString(context)
              .replaceFirst('{name}', standalone.name),
          type: NotificationType.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.errorConfiguringPath
              .getString(context)
              .replaceFirst('{error}', e.toString()),
          type: NotificationType.error,
        );
      }
    }
  }

  /// Configure RetroArch executable path on desktop platforms
  Future<void> _configureRetroArchPath() async {
    try {
      final selectedPath = Platform.isLinux
          ? await TvDirectoryPicker.showExecutablePicker(context)
          : (await FilePicker.pickFile(
              type: Platform.isWindows ? FileType.custom : FileType.any,
              allowedExtensions: Platform.isWindows ? ['exe'] : null,
              dialogTitle: AppLocale.selectRetroArchExe.getString(context),
            ))?.path;

      if (selectedPath == null) return;

      // Verify the file exists
      bool exists = false;
      if (Platform.isMacOS && selectedPath.endsWith('.app')) {
        exists = await Directory(selectedPath).exists();
      } else {
        exists = await File(selectedPath).exists();
      }

      if (!exists) {
        if (mounted) {
          AppNotification.showNotification(
            context,
            AppLocale.selectedFileNotExist.getString(context),
            type: NotificationType.error,
          );
        }
        return;
      }

      // Save RetroArch path
      await EmulatorRepository.saveDetectedEmulatorPath(
        emulatorName: 'RetroArch',
        emulatorPath: Platform.isLinux
            ? TvDirectoryPicker.persistedExecutablePath(selectedPath)
            : selectedPath,
      );

      // Refresh the dialog to update UI
      await _loadCores();

      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.retroArchPathConfigured.getString(context),
          type: NotificationType.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AppNotification.showNotification(
          context,
          AppLocale.errorConfiguringRetroArchPath
              .getString(context)
              .replaceFirst('{error}', e.toString()),
          type: NotificationType.error,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final radii = theme.extension<CornerRadii>() ?? CornerRadii.m();
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: EdgeInsets.symmetric(horizontal: 16.r, vertical: 16.r),
      child: NeoGlassRim(
        cornerRadius: radii.radiusExternalRadius,
        child: Container(
          constraints: BoxConstraints(maxWidth: 640.r, maxHeight: 480.r),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            borderRadius: radii.radiusExternal,
            border: Border.all(
              color: theme.colorScheme.outline.withValues(alpha: 0.1),
            ),
            boxShadow: [
              BoxShadow(
                color: theme.colorScheme.shadow.withValues(alpha: 0.5),
                blurRadius: 10.r,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: radii.radiusExternal,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildHeader(),
                _buildTabsHeader(),
                Expanded(
                  child: _currentTab == 0
                      ? _buildGeneralTab()
                      : _currentTab == 1
                      ? (_isLoading
                            ? _buildLoadingState()
                            : _errorMessage != null
                            ? _buildErrorState()
                            : _buildEmulatorsTab())
                      : _currentTab == 2
                      ? _buildAppearanceTab()
                      : _buildHiddenGamesTab(),
                ),
                _buildFooter(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
