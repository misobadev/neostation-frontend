import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/game_model.dart';
import '../models/romm_collection.dart';
import '../models/romm_account.dart';
import '../models/romm_platform.dart';
import '../models/romm_rom.dart';
import '../models/romm_rom_detail.dart';
import '../models/system_model.dart';
import '../repositories/game_repository.dart';
import '../repositories/romm_link_scope_repository.dart';
import '../repositories/romm_repository.dart';
import '../repositories/romm_save_map_repository.dart';
import '../repositories/retro_achievements_repository.dart';
import '../repositories/scraper_repository.dart';
import '../repositories/sync_record_repository.dart';
import '../repositories/system_repository.dart';
import '../services/logger_service.dart';
import '../services/romm_playtime_service.dart';
import '../services/romm_service.dart';
import '../services/romm_archive_service.dart';
import '../services/storage_space_service.dart';
import '../services/user_data_location_service.dart';
import '../utils/addon_folder.dart';
import '../utils/atomic_file_writer.dart';
import '../utils/log_redaction.dart';
import '../utils/romm_local_matcher.dart';
import 'file_provider.dart';
import 'romm_bulk_sync.dart';
import '../utils/safe_path.dart';

/// High-level connection state for the RomM integration.
enum RommConnectionStatus { disconnected, connecting, connected, error }

/// Outcome of the small RetroAchievements-id lookup used by the AOTW card.
/// Keeping a failed request distinct from a successful miss lets the card offer
/// retry instead of telling the user a game is absent when RomM was unreachable.
enum RommRaLookupStatus { found, missing, notConnected, failed }

class RommRaLookupResult {
  const RommRaLookupResult(this.status, {this.rom});

  final RommRaLookupStatus status;
  final RommRom? rom;
}

/// Per-ROM download lifecycle state.
enum RommDownloadStatus { downloading, completed, failed, cancelled }

/// Why a download could not proceed/complete (UI maps these to localized text).
enum RommDownloadError {
  none,
  noSystemMatch,
  noWritableFolder,
  network,
  extraction,

  /// The archive's contents don't fit in the free space. The download is
  /// kept, so freeing space and retrying doesn't need it fetched again.
  notEnoughSpace,
}

/// Tracks an in-flight or finished download for a single ROM.
class RommDownload {
  final int romId;
  RommDownloadStatus status;
  int received;
  int? total;
  RommDownloadError error;
  String? errorDetail;
  bool cancelRequested;
  final Completer<void> _indexedCompleter = Completer<void>();

  RommDownload({
    required this.romId,
    this.status = RommDownloadStatus.downloading,
    this.received = 0,
    this.total,
    this.error = RommDownloadError.none,
    this.errorDetail,
    this.cancelRequested = false,
  });

  double? get fraction =>
      (total != null && total! > 0) ? received / total! : null;

  /// Completes after the normal library scan has indexed this transfer.
  /// Consumers that need a [DatabaseGameModel] (rather than just a file on
  /// disk) can wait for this before querying the local library.
  Future<void> get indexed => _indexedCompleter.future;

  void markIndexed() {
    if (!_indexedCompleter.isCompleted) _indexedCompleter.complete();
  }
}

class _CompletedRommDownload {
  const _CompletedRommDownload({
    required this.rom,
    required this.system,
    required this.indexedName,
    required this.tracker,
  });

  final RommRom rom;
  final SystemModel system;
  final String indexedName;
  final RommDownload tracker;
}

/// State for browsing a remote RomM library and downloading ROMs locally.
///
/// Owns a single [RommService] connection. After a successful download it asks
/// the caller (via a supplied callback) to rescan the target system so the new
/// ROM is indexed by the normal pipeline and becomes launchable.
class RommProvider extends ChangeNotifier {
  static final _log = LoggerService.instance;

  final RommService _service = RommService();

  RommConnectionStatus _status = RommConnectionStatus.disconnected;
  String? _lastError;

  /// The failure of the query that produced [roms], or null when that query
  /// succeeded (or has not run).
  ///
  /// Separate from [lastError], which every call on this provider writes:
  /// [loadPlatforms] and [loadCollections] run on every entry to the browse
  /// screen, so a global error would put a failing `/api/collections` under
  /// the search field of a search that worked. Scoped here, the search caption
  /// only ever reports the search.
  ///
  /// Its [RommException.kind] is what the UI says, in the app language; the
  /// message is English, for the log.
  RommException? _romsFailure;

  /// The failure of the last [loadPlatforms], or null when it succeeded (or
  /// has not run), so an empty platform list can say why it is empty.
  RommException? _platformsFailure;

  /// The failure of the last [loadCollections], as [_platformsFailure].
  RommException? _collectionsFailure;

  /// Why the saved account was rejected when it was checked, or null. Set
  /// only for a definite rejection (see [_checkAccount]), so the connect
  /// screen can say why it is showing instead of the library.
  RommException? _restoreFailure;

  String _serverUrl = '';
  String _username = '';

  List<RommPlatform> _platforms = [];
  bool _loadingPlatforms = false;

  List<RommCollection> _collections = [];
  bool _loadingCollections = false;

  RommPlatform? _currentPlatform;
  RommCollection? _currentCollection;
  List<RommRom> _roms = [];
  bool _loadingRoms = false;
  bool _romsHasMore = false;
  int _romsOffset = 0;
  String _searchTerm = '';

  /// Bumped every time the ROM list is reset (a new search term, a different
  /// platform or collection, backing out). A page request carries the
  /// generation it was issued under, so one that lands after the list moved on
  /// can be dropped instead of appended to the list that replaced it.
  int _romsGeneration = 0;
  // True while browsing a library-wide search (no platform/collection filter):
  // ROMs are queried by [_searchTerm] alone across the whole server.
  bool _librarySearch = false;
  static const int _pageSize = 50;

  final Map<int, RommDownload> _downloads = {};
  final Map<String, RommRom> _raGameLookupCache = {};

  /// Backs [activeDownloadIds] / [downloadsRevision]; maintained by
  /// [_notifyDownloadState].
  final Set<int> _activeDownloadIds = {};
  int _downloadsRevision = 0;

  /// Whole percent last published per ROM, so a chunk that doesn't move the
  /// figure the UI renders doesn't notify at all (see
  /// [_notifyDownloadProgress]).
  final Map<int, int> _publishedPercent = {};

  /// Drives "download this whole platform/collection" (see [syncSource]).
  ///
  /// Owned here rather than by the browse screen so a sync survives leaving the
  /// RomM tab, and so [disconnect] can stop it. It notifies separately from this
  /// provider on purpose — see [RommBulkSync].
  final RommBulkSync bulkSync = RommBulkSync();

  /// Invoked (debounced) after downloads settle so freshly downloaded ROMs get
  /// indexed and the affected systems' game lists refreshed. Wired in main.dart
  /// to the config/database providers; receives the systems whose downloads
  /// completed since the last settle.
  Future<void> Function(List<SystemModel> systems)? onDownloadsSettled;

  final Map<int, _CompletedRommDownload> _completedPendingIndex = {};
  int _libraryRevision = 0;

  /// Advances after completed downloads have been indexed into user_roms.
  /// Consumers can use this to refresh derived local-library state without
  /// polling or waiting for the next app launch.
  int get libraryRevision => _libraryRevision;

  Timer? _settleTimer;
  bool _settling = false;
  static const Duration _settleDebounce = Duration(seconds: 2);

  /// Longest a finished download may sit unindexed while others keep landing.
  ///
  /// The debounce alone waits for the transfers to go *quiet*, which a bulk
  /// sync never does until it ends — so a 300-ROM platform would show nothing
  /// in the library until the whole sync finished. Past this, the next
  /// completion settles immediately and the debounce starts over.
  @visibleForTesting
  static const Duration settleMaxDefer = Duration(seconds: 45);

  /// When the oldest currently-unindexed completion landed, or null when
  /// nothing is waiting. Drives [settleMaxDefer].
  DateTime? _oldestPendingCompletion;

  /// Current user's RetroAchievements progress: RA game id → earned count.
  /// Loaded best-effort from `/api/users/me`; empty when RA isn't linked.
  Map<int, int> _raEarnedByGameId = {};

  /// Systems that received at least one successful download this session, keyed
  /// by folder name. Used to refresh the library when the browse screen closes.
  final Map<String, SystemModel> _downloadedSystems = {};

  /// Cache of RomM platform id → resolved local [SystemModel] (null = no match).
  /// Every browse-grid tile resolves its system to render the download badge;
  /// without this, each tile ran up to ~5 sequential SystemRepository queries,
  /// re-run on every GridView recycle — hundreds of redundant SQLite reads that
  /// janked scrolling. All ROMs on a platform resolve identically, so one lookup
  /// per platform suffices. Cleared on [disconnect].
  final Map<int, SystemModel?> _systemByPlatformId = {};

  /// RomM platform ids this build has no local system for (see
  /// [isPlatformSupported]). Filled by [_orderBySupport] when the platform list
  /// loads; empty means "everything is supported", which is also what a failed
  /// classification falls back to. Cleared on [disconnect].
  final Set<int> _unsupportedPlatformIds = {};

  /// Cache of RomM rom id → on-disk presence, mirroring [_systemByPlatformId]'s
  /// rationale for the download badge's *other* half. Each browse tile calls
  /// [isDownloaded] (a synchronous sqlite3 read + filesystem stats) in its
  /// State's initState, and the GridView rebuilds that State every time the tile
  /// recycles into view — so on a large platform, fast scrolling re-ran the same
  /// check hundreds of times, so we memoize it here. Set true on a completed
  /// download, dropped for a single ROM by [forgetLocalDownload], and cleared
  /// wholesale by [invalidateDownloadedCache] (browse-screen mount, catching
  /// deletions made outside this app) and by [disconnect].
  final Map<int, bool> _downloadedByRomId = {};

  /// The [RommLocalCopy] behind a `true` in [_downloadedByRomId], so the link
  /// paths can act on a ROM the badge probe already found without probing the
  /// disk a second time (two SAF stats per pre-existing ROM on a cold cache,
  /// which is what bulk sync used to pay). Only hits are kept — a miss has
  /// nothing to link — and it lives and dies with [_downloadedByRomId].
  final Map<int, RommLocalCopy> _localCopyByRomId = {};

  // ── Getters ────────────────────────────────────────────────────────────────
  RommConnectionStatus get status => _status;
  bool get isConnected => _status == RommConnectionStatus.connected;
  String? get lastError => _lastError;
  RommException? get romsFailure => _romsFailure;
  RommException? get platformsFailure => _platformsFailure;
  RommException? get collectionsFailure => _collectionsFailure;
  RommException? get restoreFailure => _restoreFailure;
  String get serverUrl => _serverUrl;
  String get username => _username;

  List<RommPlatform> get platforms => List.unmodifiable(_platforms);

  /// Human-readable platform name for [rom]: the loaded platform list's name
  /// for its slug, else the name RomM sent with the ROM, else the upper-cased
  /// slug. Null when the ROM names no platform at all.
  String? platformLabel(RommRom rom) {
    final slug = rom.platformSlug;
    if (slug.isEmpty) return rom.platformName;
    for (final platform in _platforms) {
      if (platform.slug == slug) return platform.name;
    }
    return rom.platformName ?? slug.toUpperCase();
  }

  bool get loadingPlatforms => _loadingPlatforms;

  /// [loadingPlatforms] under the name the sync layer's guards read it by.
  /// The link pass checks it the way it checks [isConnected], so it reads as
  /// a state, not a progress flag.
  bool get isLoadingPlatforms => _loadingPlatforms;

  /// Completes when the platform load in flight finishes — immediately when
  /// none is. [loadPlatforms] is a no-op while one is running, so a caller
  /// that needs the *result* (the link pass) awaits this first rather than
  /// reading an empty list and reporting nothing to do.
  Future<void> get platformsLoaded =>
      _platformsLoad?.future ?? Future<void>.value();

  /// The load [loadPlatforms] is running, for [platformsLoaded].
  Completer<void>? _platformsLoad;

  List<RommCollection> get collections => List.unmodifiable(_collections);
  bool get loadingCollections => _loadingCollections;

  RommPlatform? get currentPlatform => _currentPlatform;
  RommCollection? get currentCollection => _currentCollection;
  List<RommRom> get roms => List.unmodifiable(_roms);
  bool get loadingRoms => _loadingRoms;
  bool get romsHasMore => _romsHasMore;
  String get searchTerm => _searchTerm;
  bool get librarySearch => _librarySearch;

  RommService get service => _service;
  RommDownload? downloadFor(int romId) => _downloads[romId];

  /// What RomM knows about [rom], for the game info panel, or null when the
  /// server could not be asked (the panel then shows what the tile already
  /// carries). One request per panel opening; nothing is cached, so the panel
  /// always shows the server's current data.
  Future<RommRomDetail?> loadRomInfo(RommRom rom) async {
    final detail = await _service.getRomDetail(rom.id);
    return detail == null ? null : RommRomDetail.fromJson(detail);
  }

  /// Total time the signed-in user has played [rom] on any device, from its
  /// RomM play sessions, in seconds. Null when the sessions could not be
  /// read, which the panel treats as "don't show", not as zero.
  Future<int?> rommPlaytimeSeconds(RommRom rom) async {
    try {
      final sessions = await _service.getPlaySessions(romId: rom.id);
      var ms = 0;
      for (final session in sessions) {
        if (session.durationMs > 0) ms += session.durationMs;
      }
      return ms ~/ 1000;
    } catch (e) {
      _log.w('RomM playtime for the info panel failed: $e');
      return null;
    }
  }

  /// Arms the scan that follows a finished download, as a download would.
  @visibleForTesting
  void debugScheduleSettle() => _scheduleSettle();

  /// A ROM is downloading, or downloaded ROMs are waiting for (or in) the
  /// scan that adds them to the library: either writes the library soon.
  bool get hasDownloadsUnderway =>
      _downloads.values.any(
        (download) => download.status == RommDownloadStatus.downloading,
      ) ||
      (_settleTimer?.isActive ?? false) ||
      _settling;

  /// Ids transferring right now — at most one per worker, however many ROMs
  /// have been downloaded this session.
  ///
  /// Exists so a view can fingerprint "what is downloading" in constant time.
  /// [downloads] accumulates every ROM fetched since connecting, so scanning it
  /// on every build costs more the longer a bulk sync runs.
  Set<int> get activeDownloadIds => Set.unmodifiable(_activeDownloadIds);

  /// Bumped whenever a download's *state* changes — started, finished, failed,
  /// cancelled or cleared — and never for byte progress.
  ///
  /// Pairs with [activeDownloadIds]: together they tell a view that the set of
  /// downloads changed shape, including the case where one starts and finishes
  /// between two builds and so never appears in the active set at all.
  int get downloadsRevision => _downloadsRevision;

  /// The user's earned achievement count for [rom], or null when the game has
  /// no RA set or the user's RA progress hasn't been synced in RomM.
  int? raEarnedFor(RommRom rom) {
    final id = rom.raId;
    if (id == null) return null;
    return _raEarnedByGameId[id];
  }

  /// Systems that received a successful download this session (for an on-exit
  /// library refresh).
  List<SystemModel> get downloadedSystems =>
      _downloadedSystems.values.toList(growable: false);
  void clearDownloadedSystems() => _downloadedSystems.clear();

  /// (Re)arms the debounced settle. Called on each completed download so a
  /// burst of completions coalesces into a single rescan a short quiet period
  /// after the last one, instead of scanning per ROM or waiting for the whole
  /// batch. Fires independently of the browse screen's lifecycle.
  void _scheduleSettle() {
    final now = DateTime.now();
    final oldest = _oldestPendingCompletion ??= now;
    _settleTimer?.cancel();
    // A bulk sync completes something every few seconds, so the quiet period
    // the debounce waits for never arrives until the whole queue drains. Once
    // the oldest waiting download has been held long enough, settle now and
    // let the rest coalesce behind a fresh debounce.
    if (now.difference(oldest) >= settleMaxDefer) {
      unawaited(_runSettle());
      return;
    }
    _settleTimer = Timer(_settleDebounce, _runSettle);
  }

