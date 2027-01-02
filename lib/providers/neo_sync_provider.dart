import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;

import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as path;
import 'package:neostation/services/logger_service.dart';

import '../services/neosync/neo_sync_service.dart';
import '../services/neosync/auth_service.dart';
import '../models/neo_sync_models.dart';
import '../models/sync_models.dart';
import '../widgets/quota_exceeded_dialog.dart';
import '../models/neo_sync_models.dart' as neo_sync;
import '../models/system_model.dart';
import '../models/game_model.dart';
import '../repositories/system_repository.dart';
import '../repositories/sync_repository.dart';
import '../repositories/game_repository.dart';
import '../services/game/game_list_service.dart';
import 'sqlite_database_provider.dart';
import '../repositories/neosync_save_folder_repository.dart';
import '../repositories/emulator_repository.dart';
import '../data/datasources/sqlite_service.dart';
import '../utils/cloud_path_builder.dart';
import '../utils/log_redaction.dart';
import '../utils/rom_stem.dart';
import '../utils/safe_path.dart';
import '../utils/save_file_listing.dart';
import '../services/config_service.dart';
import '../services/retroarch_config_service.dart';
import '../services/retroachievements_hash_service.dart';
import '../sync/open_game_guard.dart';
import '../sync/open_game_return.dart';
import '../sync/retroarch_save_identity.dart';
import '../sync/retroarch_state_signature.dart';
import '../utils/auto_folder_upload_notice.dart';
import '../utils/cloud_copy_backup_name.dart';
import '../utils/kept_cloud_copy_notice.dart';
import '../utils/kept_save_copy.dart';
import '../utils/save_changed_here.dart';

part 'neosync/neosync_exceptions.dart';
part 'neosync/neosync_status.dart';
part 'neosync/neosync_path_resolver.dart';
part 'neosync/neosync_upload.dart';
part 'neosync/neosync_download.dart';
part 'neosync/neosync_core.dart';

/// Provider responsible for managing the NeoSync cloud save synchronization service.
///
/// Coordinates background synchronization, conflict resolution, storage quota
/// tracking, and per-game sync status. Splitted into multiple part files to
/// manage the complexity of filesystem resolution and network operations.
class NeoSyncProvider extends ChangeNotifier {
  /// Provider identity used to key rows in `app_neo_sync_state`. Historical
  /// rows (written before the table was provider-scoped) are attributed to
  /// NeoSync by migration v99, so this value must stay 'neosync'.
  static const String kSyncProviderId = 'neosync';

  /// Local cache of user files currently stored in the cloud.
  List<NeoSyncFile> _onlineFiles = [];

  /// Whether a page of the online save list ([onlineFiles]) is loading.
  bool _isLoadingOnlineFiles = false;

  /// Whether the last load of [onlineFiles] failed, so the empty list means
  /// "couldn't list", not "no saves".
  bool _onlineFilesLoadFailed = false;

  /// Total number of online files matching the active filter.
  int _onlineTotal = 0;

  /// Per-kind breakdown (game_saves/states/shared) of the filtered set.
  Map<String, dynamic>? _onlineCounts;

  /// Distinct system names offered by the online filter controls.
  List<String> _onlineSystems = [];

  /// Distinct emulator names offered by the online filter controls.
  List<String> _onlineEmulators = [];

  /// Current page of the online file list (1-based).
  int _onlinePage = 1;

  /// Number of files requested per online page.
  static const int _onlinePageSize = 50;

  /// Active filter for the online file list.
  NeoSyncFileFilter _onlineFilter = const NeoSyncFileFilter(
    sort: 'modified',
    dir: 'desc',
  );

  /// Monotonic token that invalidates stale async online list loads.
  int _onlineLoadGeneration = 0;

  List<NeoSyncFile> get onlineFiles => _onlineFiles;
  bool get isLoadingOnlineFiles => _isLoadingOnlineFiles;
  bool get onlineFilesLoadFailed => _onlineFilesLoadFailed;
  int get onlineTotal => _onlineTotal;
  Map<String, dynamic>? get onlineCounts => _onlineCounts;
  List<String> get onlineSystems => _onlineSystems;
  List<String> get onlineEmulators => _onlineEmulators;
  int get onlinePage => _onlinePage;
  int get onlinePageSize => _onlinePageSize;
  NeoSyncFileFilter get onlineFilter => _onlineFilter;

