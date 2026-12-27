import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/engine/neosync_save_transport.dart';
import 'package:neostation/sync/engine/romm_save_transport.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_scope.dart';

import 'support/fake_neosync_server.dart';
import 'support/fake_romm_service.dart';
import 'support/fake_save_transport.dart';
import 'support/save_transport_contract.dart';

/// One contract, every transport: the fake the engine's tests will run on
/// must behave like the real transports, in each server mode it plays, or
/// those tests prove nothing.
void main() {
  // NeoSync's service needs the binding, and its token is in the global
  // credential store.
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(FakeNeoSyncServer.signIn);
  tearDown(CredentialStore.debugReset);

  saveTransportContract(
    'the fake transport, on a server with revisions',
    () => _FakeHarness(FakeSaveServer()),
  );
  saveTransportContract(
    'the fake transport, playing RomM (saves add versions, states are '
    'written over)',
    () => _FakeHarness(
      FakeSaveServer(
        revisions: false,
        hashesStates: false,
        savesOverExisting: CreateOverExisting.dated,
        statesOverExisting: CreateOverExisting.overwrite,
      ),
    ),
  );
  saveTransportContract(
    'the fake transport, on a server without revisions whose saves are '
    'written over and states add versions',
    () => _FakeHarness(
      FakeSaveServer(
        revisions: false,
        savesOverExisting: CreateOverExisting.overwrite,
        statesOverExisting: CreateOverExisting.dated,
      ),
    ),
  );
  saveTransportContract(
    'the fake transport, on a server like NeoSync (no games, both kinds in '
    'one listing, deletes unchecked)',
    () => _FakeHarness(
      FakeSaveServer(
        knowsGames: false,
        listsKindsApart: false,
        deletesCheckedLikeWrites: false,
      ),
    ),
  );
  saveTransportContract('RomM\'s transport', () => _RommHarness());
  saveTransportContract('NeoSync\'s transport', () => _NeoSyncHarness());
}

SaveTransportFailure _failure(SaveTransportFailureReason reason) =>
    SaveTransportFailure(reason, 'injected');

class _FakeHarness implements SaveTransportHarness {
  _FakeHarness(this.server) {
    server
      ..addGame(game)
      ..addGame(otherGame);
    a = FakeSaveTransport(server, device: 'A', failures: failures);
    b = FakeSaveTransport(server, device: 'B', failures: failures);
  }

  final FakeSaveServer server;

  /// One queue for both devices, as one RomM server's failures are.
  final FakeFailures failures = FakeFailures();
  late final FakeSaveTransport a;
  late final FakeSaveTransport b;

  @override
  SaveTransport get deviceA => a;

  @override
  SaveTransport get deviceB => b;

  @override
  RemoteGameRef get game => const RommGameRef(1);

  @override
  RemoteGameRef get otherGame => const SharedSystemRef('ps2');

  @override
  void failNext(
    TransportCall call, {
    SaveTransportFailureReason reason = SaveTransportFailureReason.network,
  }) => failures.failNext(call, _failure(reason));

  @override
  void plant(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  ) => server.seed(game, kind, name, bytes);

  @override
  void cutShort(RemoteSave save) {
    final row = server.find(save.kind, save.id)!;
    row.servedBytes = row.bytes.sublist(0, row.bytes.length - 1);
  }

  @override
  void overServe(RemoteSave save) {
    final row = server.find(save.kind, save.id)!;
    row.servedBytes = [...row.bytes, 0];
  }

  @override
  void removeGame(RemoteGameRef game) => server.removeGame(game);

  @override
  void raceBeforeNextWrite(void Function() action) =>
      server.beforeNextWrite = action;

  @override
  void serverWrite(RemoteSave row, List<int> bytes) =>
      server.write(server.find(row.kind, row.id)!, bytes);

  @override
  void serverCreate(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  ) => server.seed(game, kind, name, bytes, device: 'other');