  Future<void> _runSettle() async {
    final handler = onDownloadsSettled;
    if (handler == null) return;
    // The scan that adds the downloads refuses while the user data moves:
    // keep them queued for after the move rather than dropping them.
    if (UserDataLocationService.isMoving) {
      _settleTimer?.cancel();
      _settleTimer = Timer(_settleDebounce, _runSettle);
      return;
    }
    // Serialize: if a settle is already scanning, wait for it to finish so a
    // long batch never overlaps scans — completions accumulate and get picked
    // up by the next run. Re-arm on the plain debounce rather than through
    // [_scheduleSettle], whose max-defer path would fire straight back into
    // here and spin while the first scan is still running.
    if (_settling) {
      _settleTimer?.cancel();
      _settleTimer = Timer(_settleDebounce, _runSettle);
      return;
    }
    final systems = downloadedSystems;
    if (systems.isEmpty) {
      _oldestPendingCompletion = null;
      return;
    }
    clearDownloadedSystems();
    // Only process the downloads present when this scan began. A completion
    // that lands during [handler] must wait for the next settle: its row does
    // not exist yet, so assigning its RA id now would silently update nothing.
    final pendingAtStart = <int, _CompletedRommDownload>{
      for (final entry in _completedPendingIndex.entries)
        if (systems.any(
          (system) => system.folderName == entry.value.system.folderName,
        ))
          entry.key: entry.value,
    };
    // These systems are being indexed now; the clock restarts for whatever
    // lands while the scan runs.
    _oldestPendingCompletion = null;
    _settling = true;
    try {
      await handler(systems);
      final completed = <_CompletedRommDownload>[
        for (final system in systems)
          ...pendingAtStart.values.where(
            (download) => download.system.folderName == system.folderName,
          ),
      ];
      for (final download in completed) {
        final systemId = download.system.id;
        final raId = download.rom.raId;
        if (systemId != null && raId != null) {
          await RetroAchievementsRepository.updateRommRomRaGameId(
            download.indexedName,
            systemId,
            raId,
          );
        }
        _completedPendingIndex.remove(download.rom.id);
        download.tracker.markIndexed();
      }
      if (completed.isNotEmpty) {
        _libraryRevision++;
        _notifyDownloadState();
      }
    } finally {
      // A failed or incomplete scan only clears entries it actually attempted;
      // later completions remain queued for the next settle.
      for (final download in pendingAtStart.values.toList()) {
        _completedPendingIndex.remove(download.rom.id);
        download.tracker.markIndexed();
      }
      _settling = false;
    }
  }

  /// Known IGDB-style RomM slug → NeoStation folder name mismatches. Tried after
  /// direct slug/fs_slug lookups, which already cover the matching majority.
  static const Map<String, String> _slugAliases = {
    'ps': 'ps1',
    'psx': 'ps1',
    'playstation': 'ps1',
    'genesis-slash-megadrive': 'genesis',
    'sega-mega-drive-slash-genesis': 'genesis',
    'sega-master-system-slash-mark-iii': 'sms',
    'sega-master-system': 'sms',
    'turbografx16--1': 'tg16',
    'turbografx-16-slash-pc-engine-cd': 'pccd',
    'atari2600': '2600',
    'atari-2600': '2600',
    'atari5200': '5200',
    'atari7800': '7800',
    'wonderswan-color': 'wsc',
    'wonderswan': 'ws',
    'neo-geo-pocket-color': 'ngpc',
    'neo-geo-pocket': 'ngp',
    'virtualboy': 'vb',
    'virtual-boy': 'vb',
    'sega32x': '32x',
    'sega-32x': '32x',
    'segacd': 'scd',
    'sega-cd': 'scd',
    'gamegear': 'gg',
    'sega-game-gear': 'gg',
    'arcade': 'mame',
    'commodore-c64-slash-128-slash-max': 'c64',
    'dreamcast': 'dc',
    'super-famicom': 'sfc',
  };

  // ── Lifecycle / connection ──────────────────────────────────────────────────

  /// Loads any persisted credentials/tokens and configures the service.
  ///
  /// A saved account reports [RommConnectionStatus.connected] straight away,
  /// so the cached library stays usable offline, and is then verified in the
  /// background (see [_checkAccount]).
  Future<void> initialize() async {
    final epoch = ++_connectionEpoch;
    _restoreFailure = null;
    _forgetAccountCheck();
    try {
      final config = await RommRepository.getConfig();
      if (config == null) {
        _status = RommConnectionStatus.disconnected;
        notifyListeners();
        return;
      }
      _serverUrl = config['server_url'] as String;
      _username = config['username'] as String? ?? '';
      final apiKey = config['api_key'] as String? ?? '';
      _service.configure(
        serverUrl: _serverUrl,
        username: _username,
        password: config['password'] as String? ?? '',
        apiKey: apiKey,
        accessToken: config['access_token'] as String?,
        refreshToken: config['refresh_token'] as String?,
        tokenExpiresMs: config['token_expires'] as int?,
      );
      // These tokens came straight from the DB; mark them as persisted so the
      // first browse call doesn't re-write an identical row. An API-key
      // connection has no tokens at all, so there is never anything to persist.
      _lastPersistedAccessToken = config['access_token'] as String?;
      // Shown connected at once, but nothing syncs through a game link until
      // the server says which account this is (see [ensureAccountChecked]).
      // The check that the saved account still signs in is that check.
      _accountCheckPending = true;
      _status = RommConnectionStatus.connected;
      notifyListeners();
      unawaited(_startAccountCheck(epoch));
    } catch (e) {
      _log.e('RomM initialize failed: $e');
      _status = RommConnectionStatus.disconnected;
      notifyListeners();
    }
  }

  /// Bumped by every [initialize], [connect] and [disconnect], so a
  /// background check that finishes late cannot overwrite a newer state.
  int _connectionEpoch = 0;

  /// Authenticates, persists credentials + tokens, and marks the provider
  /// connected. Returns null on success, or the failure: its
  /// [RommException.kind] says why in a form the UI can translate
  /// (`rommFailureMessage`), its message is English for the log.
  ///
  /// Pass either [username]/[password] for the OAuth2 password grant or an
  /// [apiKey] for a RomM Client API Token; the mode that isn't used is stored
  /// empty, so reconnecting one way clears the other way's secret.
  Future<RommException?> connect({
    required String serverUrl,
    String username = '',
    String password = '',
    String apiKey = '',
  }) async {
    _connectionEpoch++;
    _forgetAccountCheck();
    // Unchecked until the server has said which account this is: the links
    // this device holds may be another account's (another server, or this
    // one rebuilt).
    _accountCheckPending = true;
    _status = RommConnectionStatus.connecting;
    _lastError = null;
    // Signing in again is the answer to a rejected saved account; whatever
    // this attempt says replaces it.
    _restoreFailure = null;
    notifyListeners();

    _service.configure(
      serverUrl: serverUrl,
      username: username,
      password: password,
      apiKey: apiKey,
    );
    final int signIns;
    final RommAccount? account;
    try {
      await _service.verifyConnection();
      // Read together: the account, and the sign-in it was read under.
      signIns = _service.signIns;
      account = _service.account;
    } on RommException catch (e) {
      // The user sees a translated message for e.kind; the cause is here.
      _log.w(
        'RomM: connecting to ${_service.baseUrl} failed (${e.kind.name}): '
        '${e.message}'
        '${e.serverResponse == null ? '' : ' — server answered: ${e.serverResponse}'}',
      );
      return _connectFailed(e);
    } catch (e) {
      _log.w('RomM: connecting to ${_service.baseUrl} failed: $e');
      return _connectFailed(RommException('Connection failed: $e'));
    }

    await RommRepository.saveConfig(
      serverUrl: _service.baseUrl,
      // The service resolves the API key's owner during authentication, so an
      // API-key connection still gets a username to show in the UI.
      username: _service.username,
      password: password,
      apiKey: apiKey,
    );
    // Only the password grant produces tokens worth caching; an API key is
    // itself the credential and is already in the config row.
    if (!_service.usesApiKey) {
      final saved = await RommRepository.saveTokens(
        accessToken: _service.accessToken!,
        refreshToken: _service.refreshToken,
        tokenExpires: _service.tokenExpiresMs,
      );
      // Left unmarked when the save failed, so the next call saves it again.
      if (saved) _lastPersistedAccessToken = _service.accessToken;
    }

    _serverUrl = _service.baseUrl;
    _username = _service.username;
    // Before anything syncs: set the links to this account.
    await _adoptAccount(_connectionEpoch, signIns, account);
    _status = RommConnectionStatus.connected;
    notifyListeners();
    _flushQueuedPlaytime();
    return null;
  }

  /// Ends a [connect] that could not sign in: shown as failed, with no
  /// account check left waiting, and returns [failure].
  RommException _connectFailed(RommException failure) {
    _forgetAccountCheck();
    _status = RommConnectionStatus.error;
    _lastError = failure.message;
    notifyListeners();
    return failure;
  }

  /// True from a restored or new connection until the server has said which
  /// account it is and the game links have been set to that account's
  /// ([RommLinkScopeRepository.adopt]).
  bool _accountCheckPending = false;

  /// The account check in flight, shared by everyone waiting for it: the
  /// restore check at startup and every [ensureAccountChecked].
  Future<bool>? _accountCheck;

  /// [RommService.signIns] when the account was last checked. A password
  /// sign-in since (the service signing in again after the server refused
  /// its tokens, as a server rebuilt at the same address would) means the
  /// account is asked again.
  int _checkedSignIns = 0;

  /// The scope the links were last set to on this connection, or null.
  String? _adoptedScope;

  /// Whether the links have been set to an account on this connection. A
  /// later check that finds another account means the server changed under
  /// the connection (see [idEpoch]).
  bool _accountAdopted = false;

  /// Whether the last account check failed because the server could not be
  /// reached (offline, or it didn't answer in time), as opposed to refusing
  /// or misanswering. The upload sweep reports the two apart.
  bool get accountCheckUnreachable => _accountCheckUnreachable;
  bool _accountCheckUnreachable = false;

  /// Advances every time the account behind the connection turns out to be
  /// another one than the links were set to ([RommScopeChange.switched]).
  /// What anything learned through the old account's game ids is stale then:
  /// the save-sync provider compares this to drop its per-game states.
  int get accountSwitches => _accountSwitches;
  int _accountSwitches = 0;

  /// Identifies where a game id read now comes from: changes with each
  /// connection, and when a later check of a connection finds another
  /// account behind it (the server rebuilt while connected, or another
  /// account signed in). A game id read under one names nothing under the
  /// next, so a link writer that started under one checks it is still
  /// current before writing (see [mayWriteLinksFrom]).
  ///
  /// The first check of a connection finding another account does not
  /// change it: what was read before then was read from this server as it
  /// is, and only the links on this device were another account's.
  int get idEpoch => _idEpoch;
  int _idEpoch = 0;

  /// Whether a game link may be written for a game id read under [epoch]
  /// (see [idEpoch]): the account is checked, and the ids still come from
  /// the same place.
  Future<bool> mayWriteLinksFrom(int epoch) async =>
      epoch == _idEpoch && await ensureAccountChecked() && epoch == _idEpoch;

  /// Writes the link the user picked for a game ([RommSaveMapRepository
  /// .putManualMapping]) when it may be written for a game id read under
  /// [epoch] ([mayWriteLinksFrom]). True when it was written.
  Future<bool> putManualLinkFrom(
    int epoch, {
    required String romname,
    required String systemFolder,
    required int rommRomId,
    String? fsName,
  }) async =>
      await mayWriteLinksFrom(epoch) &&
      await RommSaveMapRepository.putManualMapping(
        romname: romname,
        systemFolder: systemFolder,
        rommRomId: rommRomId,
        fsName: fsName,
      );

  /// Whether game links, queued play sessions and the playtime ledger may be
  /// used: false only while a connection's account is still unchecked. (Not
  /// being connected is for each caller to check, as before.)
  ///
  /// RomM game ids belong to one server, so a link made with another account
  /// (another server, or the same one rebuilt with a fresh database) names
  /// another game here (NEO-311). Save sync, the upload sweep, playtime and
  /// rescrapes ask this first. A restored connection is checked in the
  /// background at startup; one that could not reach the server then is
  /// checked here, once the server answers, and so is one the service has
  /// signed in to again since.
  Future<bool> ensureAccountChecked() async {
    if (!_accountUnchecked) return true;
    if (!isConnected) return false;
    return _accountCheck ?? _startAccountCheck(_connectionEpoch);
  }

  /// [_accountCheckPending], set again first when the service has signed in
  /// with the password since the account was checked. A flag read: nothing
  /// is asked of the server.
  bool get _accountUnchecked {
    if (!_accountCheckPending &&
        isConnected &&
        _service.signIns != _checkedSignIns) {
      _log.i('RomM: signed in again; checking which account this is');
      _accountCheckPending = true;
    }
    return _accountCheckPending;
  }

  /// Starts the account check without waiting for it when one is due, so the
  /// browse screen's badges and link paths, which read the links, are not
  /// left reading the last account's.
  void _checkAccountInBackground() {
    if (isConnected && _accountUnchecked) unawaited(ensureAccountChecked());
  }

  /// Starts the account check for connection [epoch], shared through
  /// [_accountCheck] until it ends, then lets queued playtime go up.
  Future<bool> _startAccountCheck(int epoch) {
    final check = _accountCheck = _checkAccount(epoch);
    unawaited(
      check.then((checked) {
        if (identical(_accountCheck, check)) _accountCheck = null;
        // After the check is cleared, so a sign-in since it read the account
        // starts another before anything is sent.
        if (checked) _flushQueuedPlaytime();
      }),
    );
    return check;
  }

  /// Forgets the last connection's account check, for a new connection,
  /// whose game ids are not the last one's.
  void _forgetAccountCheck() {
    _accountCheckPending = false;
    _accountCheck = null;
    _adoptedScope = null;
    _accountAdopted = false;
    _accountCheckUnreachable = false;
    _idEpoch++;
  }

  /// Asks the server which account this is (unless it said since the last
  /// sign-in) and sets the game links to it. True when they are set.
  ///
  /// Also confirms a restored account still authenticates. Only a definite
  /// rejection (401/403) reports [RommConnectionStatus.error]. An unreachable
  /// server is normal offline, or before Wi-Fi associates at boot, so the
  /// account stays connected, unchecked, and the next [ensureAccountChecked]
  /// asks again. A token refreshed along the way is persisted, because the
  /// server may already have rotated the refresh token the DB holds.
  Future<bool> _checkAccount(int epoch) async {
    try {
      if (_service.account == null) await _service.verifyStoredConnection();
      // Read together: the account, and the sign-in it was read under.
      final signIns = _service.signIns;
      final account = _service.account;
      if (epoch != _connectionEpoch) return false;
      _accountCheckUnreachable = false;
      await _persistRefreshedTokens();
      if (epoch != _connectionEpoch) return false;
      await _adoptAccount(epoch, signIns, account);
      return epoch == _connectionEpoch && !_accountCheckPending;
    } on RommException catch (e) {
      if (epoch != _connectionEpoch) return false;
      _accountCheckUnreachable =
          e.kind == RommFailure.unreachable || e.kind == RommFailure.timeout;
      if (e.statusCode == 401 || e.statusCode == 403) {
        _log.w('RomM: saved account was rejected: ${e.message}');
        _status = RommConnectionStatus.error;
        _lastError = e.message;
        _restoreFailure = e;
        notifyListeners();
      } else {
        _log.w('RomM: could not check which account this is: ${e.message}');
      }
      return false;
    } catch (e) {
      if (epoch != _connectionEpoch) return false;
      _accountCheckUnreachable = false;
      _log.w('RomM: could not check which account this is: $e');
      return false;
    }
  }

  /// Sets the game links (and queued play sessions and playtime ledger) to
  /// [account], which the server just named, setting another account's
  /// aside, and gives the save sync records their account
  /// ([RommLinkScopeRepository.adopt]). An answer that names no account
  /// changes nothing: every RomM since 4.0 names one, and refusing to sync
  /// over a missing field would be worse than the risk it guards against.
  ///
  /// [signIns] is [RommService.signIns] when [account] was read. A sign-in
  /// since then may have been to another account: the links are still set to
  /// [account], whose they were, and the next [ensureAccountChecked] (which
  /// the playtime push waits for too) asks again ([_accountUnchecked]).
  Future<void> _adoptAccount(
    int epoch,
    int signIns,
    RommAccount? account,
  ) async {
    try {
      if (account == null) {
        _log.w(
          'RomM: the server did not say which account this is; links kept',
        );
      } else {
        final result = await RommLinkScopeRepository.adopt(account.scope);
        if (epoch != _connectionEpoch) return;
        if (result.change == RommScopeChange.switched) {
          // Found by a later check: the server changed under the connection,
          // so ids read from it before now name other games.
          if (_accountAdopted) _idEpoch++;
          _forgetServerIds();
        } else {
          // A look made while the account was unchecked left the recorded
          // names out (see [_existingRomFile]): what it missed may be there.
          final memoised = _downloadedByRomId.length;
          _downloadedByRomId.removeWhere((_, downloaded) => !downloaded);
          if (_downloadedByRomId.length != memoised) _notifyDownloadState();
        }
      }
      if (epoch != _connectionEpoch) return;
      _adoptedScope = account?.scope;
      _accountAdopted = true;
      _checkedSignIns = signIns;
      _accountCheckPending = false;
      notifyListeners();
    } catch (e) {
      // Left pending: nothing syncs through a link that may be another
      // account's, and the next [ensureAccountChecked] tries again.
      _log.e(
        'RomM: could not set the game links to this account: '
        '${SyncRecordRepository.describeError(e)}',
      );
    }
  }

