import '../l10n/app_locale.dart';
import '../models/neo_sync_models.dart';
import '../sync/i_sync_provider.dart';

/// The [AppLocale] key of what [status] says of a game's saves.
String gameSyncStatusText(GameSyncStatus status) => switch (status) {
  GameSyncStatus.upToDate => AppLocale.synced,
  GameSyncStatus.localOnly => AppLocale.saveStatusUploadDue,
  GameSyncStatus.waitingForLaunch => AppLocale.saveStatusWaiting,
  GameSyncStatus.newerOnServer ||
  GameSyncStatus.cloudOnly => AppLocale.saveStatusOnServer,
  GameSyncStatus.downloadAgain => AppLocale.saveStatusDownloadAgain,
  GameSyncStatus.deletedOnServer => AppLocale.saveStatusDeletedOnServer,
  GameSyncStatus.unknown => AppLocale.saveStatusUnknown,
  GameSyncStatus.noSaveFound => AppLocale.noSave,
  GameSyncStatus.syncing => AppLocale.syncing,
  GameSyncStatus.disabled => AppLocale.cloudSyncOff,
  GameSyncStatus.quotaExceeded => AppLocale.storageQuotaExceeded,
  GameSyncStatus.missingEmulator => AppLocale.noEmulator,
  GameSyncStatus.error => AppLocale.saveStatusError,
};

/// The [AppLocale] key of the text under Cloud Sync in the settings of the game
/// [romname]: how its saves stand, where the save sync engine worked that out,
/// else only whether sync is on.
///
/// What the game's icon shows ahead of a game's own state (no connection, a
/// sync running, the provider's error) comes first here too.
String cloudSyncText({
  required bool enabled,
  required ISyncProvider? provider,
  required String romname,
}) {
  if (!enabled) return AppLocale.cloudSyncOff;
  if (provider == null ||
      provider.awaitingConnection ||
      provider.status == SyncProviderStatus.syncing ||
      provider.lastError != null) {
    return AppLocale.cloudSyncOn;
  }
  final state = provider.getGameSyncState(romname);
  return state != null && state.fromEngine
      ? gameSyncStatusText(state.status)
      : AppLocale.cloudSyncOn;
}
