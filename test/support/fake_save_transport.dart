import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:neostation/utils/safe_path.dart';

/// A [SaveTransport] call a test can make fail: [FakeFailures.failNext]
/// for the fake, a harness of the contract suite for any transport. A game's
/// listing reads its saves and its states apart, so each can fail alone.
enum TransportCall {
  listGameSaves,
  listGameStates,
  listAllSaves,
  fetch,
  create,
  update,
  delete,
}

/// What a server does with a create of a name it already holds, when the
/// name appears after the transport has checked for it.
enum CreateOverExisting {
  /// Refuses, as a server with revisions refuses a base of "nothing".
  refuse,

  /// Writes over the row in place, as RomM's state `POST` does.
  overwrite,

  /// Adds another row with the same name, as RomM's slotted save `POST`
  /// adds a dated version.
  dated,
}

/// One save or state held by a [FakeSaveServer].
class FakeSaveRow {
  FakeSaveRow({
    required this.id,
    required this.game,
    required this.kind,
    required this.name,
    required this.bytes,
    required this.revision,
    required this.serverTime,
    required this.device,
    this.pathHint,
  });

  final String id;
  final RemoteGameRef game;
  final RemoteSaveKind kind;
  final String name;
  List<int> bytes;
  int revision;
  DateTime serverTime;
  String device;
  final String? pathHint;

  /// What a fetch receives instead of [bytes], when set: a transfer cut
  /// short, or one that sends more than the row holds.
  List<int>? servedBytes;
}

/// An in-memory save server that several [FakeSaveTransport]s, one per
/// simulated device, share.
///
/// Every write moves the row's server time on by a second, and its revision
/// on by one when the server keeps [revisions]. Ids are numbered per kind,
/// so a save and a state can share one, as on RomM. A game it doesn't know
/// (never seeded or added, or removed) is not found.
///
/// The modes let it play a server with revisions (the defaults), one like
/// RomM (`revisions: false`, `hashesStates: false`, saves that add a dated
/// version over an existing name and states that are written over), or one
/// like NeoSync (`knowsGames: false`, `listsKindsApart: false`,
/// `deletesCheckedLikeWrites: false`).
class FakeSaveServer {
  FakeSaveServer({
    DateTime? start,
    this.hashesStates = true,
    this.revisions = true,
    this.savesOverExisting = CreateOverExisting.refuse,
    this.statesOverExisting = CreateOverExisting.refuse,
    this.knowsGames = true,
    this.listsKindsApart = true,
    this.deletesCheckedLikeWrites = true,
  }) : _clock = start ?? DateTime.utc(2026, 1, 1, 12);

  /// Whether it knows games. Without, a game it was never told of lists as
  /// complete and empty, and any game takes a create.
  final bool knowsGames;

  /// Whether a game's saves and states are listed apart. Without, a failure
  /// queued for either kind fails the whole listing.
  final bool listsKindsApart;

  /// Whether a delete is checked as a write is: with [revisions], again by
  /// the server as it deletes. Without, the server deletes whatever it is
  /// asked to, after the transport's own check.
  final bool deletesCheckedLikeWrites;

  /// Whether listed states carry a hash. A server like RomM computes none.
  final bool hashesStates;

  /// Whether rows carry revisions and the server checks a write's base
  /// itself, at the moment it writes (and names the version a download
  /// sends). Without them the server writes whatever it is sent, and only
  /// the transport's check beforehand stands between a device and another's
  /// write.
  final bool revisions;

  /// What a create of a save name the server already holds does, when the
  /// name appeared after the transport's check.
  final CreateOverExisting savesOverExisting;

  /// The same, for a state.
  final CreateOverExisting statesOverExisting;

  /// What a create of [kind] over an existing name does.
  CreateOverExisting overExisting(RemoteSaveKind kind) =>
      kind == RemoteSaveKind.save ? savesOverExisting : statesOverExisting;

  /// The rows, in creation order.
  final List<FakeSaveRow> rows = [];

  /// What the server files saves under.
  final Set<RemoteGameRef> games = {};

  /// Runs once, inside the next write or delete, after the transport's check
  /// and before the server acts: another device acting in the race window.
  void Function()? beforeNextWrite;

  final Map<RemoteSaveKind, int> _nextId = {};
  DateTime _clock;

  DateTime _tick() => _clock = _clock.add(const Duration(seconds: 1));