  /// Total pages for the current filter, always at least 1.
  int get onlineTotalPages {
    final pages = (_onlineTotal / _onlinePageSize).ceil();
    return pages < 1 ? 1 : pages;
  }

  bool get hasOnlineNext => _onlinePage < onlineTotalPages;
  bool get hasOnlinePrevious => _onlinePage > 1;

  static final _log = LoggerService.instance;

  /// Optional reference to [AuthService] for credential verification.
  AuthService? _authService;

  /// Low-level network service for NeoSync API interactions.
  final NeoSyncService _neoSyncService;

  NeoSyncProvider(
    this._neoSyncService, {
    DateTime Function()? now,
    @visibleForTesting OpenGameGuard? openGames,
  }) : _now = now ?? DateTime.now,
       _openGamesOverride = openGames;

  /// The clock the cloud list's age is measured with; tests pass their own.
  final DateTime Function() _now;

  final OpenGameGuard? _openGamesOverride;

  /// Which games may still be open in an emulator: no sync but a launch's
  /// writes their saves (see [OpenGameGuard]).
  OpenGameGuard get _openGames => _openGamesOverride ?? OpenGameGuard.instance;

  /// Checks the saves launches downloaded while their games may have been
  /// open ([OpenGameReturn.checkLaunchDownloads]), when there are any, before
  /// a sync that could upload one the emulator wrote back over its download.
  Future<void> _checkLaunchDownloads() async {
    if (_openGames.downloads.isEmpty) return;
    await OpenGameReturn.checkLaunchDownloads(guard: _openGames);
  }

  /// What [_launchDeadlineFor] answers for a game that may still be open in
  /// an emulator while no launch of it is running: already passed, so every
  /// download of its saves is abandoned before it writes. Told apart from a
  /// launch's own deadline by identity: a save left by it is left for the
  /// next launch, not a failed sync.
  static final SyncDeadline _gameMayBeOpen = SyncDeadline.passed();

  /// Whether a global synchronization task is currently active.
  bool _isSyncing = false;

  /// Stop was pressed during a standalone save folder upload: it ends before
  /// the next file. Cleared when an upload starts.
  bool _customFolderUploadCancelled = false;

  /// Stops the standalone save folder upload that is running, before its next
  /// file; the files already sent stay uploaded. Does nothing when no upload
  /// is running.
  void cancelCustomFolderUpload() {
    if (_isSyncing) _customFolderUploadCancelled = true;
  }

  /// Overall progress of the current sync operation (0.0 to 1.0).
  double _syncProgress = 0.0;

  /// Human-readable status message for the sync operation.
  String _syncStatus = '';

  /// Total number of files identified for processing in the current task.
  int _totalFiles = 0;

  /// Count of files that have been analyzed (scanned).
  int _processedFiles = 0;

  /// Count of files successfully uploaded to the cloud.
  int _uploadedFiles = 0;

  /// Count of files skipped (already up to date).
  int _skippedFiles = 0;

  /// Count of memory cards a standalone folder's upload left for a game's
  /// next launch: never synced from this device, and not the same as the
  /// cloud's.
  int _leftForLaunchFiles = 0;

  /// Count of saves a standalone folder's upload left for their game's next
  /// launch, which takes the cloud's copy: the game may still be open in an
  /// emulator and the cloud's copy is newer, or the emulator wrote its old
  /// save back over the copy its launch downloaded.
  int _savesLeftForLaunchFiles = 0;

  /// Count of a standalone folder's saves its upload left while the folder's
  /// emulator may still be open ([_folderEmulatorHold]): the cloud's copy is
  /// newer, and no launch takes a folder's file, so it waits until the guard
  /// forgets that emulator's launch (a restart).
  int _heldForOpenEmulatorFiles = 0;

  /// Count of files successfully downloaded from the cloud.
  int _downloadedFiles = 0;