  @override
  void serverDelete(RemoteSave row) =>
      server.rows.remove(server.find(row.kind, row.id));

  @override
  CreateOverExisting overExisting(RemoteSaveKind kind) =>
      server.overExisting(kind);

  @override
  RemoteGameRef placeOf(RemoteGameRef game, RemoteSaveKind kind) => game;

  @override
  String? pathHintFor(RemoteGameRef game, String name) => null;
}

/// RomM's transport on two devices over one fake RomM server.
class _RommHarness implements SaveTransportHarness {
  _RommHarness() {
    service
      ..addRom(7)
      ..addRom(8);
  }

  final FakeRommService service = FakeRommService();
  late final RommSaveTransport a = RommSaveTransport(service);
  late final RommSaveTransport b = RommSaveTransport(service);

  @override
  SaveTransport get deviceA => a;

  @override
  SaveTransport get deviceB => b;

  @override
  RemoteGameRef get game => const RommGameRef(7);

  @override
  RemoteGameRef get otherGame => const RommGameRef(8);

  static int _romId(RemoteGameRef game) => (game as RommGameRef).romId;

  static bool _isState(RemoteSave row) => row.kind == RemoteSaveKind.state;

  @override
  void failNext(
    TransportCall call, {
    SaveTransportFailureReason reason = SaveTransportFailureReason.network,
  }) {
    final error = switch (reason) {
      SaveTransportFailureReason.network => RommException(
        'Cannot reach server: injected',
        kind: RommFailure.unreachable,
      ),
      SaveTransportFailureReason.auth => RommException(
        'Request failed (401)',
        statusCode: 401,
      ),
      _ => RommException('Request failed (500)', statusCode: 500),
    };
    final rommCall = switch (call) {
      TransportCall.listGameSaves => RommCall.listSaves,
      TransportCall.listGameStates => RommCall.listStates,
      TransportCall.listAllSaves => RommCall.listAllSaves,
      TransportCall.fetch => RommCall.downloadAssetByPath,
      TransportCall.create => RommCall.uploadSave,
      TransportCall.update => RommCall.updateSave,
      TransportCall.delete => RommCall.deleteSaves,
    };
    service.failNext(rommCall, error);
  }

  @override
  void plant(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  ) {
    kind == RemoteSaveKind.save
        ? service.seedSave(_romId(game), name, bytes)
        : service.seedState(_romId(game), name, bytes);
  }

  @override
  void cutShort(RemoteSave save) {
    final bytes = service.contentByPath[save.location!]!;
    service.contentByPath[save.location!] = bytes.sublist(0, bytes.length - 1);
  }

  @override
  void overServe(RemoteSave save) {
    final bytes = service.contentByPath[save.location!]!;
    service.contentByPath[save.location!] = [...bytes, 0];
  }

  @override
  void removeGame(RemoteGameRef game) => service.removeRom(_romId(game));

  @override
  void raceBeforeNextWrite(void Function() action) =>
      service.afterNextListing = action;

  @override
  void serverWrite(RemoteSave row, List<int> bytes) =>
      service.rewrite(int.parse(row.id), bytes, isState: _isState(row));

  // As another RomM client creates it: a save into the autosave slot.
  @override
  void serverCreate(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  ) => service.store(
    _romId(game),
    name,
    bytes,
    isState: kind == RemoteSaveKind.state,
    slot: kind == RemoteSaveKind.save ? 'autosave' : null,
  );

  @override
  void serverDelete(RemoteSave row) =>
      service.remove(int.parse(row.id), isState: _isState(row));

  // RomM's `POST`: a slotted save gains a dated version; a state is written
  // over in place.
  @override
  CreateOverExisting overExisting(RemoteSaveKind kind) =>
      kind == RemoteSaveKind.save
      ? CreateOverExisting.dated
      : CreateOverExisting.overwrite;

