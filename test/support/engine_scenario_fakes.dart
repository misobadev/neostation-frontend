import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/io_save_disk.dart';
import 'package:neostation/sync/engine/kept_copy_writer.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_disk.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:neostation/utils/kept_save_copy.dart' as kept;
import 'package:neostation/utils/rom_stem.dart';
import 'package:neostation/utils/safe_path.dart';
import 'package:path/path.dart' as p;

import 'engine_run_fakes.dart';
import 'fake_save_transport.dart';

// Several simulated devices on one fake server, each with its own folder,
// transport, record store and engine: the multi-device scenarios of the save
// sync engine (NEO-342). Nothing here changes the shared fake; the extras
// are subclasses and seams of this file's own.

/// The two kinds of server every scenario runs on.
enum ServerKind {
  /// A server with revisions and hashed states, like NeoSync.
  revisions,

  /// A server like RomM: no revisions, no state hashes, a create of a save
  /// name it already holds adds a dated version, a state's is written over.
  rommLike;

  String get label =>
      this == revisions ? 'a server with revisions' : 'a server like RomM';

  /// The connection a device signs in with on this kind of server.
  SyncConnection get connection => this == revisions
      ? SyncConnection.neoSync(SyncScope.neoSync('user-1'))
      : SyncConnection.romm(SyncScope.romm(const RommAccount(id: 1)));
}

/// A device's record, as the scenarios look into it.
abstract interface class ScenarioStore implements SyncRecordStore {
  /// Every remote of item [itemId], whoever's, in the order added.
  List<SyncRemote> allRemotes(int itemId);

  /// Adds [remote] with its scope as given, and returns its id.
  Future<int> addRawRemote(SyncRemote remote);

  /// Adds an item for [path] beside any already under its key.
  Future<SyncItem> addItemBeside(String path);

  /// How many items were moved.
  int get moves;
}

class _MemoryScenarioStore extends RunStore implements ScenarioStore {}

/// Makes each device's record: held in memory, unless a test file runs the
/// scenarios on another store.
ScenarioStore Function() newScenarioStore = _MemoryScenarioStore.new;

/// Every save version a scenario made, and the version each was made from:
/// what [expectNoSaveLost] checks. A version is the bytes an emulator wrote
/// ([ScenarioDevice.play]) or a server was given by anything but a device's
/// engine ([ScenarioServer.seed], [ScenarioServer.write] outside
/// [ScenarioServer.engineWriting]). A download makes none, it moves one; so
/// does an upload, whose bytes must be a version already: an upload of
/// bytes no version made fails the test ([strayUploads]), so it can never
/// give the row it replaced a descendant.
class SaveVersions {
  final Map<String, List<int>> _bytes = {};
  final Map<String, String?> _parent = {};

  /// Records [bytes] as a version made from [parent] (none for a version
  /// made from nothing). A version already known keeps its first parent.
  void add(List<int> bytes, {List<int>? parent}) {
    final hash = FakeSaveServer.hashOf(bytes);
    if (_bytes.containsKey(hash)) return;
    _bytes[hash] = List.of(bytes);
    final from = parent == null ? null : FakeSaveServer.hashOf(parent);
    _parent[hash] = from == hash ? null : from;
  }

  /// Whether [bytes] are a version already made.
  bool knows(List<int> bytes) =>
      _bytes.containsKey(FakeSaveServer.hashOf(bytes));

  /// How many uploads sent bytes no version made.
  int strayUploads = 0;

  /// Every version made.
  Iterable<List<int>> get all => _bytes.values;

  /// The versions no later version was made from: the ones the scenario
  /// must still hold. A version with a descendant was played on, and its
  /// descendant carries it.
  Iterable<List<int>> get withoutDescendant {
    final parents = _parent.values.whereType<String>().toSet();
    return [
      for (final e in _bytes.entries)
        if (!parents.contains(e.key)) e.value,
    ];
  }
}