  /// MD5 hex of [bytes], the hash this server reports.
  static String hashOf(List<int> bytes) => md5.convert(bytes).toString();

  /// Adds [game], with nothing saved yet.
  void addGame(RemoteGameRef game) => games.add(game);

  /// Removes [game] and everything saved under it.
  void removeGame(RemoteGameRef game) {
    games.remove(game);
    rows.removeWhere((r) => r.game == game);
  }

  /// The row of [kind] with [id], or null.
  FakeSaveRow? find(RemoteSaveKind kind, String id) {
    for (final row in rows) {
      if (row.kind == kind && row.id == id) return row;
    }
    return null;
  }

  /// Plants a row as if [device] had written it. [name] is not checked: a
  /// server can hold any name.
  FakeSaveRow seed(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes, {
    String device = 'seed',
    String? pathHint,
  }) {
    final next = (_nextId[kind] ?? 0) + 1;
    _nextId[kind] = next;
    final row = FakeSaveRow(
      id: '$next',
      game: game,
      kind: kind,
      name: name,
      bytes: List.of(bytes),
      revision: 1,
      serverTime: _tick(),
      device: device,
      pathHint: pathHint,
    );
    games.add(game);
    rows.add(row);
    return row;
  }

  /// The facts of [row], as a listing gives them.
  RemoteSave factsOf(FakeSaveRow row) => RemoteSave(
    id: row.id,
    kind: row.kind,
    name: row.name,
    size: row.bytes.length,
    serverTime: row.serverTime,
    hash: row.kind == RemoteSaveKind.state && !hashesStates
        ? null
        : hashOf(row.bytes),
    revision: revisions ? row.revision : null,
    device: row.device,
    pathHint: row.pathHint,
    game: row.game,
  );

  /// Writes [bytes] over [row], as [device] would.
  void write(FakeSaveRow row, List<int> bytes, {String device = 'other'}) {
    row
      ..bytes = List.of(bytes)
      ..servedBytes = null
      ..revision += 1
      ..serverTime = _tick()
      ..device = device;
  }

  void _raceWindow() {
    final hook = beforeNextWrite;
    beforeNextWrite = null;
    hook?.call();
  }
}

/// Failures queued for the next calls of one or more [FakeSaveTransport]s.
class FakeFailures {
  final Map<TransportCall, List<SaveTransportFailure>> _queued = {};

  /// Makes the next [call] fail with [failure] (a network failure when not
  /// given).
  void failNext(TransportCall call, [SaveTransportFailure? failure]) =>
      (_queued[call] ??= []).add(
        failure ??
            const SaveTransportFailure(
              SaveTransportFailureReason.network,
              'injected',
            ),
      );

  SaveTransportFailure? _take(TransportCall call) {
    final queued = _queued[call];
    if (queued == null || queued.isEmpty) return null;
    return queued.removeAt(0);
  }
}

/// One device's [SaveTransport] onto a [FakeSaveServer].
///
/// Tests steer it with [failures] (one call fails with a given failure; pass
/// one [FakeFailures] to several devices to share the queue) and
/// [listingLimit] (each kind of a listing holds at most that many rows, and
/// is incomplete when rows were left out).
///
/// Like a real transport it checks before it writes: an update or delete of
/// a row that moved on ([RemoteSave.movedOnFrom]) is stale, of a row that is
/// gone missing, and a create of a name the game already has is stale. What
/// happens when another device acts after that check is the server's mode.
/// Rows whose names are unsafe or kept copies are left out of listings. An
/// unsafe name makes its kind incomplete; a kept copy (safely named) doesn't,
/// since it is never a save.
class FakeSaveTransport implements SaveTransport {
  FakeSaveTransport(
    this.server, {
    required this.device,
    FakeFailures? failures,
    SaveTransportCapabilities? capabilities,
  }) : failures = failures ?? FakeFailures(),
       capabilities =
           capabilities ??
           SaveTransportCapabilities(
             needsLinking: false,
             hasQuota: false,
             canDelete: true,
             hasRevisions: server.revisions,
             hasStateHashes: server.hashesStates,
             knowsGames: server.knowsGames,
             listsKindsApart: server.listsKindsApart,
             deletesCheckedLikeWrites: server.deletesCheckedLikeWrites,
           );

  final FakeSaveServer server;

