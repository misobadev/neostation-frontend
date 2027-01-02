import 'dart:io';

import 'package:neostation/models/sync_models.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:path/path.dart' as p;

import 'engine_run_fakes.dart';
import 'fake_save_transport.dart';

/// A standalone emulator's folder on a simulated handheld, and NeoSync's
/// places for it.
const folderRoot = '/home/deck/Dolphin/GC';
const folderSystem = 'gc';
const folderEmulator = 'dolphin';
const folderPlace = NeoSyncPlaceRef('custom', folderSystem, folderEmulator);
const legacyFolderPlace = NeoSyncPlaceRef('custom', folderSystem);

/// The one game of the library: a file named after it is the game's.
final folderGame = SaveGame(
  system: folderSystem,
  romFileName: 'Alpha.iso',
  extensions: const ['iso'],
);

/// The identity of the folder file at [relative].
FolderFileIdentity folderFile(String relative) =>
    FolderFileIdentity(folderEmulator, relative.toLowerCase());

/// [RunServer] that can give rows no hash, as a row from before NeoSync
/// kept hashes would, so they can't be compared without a fetch.
class FolderServer extends RunServer {
  FolderServer() : super(revisions: true, hashesStates: true);

  /// The names of rows listed with no hash.
  final Set<String> hashless = {};

  @override
  RemoteSave factsOf(FakeSaveRow row) {
    final facts = super.factsOf(row);
    if (!hashless.contains(row.name)) return facts;
    return RemoteSave(
      id: facts.id,
      kind: facts.kind,
      name: facts.name,
      size: facts.size,
      serverTime: facts.serverTime,
      revision: facts.revision,
      device: facts.device,
      pathHint: facts.pathHint,
      game: facts.game,
      location: facts.location,
    );
  }
}

/// [RunFileFacts] with a hook at each folder scan.
class FolderFileFacts extends RunFileFacts {
  FolderFileFacts({super.userName});

  /// Runs once, at the start of the next scan.
  void Function()? beforeNextScan;

  /// Runs before each file is hashed.
  void Function(String path)? onHash;

  @override
  Future<FileHash> md5(String path) {
    onHash?.call(path);
    return super.md5(path);
  }

  @override
  Future<FolderScan> scan(String folder, {bool recursive = true}) {
    final hook = beforeNextScan;
    beforeNextScan = null;
    hook?.call();
    return super.scan(folder, recursive: recursive);
  }
}

/// [RunTransport] that also keeps what each create was told of its game.
class FolderTransport extends RunTransport {
  FolderTransport(super.server, {required super.device});

  /// What each create was given as metadata.
  final List<SaveCreateMetadata?> metadata = [];

  @override
  Future<SaveWriteResult> create(
    RemoteGameRef game,
    RemoteSaveKind kind,
    File file, {
    String? pathHint,
    SaveCreateMetadata? metadata,
    SaveIdentity? identity,
  }) {
    this.metadata.add(metadata);
    return super.create(
      game,
      kind,
      file,
      pathHint: pathHint,
      metadata: metadata,
      identity: identity,
    );
  }
}

/// One device, one NeoSync-like server, one connection, one folder.
class FolderRig {
  FolderRig({this.device = 'deck', FolderServer? server, RunStore? store})
    : server = server ?? FolderServer(),
      store = store ?? RunStore() {
    transport = FolderTransport(this.server, device: device);
    this.server
      ..addGame(folderPlace)
      ..addGame(legacyFolderPlace);
    files.makeFolder(folderRoot);
    final uploads = Directory.systemTemp.createTempSync('folder-pass-');
    _uploads = uploads;
    disk = FakeSaveDisk(files, copies, uploads);
  }

  final String device;
  final FolderServer server;
  final RunStore store;
  late final FolderTransport transport;
  final files = FolderFileFacts(userName: 'deck');
  final copies = FakeKeptCopies();
  late final FakeSaveDisk disk;
  late final Directory _uploads;
  SyncConnection connection = SyncConnection.neoSync(
    SyncScope.neoSync('user-1'),
  );
  LaunchDownloadLookup? launchDownloads;

  /// What the emulator check answers.
  bool open = false;

  /// Each time the emulator check was asked.
  int asked = 0;

  /// When set, the check answers true from its [openAtAsk]th question on.
  int? openAtAsk;