  /// Drops what this session learned through the last account's game and
  /// platform ids, as [disconnect] does but keeping the connection, after the
  /// links were set to another account. A platform list that was showing is
  /// loaded again.
  void _forgetServerIds() {
    _accountSwitches++;
    final hadPlatforms = _platforms.isNotEmpty;
    _platforms = [];
    _platformsFailure = null;
    _platformIdsBySystemName = null;
    _collections = [];
    _collectionsFailure = null;
    _currentPlatform = null;
    _currentCollection = null;
    _librarySearch = false;
    _searchTerm = '';
    _resetRoms();
    // A transfer still running keeps its entry (and its progress UI); a
    // finished one would badge another game under its id.
    _downloads.removeWhere(
      (_, d) => d.status != RommDownloadStatus.downloading,
    );
    _raGameLookupCache.clear();
    _raEarnedByGameId = {};
    _systemByPlatformId.clear();
    _unsupportedPlatformIds.clear();
    _downloadedByRomId.clear();
    _localCopyByRomId.clear();
    _notifyDownloadState();
    if (hadPlatforms) unawaited(loadPlatforms());
  }

  /// Drains the play-session outbox in the background once a connection exists.
  ///
  /// Sessions are queued at game exit whether or not the server was reachable
  /// (and whether or not RomM is the active *save* sync provider), so this is
  /// the catch-up that gets play from an offline stretch onto the server.
  /// Fire-and-forget: nothing in the UI waits on a statistic.
  void _flushQueuedPlaytime() {
    if (!_service.playtimeSyncAvailable) return;
    unawaited(() async {
      // Queued sessions name games by id: not sent until the links are this
      // account's, which a sign-in since they were set may have changed.
      if (!await ensureAccountChecked()) return;
      try {
        await RommPlaytimeService.flushQueuedSessions(_service);
      } catch (e) {
        _log.w('RomM playtime flush on connect failed: $e');
      }
    }());
  }

  /// Clears stored credentials and resets all browse state.
  Future<void> disconnect() async {
    // Stop a bulk sync before the credentials go: its remaining transfers would
    // otherwise keep running (and failing) against a server we just forgot.
    bulkSync.cancel();
    _connectionEpoch++;
    _forgetAccountCheck();
    // Their completions would write links and caches under this server's ids
    // into whatever connection comes next.
    for (final download in _downloads.values) {
      if (download.status == RommDownloadStatus.downloading) {
        download.cancelRequested = true;
      }
    }
    await RommRepository.clearConfig();
    _status = RommConnectionStatus.disconnected;
    _lastError = null;
    _restoreFailure = null;
    _serverUrl = '';
    _username = '';
    _platforms = [];
    _platformsFailure = null;
    _platformIdsBySystemName = null;
    _collections = [];
    _collectionsFailure = null;
    _currentPlatform = null;
    _currentCollection = null;
    _librarySearch = false;
    _searchTerm = '';
    _resetRoms();
    _downloads.clear();
    _raGameLookupCache.clear();
    _raEarnedByGameId = {};
    _downloadedSystems.clear();
    _systemByPlatformId.clear();
    _unsupportedPlatformIds.clear();
    _downloadedByRomId.clear();
    _localCopyByRomId.clear();
    _lastPersistedAccessToken = null;
    notifyListeners();
  }

  // ── Browsing ────────────────────────────────────────────────────────────────

  /// Loads (and caches) the platform list. Pass [force] to refetch.
  Future<void> loadPlatforms({bool force = false}) async {
    _checkAccountInBackground();
    if (_loadingPlatforms) return;
    if (_platforms.isNotEmpty && !force) return;
    _loadingPlatforms = true;
    final load = _platformsLoad = Completer<void>();
    _lastError = null;
    _platformsFailure = null;
    notifyListeners();
    try {
      // Via the [service] getter, not [_service], so a test can substitute the
      // server the same way the sync-provider tests already do.
      _platforms = await _orderBySupport(await service.getPlatforms());
      // Persist any refreshed token so it survives restarts.
      await _persistRefreshedTokens();
      // RA progress is supplementary; never let it block platform browsing.
      // Fetch it in the background and repaint (achievement badges) when it
      // lands, rather than awaiting a second /api/users/me round-trip here.
      unawaited(_loadRaProgression().then((_) => notifyListeners()));
    } on RommException catch (e) {
      _lastError = e.message;
      _platformsFailure = e;
    } catch (e) {
      _lastError = 'Failed to load platforms: $e';
      _platformsFailure = RommException(_lastError!);
    } finally {
      _loadingPlatforms = false;
      _platformsLoad = null;
      load.complete();
      notifyListeners();
    }
  }

  /// Loads (and caches) the collection list (user + virtual). Pass [force] to
  /// refetch. Virtual collections are best-effort: if that endpoint fails the
  /// user collections are still returned.
  Future<void> loadCollections({bool force = false}) async {
    if (_loadingCollections) return;
    if (_collections.isNotEmpty && !force) return;
    _loadingCollections = true;
    _lastError = null;
    _collectionsFailure = null;
    notifyListeners();
    try {
      final user = await _service.getCollections();
      var virtual = const <RommCollection>[];
      try {
        virtual = await _service.getVirtualCollections();
      } catch (e) {
        // Virtual collections are optional; a server-side failure here must not
        // hide the user's own collections.
        _log.w('RomM virtual collections unavailable: $e');
      }
      _collections = [...user, ...virtual];
      await _persistRefreshedTokens();
    } on RommException catch (e) {
      _lastError = e.message;
      _collectionsFailure = e;
    } catch (e) {
      _lastError = 'Failed to load collections: $e';
      _collectionsFailure = RommException(_lastError!);
    } finally {
      _loadingCollections = false;
      notifyListeners();
    }
  }

  /// Selects a platform and loads its first page of ROMs.
  Future<void> selectPlatform(
    RommPlatform platform, {
    String search = '',
  }) async {
    _currentCollection = null;
    _currentPlatform = platform;
    _librarySearch = false;
    _searchTerm = search;
    _resetRoms();
    notifyListeners();
    await loadMoreRoms();
  }

  /// Selects a collection and loads its first page of ROMs.
  Future<void> selectCollection(
    RommCollection collection, {
    String search = '',
  }) async {
    _currentPlatform = null;
    _currentCollection = collection;
    _librarySearch = false;
    _searchTerm = search;
    _resetRoms();
    notifyListeners();
    await loadMoreRoms();
  }

  /// Re-runs the current query (platform, collection or library-wide) with a
  /// new search term.
  Future<void> searchRoms(String term) async {
    if (_currentCollection != null) {
      await selectCollection(_currentCollection!, search: term);
    } else if (_currentPlatform != null) {
      await selectPlatform(_currentPlatform!, search: term);
    } else if (_librarySearch) {
      await searchLibrary(term);
    }
  }

  /// The system [rom] belongs to, as the user would name it: RomM's own name
  /// for its platform, else the loaded platform with its id, else its slug.
  String platformLabelFor(RommRom rom) {
    final named = rom.platformName;
    if (named != null && named.isNotEmpty) return named;
    for (final platform in _platforms) {
      if (platform.id == rom.platformId) return platform.name;
    }
    final current = _currentPlatform;
    if (current != null && current.id == rom.platformId) return current.name;
    return rom.platformSlug;
  }

  /// Finds a RomM title with the exact RetroAchievements game id.
  ///
  /// RomM's public list API filters by title rather than `ra_id`, so the known
  /// RA game title deliberately narrows the request before the stable numeric
  /// id makes the final decision. This is an AOTW-sized lookup, not a library
  /// sweep.
  Future<RommRom?> findRomByRaGameId(int gameId, String gameTitle) async {
    final result = await findRomByRaGameIdResult(gameId, gameTitle);
    return result.rom;
  }

  Future<RommRaLookupResult> findRomByRaGameIdResult(
    int gameId,
    String gameTitle, {
    bool forceRefresh = false,
  }) async {
    if (!isConnected || gameId <= 0 || gameTitle.trim().isEmpty) {
      return RommRaLookupResult(
        isConnected
            ? RommRaLookupStatus.missing
            : RommRaLookupStatus.notConnected,
      );
    }
    final cacheKey = '$gameId|${gameTitle.trim().toLowerCase()}';
    // Only a match is kept. A miss is asked again next time: kept, it hid the
    // download for the rest of the session even after RomM gained the game,
    // or when the first search answered before RomM was ready.
    final cached = forceRefresh ? null : _raGameLookupCache[cacheKey];
    if (cached != null) {
      return RommRaLookupResult(RommRaLookupStatus.found, rom: cached);
    }
    try {
      final matches = await _service.getRoms(search: gameTitle, limit: 100);
      await _persistRefreshedTokens();
      for (final rom in matches) {
        if (rom.raId == gameId) {
          _raGameLookupCache[cacheKey] = rom;
          return RommRaLookupResult(RommRaLookupStatus.found, rom: rom);
        }
      }
      return const RommRaLookupResult(RommRaLookupStatus.missing);
    } on RommException catch (e) {
      _log.w('RomM RA lookup failed: ${e.message}');
    } catch (e) {
      _log.w('RomM RA lookup failed: $e');
    }
    return const RommRaLookupResult(RommRaLookupStatus.failed);
  }

  /// Enters a library-wide search: queries ROMs by [term] alone across the
  /// whole server, with no platform or collection filter. An empty [term]
  /// lists the entire library (paginated), which the user can then narrow.
  Future<void> searchLibrary(String term) async {
    _currentPlatform = null;
    _currentCollection = null;
    _librarySearch = true;
    _searchTerm = term;
    _resetRoms();
    notifyListeners();
    // An empty term would page the entire server library (and mass-init a tile
    // per ROM). Library search is query-driven: wait for the user to type.
    if (term.trim().isEmpty) return;
    await loadMoreRoms();
  }

  /// Returns to the platform/collection list (the in-screen / system back
  /// action), clearing whichever browse target is active.
  void backToPlatforms() {
    _currentPlatform = null;
    _currentCollection = null;
    _librarySearch = false;
    _searchTerm = '';
    _resetRoms();
    notifyListeners();
  }

  /// Empties the ROM list and retires whatever page request is on the wire:
  /// the loading flag is released here so the query that replaces it isn't
  /// blocked by a request whose answer is about to be discarded.
  void _resetRoms() {
    _roms = [];
    _romsFailure = null;
    _romsOffset = 0;
    _romsHasMore = false;
    _loadingRoms = false;
    _romsGeneration++;
  }

  /// Loads the next page of ROMs for the current platform, collection or
  /// library-wide search.
  ///
  /// A page that comes back after the list has been reset — a newer search
  /// term, a different platform, or backing out — is dropped rather than
  /// appended: it answers a question the user is no longer asking.
  Future<void> loadMoreRoms() async {
    _checkAccountInBackground();
    final platform = _currentPlatform;
    final collection = _currentCollection;
    if ((platform == null && collection == null && !_librarySearch) ||
        _loadingRoms) {
      return;
    }
    // A library search with no term must not page the whole server library.
    if (_librarySearch && _searchTerm.trim().isEmpty) return;
    final generation = _romsGeneration;
    final term = _searchTerm;
    final offset = _romsOffset;
    _loadingRoms = true;
    _lastError = null;
    _romsFailure = null;
    notifyListeners();
    try {
      final page = await _service.getRoms(
        platformId: platform?.id,
        collectionId: (collection != null && !collection.isVirtual)
            ? int.tryParse(collection.id)
            : null,
        virtualCollectionId: (collection != null && collection.isVirtual)
            ? collection.id
            : null,
        search: term,
        limit: _pageSize,
        offset: offset,
      );
      // Refreshed tokens are account state, not list state: keep them even
      // when the page itself is stale.
      await _persistRefreshedTokens();
      if (generation != _romsGeneration) {
        _log.d(
          'RomM ROM page dropped as stale: generation=$generation '
          'current=$_romsGeneration term="$term" offset=$offset '
          'count=${page.length}',
        );
        return;
      }
      _roms = [..._roms, ...page];
      _romsOffset += page.length;
      _romsHasMore = page.length >= _pageSize;
    } on RommException catch (e) {
      if (generation != _romsGeneration) {
        _log.d(
          'RomM ROM page failure dropped as stale: generation=$generation '
          'current=$_romsGeneration term="$term" error=${e.message}',
        );
        return;
      }
      _lastError = e.message;
      _romsFailure = e;
    } catch (e) {
      if (generation != _romsGeneration) {
        _log.d(
          'RomM ROM page failure dropped as stale: generation=$generation '
          'current=$_romsGeneration term="$term" error=$e',
        );
        return;
      }
      _lastError = 'Failed to load ROMs: $e';
      _romsFailure = RommException(_lastError!);
    } finally {
      // A stale request's loading flag was already released by [_resetRoms];
      // clearing it here would cancel the flag of the load that replaced it.
      if (generation == _romsGeneration) {
        _loadingRoms = false;
        notifyListeners();
      }
    }
  }

  // ── System mapping / destination ────────────────────────────────────────────

  /// Resolves the local [SystemModel] for a RomM ROM, or null if none matches.
  ///
  /// Memoized per platform id (see [_systemByPlatformId]) so the browse grid
  /// resolves each platform once instead of per tile.
  Future<SystemModel?> resolveSystem(RommRom rom) async {
    if (_systemByPlatformId.containsKey(rom.platformId)) {
      return _systemByPlatformId[rom.platformId];
    }
    final resolved = await _resolveSystemUncached(rom);
    _systemByPlatformId[rom.platformId] = resolved;
    return resolved;
  }

  Future<SystemModel?> _resolveSystemUncached(RommRom rom) async {
    final platform = _platformFor(rom);
    final candidates = <String>[
      // RomM 5.5 files several arcade boards under the one slug `arcade`; the
      // folder it was scanned from still names the board.
      if (rom.platformSlug == _arcadeSlug)
        _foldedBoard(platform?.fsSlug ?? rom.platformFsSlug),
      rom.platformSlug,
      _slugAliases[rom.platformSlug] ?? '',
    ];
    if (platform != null) {
      candidates.addAll(_platformCandidates(platform));
    }
    for (final c in candidates) {
      if (c.isEmpty) continue;
      final sys = await SystemRepository.getSystemByFolderName(c);
      if (sys != null) return sys;
    }
    return null;
  }

  /// Local system name -> the RomM platform ids that map onto it, built once.
  ///
  /// The inverse of [resolveSystem]: the search screen knows which *local*
  /// system the user picked from the platform chip and needs the RomM ids to
  /// send as `platform_ids`. Several RomM platforms can share one local system
  /// (slug aliases), hence a list per name.
  Map<String, List<int>>? _platformIdsBySystemName;

  /// RomM platform ids whose ROMs belong to the local system called [realName].
  ///
  /// Returns empty when RomM has no platform for that system, which callers
  /// should treat as "this filter excludes every remote result" rather than
  /// "no filter".
  Future<List<int>> platformIdsForSystemName(String realName) async {
    final index = _platformIdsBySystemName ?? await _buildPlatformIdIndex();
    return index[realName] ?? const [];
  }

  /// [platformIdsForSystemName] for the local system in [folder], empty when
  /// there is no such system (or its table can't be read).
  Future<List<int>> platformIdsForSystemFolder(String folder) async {
    final system = await SystemRepository.getSystemByFolderName(folder);
    if (system == null) return const [];
    return platformIdsForSystemName(system.realName);
  }

  /// Builds the index, and caches it **only when it found something**.
  ///
  /// [loadPlatforms] swallows a failure into `_lastError` and leaves
  /// `_platforms` empty, so a transient blip at first call would otherwise pin
  /// an empty index for the life of the session: every system would report "not
  /// on the server", the picker would say so, and only a disconnect would clear
  /// it. [systemForPlatform] below already refuses to cache a null for exactly
  /// this reason; this follows the same rule one level up.
  ///
  /// An empty result is therefore recomputed next call, which costs one
  /// `loadPlatforms` — and that is itself short-circuited once `_platforms` is
  /// populated, so a server that genuinely has no platforms is asked again
  /// rather than being remembered wrongly.
  Future<Map<String, List<int>>> _buildPlatformIdIndex() async {
    await loadPlatforms();
    final index = <String, List<int>>{};
    for (final platform in _platforms) {
      final system = await _systemForPlatform(platform);
      if (system == null) continue;
      (index[system.realName] ??= <int>[]).add(platform.id);
    }
    if (index.isNotEmpty) _platformIdsBySystemName = index;
    return index;
  }

  /// Local system for a RomM platform, for callers that have a platform and
  /// not a ROM (the connect-time link pass).
  ///
  /// Reads the per-platform cache but, unlike [resolveSystem], never writes a
  /// null into it: [SystemRepository.getSystemByFolderName] answers null for
  /// an unreadable or still-loading system table as readily as for a platform
  /// with no match, and a null pinned during that window would leave the
  /// platform unlinkable until the next connect. A hit is cached, so a
  /// platform that failed to resolve once is simply asked again next time.
  Future<SystemModel?> systemForPlatform(RommPlatform platform) async {
    final cached = _systemByPlatformId[platform.id];
    if (cached != null) return cached;
    final system = await _systemForPlatform(platform);
    if (system != null) _systemByPlatformId[platform.id] = system;
    return system;
  }

  /// Local system for a RomM platform, using the same slug/alias candidates
  /// [_resolveSystemUncached] tries for a ROM.
  Future<SystemModel?> _systemForPlatform(RommPlatform platform) async {
    for (final candidate in _platformCandidates(platform)) {
      if (candidate.isEmpty) continue;
      final system = await SystemRepository.getSystemByFolderName(candidate);
      if (system != null) return system;
    }
    return null;
  }