  /// This device's name, recorded on every row it writes.
  final String device;

  /// The failures this device's calls take from.
  final FakeFailures failures;

  @override
  final SaveTransportCapabilities capabilities;

  /// When set, each kind of a listing holds at most this many rows and is
  /// incomplete when it had to leave any out.
  int? listingLimit;

  /// Every call made, in order.
  final List<TransportCall> calls = [];

  /// Which save each create and update was said to be, in order.
  final List<(TransportCall, SaveIdentity?)> identities = [];

  /// Makes this device's next [call] fail ([FakeFailures.failNext]).
  void failNext(TransportCall call, [SaveTransportFailure? failure]) =>
      failures.failNext(call, failure);

  SaveTransportFailure? _injected(TransportCall call) {
    calls.add(call);
    return failures._take(call);
  }

  static bool _listable(FakeSaveRow row) => isSafeFileName(row.name);

  /// The listable rows of [kind] among [rows], and whether that is all of
  /// them.
  (List<RemoteSave>, bool) _kind(
    Iterable<FakeSaveRow> rows,
    RemoteSaveKind kind,
  ) {
    // A kept copy with a safe name is never a save: it is left out at no cost
    // to completeness. Any other row left out makes the kind incomplete.
    final ofKind = rows
        .where((r) => r.kind == kind)
        .where((r) => !(isSafeFileName(r.name) && isKeptCopyPath(r.name)))
        .toList();
    var shown = ofKind.where(_listable).toList();
    var complete = shown.length == ofKind.length;
    final limit = listingLimit;
    if (limit != null && shown.length > limit) {
      shown = shown.take(limit).toList();
      complete = false;
    }
    return (shown.map(server.factsOf).toList(), complete);
  }

  static const _gameGone = SaveTransportFailure(
    SaveTransportFailureReason.notFound,
    'no such game',
    statusCode: 404,
  );

  @override
  Future<RemoteListing> listGame(RemoteGameRef game) async {
    final saves = <RemoteSave>[];
    final complete = <RemoteSaveKind>{};
    final failures = <RemoteSaveKind, SaveTransportFailure>{};
    // As RomM: a game the server no longer has lists as nothing, and a
    // listing that read nothing then asks for the game, which is gone. (The
    // fake can't fail that question itself.)
    final gone = server.knowsGames && !server.games.contains(game);
    if (!server.listsKindsApart) {
      // One request lists both kinds: a failure queued for either fails it.
      final failure =
          _injected(TransportCall.listGameSaves) ??
          _injected(TransportCall.listGameStates);
      if (failure != null) throw failure;
    }
    for (final (kind, call) in const [
      (RemoteSaveKind.save, TransportCall.listGameSaves),
      (RemoteSaveKind.state, TransportCall.listGameStates),
    ]) {
      final failure = server.listsKindsApart ? _injected(call) : null;
      if (failure != null) {
        failures[kind] = failure;
        continue;
      }
      if (gone) continue;
      final (rows, whole) = _kind(
        server.rows.where((r) => r.game == game),
        kind,
      );
      saves.addAll(rows);
      if (whole) complete.add(kind);
    }
    if (failures.length == 2) throw mostActionable(failures.values);
    if (gone) throw _gameGone;
    return RemoteListing(saves, complete: complete, failures: failures);
  }

  @override
  Future<RemoteListing> listAllSaves() async {
    final failure = _injected(TransportCall.listAllSaves);
    if (failure != null) throw failure;
    final (rows, whole) = _kind(server.rows, RemoteSaveKind.save);
    return RemoteListing(rows, complete: {if (whole) RemoteSaveKind.save});
  }

