part of '../sqlite_config_provider.dart';

/// Trivial configuration mutators for [SqliteConfigProvider].
///
/// Each method writes a single field to the in-memory [ConfigModel], persists it
/// via [SqliteConfigService], and notifies listeners (some also push the value to
/// the secondary display). A failed save puts the field back
/// (`_saveOrRevert`). Extracted verbatim from the host, which retains the
/// class declaration, all state, and the scan/secondary-display orchestration.
extension SqliteConfigMutators on SqliteConfigProvider {
  /// Updates the entire list of ROM folders and triggers a configuration save.
  Future<void> updateRomFolders(List<String> romFolders) async {
    final previous = _config;
    _config = _config.copyWith(
      romFolders: romFolders,
      lastScan: DateTime.now(),
    );
    await _saveOrRevert(previous);
    _notify();
  }

  /// Convenience method to update the primary ROM folder.
  Future<void> updateRomFolder(String path) async {
    if (_config.romFolders.isNotEmpty) {
      final newList = List<String>.from(_config.romFolders);
      newList[0] = path;
      await updateRomFolders(newList);
    } else {
      await addRomFolder(path);
    }
  }

  /// Updates the preferred UI layout mode for game lists.
  Future<void> updateGameViewMode(String gameViewMode) async {
    final previous = _config;
    _config = _config.copyWith(gameViewMode: gameViewMode);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the preferred UI layout mode for system carousels/grids.
  Future<void> updateSystemViewMode(String systemViewMode) async {
    final previous = _config;
    _config = _config.copyWith(systemViewMode: systemViewMode);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the preferred grid column density for the systems grid.
  Future<void> updateSystemGridColumns(String systemGridColumns) async {
    final previous = _config;
    _config = _config.copyWith(systemGridColumns: systemGridColumns);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the preferred grid column density for the Discovery board.
  Future<void> updateDiscoveryGridColumns(String discoveryGridColumns) async {
    final previous = _config;
    _config = _config.copyWith(discoveryGridColumns: discoveryGridColumns);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the Discovery board layout ('grid' or 'carousel').
  Future<void> updateDiscoveryViewMode(String discoveryViewMode) async {
    final previous = _config;
    _config = _config.copyWith(discoveryViewMode: discoveryViewMode);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the preferred grid column density for the Android apps board.
  Future<void> updateAndroidGridColumns(String androidGridColumns) async {
    final previous = _config;
    _config = _config.copyWith(androidGridColumns: androidGridColumns);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the preferred grid column density for the games grid.
  Future<void> updateGameGridColumns(String gameGridColumns) async {
    final previous = _config;
    _config = _config.copyWith(gameGridColumns: gameGridColumns);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the preferred List view text and row size.
  Future<void> updateGameListSize(String gameListSize) async {
    final normalized = const {'S', 'M', 'L', 'XL'}.contains(gameListSize)
        ? gameListSize
        : 'S';
    if (_config.gameListSize == normalized) return;

    final previous = _config;
    _config = _config.copyWith(gameListSize: normalized);
    final applied = _config;
    // Publish first so the open game screen updates on the same input event;
    // serialize writes so rapid size changes cannot persist out of order.
    _notify();
    final save = _pendingGameListSizeSave.then(
      (_) => _saveOrRevert(previous, applied: applied),
    );
    _pendingGameListSizeSave = save.catchError((_) {});
    await save;
  }

  /// Updates the preferred card style for the game carousel ('fanart' or 'box').
  Future<void> updateGameCarouselCardStyle(String cardStyle) async {
    final previous = _config;
    _config = _config.copyWith(gameCarouselCardStyle: cardStyle);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Toggles the application's fullscreen state.
  Future<void> updateIsFullscreen(bool value) async {
    final previous = _config;
    _config = _config.copyWith(isFullscreen: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Persists the user's ES-DE application folder path (used by ES-DE import
  /// and read-time fallback artwork resolution).
  Future<void> updateEsdeFolderPath(String path) async {
    final previous = _config;
    _config = _config.copyWith(esdeFolderPath: path);
    await _saveOrRevert(previous);
    _notify();
  }

  Future<void> updateHideRecentCard(bool value) async {
    final previous = _config;
    _config = _config.copyWith(hideRecentCard: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Shows or hides the Search card on the systems screen.
  Future<void> updateHideSearchCard(bool value) async {
    final previous = _config;
    _config = _config.copyWith(hideSearchCard: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Persists the cell span of the "Recently Played" card in the systems grid
  /// ('default' for the 3x2 block, '2x1' for the compact wide card).
  Future<void> updateRecentCardSize(String value) async {
    final previous = _config;
    _config = _config.copyWith(recentCardSize: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Persists whether library tiles show the RetroAchievements badge.
  Future<void> updateShowAchievementsBadge(bool value) async {
    final previous = _config;
    _config = _config.copyWith(showAchievementsBadge: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Persists whether the game views draw the cloud-save status mark.
  Future<void> updateShowCloudSyncIcon(bool value) async {
    final previous = _config;
    _config = _config.copyWith(showCloudSyncIcon: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Persists the game details card tab last chosen with L1/R1, as the
  /// `DetailTab` enum name, so it carries across games, systems and restarts.
  Future<void> updateGameDetailsTab(String tabName) async {
    if (_config.gameDetailsTab == tabName) return;
    final previous = _config;
    _config = _config.copyWith(gameDetailsTab: tabName);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Shows or hides [tab] in the header strip and the L1/R1 tab cycle.
  ///
  /// Routed through the tab's [NavTabSpec] so a future tab needs only a spec
  /// entry, not another mutator. A tab with no `withHidden` (Systems, Settings)
  /// can't be hidden and is ignored.
  Future<void> updateNavTabHidden(NavTab tab, bool hidden) async {
    final applyHidden = navTabSpec(tab).withHidden;
    if (applyHidden == null) return;

    final previous = _config;
    _config = applyHidden(_config, hidden);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Re-evaluates the "Android Games" system after the user (un)marks an app.
  ///
  /// The system appears once the user has marked at least one app and
  /// disappears with the last one, so its detected row is added or removed to match, and
  /// the systems list is reloaded for the new count.
  Future<void> refreshAndroidGamesSystem() async {
    if (!Platform.isAndroid) return;
    const id = SystemFolderNames.androidGames;
    final games = await SystemRepository.getRomCountForSystem(id);
    if (games > 0) {
      await SystemRepository.addDetectedSystem(id, id);
    } else {
      await SystemRepository.removeDetectedSystem(id);
    }
    await _loadDetectedSystems();
    _notify();
  }

  Future<void> updateActiveSyncProvider(String providerId) async {
    final previous = _config;
    _config = _config.copyWith(activeSyncProvider: providerId);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Toggles the visibility of detailed game metadata in the UI.
  Future<void> updateShowGameInfo(bool show) async {
    final previous = _config;
    _config = _config.copyWith(showGameInfo: show);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Configures whether the application should shut down the host OS upon exit (Arcade/Cabinet mode).
  Future<void> updateBartopExitPoweroff(bool value) async {
    final previous = _config;
    _config = _config.copyWith(bartopExitPoweroff: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates whether startup scan is enabled
  Future<void> updateScanOnStartup(bool value) async {
    final previous = _config;
    _config = _config.copyWith(scanOnStartup: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Persists whether the startup scan is followed by a RetroAchievements
  /// match pass over the ROMs it added.
  Future<void> updateRaMatchOnStartup(bool value) async {
    final previous = _config;
    _config = _config.copyWith(raMatchOnStartup: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Persists the global "Show Subfolders" choice and applies it to every
  /// system.
  ///
  /// The game list reads the per-system flag, so the stored config value alone
  /// would change nothing: the stamp is what makes the toggle global. Systems
  /// keep their own toggle afterwards, and a later flip of this one overwrites
  /// them again.
  Future<void> updateSubfolderViewAll(bool value) async {
    final previous = _config;
    _config = _config.copyWith(subfolderViewAll: value);
    await _saveOrRevert(previous);
    await SystemRepository.setSubfolderViewForAll(value);
    // The in-memory system models still carry the old per-system flag.
    await refreshDetectedSystems();
    _notify();
  }

  /// Updates whether system cards hide their logo footer and render square.
  ///
  /// Purely visual, so unlike [updateSubfolderViewAll] it needs no per-system
  /// stamping: the grid and carousel read the config directly.
  Future<void> updateHideSystemLogos(bool value) async {
    if (_config.hideSystemLogos == value) return;
    final previous = _config;
    _config = _config.copyWith(hideSystemLogos: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Trades visual effects for speed on modest hardware.
  ///
  /// This only overrides rendering; it does not overwrite the user's saved
  /// NeoGlass, theme, animation or image-quality preferences.
  Future<void> updatePerformanceMode(bool value) async {
    if (_config.performanceMode == value) return;
    final previous = _config;
    _config = _config.copyWith(performanceMode: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates article handling for game title sorting.
  Future<void> updateIgnoreArticlesInGameSort(bool value) async {
    if (_config.ignoreArticlesInGameSort == value) return;
    final previous = _config;
    _config = _config.copyWith(ignoreArticlesInGameSort: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the preview video delay in seconds.
  ///
  /// -1 disables previews, 0 starts as soon as the decoder is ready, and 1..5
  /// holds the screenshot for that long. Pushed to the secondary display when
  /// it is connected.
  Future<void> updateVideoPreviewDelay(int seconds) async {
    final value = seconds.clamp(-1, 5);
    if (_config.videoPreviewDelay == value) return;
    final previous = _config;
    _config = _config.copyWith(videoPreviewDelay: value);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(videoPreviewDelay: value);
    _notify();
  }

  /// Updates whether hidden files/folders are ignored during ROM scans.
  Future<void> updateIgnoreHiddenFiles(bool ignoreHiddenFiles) async {
    final previous = _config;
    _config = _config.copyWith(ignoreHiddenFiles: ignoreHiddenFiles);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates whether the header clock uses a 12-hour (AM/PM) format.
  ///
  /// Also pushed to the secondary display, whose Now Playing corner clock uses
  /// the same preference and runs in an engine that can't see this provider.
  Future<void> updateUse12HourClock(bool value) async {
    final previous = _config;
    _config = _config.copyWith(use12HourClock: value);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(use12HourClock: value);
    _notify();
  }

  Future<void> importCustomSfx(
    SfxAction action,
    String path,
    String filename,
  ) => _queueSfxMutation(() async {
    final imported = await _sfxImporter.import(path, filename);
    try {
      await _saveCustomSfx(action, imported);
    } catch (_) {
      await _sfxImporter.repository.remove(imported);
      rethrow;
    }
  });

  Future<void> resetCustomSfx(SfxAction action) =>
      _queueSfxMutation(() => _saveCustomSfx(action, null));

  Future<void> _queueSfxMutation(Future<void> Function() operation) {
    final next = _sfxMutation.then((_) => operation());
    _sfxMutation = next.then((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> _saveCustomSfx(SfxAction action, CustomSfx? sound) async {
    final previous = _config.customSfx[action];
    final sounds = Map<SfxAction, CustomSfx>.from(_config.customSfx);
    if (sound == null) {
      sounds.remove(action);
    } else {
      sounds[action] = sound;
    }
    await ConfigRepository.updateCustomSfx(CustomSfx.encode(sounds));
    _config = _config.copyWith(customSfx: Map.unmodifiable(sounds));
    _secondaryDisplayState?.updateState(customSfx: _config.customSfx);
    _notify();
    await _customSfxPlayback.setCustomSounds(_config.customSfx);
    if (previous != null) {
      try {
        await _sfxImporter.repository.remove(previous);
      } catch (e) {
        LoggerService.instance.w('Could not remove old SFX: $e');
      }
    }
  }

  /// Updates whether UI navigation SFX sounds are enabled
  Future<void> updateSfxEnabled(bool value) async {
    final previous = _config;
    _config = _config.copyWith(sfxEnabled: value);
    await _saveOrRevert(previous);
    // Apply immediately to the running service — no restart needed.
    SfxService().setEnabled(value);
    // The secondary display runs its own engine with its own SfxService
    // singleton, so it has to be told separately or it keeps playing.
    _secondaryDisplayState?.updateState(sfxEnabled: value);
    _notify();
  }

  /// Updates and persists the UI SFX volume, playing a sound at the new level
  /// so the choice can be heard as it is made.
  Future<void> updateSfxVolume(double value) async {
    final volume = value.clamp(0.0, SfxService.maxVolume).toDouble();
    final previous = _config;
    _config = _config.copyWith(sfxVolume: volume);
    // Apply immediately to the running service — no restart needed.
    SfxService().setVolume(volume);
    // Mirror it to the secondary engine's own SfxService (see updateSfxEnabled).
    _secondaryDisplayState?.updateState(sfxVolume: volume);
    _notify();
    unawaited(SfxService().playVolumePreview());
    try {
      await _saveOrRevert(previous);
    } catch (_) {
      // Back to the stored volume on both engines.
      SfxService().setVolume(_config.sfxVolume);
      _secondaryDisplayState?.updateState(sfxVolume: _config.sfxVolume);
      rethrow;
    }
  }

  /// Updates the app display language and applies it immediately
  Future<void> updateAppLanguage(String langCode) async {
    final previous = _config;
    _config = _config.copyWith(appLanguage: langCode);
    await _saveOrRevert(previous);
    FlutterLocalization.instance.translate(langCode);
    _notify();
  }

  /// Updates the global audio mute state for game preview videos.
  ///
  /// Automatically synchronizes the mute state with the secondary display if connected.
  Future<void> updateVideoSound(bool value) async {
    if (_config.videoSound == value) return;
    final previous = _config;
    _config = _config.copyWith(videoSound: value);
    // No await to avoid lag. A failed save (already logged) puts the setting
    // back; the secondary display is told the stored state again.
    unawaited(
      _saveOrRevert(previous).catchError((Object _) {
        if (_secondaryDisplayState?.value != null) {
          _secondaryDisplayState!.updateState(
            isVideoMuted: !_config.videoSound,
          );
        }
      }),
    );

    // Sincronizar con pantalla secundaria si está activa
    if (_secondaryDisplayState != null) {
      final current = _secondaryDisplayState!.value;
      if (current != null) {
        _secondaryDisplayState!.updateState(isVideoMuted: !value);
      }
    }

    _notify();
  }

  /// Toggles the current video audio mute state.
  Future<void> toggleVideoSound() async {
    await updateVideoSound(!_config.videoSound);
  }

  /// Sets the inactivity delay (seconds) before the secondary Now Playing panel
  /// dims; `0` disables dimming. Persists and pushes the value to the secondary
  /// display.
  Future<void> updateNowPlayingDimDelay(int seconds) async {
    final previous = _config;
    _config = _config.copyWith(nowPlayingDimDelay: seconds);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(nowPlayingDimDelay: seconds);
    _notify();
  }

  /// Sets how dark the secondary Now Playing panel goes when dimmed (0–100%).
  /// Persists and pushes the value to the secondary display.
  Future<void> updateNowPlayingDimLevel(int percent) async {
    final clamped = percent.clamp(0, 100);
    final previous = _config;
    _config = _config.copyWith(nowPlayingDimLevel: clamped);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(nowPlayingDimLevel: clamped);
    _notify();
  }

  /// Sets how much the game fanart/background art is dimmed behind the logo on
  /// the secondary screen (percentage 0–100, 0 = off). Persists and pushes it.
  Future<void> updateFanartDimLevel(int percent) async {
    final clamped = percent.clamp(0, 100);
    final previous = _config;
    _config = _config.copyWith(fanartDimLevel: clamped);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(fanartDimLevel: clamped);
    _notify();
  }

  /// Persists the secondary app-dock slot assignments (one package name per
  /// slot, empty string = free) and pushes them to the secondary display.
  Future<void> updateDockApps(List<String> apps) async {
    final normalized = ConfigModel.normalizeDock(apps);
    final previous = _config;
    _config = _config.copyWith(dockApps: normalized);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(dockApps: normalized);
    _notify();
  }

  /// Enables or disables the secondary Now Playing app dock. Persists and
  /// pushes the value to the secondary display.
  Future<void> updateDockEnabled(bool enabled) async {
    final previous = _config;
    _config = _config.copyWith(dockEnabled: enabled);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(dockEnabled: enabled);
    _notify();
  }

  /// Shows or hides the system logo on the secondary display while browsing.
  /// Persists and pushes the value to the secondary display.
  Future<void> updateSecondaryHideSystemLogo(bool value) async {
    if (_config.secondaryHideSystemLogo == value) return;
    final previous = _config;
    _config = _config.copyWith(secondaryHideSystemLogo: value);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(hideSystemLogo: value);
    _notify();
  }

  /// Sets how system background artwork scales on the secondary display
  /// (`'cover'`, `'contain'`, or `'fill'`). Persists and pushes the value.
  Future<void> updateSecondarySystemArtFit(String fit) async {
    final normalized = SecondarySystemArtFits.normalize(fit);
    if (_config.secondarySystemArtFit == normalized) return;
    final previous = _config;
    _config = _config.copyWith(secondarySystemArtFit: normalized);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(systemArtFit: normalized);
    _notify();
  }

  /// Sets how many secondary dock slots are visible, clamped to
  /// [ConfigModel.dockMinSlotCount]–[ConfigModel.dockMaxSlotCount]. Persists and
  /// pushes the value to the secondary display.
  Future<void> updateDockSlotCount(int count) async {
    final clamped = count.clamp(
      ConfigModel.dockMinSlotCount,
      ConfigModel.dockMaxSlotCount,
    );
    final previous = _config;
    _config = _config.copyWith(dockSlotCount: clamped);
    await _saveOrRevert(previous);
    _secondaryDisplayState?.updateState(dockSlotCount: clamped);
    _notify();
  }

  /// Marks the initial application onboarding as completed.
  Future<void> completeSetup() async {
    final previous = _config;
    _config = _config.copyWith(setupCompleted: true);
    await _saveOrRevert(previous);
    _notify();
  }

  Future<void> updateAutoUpdateApp(bool value) async {
    final previous = _config;
    _config = _config.copyWith(autoUpdateApp: value);
    await _saveOrRevert(previous);
    _notify();
  }

  Future<void> updateAutoUpdateSystems(bool value) async {
    final previous = _config;
    _config = _config.copyWith(autoUpdateSystems: value);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the sorting criteria for the system list.
  Future<void> updateSystemSortBy(String sortBy) async {
    if (_config.systemSortBy == sortBy) return;
    final previous = _config;
    _config = _config.copyWith(systemSortBy: sortBy);
    _sortDetectedSystems();
    try {
      await _saveOrRevert(previous);
    } catch (_) {
      // Back to the stored order.
      _sortDetectedSystems();
      _notify();
      rethrow;
    }
    _notify();
  }

  /// Updates the sorting direction (ascending or descending) for the system list.
  Future<void> updateSystemSortOrder(String order) async {
    if (_config.systemSortOrder == order) return;
    final previous = _config;
    _config = _config.copyWith(systemSortOrder: order);
    _sortDetectedSystems();
    try {
      await _saveOrRevert(previous);
    } catch (_) {
      // Back to the stored order.
      _sortDetectedSystems();
      _notify();
      rethrow;
    }
    _notify();
  }

  /// Updates how the collections browser orders its cards.
  ///
  /// No `_sortDetectedSystems()` here: this setting says nothing about the
  /// systems list, and the browser re-reads the order itself when it rebuilds.
  Future<void> updateCollectionSortBy(String sortBy) async {
    if (_config.collectionSortBy == sortBy) return;
    final previous = _config;
    _config = _config.copyWith(collectionSortBy: sortBy);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Updates the collections browser's sort direction (`asc` / `desc`).
  Future<void> updateCollectionSortOrder(String order) async {
    if (_config.collectionSortOrder == order) return;
    final previous = _config;
    _config = _config.copyWith(collectionSortOrder: order);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Sets the frosted-glass blur sigma (0–2), clamped so the value can never
  /// escape the cheap range. `0` disables the blur entirely.
  Future<void> updateNeoglassBlur(int value) async {
    final clamped = value.clamp(0, 2);
    if (_config.neoglassBlur == clamped) return;
    final previous = _config;
    _config = _config.copyWith(neoglassBlur: clamped);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Sets the frosted-glass transparency on a 0–30 scale (stepped by 10),
  /// clamped. `0` means no transparency (opaque tint), `30` means the maximum
  /// transparency — a 50% see-through tint.
  Future<void> updateNeoglassTransparency(int value) async {
    final clamped = value.clamp(0, 30);
    if (_config.neoglassTransparency == clamped) return;
    final previous = _config;
    _config = _config.copyWith(neoglassTransparency: clamped);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Sets the frosted-glass rim stroke width, clamped to a sane range.
  Future<void> updateNeoglassBorderWidth(double value) async {
    final clamped = value.clamp(0.0, 2.0).toDouble();
    if (_config.neoglassBorderWidth == clamped) return;
    final previous = _config;
    _config = _config.copyWith(neoglassBorderWidth: clamped);
    await _saveOrRevert(previous);
    _notify();
  }

  /// Sets how round every theme's corners are (0 square to 5 the roundest).
  Future<void> updateCornerRadius(int value) async {
    final clamped = value.clamp(0, 5);
    if (_config.cornerRadius == clamped) return;
    final previous = _config;
    _config = _config.copyWith(cornerRadius: clamped);
    await _saveOrRevert(previous);
    _notify();
  }
}