  /// RomM's slug for its generic Arcade platform.
  static const String _arcadeSlug = 'arcade';

  /// The arcade boards RomM 5.5 folded into [_arcadeSlug] (RomM 5.4 gave each
  /// its own slug), by the folder name a library keeps them under.
  static const Set<String> _foldedBoards = {
    'cps1',
    'cps2',
    'cps3',
    'model1',
    'system16',
    'system32',
    'system-32',
  };

  /// [fsSlug] when it names one of the [_foldedBoards], else ''. Only those:
  /// RomM 5.4 also gives `mame`, `fbneo` and `naomi` folders the `arcade`
  /// slug, and they have always resolved to the Arcade system here.
  static String _foldedBoard(String? fsSlug) {
    final folder = fsSlug?.trim() ?? '';
    return _foldedBoards.contains(folder.toLowerCase()) ? folder : '';
  }

  /// The folder names to look [platform] up by, in order: its slug, then the
  /// folder RomM scanned it from, then a known alias. A RomM 5.5 `arcade`
  /// platform scanned from a board's folder tries that folder first, so CPS2
  /// (slug `arcade`, folder `cps2`) lands on the CPS2 system as it did on 5.4
  /// rather than on the generic Arcade one. Everywhere else the slug stays
  /// first: a library folder can name a different local system than RomM's
  /// slug does (`megadrive` against `genesis`).
  static List<String> _platformCandidates(RommPlatform platform) {
    final fsSlug = platform.fsSlug ?? '';
    return [
      if (platform.slug == _arcadeSlug) _foldedBoard(fsSlug),
      platform.slug,
      fsSlug,
      _slugAliases[platform.slug] ?? '',
    ];
  }

  RommPlatform? _platformFor(RommRom rom) {
    for (final platform in _platforms) {
      if (platform.id == rom.platformId) return platform;
    }
    return null;
  }

  /// True when this build has a local system for [platformId] — i.e. a ROM from
  /// it can actually be placed and launched here.
  bool isPlatformSupported(int platformId) =>
      !_unsupportedPlatformIds.contains(platformId);

  /// Returns [platforms] reordered supported-first, recording the rest in
  /// [_unsupportedPlatformIds].
  ///
  /// RomM serves every platform it has scanned, including ones NeoStation has no
  /// system definition — or no slug alias — for. Those were indistinguishable
  /// from the rest until a download failed with
  /// [RommDownloadError.noSystemMatch] at the very end of the flow. They stay in
  /// the list (a platform the user knows is on their server should not silently
  /// vanish) but sort last and are marked by the browse screen.
  ///
  /// Server order is preserved within each group. Only *positive* resolutions
  /// warm [_systemByPlatformId]: this probe reads the platform's own slugs while
  /// [_resolveSystemUncached] also tries the ROM's, so caching a null here could
  /// hide a match the richer path would still find.
  ///
  /// Fails open twice over, because wrongly marking a platform unusable is
  /// worse than not marking one at all. The `catch` is the obvious half; the
  /// "nothing resolved" check is the half that actually fires, because
  /// [SystemRepository.getSystemByFolderName] swallows its own exceptions and
  /// answers null — making a database that is unreadable, still loading, or
  /// simply empty indistinguishable from a platform with no match. Either way a
  /// zero-hit sweep says the local library could not be read rather than that
  /// every last platform is unusable, so nothing is marked.
  Future<List<RommPlatform>> _orderBySupport(
    List<RommPlatform> platforms,
  ) async {
    _unsupportedPlatformIds.clear();
    final supported = <RommPlatform>[];
    final unsupported = <RommPlatform>[];
    try {
      for (final platform in platforms) {
        final system = await _systemForPlatform(platform);
        if (system == null) {
          _unsupportedPlatformIds.add(platform.id);
          unsupported.add(platform);
        } else {
          _systemByPlatformId[platform.id] = system;
          supported.add(platform);
        }
      }
    } catch (e) {
      _log.w('RomM platform support check failed, treating all as usable: $e');
      _unsupportedPlatformIds.clear();
      return platforms;
    }
    if (supported.isEmpty && platforms.isNotEmpty) {
      _log.w(
        'RomM: no local system matched any of ${platforms.length} platforms — '
        'treating all as usable (the local system list looks unreadable)',
      );
      _unsupportedPlatformIds.clear();
      return platforms;
    }
    // Logged unconditionally: "no line" would otherwise be ambiguous between
    // "every platform resolved" and "the classification never ran". Unsupported
    // platforms are named rather than counted because one is often a *missing
    // slug alias* for a system we do support, and the slug is what says which
    // alias to add (see [_slugAliases]).
    _log.i(
      unsupported.isEmpty
          ? 'RomM: all ${platforms.length} platforms map to a local system'
          : 'RomM: ${unsupported.length}/${platforms.length} platforms have no '
                'local system: ${unsupported.map((p) => p.slug).join(', ')}',
    );
    return [...supported, ...unsupported];
  }

  /// Resolves a configured ROM folder to a real filesystem base path.
  ///
  /// Plain paths are returned as-is. Android's folder picker stores folders as
  /// SAF `content://` tree URIs even for real directories; the shared
  /// [UserDataLocationService.safUriToRealPath] maps those onto `/storage/...`
  /// (primary + removable volumes) so we can read/write them directly when the
  /// app holds broad storage access. Returns null for URIs it can't map.
  String? _folderToRealBase(String folder) {
    if (!folder.startsWith('content://')) return folder;
    return UserDataLocationService.safUriToRealPath(folder);
  }

  /// Picks a writable destination directory for [system]'s ROMs.
  ///
  /// Prefers a platform folder that already exists on disk — possibly under a
  /// non-canonical alias (e.g. an existing `psx/` for a system whose canonical
  /// name is `ps1`) — so a download joins the user's current library instead of
  /// spawning a redundant folder alongside it. Only when no such folder exists
  /// in any ROM folder does it create the canonical `<romFolder>/<folderName>`.
  ///
  /// Resolves SAF folders to their real path, then confirms the target is
  /// actually writable with a probe file (fails cleanly when the app lacks
  /// All Files Access). Returns null when no folder is writable.
  ///
  /// See [plannedDestDir] for the same choice made without creating anything —
  /// what the pre-flight check uses, since it runs before the user has agreed
  /// to the sync.
  Future<String?> _resolveDestDir(
    SystemModel system,
    List<String> romFolders,
  ) async {
    final aliases = _systemFolderNames(system);

    // First pass: reuse an existing folder for this platform under any alias.
    for (final folder in romFolders) {
      final base = _folderToRealBase(folder);
      if (base == null) continue;
      final existing = await _existingAliasDir(base, aliases);
      if (existing == null) continue;
      final path = await dirIfWritable(existing);
      if (path != null) return path;
    }

    // Second pass: no existing platform folder anywhere — create the canonical
    // one in the first writable ROM folder.
    for (final folder in romFolders) {
      final base = _folderToRealBase(folder);
      if (base == null) continue;
      final path = await dirIfWritable(p.join(base, system.folderName));
      if (path != null) return path;
    }
    return null;
  }

  /// Where [system]'s ROMs *would* be written, resolved without writing
  /// anything there.
  ///
  /// The pre-flight check runs before the user has approved the sync, so it must
  /// not have [_resolveDestDir]'s side effect: that one proves a folder writable
  /// by creating it, which for a declined plan would leave a trail of empty
  /// platform folders through the library — and, worse, folders the next library
  /// scan would pick up. This mirrors its *choice* instead (an existing alias
  /// folder if there is one, else the canonical name under the first writable
  /// ROM folder) while only ever probing folders that already exist.
  ///
  /// It can disagree with [_resolveDestDir] where a ROM folder's base is
  /// writable but its platform subfolder is not, so the two can name different
  /// volumes. That costs an inaccurate free-space figure, never a blocked
  /// download — which is the trade this whole check is built on.
  @visibleForTesting
  Future<String?> plannedDestDir(
    SystemModel system,
    List<String> romFolders,
  ) async {
    final aliases = _systemFolderNames(system);

    for (final folder in romFolders) {
      final base = _folderToRealBase(folder);
      if (base == null) continue;
      final existing = await _existingAliasDir(base, aliases);
      if (existing == null) continue;
      final path = await dirIfWritable(existing);
      if (path != null) return path;
    }

    // Probe the ROM folder itself rather than the platform subfolder: the base
    // already exists (the user configured it), so this asks the same question
    // without creating the child. A writable base is what decides the volume.
    for (final folder in romFolders) {
      final base = _folderToRealBase(folder);
      if (base == null) continue;
      if (await dirIfWritable(base) == null) continue;
      return p.join(base, system.folderName);
    }
    return null;
  }

  /// The pre-flight destination probe for a bulk sync over [romFolders].
  ///
  /// Answers "which volume does this ROM land on, and how much room is left
  /// there", so [RommBulkSync] can check each volume against its own share of
  /// the queue. This replaced reporting the roomiest configured folder, which
  /// was optimistic to the point of useless once ROM folders sit on different
  /// volumes: 200 GB free on an SD card said nothing about the internal storage
  /// the queue was actually filling.
  ///
  /// Both layers of the answer are memoized, because both are expensive and
  /// neither varies per ROM: the destination is a property of the *system*
  /// (keyed on platform id, which [resolveSystem] maps deterministically), and
  /// free space is a property of the folder. A 600-ROM queue therefore costs one
  /// folder resolution and one volume probe per platform, not per ROM.
  @visibleForTesting
  RommDestinationProbe syncDestinationProbe(List<String> romFolders) {
    final byPlatform = <int, RommSyncDestination?>{};
    final byDir = <String, RommSyncDestination?>{};

    return (rom) async {
      if (byPlatform.containsKey(rom.platformId)) {
        return byPlatform[rom.platformId];
      }
      final destination = await _resolveSyncDestination(rom, romFolders, byDir);
      byPlatform[rom.platformId] = destination;
      return destination;
    };
  }

  /// One uncached destination resolution for [syncDestinationProbe].
  ///
  /// Note this deliberately skips [_existingRomDir]: it answers "where is this
  /// exact ROM already", and every ROM that would match it was filtered out of
  /// the queue as already downloaded before the plan was priced.
  Future<RommSyncDestination?> _resolveSyncDestination(
    RommRom rom,
    List<String> romFolders,
    Map<String, RommSyncDestination?> byDir,
  ) async {
    final system = await resolveSystem(rom);
    if (system == null) return null;
    final dir = await plannedDestDir(system, romFolders);
    if (dir == null) return null;
    if (byDir.containsKey(dir)) return byDir[dir];

    final space = await StorageSpaceService.volumeFor(dir);
    final destination = space == null
        ? null
        : RommSyncDestination(volume: space.id, freeBytes: space.freeBytes);
    byDir[dir] = destination;
    return destination;
  }

  /// Path of an existing subdirectory of [base] whose name matches one of
  /// [aliases] (case-insensitively, mirroring how the library scan matches
  /// folders), or null if none exists / [base] can't be listed.
  Future<String?> _existingAliasDir(String base, List<String> aliases) async {
    final wanted = {for (final a in aliases) a.toLowerCase()};
    try {
      await for (final entity in Directory(base).list(followLinks: false)) {
        if (entity is! Directory) continue;
        if (wanted.contains(p.basename(entity.path).toLowerCase())) {
          return entity.path;
        }
      }
    } catch (_) {
      // Base missing or unreadable (e.g. no broad storage permission).
    }
    return null;
  }

  /// Serial number for [dirIfWritable]'s probe file.
  ///
  /// A bulk sync resolves destinations for several ROMs of the same system at
  /// once, so the probe filename MUST be unique per call: with a shared name
  /// the concurrent probes clobber each other — one call deletes the file
  /// another is about to delete, that delete throws, and the folder is reported
  /// unwritable even though it is perfectly fine. That surfaced as ROMs failing
  /// with "no writable folder" on a bulk sync and then succeeding on a retry.
  static int _writeProbeSerial = 0;

  /// Ensures [path] exists and is writable via a probe-file round-trip,
  /// returning it on success or null when the folder can't be written to.
  ///
  /// Safe to call concurrently for the same directory — see [_writeProbeSerial].
  @visibleForTesting
  static Future<String?> dirIfWritable(String path) async {
    final dir = Directory(path);
    final probe = File(
      p.join(dir.path, '.romm_write_test_${_writeProbeSerial++}'),
    );
    try {
      await dir.create(recursive: true);
      await probe.writeAsString('');
      return dir.path;
    } catch (_) {
      return null;
    } finally {
      // Always clean up, including on the failure path where the write landed
      // but something later threw — a stray probe file would otherwise be
      // indexed by the library scan.
      try {
        if (await probe.exists()) await probe.delete();
      } catch (_) {
        // Best-effort: a probe we can't remove is cosmetic, not a failure.
      }
    }
  }

  /// All folder names (primary + aliases) a system's ROMs can live under.
  ///
  /// A system can map to several on-disk folders — Sega CD, for example, is
  /// indexed under both `scd` and `segacd`. The library scan reads every alias,
  /// so download/dedup logic must consider all of them, not just [folderName].
  List<String> _systemFolderNames(SystemModel system) {
    return <String>{
      if (system.folderName.isNotEmpty) system.folderName,
      ...system.folders,
    }.toList();
  }

  /// Lower-cased extensions without their leading dot.
  static Set<String> _normalizeExtensions(Iterable<String> extensions) =>
      extensions
          .map((e) => e.toLowerCase().replaceFirst(RegExp(r'^\.'), ''))
          .toSet();

  static String _extensionOf(String name) =>
      p.extension(name).toLowerCase().replaceFirst('.', '');

  /// Finds a local copy across system aliases, preferring root files and the
  /// predictable bundle folder before searching older arbitrary layouts.
  Future<RommLocalCopy?> _existingRomFile(
    SystemModel system,
    RommRom rom,
    List<String> romFolders,
  ) async {
    // The name rule is shared with the link paths (see RommLocalMatcher) so
    // the "downloaded" badge and a written link can never disagree.
    final candidates = RommLocalMatcher.candidateNames(rom);
    // A bundled multi-disc playlist keeps its own arbitrary basename, which the
    // name heuristics above can't reconstruct. If this ROM was downloaded here
    // before, the map recorded the exact on-disk indexed name (the .m3u) — use
    // it so the game is recognised as downloaded instead of re-fetched. Not
    // while the account is unchecked: the record may be another account's,
    // for another game under this id (NEO-311).
    final recorded = _accountUnchecked
        ? null
        : await RommSaveMapRepository.getIndexedNameForRomId(
            rom.id,
            system.folderName,
          );
    if (recorded != null && !candidates.contains(recorded)) {
      candidates.add(recorded);
    }
    // A root file only counts as the game when the system launches its
    // format. Otherwise a `Game.zip` kept after a failed install showed as
    // downloaded, got linked, and was skipped by bulk sync forever.
    final claimed = _normalizeExtensions(
      await SystemRepository.getExtensionsForSystem(system.id ?? ''),
    );
    bool launchable(String name) => claimed.contains(_extensionOf(name));
    for (final folder in romFolders) {
      final base = _folderToRealBase(folder);
      if (base == null) continue;
      for (final name in _systemFolderNames(system)) {
        final dir = p.join(base, name);
        for (final candidate in candidates) {
          if (!launchable(candidate)) continue;
          final file = File(p.join(dir, candidate));
          if (await file.exists()) {
            return RommLocalCopy(
              system: system,
              directory: dir,
              systemDirectory: dir,
              filename: await _onDiskName(file, candidate),
            );
          }
        }
        // Probe the predictable bundle folder before a recursive search.
        final bundleName = RommArchiveService.gameFolderName(rom.fsName);
        if (isSafeFileName(bundleName)) {
          final bundleDir = p.join(dir, bundleName);
          for (final candidate in candidates) {
            if (!isSafeFileName(candidate)) continue;
            final file = File(p.join(bundleDir, candidate));
            if (await file.exists()) {
              return RommLocalCopy(
                system: system,
                directory: file.parent.path,
                systemDirectory: dir,
                filename: await _onDiskName(file, candidate),
              );
            }
          }
          // A pre-existing multi-file bundle on a non-playlist system (such as
          // Switch `<Game>/<base>.nsp` alongside `dlc/` and `update/`
          // subfolders) has no `.m3u` and its base ROM filename need not match
          // the folder name. Find its base launch file outside add-on folders
          // so the RomM browser recognises and links it without re-downloading.
          if (rom.isMultiFile &&
              !claimed.contains('m3u') &&
              system.folderName != 'scummvm') {
            final bundleCopy = await _findMultiFileBundleCopy(
              bundleDir,
              systemDirectory: dir,
              system: system,
              rom: rom,
              bundleName: bundleName,
              launchable: launchable,
            );
            if (bundleCopy != null) return bundleCopy;
          }
        }
        // ScummVM data lives in an ID-named folder nothing else predicts, so
        // its whole system folder is searched. Any other recorded download
        // can only sit deeper inside its own bundle folder; searching just
        // that keeps a moved or deleted download from costing a walk of the
        // whole system folder on every badge probe.
        if (system.folderName == 'scummvm') {
          final nested = await _findNamedFileRecursively(
            dir,
            candidates.where(launchable).toList(),
          );
          if (nested != null) {
            return RommLocalCopy(
              system: system,
              directory: nested.parent.path,
              systemDirectory: dir,
              filename: p.basename(nested.path),
            );
          }
        } else if (recorded != null && isSafeFileName(bundleName)) {
          final bundleDir = p.join(dir, bundleName);
          final nested = await _findNamedFileRecursively(
            bundleDir,
            candidates.where(launchable).toList(),
            preferOutsideAddOnFolders: true,
          );
          if (nested != null) {
            return RommLocalCopy(
              system: system,
              // The bundle folder, not the nested parent: a re-download
              // installs into the bundle, never into its DLC/ subfolder.
              directory: bundleDir,
              systemDirectory: dir,
              filename: p.basename(nested.path),
              nestedPath: nested.path,
            );
          }
        }
      }
    }
    return null;
  }