  /// History of item identifiers processed in the current session.
  List<String> _processedItems = [];

  /// Whether background synchronization is globally enabled.
  bool _autoSyncEnabled = true;

  /// Whether a background (non-interactive) sync is currently active.
  bool _isAutoSyncing = false;

  /// Consecutive failed upload attempts due to storage quota limits.
  int _quotaExceededAttempts = 0;

  /// Deadlines of the pre-launch syncs still running, by the launched game's
  /// ROM name and, when its system's games share memory cards, also by
  /// `system:<folder>`. Once one has passed, [_downloadCloudFile] abandons a
  /// late download of that game or, on such a system, of any of its games,
  /// whichever sync started it (the launch's own, or the games-list sync of
  /// the highlighted game), so it can't clobber a save or shared card the
  /// emulator has open. Kept per launch rather than in one field, so a launch
  /// doesn't hold back games on other systems, and never loses its deadline
  /// when an earlier launch's sync finishes.
  final Map<String, SyncDeadline> _launchDeadlines = {};

  /// Whether the user has already been notified of a quota issue in the current session.
  bool _quotaExceededDialogShown = false;

  /// The account (id, plan) the quota state belongs to; a change clears it.
  (String, String)? _quotaAccount;

  /// Real-time synchronization state for individual games, keyed by unique ID.
  final Map<String, neo_sync.GameSyncState> _gameSyncStates = {};

  /// Cache of local save file metadata, grouped by game.
  final Map<String, List<LocalSaveFile>> _gameLocalSaves = {};

  /// Cache of cloud save file metadata, grouped by game.
  final Map<String, List<NeoSyncFile>> _gameCloudSaves = {};

  /// Set of platform-specific files (e.g., PS2 memory cards, Switch user saves) already handled.
  final Set<String> _processedMultiEmulatorFilesInSession = {};

  /// Shared memory cards a sync is transferring right now. Unlike the set
  /// above, a launch or a closed game doesn't clear it, so two syncs never move
  /// the same card at once.
  final Set<String> _sharedCardsInFlight = {};

  /// Identifier of the game ROM currently targeted for per-game sync UI.
  String? _selectedGameRomname;

  /// Human-readable name of the game currently targeted.
  String? _selectedGameName;

  /// All metadata for files discovered during the sync process.
  List<NeoSyncFile> _files = [];

  /// When [_files] was fetched from the server, and for which account. A
  /// game's sync fetches it again once it is older than [_cloudListMaxAge] or
  /// another account is signed in, so saves changed on another device are
  /// seen.
  DateTime? _filesFetchedAt;
  String? _filesAccountId;

  /// Bumped whenever [_files] is marked stale, so a fetch that was already
  /// under way can't mark it fresh again with an older list.
  int _filesGeneration = 0;

  /// Bumped whenever a save is deleted from the cloud here. A listing already
  /// under way may still have it in, so its answer is never taken.
  int _filesRemovals = 0;

  /// How long a game's sync trusts the cloud file list it already has.
  static const _cloudListMaxAge = Duration(seconds: 60);

  /// How old the list may be at a launch or a close before it's fetched
  /// again. The game list's own sync usually fetched it a moment earlier.
  static const _cloudListLaunchMaxAge = Duration(seconds: 10);

  /// Marks [_files] stale, or only when older than [olderThan].
  void _markCloudListStale({Duration? olderThan}) {
    final fetchedAt = _filesFetchedAt;
    if (olderThan != null &&
        fetchedAt != null &&
        _now().difference(fetchedAt) < olderThan) {
      return;
    }
    _filesFetchedAt = null;
    _filesGeneration++;
  }

  /// Current user's storage quota and usage metadata.
  NeoSyncQuota? _quota;

  /// Last error message encountered during synchronization.
  String? _error;

  // Getters
  bool get isSyncing => _isSyncing;
  double get syncProgress => _syncProgress;
  String get syncStatus => _syncStatus;
  int get totalFiles => _totalFiles;
  int get processedFiles => _processedFiles;
  int get uploadedFiles => _uploadedFiles;
  int get skippedFiles => _skippedFiles;

