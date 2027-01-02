part of '../neo_sync_provider.dart';

/// Whether games of the system share their memory cards (PS2 `.ps2` cards,
/// Dreamcast VMUs), so a game's sync checks the system's cards once per
/// session rather than for every game. [systemFolderName] is the system's own
/// folder name (`dc`, never an alias like `dreamcast`).
bool _sharesMemoryCards(String? systemFolderName) =>
    sharesMemoryCards(systemFolderName);

/// Whether [fileName] is named like a per-game VMU of Flycast
/// (`<name>.A1.bin`). Flycast names one after the disc's product number and
/// deletes one named after the ROM, so matched by the ROM's name it would
/// only catch a file about to go, and download it again each time (NEO-264).
bool _isFlycastPerGameVmuName(String fileName) =>
    _flycastPerGameVmu.hasMatch(fileName);
final _flycastPerGameVmu = RegExp(r'\.[a-d]\d\.bin$', caseSensitive: false);

/// Which sync of a game is running: when a memory card this device has never
/// synced may be acted on depends on it (see [NeoSyncCore.detectGameSaveFiles]).
enum _GameSyncPass {
  /// A game highlighted in a list (or its cloud sync turned on): the cloud
  /// list may be a minute old, and on Android an emulator may still have the
  /// card open in the background.
  selection,

  /// Just before a launch: a fresh cloud list, and the emulator not started.
  preLaunch,

  /// Just after a game closed: a fresh cloud list, but on Android the
  /// emulator may only be paused, with the card open.
  postClose,
}

extension NeoSyncCore on NeoSyncProvider {
  Future<void> updateSelectedGame(
    String romname,
    Future<GameModel?> Function(String romname) findGameModelByRomName,
  ) async {
    // Updates the internal state of the selected game
    _selectedGameRomname = romname;

    // Get the game model to store the name
    final gameModel = await findGameModelByRomName(romname);
    _selectedGameName = gameModel?.name ?? romname;

    // If the game does not exist in the map, add it
    if (!_gameSyncStates.containsKey(romname)) {
      _gameSyncStates[romname] = neo_sync.GameSyncState(
        gameId: romname,
        gameName: _selectedGameName!,
        status: neo_sync.GameSyncStatus.noSaveFound,
        cloudEnabled: true,
        localSave: null,
        cloudSave: null,
        lastSync: null,
        errorMessage: null,
      );
    }
    // Checks the sync state for the selected game
    await checkSelectedGameSaveStatus(findGameModelByRomName);
    notify();
  }

  /// Checks the synchronization state only for the selected game
  Future<void> checkSelectedGameSaveStatus(
    Future<GameModel?> Function(String romname) findGameModelByRomName,
  ) async {
    // Clear multi-emulator files tracking for new check (PS2 and Switch shared memory cards/saves)
    _processedMultiEmulatorFilesInSession.clear();

    if (_selectedGameRomname == null) {
      _syncStatus = 'No selected game for status check';
      _processedItems.add('No selected game for NeoSync save status check');
      NeoSyncProvider._log.w('No selected game for NeoSync save status check');
      notify();
      return;
    }

    final selectedGameState = _gameSyncStates[_selectedGameRomname];
    if (selectedGameState != null) {
      // Find the game model (GameModel) using the romname
      final selectedGameModel = await findGameModelByRomName(
        _selectedGameRomname!,
      );
      if (selectedGameModel != null) {
        // Only checks the state, does not sync
        await _checkGameSaveStatus(selectedGameModel);
        _syncStatus = 'Checked save status for selected game';
        _processedItems.add(
          'Checked save status for: ${selectedGameState.gameName}',
        );
        notify();
        return;
      } else {
        _syncStatus = 'Selected game model not found';
        _processedItems.add('Selected game model not found for status check');
        NeoSyncProvider._log.w(
          'Selected game model not found for status check',
        );
        notify();
        return;
      }
    }
    _syncStatus = 'No selected game for status check';
    _processedItems.add('No selected game for NeoSync save status check');
    NeoSyncProvider._log.w('No selected game for NeoSync save status check');
    notify();
    return;
  }

  /// Only checks the synchronization state for a game (no sync actions)
  Future<void> _checkGameSaveStatus(GameModel game) async {
    // Find local save for this game
    final localSave = await _findGameSaveFile(game);
    // Find cloud save for this game
    final cloudSave = await _getCloudSaveForGame(game, localSave: localSave);
    // Determine the synchronization state
    final syncStatus = await _calculateGameSyncStatus(localSave, cloudSave);

    // Keep this game's own quota mark; another game's doesn't count.
    final currentState = _gameSyncStates[game.romname];
    final finalStatus =
        currentState?.status == neo_sync.GameSyncStatus.quotaExceeded
        ? neo_sync.GameSyncStatus.quotaExceeded
        : syncStatus;

    // Update the state in the map
    _updateGameSyncState(
      game.romname,
      game.name,
      finalStatus,
      localSave: localSave,
      cloudSave: cloudSave,
    );
  }

  void setAuthService(AuthService authService) {
    _authService = authService;
    // Called on every AuthService change. A different account, a sign-out or
    // a new plan makes a full account's error and quota marks stale: an
    // upgrade used to leave games red until the app restarted.
    final user = authService.currentUser;
    final account = user == null ? null : (user.id, user.plan);
    if (account != _quotaAccount) {
      _quotaAccount = account;
      _clearQuotaState();
    }
    notify();
  }

  /// Forgets a full account's error and every game's quota mark; each game
  /// shows what its next sync finds.
  void _clearQuotaState() {
    _error = null;
    _quotaExceededAttempts = 0;
    _gameSyncStates.removeWhere(
      (_, state) => state.status == neo_sync.GameSyncStatus.quotaExceeded,
    );
    // The bell's folder entries were about that account too.
    clearAllAutoFolderUploadNotices();
  }

  bool get isNeoSyncAuthenticated {
    return _authService?.isLoggedIn == true;
  }

  /// Unified synchronization: Uploads and downloads with automatic resolution
  Future<void> syncWithConflictResolution() async {
    if (!isNeoSyncAuthenticated) {
      return;
    }
    if (_isSyncing) return;

    _error = null;
    _processedItems = [];

    try {
      // Both auto-sync passes already cover RetroArch cores and every
      // configured standalone custom save folder, so the unified sync is just
      // those two passes run back to back (standalone emulators are never
      // auto-detected; they live in the user's custom folders).
      await autoSyncUploads();
      await autoSyncDownloads();

      _syncProgress = 1.0;
      _syncStatus =
          'Unified sync completed: '
          '$_uploadedFiles uploaded, $_downloadedFiles downloaded, '
          '$_skippedFiles already synced';
      _processedItems.add('Unified sync completed successfully!');
    } catch (e) {
      if (e is QuotaExceededException) {
        _error = 'Storage quota exceeded after ${e.attemptCount} attempts';
        _syncStatus = 'Quota exceeded - sync stopped';
        _processedItems.add('Storage quota exceeded - sync stopped');
        NeoSyncProvider._log.e(
          'Sync stopped due to quota exceeded: ${e.message}',
        );
      } else {
        _error = 'Error during sync: $e';
        _syncStatus = 'Error: $_error';
        _processedItems.add('Sync error: $e');
        NeoSyncProvider._log.e('Unified sync error: $e');
      }
    }
  }

  /// Steam-style auto-sync: Detects and synchronizes files automatically
  Future<void> autoSync() async {
    if (!isNeoSyncAuthenticated) {
      return;
    }
    if (_isSyncing || _isAutoSyncing) return;

    _setAutoSyncing(true);
    try {
      await autoSyncUploads();
      await autoSyncDownloads();
    } finally {
      _setAutoSyncing(false);
    }
  }

