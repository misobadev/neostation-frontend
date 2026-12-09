import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:path/path.dart' as path;
import 'package:provider/provider.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/utils/gamepad_nav.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/repositories/system_repository.dart';
import 'package:neostation/services/permission_service.dart';
import 'package:neostation/services/hakux_saf_save_service.dart';
import 'package:neostation/services/user_data_location_service.dart';
import 'package:neostation/widgets/custom_notification.dart' as custom;
import 'package:neostation/widgets/tv_directory_picker.dart';
import 'package:neostation/widgets/core_footer.dart';
import 'package:neostation/widgets/neo_glass.dart';
import 'package:neostation/widgets/confirm_action_dialog.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/gamepad/gamepad_navigation_manager.dart';
import 'package:neostation/utils/custom_folder_upload_prompt.dart';
import 'package:neostation/themes/corner_radii.dart';

import '../../app_screen.dart';
import 'custom_save_folders_panel.dart';
import 'neo_sync_shared.dart';
import '../../../utils/auto_folder_upload_notice.dart';

/// Full-screen Custom Save Folders view.
///
/// Lets the user configure per-emulator custom save folders (ARMSX2, DuckStation,
/// ...). Folder selection runs on this view (which survives Android
/// backgrounding while the SAF picker is open), and each configured folder can
/// be re-synced or removed. Replaces the inline panel with its own navigation
/// layer.
/// What a standalone folder's upload that went through says: what it
/// uploaded and found in sync, then, when there are any, the memory cards
/// left for a game's next launch (never synced from here) and the saves left
/// for their game's next launch, which takes the cloud's copy.
@visibleForTesting
String customFolderUploadedMessage(
  BuildContext context, {
  required int uploaded,
  required int skipped,
  required int cardsLeftForLaunch,
  required int savesLeftForLaunch,
}) => [
  AppLocale.customFolderUploadComplete
      .getString(context)
      .replaceFirst('{uploaded}', '$uploaded')
      .replaceFirst('{skipped}', '$skipped'),
  if (cardsLeftForLaunch > 0)
    AppLocale.customFolderUploadLeftForLaunch
        .getString(context)
        .replaceFirst('{left}', '$cardsLeftForLaunch'),
  if (savesLeftForLaunch > 0)
    AppLocale.customFolderUploadSavesLeftForLaunch
        .getString(context)
        .replaceFirst('{left}', '$savesLeftForLaunch'),
].join('\n');

class CustomSaveFoldersView extends StatefulWidget {
  final VoidCallback onBack;

  /// Called once a folder is saved, in place of NeoSync's upload of it. Set
  /// when another provider owns save sync (RomM): its folders are for that
  /// provider, and uploading them to NeoSync would put the saves in a second
  /// cloud the user didn't choose.
  final Future<void> Function(
    String system,
    String emulatorSlug,
    String folderPath,
  )?
  onConfigured;

  const CustomSaveFoldersView({
    super.key,
    required this.onBack,
    this.onConfigured,
    this.embedded = false,
  });

  /// Shown inside the NeoSync dashboard's panel, beside its sidebar: no room
  /// left for the top dock, which the panel already clears.
  final bool embedded;

  @override
  State<CustomSaveFoldersView> createState() => _CustomSaveFoldersViewState();
}

class _CustomSaveFoldersViewState extends State<CustomSaveFoldersView> {
  static final _log = LoggerService.instance;

  late GamepadNavigation _gamepadNav;

  List<SystemModel> _systems = [];
  List<(String, String, String)> _configured = [];
  bool _syncing = false;

  /// Counting a picked folder before asking to upload it.
  bool _checking = false;
  int _selectedFolderIndex = 0;

  @override
  void initState() {
    super.initState();
    _load();
    _initializeGamepad();
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer('neo_sync_custom_folders');
    _gamepadNav.dispose();
    super.dispose();
  }