  /// Resolves the base launch file inside a pre-existing multi-file bundle
  /// directory [bundleDir] (for example `switch/Mario/game.nsp` alongside
  /// `dlc/` and `update/` subfolders) on non-playlist systems.
  ///
  /// Skips add-on subfolders (`dlc`, `update`, `patch`, `addon`, `mod`) and
  /// files tagged or Title-ID-marked as updates/DLC, so an add-on-only folder
  /// is never mistaken for a downloaded base game. Also refuses folders whose
  /// `.romm_installed` manifest names a different ROM id.
  Future<RommLocalCopy?> _findMultiFileBundleCopy(
    String bundleDir, {
    required String systemDirectory,
    required SystemModel system,
    required RommRom rom,
    required String bundleName,
    required bool Function(String filename) launchable,
  }) async {
    final directory = Directory(bundleDir);
    if (!await directory.exists()) return null;

    final record = await RommArchiveService.readInstallRecord(bundleDir);
    if (record.romId != null && record.romId != rom.id) return null;

    final matches = <(String relativePosix, File file)>[];
    final pending = <(Directory dir, String relPrefix)>[(directory, '')];
    while (pending.isNotEmpty) {
      final (current, relPrefix) = pending.removeLast();
      try {
        await for (final entity in current.list(followLinks: false)) {
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;
          final rel = relPrefix.isEmpty ? name : '$relPrefix/$name';
          if (entity is Directory) {
            if (!isAddOnFolderName(name)) {
              pending.add((entity, rel));
            }
          } else if (entity is File &&
              launchable(name) &&
              !RommArchiveService.isBundleAddOnPath(rel)) {
            matches.add((rel, entity));
          }
        }
      } catch (_) {
        // Missing or unreadable directories are simply not downloaded copies.
      }
    }

    if (matches.isEmpty) return null;
    matches.sort(
      (a, b) =>
          RommArchiveService.compareLaunchCandidates(a.$1, b.$1, bundleName),
    );
    final chosen = matches.first.$2;
    final isNested = !p.equals(chosen.parent.path, bundleDir);
    return RommLocalCopy(
      system: system,
      directory: bundleDir,
      systemDirectory: systemDirectory,
      filename: p.basename(chosen.path),
      nestedPath: isNested ? chosen.path : null,
    );
  }

  /// The first file under [dir] whose basename is one of [names], or null.
  ///
  /// Returns the file rather than a bare bool because the link paths need the
  /// name the filesystem actually holds, not the candidate that matched it.
  /// When [preferOutsideAddOnFolders] is true, matches outside `dlc/`/`update/`
  /// subfolders are always preferred over matches inside them.
  Future<File?> _findNamedFileRecursively(
    String dir,
    List<String> names, {
    bool preferOutsideAddOnFolders = false,
  }) async {
    final wanted = names.map((name) => name.toLowerCase()).toSet();
    final pending = <(Directory dir, bool inAddOn)>[(Directory(dir), false)];
    File? addOnFallback;
    while (pending.isNotEmpty) {
      final (current, inAddOn) = pending.removeLast();
      try {
        await for (final entity in current.list(followLinks: false)) {
          final name = p.basename(entity.path);
          if (entity is File && wanted.contains(name.toLowerCase())) {
            if (!preferOutsideAddOnFolders || !inAddOn) {
              return entity;
            }
            addOnFallback ??= entity;
          }
          // Hidden folders include in-flight `.romm_download_*` staging,
          // whose half-written files are not downloaded copies.
          if (entity is Directory && !name.startsWith('.')) {
            final childInAddOn = inAddOn || isAddOnFolderName(name);
            pending.add((entity, childInAddOn));
          }
        }
      } catch (_) {
        // Missing or unreadable directories are simply not downloaded copies.
      }
    }
    return addOnFallback;
  }

  /// The spelling the filesystem actually holds for [file], which
  /// `exists()` matched under [candidate].
  ///
  /// On a case-folding filesystem (macOS, Windows) `Game.sfc` hits a file
  /// stored as `game.sfc`, and the library scan indexed the stored spelling.
  /// The mapping row has to carry that spelling or `getRommRomId`'s exact
  /// lookup misses it and the link is dead on arrival. Resolving the path
  /// canonicalises case on those platforms; on a case-sensitive one the two
  /// are already equal. The resolved name is only trusted when it *is* the
  /// candidate modulo case — a symlink resolves to its target's name, and the
  /// scan indexes the link, not the target.
  static Future<String> _onDiskName(File file, String candidate) async {
    try {
      final real = p.basename(await file.resolveSymbolicLinks());
      if (RommLocalMatcher.normalizeName(real) ==
          RommLocalMatcher.normalizeName(candidate)) {
        return real;
      }
    } on FileSystemException catch (e) {
      // The file exists but can't be canonicalised (permissions, a racing
      // delete): the candidate spelling is still the best answer available,
      // so fall through to it rather than lose the match.
      _log.w('RomM: could not resolve on-disk name for ${file.path}: $e');
    }
    return candidate;
  }

  /// [findLocalCopy] for a press that links or downloads [rom], read under
  /// [epoch] (see [idEpoch]): looked for once the account is checked, since
  /// the copy is found partly through the links, which may be another
  /// account's until then (NEO-311). `checked` is false, and nothing is
  /// looked for, when the account could not be checked or the check found
  /// the server changed since [rom] was read: the press can't go ahead.
  Future<({bool checked, RommLocalCopy? copy})> findLocalCopyOnceChecked(
    RommRom rom,
    List<String> romFolders, {
    required int epoch,
  }) async {
    if (!await ensureAccountChecked() || epoch != _idEpoch) {
      return (checked: false, copy: null);
    }
    return (checked: true, copy: await findLocalCopy(rom, romFolders));
  }

  /// The already-downloaded copy of [rom] in a configured ROM folder, or null
  /// when there is none (or its platform resolves to no local system).
  ///
  /// The same probe as [isDownloaded] — this is what the link paths for
  /// pre-existing ROMs act on, and the whole point of sharing it is that a
  /// ROM the browse grid badges as downloaded is exactly a ROM that links.
  Future<RommLocalCopy?> findLocalCopy(
    RommRom rom,
    List<String> romFolders,
  ) async {
    // A copy the badge probe already found is reused rather than re-derived:
    // bulk sync asks [isDownloadedCached] and then this for every on-disk ROM,
    // and the second look must not repeat `_existingRomFile`'s folder walk.
    //
    // It is still confirmed to exist. The cache is filled while tiles render
    // and nothing invalidates it when a file goes away — a game deleted in
    // NeoStation between the tile appearing and A being pressed used to link a
    // file that was no longer there, writing a permanent `auto` row and
    // reporting "linked" instead of downloading. One `stat` of a known path is
    // a small price next to a wrong row that nothing repairs.
    final cached = _localCopyByRomId[rom.id];
    if (cached != null) {
      if (await File(cached.path).exists()) {
        return cached;
      }
      _localCopyByRomId.remove(rom.id);
      _downloadedByRomId.remove(rom.id);
    }
    final system = await resolveSystem(rom);
    if (system == null) return null;
    final copy = await _existingCopyOf(system, rom, romFolders);
    if (copy != null) _localCopyByRomId[rom.id] = copy;
    return copy;
  }

  /// [_existingRomFile] in [system], then, for a board RomM 5.5 folded into
  /// its Arcade platform, in the Arcade system too: before NeoStation resolved
  /// such a board to its own system, its games were downloaded into Arcade's
  /// folder. Finding them there keeps them counted as downloaded, so they are
  /// neither fetched again nor linked twice.
  Future<RommLocalCopy?> _existingCopyOf(
    SystemModel system,
    RommRom rom,
    List<String> romFolders,
  ) async {
    final copy = await _existingRomFile(system, rom, romFolders);
    if (copy != null || rom.platformSlug != _arcadeSlug) return copy;
    final board = _foldedBoard(_platformFor(rom)?.fsSlug ?? rom.platformFsSlug);
    if (board.isEmpty) return null;
    final arcade = await SystemRepository.getSystemByFolderName(_arcadeSlug);
    if (arcade == null || arcade.folderName == system.folderName) return null;
    return _existingRomFile(arcade, rom, romFolders);
  }

  /// Writes the `app_romm_rom_map` row linking [copy] to [rom], unless one
  /// already exists for that file — which is left alone, whatever it points
  /// at. Reports the three outcomes apart: a row written, an existing row
  /// kept, and a write that failed (which is *not* a link and must not be
  /// counted as one).
  ///
  /// The row is keyed the way the download path keys its own: the on-disk
  /// filename the scan indexes as `user_roms.filename`, within the system's
  /// canonical folder. That is the shape `RommSaveMapRepository.getRommRomId`
  /// resolves from a `GameModel` (exact, then extension-stripped), so save
  /// sync, playtime and the cloud badge all find the link.
  ///
  /// [epoch] is the [idEpoch] [rom] was read under, when that was before this
  /// call: nothing is written once the server has changed since (NEO-311).
  Future<RommMappingWriteResult> linkLocalCopy(
    RommRom rom,
    RommLocalCopy copy, {
    int? epoch,
  }) async {
    // Written for this account and this connection, not the last one's
    // (NEO-311).
    if (!await mayWriteLinksFrom(epoch ?? _idEpoch)) {
      return RommMappingWriteResult.failed;
    }
    final result = await RommSaveMapRepository.putMappingIfAbsent(
      romname: copy.filename,
      systemFolder: copy.system.folderName,
      rommRomId: rom.id,
      fsName: rom.fsName,
    );
    switch (result) {
      case RommMappingWriteResult.written:
        _log.i(
          'RomM: linked ${copy.system.folderName}/${copy.filename} '
          'to rom ${rom.id}',
        );
      case RommMappingWriteResult.kept:
        break;
      case RommMappingWriteResult.failed:
        _log.e(
          'RomM: linking ${copy.system.folderName}/${copy.filename} '
          'to rom ${rom.id} failed; it stays unlinked',
        );
    }
    return result;
  }

  /// Imports RomM's metadata and artwork for a linked [copy] of [rom], but
  /// only when the local game has no metadata row at all.
  ///
  /// The browser path's counterpart to the import a download performs. Gated
  /// on "no row" rather than "not fully scraped" so a game the user scraped,
  /// edited, or imported from ES-DE is never replaced — the same fill-gaps
  /// posture as the ES-DE importer, and [ScraperRepository.saveGameMetadata]
  /// is a whole-row replace. Returns true when an import ran. Arms the
  /// debounced settle on success so the library picks up the new art without
  /// a manual rescan, exactly as a download does.
  Future<bool> importMetadataIfMissing(
    RommRom rom,
    RommLocalCopy copy,
    FileProvider fileProvider,
  ) async {
    final sysId = copy.system.id ?? '';
    if (sysId.isEmpty) return false;
    final existing = await ScraperRepository.getGameMetadata(
      sysId,
      copy.filename,
    );
    // Two halves, two gates. Metadata is a row that either exists or does not;
    // artwork is files on disk, and importing it overwrites what is there and
    // deletes the other extensions of the same asset. A game scraped by
    // ScreenScraper but carrying no metadata row — an ES-DE import, a hand
    // edit — used to lose its art to an A press because the single gate read
    // "no row" and ran both.
    final hasArt = await hasLocalArt(copy.system, copy.filename, fileProvider);
    if (existing != null && hasArt) return false;
    await _importMetadata(
      rom,
      copy.system,
      fileProvider,
      copy.filename,
      importMetadata: existing == null,
      importMedia: !hasArt,
    );
    _downloadedSystems[copy.system.folderName] = copy.system;
    _scheduleSettle();
    return true;
  }

  /// Rescrape from RomM: puts the info and art RomM has for [game] — a game
  /// already on the device and linked to a RomM entry — in place of the
  /// game's own, and leaves everything RomM lacks as it was. Linking alone
  /// imports nothing, by design, so without a ScreenScraper account this is
  /// the only way a game found on disk gets RomM's data.
  ///
  /// Unlike a download's import it never blanks a column (only the ones RomM
  /// has are updated, and the row's scrape state is kept) and never puts a
  /// stand-in in place of art (no cover as the fanart, no marquee as the
  /// wheel): each kind of art is replaced only by RomM's own of that kind. An
  /// entry RomM never identified, carrying no info and no art, changes
  /// nothing and is a failure.
  ///
  /// [system] is the game's own system (not a virtual "All"/collection one).
  Future<RommRescrapeOutcome> rescrapeFromRomm(
    GameModel game,
    SystemModel system,
    FileProvider fileProvider,
  ) async {
    if (!isConnected) return RommRescrapeOutcome.notConnected;
    // The link may be another account's, naming another game (NEO-311).
    if (!await ensureAccountChecked()) return RommRescrapeOutcome.notConnected;
    final mapping = await RommSaveMapRepository.getMapping(
      game.romname,
      system.folderName,
    );
    if (mapping == null) return RommRescrapeOutcome.notLinked;

    final systemId = system.id;
    final romPath = game.romPath;
    if (systemId == null || romPath == null || romPath.isEmpty) {
      return RommRescrapeOutcome.failed;
    }
    // Keyed as the library joins it, by the ROM path, whatever form of the
    // name the caller holds.
    final indexedName = await GameRepository.indexedFilename(systemId, romPath);
    if (indexedName == null) {
      _log.w('RomM rescrape: no library row for ${oneLine(romPath)}');
      return RommRescrapeOutcome.failed;
    }

    try {
      final rom = await service.getRom(mapping.rommRomId);
      final detail = await service.getRomDetail(rom.id);
      if (detail == null) return RommRescrapeOutcome.failed;
      // An entry RomM never matched to a metadata provider has a name made
      // from its file and default values: nothing worth putting in place of
      // the game's own.
      if (!_rommIdentified(detail)) {
        _log.i(
          'RomM rescrape: entry ${rom.id} is not identified; '
          '${oneLine(indexedName)} left as it was',
        );
        return RommRescrapeOutcome.failed;
      }

      var wrote = false;
      final info = _rommInfoFields(detail);
      if (info.isNotEmpty) {
        final updated = await ScraperRepository.updateGameMetadata(
          systemId,
          indexedName,
          {
            'real_name': rom.name,
            ...info,
            // No longer ES-DE's row: resetting an ES-DE import deletes
            // those, which would take RomM's info with it.
            'esde_imported': 0,
          },
        );
        if (!updated) return RommRescrapeOutcome.failed;
        wrote = true;
      }

      final ss =
          (detail['ss_metadata'] as Map?)?.cast<String, dynamic>() ?? const {};
      final screenshots =
          (detail['merged_screenshots'] as List?)
              ?.whereType<String>()
              .toList() ??
          const <String>[];
      final videoPath =
          _rommResourcePath(ss['video_path']) ??
          _rommResourcePath(detail['path_video']);
      final art = <(String, List<String?>)>[
        (
          'box2d',
          [
            RommRom.box2dPathFrom(detail),
            detail['path_cover_large']?.toString(),
            detail['path_cover_small']?.toString(),
            service.coverUrl(rom),
          ],
        ),
        ('fanarts', [_rommResourcePath(ss['fanart_path'])]),
        ('wheels', [_rommResourcePath(ss['logo_path'])]),
        ('screenshots', [if (screenshots.isNotEmpty) screenshots.first]),
      ];
      for (final (folder, sources) in art) {
        if (await _saveRommMedia(
          sources,
          folder,
          system,
          indexedName,
          fileProvider,
        )) {
          wrote = true;
          // The grid lays a card out by the box art's stored proportions:
          // cleared, it measures the new cover.
          if (folder == 'box2d') {
            await GameRepository.updateBox2dAspectRatio(
              systemId,
              indexedName,
              '',
            );
          }
        }
      }
      if (videoPath != null &&
          await _saveRommMedia(
            [videoPath],
            'videos',
            system,
            indexedName,
            fileProvider,
            forcedExt: videoPath.toLowerCase().contains('.webm')
                ? 'webm'
                : 'mp4',
            siblingExts: const ['mp4', 'webm'],
            accept: _looksLikeVideo,
          )) {
        wrote = true;
      }

      if (!wrote) {
        _log.i(
          'RomM rescrape: entry ${rom.id} has no info or art for '
          '${oneLine(indexedName)}',
        );
        return RommRescrapeOutcome.failed;
      }
      _log.i(
        'RomM rescrape: ${system.folderName}/${oneLine(indexedName)} '
        'from ${rom.id}',
      );
      return RommRescrapeOutcome.done;
    } catch (e) {
      _log.w('RomM rescrape: entry ${mapping.rommRomId} failed: $e');
      return RommRescrapeOutcome.failed;
    } finally {
      // As after a download: a token refreshed on the way is kept.
      await _persistRefreshedTokens();
    }
  }

