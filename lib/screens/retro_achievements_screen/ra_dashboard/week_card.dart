part of '../ra_dashboard.dart';

/// The Achievement-of-the-Week card: resolving the weekly game against the
/// local library and RomM, the download flow, and the card UI.
///
/// All state lives on the host [State]; this extension only moves the
/// methods out of the monolith — behaviour is unchanged. `setState` calls
/// route through the host [rebuild] bridge (`State.setState` is
/// `@protected` and can't be invoked from an extension). The public
/// [RADashboardHubState.selectWeekCard] and
/// [RADashboardHubState.weekCardSelectable] API stays on the host class:
/// ra_content calls it through the hub's GlobalKey, and extension members
/// are library-scoped.
extension _WeekCard on RADashboardHubState {
  void _resolveRommWeekGame(RetroAchievementsProvider raProvider) {
    final gotw = raProvider.gotw;
    final gameId = gotw?.game.id;
    final rommProvider = context.read<RommProvider>();
    final key = '${rommProvider.isConnected}|$gameId|${gotw?.game.title}';
    if (raProvider.ownedWeekGame != null ||
        gameId == null ||
        gameId <= 0 ||
        _rommLookupKey == key) {
      return;
    }
    _rommLookupKey = key;
    if (!rommProvider.isConnected) {
      rebuild(() {
        _rommWeekGame = null;
        _rommWeekGameLoading = false;
        _rommWeekGameLookupFailed = false;
      });
      return;
    }
    rebuild(() {
      _rommWeekGame = null;
      _rommWeekGameLoading = true;
      _rommWeekGameLookupFailed = false;
    });
    final forceRefresh = _forceRommWeekLookup;
    _forceRommWeekLookup = false;
    final epoch = rommProvider.idEpoch;
    rommProvider
        .findRomByRaGameIdResult(
          gameId,
          gotw!.game.title,
          forceRefresh: forceRefresh,
        )
        .then((result) {
          if (!mounted || _rommLookupKey != key) return;
          rebuild(() {
            _rommWeekGame = result.rom;
            _rommWeekGameEpoch = epoch;
            _rommWeekGameLoading = false;
            _rommWeekGameLookupFailed =
                result.status == RommRaLookupStatus.failed;
          });
        });
  }

  void _retryRommWeekLookup(RetroAchievementsProvider raProvider) {
    final gotw = raProvider.gotw;
    if (gotw == null) return;
    _rommLookupKey = null;
    _forceRommWeekLookup = true;
    _resolveRommWeekGame(raProvider);
  }

  Future<void> _downloadWeekGame(
    RommRom rom,
    RetroAchievementsProvider raProvider,
  ) async {
    final rommProvider = context.read<RommProvider>();
    final activeDownload = rommProvider.downloadFor(rom.id);
    if (activeDownload?.status == RommDownloadStatus.downloading) {
      rommProvider.cancelDownload(rom.id);
      return;
    }
    final romFolders = context.read<SqliteConfigProvider>().config.romFolders;
    final fileProvider = context.read<FileProvider>();
    // A copy already on disk (copied by hand, or from before RomM) is linked,
    // as the browse screen does, instead of downloaded again over the top.
    // Not if the server changed since the game was looked up (NEO-311).
    final epoch = _rommWeekGameEpoch ?? rommProvider.idEpoch;
    final found = await rommProvider.findLocalCopyOnceChecked(
      rom,
      romFolders,
      epoch: epoch,
    );
    if (!mounted) return;
    if (!found.checked) {
      // The server hasn't said which account this is, so neither a link nor
      // a download can go ahead.
      AppNotification.showNotification(
        context,
        AppLocale.rommErrorLoadFailed.getString(context),
        type: NotificationType.error,
      );
      return;
    }
    final copy = found.copy;
    if (copy != null) {
      final linked = await rommProvider.linkLocalCopy(rom, copy, epoch: epoch);
      if (!mounted) return;
      AppNotification.showNotification(
        context,
        switch (linked) {
          RommMappingWriteResult.written => AppLocale.rommLinked,
          RommMappingWriteResult.kept => AppLocale.rommDownloaded,
          RommMappingWriteResult.failed => AppLocale.rommLinkFailed,
        }.getString(context),
        type: linked == RommMappingWriteResult.failed
            ? NotificationType.error
            : NotificationType.info,
      );
      if (linked == RommMappingWriteResult.written) {
        await rommProvider.importMetadataIfMissing(rom, copy, fileProvider);
      }
      return;
    }
    final result = await rommProvider.downloadRom(
      rom,
      romFolders: romFolders,
      fileProvider: fileProvider,
      epoch: epoch,
    );
    if (!mounted) return;
    rebuild(() => _weekDownload = result);
    switch (result.status) {
      case RommDownloadStatus.completed:
        AppNotification.showNotification(
          context,
          AppLocale.rommDownloadComplete.getString(context),
          type: NotificationType.success,
        );
        break;
      case RommDownloadStatus.cancelled:
        AppNotification.showNotification(
          context,
          AppLocale.rommDownloadCancelled.getString(context),
          type: NotificationType.info,
        );
        return;
      case RommDownloadStatus.failed:
        AppNotification.showNotification(
          context,
          _rommDownloadErrorMessage(result.error),
          type: NotificationType.error,
        );
        return;
      case RommDownloadStatus.downloading:
        return;
    }

    // The transfer is complete before the normal debounced scan has inserted
    // its user_roms row. Waiting here gives the card a real local target rather
    // than making the player leave/restart to discover it.
    rebuild(() => _weekDownloadIndexing = true);
    await result.indexed.timeout(const Duration(seconds: 30), onTimeout: () {});
    if (!mounted) return;
    await raProvider.refreshAotwLocalGame();
    if (!mounted) return;
    rebuild(() => _weekDownloadIndexing = false);
  }