  @override
  Future<RemoteFetch> fetch(RemoteSave save) async {
    final failure = _injected(TransportCall.fetch);
    if (failure != null) throw failure;
    final row = server.find(save.kind, save.id);
    if (row == null) {
      throw const SaveTransportFailure(
        SaveTransportFailureReason.notFound,
        'no such row',
        statusCode: 404,
      );
    }
    final current = server.factsOf(row);
    // With revisions the download names the version it sends; without, the
    // bytes may only be given under the caller's facts while those hold.
    if (!server.revisions && current.movedOnFrom(save)) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.stale,
        '${save.kind.name} ${save.id} moved on',
      );
    }
    final bytes = row.servedBytes ?? row.bytes;
    if (bytes.length != current.size) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.damaged,
        'fetched ${bytes.length} of ${current.size} bytes',
      );
    }
    return RemoteFetch(
      Uint8List.fromList(bytes),
      server.revisions ? current : save,
    );
  }

  /// The newest row of [game]'s [kind] named [name] (by server time, then
  /// id), or null.
  FakeSaveRow? _named(RemoteGameRef game, RemoteSaveKind kind, String name) {
    FakeSaveRow? found;
    for (final row in server.rows) {
      if (row.game != game || row.kind != kind || row.name != name) continue;
      if (found == null ||
          row.serverTime.isAfter(found.serverTime) ||
          (row.serverTime.isAtSameMomentAs(found.serverTime) &&
              int.parse(row.id) > int.parse(found.id))) {
        found = row;
      }
    }
    return found;
  }

  Future<List<int>?> _read(File file) async {
    try {
      return await file.readAsBytes();
    } on FileSystemException {
      return null;
    }
  }

  static const _unreadable = SaveWriteFailed(
    SaveTransportFailure(SaveTransportFailureReason.localFile, 'unreadable'),
  );

  @override
  Future<SaveWriteResult> create(
    RemoteGameRef game,
    RemoteSaveKind kind,
    File file, {
    String? pathHint,
    SaveCreateMetadata? metadata,
    SaveIdentity? identity,
  }) async {
    identities.add((TransportCall.create, identity));
    final failure = _injected(TransportCall.create);
    if (failure != null) return SaveWriteFailed(failure);
    final bytes = await _read(file);
    if (bytes == null) return _unreadable;
    if (server.knowsGames && !server.games.contains(game)) {
      return const SaveWriteFailed(_gameGone);
    }
    final name = p.basename(file.path);
    final existing = _named(game, kind, name);
    if (existing != null) return SaveWriteStale(server.factsOf(existing));

    server._raceWindow();
    final appeared = _named(game, kind, name);
    if (appeared != null) {
      switch (server.overExisting(kind)) {
        case CreateOverExisting.refuse:
          return SaveWriteStale(server.factsOf(appeared));
        case CreateOverExisting.overwrite:
          server.write(appeared, bytes, device: device);
          return SaveWritten(server.factsOf(appeared));
        case CreateOverExisting.dated:
          break;
      }
    }
    final row = server.seed(
      game,
      kind,
      name,
      bytes,
      device: device,
      pathHint: pathHint,
    );
    return SaveWritten(server.factsOf(row));
  }

  @override
  Future<SaveWriteResult> update(
    RemoteSave base,
    File file, {
    SaveIdentity? identity,
  }) async {
    identities.add((TransportCall.update, identity));
    final failure = _injected(TransportCall.update);
    if (failure != null) return SaveWriteFailed(failure);
    final bytes = await _read(file);
    if (bytes == null) return _unreadable;
    final row = server.find(base.kind, base.id);
    if (row == null) return const SaveWriteMissing();
    final current = server.factsOf(row);
    if (current.movedOnFrom(base)) return SaveWriteStale(current);

    server._raceWindow();
    if (server.find(base.kind, base.id) == null) {
      return const SaveWriteMissing();
    }
    // A server with revisions checks the base again as it writes.
    if (server.revisions && server.factsOf(row).movedOnFrom(base)) {
      return SaveWriteStale(server.factsOf(row));
    }
    server.write(row, bytes, device: device);
    return SaveWritten(server.factsOf(row));
  }

  @override
  Future<SaveDeleteResult> delete(RemoteSave save) async {
    final failure = _injected(TransportCall.delete);
    if (failure != null) return SaveDeleteFailed(failure);
    final row = server.find(save.kind, save.id);
    if (row == null) return const SaveDeleteMissing();
    final current = server.factsOf(row);
    if (current.movedOnFrom(save)) return SaveDeleteStale(current);

    server._raceWindow();
    if (server.find(save.kind, save.id) == null) {
      return const SaveDeleteMissing();
    }
    // A server with revisions checks the base again as it deletes, unless
    // it deletes whatever it is asked to.
    if (server.revisions &&
        server.deletesCheckedLikeWrites &&
        server.factsOf(row).movedOnFrom(save)) {
      return SaveDeleteStale(server.factsOf(row));
    }
    server.rows.remove(row);
    return const SaveDeleted();
  }
}