  /// True when a file named after [rom] already exists in a configured folder.
  Future<bool> isDownloaded(RommRom rom, List<String> romFolders) async {
    final system = await resolveSystem(rom);
    if (system == null) return false;
    return await _existingCopyOf(system, rom, romFolders) != null;
  }

  /// Memoized [isDownloaded] for the browse grid (see [_downloadedByRomId]).
  ///
  /// Returns the cached result when known, otherwise computes it once and caches
  /// it. Use this from tile widgets so recycling a tile back into view doesn't
  /// re-run the sqlite3 read + filesystem stats — the storm behind the "list
  /// can't keep up" jank on large platforms.
  ///
  /// Probes through [findLocalCopy], so a hit also memoises the copy itself
  /// and the link that follows it costs no second look at the disk.
  Future<bool> isDownloadedCached(RommRom rom, List<String> romFolders) async {
    final cached = _downloadedByRomId[rom.id];
    if (cached != null) return cached;
    final result = await findLocalCopy(rom, romFolders) != null;
    _downloadedByRomId[rom.id] = result;
    return result;
  }

  /// Best-effort "is this on disk", for chrome that can't await: the memoized
  /// answer once a tile has probed for it, false until then.
  ///
  /// Never probes itself — the whole point of [_downloadedByRomId] is that the
  /// probe is too expensive to run from a synchronous build.
  bool downloadedStateFor(int romId) => _downloadedByRomId[romId] ?? false;

  /// Drops the session's cached picture of what is already downloaded, so the
  /// next look re-reads the disk.
  ///
  /// Both [_downloadedByRomId] and a finished [_downloads] entry outlive the
  /// file they describe. [forgetLocalDownload] covers a deletion made in this
  /// app, but a ROM can also vanish underneath us — deleted from a file
  /// manager, from a second device sharing the library, or on a card that came
  /// back without it — and nothing tells us. Called when the browse screen
  /// mounts: the cheapest point that still precedes every tile's own check,
  /// and it costs one disk probe per visible tile, which the first visit pays
  /// anyway.
  ///
  /// In-flight transfers keep their trackers (live progress UI hangs off
  /// them), and a running bulk sync is left entirely alone — it walks a queue
  /// whose tiles read exactly these finished entries.
  void invalidateDownloadedCache() {
    if (bulkSync.isRunning) return;
    if (_downloadedByRomId.isEmpty &&
        _localCopyByRomId.isEmpty &&
        _downloads.isEmpty) {
      return;
    }
    _downloadedByRomId.clear();
    _localCopyByRomId.clear();
    _downloads.removeWhere(
      (_, d) => d.status != RommDownloadStatus.downloading,
    );
    _notifyDownloadState();
  }

  /// Forgets everything marking a local game as downloaded, after it was
  /// deleted from the library. No-op for games that didn't come from RomM.
  ///
  /// Three things latch "already downloaded" and none of them watch the
  /// filesystem: the save-sync mapping (which also feeds `_existingRomDir`'s
  /// multi-disc name recovery), the [_downloadedByRomId] memo, and a completed
  /// [_downloads] entry — which the browse screen takes as proof on its own,
  /// without consulting the disk. Left behind, a game deleted after being
  /// downloaded keeps its downloaded badge and refuses to download again.
  Future<void> forgetLocalDownload({
    required String romname,
    required String systemFolder,
  }) async {
    final romId = await RommSaveMapRepository.removeMapping(
      romname,
      systemFolder,
    );
    // A local file the browse grid spotted but never linked has no mapping
    // row, so `removeMapping` answers null and there is no rom id to key the
    // caches by. Returning here left `_localCopyByRomId` pointing at the
    // deleted file, which [findLocalCopy] would then hand to the link path.
    // Drop any entry for this file by value instead.
    if (romId == null) {
      _localCopyByRomId.removeWhere(
        (id, copy) =>
            copy.system.folderName == systemFolder &&
            copy.romname.toLowerCase() == romname.toLowerCase(),
      );
      _notifyDownloadState();
      return;
    }
    _downloadedByRomId.remove(romId);
    _localCopyByRomId.remove(romId);
    // A transfer still running owns its own entry: dropping it here would
    // strand the progress UI and the completion handler that follows it.
    final download = _downloads[romId];
    if (download != null && download.status == RommDownloadStatus.downloading) {
      notifyListeners();
      return;
    }
    _downloads.remove(romId);
    _notifyDownloadState();
  }

  // ── Download ────────────────────────────────────────────────────────────────

  /// Downloads [rom] into a configured ROM folder. On success the resolved
  /// system is recorded in [downloadedSystems] and a debounced rescan is armed
  /// (see [_scheduleSettle]) so freshly downloaded ROMs are indexed and their
  /// system lists refreshed progressively — even if the user backs out of the
  /// browse screen mid-batch, since this provider outlives that screen.
  ///
  /// Updates [downloadFor] progress as it goes. Returns the final
  /// [RommDownload]; inspect its `status`/`error` for the outcome.
  ///
  /// [epoch] is the [idEpoch] [rom] was read under, when that was before
  /// this call (a game on screen, a bulk sync's list): a download whose id
  /// was read before the server changed under the connection does not start.
  Future<RommDownload> downloadRom(
    RommRom rom, {
    required List<String> romFolders,
    FileProvider? fileProvider,
    int? epoch,
  }) {
    // The download folder is per ROM, so one ROM downloads once at a time. A
    // second press shares the running download's future, so it resolves with
    // the real outcome instead of a tracker that still says "downloading"
    // (which Search showed as failed and bulk sync counted as a failure).
    final running = _inFlightDownloads[rom.id];
    if (running != null) return running;
    final tracker = RommDownload(romId: rom.id);
    _downloads[rom.id] = tracker;
    _notifyDownloadState();
    final future =
        _downloadRom(
          rom,
          tracker,
          epoch: epoch ?? _idEpoch,
          romFolders: romFolders,
          fileProvider: fileProvider,
        ).catchError((Object e, StackTrace st) {
          // Anything that escaped the steps below must still end the
          // download, or the tracker stays "downloading" until the app
          // restarts. A file-system error there is the ROM folder (unwritable,
          // or "All files access" revoked); anything else is a bug, reported
          // as a failed install rather than blamed on the folder.
          _log.e(
            'RomM: download of rom ${rom.id} (${oneLine(rom.fsName)}) failed',
            error: e,
            stackTrace: st,
          );
          tracker
            ..status = RommDownloadStatus.failed
            ..error = e is FileSystemException
                ? RommDownloadError.noWritableFolder
                : RommDownloadError.extraction
            ..errorDetail = oneLine('$e');
          _notifyDownloadState();
          return tracker;
        });
    _inFlightDownloads[rom.id] = future;
    return future.whenComplete(() => _inFlightDownloads.remove(rom.id));
  }

  /// The download each ROM id has running, shared by repeat presses.
  final Map<int, Future<RommDownload>> _inFlightDownloads = {};

  /// [epoch] is the [idEpoch] [rom] was read under: when it has changed by
  /// the time the file lands, the id may name another game, so the file is
  /// kept and indexed but nothing is linked or cached under the id.
  ///
  /// Not started until the account is checked (the copy it replaces is found
  /// partly through the links, which may be another account's until then),
  /// nor when [epoch] is no longer current by then.
  Future<RommDownload> _downloadRom(
    RommRom rom,
    RommDownload tracker, {
    required int epoch,
    required List<String> romFolders,
    FileProvider? fileProvider,
  }) async {
    final logName = oneLine(rom.fsName);
    final checked = await ensureAccountChecked();
    if (!checked || epoch != _idEpoch) {
      _log.w(
        'RomM: download of rom ${rom.id} ($logName) not started: '
        '${checked ? 'its id was read before the server changed' : 'the '
                  'server has not said which account this is'}',
      );
      tracker
        ..status = RommDownloadStatus.failed
        ..error = RommDownloadError.network
        ..errorDetail = 'account not checked';
      _notifyDownloadState();
      return tracker;
    }

    final system = await resolveSystem(rom);
    if (system == null) {
      _log.w(
        'RomM: cannot download rom ${rom.id} ($logName): no system for '
        'platform "${oneLine(rom.platformSlug)}"',
      );
      tracker
        ..status = RommDownloadStatus.failed
        ..error = RommDownloadError.noSystemMatch;
      _notifyDownloadState();
      return tracker;
    }

    // Reuse the folder an existing copy already lives in (possibly a different
    // alias, e.g. segacd vs scd) so a re-download overwrites in place rather
    // than creating a duplicate the scan would index twice.
    final existing = await _existingRomFile(system, rom, romFolders);
    final existingDir = system.folderName == 'scummvm'
        ? existing?.systemDirectory ?? existing?.directory
        : existing?.directory;
    final destDir = existingDir ?? await _resolveDestDir(system, romFolders);
    if (destDir == null) {
      _log.w(
        'RomM: cannot download rom ${rom.id} ($logName): no writable ROM '
        'folder for ${system.folderName}',
      );
      tracker
        ..status = RommDownloadStatus.failed
        ..error = RommDownloadError.noWritableFolder;
      _notifyDownloadState();
      return tracker;
    }

    // Multi-file (multi-disc) ROMs are served by RomM as a single zip archive
    // whose logical fsName may or may not already carry a .zip extension. We
    // stream it to a .zip first, then prepare it for the system below:
    // playlist-based multi-disc games are unpacked, while other systems keep
    // the archive only when ZIP is a supported launch format.
    final isArchive = rom.isMultiFile;
    // fsName comes from the server and names the file we create — and, below,
    // the file we replace if it already exists. It must be a plain file name:
    // a path would let the server write or overwrite anywhere the app can.
    if (!isSafeFileName(rom.fsName)) {
      _log.w('RomM: refusing to download ${rom.id}: unsafe file name');
      tracker
        ..status = RommDownloadStatus.failed
        ..error = RommDownloadError.network
        ..errorDetail = 'Unsafe file name from server';
      _notifyDownloadState();
      return tracker;
    }
    // Only append .zip when fsName doesn't already end in it (avoid foo.zip.zip).
    final appendZipExt =
        isArchive && !rom.fsName.toLowerCase().endsWith('.zip');
    final extensions = await SystemRepository.getExtensionsForSystem(
      system.id ?? '',
    );
    final scummVm = system.folderName == 'scummvm';
    final rootCopy =
        existing != null &&
        p.equals(
          existing.directory,
          existing.systemDirectory ?? existing.directory,
        );
    // Install into the existing copy's folder only when it is a game folder
    // (a bundle) or the root playlist of an older multi-disc layout; anything
    // else at the root would spread a bundle loose into the system folder.
    final reuseExistingDirectory =
        existing != null &&
        !scummVm &&
        (!rootCopy || p.extension(existing.filename).toLowerCase() == '.m3u');
    // A root file no system extension claims can be an unextracted download
    // left by older builds (an extensionless `switch/Game Name`). It would
    // block the `switch/Game Name/` folder, so it is replaced rather than
    // reused. Only the file the save map records for this ROM qualifies: a
    // name match alone could be the user's own file, such as a `Game.srm`.
    // The account is checked (above), so the record is this account's.
    final recordedName = await RommSaveMapRepository.getIndexedNameForRomId(
      rom.id,
      system.folderName,
    );
    final staleCandidate =
        !scummVm &&
            recordedName != null &&
            isSafeFileName(recordedName) &&
            !_normalizeExtensions(extensions)
                .contains(_extensionOf(recordedName))
        ? p.join(destDir, recordedName)
        : null;
    final staleRaw =
        staleCandidate != null &&
            await FileSystemEntity.type(staleCandidate, followLinks: false) ==
                FileSystemEntityType.file
        ? staleCandidate
        : null;
    // What this download may replace: the copy found for this ROM (and the
    // discs its playlist lists) and, for a game kept in its own folder, that
    // folder. Anything else a server-chosen name collides with is another
    // game's, and the install refuses it.
    final replaceRoot = existing != null && !rootCopy
        ? existing.directory
        : null;
    final replaceable = <String>{
      if (existing != null) existing.path,
      // The root file an earlier download of this ROM recorded, even in a
      // format the badge probe no longer counts as the game.
      if (recordedName != null && isSafeFileName(recordedName))
        p.join(destDir, recordedName),
      if (existing != null &&
          p.extension(existing.filename).toLowerCase() == '.m3u')
        ...await _playlistEntries(
          existing.path,
          _normalizeExtensions(extensions),
        ),
    };
    // Downloads never overwrite library files before extraction is verified.
    // The folder is named per ROM so a retry after a crash replaces the
    // leftovers instead of leaving another multi-GB folder behind.
    final downloadDir = Directory(p.join(destDir, '.romm_download_${rom.id}'));
    await _sweepDownloadDirs(destDir, rom.id);
    await downloadDir.create(recursive: true);
    var destPath = p.join(
      downloadDir.path,
      appendZipExt ? '${rom.fsName}.zip' : rom.fsName,
    );
    var indexedName = p.basename(destPath);
    String? staleBackup;
    try {
      try {
        await _service.downloadRom(
          rom,
          destFilePath: destPath,
          onProgress: (received, total) {
            tracker
              ..received = received
              ..total = total;
            // Progress, not state: this fires per network chunk, so it publishes
            // only when the rendered percentage moves.
            _notifyDownloadProgress(tracker);
          },
          shouldCancel: () => tracker.cancelRequested,
        );
        // The download landed; a token the server refreshed on the way is
        // worth keeping whatever happens next. Never fails the download: a
        // failed save is logged by the repository and retried on the next call.
        await _persistRefreshedTokens();
        destPath = await RommArchiveService.ensureArchiveExtension(
          destPath,
          extensions: extensions,
          isMultiFile: isArchive,
        );
      } on RommCancelledException {
        // User-cancelled: a distinct type (not a message-string match) keeps this
        // from being reported as a network failure if the message ever changes.
        _log.i('RomM: download of rom ${rom.id} ($logName) cancelled');
        tracker.status = RommDownloadStatus.cancelled;
        _notifyDownloadState();
        return tracker;
      } on RommException catch (e) {
        // The card only says the download failed; this line is where the
        // reason (and what the server answered) can be found.
        final answer = e.serverResponse;
        _log.w(
          'RomM: download of rom ${rom.id} ($logName) failed: ${e.message}'
          '${answer == null || answer.isEmpty ? '' : ' — server answered $answer'}',
        );
        tracker
          ..status = RommDownloadStatus.failed
          ..error = RommDownloadError.network
          ..errorDetail = e.message;
        _notifyDownloadState();
        return tracker;
      } catch (e) {
        _log.e('RomM: download of rom ${rom.id} ($logName) failed', error: e);
        tracker
          ..status = RommDownloadStatus.failed
          ..error = RommDownloadError.network
          ..errorDetail = '$e';
        _notifyDownloadState();
        return tracker;
      }

      // The name the library scan will index for this download. For a single-file
      // ROM that's the fsName as-downloaded; for an unpacked multi-disc archive it
      // becomes the playlist (.m3u) we write below. Save-sync and metadata both
      // key on this, so it must match what the scan records as GameModel.romname.
      indexedName = p.basename(destPath);
      final archiveExtension = p.extension(destPath).toLowerCase();
      if (scummVm || {'.zip', '.7z', '.rar'}.contains(archiveExtension)) {
        if (staleRaw != null) {
          // Moved aside, not deleted, so a failed install can put it back.
          staleBackup = p.join(downloadDir.path, '.stale');
          await File(staleRaw).rename(staleBackup);
        }
        final extractedName = await RommArchiveService.prepareGameDownload(
          destPath,
          destDir,
          rom.fsName,
          extensions,
          reuseExistingDirectory: reuseExistingDirectory,
          playlistName: existing?.filename,
          isMultiFile: isArchive,
          scummVm: scummVm,
          replaceRoot: replaceRoot,
          replaceable: replaceable,
          romId: rom.id,
        );
        if (extractedName == null) {
          _log.w(
            'RomM: download of rom ${rom.id} ($logName) failed: could not '
            'extract a playable ROM from the archive',
          );
          await _keepFailedDownload(destPath, destDir, staleRaw, staleBackup);
          tracker
            ..status = RommDownloadStatus.failed
            ..error = RommDownloadError.extraction
            ..errorDetail =
                'Could not extract a playable ROM from the download';
          _notifyDownloadState();
          return tracker;
        }
        indexedName = extractedName;
      } else {
        final target = p.join(destDir, indexedName);
        if (await File(target).exists() &&
            !replaceable.any((path) => p.equals(path, target))) {
          throw const RommArchiveRefusedException(
            RommArchiveRefusal.conflict,
            "it would replace a file that isn't this game's",
          );
        }
        await File(destPath).rename(target);
      }
    } on RommArchiveRefusedException catch (e) {
      // Not installed for a reason the user can fix (space, a file in the
      // way) or that isn't supported. The download is kept either way, so a
      // retry after freeing space doesn't download it again.
      _log.w('RomM: did not install rom ${rom.id} ($logName): ${e.message}');
      await _keepFailedDownload(destPath, destDir, staleRaw, staleBackup);
      tracker
        ..status = RommDownloadStatus.failed
        ..error = e.reason == RommArchiveRefusal.notEnoughSpace
            ? RommDownloadError.notEnoughSpace
            : RommDownloadError.extraction
        ..errorDetail = 'Not installed: ${e.message}';
      _notifyDownloadState();
      return tracker;
    } catch (e) {
      _log.e('RomM: installing rom ${rom.id} ($logName) failed', error: e);
      await _keepFailedDownload(destPath, destDir, staleRaw, staleBackup);
      tracker
        ..status = RommDownloadStatus.failed
        ..error = RommDownloadError.extraction
        ..errorDetail = '$e';
      _notifyDownloadState();
      return tracker;
    } finally {
      try {
        await downloadDir.delete(recursive: true);
      } catch (e) {
        // A locked file (Windows AV) must not leave the tracker downloading;
        // the next download's sweep retries the cleanup.
        _log.w('RomM: could not remove ${oneLine(downloadDir.path)}: $e');
      }
    }

