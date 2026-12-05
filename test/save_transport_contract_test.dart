import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/engine/romm_save_transport.dart';
import 'package:neostation/sync/engine/save_transport.dart';

import 'support/fake_romm_service.dart';
import 'support/fake_save_transport.dart';
import 'support/save_transport_contract.dart';

/// One contract, every transport: the fake the engine's tests will run on
/// must behave like the real transports, in each server mode it plays, or
/// those tests prove nothing.
void main() {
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
  saveTransportContract('RomM\'s transport', () => _RommHarness());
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
}
