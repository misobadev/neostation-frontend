import 'package:neostation/models/sync_models.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';

import 'fake_local_file_facts.dart';
import 'fake_save_transport.dart';

/// A [FakeSaveServer] that can report a row's hash as something other than
/// the MD5 of its bytes, as RomM does for a zipped save (it hashes the
/// archive entry by entry). Listings and fetches alike see that hash.
class EnginePassServer extends FakeSaveServer {
  EnginePassServer({
    super.hashesStates,
    super.revisions,
    super.savesOverExisting,
    super.statesOverExisting,
  });

  /// The hash to report for a row, by its kind and name.
  final Map<(RemoteSaveKind, String), String> reportedHashes = {};

  @override
  RemoteSave factsOf(FakeSaveRow row) {
    final facts = super.factsOf(row);
    final reported = reportedHashes[(row.kind, row.name)];
    if (reported == null) return facts;
    return RemoteSave(
      id: facts.id,
      kind: facts.kind,
      name: facts.name,
      size: facts.size,
      serverTime: facts.serverTime,
      hash: reported,
      revision: facts.revision,
      device: facts.device,
      pathHint: facts.pathHint,
      game: facts.game,
      location: facts.location,
    );
  }
}

/// A [FakeSaveTransport] with hooks for the plan's tests: rows a transport
/// failed to leave out ([extraRows], listed as if the kind were complete),
/// a hook after each game listing and one before each fetch.
class EnginePassTransport extends FakeSaveTransport {
  EnginePassTransport(super.server, {required super.device, super.failures});

  /// Added to every game listing, the listing's completeness kept.
  final List<RemoteSave> extraRows = [];

  /// Added to the listing of one place only, the same way.
  final Map<RemoteGameRef, List<RemoteSave>> extraRowsAt = {};

  /// Added to the listing of all saves, the same way.
  final List<RemoteSave> extraAllSaves = [];

  /// Runs after each game listing has been read.
  void Function()? afterListGame;

  /// Runs before each fetch, before the server is asked.
  void Function(RemoteSave save)? beforeFetch;

  @override
  Future<RemoteListing> listGame(RemoteGameRef game) async {
    final listing = await super.listGame(game);
    afterListGame?.call();
    final extra = [...extraRows, ...?extraRowsAt[game]];
    if (extra.isEmpty) return listing;
    return RemoteListing(
      [...listing.saves, ...extra],
      complete: listing.complete,
      failures: listing.failures,
    );
  }

  @override
  Future<RemoteListing> listAllSaves() async {
    final listing = await super.listAllSaves();
    if (extraAllSaves.isEmpty) return listing;
    return RemoteListing(
      [...listing.saves, ...extraAllSaves],
      complete: listing.complete,
      failures: listing.failures,
    );
  }

  @override
  Future<RemoteFetch> fetch(RemoteSave save) {
    beforeFetch?.call(save);
    return super.fetch(save);
  }

  /// Whether any write or delete was asked for.
  bool get wroteAnything => calls.any(
    (c) =>
        c == TransportCall.create ||
        c == TransportCall.update ||
        c == TransportCall.delete,
  );

  int get fetches => calls.where((c) => c == TransportCall.fetch).length;
}

/// [FakeLocalFileFacts] that counts the reads the plan makes.
class CountingFileFacts extends FakeLocalFileFacts {
  CountingFileFacts({super.userName});

  /// How many times each path was hashed.
  final Map<String, int> hashed = {};

  /// Files a scan lists and a check reads, but whose bytes can't be read,
  /// as a file the app may not read on disk: the scan stays complete.
  final Set<String> unhashable = {};

  /// Files deleted as they are hashed: gone between a scan and a hash.
  final Set<String> vanishOnHash = {};

  @override
  Future<FileHash> md5(String path) async {
    hashed[path] = (hashed[path] ?? 0) + 1;
    if (unhashable.contains(path)) return const FileHashUnreadable();
    if (vanishOnHash.remove(path)) delete(path);
    return super.md5(path);
  }

  @override
  Future<String?> stateCore(String path) async =>
      unhashable.contains(path) ? null : super.stateCore(path);

  /// Every file and what it holds, to show nothing changed.
  Future<Map<String, String>> snapshot() async {
    final scan = await super.scan('/');
    return {
      for (final file in scan.files)
        file.path: switch (await super.md5(file.path)) {
          FileHashed(:final md5, :final fileTime) => '$md5@$fileTime',
          _ => file.isLink ? 'link' : 'unreadable',
        },
    };
  }
}

/// A [SyncRecordStore] that reads through to [inner] and fails the test on
/// any write: the plan writes nothing, not even a file check.
class ReadOnlyStore implements SyncRecordStore {
  ReadOnlyStore(this.inner);

  final SyncRecordStore inner;

  /// The reads made, by name.
  final List<String> reads = [];

  Never _wrote(String what) =>
      throw StateError('The plan wrote to the record: $what');

  @override
  Future<SyncItemLookup> findItem(String path) {
    reads.add('findItem');
    return inner.findItem(path);
  }

  @override
  Future<SaveIdentity?> identityOf(int itemId) {
    reads.add('identityOf');
    return inner.identityOf(itemId);
  }

  @override
  Future<Map<SaveIdentity, List<SyncItem>>> itemsOfGame(GameKey game) {
    reads.add('itemsOfGame');
    return inner.itemsOfGame(game);
  }

  @override
  Future<List<SyncItem>> itemsOf(SaveIdentity identity) {
    reads.add('itemsOf');
    return inner.itemsOf(identity);
  }

  @override
  Future<Map<FolderFileIdentity, List<SyncItem>>> itemsOfFolder(
    String emulator,
  ) {
    reads.add('itemsOfFolder');
    return inner.itemsOfFolder(emulator);
  }

  @override
  Future<List<({SyncItem item, SaveIdentity? identity})>> itemsUnder(
    Iterable<String> folders,
  ) {
    reads.add('itemsUnder');
    return inner.itemsUnder(folders);
  }

  @override
  Future<List<({SyncItem item, SyncRemote? remote})>> remotesUnder(
    Iterable<String> folders,
    SyncConnection connection,
  ) {
    reads.add('remotesUnder');
    return inner.remotesUnder(folders, connection);
  }

  @override
  Future<SyncRemote?> remoteOf(int itemId, SyncConnection connection) {
    reads.add('remoteOf');
    return inner.remoteOf(itemId, connection);
  }

  @override
  Future<List<SyncRemote>> otherRemotes(int itemId, SyncConnection connection) {
    reads.add('otherRemotes');
    return inner.otherRemotes(itemId, connection);
  }

  @override
  Future<SyncItemLookup> createItem(String path) => _wrote('createItem');

  @override
  Future<bool> setIdentity(int itemId, SaveIdentity? identity) =>
      _wrote('setIdentity');

  @override
  Future<bool> setFileCheck(
    int itemId, {
    required int? fileTime,
    required int? fileSize,
    required String? fileHash,
  }) => _wrote('setFileCheck');

  @override
  Future<int> saveRemote(SyncConnection connection, SyncRemote remote) =>
      _wrote('saveRemote');

  @override
  Future<RemoteDrop> dropRemote(int itemId, SyncConnection connection) =>
      _wrote('dropRemote');

  @override
  Future<SyncItemMove> moveItem(int itemId, String newPath) =>
      _wrote('moveItem');
}

/// A launch's wait a test runs out at a moment of its choosing.
class SwitchedDeadline extends SyncDeadline {
  SwitchedDeadline() : super(const Duration(hours: 1));

  bool expired = false;

  @override
  bool get isExpired => expired;
}