/// A [FakeSaveServer] that forwards every option, and records in [versions]
/// what it is given other than by a device's engine.
class ScenarioServer extends FakeSaveServer {
  ScenarioServer({
    this.versions,
    super.start,
    super.hashesStates,
    super.revisions,
    super.savesOverExisting,
    super.statesOverExisting,
    super.knowsGames,
    super.listsKindsApart,
    super.deletesCheckedLikeWrites,
  });

  /// A server of [kind].
  factory ScenarioServer.of(ServerKind kind, {SaveVersions? versions}) =>
      switch (kind) {
        ServerKind.revisions => ScenarioServer(versions: versions),
        ServerKind.rommLike => ScenarioServer(
          versions: versions,
          revisions: false,
          hashesStates: false,
          savesOverExisting: CreateOverExisting.dated,
          statesOverExisting: CreateOverExisting.overwrite,
        ),
      };

  /// Every row of [kind] named [name], in creation order.
  List<FakeSaveRow> rowsNamed(
    String name, {
    RemoteSaveKind kind = RemoteSaveKind.save,
  }) => [
    for (final row in rows)
      if (row.kind == kind && row.name == name) row,
  ];

  /// The one row of [kind] named [name]; fails when there are none or
  /// several.
  FakeSaveRow only(String name, {RemoteSaveKind kind = RemoteSaveKind.save}) =>
      rowsNamed(name, kind: kind).single;

  /// Where the versions it is given are recorded, when set. The bytes of a
  /// device's upload are a version already, made where it was played.
  final SaveVersions? versions;

  /// Set while a device's engine writes ([ScenarioTransport.create] and
  /// [ScenarioTransport.update]): what it writes then must be a known
  /// version, and is recorded as none. The race-window hooks run then too,
  /// and write only bytes a device played.
  bool engineWriting = false;

  void _record(List<int> bytes, {List<int>? parent}) {
    final known = versions;
    if (known == null) return;
    if (!engineWriting) return known.add(bytes, parent: parent);
    if (known.knows(bytes)) return;
    known.strayUploads++;
    fail('The engine uploaded bytes no version made');
  }

  @override
  FakeSaveRow seed(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes, {
    String device = 'seed',
    String? pathHint,
  }) {
    _record(bytes);
    return super.seed(
      game,
      kind,
      name,
      bytes,
      device: device,
      pathHint: pathHint,
    );
  }

  @override
  void write(FakeSaveRow row, List<int> bytes, {String device = 'other'}) {
    _record(bytes, parent: row.bytes);
    super.write(row, bytes, device: device);
  }
}

/// A [RunTransport] that can go offline: every listing, fetch and write
/// then fails as a network failure would.
class ScenarioTransport extends RunTransport {
  ScenarioTransport(super.server, {required super.device});

  /// Whether the device can't reach the server.
  bool offline = false;

  static const _down = SaveTransportFailure(
    SaveTransportFailureReason.network,
    'offline',
  );

  @override
  Future<RemoteListing> listGame(RemoteGameRef game) async {
    if (offline) throw _down;
    return super.listGame(game);
  }

  @override
  Future<RemoteListing> listAllSaves() async {
    if (offline) throw _down;
    return super.listAllSaves();
  }

  @override
  Future<RemoteFetch> fetch(RemoteSave save) async {
    if (offline) throw _down;
    return super.fetch(save);
  }

  @override
  Future<SaveWriteResult> create(
    RemoteGameRef game,
    RemoteSaveKind kind,
    File file, {
    String? pathHint,
    SaveCreateMetadata? metadata,
    SaveIdentity? identity,
  }) async {
    if (offline) return const SaveWriteFailed(_down);
    return _asEngine(
      () => super.create(
        game,
        kind,
        file,
        pathHint: pathHint,
        metadata: metadata,
        identity: identity,
      ),
    );
  }

  @override
  Future<SaveWriteResult> update(
    RemoteSave base,
    File file, {
    SaveIdentity? identity,
  }) async {
    if (offline) return const SaveWriteFailed(_down);
    return _asEngine(() => super.update(base, file, identity: identity));
  }

  /// Runs [write] with [ScenarioServer.engineWriting] set.
  Future<T> _asEngine<T>(Future<T> Function() write) async {
    final target = server;
    if (target is! ScenarioServer) return write();
    target.engineWriting = true;
    try {
      return await write();
    } finally {
      target.engineWriting = false;
    }
  }