  void _initializeGamepad() {
    _gamepadNav = GamepadNavigation(
      onNavigateUp: (isRepeat) => _navigateFolders(-1),
      onNavigateDown: (isRepeat) => _navigateFolders(1),
      onPreviousTab: () => AppNavigation.previousTab(),
      onNextTab: () => AppNavigation.nextTab(),
      onBack: () {
        if (mounted) widget.onBack();
      },
      onSelectItem: _openConfigDialog,
      onSelectButton: _handleSelectFolder,
      onFavorite: _openConfigDialog,
      onXButton: _stopUpload,
      onSettings: () {},
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        'neo_sync_custom_folders',
        // In the NeoSync dashboard's panel the sidebar's menu keeps the
        // D-pad until the panel is entered: slot in beneath it.
        background: widget.embedded,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  void _navigateFolders(int delta) {
    if (_configured.isEmpty) return;
    final newIndex =
        (_selectedFolderIndex + delta + _configured.length) %
        _configured.length;
    if (mounted) setState(() => _selectedFolderIndex = newIndex);
  }

  /// Select (View) asks for confirmation, then deletes the focused configured
  /// folder; the list is empty-only so it becomes a no-op when there is nothing
  /// configured.
  Future<void> _handleSelectFolder() async {
    if (_checking) return;
    if (_configured.isEmpty) {
      _openConfigDialog();
      return;
    }
    final (system, slug, _) = _configured[_selectedFolderIndex];

    _gamepadNav.deactivate();
    final confirmed = await ConfirmActionDialog.show(
      context,
      title: AppLocale.removeCustomFolder.getString(context),
      body: AppLocale.removeCustomFolderConfirm.getString(context),
      confirmLabel: AppLocale.removeCustomFolder.getString(context),
      cancelLabel: AppLocale.cancel.getString(context),
      icon: Symbols.delete_forever_rounded,
    );
    // No activate() here: the prompt's layer hands the controller back when the
    // prompt is disposed. Activating on its return, during the prompt's exit
    // animation, left this view live alongside it.

    if (confirmed != true) return;
    await _removeFolder(system, slug);
  }

  Future<void> _load() async {
    try {
      final systems = await SystemRepository.getAllSystems();
      final withEmulators = systems
          .where((s) => s.neosync.sync || s.folderName.isNotEmpty)
          .toList();
      if (mounted) setState(() => _systems = withEmulators);
    } catch (e) {
      // Non-fatal.
    }
    await _loadConfigured();
  }

  Future<void> _loadConfigured() async {
    try {
      final configured = await NeoSyncSaveFolderRepository.getAllEntries();
      if (mounted) {
        setState(() {
          _configured = configured;
          if (_selectedFolderIndex >= configured.length) {
            _selectedFolderIndex = configured.isEmpty
                ? 0
                : configured.length - 1;
          }
        });
      }
    } catch (e) {
      // ignore
    }
  }

  Future<void> _selectFolderFor(String system, String emulatorSlug) async {
    _log.i('CustomSaveFolder: picker start for $system / $emulatorSlug');
    try {
      String? selected;
      String? safTreeUri;
      // A folder from another provider has no path the upload can read.
      var unusable = false;
      if (Platform.isAndroid) {
        final isTV = await PermissionService.isTelevision();
        if (!mounted) return;

        if (isTV && !HakuXSafSaveService.isHakuXEmulator(emulatorSlug)) {
          selected = await TvDirectoryPicker.show(context);
        } else {
          try {
            final uri =
                emulatorSlug == HakuXSafSaveService.debugEmulatorUniqueId
                ? await PermissionService.requestHakuXFolderAccess(debug: true)
                : emulatorSlug == HakuXSafSaveService.emulatorUniqueId
                ? await PermissionService.requestHakuXFolderAccess(debug: false)
                : await PermissionService.requestFolderAccess();
            if (uri != null) {
              final rawUri = uri.toString();
              if (HakuXSafSaveService.isHakuXEmulator(emulatorSlug) &&
                  HakuXSafSaveService.isSaveTreeUriForEmulator(
                    rawUri,
                    emulatorSlug,
                  )) {
                safTreeUri = rawUri;
                selected = await HakuXSafSaveService.configure(rawUri);
                unusable = selected == null;
              } else if (HakuXSafSaveService.isHakuXEmulator(emulatorSlug)) {
                unusable = true;
              } else {
                // The folder as picked, not the user-data resolver's choice.
                selected = UserDataLocationService.safUriToRealPath(rawUri);
                unusable = selected == null;
              }
            }
          } on PlatformException catch (e) {
            if (e.code == 'PICKER_FAILED' &&
                !HakuXSafSaveService.isHakuXEmulator(emulatorSlug) &&
                mounted) {
              selected = await TvDirectoryPicker.show(context);
            } else if (e.code == 'PICKER_FAILED') {
              unusable = true;
            }
          }
        }
      } else {
        // Desktop: the SAF picker above is Android-only and returns null
        // elsewhere, which closed the dialog without opening anything (#609).
        // pickDirectory falls back to the in-app browser where no XDG portal
        // exists (SteamOS Game Mode).
        selected = await TvDirectoryPicker.pickDirectory(
          context,
          dialogTitle: AppLocale.selectFolder.getString(context),
        );
      }

      if (selected == null || !mounted) {
        if (unusable && mounted) {
          custom.AppNotification.showNotification(
            context,
            AppLocale.wizardFolderNotUsable.getString(context),
            type: custom.NotificationType.error,
          );
        }
        return;
      }
      selected = selected.replaceFirst(RegExp(r'[\\/]+$'), '');
      final String folderPath = selected;
      if (!Directory(folderPath).existsSync()) {
        if (mounted) {
          custom.AppNotification.showNotification(
            context,
            AppLocale.customSaveFolderInvalid.getString(context),
            type: custom.NotificationType.error,
          );
        }
        return;
      }

      // NeoSync uploads everything in the folder, and once it is saved,
      // opening its system uploads it again without asking: so ask first, and
      // save nothing if the answer is no. RomM uploads only the saves of games
      // linked to it, so its hand-over doesn't ask.
      if (widget.onConfigured == null && !await _confirmUpload(folderPath)) {
        return;
      }

      await NeoSyncSaveFolderRepository.saveFolder(
        system,
        emulatorSlug,
        folderPath,
        safTreeUri: safTreeUri,
      );
      await _loadConfigured();

      if (!mounted) return;
      final onConfigured = widget.onConfigured;
      if (onConfigured != null) {
        await onConfigured(system, emulatorSlug, folderPath);
        return;
      }

      if (!mounted) return;
      final provider = context.read<NeoSyncProvider>();
      if (mounted) setState(() => _syncing = true);

      // Surface the upload progress in the app's global notification center
      // (header bell), updating the same notification in place as it runs.
      const notificationId = 'custom_save_folder_upload';
      final folderLabel = path.basename(folderPath);
      custom.AppNotification.showNotification(
        context,
        AppLocale.uploadingCustomFolder
            .getString(context)
            .replaceFirst('{folder}', folderLabel),
        type: custom.NotificationType.info,
        notificationId: notificationId,
        progress: 0,
        ongoing: true,
      );

      try {
        void listener() {
          if (!mounted) return;
          custom.AppNotification.showNotification(
            context,
            AppLocale.uploadingCustomFolder
                .getString(context)
                .replaceFirst('{folder}', folderLabel),
            type: custom.NotificationType.info,
            notificationId: notificationId,
            progress: provider.syncProgress,
            ongoing: true,
          );
        }

        provider.addListener(listener);
        final CustomFolderUploadOutcome outcome;
        try {
          outcome = await provider.syncCustomSaveFolder(system, emulatorSlug);
        } finally {
          provider.removeListener(listener);
        }

        if (!mounted) return;
        void show(String message, custom.NotificationType type) {
          custom.AppNotification.showNotification(
            context,
            message,
            type: type,
            notificationId: notificationId,
            progress: 1,
          );
        }

        // Only an upload that ran reports this folder's numbers: a busy or
        // failed one says so instead of showing another sync's counts.
        switch (outcome) {
          case CustomFolderUploadOutcome.busy:
            show(
              AppLocale.neoSyncSynchronizing.getString(context),
              custom.NotificationType.info,
            );
          case CustomFolderUploadOutcome.notSignedIn:
            show(
              AppLocale.neoSyncNotConnected.getString(context),
              custom.NotificationType.error,
            );
          case CustomFolderUploadOutcome.quotaExceeded:
            show(
              AppLocale.neoSyncQuotaExceeded.getString(context),
              custom.NotificationType.error,
            );
          case CustomFolderUploadOutcome.noFolder:
          case CustomFolderUploadOutcome.failed:
            show(
              AppLocale.customFolderUploadFailed.getString(context),
              custom.NotificationType.error,
            );
          case CustomFolderUploadOutcome.uploaded:
            // Went through: the automatic upload's failure entry is stale.
            clearAutoFolderUploadNotice(system, emulatorSlug);
            show(
              customFolderUploadedMessage(
                context,
                uploaded: provider.uploadedFiles,
                skipped: provider.skippedFiles,
                cardsLeftForLaunch: provider.leftForLaunchFiles,
                savesLeftForLaunch: provider.savesLeftForLaunchFiles,
              ),
              custom.NotificationType.success,
            );
          case CustomFolderUploadOutcome.cancelled:
            show(
              AppLocale.customFolderUploadStopped
                  .getString(context)
                  .replaceFirst('{uploaded}', '${provider.uploadedFiles}'),
              custom.NotificationType.info,
            );
          case CustomFolderUploadOutcome.empty:
            clearAutoFolderUploadNotice(system, emulatorSlug);
            // Nothing to upload: an empty folder, or one NeoStation can't list.
            // Without All files access, say how to grant it.
            final needsAllFilesAccess =
                !await PermissionService.hasAllFilesAccess();
            if (!mounted) return;
            final allFilesHint = needsAllFilesAccess
                ? '\n${AppLocale.userDataFolderGrantAllFiles.getString(context)}'
                : '';
            show(
              '${AppLocale.neoSyncNoSave.getString(context)}$allFilesHint',
              custom.NotificationType.info,
            );
        }
      } finally {
        if (mounted) setState(() => _syncing = false);
      }
    } catch (e, st) {
      _log.e(
        'CustomSaveFolder: error in _selectFolderFor',
        error: e,
        stackTrace: st,
      );
      if (mounted) {
        custom.AppNotification.showNotification(
          context,
          AppLocale.customFolderUploadFailed.getString(context),
          type: custom.NotificationType.error,
        );
      }
    }
  }

  /// Shows what uploading [folderPath] to NeoSync would send (file count and
  /// size, with a warning when it doesn't look like a save folder) and asks
  /// whether to go ahead. An empty folder doesn't ask: there's nothing to
  /// send, and the upload reports that itself.
  Future<bool> _confirmUpload(String folderPath) async {
    final provider = context.read<NeoSyncProvider>();
    // Counting a large folder, and fetching the quota, can take a while: the
    // view takes no Configure or Remove meanwhile, or a second prompt could
    // open alongside the first.
    setState(() => _checking = true);
    final SaveFolderSummary summary;
    try {
      summary = await summariseSaveFolderInBackground(folderPath);
      if (!mounted || summary.files == 0) return mounted;
      // Fresh each time: an upload since the last refresh used up space.
      try {
        await provider.loadQuota().timeout(const Duration(seconds: 5));
      } catch (_) {
        // The last known quota (or none) then decides the warning.
      }
      if (!mounted) return false;
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    final quota = provider.quota;
    final freeBytes = quota == null || quota.totalQuota <= 0
        ? null
        : quota.totalQuota - quota.usedQuota;

    _gamepadNav.deactivate();
    final confirmed = await ConfirmActionDialog.show(
      context,
      title: AppLocale.customSaveFoldersTitle.getString(context),
      body: customFolderUploadPrompt(
        summary: summary,
        folderLabel: path.basename(folderPath),
        freeBytes: freeBytes,
        text: (key) => key.getString(context),
      ),
      confirmLabel: AppLocale.upload.getString(context),
      cancelLabel: AppLocale.cancel.getString(context),
      icon: Symbols.cloud_upload_rounded,
    );
    // The prompt's layer hands the controller back when it closes.
    return confirmed;
  }

  /// Stop (X): ends the running upload before its next file.
  void _stopUpload() {
    if (!_syncing) return;
    context.read<NeoSyncProvider>().cancelCustomFolderUpload();
  }

  Future<void> _removeFolder(String system, String emulatorSlug) async {
    await HakuXSafSaveService.removeConfiguration(system, emulatorSlug);
    await NeoSyncSaveFolderRepository.removeFolder(system, emulatorSlug);
    await _loadConfigured();
  }

  Future<void> _openConfigDialog() async {
    if (_checking) return;
    // The dialogue's own layer takes the controller from this view and hands
    // it back when it closes. It is pushed after the dialogue's first frame, so
    // let go of the controller now rather than share that frame's presses.
    _gamepadNav.deactivate();
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => CustomSaveFoldersDialog(
        systems: _systems,
        isSyncing: _syncing,
        onSelectFolder: (system, slug) => _selectFolderFor(system, slug),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy = _syncing;

    return Padding(
      padding: widget.embedded
          ? EdgeInsets.zero
          : EdgeInsets.only(top: 52.r, left: 8.r, right: 8.r, bottom: 8.r),
      child: Column(
        children: [
          NeoSyncSectionHeader(
            icon: Symbols.folder_special_rounded,
            title: AppLocale.customSaveFoldersTitle.getString(context),
            subtitle: AppLocale.customFoldersSubtitle.getString(context),
            trailing: Container(
              padding: EdgeInsets.symmetric(horizontal: 6.r, vertical: 2.r),
              decoration: BoxDecoration(
                color: theme.colorScheme.secondary,
                borderRadius: BorderRadius.circular(6.r),
              ),
              child: Text(
                AppLocale.foldersConfigured
                    .getString(context)
                    .replaceFirst('{count}', '${_configured.length}'),
                style: TextStyle(
                  fontSize: 8.r,
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.onSecondary,
                ),
              ),
            ),
          ),
          SizedBox(height: 8.r),
          Expanded(
            child: NeoGlassRim(
              cornerRadius: (theme.extension<CornerRadii>() ?? CornerRadii.m())
                  .radiusExternalRadius,
              child: Container(
                padding: EdgeInsets.all(12.r),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius:
                      (theme.extension<CornerRadii>() ?? CornerRadii.m())
                          .radiusExternal,
                  border: Border.all(
                    color: theme.colorScheme.outline.withValues(alpha: 0.15),
                  ),
                ),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(height: 8.r),
                      Text(
                        AppLocale.customSaveFolderConfiguredList.getString(
                          context,
                        ),
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                          fontSize: 11.r,
                        ),
                      ),
                      SizedBox(height: 6.r),
                      if (_configured.isEmpty)
                        Padding(
                          padding: EdgeInsets.all(12.r),
                          child: Center(
                            child: Column(
                              children: [
                                Icon(
                                  Symbols.folder_special_rounded,
                                  size: 40.r,
                                  color: theme.colorScheme.onSurface.withValues(
                                    alpha: 0.4,
                                  ),
                                ),
                                SizedBox(height: 8.r),
                                Text(
                                  AppLocale.noCustomFoldersConfigured.getString(
                                    context,
                                  ),
                                  style: TextStyle(
                                    fontSize: 12.r,
                                    color: theme.colorScheme.onSurface
                                        .withValues(alpha: 0.6),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      else
                        for (var i = 0; i < _configured.length; i++) ...[
                          Padding(
                            padding: EdgeInsets.only(bottom: 6.r),
                            child: NeoGlassRim(
                              cornerRadius:
                                  (theme.extension<CornerRadii>() ??
                                          CornerRadii.m())
                                      .radiusInternalRadius,
                              child: Container(
                                padding: EdgeInsets.all(8.r),
                                decoration: BoxDecoration(
                                  color: i == _selectedFolderIndex
                                      ? theme.colorScheme.onSurface
                                      : theme
                                            .colorScheme
                                            .surfaceContainerHighest
                                            .withValues(alpha: 0.16),
                                  borderRadius:
                                      (theme.extension<CornerRadii>() ??
                                              CornerRadii.m())
                                          .radiusInternal,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '${_configured[i].$1} / ${_configured[i].$2}',
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 10.r,
                                                  color:
                                                      i == _selectedFolderIndex
                                                      ? theme
                                                            .colorScheme
                                                            .surface
                                                      : theme
                                                            .colorScheme
                                                            .onSurface,
                                                ),
                                          ),
                                          SizedBox(height: 2.r),
                                          Text(
                                            _configured[i].$3,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                                  fontSize: 9.r,
                                                  fontFamily: 'monospace',
                                                  color:
                                                      i == _selectedFolderIndex
                                                      ? theme
                                                            .colorScheme
                                                            .surface
                                                            .withValues(
                                                              alpha: 0.7,
                                                            )
                                                      : theme
                                                            .colorScheme
                                                            .onSurface
                                                            .withValues(
                                                              alpha: 0.7,
                                                            ),
                                                ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          SizedBox(height: 6.r),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              // While an upload runs, Configure and Delete can't be used;
              // Stop takes their place.
              if (busy) ...[
                GamepadControl(
                  label: AppLocale.stop.getString(context),
                  iconPath: 'assets/images/gamepad/Xbox_X_button.png',
                  onTap: _stopUpload,
                  textColor: theme.colorScheme.onTertiaryFixed,
                  backgroundColor: theme.colorScheme.tertiaryFixed,
                ),
                SizedBox(width: 8.r),
              ] else ...[
                GamepadControl(
                  label: AppLocale.customSaveFolderConfigure.getString(context),
                  iconPath: 'assets/images/gamepad/Xbox_Y_button.png',
                  onTap: _checking ? null : _openConfigDialog,
                  textColor: theme.colorScheme.onTertiaryFixed,
                  backgroundColor: theme.colorScheme.tertiaryFixed,
                ),
                SizedBox(width: 8.r),
                GamepadControl(
                  label: AppLocale.delete.getString(context),
                  iconPath: 'assets/images/gamepad/Xbox_View_button.png',
                  onTap: _checking ? null : () => _handleSelectFolder(),
                  textColor: theme.colorScheme.onTertiaryFixed,
                  backgroundColor: theme.colorScheme.tertiaryFixed,
                ),
                SizedBox(width: 8.r),
              ],
              NeoSyncBackButton(onTap: () => widget.onBack()),
            ],
          ),
        ],
      ),
    );
  }
}