  @override
  RemoteGameRef placeOf(RemoteGameRef game, RemoteSaveKind kind) => game;

  @override
  String? pathHintFor(RemoteGameRef game, String name) => null;
}

/// NeoSync's transport on two devices: two real [NeoSyncService]s over one
/// fake NeoSync server, signed in to one account.
class _NeoSyncHarness implements SaveTransportHarness {
  _NeoSyncHarness();

  final FakeNeoSyncServer server = FakeNeoSyncServer();
  static final SyncScope account = SyncScope.neoSync(FakeNeoSyncServer.userId);
  late final NeoSyncSaveTransport a = NeoSyncSaveTransport(
    server.serviceFor('A'),
    account: account,
    currentAccount: () async => account,
  );
  late final NeoSyncSaveTransport b = NeoSyncSaveTransport(
    server.serviceFor('B'),
    account: account,
    currentAccount: () async => account,
  );

  @override
  SaveTransport get deviceA => a;

  @override
  SaveTransport get deviceB => b;

  @override
  RemoteGameRef get game =>
      const NeoSyncPlaceRef('save', 'snes', 'retroarch.snes9x');

  @override
  RemoteGameRef get otherGame =>
      const NeoSyncPlaceRef('save', 'gba', 'retroarch.mgba');

  @override
  RemoteGameRef placeOf(RemoteGameRef game, RemoteSaveKind kind) {
    final place = game as NeoSyncPlaceRef;
    return kind == RemoteSaveKind.state
        ? NeoSyncPlaceRef('state', place.system, place.emulator)
        : place;
  }

  // NeoSync keys rows on their path: each game has a folder of its own.
  @override
  String? pathHintFor(RemoteGameRef game, String name) =>
      '${(game as NeoSyncPlaceRef).emulator}/$name';

  @override
  void failNext(
    TransportCall call, {
    SaveTransportFailureReason reason = SaveTransportFailureReason.network,
  }) {
    final fault = switch (reason) {
      SaveTransportFailureReason.network => const FakeNeoSyncFault.network(),
      SaveTransportFailureReason.auth => const FakeNeoSyncFault.answer(401, {
        'error': 'unauthorized',
      }),
      _ => const FakeNeoSyncFault.answer(500, {'error': 'internal'}),
    };
    final endpoint = switch (call) {
      TransportCall.listGameSaves ||
      TransportCall.listGameStates ||
      TransportCall.listAllSaves => 'list',
      TransportCall.fetch => 'download',
      TransportCall.create || TransportCall.update => 'upload',
      TransportCall.delete => 'delete',
    };
    server.failNext(endpoint, fault);
  }

  @override
  void plant(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  ) => server.seed(placeOf(game, kind) as NeoSyncPlaceRef, name, bytes);

  @override
  void cutShort(RemoteSave save) {
    final row = server.rows[save.id]!;
    row.servedBytes = row.bytes.sublist(0, row.bytes.length - 1);
  }

  @override
  void overServe(RemoteSave save) {
    final row = server.rows[save.id]!;
    row.servedBytes = [...row.bytes, 0];
  }

  @override
  void removeGame(RemoteGameRef game) =>
      throw UnsupportedError('NeoSync knows no games');

  @override
  void raceBeforeNextWrite(void Function() action) =>
      server.beforeNextWrite = action;

  @override
  void serverWrite(RemoteSave row, List<int> bytes) =>
      server.write(row.id, bytes);

  @override
  void serverCreate(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  ) => server.seed(
    placeOf(game, kind) as NeoSyncPlaceRef,
    pathHintFor(game, name)!,
    bytes,
  );

  @override
  void serverDelete(RemoteSave row) => server.rows.remove(row.id);

  // NeoSync refuses a new row at a path it holds (revision 0 is stale).
  @override
  CreateOverExisting overExisting(RemoteSaveKind kind) =>
      CreateOverExisting.refuse;
}