  @override
  Future<SaveDeleteResult> delete(RemoteSave save) async {
    if (offline) return const SaveDeleteFailed(_down);
    return super.delete(save);
  }
}

/// [ServerPlaces] for the scenarios: the game's places, where the system's
/// shared memory cards are, and where and how a new save is created, by its
/// identity.
///
/// A card is created at [cardPlace]'s own place when it is listed there
/// ("a place of its own"), else under the launched game's first place
/// ("under each game", as RomM files it). A state is created at
/// [statePlace] when given, else at the game's first place.
class ScenarioPlaces implements ServerPlaces {
  ScenarioPlaces(
    this.gamePlaces, {
    this.cardPlace,
    this.statePlace,
    this.pathHintFor,
    this.gameName,
  });

  @override
  List<RemoteGameRef> gamePlaces;

  @override
  CardPlace? cardPlace;

  /// Where a new state is created, when not the game's first place.
  RemoteGameRef? statePlace;

  /// The path hint a new save is created with, from its file's name; none
  /// when null.
  String? Function(String fileName)? pathHintFor;

  /// The game's name, sent with every create when set.
  String? gameName;

  @override
  String? get cardHome => null;

  @override
  CreatePlace createPlaceFor(SaveIdentity identity, String localPath) {
    final RemoteGameRef place = switch (identity) {
      SharedCardIdentity() => switch (cardPlace) {
        CardPlaceListed(:final place) => place,
        _ => gamePlaces.first,
      },
      GameSaveIdentity(kind: SaveKind.state) => statePlace ?? gamePlaces.first,
      _ => gamePlaces.first,
    };
    final name = gameName;
    return CreatePlace(
      place,
      pathHint: pathHintFor?.call(p.basename(localPath)),
      metadata: name == null ? null : SaveCreateMetadata(gameName: name),
    );
  }

  @override
  SaveFile rowFile(RemoteSave row) => SaveFile(
    '${row.kind == RemoteSaveKind.state ? 'states' : 'saves'}/${row.name}',
  );

  @override
  Future<bool> hashIsMd5(
    RemoteSave row,
    LocalSaveCandidate<String>? local,
  ) async => true;
}

/// [LocalLayout] of a RetroArch folder at [root] (`saves/` and `states/`)
/// that also knows where a new memory card goes: `saves/<card>`. A new save
/// of a game is named after the game's ROM, as RetroArch names it.
class ScenarioLayout implements LocalLayout {
  ScenarioLayout(this.root, this.library, {p.Context? context})
    : _p = context ?? p.posix;

  final String root;

  /// The device's library, to name a new save after its game's ROM.
  final List<SaveGame> library;
  final p.Context _p;

  /// The folder under `saves/` the emulator keeps its saves in, '' for
  /// `saves/` itself (as RetroArch's folder per core, switched on and off):
  /// it reads only the saves there, and new ones go there. When null, saves
  /// go to `saves/` and which files are read isn't known.
  String? savesIn;

  /// Whether no place is known for a new save.
  bool noNewPlace = false;

  String get _saves => switch (savesIn) {
    null || '' => 'saves',
    final folder => 'saves/$folder',
  };

  @override
  List<LayoutFolder> get folders => [
    LayoutFolder(_p.join(root, 'saves')),
    LayoutFolder(_p.join(root, 'states')),
  ];

  @override
  SaveFile? saveFileOf(String path) => _p.isWithin(root, path)
      ? SaveFile(_p.relative(path, from: root).replaceAll('\\', '/'))
      : null;

  @override
  EmulatorReads readsOf(String path) {
    if (savesIn == null || !_p.isWithin(_p.join(root, 'saves'), path)) {
      return EmulatorReads.unknown;
    }
    return _p.equals(_p.dirname(path), _p.join(root, _saves))
        ? EmulatorReads.reads
        : EmulatorReads.doesNotRead;
  }