  /// Memory cards the last standalone folder upload left for a game's next
  /// launch (see [_leftForLaunchFiles]).
  int get leftForLaunchFiles => _leftForLaunchFiles;

  /// Saves the last standalone folder upload left for their game's next
  /// launch (see [_savesLeftForLaunchFiles]).
  int get savesLeftForLaunchFiles => _savesLeftForLaunchFiles;

  /// Saves the last standalone folder upload left while the folder's emulator
  /// may still be open (see [_heldForOpenEmulatorFiles]).
  int get heldForOpenEmulatorFiles => _heldForOpenEmulatorFiles;
  int get downloadedFiles => _downloadedFiles;
  List<String> get processedItems => _processedItems;

  bool get autoSyncEnabled => _autoSyncEnabled;
  bool get isAutoSyncing => _isAutoSyncing;

  int get quotaExceededAttempts => _quotaExceededAttempts;
  bool get quotaExceededDialogShown => _quotaExceededDialogShown;

  String? get error => _error;
  NeoSyncQuota? get quota => _quota;
  List<NeoSyncFile> get files => _files;
  bool get isLoading => false;

  /// Retrieves the current sync state for a specific game.
  neo_sync.GameSyncState? getGameSyncState(String gameId) =>
      _gameSyncStates[gameId];

  /// Whether [file] is a kept copy of a save rather than a save: RomM's
  /// conflict copies, which earlier builds uploaded as saves. The save
  /// listing leaves them out on this device, so taken for saves they would
  /// be downloaded again on every sync.
  bool _isKeptCopyInCloud(NeoSyncFile file) =>
      isKeptCopyPath(file.fileName) || isKeptCopyPath(file.filePath);

  /// Whether any game's own sync is under way (the one that runs when a game
  /// is highlighted, before it launches and after it closes).
  bool get isAnyGameSyncing => _gameSyncStates.values.any(
    (state) => state.status == neo_sync.GameSyncStatus.syncing,
  );

  /// Returns the list of local save files detected for a specific game.
  List<LocalSaveFile> getGameLocalSaves(String gameId) =>
      _gameLocalSaves[gameId] ?? [];

  /// Returns the list of cloud save files found for a specific game.
  List<NeoSyncFile> getGameCloudSaves(String gameId) =>
      _gameCloudSaves[gameId] ?? [];

  /// Internal bridge to allow [part] files to trigger UI updates.
  void notify() {
    notifyListeners();
  }

  /// Internal helper to update the global sync state.
  void _setSyncing(bool syncing) {
    _isSyncing = syncing;
    notifyListeners();
  }

  /// Internal helper to update the background sync state.
  void _setAutoSyncing(bool autoSyncing) {
    _isAutoSyncing = autoSyncing;
    notifyListeners();
  }

  /// Derives a game identifier or title from its filesystem path.
  String _extractGameNameFromPath(String filePath) {
    final fileName = path.basename(filePath);
    if (fileName.contains('.')) {
      return fileName.substring(0, fileName.lastIndexOf('.'));
    }
    return fileName;
  }

  /// Whether an upload's failure [message] is the NeoSync server saying the
  /// account is out of storage.
  ///
  /// Only the server's own reply counts. `syncFile` reports a local file or
  /// network failure as "Network error: …", and those often mention a
  /// `/storage/…` path or a connection "closed before full header", which
  /// must not be taken for a full account.
  @visibleForTesting
  static bool isQuotaExceededMessage(String message) =>
      !message.startsWith('Network error:') &&
      message.toLowerCase().contains('quota');

  /// Analyzes an error message to determine if it represents a storage quota violation.
  ///
  /// Increments failure counters if a quota issue is detected.
  bool _checkQuotaExceeded(String errorMessage) {
    if (isQuotaExceededMessage(errorMessage)) {
      _quotaExceededAttempts++;
      return true;
    }
    return false;
  }

  /// Resets the quota failure counter.
  void _resetQuotaAttempts() {
    _quotaExceededAttempts = 0;
  }