  /// Stops the ongoing synchronization
  void stopSyncing() {
    _isSyncing = false;
    _syncStatus = 'Sync stopped by user';
    // Defer the notification to avoid setState during build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notify();
    });
  }

  void clearError() {
    _error = null;
    // Defer the notification to avoid setState during build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notify();
    });
  }

  /// Enables or disables auto-sync
  void setAutoSyncEnabled(bool enabled) {
    _autoSyncEnabled = enabled;
    notify();
  }

  /// Runs auto-sync before starting a game (Steam-style)
  Future<void> syncBeforeGameStart() async {
    if (!isNeoSyncAuthenticated) {
      return;
    }
    if (!_autoSyncEnabled) return;

    _processedItems.add('Syncing saves before game start...');
    await autoSync();
  }

  /// Runs auto-sync after closing a game (Steam-style)
  Future<void> syncAfterGameEnd() async {
    if (!isNeoSyncAuthenticated) {
      return;
    }
    if (!_autoSyncEnabled) return;

    _processedItems.add('Syncing saves after game end...');
    await autoSyncUploads(); // Only upload local changes after the game
  }

  /// Runs only download auto-sync when initializing the app
  Future<void> syncOnAppStart() async {
    if (!isNeoSyncAuthenticated) {
      return;
    }
    if (!_autoSyncEnabled) return;

    _processedItems.add('Checking for cloud updates on app start...');
    await autoSyncDownloads(); // Only download on initialization
  }

  /// Resets the state of the quota exceeded dialog
  void resetQuotaExceededDialog() {
    _quotaExceededDialogShown = false;
    _quotaExceededAttempts = 0;
  }

  /// Shows the quota exceeded dialog
  Future<String?> showQuotaExceededDialog(BuildContext context) async {
    if (_quotaExceededDialogShown) return null;

    _quotaExceededDialogShown = true;
    notify();

    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (context) => QuotaExceededDialog(
        quota: _quota!,
        attemptCount: _quotaExceededAttempts,
        onUpgradePlan: () {
          // Navigate to the plan upgrade screen (not yet implemented).
        },
        onManageFiles: () {
          // Navigate to the file management screen (not yet implemented).
        },
      ),
    );
  }

  /// Gets all local saves with their synchronization state
  Future<List<LocalSaveFile>> getLocalSaveFiles() async {
    final savesPath = await _getRetroArchSavesPath();
    if (savesPath == null) {
      NeoSyncProvider._log.w('RetroArch saves directory not found');
      return [];
    }

    final saveFiles = await _getSaveFiles(savesPath);
    final localSaveFiles = <LocalSaveFile>[];

    // Create a map of synced files by name for quick comparison
    final syncedFilesMap = <String, NeoSyncFile>{};
    for (final syncedFile in _files) {
      // Normalize separators for consistent comparison
      final normalizedFileName = syncedFile.fileName.replaceAll('\\', '/');
      syncedFilesMap[normalizedFileName] = syncedFile;
    }

    for (final file in saveFiles) {
      try {
        final stat = await file.stat();
        final fileName = file.path.split(Platform.pathSeparator).last;
        final gameName = _extractGameNameFromPath(file.path);

        // Calculate the full relative path (same as used for uploading)
        String relativePath = '';
        final normalizedFilePath = file.path.replaceAll('\\', '/');
        final normalizedSavesPath = savesPath.replaceAll('\\', '/');

        final savesPathWithSeparator = normalizedSavesPath.endsWith('/')
            ? normalizedSavesPath
            : '$normalizedSavesPath/';

        if (normalizedFilePath.startsWith(savesPathWithSeparator)) {
          relativePath = normalizedFilePath.substring(
            savesPathWithSeparator.length,
          );
        } else {
          relativePath = fileName;
        }

        // Normalizar separadores para comparación consistente
        relativePath = relativePath.replaceAll('\\', '/');

        // Verificar si está sincronizado comparando con archivos en la nube usando la ruta relativa
        final syncedFile = syncedFilesMap[relativePath];
        bool isSynced = false;

        if (syncedFile != null) {
          // Comparar timestamps y tamaños para determinar si está sincronizado
          final localTimestamp = stat.modified.millisecondsSinceEpoch;
          final cloudTimestamp = syncedFile.fileModifiedAtTimestamp;

          // Considerar sincronizado si los timestamps coinciden o la diferencia es mínima
          if (cloudTimestamp != null) {
            final timeDiff = (localTimestamp - cloudTimestamp).abs();
            isSynced = timeDiff < 1000; // 1 segundo de tolerancia
          }

          // También verificar tamaño si timestamps no están disponibles
          if (!isSynced && syncedFile.fileSize == stat.size) {
            isSynced = true;
          }
        }

        localSaveFiles.add(
          LocalSaveFile(
            filePath: file.path,
            fileName: fileName,
            fileSize: stat.size,
            lastModified: stat.modified,
            gameName: gameName,
            isSynced: isSynced,
            relativePath: relativePath,
          ),
        );
      } catch (e) {
        NeoSyncProvider._log.w(
          'Error processing local save file ${file.path}: $e',
        );
      }
    }

    // Ordenar por fecha de modificación (más recientes primero)
    localSaveFiles.sort((a, b) => b.lastModified.compareTo(a.lastModified));

    return localSaveFiles;
  }

  // ==========================================
  // MÉTODOS PARA SINCRONIZACIÓN POR JUEGO
  // ==========================================

  /// Detecta automáticamente archivos de guardado para un juego específico
  /// y realiza sincronización automática cuando es apropiado
  Future<void> detectGameSaveFiles(GameModel game) =>
      _detectGameSaveFiles(game, _GameSyncPass.selection);

  /// [detectGameSaveFiles] for the sync [pass] of [game].
  ///
  /// A memory card every game of its system shares that this device has
  /// never synced is only written in the pre-launch sync: there the cloud's
  /// card is taken if it differs ([_takeCloudCardKeepingLocal]). Its upload,
  /// when the cloud has none, waits for a sync with a fresh cloud list
  /// (pre-launch or post-close): another device may have just uploaded one.
  Future<void> _detectGameSaveFiles(GameModel game, _GameSyncPass pass) async {
    if (!isNeoSyncAuthenticated) {
      return;
    }
    // A save the emulator wrote back over a launch's download would read as
    // a change to upload: told apart first (a launch has done so already).
    if (pass != _GameSyncPass.preLaunch) await _checkLaunchDownloads();
    if (game.cloudSyncEnabled != true) {
      // Si el sync está deshabilitado para este juego, no hacer nada
      _updateGameSyncState(
        game.romname,
        game.name,
        neo_sync.GameSyncStatus.disabled,
      );
      return;
    }

    // Verificar si el sistema tiene sync deshabilitado
    final system = await _getSystemForGame(game);
    if (system != null && !system.neosync.sync) {
      _updateGameSyncState(
        game.romname,
        game.name,
        neo_sync.GameSyncStatus.disabled,
      );
      return;
    }

    // PRIMERO: Actualizar estado a "checking/syncing" para mostrar feedback visual inmediato
    _updateGameSyncState(
      game.romname,
      game.name,
      neo_sync.GameSyncStatus.syncing,
    );

    try {
      final system = await _getSystemForGame(game);
      // A memory card every game of the system shares (PS2, Dreamcast) gets
      // the card rules below; any other file of it, a save state, is the
      // game's own and is synced as on any other system.
      bool isCard(String filePath) =>
          isSystemMemoryCard(system?.folderName, filePath);
      // A game that may still be open in an emulator (on Android, NeoStation
      // coming back to the front doesn't mean it closed): a save written now
      // would be ignored, then overwritten by the emulator's own copy. Only
      // its launch downloads; every other pass leaves the cloud's copies for
      // that launch ("left for a launch") and still uploads.
      final noPulls =
          pass != _GameSyncPass.preLaunch &&
          _openGames.mayBeOpen(
            game.romname,
            system?.folderName ?? game.systemFolderName,
          );

      // Verificar si hay configuración de emulador válida en Windows.
      //
      // Standalone emulators (including Switch/Eden) must have a NeoSync custom
      // save folder configured; RetroArch systems resolve their JSON save paths.
      // When nothing resolves, there is no emulator to sync with.
      if (system != null && Platform.isWindows) {
        final resolvedPaths = await resolveUniversalPaths(
          system,
          game: game,
          ensureExists: false,
        );
        if (resolvedPaths.isEmpty) {
          NeoSyncProvider._log.w(
            'No valid save path configured for ${system.realName} in Windows, marking as missingEmulator',
          );
          _updateGameSyncState(
            game.romname,
            game.name,
            neo_sync.GameSyncStatus.missingEmulator,
          );
          return;
        }
      }

      // Buscar TODOS los archivos de save locales para este juego (saves y states)
      final localSaveFiles = await _findGameSaveFiles(game);
      // The copies this pass keeps, by save; see the tidy below.
      final keptThisPass = <String, Set<String>>{};

      // Si no hay archivos locales, verificar si hay archivos en la nube para descargar
      if (localSaveFiles.isEmpty) {
        // Buscar archivos en la nube para este juego
        final cloudFiles = await _getCloudSaveFilesForGame(game);
        if (cloudFiles == null) {
          _updateGameSyncState(
            game.romname,
            game.name,
            neo_sync.GameSyncStatus.error,
          );
          return;
        }

        if (cloudFiles.isNotEmpty && noPulls) {
          NeoSyncProvider._log.i(
            'Cloud saves of ${game.name} left for the next launch: the game '
            'may still be open in an emulator',
          );
          if (_gameSyncStates[game.romname]?.status !=
              neo_sync.GameSyncStatus.quotaExceeded) {
            _updateGameSyncState(
              game.romname,
              game.name,
              neo_sync.GameSyncStatus.cloudOnly,
            );
          }
          return;
        }
        if (cloudFiles.isNotEmpty) {
          // Descargar todos los archivos de la nube
          bool allDownloadsSucceeded = true;
          for (final cloudFile in cloudFiles) {
            // Nothing was listed, but something may be there: the listing
            // skips some files (NEO-272).
            final downloadSuccess = await _autoDownloadCloudSave(
              game,
              cloudFile,
              onlyWhereNothingIs: true,
            );
            if (!downloadSuccess) {
              allDownloadsSucceeded = false;
            }
          }

          // Después de descargar, el estado se actualizará automáticamente
          // Pero NO sobrescribir si ya hay un error de quota exceeded
          final currentState = _gameSyncStates[game.romname];
          if (currentState?.status != neo_sync.GameSyncStatus.quotaExceeded) {
            final status = allDownloadsSucceeded
                ? neo_sync.GameSyncStatus.upToDate
                : neo_sync.GameSyncStatus.error;
            _updateGameSyncState(game.romname, game.name, status);
          }
          return;
        } else {
          // No hay archivos locales ni en la nube
          _updateGameSyncState(
            game.romname,
            game.name,
            neo_sync.GameSyncStatus.noSaveFound,
          );
          return;
        }
      }

      // Hay archivos locales, verificar sincronización para cada uno
      // A card never synced here that this pass left for a launch: the game
      // isn't shown as up to date.
      var takeLeftForLaunch = false;
      var uploadLeftForLaunch = false;
      bool allUploadsSucceeded = true; // Track if any uploads failed
      bool quotaExceededDuringProcessing = false;
      bool allCloudDownloadsSucceeded = true;

      final cloudFiles = await _getCloudSaveFilesForGame(game);
      // Without the cloud list every local save would look missing from the
      // cloud: sync nothing rather than guess.
      if (cloudFiles == null) {
        _updateGameSyncState(
          game.romname,
          game.name,
          neo_sync.GameSyncStatus.error,
        );
        return;
      }

      // 1. Verificar cada archivo local contra la nube
      for (final localFile in localSaveFiles) {
        final card = isCard(localFile.filePath);
        // A shared card is claimed before it is synced, so the next game of the
        // system, or a sync running alongside this one, leaves it alone. It is
        // released if its transfer fails, except when the account is full:
        // then it waits for the next launch rather than resending every card
        // at every selection.
        if (card) {
          if (_sharedCardsInFlight.contains(localFile.filePath) ||
              !_processedMultiEmulatorFilesInSession.add(localFile.filePath)) {
            continue;
          }
          _sharedCardsInFlight.add(localFile.filePath);
        }
        var transferFailed = false;
        // Left for a launch: released, so the next game of the system shows
        // it as waiting too rather than skipping it as done.
        var leftForLaunch = false;
        try {
          // Encontrar archivo correspondiente en la nube (comparación canónica
          // independiente del OS: sin prefijo saves/states y case-insensitive)
          final cloudFile = cloudFiles.firstWhere(
            (cf) => _cloudMatchesLocal(cf, localFile),
            orElse: () => NeoSyncFile(
              id: '',
              fileName: '',
              filePath: '',
              fileSize: 0,
              gameName: '',
              uploadedAt: DateTime.now(),
              userId: '',
              checksum: '',
            ),
          );

          if (cloudFile.fileName.isEmpty &&
              card &&
              pass == _GameSyncPass.selection &&
              await _neverSynced(localFile.filePath)) {
            // A card never synced here waits for a fresh cloud list.
            uploadLeftForLaunch = true;
            leftForLaunch = true;
            NeoSyncProvider._log.i(
              'Not uploading ${localFile.filePath} yet: never synced here; '
              'left for a launch',
            );
          } else if (cloudFile.fileName.isEmpty) {
            // No existe en la nube, subir
            try {
              final result = await _autoUploadLocalSaveResult(game, localFile);
              if (result['leftForLaunch'] == true) {
                // The cloud had one after all, newer: the next launch's.
                takeLeftForLaunch = true;
                leftForLaunch = true;
              } else if (result['success'] != true) {
                allUploadsSucceeded = false;
                transferFailed = true;
              }
            } on QuotaExceededException {
              quotaExceededDuringProcessing = true;
              allUploadsSucceeded = false;
            }
          } else {
            // Ambos existen, comparar
            final comparison = await _compareWithCloud(localFile, cloudFile);
            final syncStatus = comparison.status;
            // A shared card this device has never synced: the cloud's wins
            // (see [_takeCloudCardKeepingLocal]); one that is the same is
            // recorded, so a change made here later uploads as usual.
            final neverSynced = card && await _neverSynced(localFile.filePath);

            if (syncStatus == neo_sync.GameSyncStatus.upToDate && neverSynced) {
              // The same card as the cloud's (copied across, or synced before
              // the record was lost): recorded as synced, so the next change
              // made here is uploaded rather than taken for a first sync.
              await _recordInSync(localFile, cloudFile);
            } else if (syncStatus != neo_sync.GameSyncStatus.upToDate &&
                neverSynced &&
                pass != _GameSyncPass.preLaunch) {
              // Taken only just before a launch: an emulator may still have
              // the card open (on Android it may only be paused).
              takeLeftForLaunch = true;
              leftForLaunch = true;
              NeoSyncProvider._log.i(
                'Not taking the cloud card over ${localFile.filePath} yet: '
                'never synced here; left for a launch',
              );
            } else if (syncStatus != neo_sync.GameSyncStatus.upToDate &&
                neverSynced) {
              try {
                final kept = await _takeCloudCardKeepingLocal(
                  game,
                  localFile,
                  cloudFile,
                );
                if (kept == null) {
                  allCloudDownloadsSucceeded = false;
                  transferFailed = true;
                } else {
                  keptThisPass[localFile.filePath] = {kept};
                  reportFirstCardSyncTookCloud(
                    gameName: game.name,
                    savePath: localFile.filePath,
                  );
                }
              } on QuotaExceededException {
                quotaExceededDuringProcessing = true;
                allCloudDownloadsSucceeded = false;
              }
            } else if (syncStatus == neo_sync.GameSyncStatus.localOnly) {
              try {
                // Changed on another device too: keep the cloud's copy beside
                // this one before replacing it, and upload nothing until it
                // has been kept.
                final kept = comparison.bothChanged
                    ? await _keepCloudCopy(localFile, cloudFile)
                    : (ok: true, keptPath: null);
                final backupPath = kept.keptPath;
                if (backupPath != null) {
                  keptThisPass[localFile.filePath] = {backupPath};
                }
                if (!kept.ok) {
                  allUploadsSucceeded = false;
                  transferFailed = true;
                } else {
                  final result = await _autoUploadLocalSaveResult(
                    game,
                    localFile,
                    alsoKept: {?backupPath},
                  );
                  // This device's save too, when the cloud copy proved newer
                  // still and was downloaded over it.
                  final keptLocal = result['keptLocalPath'];
                  if (backupPath != null && keptLocal is String) {
                    keptThisPass[localFile.filePath]!.add(keptLocal);
                  }
                  // The cloud's copy, when the upload was refused for it.
                  final keptCloud = result['keptCloudPath'];
                  if (keptCloud is String) {
                    (keptThisPass[localFile.filePath] ??= {}).add(keptCloud);
                  }
                  if (result['leftForLaunch'] == true) {
                    // The cloud's copy proved newer: the next launch's.
                    takeLeftForLaunch = true;
                    leftForLaunch = true;
                  } else if (result['success'] != true) {
                    allUploadsSucceeded = false;
                    transferFailed = true;
                  } else if (backupPath != null && result['skipped'] != true) {
                    // Not when the upload found the cloud copy newer still
                    // and took it instead: this device's copy didn't win.
                    reportKeptCloudCopy(
                      gameName: game.name,
                      savePath: localFile.filePath,
                      backupPath: backupPath,
                    );
                  }
                }
              } on QuotaExceededException {
                quotaExceededDuringProcessing = true;
                allUploadsSucceeded = false;
              }
            } else if (syncStatus == neo_sync.GameSyncStatus.cloudOnly &&
                noPulls) {
              takeLeftForLaunch = true;
              leftForLaunch = true;
              NeoSyncProvider._log.i(
                'Cloud copy of ${localFile.filePath} left for the next '
                'launch: the game may still be open in an emulator',
              );
            } else if (syncStatus == neo_sync.GameSyncStatus.cloudOnly) {
              try {
                // A card matched by its cloud path is updated where it is,
                // not in the folder that path names.
                final success = await _autoDownloadCloudSave(
                  game,
                  cloudFile,
                  // Also a custom folder's file matched with its own
                  // emulator's row, one from before rows named one, or a
                  // card of an emulator writing the same card format.
                  target:
                      localFile.cloudPath != null ||
                          _sameCustomSave(cloudFile, localFile)
                      ? localFile.filePath
                      : null,
                );
                if (!success) {
                  allCloudDownloadsSucceeded = false;
                  transferFailed = true;
                }
              } on QuotaExceededException {
                quotaExceededDuringProcessing = true;
                allCloudDownloadsSucceeded = false;
              }
            }
          }
        } finally {
          if (card) {
            _sharedCardsInFlight.remove(localFile.filePath);
            if (transferFailed || leftForLaunch) {
              _processedMultiEmulatorFilesInSession.remove(localFile.filePath);
            }
          }
        }
      }

      // 2. Verificar archivos en la nube que no existen localmente
      for (final cloudFile in cloudFiles) {
        // Resolver rutas locales para chequear si ya fueron procesadas
        final localPaths = await resolveCloudFileToLocalPath(game, cloudFile);
        if (localPaths.isEmpty) continue;
        final card = isCard(cloudFile.fileName);

        bool allProcessed = localPaths.isNotEmpty;
        if (card) {
          for (final path in localPaths) {
            if (!_processedMultiEmulatorFilesInSession.contains(path)) {
              allProcessed = false;
              break;
            }
          }
        } else {
          allProcessed = false; // Checked every pass unless a shared card
        }

        if (allProcessed ||
            (card && localPaths.any(_sharedCardsInFlight.contains))) {
          continue;
        }

        // Also a row that would land on a card listed here (another
        // emulator's, with both emulators set to one folder): that card was
        // synced above, and is never written over from here.
        final existsLocally = localSaveFiles.any(
          (lf) =>
              _cloudMatchesLocal(cloudFile, lf) ||
              localPaths.any((target) => path.equals(target, lf.filePath)),
        );

        if (!existsLocally && noPulls) {
          // Placed by the next launch: the game may still be open. Not even
          // fetched, as a download would be abandoned before its write and
          // the game shown as failed.
          takeLeftForLaunch = true;
          continue;
        }
        if (!existsLocally) {
          // Claimed like a local card, so a sync alongside doesn't fetch it too.
          if (card) {
            _processedMultiEmulatorFilesInSession.addAll(localPaths);
            _sharedCardsInFlight.addAll(localPaths);
          }
          try {
            // Not listed here, but something may be there: the listing skips
            // some files (NEO-272).
            final success = await _autoDownloadCloudSave(
              game,
              cloudFile,
              onlyWhereNothingIs: true,
            );
            if (!success) {
              allCloudDownloadsSucceeded = false;
              if (card) {
                _processedMultiEmulatorFilesInSession.removeAll(localPaths);
              }
            }
          } on QuotaExceededException {
            quotaExceededDuringProcessing = true;
            allCloudDownloadsSucceeded = false;
          } finally {
            if (card) _sharedCardsInFlight.removeAll(localPaths);
          }
        }
      }

      // A save this pass kept a cloud copy of now has one or two more copies
      // (this device's too, if the cloud copy then proved newer still), all
      // kept; at most a few stay. Only those saves: the rest have no new
      // copy, and a shared card another game's pass has claimed may be
      // mid-download.
      for (final MapEntry(key: save, value: copies) in keptThisPass.entries) {
        await tidyKeptCopies(
          save,
          sources: neoSyncKeptCopySources,
          justKept: copies,
        );
      }

      // 3. Actualizar estado final
      neo_sync.GameSyncStatus finalStatus;
      if (quotaExceededDuringProcessing) {
        finalStatus = neo_sync.GameSyncStatus.quotaExceeded;
      } else if (!allUploadsSucceeded || !allCloudDownloadsSucceeded) {
        NeoSyncProvider._log.w('Sync had errors for ${game.name}');
        finalStatus = neo_sync.GameSyncStatus.error;
      } else if (takeLeftForLaunch) {
        finalStatus = neo_sync.GameSyncStatus.cloudOnly;
      } else if (uploadLeftForLaunch) {
        finalStatus = neo_sync.GameSyncStatus.localOnly;
      } else {
        finalStatus = neo_sync.GameSyncStatus.upToDate;
      }

      _updateGameSyncState(game.romname, game.name, finalStatus);
    } catch (e) {
      NeoSyncProvider._log.w('Error detecting saves for ${game.name}: $e');
      _updateGameSyncState(
        game.romname,
        game.name,
        neo_sync.GameSyncStatus.error,
      );
    }
  }

  /// Uploads [localSave] of [game], with the upload's own answer, which says
  /// whether it was `skipped` (already in sync, or the cloud copy was newer
  /// and was downloaded instead) or, with `success` false, `leftForLaunch`
  /// (the cloud copy was newer, and the game may still be open in an
  /// emulator, so only its launch takes it).
  ///
  /// [alsoKept] names copies of the save this pass kept just before (the
  /// other device's), which the tidy after a newer cloud copy keeps too.
  Future<Map<String, dynamic>> _autoUploadLocalSaveResult(
    GameModel game,
    LocalSaveFile localSave, {
    Set<String> alsoKept = const {},
  }) async {
    const notUploaded = <String, dynamic>{'success': false};
    try {
      final file = File(localSave.filePath);
      if (!file.existsSync()) return notUploaded;

      // Obtener el sistema para resolver sus rutas JSON
      final system = await _getSystemForGame(game);
      if (system == null) return notUploaded;

      // Verificar si el sistema tiene sync deshabilitado
      if (!system.neosync.sync) {
        return notUploaded;
      }

      final result = await _uploadLocalFileForGame(
        game,
        file,
        alsoKept: alsoKept,
      );
      if (result['success'] == true || result['leftForLaunch'] == true) {
        return result;
      }
      final errorMessage = result['message']?.toString() ?? '';
      if (NeoSyncProvider.isQuotaExceededMessage(errorMessage)) {
        throw QuotaExceededException('Storage quota exceeded', 1);
      }
      return notUploaded;
    } on QuotaExceededException {
      rethrow;
    } catch (e) {
      NeoSyncProvider._log.w('Error auto-uploading save for ${game.name}: $e');
      return notUploaded;
    }
  }

  /// The first sync from this device of [local], a memory card every game of
  /// its system shares (in RetroArch's saves or system folder, or a
  /// standalone emulator's custom folder), when it differs from [cloud], the
  /// cloud's: the cloud's card is downloaded over it, and this device's is
  /// first kept beside it as a first-sync copy ([keepFirstSyncCopy]), listed
  /// in Save history and never tidied away for being one too many: it may be
  /// the only copy of everything this device's games saved on the card. That
  /// holds when the record couldn't be read too, since the card is taken
  /// then as well. Newer can't win here: a card an emulator has just created
  /// on a new device is newer than the cloud's but holds nothing, and
  /// uploaded it would replace every other device's card.
  ///
  /// Returns the kept copy's path, or null when nothing was written: the copy
  /// couldn't be kept, or the download failed or was abandoned (the copy is
  /// then removed again).
  Future<String?> _takeCloudCardKeepingLocal(
    GameModel game,
    LocalSaveFile local,
    NeoSyncFile cloud,
  ) async {
    final String kept;
    try {
      kept = await keepFirstSyncCopy(local.filePath);
    } catch (e) {
      NeoSyncProvider._log.w(
        'Not taking the cloud card over ${local.filePath}: could not keep '
        "this device's: $e",
      );
      return null;
    }
    var wrote = false;
    try {
      // The kept copy is this device's card: no second copy in the single
      // before-download slot.
      wrote = await _autoDownloadCloudSave(
        game,
        cloud,
        target: local.filePath,
        backUpFirst: false,
      );
    } finally {
      // Only while the card is as it was: a write that failed part way has
      // changed it, and the copy is then all that holds this device's card.
      if (!wrote && await _sameBytes(kept, local.filePath)) {
        try {
          await File(kept).delete();
        } on FileSystemException {
          // Left for the tidy; the card itself wasn't written.
        }
      }
    }
    if (!wrote) return null;
    NeoSyncProvider._log.i(
      '${local.filePath} synced here for the first time: took the cloud card, '
      "kept this device's as $kept",
    );
    return kept;
  }

  /// Whether [cloud] is the same save as [local], a file in a custom folder:
  /// its emulator's own row, one uploaded before rows named an emulator, or,
  /// for a memory card, a row of an emulator writing the same card format.
  bool _sameCustomSave(NeoSyncFile cloud, LocalSaveFile local) {
    final emulator = local.customFolderEmulator;
    if (emulator == null) return false;
    final other = cloud.emulator;
    return other == null ||
        other == emulator ||
        (isSharedMemoryCard(local.filePath) &&
            CloudPathBuilder.sameMemoryCardFormat(other, emulator));
  }

  /// Whether this device has no NeoSync record of the save at [filePath],
  /// under its path as listed or as a download records it (normalised).
  /// True when the record can't be read, which keeps this device's copy.
  Future<bool> _neverSynced(String filePath) async =>
      await _syncRecord(filePath) == null;

  /// This device's NeoSync record of the save at [filePath], kept under its
  /// path as listed or, by a download placed by the resolver, normalised.
  Future<Map<String, dynamic>?> _syncRecord(String filePath) =>
      SyncRepository.getSyncRecord(NeoSyncProvider.kSyncProviderId, filePath);

  /// Whether the files at [a] and [b] hold the same bytes; false when either
  /// can't be read.
  Future<bool> _sameBytes(String a, String b) async {
    try {
      return listEquals(
        await File(a).readAsBytes(),
        await File(b).readAsBytes(),
      );
    } on FileSystemException {
      return false;
    }
  }

  /// Records [local] as in sync with [cloud], which holds the same bytes.
  Future<void> _recordInSync(LocalSaveFile local, NeoSyncFile cloud) async {
    try {
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        local.filePath,
        local.lastModified.millisecondsSinceEpoch,
        cloud.fileModifiedAtTimestamp ?? 0,
        local.fileSize,
        fileHash: cloud.checksum,
      );
    } catch (e) {
      NeoSyncProvider._log.w(
        'Could not record ${local.filePath} as synced: $e',
      );
    }
  }

  /// Downloads [cloud], the cloud's copy of [local], to a file beside it (see
  /// [cloudCopyBackupPath]) before this device's copy replaces it in the
  /// cloud. [ok] is false when it couldn't be kept, and the upload must wait;
  /// [keptPath] is where it went, or null when there was nothing to keep: the
  /// cloud's copy holds this device's bytes, so no other progress is lost.
  ///
  /// A copy already kept for this cloud version (same name, same size) is
  /// reused, so a pass after a failed upload doesn't fetch it again. Not
  /// under the name without a time or checksum: that one is the same for
  /// every cloud version.
  Future<({bool ok, String? keptPath})> _keepCloudCopy(
    LocalSaveFile local,
    NeoSyncFile cloud,
  ) async {
    try {
      return await _neoSyncService.keepCloudCopy(
        local.filePath,
        await File(local.filePath).readAsBytes(),
        fileId: cloud.id,
        modifiedAt: cloud.fileModifiedAtTimestamp,
        checksum: cloud.checksum,
        fileSize: cloud.fileSize,
      );
    } catch (e) {
      NeoSyncProvider._log.w(
        'Could not keep the cloud copy of ${local.filePath}: $e',
      );
      return (ok: false, keptPath: null);
    }
  }

  /// Uploads a single local save/state file for [game].
  ///
  /// Standalone emulators (Switch/Eden, ARMSX2, DuckStation, ...) are ALWAYS
  /// routed through the user-configured custom save folder: the file is sent
  /// with `type='custom'`, the system folder name and the emulator unique id so
  /// the backend stores it under `v2/custom/<emulator>/<relative>`. Everything
  /// else (RetroArch cores) keeps the standard `v2/saves|states/<system>/...`
  /// layout resolved from the core folder. When the file is not inside a custom
  /// folder and no RetroArch core can be resolved, the upload is skipped.
  Future<Map<String, dynamic>> _uploadLocalFileForGame(
    GameModel game,
    File file, {
    Set<String> alsoKept = const {},
  }) async {
    final system = await _getSystemForGame(game);
    if (system == null) {
      return {'success': false, 'message': 'system not found'};
    }
    if (!system.neosync.sync) {
      return {'success': false, 'message': 'sync disabled'};
    }
    // A newer cloud copy the upload finds is only written while no launch of
    // this game (or, where its system's games share memory cards, of that
    // system) has gone ahead without it, and, while the game may still be
    // open in an emulator, only by its launch. Asked when the copy is in, so
    // a launch that started during the upload counts.
    SyncDeadline? deadline() =>
        _launchDeadlineFor(game.romname, system.folderName);
    Future<Map<String, dynamic>> afterUpload(
      Map<String, dynamic> result,
    ) async {
      if (result['abandoned'] == true &&
          identical(deadline(), NeoSyncProvider._gameMayBeOpen)) {
        // Not a failed sync: the newer cloud copy waits for the next launch.
        NeoSyncProvider._log.i(
          'Newer cloud copy of ${file.path} left for the next launch: the '
          'game may still be open in an emulator',
        );
        return {...result, 'leftForLaunch': true};
      }
      if (result['remoteNewer'] == true) {
        // NeoSync kept a newer cloud copy instead of this one (another
        // device's): not a failed sync. The cloud copy is taken by the next
        // launch, or by the next pass once the game is closed, and this
        // device's copy is kept then.
        NeoSyncProvider._log.i(
          'Newer cloud copy of ${file.path} kept by NeoSync; left for the '
          'next launch'
          '${identical(deadline(), NeoSyncProvider._gameMayBeOpen) ? ' (the game may still be open in an emulator)' : ''}',
        );
        return {...result, 'leftForLaunch': true};
      }
      final before = result['replacedHash'];
      if (result['downloaded'] == true &&
          before is String &&
          _launchOfOpenGame(game.romname, system.folderName, file.path)) {
        // The upload took a newer cloud copy at a launch of a game that may
        // still be open: kept, and recorded, as a launch's own download is.
        try {
          final now = await file.readAsBytes();
          await _keptAtOpenGameLaunch(
            romName: game.romname,
            systemFolder: system.folderName,
            gameName: game.name,
            savePath: file.path,
            before: before,
            cloudBytes: now,
            unsyncedHere: result['replacedChangedHere'] == true,
          );
        } on FileSystemException catch (e) {
          NeoSyncProvider._log.w('Could not read ${file.path} back: $e');
        }
      }
      return result;
    }

    // 1. Standalone custom folder takes priority over everything else.
    final customInfo = await customFolderSyncInfo(system, file);
    if (customInfo != null) {
      NeoSyncProvider._log.i(
        'Upload: ${file.path} -> custom folder '
        '(${customInfo.systemFolderName}/${customInfo.emulatorUniqueId})',
      );
      return _afterNewerCloudCopy(
        await afterUpload(
          await _neoSyncService.syncFile(
            file,
            game.name,
            customFilename: customInfo.relativePath,
            systemId: customInfo.systemFolderName,
            emulatorId: customInfo.emulatorUniqueId,
            gameHash: await _resolveGameHashForUpload(game),
            isState: false,
            type: 'custom',
            deadline: deadline,
          ),
        ),
        game.name,
        file.path,
        alsoKept: alsoKept,
      );
    }

    // 2. RetroArch / standard v2 layout.
    final savesPath = await _getRetroArchSavesPath();
    final statesPath = await _getRetroArchStatesPath();

    String basePath = file.parent.path;
    bool isState = false;

    if (statesPath != null && path.isWithin(statesPath, file.path)) {
      basePath = statesPath;
      isState = true;
    } else if (savesPath != null && path.isWithin(savesPath, file.path)) {
      basePath = savesPath;
      isState = false;
    }

    final relativePath = await _calculateSyncRelativePath(
      game,
      file,
      basePath,
      isState: isState,
      explicitSystemFolder: game.systemFolderName,
    );
    if (relativePath == null) {
      NeoSyncProvider._log.w(
        'Upload skipped for ${game.name}: no resolvable sync path',
      );
      return {'success': false, 'message': 'no resolvable sync path'};
    }

    final parsed = CloudPathBuilder.parse(relativePath);
    // RetroArch saves use the v1-style relative path, which the cloud path
    // parser cannot see an emulator in, so derive the RetroArch slug from the
    // save's core folder (ground truth), falling back to the game metadata.
    final emulatorId =
        parsed?.emulatorSlug ??
        await _resolveRetroArchEmulatorSlug(file, basePath) ??
        _retroArchCoreSlugFromGame(game);
    return _afterNewerCloudCopy(
      await afterUpload(
        await _neoSyncService.syncFile(
          file,
          game.name,
          customFilename: relativePath,
          systemId: parsed?.system ?? game.systemFolderName,
          emulatorId: emulatorId,
          gameHash: await _resolveGameHashForUpload(game),
          isState: isState,
          scope: parsed?.scope,
          type: _syncTypeForFile(file, isState: isState),
          deadline: deadline,
          identity: () => retroArchSaveIdentity(
            file.path,
            root: basePath,
            isState: isState,
          ),
        ),
      ),
      game.name,
      file.path,
      alsoKept: alsoKept,
    );
  }

  /// After an upload of the save at [savePath] whose cloud copy turned out
  /// newer and was downloaded over it instead: this device's save was kept
  /// as its own copy ([NeoSyncService.syncFile]'s `keptLocalPath`). The
  /// save's copies are tidied with that one kept, and the bell says what
  /// happened. Returns [result].
  ///
  /// [alsoKept] are other copies of the save just kept (the other device's,
  /// by the same pass), kept by that tidy too.
  Future<Map<String, dynamic>> _afterNewerCloudCopy(
    Map<String, dynamic> result,
    String gameName,
    String savePath, {
    Set<String> alsoKept = const {},
  }) async {
    final kept = result['keptLocalPath'];
    if (result['downloaded'] == true && kept is String) {
      await tidyKeptCopies(
        savePath,
        sources: neoSyncKeptCopySources,
        justKept: {kept, ...alsoKept},
      );
      reportNewerCloudCopy(gameName: gameName, savePath: savePath);
    }
    // NeoSync refused the upload because the cloud copy had moved on (save
    // revisions): it kept the cloud's copy beside this one, then sent this
    // one over it.
    final keptCloud = result['keptCloudPath'];
    if (keptCloud is String) {
      await tidyKeptCopies(
        savePath,
        sources: neoSyncKeptCopySources,
        justKept: {keptCloud, ...alsoKept},
      );
      if (result['success'] == true) {
        reportKeptCloudCopy(
          gameName: gameName,
          savePath: savePath,
          backupPath: keptCloud,
        );
      }
    }
    return result;
  }

  /// Descarga automáticamente un save de la nube
  ///
  /// Also returns false when a download was abandoned at the deadline of a
  /// launch of [game] (or, on a system whose games share memory cards, of
  /// any of its games) still running, so it is never taken for a synced save.
  ///
  /// With [backUpFirst] false the file isn't first copied to the single
  /// before-download slot: the caller has kept it already.
  ///
  /// With [onlyWhereNothingIs], for a cloud save the listing found no local
  /// copy of, nothing is written where something is already on disk: the
  /// listing skips some files (any over its size limit, such as a large PS2
  /// memory card), and "not listed" is not "not there" (NEO-272). Such a path
  /// is left as it is, and counts as done.
  Future<bool> _autoDownloadCloudSave(
    GameModel game,
    NeoSyncFile cloudSave, {
    String? target,
    bool backUpFirst = true,
    bool onlyWhereNothingIs = false,
  }) async {
    try {
      // 1. Resolve the local path universally, unless the local file the
      // cloud save was matched with is given.
      final localPaths = target != null
          ? [target]
          : await resolveCloudFileToLocalPath(game, cloudSave);
      if (localPaths.isEmpty) {
        // A cloud save NeoStation can't place can never sync, so skipping it
        // isn't a failure.
        NeoSyncProvider._log.w(
          'Auto-download: no path for ${cloudSave.fileName} '
          '(${game.name}); skipping',
        );
        return true;
      }

      // Verificar si el sistema tiene sync deshabilitado
      final system = await _getSystemForGame(game);
      if (system != null && !system.neosync.sync) {
        NeoSyncProvider._log.w(
          'Auto-download: sync disabled for ${system.realName}; '
          'skipping ${cloudSave.fileName}',
        );
        return false;
      }

      NeoSyncProvider._log.i(
        'Auto-download: ${cloudSave.fileName} -> ${localPaths.join(', ')}',
      );
      final systemFolder = system?.folderName ?? game.systemFolderName;
      // Each target written, or left as it is on purpose.
      bool allDone = true;
      for (final localPath in localPaths) {
        final localFile = File(localPath);
        // Not followed: a link there is something there too.
        if (onlyWhereNothingIs &&
            await FileSystemEntity.type(localPath, followLinks: false) !=
                FileSystemEntityType.notFound) {
          // A download cut short before the save appeared would otherwise
          // stay beside it for good, hidden from every list: it only ever
          // holds the cloud's bytes. Only a plain file.
          final partial = File(neoSyncPartialPath(localPath));
          try {
            if (await FileSystemEntity.type(partial.path, followLinks: false) ==
                FileSystemEntityType.file) {
              await partial.delete();
            }
          } on FileSystemException {
            // Tried again on the next sync.
          }
          NeoSyncProvider._log.i(
            'Auto-download: ${cloudSave.fileName} not placed at $localPath: '
            'something not in the save listing is already there; left as it '
            'is',
          );
          continue;
        }

        // 2. Crear directorio si no existe
        await localFile.parent.create(recursive: true);

        // 3. Descargar el archivo
        final done = await _downloadCloudFile(
          cloudSave,
          localFile,
          deadline: () => _launchDeadlineFor(game.romname, systemFolder),
          backUpFirst: backUpFirst,
          onlyWhereNothingIs: onlyWhereNothingIs,
          game: (
            romName: game.romname,
            systemFolder: systemFolder,
            gameName: game.name,
          ),
        );
        if (!done) allDone = false;
      }

      return allDone;
    } on QuotaExceededException {
      rethrow;
    } catch (e) {
      NeoSyncProvider._log.w(
        'Error auto-downloading save for ${game.name}: $e',
      );
      return false;
    }
  }

  /// Busca TODOS los archivos de guardado locales para un juego específico (saves y states)
  /// Whether [candidate] (a filename or full path, case-insensitive) refers to
  /// a save/state of the game with [romName].
  ///
  /// The ROM name must end at a word boundary (`.`, `_`, space, `[`, `(`, `/`),
  /// so a save like `mvsc2u.zip.eeprom` never matches the game `mvsc` the way a
  /// plain substring check would. A plain substring check is what uploaded the
  /// orphan Naomi EEPROM under the unrelated CPS2 "Clash of Super Heroes".
  bool _saveBelongsToRom(String candidate, String romName) {
    final g = romName.trim().toLowerCase();
    if (g.isEmpty) return false;
    final c = candidate.toLowerCase();
    if (c == g) return true;
    const boundaries = ['.', '_', ' ', '[', '(', '/'];
    for (final b in boundaries) {
      if (c.contains('$g$b')) return true;
    }
    // The ROM name as the final path segment (a game folder).
    return c.endsWith('/$g');
  }

  /// Canonical, OS-independent key for a save path used to match a local file
  /// with its cloud counterpart. Drops the `saves/`/`states/` root and
  /// normalizes separators and case, so Windows/macOS (case-insensitive) and
  /// Android/Linux (case-sensitive) agree on the identity of a save.
  String _canonicalSaveKey(String rawPath) =>
      CloudPathBuilder.canonicalSaveKey(rawPath);

  /// Whether [cloudFile] is the cloud copy of the local [localFile].
  ///
  /// The `type` is cross-checked against the local `saves/`/`states/` root so a
  /// save and a save state that share a basename never match each other.
  ///
  /// A card in RetroArch's system folder never matches another emulator's
  /// card of the same name (type custom).
  ///
  /// A shared memory card in a standalone emulator's custom folder only
  /// matches cards of emulators that write the same card format
  /// ([CloudPathBuilder.sameMemoryCardFormat]), or one uploaded before saves
  /// named an emulator: an AetherSX2 card is a PCSX2 card, but another
  /// format's card of the same name is a different card.
  bool _cloudMatchesLocal(NeoSyncFile cloudFile, LocalSaveFile localFile) {
    if (localFile.inRetroArchSystemFolder && cloudFile.type == 'custom') {
      return false;
    }
    final emulator = localFile.customFolderEmulator;
    if (emulator != null &&
        cloudFile.type == 'custom' &&
        cloudFile.emulator != null &&
        !CloudPathBuilder.sameMemoryCardFormat(cloudFile.emulator!, emulator) &&
        isSharedMemoryCard(localFile.filePath)) {
      return false;
    }
    final cloudPath = cloudFile.filePath.isNotEmpty
        ? cloudFile.filePath
        : cloudFile.fileName;
    return CloudPathBuilder.cloudMatchesLocalPath(
      cloudPath,
      localFile.cloudPath ?? localFile.relativePath,
      cloudType: cloudFile.type,
    );
  }

  /// The local saves and states of [game] that NeoSync syncs.
  ///
  /// A copy NeoStation downloaded into a card's cloud-path folder before cards
  /// were matched by that path is left out while the card the core uses is
  /// there, unless [includeCardCopies] (RomM pairs files by name and keeps
  /// them all). With [includeGoneSaves], a save that is gone but has kept
  /// copies is included too, with a size of -1 (see [locateKeptCopySaves]).
  ///
  /// Cards a RetroArch core keeps in RetroArch's system folder are included.
  Future<List<LocalSaveFile>> _findGameSaveFiles(
    GameModel game, {
    bool includeCardCopies = false,
    bool includeGoneSaves = false,
  }) async {
    try {
      // 1. Obtener el sistema para resolver sus rutas JSON
      final system = await _getSystemForGame(game);
      if (system == null) return [];

      // Verificar si el sistema tiene sync deshabilitado
      if (!system.neosync.sync) return [];

      // 2. Resolver rutas universales desde el JSON
      final resolvedFolders = await resolveUniversalPaths(system, game: game);
      if (resolvedFolders.isEmpty) return [];

      // 3. Escanear archivos en esas rutas pero en un Isolate para no bloquear la UI
      final List<File> allFiles = [];
      const int maxFileSize = 10 * 1024 * 1024; // 10MB

      // Execute heavy listing and filtering in background. An unreadable
      // subfolder is skipped rather than failing the listing: an empty list
      // here means "no local saves", and the sync would then download the
      // cloud saves over the readable local ones.
      final listing = await Isolate.run(() async {
        final skipped = <String>[];
        final paths = await listSaveFilePaths(
          resolvedFolders,
          maxFileSize: maxFileSize,
          skipped: skipped,
        );
        final gone = includeGoneSaves
            ? await goneSavesWithKeptCopies(resolvedFolders)
            : const <String>[];
        return (paths: paths, skipped: skipped, gone: gone);
      });
      _logUnreadable(listing.skipped);

      allFiles.addAll(listing.paths.map((path) => File(path)));
      allFiles.addAll(listing.gone.map((path) => File(path)));

      // The cards a RetroArch core keeps in RetroArch's system folder. One a
      // listing above found already (a system folder inside the saves folder,
      // or a custom folder set to the card folder) is still marked as one; a
      // custom folder's claim wins below.
      final systemCards = <String>{};
      if (_sharesMemoryCards(system.folderName)) {
        final cardFolder = await _retroArchSystemCardFolder(system.folderName);
        final cards = [
          if (cardFolder != null) ...[
            ...await _listRetroArchSystemCards(
              system,
              cardFolder,
              maxFileSize: maxFileSize,
            ),
            if (includeGoneSaves)
              ...await goneSavesWithKeptCopies([cardFolder], recursive: false),
          ],
        ];
        for (final card in cards) {
          systemCards.add(card);
          if (!allFiles.any((file) => path.equals(file.path, card))) {
            allFiles.add(File(card));
          }
        }
      }

      // 4. Filtrar archivos según el sistema
      final List<LocalSaveFile> matchingFiles = [];
      // Removed once, by the system's own extensions, so a dot in the title
      // stays ("Super Mario Bros. 3" never becomes "Super Mario Bros").
      final gameRomName = romStem(
        game.romname,
        extensions: system.extensions,
      ).toLowerCase();

      final statesPath = await _getRetroArchStatesPath();
      final savesPath = await _getRetroArchSavesPath();
      final customFolders =
          await NeoSyncSaveFolderRepository.getFoldersForSystem(
            system.folderName,
          );

      for (final file in allFiles) {
        try {
          final fileName = path.basename(file.path).toLowerCase();
          bool isMatch = false;
          // A memory card every game of the system shares (PS2, Dreamcast) is
          // every game's; any other file, a save state too, is matched by the
          // ROM's name as on any other system.
          final isCard = isSystemMemoryCard(system.folderName, file.path);

          if (isCard) {
            isMatch = true;
          } else if (system.folderName == 'dc' &&
              _isFlycastPerGameVmuName(fileName)) {
            // Not synced: see [_isFlycastPerGameVmuName].
          } else {
            // Standard systems match by ROM name with a word boundary, so
            // mvsc2u.zip.eeprom can never match the game "mvsc". The full path
            // is also checked in case the game name lives in the containing
            // folder instead of the file itself (e.g. Switch).
            final fullPathLower = file.path.toLowerCase();

            if (_saveBelongsToRom(fileName, gameRomName) ||
                _saveBelongsToRom(fullPathLower, gameRomName)) {
              isMatch = true;
            } else if (system.folderName == 'switch' &&
                game.titleId != null &&
                game.titleId!.isNotEmpty &&
                fullPathLower.contains(game.titleId!.toLowerCase())) {
              // Switch special case: match by Title ID in the path
              isMatch = true;
            }
          }

          if (isMatch) {
            final stat = await file.stat();

            String basePath = file.parent.path;
            bool isState = false;

            if (statesPath != null && path.isWithin(statesPath, file.path)) {
              basePath = statesPath;
              isState = true;
            } else if (savesPath != null &&
                path.isWithin(savesPath, file.path)) {
              basePath = savesPath;
              isState = false;
            }

            // Standalone custom folders store the save relative to the folder
            // root, and that same relative path is what the cloud keeps, so the
            // local/cloud match must use it too (never the default parent dir).
            final customRoot = customRootForPath(customFolders, file.path);
            final customEmulator = customFolderEmulator(
              customFolders,
              customRoot,
            );
            final relativePath = customRoot != null
                ? path
                      .relative(file.path, from: customRoot)
                      .replaceAll('\\', '/')
                : _calculateRelativePath(file, basePath, isState: isState);
            // A card in the RetroArch saves folder, or in RetroArch's system
            // folder, goes to the cloud under its system's fixed path, so it
            // is matched by that path.
            final inSystemFolder =
                customRoot == null &&
                systemCards.any((card) => path.equals(card, file.path));
            final cloudPath =
                isCard &&
                    customRoot == null &&
                    (basePath == savesPath || inSystemFolder)
                ? CloudPathBuilder.sharedCardPath(
                    system.folderName,
                    path.basename(file.path),
                  )
                : null;

            matchingFiles.add(
              LocalSaveFile(
                filePath: file.path,
                fileName: path.basename(file.path),
                fileSize: stat.size,
                lastModified: stat.modified,
                gameName: isCard ? '${system.realName} Shared' : game.name,
                isSynced: false,
                relativePath: relativePath,
                cloudPath: cloudPath,
                inRetroArchSystemFolder: inSystemFolder,
                customFolderEmulator: customEmulator,
              ),
            );
          }
        } catch (e) {
          NeoSyncProvider._log.e('Error matching file: $e');
        }
      }

      // A copy NeoStation downloaded into the folder a card's cloud path names
      // (`<saves>/PS2/<card>`) before cards were matched by that path stays on
      // disk, but isn't synced while the card the core uses is there: written
      // when it was downloaded, it can look newer than the cloud copy and be
      // uploaded over it.
      if (!includeCardCopies && savesPath != null) {
        // Exactly the folder NeoStation created, case included, so a real card
        // in a `ps2` folder (sorted by content directory) is never taken for
        // a copy.
        // Never a card in RetroArch's system folder: with the system folder
        // set to the saves folder, Flycast's card folder is `<saves>/dc`.
        bool atOwnCloudPath(LocalSaveFile file) =>
            !file.inRetroArchSystemFolder &&
            file.cloudPath != null &&
            path.normalize(file.filePath) ==
                path.normalize(
                  path.join(
                    savesPath,
                    file.cloudPath!.substring(
                      CloudPathBuilder.legacySavePrefix.length,
                    ),
                  ),
                );
        final extras = matchingFiles
            .where(
              (file) =>
                  atOwnCloudPath(file) &&
                  matchingFiles.any(
                    (other) =>
                        !atOwnCloudPath(other) &&
                        other.cloudPath?.toLowerCase() ==
                            file.cloudPath!.toLowerCase(),
                  ),
            )
            .toList();
        for (final extra in extras) {
          NeoSyncProvider._log.d(
            'Not syncing ${extra.filePath}: the card the core uses is synced',
          );
        }
        matchingFiles.removeWhere(extras.contains);

        // Where the RetroArch core is set up, its shared cards live in the
        // system folder: a file named like one elsewhere in the saves folder
        // (a copy an older NeoStation downloaded into `<saves>/PS2/`) isn't
        // synced, so the cloud card goes into the system folder before the
        // game starts, not into a copy the core never reads.
        if (await _retroArchSystemCardHome(system.folderName) != null) {
          final elsewhere = matchingFiles
              .where(
                (file) =>
                    !file.inRetroArchSystemFolder &&
                    file.cloudPath != null &&
                    CloudPathBuilder.isRetroArchSystemCardName(
                      system.folderName,
                      file.fileName,
                    ),
              )
              .toList();
          for (final file in elsewhere) {
            NeoSyncProvider._log.d(
              'Not syncing ${file.filePath}: the core keeps this card in '
              'the system folder',
            );
          }
          matchingFiles.removeWhere(elsewhere.contains);
        }
      }

      return matchingFiles;
    } catch (e) {
      NeoSyncProvider._log.e('Error in universal _findGameSaveFiles: $e');
      return [];
    }
  }

  /// Busca archivo de guardado local para un juego específico (legacy method - returns first match)
  Future<LocalSaveFile?> _findGameSaveFile(GameModel game) async {
    final allFiles = await _findGameSaveFiles(game);
    return allFiles.isNotEmpty ? allFiles.first : null;
  }

  // ── Public reuse hooks for other sync providers (e.g. RomM) ───────────────

  /// Locates local save/state files for [game], reusing NeoSync's path
  /// resolution and filename matching. Each [LocalSaveFile.relativePath] is
  /// prefixed with `saves/` or `states/` so callers can tell them apart.
  ///
  /// The cards a RetroArch core keeps in RetroArch's system folder are among
  /// them ([LocalSaveFile.inRetroArchSystemFolder]), beside every other file
  /// named like a save of the game: RomM decides which of them a sync uses.
  Future<List<LocalSaveFile>> locateGameSaveFiles(GameModel game) =>
      _findGameSaveFiles(game, includeCardCopies: true);

  /// [game]'s saves, as [locateGameSaveFiles] finds them, plus those that are
  /// gone but have kept copies beside where they were, so one can be put
  /// back. A gone save's size is -1. For the kept copies list only: a sync
  /// never sees a save that isn't there.
  Future<List<LocalSaveFile>> locateKeptCopySaves(GameModel game) =>
      _findGameSaveFiles(game, includeCardCopies: true, includeGoneSaves: true);

  /// Every folder saves are synced from: RetroArch's save and state folders
  /// and each system's custom save folders. Kept copies of saves sit beside
  /// the saves, so this is where all of them are found, in subfolders too;
  /// those beside the cards in RetroArch's system folder are in
  /// [keptCopyCardFolders].
  Future<List<String>> keptCopyFolders() async {
    final folders = <String>{};
    final saves = await _getRetroArchSavesPath();
    if (saves != null && saves.isNotEmpty) folders.add(saves);
    final states = await _getRetroArchStatesPath();
    if (states != null && states.isNotEmpty) folders.add(states);
    try {
      folders.addAll(
        (await NeoSyncSaveFolderRepository.getAllFolderPaths()).where(
          (f) => f.isNotEmpty,
        ),
      );
    } catch (e) {
      NeoSyncProvider._log.e('Error reading custom save folders: $e');
    }
    return folders.toList();
  }

  /// The folders of RetroArch's system folder holding the memory cards its
  /// cores share between a system's games. Kept copies of those cards sit
  /// directly in them; their subfolders hold other files (Flycast's
  /// textures), so only their top level is looked in.
  Future<List<String>> keptCopyCardFolders() => _retroArchSystemCardFolders();

  /// Resolves candidate local destination paths for a cloud file named
  /// [relativeName] (e.g. `saves/Game.srm` or `states/Game.state`) belonging to
  /// [game]. Returns an empty list if no destination can be resolved.
  Future<List<String>> resolveLocalTargetPaths(
    GameModel game,
    String relativeName,
  ) => resolveCloudFileToLocalPath(
    game,
    localTargetCloudFile(game, relativeName),
    includeSystemCards: false,
  );

  /// Every save in the cloud for this account: the list fetched within the
  /// last [NeoSyncProvider._cloudListMaxAge], or a fresh one. Null when it
  /// can't be fetched.
  Future<List<NeoSyncFile>?> _cloudFileList() async {
    final account = _authService?.currentUser?.id;
    final fetchedAt = _filesFetchedAt;
    final fresh =
        fetchedAt != null &&
        _filesAccountId == account &&
        _now().difference(fetchedAt) < NeoSyncProvider._cloudListMaxAge;
    var cloudFiles = _files;
    if (!fresh) {
      // A list asked for before a save was deleted may still have it in, so
      // it's asked for once more; should a delete overtake that one too,
      // it's used for this sync only. A list that is kept counts as fresh
      // only if asked for since the last "stale" mark.
      for (var attempt = 1; attempt <= 2; attempt++) {
        final generation = _filesGeneration;
        final removals = _filesRemovals;
        final result = await _neoSyncService.getAllFiles();
        if (result['success'] != true) return null;
        cloudFiles = result['files'];
        if (removals == _filesRemovals) {
          _files = cloudFiles;
          if (generation == _filesGeneration) {
            _filesFetchedAt = _now();
            _filesAccountId = account;
          }
          break;
        }
      }
    }
    return cloudFiles;
  }

  /// Obtiene TODOS los archivos de guardado de la nube para un juego específico
  ///
  /// Returns null when the cloud list can't be fetched.
  Future<List<NeoSyncFile>?> _getCloudSaveFilesForGame(GameModel game) async {
    try {
      // 1. Obtener el sistema para resolver sus características
      final system = await _getSystemForGame(game);
      if (system == null) return [];

      // Verificar si el sistema tiene sync deshabilitado
      if (!system.neosync.sync) return [];

      final cloudFiles = await _cloudFileList();
      if (cloudFiles == null) return null;

      // Removed once, by the system's own extensions, so a dot in the title
      // stays ("Super Mario Bros. 3" never becomes "Super Mario Bros").
      final gameRomName = romStem(
        game.romname,
        extensions: system.extensions,
      ).toLowerCase();
      final List<NeoSyncFile> matchingFiles = [];

      for (final cloudFile in cloudFiles) {
        if (_isKeptCopyInCloud(cloudFile)) continue;
        final fileName = path.basename(cloudFile.fileName).toLowerCase();
        bool isMatch = false;

        // As for local files: a card every game of the system shares is
        // every game's, any other file (a save state too) its own game's.
        if (isSystemMemoryCard(system.folderName, fileName)) {
          isMatch = true;
        } else if (system.folderName == 'dc' &&
            _isFlycastPerGameVmuName(fileName)) {
          // Not synced: see [_isFlycastPerGameVmuName].
        } else {
          // Standard systems match by ROM name with a word boundary. The full
          // cloud path is checked too in case it lives in folders (e.g. Switch).
          final fullCloudPathLower =
              (cloudFile.filePath.isNotEmpty
                      ? cloudFile.filePath
                      : cloudFile.fileName)
                  .toLowerCase();

          if (_saveBelongsToRom(fileName, gameRomName) ||
              _saveBelongsToRom(fullCloudPathLower, gameRomName)) {
            isMatch = true;
          } else if (system.folderName == 'switch' &&
              game.titleId != null &&
              game.titleId!.isNotEmpty &&
              fullCloudPathLower.contains(game.titleId!.toLowerCase())) {
            // Switch standalone (Eden, ...) saves are keyed by Title ID in the
            // custom folder relative path, not by the ROM file name.
            isMatch = true;
          }
        }

        if (isMatch) {
          matchingFiles.add(cloudFile);
        }
      }

      // Collapse legacy duplicates (same canonical path + kind) keeping the
      // newest content, then order newest-content first so callers that take the
      // first match always get the most recent version of the save.
      final byKey = <String, NeoSyncFile>{};
      for (final file in matchingFiles) {
        // Two emulators' custom saves of the same name are different saves,
        // unless they are memory cards of the same format (matched in
        // [_cloudMatchesLocal]).
        final emulator = file.type == 'custom' ? '|${file.emulator}' : '';
        final key = '${_canonicalSaveKey(file.filePath)}|${file.type}$emulator';
        final current = byKey[key];
        if (current == null ||
            (file.fileModifiedAtTimestamp ?? 0) >
                (current.fileModifiedAtTimestamp ?? 0)) {
          byKey[key] = file;
        }
      }
      final deduped = byKey.values.toList()
        ..sort(
          (a, b) => (b.fileModifiedAtTimestamp ?? 0).compareTo(
            a.fileModifiedAtTimestamp ?? 0,
          ),
        );
      return deduped;
    } catch (e) {
      NeoSyncProvider._log.e(
        'Error getting cloud save files for ${game.name}: $e',
      );
      return null;
    }
  }

  /// Obtiene archivo de guardado de la nube para un juego específico (legacy method - returns first match)
  Future<NeoSyncFile?> _getCloudSaveForGame(
    GameModel game, {
    LocalSaveFile? localSave,
  }) async {
    final allFiles = await _getCloudSaveFilesForGame(game) ?? const [];
    return allFiles.isNotEmpty ? allFiles.first : null;
  }

  /// Calcula el estado de sincronización para un juego basado en save local y de nube
  Future<neo_sync.GameSyncStatus> _calculateGameSyncStatus(
    LocalSaveFile? localSave,
    NeoSyncFile? cloudSave,
  ) async => (await _compareWithCloud(localSave, cloudSave)).status;

  /// [_calculateGameSyncStatus], and whether the save changed both on this
  /// device and in the cloud since the last sync. Then the status is still
  /// [neo_sync.GameSyncStatus.localOnly] (this device's copy wins), but the
  /// cloud's copy is kept before it is replaced.
  Future<({neo_sync.GameSyncStatus status, bool bothChanged})>
  _compareWithCloud(LocalSaveFile? localSave, NeoSyncFile? cloudSave) async {
    if (localSave == null && cloudSave == null) {
      return (status: neo_sync.GameSyncStatus.noSaveFound, bothChanged: false);
    }

    if (localSave == null && cloudSave != null) {
      return (status: neo_sync.GameSyncStatus.cloudOnly, bothChanged: false);
    }

    if (localSave != null && cloudSave == null) {
      return (status: neo_sync.GameSyncStatus.localOnly, bothChanged: false);
    }

    // Ambos tienen saves, verificar sincronización comparando timestamps y hashes
    assert(localSave != null && cloudSave != null);

    try {
      // Leer el archivo local para calcular hash
      final localFile = File(localSave!.filePath);
      if (!localFile.existsSync()) {
        return (
          status: neo_sync.GameSyncStatus.localOnly,
          bothChanged: false,
        ); // Archivo local desapareció
      }

      final localBytes = await localFile.readAsBytes();
      final localHash = _neoSyncService.calculateFileHash(localBytes);

      // Comparar hashes si están disponibles
      final cloudHash = cloudSave!.checksum;
      final hashesMatch = cloudHash != null && localHash == cloudHash;

      // 1. Si los hashes coinciden → Contenido idéntico
      if (hashesMatch) {
        return (status: neo_sync.GameSyncStatus.upToDate, bothChanged: false);
      }

      // 2. Si los hashes NO coinciden (contenido diferente), evaluar el estado guardado.
      final syncState = await _syncRecord(localSave.filePath);

      final cloudTime = cloudSave.fileModifiedAtTimestamp ?? 0;
      final localTime = localSave.lastModified.millisecondsSinceEpoch;

      // A cloud version this device looked at and left alone (another core's
      // save state, see [_leavesOtherCoresState]) is already dealt with: not
      // a change in the cloud. A new version is considered afresh: one with
      // another checksum or, listed with none, a later time. So is the same
      // version once this device's state comes from another core.
      final seen = seenCloudHashFor(syncState, localBytes);
      final cloudSeen =
          seen != null &&
          (cloudHash == null || cloudHash.isEmpty
              ? cloudTime <= (syncState!['cloud_updated_at'] as int)
              : seen.toLowerCase() == cloudHash.toLowerCase());

      if (syncState != null) {
        final savedLocalTime = syncState['local_modified_at'] as int;
        final savedCloudTime = syncState['cloud_updated_at'] as int;

        // See [saveChangedHere]: an emulator rewriting the same save moves
        // its time without changing it.
        final localChanged = saveChangedHere(
          localTime: localTime,
          localHash: localHash,
          savedTime: savedLocalTime,
          savedHash: syncState['file_hash'] as String?,
        );
        // A verdict that lapsed (this device's state comes from another core
        // now) leaves the cloud time seen where the refusal moved it, for a
        // version listed with no checksum: that version counts as new again.
        final lapsed = seen == null && syncState['seen_cloud_hash'] != null;
        final cloudChanged = lapsed
            ? cloudTime >= savedCloudTime
            : cloudTime > savedCloudTime && !cloudSeen;

        if (localChanged && !cloudChanged) {
          return (
            status: neo_sync.GameSyncStatus.localOnly,
            bothChanged: false,
          ); // Local avanzó, subir
        } else if (!localChanged && cloudChanged) {
          return (
            status: neo_sync.GameSyncStatus.cloudOnly,
            bothChanged: false,
          ); // Nube avanzó, bajar
        } else if (localChanged && cloudChanged) {
          // Both changed: this device's copy wins, and the caller keeps the
          // cloud's.
          return (status: neo_sync.GameSyncStatus.localOnly, bothChanged: true);
        } else if (cloudSeen) {
          // Neither changed, and the cloud holds the version left alone.
          return (status: neo_sync.GameSyncStatus.upToDate, bothChanged: false);
        } else {
          // Ninguno de los dos cambió desde la última sincronización, pero los hashes son distintos.
          // Fallback a comparar timestamps crudos si no sabemos qué pasó.
          if (localTime > cloudTime) {
            return (
              status: neo_sync.GameSyncStatus.localOnly,
              bothChanged: false,
            );
          } else {
            return (
              status: neo_sync.GameSyncStatus.cloudOnly,
              bothChanged: false,
            );
          }
        }
      }

      // Si NO hay estado guardado (primera vez o borrado), fallback a lógica base
      const int toleranceMs = 2000;
      final timeDiff = (localTime - cloudTime).abs();

      if (timeDiff <= toleranceMs) {
        if (localTime > cloudTime) {
          return (
            status: neo_sync.GameSyncStatus.localOnly,
            bothChanged: false,
          );
        } else {
          return (
            status: neo_sync.GameSyncStatus.cloudOnly,
            bothChanged: false,
          );
        }
      }

      if (localTime > cloudTime) {
        return (status: neo_sync.GameSyncStatus.localOnly, bothChanged: false);
      } else {
        return (status: neo_sync.GameSyncStatus.cloudOnly, bothChanged: false);
      }
    } catch (e) {
      NeoSyncProvider._log.w('Error calculating sync status: $e');
      return (status: neo_sync.GameSyncStatus.localOnly, bothChanged: false);
    }
  }

  /// Actualiza el estado de sincronización de un juego
  void _updateGameSyncState(
    String gameId,
    String gameName,
    neo_sync.GameSyncStatus status, {
    LocalSaveFile? localSave,
    NeoSyncFile? cloudSave,
  }) {
    final currentState = _gameSyncStates[gameId];
    final newState = neo_sync.GameSyncState(
      gameId: gameId,
      gameName: gameName,
      status: status,
      cloudEnabled: currentState?.cloudEnabled ?? true,
      localSave: localSave,
      cloudSave: cloudSave,
      lastSync: DateTime.now(),
    );

    _gameSyncStates[gameId] = newState;
    notify();
  }

  /// Turns cloud sync off for the game the cloud [save] belongs to
  /// ([GameListService.findGameForCloudSave]), as the game's own setting
  /// does: in the library, in this provider's state for the game, and in
  /// [library]'s cached games of its system, which the Recent card builds its
  /// game from. Left on there, a game launched from that card would still
  /// read as synced and upload its save again.
  ///
  /// Whether a game was turned off: false, with nothing changed, when no
  /// single game is found. A failed write throws.
  Future<bool> disableCloudSyncForSave(
    NeoSyncFile save, {
    SqliteDatabaseProvider? library,
  }) async {
    final game = await GameListService.findGameForCloudSave(save);
    if (game == null) return false;
    await GameRepository.updateCloudSyncEnabled(
      game.systemFolder,
      game.filename,
      false,
    );
    await updateGameCloudSyncEnabled(game.filename, false);
    // Only a system the cache holds: a refresh would add one it doesn't.
    if (library != null && library.database.containsKey(game.systemFolder)) {
      await library.refreshSystem(game.systemFolder);
    }
    NeoSyncProvider._log.i(
      'Cloud sync turned off for ${game.systemFolder}/${game.filename} '
      '(its cloud save ${save.filePath} is being deleted)',
    );
    return true;
  }

  /// Actualiza la configuración de sincronización en la nube para un juego
  Future<void> updateGameCloudSyncEnabled(String gameId, bool enabled) async {
    try {
      // systemFolderName and filename resolution for this gameId is not yet implemented;
      // only local state is updated for now.
      final currentState = _gameSyncStates[gameId];
      if (currentState != null) {
        final newState = currentState.copyWith(cloudEnabled: enabled);
        _gameSyncStates[gameId] = newState;
      }

      if (enabled) {
        _updateGameSyncState(
          gameId,
          currentState?.gameName ?? gameId,
          neo_sync.GameSyncStatus.noSaveFound,
        );
      } else {
        _updateGameSyncState(
          gameId,
          currentState?.gameName ?? gameId,
          neo_sync.GameSyncStatus.disabled,
        );
      }
    } catch (e) {
      NeoSyncProvider._log.e('Error updating cloud sync for game $gameId: $e');
    }
  }

  // ==========================================
  // MÉTODOS PÚBLICOS PARA DESCARGA INDIVIDUAL
  // ==========================================

  /// Obtiene la ruta del directorio de saves de RetroArch (método público)
  Future<String?> getRetroArchSavesPath() async {
    return _getRetroArchSavesPath();
  }

  /// Descarga un archivo de la nube a un archivo local (método público)
  Future<void> downloadCloudFile(NeoSyncFile cloudFile, File localFile) async {
    await _downloadCloudFile(cloudFile, localFile);
  }

  /// See [ISyncProvider.rebaselineIgnoredDownload] and
  /// [SyncRepository.resetToFile].
  Future<bool> rebaselineIgnoredDownload(
    String savePath, {
    String? expectedHash,
  }) async {
    try {
      return await SyncRepository.resetToFile(
        NeoSyncProvider.kSyncProviderId,
        savePath,
        expectedHash: expectedHash,
      );
    } catch (e) {
      NeoSyncProvider._log.w(
        'Could not reset the sync record of $savePath: $e',
      );
      return false;
    }
  }

  /// See [ISyncProvider.markChangedOnBothSides].
  Future<bool> markChangedOnBothSides(String savePath) async {
    try {
      return await SyncRepository.markChangedOnBothSides(
        NeoSyncProvider.kSyncProviderId,
        savePath,
      );
    } catch (e) {
      NeoSyncProvider._log.w(
        'Could not update the sync record of $savePath: $e',
      );
      return false;
    }
  }

  /// Helper to calculate relative path for sync, with special handling for Dreamcast
  /// Sincroniza saves antes de iniciar un juego (al estilo Steam)
  Future<void> syncGameSavesBeforeLaunch(
    GameModel game, {
    SyncDeadline? deadline,
  }) async {
    if (!isNeoSyncAuthenticated) return;
    if (game.cloudSyncEnabled != true) return;

    // A save made on another device since the list was fetched must be seen
    // before the game starts, or the game is played on the old one.
    _markCloudListStale(olderThan: NeoSyncProvider._cloudListLaunchMaxAge);
    // Shared memory cards too, even if another game checked them already.
    _processedMultiEmulatorFilesInSession.clear();
    // Registered so a late download of this game, or on a system whose games
    // share memory cards of any of its games, abandons its write once the
    // launch has proceeded, whichever sync started it; games on other systems
    // are not held to this deadline.
    final launchKeys = <String>[];
    try {
      if (deadline != null) {
        _launchDeadlines[game.romname] = deadline;
        launchKeys.add(game.romname);
        final system = await _getSystemForGame(game);
        if (_sharesMemoryCards(system?.folderName)) {
          final key = NeoSyncProvider._systemLaunchKey(system!.folderName);
          _launchDeadlines[key] = deadline;
          launchKeys.add(key);
        }
      }

      // Detectar saves actuales. Only a launch passes a deadline: called
      // without one (turning a game's cloud sync on), nothing is about to
      // start and an emulator may still have a card open.
      await _detectGameSaveFiles(
        game,
        deadline != null ? _GameSyncPass.preLaunch : _GameSyncPass.selection,
      );

      final gameState = _gameSyncStates[game.romname];
      if (gameState == null) return;

      // Always proceed with sync (auto-resolve)

      // Sincronizar solo si es necesario
      if (gameState.status == neo_sync.GameSyncStatus.localOnly &&
          gameState.localSave != null) {
        // Subir save local que no está en la nube
        final file = File(gameState.localSave!.filePath);
        if (file.existsSync()) {
          final result = await _uploadLocalFileForGame(game, file);
          if (result['success'] == true || result['leftForLaunch'] == true) {
            // Actualizar estado después del sync
            await _detectGameSaveFiles(game, _GameSyncPass.preLaunch);
          }
        }
      } else if (gameState.status == neo_sync.GameSyncStatus.cloudOnly &&
          gameState.cloudSave != null) {
        // Descargar save de la nube
        await _autoDownloadCloudSave(game, gameState.cloudSave!);
        // Actualizar estado
        await _detectGameSaveFiles(game, _GameSyncPass.preLaunch);
      }
    } on QuotaExceededException {
      NeoSyncProvider._log.e(
        'Pre-launch sync failed: storage quota exceeded for ${game.name}',
      );
      // Actualizar el estado del juego a quota exceeded
      _updateGameSyncState(
        game.romname,
        game.name,
        neo_sync.GameSyncStatus.quotaExceeded,
      );
    } catch (e) {
      NeoSyncProvider._log.w('Error in pre-launch sync for ${game.name}: $e');
    } finally {
      // Only this launch's own entries: a later launch of the game or system
      // keeps its deadline.
      for (final key in launchKeys) {
        if (identical(_launchDeadlines[key], deadline)) {
          _launchDeadlines.remove(key);
        }
      }
    }
  }

  /// Sincroniza saves después de cerrar un juego (al estilo Steam)
  Future<void> syncGameSavesAfterClose(GameModel game) async {
    if (!isNeoSyncAuthenticated) return;
    if (game.cloudSyncEnabled != true) return;

    try {
      // Pequeña pausa para asegurar que el juego haya terminado de escribir saves
      await Future.delayed(const Duration(seconds: 1));

      // Compare with the cloud as it is now: pick up a save made on another
      // device meanwhile, and drop files deleted there.
      _markCloudListStale(olderThan: NeoSyncProvider._cloudListLaunchMaxAge);
      // The game may have changed a shared memory card that another game
      // checked earlier this session.
      _processedMultiEmulatorFilesInSession.clear();

      // Detectar saves actuales (pueden haber cambiado durante el juego)
      await _detectGameSaveFiles(game, _GameSyncPass.postClose);

      final gameState = _gameSyncStates[game.romname];
      if (gameState == null || gameState.localSave == null) return;

      // Subir el save local (puede haber sido modificado durante el juego)
      final file = File(gameState.localSave!.filePath);
      if (file.existsSync()) {
        final result = await _uploadLocalFileForGame(game, file);
        if (result['success'] == true || result['leftForLaunch'] == true) {
          // Actualizar estado después del sync
          await _detectGameSaveFiles(game, _GameSyncPass.postClose);
        }
      }
    } on QuotaExceededException {
      NeoSyncProvider._log.e(
        'Post-game sync failed: storage quota exceeded for ${game.name}',
      );
      // Actualizar el estado del juego a quota exceeded
      _updateGameSyncState(
        game.romname,
        game.name,
        neo_sync.GameSyncStatus.quotaExceeded,
      );
    } catch (e) {
      NeoSyncProvider._log.w('Error in post-game sync for ${game.name}: $e');
    }
  }
}

/// Builds the [NeoSyncFile] that [NeoSyncCore.resolveLocalTargetPaths]
/// hands to the resolver for a provider-relative name like `saves/<core>/<file>`
/// or `states/<file>`.
///
/// The resolver places by [NeoSyncFile.type] and joins [NeoSyncFile.filePath]
/// onto the save or state directory, because NeoSync's backend stores the path
/// relative to that directory. A caller-supplied name still carries its
/// `saves/`/`states/` root, so that root becomes the type and is stripped here;
/// passing it through wrote RomM saves to `<saves>/saves/<core>/` and states
/// under the saves directory (issue #511).
@visibleForTesting
NeoSyncFile localTargetCloudFile(GameModel game, String relativeName) {
  final match = RegExp(r'^(saves|states)[/\\](.+)$').firstMatch(relativeName);
  final isState = match?.group(1) == 'states';
  final rest = match?.group(2) ?? relativeName;
  return NeoSyncFile(
    id: '',
    fileName: rest,
    filePath: rest,
    fileSize: 0,
    gameName: game.name,
    uploadedAt: DateTime.now(),
    userId: '',
    type: isState ? 'state' : 'save',
  );
}