  @override
  String? newSavePath(SaveIdentity identity) {
    if (noNewPlace) return null;
    switch (identity) {
      case GameSaveIdentity(:final game, :final kind, :final suffix):
        SaveGame? found;
        for (final g in library) {
          if (g.key == game) found = g;
        }
        if (found == null) return null;
        final stem = romStem(found.romFileName, extensions: found.extensions);
        final folder = kind == SaveKind.state ? 'states' : _saves;
        return safeJoin(root, '$folder/$stem$suffix', context: _p);
      case SharedCardIdentity(:final cardName):
        return safeJoin(root, '$_saves/$cardName', context: _p);
      case FolderFileIdentity():
        return null;
    }
  }
}

/// One step a device took: its plan and what the run made of it.
class ScenarioStep {
  ScenarioStep(this.plan, this.result);

  final GamePassPlan plan;
  final GamePassResult result;

  /// The plan's decision for [identity] with no choice.
  SyncDecision? decisionOf(SaveIdentity identity) => plan[identity]?.decision;

  /// The case the plan put [identity] in.
  SyncCase? caseOf(SaveIdentity identity) => decisionOf(identity)?.syncCase;

  /// The plan's action for [identity] with no choice.
  SyncAction? actionOf(SaveIdentity identity) => decisionOf(identity)?.action;

  /// What the run did with [identity].
  SaveRunResult? operator [](SaveIdentity identity) => result[identity];

  SaveRunOutcome? outcomeOf(SaveIdentity identity) => result[identity]?.outcome;

  List<SaveRunNote> notesOf(SaveIdentity identity) =>
      result[identity]?.notes ?? const [];

  /// Whether the bell rang for [identity].
  bool bellOf(SaveIdentity identity) => result[identity]?.bell ?? false;

  @override
  String toString() => '$plan → $result';
}

/// One simulated device: its own folder, record store, kept copies,
/// transport and connection, and the engine's planner and runner over them.
/// Each step plans at its moment, then runs the plan; a launch's
/// [GamePassResult.launchSynced] is carried into the return that follows.
abstract class ScenarioDevice {
  ScenarioDevice({
    required this.name,
    required this.root,
    required this.transport,
    required this.connection,
    required this.places,
    required this.game,
    List<SaveGame>? library,
    p.Context? context,
    this.clock,
  }) : library = library ?? [game],
       _context = context ?? p.posix {
    layout = ScenarioLayout(root, this.library, context: _context);
  }

  final String name;

  /// The emulator's folder on this device.
  final String root;

  SaveTransport transport;
  SyncConnection connection;
  ServerPlaces places;

  /// The game launched, closed and swept.
  SaveGame game;

  /// Every library game of the system, the launched one included.
  final List<SaveGame> library;
  late final ScenarioLayout layout;
  final p.Context _context;

  /// What the clocks of the plan and the run read; now when null.
  final DateTime Function()? clock;

  /// The device's record. [forgetRecords] gives it a fresh one.
  ScenarioStore store = newScenarioStore();

  /// What the last launch synced, for the return that follows.
  Set<SaveIdentity> launchSynced = const {};

  /// Where the versions this device's emulator writes are recorded, when
  /// set.
  SaveVersions? versions;

  LocalFileFacts get files;
  KeptCopyWriter get copies;
  SaveDisk get disk;

  /// The path of [relative] under [root].
  String path(String relative) =>
      _context.joinAll([root, ...relative.split('/')]);

  /// The emulator writes [bytes] at [relative]: a version made from what
  /// the file held (a side file or a kept copy is none).
  Future<void> play(String relative, List<int> bytes) async {
    if (!kept.isKeptCopyPath(relative)) {
      versions?.add(bytes, parent: await bytesAt(relative));
    }
    await writeFile(relative, bytes);
  }

  /// Writes [bytes] at [relative], as [play] does, recording nothing.
  Future<void> writeFile(String relative, List<int> bytes);

  /// The file at [relative] goes.
  Future<void> remove(String relative);

  /// The bytes of the file at [relative], or null.
  Future<List<int>?> bytesAt(String relative);

  /// Every kept copy on this device, by its path.
  Future<Map<String, List<int>>> keptCopies();

  /// Every file the device holds outside its kept copies, by its path.
  Future<Map<String, List<int>>> filesHeld();