  /// The deadline of a running launch of the game [romName] (of
  /// [systemFolder]) or, when its system's games share memory cards, of any
  /// running launch on that system.
  ///
  /// With no such launch running, a game that may still be open in an
  /// emulator ([OpenGameGuard.mayBeOpen]) gets [_gameMayBeOpen], which has
  /// passed: only a launch writes its saves.
  SyncDeadline? _launchDeadlineFor(String? romName, String? systemFolder) {
    final sharedCardsSystem = _sharesMemoryCards(systemFolder)
        ? systemFolder
        : null;
    final running =
        (romName == null ? null : _launchDeadlines[romName]) ??
        (sharedCardsSystem == null
            ? null
            : _launchDeadlines[_systemLaunchKey(sharedCardsSystem)]);
    if (running != null) return running;
    final mayBeOpen =
        (romName != null && _openGames.mayBeOpen(romName, systemFolder)) ||
        (sharedCardsSystem != null &&
            _openGames.cardsMayBeOpen(sharedCardsSystem));
    return mayBeOpen ? _gameMayBeOpen : null;
  }

  /// Whether the standalone emulator a custom save folder belongs to
  /// ([emulatorUniqueId], the folder's `emulator_slug`) may still be open,
  /// asked live: a launch the guard keeps ([OpenGameGuard.launches]) went
  /// through one of that emulator's Android packages. The packages are read
  /// once per folder sync; a launch that starts during the sync holds the
  /// files after it.
  ///
  /// Android only in effect: the guard records launches on Android alone, so
  /// on a desktop this is always false and a folder syncs as before. An
  /// emulator with no Android package is never held. When the packages can't
  /// be read, any launch the guard keeps holds the folder: its newer cloud
  /// copies then wait, nothing is lost.
  Future<bool Function()> _folderEmulatorHold(String emulatorUniqueId) async {
    if (!_openGames.recordsLaunches) return () => false;
    Set<String>? packages;
    try {
      packages = (await EmulatorRepository.getAndroidPackagesForEmulator(
        emulatorUniqueId,
      )).toSet();
    } catch (e) {
      _log.w(
        'Could not read the Android packages of $emulatorUniqueId; while a '
        'launch is kept, its folder is taken as open: $e',
      );
    }
    final known = packages;
    if (known == null) return () => _openGames.launches.isNotEmpty;
    if (known.isEmpty) return () => false;
    return () =>
        _openGames.launches.any((launch) => known.contains(launch.package));
  }

  /// [_launchDeadlineFor] for a file of a sync that may be a custom save
  /// folder's: with no launch of its game running, a file of a folder whose
  /// emulator may still be open ([folderEmulatorMayBeOpen], from
  /// [_folderEmulatorHold]) gets [_gameMayBeOpen], as a game that may still
  /// be open does.
  SyncDeadline? _launchDeadlineForFile(
    String? romName,
    String? systemFolder, {
    required bool folderEmulatorMayBeOpen,
  }) =>
      _launchDeadlineFor(romName, systemFolder) ??
      (folderEmulatorMayBeOpen ? _gameMayBeOpen : null);

  /// Whether a launch of the game [romName] (of [systemFolder]) is running
  /// while it may still be open in an emulator, so a download now is one the
  /// emulator may ignore (see [_keptAtOpenGameLaunch]). For a memory card
  /// every game of its system shares ([savePath]), any game of that system
  /// counts. Doesn't ask whether that launch's deadline has passed: callers
  /// have checked it before writing.
  bool _launchOfOpenGame(
    String romName,
    String? systemFolder,
    String savePath,
  ) {
    final deadline = _launchDeadlineFor(romName, systemFolder);
    if (deadline == null || identical(deadline, _gameMayBeOpen)) return false;
    return _openGames.openIn(romName, systemFolder, savePath: savePath) != null;
  }