    // Best-effort metadata + cover import from RomM (never fails the download).
    if (fileProvider != null) {
      await _importMetadata(rom, system, fileProvider, indexedName);
    }

    tracker.status = RommDownloadStatus.completed;
    _downloadedSystems[system.folderName] = system;
    _completedPendingIndex[rom.id] = _CompletedRommDownload(
      rom: rom,
      system: system,
      indexedName: indexedName,
      tracker: tracker,
    );
    // Written for this account and this connection, not the last one's
    // (NEO-311).
    if (!await mayWriteLinksFrom(epoch)) {
      if (epoch != _idEpoch) {
        _log.w(
          'RomM: rom ${rom.id} ($logName) finished after its connection or '
          'account changed; ${system.folderName}/$indexedName was not linked',
        );
      } else {
        _downloadedByRomId[rom.id] = true;
        // As a failed write below: unlinked until Link library (Tools) or
        // another download writes the row.
        _log.e(
          'RomM: ${system.folderName}/$indexedName was downloaded but its '
          'link to rom ${rom.id} could not be written: the account is not '
          'checked yet',
        );
      }
      _notifyDownloadState();
      _scheduleSettle();
      return tracker;
    }
    // The ROM now exists on disk — keep the browse-grid badge cache in sync so a
    // tile recycling back into view reflects it without re-probing the disk.
    _downloadedByRomId[rom.id] = true;
    // Record the rom_id ↔ local game mapping so save sync can target this ROM.
    // [indexedName] is the on-disk filename the library scan indexes as
    // GameModel.romname (the .m3u for unpacked multi-disc ROMs), so the key
    // matches at sync time. Tagged as a download so a later manual pick can
    // replace it; a row the user already picked by hand is kept as-is and the
    // download still completes (the repository refuses the replace).
    // `romm_fs_name` is the *server's* name for the entry, as every other
    // writer records it — the Manage tab renders it as the RomM entry a game
    // is linked to, so writing the local filename there named the wrong side.
    final linked = await RommSaveMapRepository.putMapping(
      romname: indexedName,
      systemFolder: system.folderName,
      rommRomId: rom.id,
      source: RommLinkSource.download,
      fsName: rom.fsName,
    );
    switch (linked) {
      case RommMappingWriteResult.written:
        // A re-download can land under another name (a playlist where the
        // raw archive used to be). Older download rows for this ROM would
        // otherwise still name the old file for the badge and save sync.
        await RommSaveMapRepository.removeOtherDownloadRows(
          rom.id,
          system.folderName,
          keep: indexedName,
        );
      case RommMappingWriteResult.kept:
        _log.i(
          'RomM: ${system.folderName}/$indexedName keeps its manual link; '
          'downloaded rom ${rom.id} was not re-linked',
        );
      case RommMappingWriteResult.failed:
        // Not a refusal: the row is missing, so save sync, playtime and the
        // cloud badge have nothing to key on for a ROM that did land on disk.
        // The connect-time link pass is what picks it up again.
        _log.e(
          'RomM: ${system.folderName}/$indexedName was downloaded but its '
          'link to rom ${rom.id} could not be written',
        );
    }
    _notifyDownloadState();
    // Arm the debounced rescan so this ROM (and any others finishing around the
    // same time) get indexed + their lists refreshed shortly, without waiting
    // for the whole batch or the browse screen to close.
    _scheduleSettle();
    return tracker;
  }

  // ── Bulk sync ───────────────────────────────────────────────────────────────

  /// Downloads every ROM in a platform or collection that isn't already on
  /// disk, at most [RommBulkSync.defaultConcurrency] at a time.
  ///
  /// Defaults to whichever source is open in the browser; pass [platform] or
  /// [collection] to sync one straight from the list without drilling into it.
  /// The active [searchTerm] is applied, so syncing while a search is showing
  /// fetches what the user can see rather than the unfiltered platform.
  ///
  /// Paging here is deliberately separate from the browse list's ([roms],
  /// [loadMoreRoms]): the sync needs the whole result set, but pulling
  /// thousands of ROMs into the grid the user is looking at would cost a tile
  /// per ROM for no benefit.
  ///
  /// [confirm] is asked to approve the queue once the enumeration has priced
  /// it (count, bytes, free space) — see [RommBulkSync.run]. It is optional
  /// only so tests and non-interactive callers can skip it; the UI always
  /// passes one.
  ///
  /// ROMs the enumeration finds already on disk are matched to their RomM
  /// entry rather than queued, and the rows are written once [confirm] has
  /// approved the plan — never during the enumeration, which runs before the
  /// user has agreed to anything. [onLinked] is told the extension-stripped
  /// name of each game that gained a link, so the caller can refresh its sync
  /// state.
  ///
  /// Progress and cancellation live on [bulkSync]. Returns when the queue is
  /// drained; no-op while another sync is running.
  Future<void> syncSource({
    RommPlatform? platform,
    RommCollection? collection,
    required List<String> romFolders,
    FileProvider? fileProvider,
    RommBulkSyncConfirm? confirm,
    void Function(String romname)? onLinked,
  }) async {
    // An explicit argument wins outright: a sync started from the list must not
    // inherit the other kind of source from whatever the browser has open.
    final RommPlatform? target;
    final RommCollection? source;
    if (platform != null) {
      target = platform;
      source = null;
    } else if (collection != null) {
      target = null;
      source = collection;
    } else {
      target = _currentPlatform;
      source = _currentCollection;
    }
    if (target == null && source == null) return;

    // Read once, on the first ROM that needs it, and reused for the whole
    // enumeration: the alternative is a query per already-downloaded ROM.
    RommRomIdIndex? mapIndex;
    // Where the enumeration's ids come from (see [idEpoch]).
    final epoch = _idEpoch;

    await bulkSync.run(
      sourceLabel: target?.name ?? source?.name ?? '',
      fetchPage: ({required int limit, required int offset}) =>
          _service.getRomsPage(
            platformIds: target == null ? const [] : [target.id],
            collectionId: (source != null && !source.isVirtual)
                ? int.tryParse(source.id)
                : null,
            virtualCollectionId: (source != null && source.isVirtual)
                ? source.id
                : null,
            search: _searchTerm,
            limit: limit,
            offset: offset,
          ),
      isDownloaded: (rom) => isDownloadedCached(rom, romFolders),
      // A ROM already on disk is matched instead of fetched — matched only:
      // the row is written after the confirmation, by the writer below.
      // Whether it is already linked is answered from one read of the mapping
      // table rather than a query per ROM, since a sync can touch thousands.
      resolveLink: (rom) async {
        final copy = await findLocalCopy(rom, romFolders);
        if (copy == null) return null;
        final index = mapIndex ??= await RommSaveMapRepository.getRomIdIndex();
        return RommPendingLink(
          rom: rom,
          romname: copy.romname,
          alreadyLinked:
              index.lookup(copy.filename, copy.system.folderName) != null,
        );
      },
      writeLinks: (pending) =>
          _writeBulkLinks(pending, romFolders, onLinked, epoch),
      download: (rom) => downloadRom(
        rom,
        romFolders: romFolders,
        fileProvider: fileProvider,
        epoch: epoch,
      ),
      cancelDownload: cancelDownload,
      confirm: confirm,
      destination: syncDestinationProbe(romFolders),
    );
    // The queue's downloads each refreshed the token as they went; persist
    // whatever the last one ended up with.
    await _persistRefreshedTokens();
  }

  /// Writes the mapping rows for the matches a bulk sync's plan was approved
  /// with, batched rather than one transaction per ROM.
  ///
  /// Rows only — never metadata or media: a sync can touch thousands of ROMs,
  /// and the metadata import is reserved for the single, user-initiated
  /// browser action. Insert-if-absent, like every link path for a pre-existing
  /// ROM, so a row somebody else wrote (the picker, a download that finished
  /// first) is never replaced.
  ///
  /// Split into chunks so one failure costs a chunk rather than every link in
  /// the run: each batch is a single transaction, all-or-nothing by design.
  ///
  /// [epoch] is the [idEpoch] the ids were read under: none is written once
  /// it has changed.
  Future<RommLinkWriteResult> _writeBulkLinks(
    List<RommPendingLink> pending,
    List<String> romFolders,
    void Function(String romname)? onLinked,
    int epoch,
  ) async {
    final entries = <RommSaveMapEntry>[];
    final romnames = <String>[];
    for (final match in pending) {
      // Memoized by [findLocalCopy] during the enumeration, so this is a map
      // lookup rather than a second disk probe.
      final copy = await findLocalCopy(match.rom, romFolders);
      if (copy == null) continue;
      entries.add((
        romname: copy.filename,
        systemFolder: copy.system.folderName,
        rommRomId: match.rom.id,
        fsName: match.rom.fsName,
      ));
      romnames.add(copy.romname);
    }
    if (entries.isEmpty) return (written: 0, failed: 0);
    // Written for this account and this connection, not the last one's
    // (NEO-311).
    if (!await mayWriteLinksFrom(epoch)) {
      return (written: 0, failed: entries.length);
    }

    var written = 0;
    var failed = 0;
    for (var start = 0; start < entries.length; start += _linkWriteChunk) {
      final end = (start + _linkWriteChunk).clamp(0, entries.length);
      if (epoch != _idEpoch) {
        failed += entries.length - start;
        break;
      }
      final chunk = entries.sublist(start, end);
      final result = await RommSaveMapRepository.putMappingsIfAbsent(chunk);
      if (result.failed) {
        failed += chunk.length;
        continue;
      }
      written += result.inserted;
      if (result.inserted > 0) {
        // Which rows within a chunk were skipped isn't reported, so every game
        // in a chunk that wrote something is invalidated. Harmless: a game
        // that was linked by a download meanwhile needs its badge refreshed
        // just the same.
        for (final romname in romnames.sublist(start, end)) {
          onLinked?.call(romname);
        }
      }
    }
    if (written > 0) {
      _log.i('RomM: bulk sync linked $written local ROM(s) to RomM');
    }
    if (failed > 0) {
      _log.e(
        'RomM: bulk sync could not write $failed link(s); they stay unlinked',
      );
    }
    return (written: written, failed: failed);
  }

  /// Mapping rows per transaction in [_writeBulkLinks].
  static const int _linkWriteChunk = 200;

  /// The discs the playlist at [path] lists, resolved against its folder.
  /// Only bare names next to the playlist, in a format the system launches,
  /// count: a line naming another folder, or a file like a save, is not this
  /// game's to replace. An oversized file is not a playlist and lists nothing.
  static Future<List<String>> _playlistEntries(
    String path,
    Set<String> extensions,
  ) async {
    try {
      final file = File(path);
      if (await file.length() > RommArchiveService.maxDescriptorBytes) {
        return const [];
      }
      final dir = p.dirname(path);
      return [
        for (final raw in await file.readAsLines())
          if (_isBareSibling(raw.trim(), extensions)) p.join(dir, raw.trim()),
      ];
    } catch (_) {
      return const [];
    }
  }

  static bool _isBareSibling(String line, Set<String> extensions) =>
      line.isNotEmpty &&
      !line.startsWith('#') &&
      isSafeFileName(line) &&
      extensions.contains(_extensionOf(line));

  /// After a failed install, keeps the downloaded archive in the ROM folder
  /// (so a multi-GB download is not lost and can be extracted by hand) and
  /// puts back a stale raw download that was moved aside for the install.
  /// Best effort: a failure here must not mask the install failure.
  Future<void> _keepFailedDownload(
    String archivePath,
    String destDir,
    String? staleRaw,
    String? staleBackup,
  ) async {
    try {
      if (staleRaw != null &&
          staleBackup != null &&
          await File(staleBackup).exists() &&
          !await File(staleRaw).exists()) {
        await File(staleBackup).rename(staleRaw);
      }
      final kept = p.join(destDir, p.basename(archivePath));
      if (await File(archivePath).exists() && !await File(kept).exists()) {
        await File(archivePath).rename(kept);
      }
    } catch (e) {
      _log.w(
        'RomM: could not keep failed download ${oneLine(archivePath)}: $e',
      );
    }
  }

  /// Removes `.romm_download_*` folders in [destDir] left by a crash or a
  /// killed app, including [romId]'s own, except those of other ROMs
  /// downloading right now.
  Future<void> _sweepDownloadDirs(String destDir, int romId) async {
    try {
      await for (final entity in Directory(destDir).list(followLinks: false)) {
        final name = p.basename(entity.path);
        if (entity is! Directory || !name.startsWith('.romm_download_')) {
          continue;
        }
        final id = int.tryParse(name.substring('.romm_download_'.length));
        if (id != null &&
            id != romId &&
            _downloads[id]?.status == RommDownloadStatus.downloading) {
          continue;
        }
        try {
          await entity.delete(recursive: true);
        } catch (e) {
          _log.w('RomM: could not remove stale ${oneLine(entity.path)}: $e');
        }
      }
    } catch (_) {
      // An unlistable folder fails the download itself, with a clearer error.
    }
  }

  /// Imports RomM's metadata + cover art for [rom] into the same tables/media
  /// folders the ScreenScraper integration uses, so the library shows game info
  /// and box art without a separate scrape. Keyed by filename + system id, so
  /// it links up when the scan later creates the user_roms row.
  ///
  /// [indexedName] is the on-disk filename the scan will record (the playlist
  /// for an unpacked multi-disc ROM, otherwise the fsName). The metadata row is
  /// matched to the scanned game by exact filename, so it must use this name.
  /// The two halves are switchable independently, because they overwrite
  /// different things and a caller can need one without the other.
  ///
  /// [importMetadata] false skips the row write, which is
  /// [ScraperRepository.saveGameMetadata] — a **whole-row** writer with
  /// `isFullyScraped: true`, so it replaces a hand-curated row rather than
  /// filling its gaps. [importMedia] false skips the artwork, which
  /// [_saveRommMedia] writes by overwriting the destination and deleting the
  /// other extensions of the same asset.
  ///
  /// Both are right for a download, which is placing a game that was not here
  /// before. Neither is right unconditionally for [importMetadataIfMissing],
  /// which runs on a game the user already had.
  Future<void> _importMetadata(
    RommRom rom,
    SystemModel system,
    FileProvider fileProvider,
    String indexedName, {
    bool importMetadata = true,
    bool importMedia = true,
  }) async {
    try {
      final detail = await service.getRomDetail(rom.id);
      if (detail == null) return;
      final metadata = <String, dynamic>{
        'filename': indexedName,
        'real_name': rom.name,
        ..._rommInfoFields(detail),
      };

      // app_system_id is a FK to app_systems(id); skip rather than silently
      // fail the insert if the resolved system somehow has no id.
      final sysId = system.id ?? '';
      if (sysId.isEmpty) {
        _log.w(
          'RomM metadata import: no system id for ${rom.fsName}, skipping',
        );
      } else if (importMetadata) {
        await ScraperRepository.saveGameMetadata(
          metadata,
          sysId,
          isFullyScraped: true,
        );
      }

      if (!importMedia) return;

      // Artwork import. RomM caches ScreenScraper's media set per ROM; each type
      // maps onto the media folder the library UI reads it from. The library
      // card layers a wheel/logo (foreground) over a fanart/screenshot
      // (background), so populating all of these gives a proper card rather than
      // a bare box.
      final ss =
          (detail['ss_metadata'] as Map?)?.cast<String, dynamic>() ?? const {};

      // Cover -> box2d (the box art proper), taken from the first source that
      // actually yields an image. The real 2D box art comes first: it keeps
      // the system's box shape, where the regular cover (SteamGridDB or IGDB)
      // makes every game the same tall shape. `path_cover_*` is RomM's own
      // cached copy of that cover; `url_cover` is the metadata provider's
      // original. The browse grid draws from these same sources in the same
      // order (`RommService.gridCoverUrlCandidates`), so whatever the browser
      // can draw, a download keeps.
      final coverSources = <String?>[
        RommRom.box2dPathFrom(detail),
        detail['path_cover_large']?.toString(),
        detail['path_cover_small']?.toString(),
        service.coverUrl(rom),
      ];
      await _saveRommMedia(
        coverSources,
        'box2d',
        system,
        indexedName,
        fileProvider,
      );

      // Fanart -> fanarts (card/detail background). When RomM has no cached
      // fanart, the cover doubles as the background so the card is never blank.
      final fanartPath = _rommResourcePath(ss['fanart_path']);
      await _saveRommMedia(
        [fanartPath, ...coverSources],
        'fanarts',
        system,
        indexedName,
        fileProvider,
      );

      // Logo -> wheels (the logo overlaid on the card foreground). RomM's
      // `logo_*` IS ScreenScraper's `wheel` media (its url carries
      // `media=wheel`), which is what every `wheels/` consumer expects: a
      // transparent logo layered over the fanart. `marquee_*` is SS's
      // `screenmarquee` — an opaque arcade banner that would render as a solid
      // rectangle over the background — so it is only a last resort.
      final wheelPath =
          _rommResourcePath(ss['logo_path']) ??
          _rommResourcePath(ss['marquee_path']);
      await _saveRommMedia(
        [wheelPath],
        'wheels',
        system,
        indexedName,
        fileProvider,
      );

      // Screenshot -> screenshots (background fallback + detail view).
      final screenshots =
          (detail['merged_screenshots'] as List?)
              ?.whereType<String>()
              .toList() ??
          const <String>[];
      await _saveRommMedia(
        [
          if (screenshots.isNotEmpty) screenshots.first,
          _rommResourcePath(ss['title_screen_path']),
        ],
        'screenshots',
        system,
        indexedName,
        fileProvider,
      );

      // Video -> videos, when RomM has a cached clip. Many ROMs only carry a
      // YouTube id (no downloadable file), in which case there is nothing to
      // fetch and this is skipped.
      final videoPath =
          _rommResourcePath(ss['video_path']) ??
          _rommResourcePath(detail['path_video']);
      if (videoPath != null) {
        final vext = videoPath.toLowerCase().contains('.webm') ? 'webm' : 'mp4';
        await _saveRommMedia(
          [videoPath],
          'videos',
          system,
          indexedName,
          fileProvider,
          forcedExt: vext,
          siblingExts: const ['mp4', 'webm'],
        );
      }
    } catch (e) {
      _log.e('RomM metadata import failed: $e');
    }
  }

  /// The metadata providers a RomM entry can be matched to; any id set means
  /// RomM identified the game.
  static const _rommProviderIds = [
    'igdb_id',
    'moby_id',
    'ss_id',
    'ra_id',
    'launchbox_id',
    'hasheous_id',
    'tgdb_id',
    'flashpoint_id',
    'hltb_id',
    'gamelist_id',
  ];

  /// Whether RomM matched entry [detail] to a game. Its own flag decides when
  /// it sends one (some provider ids, such as TheGamesDB's, are set without
  /// RomM counting the game as identified); an older server without the flag
  /// is judged by the metadata provider ids.
  static bool _rommIdentified(Map<String, dynamic> detail) {
    final flag = detail['is_identified'];
    if (flag is bool) return flag;
    return _rommProviderIds.any((key) {
      final id = detail[key];
      return id != null && id.toString().isNotEmpty && id.toString() != '0';
    });
  }

  /// The game info RomM's entry [detail] carries, as metadata columns:
  /// English description, genre, developer (RomM has one company list, no
  /// developer/publisher split), players and release date. Only what it has.
  static Map<String, dynamic> _rommInfoFields(Map<String, dynamic> detail) {
    final md =
        (detail['metadatum'] as Map?)?.cast<String, dynamic>() ?? const {};
    final fields = <String, dynamic>{};
    final summary = detail['summary']?.toString();
    if (summary != null && summary.isNotEmpty) {
      fields['description_en'] = summary;
    }
    final genres = (md['genres'] as List?)?.whereType<String>().toList();
    if (genres != null && genres.isNotEmpty) {
      fields['genre'] = genres.join(', ');
    }
    final companies = (md['companies'] as List?)?.whereType<String>().toList();
    if (companies != null && companies.isNotEmpty) {
      fields['developer'] = companies.join(', ');
    }
    final players = md['player_count']?.toString();
    if (players != null && players.isNotEmpty) {
      fields['players'] = players;
    }
    final frd = md['first_release_date'];
    if (frd is num) {
      final dt = DateTime.fromMillisecondsSinceEpoch(frd.toInt(), isUtc: true);
      final y = dt.year.toString().padLeft(4, '0');
      final m = dt.month.toString().padLeft(2, '0');
      final d = dt.day.toString().padLeft(2, '0');
      fields['release_date'] = '$y-$m-$d';
    }
    return fields;
  }

  /// Whether [bytes] start like an MP4 (`ftyp` box) or WebM/Matroska (EBML)
  /// file — not, say, the HTML page RomM answers a missing resource with.
  static bool _looksLikeVideo(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[4] == 0x66 && // f
        bytes[5] == 0x74 && // t
        bytes[6] == 0x79 && // y
        bytes[7] == 0x70) {
      return true;
    }
    return bytes.length >= 4 &&
        bytes[0] == 0x1A &&
        bytes[1] == 0x45 &&
        bytes[2] == 0xDF &&
        bytes[3] == 0xA3;
  }

  /// Resolves a RomM `ss_metadata` `*_path` value to a server path fetchable by
  /// [RommService.fetchImageBytes]. Those values are relative to
  /// `/assets/romm/resources/`; the bare path (e.g. `roms/36/3625/fanart.png`)
  /// resolves to RomM's SPA HTML shell — a 200 that would silently corrupt the
  /// saved asset. Absolute paths/URLs (cover, screenshots) pass through.
  String? _rommResourcePath(dynamic raw) {
    final s = raw?.toString() ?? '';
    if (s.isEmpty) return null;
    if (s.startsWith('http') || s.startsWith('/')) return s;
    return '/assets/romm/resources/$s';
  }

  /// Media folders [_importMetadata] writes into, paired with the extensions
  /// [_saveRommMedia] deletes as stale siblings when it writes one.
  ///
  /// The probe and the destruction have to agree on what counts as present, so
  /// this is the single list both read: miss a folder here and an import
  /// silently replaces artwork the user already has.
  static const Map<String, List<String>> _rommMediaFolders = {
    'box2d': ['png', 'jpg', 'webp'],
    'fanarts': ['png', 'jpg', 'webp'],
    'wheels': ['png', 'jpg', 'webp'],
    'screenshots': ['png', 'jpg', 'webp'],
    'videos': ['mp4', 'webm'],
  };

  /// Whether any artwork [_importMetadata] would write already exists on disk
  /// for [indexedName].
  ///
  /// Every media type, not just box art. Box art alone was the original test,
  /// on the reasoning that it is the one asset every scrape path writes — but
  /// a game scraped from a source that had no box art, or one the user gave
  /// fanart and a video by hand, then read as having no artwork at all, and a
  /// single A press on the browse tile overwrote every type it did have and
  /// deleted their other extensions. Any one hit is enough to leave the whole
  /// set alone: this is a "has the user already got art here?" question, and
  /// [_saveRommMedia] has no per-type granularity to offer.
  @visibleForTesting
  Future<bool> hasLocalArt(
    SystemModel system,
    String indexedName,
    FileProvider fileProvider,
  ) async {
    for (final entry in _rommMediaFolders.entries) {
      for (final ext in entry.value) {
        final path = fileProvider.getMediaPath(
          system.folderName,
          entry.key,
          indexedName,
          ext,
        );
        if (await File(path).exists()) return true;
      }
    }
    return false;
  }

  /// Fetches the first of [sources] that yields usable bytes and writes it into
  /// the [folder] media folder keyed by [indexedName], picking the on-disk
  /// extension from the actual bytes (RomM serves JPEG even from `*.png` paths
  /// and the library's lookup is extension-sensitive) unless [forcedExt] is
  /// given. Removes stale variants in [siblingExts] so
  /// `getImagePath`/`getVideoPath` resolve this one. No-op when every source is
  /// empty or fetches nothing.
  ///
  /// Sources are tried in order because RomM's cached copy and the metadata
  /// provider's original are the same artwork from two places, and a given
  /// library may only have one of them.
  ///
  /// Failures are contained here rather than at the call site: the media types
  /// are independent, and a single unwritable folder or dead URL must not cost
  /// the caller every type queued behind it.
  ///
  /// Returns whether a file was written. [accept], when given, must pass the
  /// fetched bytes too (art is already content-checked by the fetch).
  Future<bool> _saveRommMedia(
    List<String?> sources,
    String folder,
    SystemModel system,
    String indexedName,
    FileProvider fileProvider, {
    String? forcedExt,
    List<String> siblingExts = const ['png', 'jpg', 'webp'],
    bool Function(Uint8List bytes)? accept,
  }) async {
    try {
      Uint8List? bytes;
      for (final source in sources) {
        if (source == null || source.isEmpty) continue;
        // A video's bytes are not an image, so only art is content-checked.
        bytes = await service.fetchImageBytes(
          source,
          requireImage: forcedExt == null,
        );
        if (bytes != null &&
            bytes.isNotEmpty &&
            (accept == null || accept(bytes))) {
          break;
        }
        bytes = null;
      }
      if (bytes == null) return false;

      final ext = forcedExt ?? _mediaExtensionFor(bytes);
      final dest = fileProvider.getMediaPath(
        system.folderName,
        folder,
        indexedName,
        ext,
      );
      // A file left half-written would count as local art from then on.
      await writeFileAtomically(File(dest), bytes);
      for (final other in siblingExts) {
        if (other == ext) continue;
        final stale = File(
          fileProvider.getMediaPath(
            system.folderName,
            folder,
            indexedName,
            other,
          ),
        );
        if (await stale.exists()) await stale.delete();
      }
      return true;
    } catch (e) {
      _log.e('RomM media import failed for $folder/$indexedName: $e');
      return false;
    }
  }

  /// The extension art must be *saved* under, which is not always the one the
  /// bytes imply.
  ///
  /// RomM stores every cover as `big.png` whatever the source served, so an
  /// import can come back holding WebP (SteamGridDB and LaunchBox both serve
  /// it). Saved under its true `.webp` name that art was invisible to the
  /// library — and `siblingExts` had already deleted the `.png` a previous
  /// scrape left behind, so a RomM download could *remove* working box art.
  /// `GameModel` now reads `.webp` too, but art still lands under the
  /// extensions every scrape writes: it keeps one shape of file on disk, and
  /// the library's lookup answers on its first probe rather than its third.
  /// Flutter decodes by content, not by name, so WebP under `.png` renders.
  static String _mediaExtensionFor(Uint8List bytes) {
    final ext = RommService.imageExtensionFor(bytes);
    return ext == 'jpg' ? ext : 'png';
  }

  /// Requests cancellation of an in-flight download.
  void cancelDownload(int romId) {
    final d = _downloads[romId];
    if (d != null && d.status == RommDownloadStatus.downloading) {
      d.cancelRequested = true;
      _notifyDownloadState();
    }
  }

  /// Clears a finished download entry (so its UI badge resets).
  void clearDownload(int romId) {
    _downloads.remove(romId);
    _notifyDownloadState();
  }

  /// Publishes a change to *which* downloads exist or what state they are in.
  ///
  /// Recomputing the active set here rather than at every mutation site is
  /// affordable because state changes are rare — two per ROM — where progress
  /// ticks are not.
  void _notifyDownloadState() {
    _downloadsRevision++;
    _activeDownloadIds
      ..clear()
      ..addAll(
        _downloads.entries
            .where((e) => e.value.status == RommDownloadStatus.downloading)
            .map((e) => e.key),
      );
    _publishedPercent.removeWhere((id, _) => !_activeDownloadIds.contains(id));
    notifyListeners();
  }

  /// Publishes byte progress, but only when the figure the UI draws actually
  /// moves.
  ///
  /// The browse screen watches this provider, so every notification rebuilds
  /// its subtree — coalesced to one rebuild per frame, which means notifying
  /// per chunk pins the whole browser at a full rebuild every frame for the
  /// length of a transfer, times however many run at once. Nothing renders the
  /// raw byte count: the card draws a bar and a rounded percentage, so a chunk
  /// that leaves that percentage unchanged has nothing to say.
  void _notifyDownloadProgress(RommDownload tracker) {
    final percent = renderedPercent(tracker.fraction);
    // An unknown content length draws an indeterminate bar with no figure
    // beside it, so no chunk of it is worth a rebuild.
    if (percent == null) return;
    if (_publishedPercent[tracker.romId] == percent) return;
    _publishedPercent[tracker.romId] = percent;
    notifyListeners();
  }

  /// The whole percent a card draws for [fraction], or null when there is no
  /// figure to draw. Two chunks that round to the same number are the same
  /// frame as far as the UI is concerned.
  @visibleForTesting
  static int? renderedPercent(double? fraction) =>
      fraction == null ? null : (fraction * 100).clamp(0, 100).round();

  @override
  void dispose() {
    _settleTimer?.cancel();
    bulkSync
      ..cancel()
      ..dispose();
    super.dispose();
  }

  // ── Internal ────────────────────────────────────────────────────────────────

  /// Last access token written to the DB, so repeated page loads that didn't
  /// refresh the token don't fire a redundant SQLite UPDATE each time.
  String? _lastPersistedAccessToken;

  /// Persists tokens after a call that may have transparently refreshed them —
  /// but only when the access token changed since the last successful save.
  /// Browsing calls this after every platform/collection/ROM page and every
  /// download; without the guard each 50-ROM page cost a needless UPDATE on
  /// the hot path.
  Future<void> _persistRefreshedTokens() async {
    final token = _service.accessToken;
    if (token == null || token == _lastPersistedAccessToken) return;
    final saved = await RommRepository.saveTokens(
      accessToken: token,
      refreshToken: _service.refreshToken,
      tokenExpires: _service.tokenExpiresMs,
    );
    // A failed save is tried again on the next call: the server may already
    // have rotated the refresh token the database still holds.
    if (saved) _lastPersistedAccessToken = token;
  }

  /// Best-effort fetch of the user's RetroAchievements progress. Failures are
  /// swallowed so a missing/unconfigured RA link never breaks library browsing.
  Future<void> _loadRaProgression() async {
    try {
      _raEarnedByGameId = await _service.getRaProgression();
    } catch (e) {
      _log.w('RomM RA progression fetch failed (non-fatal): $e');
    }
    _recheckAccountIfChanged();
  }

  /// Sets the links to the account again when the service has since read
  /// another one than they were set to ([RommService.getRaProgression] asks
  /// on every platform load): the server was rebuilt, or another account
  /// signed in, while connected (NEO-311).
  void _recheckAccountIfChanged() {
    final account = _service.account;
    if (account == null || _accountCheckPending || !isConnected) return;
    if (account.scope == _adoptedScope) return;
    _log.i('RomM: the server names another account; checking the links');
    _accountCheckPending = true;
    unawaited(ensureAccountChecked());
  }
}