  /// Everything this device holds: its files and its kept copies.
  Future<List<List<int>>> held() async => [
    ...(await filesHeld()).values,
    ...(await keptCopies()).values,
  ];

  /// The kept copies of the save at [relative], by their path.
  Future<Map<String, List<int>>> copiesOf(String relative) async {
    final save = path(relative);
    return {
      for (final e in (await keptCopies()).entries)
        if (kept.parseKeptCopyPath(e.key)?.savePath == save) e.key: e.value,
    };
  }

  /// The copy of [relative] in the before-download slot, which the next
  /// download replaces, or null.
  Future<List<int>?> slotOf(String relative) async {
    final copies = await keptCopies();
    final save = path(relative);
    return copies[kept.rommLocalSlotPath(save)] ??
        copies['$save${kept.keptCopyEnding}'];
  }

  /// The copies of [relative] that are never tidied away (case 8a's).
  Future<List<List<int>>> neverTidiedOf(String relative) async => [
    for (final e in (await copiesOf(relative)).entries)
      if (kept.parseKeptCopyPath(e.key)?.firstSync ?? false) e.value,
  ];

  GamePassTarget get target => GamePassTarget(
    system: game.system,
    game: game.key,
    library: library,
    places: places,
    layout: layout,
  );

  GamePassPlanner get planner => GamePassPlanner(
    transport: transport,
    store: store,
    files: files,
    connection: connection,
    clock: clock,
  );

  GamePassRunner get runner => GamePassRunner(
    transport: transport,
    store: store,
    files: files,
    connection: connection,
    copies: copies,
    disk: disk,
    clock: clock,
  );

  Future<ScenarioStep> _step(
    SyncMoment moment, {
    PlayerChoice choice = PlayerChoice.none,
    Set<SaveIdentity> launchSynced = const {},
    SyncDeadline? deadline,
  }) async {
    final target = this.target;
    final plan = await planner.plan(
      target,
      moment,
      launchSynced: launchSynced,
      deadline: deadline,
    );
    final result = await runner.run(
      plan,
      moment,
      target: target,
      choice: choice,
      launchSynced: launchSynced,
      deadline: deadline,
    );
    return ScenarioStep(plan, result);
  }

  /// The game launches: plans and runs at [SyncMoment.launch], with the
  /// player's [choice] when the dialog asks.
  Future<ScenarioStep> launch({
    PlayerChoice choice = PlayerChoice.none,
    SyncDeadline? deadline,
  }) async {
    final step = await _step(
      SyncMoment.launch,
      choice: choice,
      deadline: deadline,
    );
    launchSynced = step.result.launchSynced;
    return step;
  }

  /// The game returns or closes, with what the launch before synced.
  Future<ScenarioStep> close() async {
    final synced = launchSynced;
    launchSynced = const {};
    return _step(SyncMoment.returnOrClose, launchSynced: synced);
  }

  /// The retry sweep.
  Future<ScenarioStep> sweep() => _step(SyncMoment.sweep);

  /// The record is lost (a downgrade recreates the database): a fresh
  /// store. Files and kept copies stay.
  void forgetRecords() => store = newScenarioStore();
}

/// A [ScenarioDevice] on simulated files ([RunFileFacts]), with kept copies
/// in memory ([FakeKeptCopies]) and [FakeSaveDisk].
class SimulatedDevice extends ScenarioDevice {
  SimulatedDevice({
    required super.name,
    required super.transport,
    required super.connection,
    required super.places,
    required super.game,
    super.library,
    super.root = '/games/retroarch',
  }) : super(clock: () => DateTime.utc(2026, 12, 19, 12)) {
    fakeFiles.makeFolder(root);
    final uploads = Directory.systemTemp.createTempSync('neo342-uploads-');
    addTearDown(() => uploads.delete(recursive: true));
    fakeDisk = FakeSaveDisk(fakeFiles, fakeCopies, uploads);
  }