  /// Keeps the cloud's copy [cloudBytes] of the save at [savePath] in Save
  /// history ([neoSyncLaunchCopyPath]: from another device, the same kind of
  /// copy; one per save, replaced by the next such launch), and records that
  /// a launch of [romName] (of [systemFolder]) wrote it over a save hashing
  /// to [before] while the game may still have been open in an emulator.
  /// That emulator may ignore it and later write its own copy back; when
  /// NeoStation comes back to the front, the record tells. [unsyncedHere]:
  /// the save held changes made here and not yet synced. The copy is written
  /// after the save, so the tidy doesn't take it for one the save already
  /// holds.
  Future<void> _keptAtOpenGameLaunch({
    required String romName,
    required String? systemFolder,
    required String gameName,
    required String savePath,
    required String before,
    required List<int> cloudBytes,
    required bool unsyncedHere,
  }) async {
    final downloaded = _neoSyncService.calculateFileHash(cloudBytes);
    // The cloud's copy held this device's bytes (its checksum, when the list
    // has none, couldn't tell before the download): nothing to keep or check.
    if (before == downloaded) return;
    final copy = neoSyncLaunchCopyPath(savePath);
    try {
      if (await writeLaunchCopy(copy, cloudBytes)) {
        _log.w(
          '$romName may still be open in an emulator: kept the cloud copy of '
          '${path.basename(savePath)} as ${path.basename(copy)}',
        );
      }
    } catch (e) {
      _log.w('Could not keep the cloud copy of $savePath as $copy: $e');
    }
    // The account the download's record was written under: the check acts
    // on the entry only under it (none when no account is known).
    final account = await SyncRepository.neoSyncRecordAccount();
    await _openGames.recordDownload(
      providerId: kSyncProviderId,
      romname: romName,
      systemFolder: systemFolder,
      path: savePath,
      beforeHash: before,
      downloadedHash: downloaded,
      gameName: gameName,
      unsyncedHere: unsyncedHere,
      account: account.known ? account.key : null,
    );
  }

  static String _systemLaunchKey(String systemFolderName) =>
      'system:$systemFolderName';