  int maxServerCopies = defaultMaxServerCopies;
  int maxDownloadBytes = defaultMaxDownloadBytes;
  int maxFolderFetches = defaultMaxFolderFetches;
  int maxFolderFetchBytes = defaultMaxFolderFetchBytes;
  int maxFolderPairs = defaultMaxFolderPairs;

  /// What the clocks of the plan and the run read, in milliseconds.
  int now = DateTime.utc(2026, 12, 19, 12).millisecondsSinceEpoch;

  DateTime _clock() => DateTime.fromMillisecondsSinceEpoch(now, isUtc: true);

  /// Removes the folder uploads are copied to.
  void dispose() => _uploads.deleteSync(recursive: true);

  bool mayBeOpen() {
    asked++;
    final at = openAtAsk;
    if (at != null && asked >= at) open = true;
    return open;
  }

  String path(String relative) => '$folderRoot/$relative';

  void local(String relative, List<int> bytes) =>
      files.write(path(relative), bytes);

  Future<List<int>?> bytesAt(String relative) => files.bytesOf(path(relative));

  /// A row of the folder at [relative] (its path hint), as another device
  /// wrote it; at the legacy place with [legacy], under [hint] when given.
  FakeSaveRow row(
    String relative,
    List<int> bytes, {
    bool legacy = false,
    String? hint,
  }) => server.seed(
    legacy ? legacyFolderPlace : folderPlace,
    RemoteSaveKind.save,
    p.posix.basename(relative),
    bytes,
    device: 'other',
    pathHint: hint ?? relative,
  );

  /// A record item at [path] (a whole path) with [identity] set, or none.
  Future<int> itemAt(String path, SaveIdentity? identity) async {
    final found = await store.createItem(path);
    final id = (found as SyncItemOne).item.id;
    if (identity != null) await store.setIdentity(id, identity);
    return id;
  }

  /// A record of the folder file at [relative] synced with [row] when both
  /// held [base].
  Future<int> synced(String relative, FakeSaveRow row, List<int> base) async {
    final id = await itemAt(path(relative), folderFile(relative));
    await store.saveRemote(
      connection,
      SyncRemote(
        itemId: id,
        provider: connection.provider,
        scope: connection.scopeKey,
        serverId: row.id,
        baseRevision: row.revision,
        baseHash: FakeSaveServer.hashOf(base),
        serverTime: row.serverTime.millisecondsSinceEpoch,
        syncedFileTime: 1,
        syncedFileSize: base.length,
        syncedCloudTime: row.serverTime.millisecondsSinceEpoch,
      ),
    );
    return id;
  }

  Future<SyncRemote?> remoteAt(String relative) async =>
      switch (await store.findItem(path(relative))) {
        SyncItemOne(:final item) => store.remoteOf(item.id, connection),
        _ => null,
      };

  FolderPassTarget get target => FolderPassTarget(
    system: folderSystem,
    emulator: folderEmulator,
    root: folderRoot,
    place: folderPlace,
    legacyPlace: legacyFolderPlace,
    library: [folderGame],
    context: p.posix,
  );

  GamePassPlanner get planner => GamePassPlanner(
    transport: transport,
    store: store,
    files: files,
    connection: connection,
    launchDownloads: launchDownloads,
    maxFolderFetches: maxFolderFetches,
    maxFolderFetchBytes: maxFolderFetchBytes,
    maxFolderPairs: maxFolderPairs,
    clock: _clock,
  );

  GamePassRunner get runner => GamePassRunner(
    transport: transport,
    store: store,
    files: files,
    connection: connection,
    copies: copies,
    disk: disk,
    maxServerCopies: maxServerCopies,
    maxDownloadBytes: maxDownloadBytes,
    clock: _clock,
  );

  Future<GamePassPlan> plan({SyncDeadline? deadline}) => planner.planFolder(
    target,
    emulatorMayBeOpen: mayBeOpen,
    deadline: deadline,
  );

  Future<GamePassResult> run(GamePassPlan plan, {SyncDeadline? deadline}) =>
      runner.runFolder(
        plan,
        target: target,
        emulatorMayBeOpen: mayBeOpen,
        deadline: deadline,
      );

  /// The folder's pass: planned, then run.
  Future<GamePassResult> pass({SyncDeadline? deadline}) async =>
      run(await plan(deadline: deadline), deadline: deadline);
}