  /// A device on [server], of [kind], with a transport of its own.
  factory SimulatedDevice.on(
    FakeSaveServer server,
    ServerKind kind, {
    required String name,
    required ServerPlaces places,
    required SaveGame game,
    List<SaveGame>? library,
    SaveVersions? versions,
  }) => SimulatedDevice(
    name: name,
    transport: ScenarioTransport(server, device: name),
    connection: kind.connection,
    places: places,
    game: game,
    library: library,
  )..versions = versions;

  final fakeFiles = RunFileFacts();
  final fakeCopies = FakeKeptCopies();
  late final FakeSaveDisk fakeDisk;

  /// The transport, when it is the scenarios' own.
  ScenarioTransport get fakeTransport => transport as ScenarioTransport;

  @override
  LocalFileFacts get files => fakeFiles;

  @override
  KeptCopyWriter get copies => fakeCopies;

  @override
  SaveDisk get disk => fakeDisk;

  @override
  Future<void> writeFile(String relative, List<int> bytes) async =>
      fakeFiles.write(path(relative), bytes);

  @override
  Future<void> remove(String relative) async =>
      fakeFiles.delete(path(relative));

  @override
  Future<List<int>?> bytesAt(String relative) =>
      fakeFiles.bytesOf(path(relative));

  @override
  Future<Map<String, List<int>>> keptCopies() async => {
    for (final e in fakeCopies.copies.entries) e.key: List.of(e.value),
  };

  // The fake's copies are named `<save>.<what>-<n>.neosync.bak`, and its
  // slot as RomM's.
  @override
  Future<Map<String, List<int>>> copiesOf(String relative) async {
    final save = path(relative);
    return {
      for (final e in fakeCopies.copies.entries)
        if (e.key.startsWith('$save.')) e.key: List.of(e.value),
    };
  }

  @override
  Future<List<int>?> slotOf(String relative) async =>
      fakeCopies.copies[kept.rommLocalSlotPath(path(relative))];

  @override
  Future<List<List<int>>> neverTidiedOf(String relative) async => [
    for (final e in (await copiesOf(relative)).entries)
      if (e.key.contains('.first-')) e.value,
  ];

  /// The server's copies of [relative] kept before an upload.
  Future<List<List<int>>> serverCopiesOf(String relative) async => [
    for (final e in (await copiesOf(relative)).entries)
      if (e.key.contains('.cloud-')) e.value,
  ];

  /// This device's copies of [relative] kept before the server's was
  /// chosen.
  Future<List<List<int>>> deviceCopiesOf(String relative) async => [
    for (final e in (await copiesOf(relative)).entries)
      if (e.key.contains('.local-')) e.value,
  ];

  @override
  Future<Map<String, List<int>>> filesHeld() async {
    final scan = await fakeFiles.scan('/');
    final held = <String, List<int>>{};
    for (final file in scan.files) {
      final bytes = await fakeFiles.bytesOf(file.path);
      if (bytes != null) held[file.path] = bytes;
    }
    return held;
  }
}

/// A [ScenarioDevice] on a real folder: [IoLocalFileFacts] with no settle
/// wait, [IoSaveDisk], and the real kept-copy writer of its provider, so
/// kept copies are written beside the save and tidied for real.
class DiskDevice extends ScenarioDevice {
  DiskDevice({
    required super.name,
    required super.root,
    required super.transport,
    required super.connection,
    required super.places,
    required super.game,
    required this.copies,
    super.library,
  }) : super(context: p.context) {
    Directory(root).createSync(recursive: true);
  }

  @override
  final KeptCopyWriter copies;

  @override
  final LocalFileFacts files = IoLocalFileFacts(wait: (_) async {});

  @override
  final SaveDisk disk = const IoSaveDisk();

