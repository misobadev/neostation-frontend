/// Contract that every sync provider must satisfy.
///
/// ## Adding a community provider
///
/// 1. Create `lib/sync/providers/my_provider.dart` with a class that
///    implements [ISyncProvider].
/// 2. Register it in `main.dart` before the widget tree starts:
///    ```dart
///    SyncManager.instance.register(MyProvider());
///    ```
/// 3. Done — no changes to core app logic required.
library;

import 'dart:io';

import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/sync_models.dart';

export 'package:neostation/models/sync_models.dart';

abstract class ISyncProvider {
  // ── Identity ───────────────────────────────────────────────────────────────

  /// Short unique key used in config storage (e.g. "neosync", "gdrive").
  /// Must be stable — changing it loses the user's persisted preference.
  String get providerId;

  /// Human-readable metadata displayed in the provider picker UI.
  SyncProviderMeta get meta;

  // ── State ──────────────────────────────────────────────────────────────────

  SyncProviderStatus get status;

  bool get isAuthenticated;

  /// Whether this provider, while it owns save sync, is not signed in to its
  /// server, so its saves wait for a connection rather than syncing.
  ///
  /// Asked of the active provider: the game views show each game's save sync
  /// as waiting when it answers true. Distinct from plain "signed out": a
  /// provider whose signed-out state just means it is not in use (NeoSync for
  /// someone who never made an account) answers false and shows nothing. True
  /// is for a provider whose sign-out stalls the save sync the user chose.
  bool get awaitingConnection => false;

  /// The provider's own connection or sync error; null when there is none.
  ///
  /// Unrelated calls such as listing or browsing must not set it: a game's sync
  /// status mark shows it whatever that game's own state.
  String? get lastError;

  // ── Lifecycle ──────────────────────────────────────────────────────────────

  /// Called once at startup. Restore persisted tokens and validate the session.
  Future<void> initialize();

  /// Release resources (HTTP clients, listeners, etc.).
  void dispose();

  // ── Authentication ─────────────────────────────────────────────────────────

  /// Begin the auth flow appropriate for this provider.
  ///
  /// - OAuth providers open a browser / WebView.
  /// - API-key providers validate the stored key against the remote.
  /// - Local providers verify the target path exists.
  Future<SyncResult> login();

  /// Clear credentials and end the session.
  ///
  /// Signing a provider out leaves it owning save sync; nothing moves save
  /// sync elsewhere on the user's behalf. A provider that then reports
  /// [awaitingConnection] syncs nothing until it signs in again or the user
  /// picks another provider, and the UI tells the user their saves are waiting
  /// on it.
  Future<void> logout();

  // ── Core Sync Operations ───────────────────────────────────────────────────

  /// Upload a single save [file] for [gameId].
  Future<SyncResult> uploadSave(
    String gameId,
    File file, {
    String? customFileName,
  });

  /// Download the save identified by [fileId] for [gameId].
  /// On success, [SyncResult.data] contains the local [File].
  Future<SyncResult> downloadSave(String gameId, String fileId);

  /// List available saves. Pass [gameId] to filter to a single game.
  Future<List<SyncFile>> listSaves({String? gameId});

  /// Run a full bidirectional sync (upload new local files, download newer
  /// remote files). Implementations may show conflict dialogs here.
  Future<SyncResult> fullSync();

  // ── Game-specific sync operations ─────────────────────────────────────────

  /// Detects local and remote save files for a specific game and updates
  /// the internal sync state. Returns a [SyncResult] indicating success.
  Future<SyncResult> detectGameSaveFiles(GameModel game) async =>
      SyncResult.fail(
        SyncError.unknown,
        message: 'detectGameSaveFiles not supported by $providerId',
      );

  /// Returns the current sync state for [gameId], or null if not tracked.
  GameSyncState? getGameSyncState(String gameId) => null;

  /// Performs pre-launch synchronization (e.g. download cloud saves before
  /// starting the game).
  ///
  /// [deadline] cooperatively bounds the work: the launch caller also applies a
  /// hard [Future.timeout], but that cannot cancel an in-flight download, so
  /// implementations must check [SyncDeadline.isExpired] after each network
  /// fetch and abandon the write (without touching save files or sync state)
  /// once it expires. See [SyncDeadline].
  Future<SyncResult> syncGameSavesBeforeLaunch(
    GameModel game, {
    SyncDeadline? deadline,
  }) async => SyncResult.fail(
    SyncError.unknown,
    message: 'syncGameSavesBeforeLaunch not supported by $providerId',
  );

  /// Performs post-close synchronization (e.g. upload modified saves after
  /// the game exits).
  Future<SyncResult> syncGameSavesAfterClose(GameModel game) async =>
      SyncResult.fail(
        SyncError.unknown,
        message: 'syncGameSavesAfterClose not supported by $providerId',
      );

  /// Updates whether cloud sync is enabled for a specific game.
  Future<void> updateGameCloudSyncEnabled(String gameId, bool enabled) async {}

  /// The save at [path] holds again what it held before a launch downloaded
  /// the server's copy over it: the emulator still had the game open, ignored
  /// the download and wrote its own copy back. Its sync record is set to the
  /// file as it is now, with no server copy seen, so nothing here reads as a
  /// change to upload and the next launch downloads the server's copy again.
  /// With [expectedHash], only while the file still hashes to it (MD5 hex).
  ///
  /// Returns whether the record was written. False by default: a provider
  /// that records no launch downloads is never asked.
  Future<bool> rebaselineIgnoredDownload(
    String path, {
    String? expectedHash,
  }) async => false;

  /// The save at [path] held changes made here, not yet synced, when a
  /// launch downloaded the server's copy over it, and the emulator wrote them
  /// back. Its sync record is set to "changed here and on the server", so the
  /// next sync handles it as any save changed on both sides: this device's
  /// copy goes up, and the server's is kept first in Save history.
  /// Returns whether the record was written; false by default, as above.
  Future<bool> markChangedOnBothSides(String path) async => false;

  /// Whether [rebaselineIgnoredDownload] and [markChangedOnBothSides] may
  /// write the record of a launch download made under [account] now
  /// (`LaunchDownload.account`; null: any account). Asked before either: on
  /// false the check of launch downloads takes no action and keeps the entry
  /// for a later check (once its game can't be open, for
  /// `OpenGameGuard.accountKeep`), rather than forget a save the emulator
  /// wrote back over the server's newer copy, or write another account's
  /// record. NeoSync answers false while no account is known (offline at
  /// start-up, or signed out) and while another account than [account] is
  /// signed in; RomM while another account than [account] is recorded by its
  /// account check, or the one recorded can't be read. True by default:
  /// records not kept per account.
  Future<bool> canRecordLaunchDownloadsFor(String? account) async => true;

  // ── Optional Capabilities (override as needed) ─────────────────────────────

  /// Storage quota info. Return null if the provider has no quota concept.
  Future<SyncQuota?> getQuota() async => null;

  /// Delete a remote save by [fileId].
  Future<SyncResult> deleteRemote(String fileId) async => SyncResult.fail(
    SyncError.unknown,
    message: 'deleteRemote not supported by $providerId',
  );
}