  String _rommDownloadErrorMessage(RommDownloadError error) {
    switch (error) {
      case RommDownloadError.noSystemMatch:
        return AppLocale.rommNoSystemMatch.getString(context);
      case RommDownloadError.noWritableFolder:
        return AppLocale.rommNoWritableFolder.getString(context);
      case RommDownloadError.notEnoughSpace:
        return AppLocale.rommNotEnoughSpace.getString(context);
      case RommDownloadError.extraction:
      case RommDownloadError.network:
      case RommDownloadError.none:
        return AppLocale.rommDownloadFailed.getString(context);
    }
  }

  Widget _buildWeekCard(
    BuildContext context,
    RetroAchievementsProvider raProvider,
  ) {
    final theme = Theme.of(context);
    final rommProvider = context.watch<RommProvider>();
    final rommLibraryRevision = rommProvider.libraryRevision;
    if (rommLibraryRevision != _seenRommLibraryRevision) {
      _seenRommLibraryRevision = rommLibraryRevision;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) raProvider.refreshAotwLocalGame();
      });
    }
    final gotw = raProvider.gotw;
    final owned = raProvider.ownedWeekGame;
    final lookupKey =
        '${rommProvider.isConnected}|${gotw?.game.id}|${gotw?.game.title}';
    if (owned == null && _rommLookupKey != lookupKey) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _resolveRommWeekGame(raProvider);
      });
    }
    final progress = raProvider.aotwPersonalProgress;
    final status = _aotwStatusPresentation(context, progress.state);
    final accent = progress.earnedThisWeek
        ? status.color
        : owned != null
        ? theme.colorScheme.secondary
        : theme.colorScheme.primary;

    final selectable = gotw != null;
    final selected = selectable && widget.weekCardSelected;
    final semanticsLabel = gotw == null
        ? AppLocale.aotw.getString(context)
        : '${AppLocale.aotw.getString(context)}, ${gotw.game.title}, '
              '${status.label}';

    return Semantics(
      button: selectable,
      selected: selected,
      label: semanticsLabel,
      child: InkWell(
        borderRadius: BorderRadius.circular(12.r),
        onTap: selectable ? selectWeekCard : null,
        child: Container(
          padding: EdgeInsets.all(8.r),
          decoration: _cardDecoration(
            theme,
            borderColor: selected ? theme.colorScheme.tertiary : null,
            borderWidth: selected ? 2.r : 1.r,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  // The same header as the overview's other sections.
                  Icon(
                    Symbols.emoji_events_rounded,
                    size: 15.r,
                    color: theme.colorScheme.primary,
                  ),
                  SizedBox(width: 8.r),
                  Expanded(
                    child: Text(
                      AppLocale.aotw.getString(context),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontSize: 10.r,
                        fontWeight: FontWeight.bold,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                  ),
                  if (gotw != null)
                    if (raProvider.aotwPersonalProgressLoading)
                      SizedBox(
                        width: 16.r,
                        height: 16.r,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.r,
                          color: theme.colorScheme.primary,
                        ),
                      )
                    else
                      // The week's status as quiet text, not another pill.
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(status.icon, size: 11.r, color: status.color),
                          SizedBox(width: 4.r),
                          Text(
                            status.label,
                            style: TextStyle(
                              fontSize: 8.r,
                              fontWeight: FontWeight.w600,
                              color: status.color,
                            ),
                          ),
                        ],
                      ),
                ],
              ),
              SizedBox(height: 6.r),
              if (raProvider.gotwLoading && gotw == null)
                _buildLoadingState(context, minHeight: 96.r)
              else if (raProvider.gotwError != null && gotw == null)
                _buildSectionMessage(
                  context,
                  raProvider.gotwError!,
                  isError: true,
                  onRetry: raProvider.fetchGOTW,
                  minHeight: 96.r,
                )
              else if (gotw == null)
                _buildSectionMessage(
                  context,
                  AppLocale.raAotwNoActive.getString(context),
                  minHeight: 96.r,
                )
              else
                _buildAotwDetails(context, gotw, accent),
              if (gotw != null) ...[
                // The facts on one quiet line rather than four pills.
                SizedBox(height: 6.r),
                Text(
                  [
                    '${gotw.achievement.points} ${AppLocale.raPointsAbbrev.getString(context)}',
                    '${gotw.achievement.trueRatio} ${AppLocale.raAotwTrueRatio.getString(context)}',
                    _aotwParticipationLabel(context, gotw),
                    if (gotw.startDateUtc != null)
                      AppLocale.raAotwWeekStarted
                          .getString(context)
                          .replaceFirst('{date}', _formatDate(gotw.startAt)),
                  ].join('  ·  '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 8.r,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
                // Open it, find it in RomM or download it; or, once the RomM
                // lookup has answered, say the game is not to be had.
                if (_buildAotwLibraryAction(
                      context,
                      raProvider,
                      owned,
                      accent,
                      lookupSettled: _rommLookupKey == lookupKey,
                    )
                    case final action?) ...[
                  SizedBox(height: 8.r),
                  action,
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget? _buildAotwLibraryAction(
    BuildContext context,
    RetroAchievementsProvider raProvider,
    OwnedWeekGameResolution? owned,
    Color accent, {
    required bool lookupSettled,
  }) {
    final theme = Theme.of(context);
    if (owned != null) {
      return _aotwLibraryLabel(
        context,
        Symbols.play_circle_rounded,
        AppLocale.raAotwOpenLocalGame.getString(context),
        accent,
      );
    }
    if (_rommWeekGameLoading) {
      return _aotwLibraryLabel(
        context,
        Symbols.progress_activity_rounded,
        AppLocale.rommSearching.getString(context),
        accent,
      );
    }
    if (_weekDownloadIndexing) {
      return _aotwLibraryLabel(
        context,
        Symbols.sync_rounded,
        AppLocale.preparingLibrary.getString(context),
        accent,
      );
    }
    if (_rommWeekGameLookupFailed) {
      return TextButton.icon(
        onPressed: () => _retryRommWeekLookup(raProvider),
        icon: Icon(Symbols.refresh_rounded, size: 15.r),
        label: Text(AppLocale.retry.getString(context)),
        style: TextButton.styleFrom(
          foregroundColor: accent,
          textStyle: theme.textTheme.bodySmall?.copyWith(
            fontSize: 8.r,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
    }
    final remote = _rommWeekGame;
    if (remote == null) {
      // Nothing until the lookup for this week's game has answered, so the
      // line doesn't flash up while it is still on its way.
      if (!lookupSettled) return null;
      final notInLibrary = _aotwLibraryLabel(
        context,
        Symbols.inventory_2_rounded,
        AppLocale.raAotwNotInLibrary.getString(context),
        accent,
      );
      if (context.read<RommProvider>().isConnected) return notInLibrary;
      // RomM can't be asked: say where to connect it rather than a button,
      // which landed on Systems while the RomM tab is hidden.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          notInLibrary,
          SizedBox(height: 4.r),
          Text(
            AppLocale.rommNotConnected.getString(context),
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: 8.r,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      );
    }
    final download =
        context.watch<RommProvider>().downloadFor(remote.id) ?? _weekDownload;
    final downloading = download?.status == RommDownloadStatus.downloading;
    return OutlinedButton.icon(
      onPressed: () => _downloadWeekGame(remote, raProvider),
      icon: downloading
          ? SizedBox(
              width: 14.r,
              height: 14.r,
              child: CircularProgressIndicator(
                strokeWidth: 2.r,
                value: download?.fraction,
              ),
            )
          : Icon(Symbols.download_rounded, size: 15.r),
      label: Text(
        downloading
            ? AppLocale.cancel.getString(context)
            : AppLocale.raAotwDownloadFromRomm.getString(context),
      ),
      style: OutlinedButton.styleFrom(
        foregroundColor: accent,
        textStyle: theme.textTheme.bodySmall?.copyWith(
          fontSize: 8.r,
          fontWeight: FontWeight.w700,
        ),
        padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 7.r),
      ),
    );
  }

  Widget _aotwLibraryLabel(
    BuildContext context,
    IconData icon,
    String label,
    Color color,
  ) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(icon, size: 14.r, color: color.withValues(alpha: 0.92)),
        SizedBox(width: 6.r),
        Text(
          label,
          style: theme.textTheme.bodySmall?.copyWith(
            fontSize: 8.r,
            color: color.withValues(alpha: 0.92),
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }

  Widget _buildAotwDetails(
    BuildContext context,
    RetroAchievementsGOTW gotw,
    Color accent,
  ) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurface.withValues(alpha: 0.65);
    // The achievement first (it is what the week is about), then the game
    // and console on one line, and its description.
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 44.r,
          height: 44.r,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6.r),
            border: Border.all(
              color: accent.withValues(alpha: 0.5),
              width: 2.r,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Image.network(
            _raMediaUrl(gotw.achievement.badgeUrl),
            fit: BoxFit.cover,
            cacheWidth: (44.r * MediaQuery.devicePixelRatioOf(context)).ceil(),
            errorBuilder: (context, error, stackTrace) =>
                Icon(Symbols.emoji_events_rounded, color: accent, size: 22.r),
          ),
        ),
        SizedBox(width: 10.r),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                gotw.achievement.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.r,
                  fontWeight: FontWeight.w700,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              SizedBox(height: 1.r),
              Text(
                '${gotw.game.title} · ${gotw.console.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 8.r, color: muted),
              ),
              SizedBox(height: 3.r),
              Text(
                gotw.achievement.description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 8.r,
                  height: 1.3,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  ({String label, IconData icon, Color color}) _aotwStatusPresentation(
    BuildContext context,
    AotwUserState state,
  ) {
    final theme = Theme.of(context);
    final isLight = theme.brightness == Brightness.light;
    switch (state) {
      case AotwUserState.earnedHardcoreThisWeek:
        return (
          label: AppLocale.raAotwEarnedHardcore.getString(context),
          icon: Symbols.verified_rounded,
          color: isLight ? const Color(0xFF9A6700) : const Color(0xFFFFD700),
        );
      case AotwUserState.earnedCasualThisWeek:
        return (
          label: AppLocale.raAotwEarnedCasual.getString(context),
          icon: Symbols.verified_rounded,
          color: isLight ? const Color(0xFF666666) : const Color(0xFFC0C0C0),
        );
      case AotwUserState.earnedBeforeWeek:
        return (
          label: AppLocale.raAotwEarnedPreviously.getString(context),
          icon: Symbols.history_rounded,
          color: theme.colorScheme.tertiary,
        );
      case AotwUserState.notEarned:
        return (
          label: AppLocale.raAotwNotEarned.getString(context),
          icon: Symbols.flag_rounded,
          color: theme.colorScheme.primary,
        );
      case AotwUserState.unknown:
        return (
          label: AppLocale.raAotwStatusUnavailable.getString(context),
          icon: Symbols.help_rounded,
          color: theme.colorScheme.onSurface.withValues(alpha: 0.68),
        );
    }
  }

  String _aotwParticipationLabel(
    BuildContext context,
    RetroAchievementsGOTW gotw,
  ) {
    if (gotw.totalPlayers <= 0) {
      return '${gotw.unlocksCount} ${AppLocale.unlocks.getString(context)}';
    }
    final percent = (gotw.unlocksCount / gotw.totalPlayers * 100).round();
    return AppLocale.raAotwParticipation
        .getString(context)
        .replaceFirst('{unlocks}', '${gotw.unlocksCount}')
        .replaceFirst('{players}', '${gotw.totalPlayers}')
        .replaceFirst('{percent}', '$percent');
  }
}