/// What [RommProvider.rescrapeFromRomm] did.
enum RommRescrapeOutcome {
  /// RomM's info and art replaced the game's.
  done,

  /// Not connected to a RomM server: nothing was asked.
  notConnected,

  /// The game isn't linked to a RomM entry: nothing was asked.
  notLinked,

  /// RomM's entry couldn't be read, or the import failed; the game keeps what
  /// it had where nothing was written.
  failed,
}

/// An already-downloaded copy of a RomM ROM, as [RommProvider.findLocalCopy]
/// found it: which local system it belongs to, the directory it sits in, and
/// the name it sits under.
@immutable
class RommLocalCopy {
  /// The local system the ROM's platform resolved to.
  final SystemModel system;

  /// Real filesystem directory holding the file (SAF folders already mapped).
  final String directory;

  /// System root for target-ID-based ScummVM installs.
  final String? systemDirectory;

  /// On-disk basename, in the spelling the library scan indexes as
  /// `user_roms.filename` — `Game.sfc`, or the `.m3u` of a multi-disc game.
  final String filename;

  /// Full path of the file. Usually [filename] in [directory], but a file
  /// nested inside a bundle's subfolder keeps [directory] at the bundle root.
  String get path => nestedPath ?? p.join(directory, filename);

  /// The file's own path when it sits below [directory]; null otherwise.
  final String? nestedPath;

  const RommLocalCopy({
    required this.system,
    required this.directory,
    this.systemDirectory,
    required this.filename,
    this.nestedPath,
  });

  /// [filename] with its extension stripped (same rule as
  /// `DatabaseGameModel`). The sync layer caches a game's state under the file
  /// name with its extension, and forgets a game named either way.
  String get romname {
    final lastDot = filename.lastIndexOf('.');
    return lastDot != -1 ? filename.substring(0, lastDot) : filename;
  }
}