  /// Downloads a file from NeoSync storage and writes it to the local filesystem.
  ///
  /// Upon successful download, it synchronizes the local database sync state
  /// to match the cloud version. Returns false, having written nothing, when
  /// the pre-launch deadline that [deadline] returns has passed. It is asked
  /// once the file is in, so a launch that started during the download counts.
  /// A failed download throws.
  ///
  /// With [backUpFirst] false the local file isn't copied to the single
  /// before-download slot first (the caller kept a copy of it already).
  ///
  /// With [onlyWhereNothingIs] the file is written only if nothing is at its
  /// path ([_writeWhereNothingIs]); when something appeared there during the
  /// download it is left as it is, nothing is written or recorded, and this
  /// still returns true.
  ///
  /// [game] names the game the save belongs to: when a launch of it is
  /// running while it may still be open in an emulator, the cloud's copy is
  /// also kept in Save history and the download recorded
  /// ([_keptAtOpenGameLaunch]).
  ///
  /// A save state another core wrote is never written over this device's
  /// ([_leavesOtherCoresState]): the version is recorded as seen and true is
  /// returned, as there is nothing left to do with it; a game's sync then
  /// doesn't fetch it again ([_compareWithCloud]).
  Future<bool> _downloadCloudFile(
    NeoSyncFile cloudFile,
    File localFile, {
    SyncDeadline? Function()? deadline,
    bool backUpFirst = true,
    bool onlyWhereNothingIs = false,
    ({String romName, String? systemFolder, String gameName})? game,
  }) async {
    _log.i('Download: starting ${cloudFile.fileName} -> ${localFile.path}');
    final result = await _neoSyncService.downloadFile(cloudFile.id);
    if (result['success'] == true && result['data'] != null) {
      // Pre-launch deadline guard: the network fetch is done, but if the
      // launch-blocking wait has already elapsed the game is running on the
      // local save. Abandon before any write so we never clobber the file the
      // emulator now has open or record bogus sync state.
      if (deadline?.call()?.isExpired ?? false) {
        _log.i(
          'Abandoning download of ${cloudFile.fileName} (launch deadline passed)',
        );
        return false;
      }

      final bytes = result['data'] as List<int>;
      if (await _leavesOtherCoresState(cloudFile, localFile, bytes)) {
        return true;
      }
      final openLaunch =
          game != null &&
          _launchOfOpenGame(game.romName, game.systemFolder, localFile.path);
      List<int>? beforeBytes;
      var unsyncedHere = false;
      if (openLaunch && await localFile.exists()) {
        try {
          beforeBytes = await localFile.readAsBytes();
          final record = await _syncRecord(localFile.path);
          unsyncedHere = saveChangedHere(
            localTime: (await localFile.stat()).modified.millisecondsSinceEpoch,
            localHash: _neoSyncService.calculateFileHash(beforeBytes),
            savedTime: record?['local_modified_at'] as int?,
            savedHash: record?['file_hash'] as String?,
          );
        } on FileSystemException {
          beforeBytes = null;
        }
      }
      try {
        await localFile.parent.create(recursive: true);
        if (backUpFirst && !onlyWhereNothingIs) {
          await _backupLocalFile(localFile);
        }
        // Asked again right before the write: reading the save and backing
        // it up take time on the launch path, and a launch that went ahead
        // meanwhile has the save open.
        if (deadline?.call()?.isExpired ?? false) {
          _log.i(
            'Abandoning download of ${cloudFile.fileName} (launch deadline '
            'passed before writing it)',
          );
          return false;
        }
        if (onlyWhereNothingIs) {
          if (!await _writeWhereNothingIs(localFile, bytes)) return true;
        } else {
          await localFile.writeAsBytes(bytes, flush: true);
        }
        _log.i('Download: OK ${bytes.length} bytes -> ${localFile.path}');
      } on FileSystemException catch (e) {
        _log.e(
          'Download: WRITE FAILED for ${localFile.path}: '
          '${e.osError?.message ?? e.message} (errno ${e.osError?.errorCode})',
        );
        rethrow;
      } catch (e) {
        _log.e('Download: write to ${localFile.path} errored: $e');
        rethrow;
      }

      try {
        final stat = await localFile.stat();
        // With the revision of the bytes written, the record holds their
        // own hash, so both describe the same copy (save revisions).
        final revision = result['revision'] as int?;
        await SyncRepository.saveSyncState(
          kSyncProviderId,
          localFile.path,
          stat.modified.millisecondsSinceEpoch,
          cloudFile.fileModifiedAtTimestamp ?? 0,
          stat.size,
          fileHash: revision != null
              ? _neoSyncService.calculateFileHash(bytes)
              : cloudFile.checksum,
          remoteRevision: revision,
        );
      } catch (e) {
        _log.w('Could not save sync state for ${localFile.path}: $e');
      }
      if (game != null && beforeBytes != null) {
        await _keptAtOpenGameLaunch(
          romName: game.romName,
          systemFolder: game.systemFolder,
          gameName: game.gameName,
          savePath: localFile.path,
          before: _neoSyncService.calculateFileHash(beforeBytes),
          cloudBytes: bytes,
          unsyncedHere: unsyncedHere,
        );
      }
      return true;
    } else {
      final reason = result['message'] ?? 'Unknown download failure';
      final statusCode = result['status_code'];
      _log.e(
        'Download: FAILED for ${cloudFile.fileName} -> ${localFile.path}: '
        '$reason (status ${statusCode ?? 'n/a'})',
      );
      // The file may have been deleted or replaced elsewhere: fetch the
      // cloud list again next time.
      _markCloudListStale();
      throw Exception(reason);
    }
  }