  @override
  Future<void> writeFile(String relative, List<int> bytes) async {
    final file = File(path(relative));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  @override
  Future<void> remove(String relative) => File(path(relative)).delete();

  @override
  Future<List<int>?> bytesAt(String relative) async {
    final file = File(path(relative));
    return await file.exists() ? file.readAsBytes() : null;
  }

  Future<Map<String, List<int>>> _all() async => {
    await for (final e in Directory(root).list(recursive: true))
      if (e is File) e.path: await e.readAsBytes(),
  };

  @override
  Future<Map<String, List<int>>> keptCopies() async => {
    for (final e in (await _all()).entries)
      if (kept.isKeptCopyPath(e.key)) e.key: e.value,
  };

  @override
  Future<Map<String, List<int>>> filesHeld() async => {
    for (final e in (await _all()).entries)
      if (!kept.isKeptCopyPath(e.key)) e.key: e.value,
  };
}

/// Writes what [device]'s engine records after a write of its own that
/// answered written with [facts]: the step the scenario plays out inside
/// another device's race window, where no second pass can run.
Future<void> recordWritten(
  ScenarioDevice device,
  String relative,
  SaveIdentity identity,
  RemoteSave facts,
) async {
  final found = await device.store.createItem(device.path(relative));
  final item = (found as SyncItemOne).item;
  await device.store.setIdentity(item.id, identity);
  final time = facts.serverTime!.millisecondsSinceEpoch;
  await device.store.saveRemote(
    device.connection,
    SyncRemote(
      itemId: item.id,
      provider: device.connection.provider,
      scope: device.connection.scopeKey,
      serverId: facts.id,
      baseRevision: facts.revision,
      baseHash: facts.hash,
      serverTime: time,
      state: SyncRecordState.synced.stored,
      syncedFileTime: 1,
      syncedFileSize: facts.size,
      syncedCloudTime: time,
    ),
  );
}

/// Writes what the old provider code (or the copy of its records) leaves for
/// a save of [device] in sync with [row]: an item with no identity, and a
/// remote that names no server row and has no state. NeoSync's holds the
/// revision, and RomM's the server's time.
Future<void> recordByOldCode(
  SimulatedDevice device,
  String relative,
  FakeSaveRow row,
) async {
  final found = await device.store.createItem(device.path(relative));
  final time = row.serverTime.millisecondsSinceEpoch;
  final romm = device.connection.provider == SyncRemote.romm;
  await device.store.saveRemote(
    device.connection,
    SyncRemote(
      itemId: (found as SyncItemOne).item.id,
      provider: device.connection.provider,
      scope: device.connection.scopeKey,
      baseRevision: romm ? null : row.revision,
      baseHash: FakeSaveServer.hashOf(row.bytes),
      serverTime: romm ? time : null,
      syncedFileTime: 1,
      syncedFileSize: row.bytes.length,
      syncedCloudTime: time,
    ),
  );
}

/// Asserts that no save version was lost: every version of [versions] that
/// no later version was made from ([SaveVersions.withoutDescendant]) is
/// still held somewhere: a device's file, a kept copy on some device, a row
/// of one of [servers], or one of [elsewhere] (a server that is no
/// [FakeSaveServer]). A version is exempt only when a later version was
/// built on it, or when it is one of [exempt]: versions a decided limit lets
/// go, which must then be held nowhere, so the limit is shown to apply.
Future<void> expectNoSaveLost(
  SaveVersions versions, {
  Iterable<ScenarioDevice> devices = const [],
  Iterable<FakeSaveServer> servers = const [],
  Iterable<List<int>> elsewhere = const [],
  Iterable<List<int>> exempt = const [],
}) async {
  final held = <String>{
    for (final device in devices)
      for (final bytes in await device.held()) FakeSaveServer.hashOf(bytes),
    for (final server in servers)
      for (final row in server.rows) FakeSaveServer.hashOf(row.bytes),
    for (final bytes in elsewhere) FakeSaveServer.hashOf(bytes),
  };
  expect(versions.all, isNotEmpty);
  expect(versions.strayUploads, 0, reason: 'An upload sent no version');
  final let = {for (final v in exempt) FakeSaveServer.hashOf(v)};
  for (final hash in let) {
    expect(held.contains(hash), isFalse, reason: 'An exempt version is held');
  }
  for (final version in versions.withoutDescendant) {
    if (let.contains(FakeSaveServer.hashOf(version))) continue;
    expect(
      held.contains(FakeSaveServer.hashOf(version)),
      isTrue,
      reason:
          'The save version "${String.fromCharCodes(version.take(40))}" '
          'is held nowhere: lost',
    );
  }
}