  /// Leaves this device's save state at [localFile] alone when [bytes], the
  /// cloud's copy ([cloudFile]), were written by another core, and records
  /// that version as seen so it isn't fetched again. Returns whether it did.
  ///
  /// A state only loads in the core that wrote it, and RetroArch fails
  /// silently when it doesn't: written over this device's state, another
  /// device's (an FCEUmm state over a Mesen one, say) leaves neither
  /// resumable here. Nothing is kept of the cloud's copy, which this device
  /// can't use. This device's state still uploads when it changes here.
  /// Unidentifiable states ([RetroArchStateSignature.differ] has no opinion)
  /// are taken as before.
  Future<bool> _leavesOtherCoresState(
    NeoSyncFile cloudFile,
    File localFile,
    List<int> bytes,
  ) async {
    if (cloudFile.type != 'state') return false;
    // Only its head says which core wrote it, and a state can run to
    // megabytes.
    final List<int> head;
    try {
      if (!await localFile.exists()) return false;
      final handle = await localFile.open();
      try {
        head = await handle.read(RetroArchStateSignature.headLength);
      } finally {
        await handle.close();
      }
    } on FileSystemException {
      return false;
    }
    if (!RetroArchStateSignature.differ(head, bytes)) return false;
    _log.w(
      'Download: not writing ${cloudFile.fileName} over ${localFile.path}: '
      'the cloud state was written by a different core and would not load '
      'here',
    );
    final checksum = cloudFile.checksum;
    try {
      // Recorded by the bytes judged: the server's checksum of a version is
      // their MD5, so the next listing names this version by it.
      await SyncRepository.recordCloudVersionSeen(
        kSyncProviderId,
        localFile.path,
        _neoSyncService.calculateFileHash(bytes),
        localToken: RetroArchStateSignature.token(head)!,
        // Listed with no checksum, the version is known by its time alone.
        cloudUpdatedAt: checksum == null || checksum.isEmpty
            ? cloudFile.fileModifiedAtTimestamp
            : null,
      );
    } catch (e) {
      _log.w('Could not record ${localFile.path} as seen: $e');
    }
    return true;
  }

  /// Writes [bytes] to [localFile] only if nothing is there, NEO-272: first
  /// beside it ([neoSyncPartialPath], which no save listing takes for a save
  /// and no list of copies shows), then renamed into place once nothing has
  /// appeared there since the download started (an emulator creating its
  /// first card, say). A write that fails part way so never leaves a broken
  /// file where the save goes, and the next sync fetches it again. False,
  /// with nothing written, when something is there by then.
  ///
  /// A file left at the partial path from before is replaced; anything else
  /// there (a link, say) is never written through: the write fails.
  Future<bool> _writeWhereNothingIs(File localFile, List<int> bytes) async {
    final partial = File(neoSyncPartialPath(localFile.path));
    final left = await FileSystemEntity.type(partial.path, followLinks: false);
    if (left == FileSystemEntityType.file) {
      await partial.delete();
    } else if (left != FileSystemEntityType.notFound) {
      throw FileSystemException(
        'something other than a file is where the download is first written',
        partial.path,
      );
    }
    await partial.create(exclusive: true);
    try {
      await partial.writeAsBytes(bytes, flush: true);
      if (await FileSystemEntity.type(localFile.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        _log.i(
          'Download: ${localFile.path} appeared while it was fetched; left '
          'as it is',
        );
        await partial.delete();
        return false;
      }
      await partial.rename(localFile.path);
      return true;
    } catch (_) {
      // The file created above, cut short.
      try {
        await partial.delete();
      } on FileSystemException {
        // Skipped by every listing; replaced by the next download of this
        // save while nothing is where the save goes.
      }
      rethrow;
    }
  }

  /// Copies an existing local file to `<name>.neosync.bak` before a cloud
  /// download overwrites it, so a sync mistake is always recoverable.
  ///
  /// The backup lives next to the save and is excluded from upload scanning.
  /// Best effort: a failed backup never blocks the download.
  Future<void> _backupLocalFile(File localFile) async {
    try {
      if (!await localFile.exists()) return;
      final backup = File('${localFile.path}.neosync.bak');
      await localFile.copy(backup.path);
      _log.i('Download: backed up ${localFile.path} -> ${backup.path}');
    } catch (e) {
      _log.w('Download: could not back up ${localFile.path}: $e');
    }
  }

  /// Resolves the [SystemModel] associated with a specific game.
  ///
  /// Performs a database lookup if system metadata is missing from the [GameModel].
  Future<SystemModel?> _getSystemForGame(GameModel game) async {
    try {
      String? folderName = game.systemFolderName;

      folderName ??= await GameRepository.getSystemFolderForGame(game.romname);

      if (folderName == null) return null;

      try {
        return await SystemRepository.getSystemByFolderName(folderName);
      } catch (e) {
        _log.e('System $folderName not found in database: $e');
        return null;
      }
    } catch (e) {
      _log.e('Error getting system for game: $e');
    }
    return null;
  }
}
