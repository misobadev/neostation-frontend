import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';

import 'engine_scenario_fakes.dart';
import 'fake_save_transport.dart';

/// Why a save the engine has never synced waits.
enum EngineWait {
  /// It met another copy on the server for the first time, with no launch to
  /// settle it.
  conflict(SyncRecordState.conflictWaiting),

  /// Its first upload failed.
  upload(SyncRecordState.uploadWaiting);

  const EngineWait(this.state);

  final SyncRecordState state;
}

/// The remote the save sync engine's own runner records on a server of [kind]
/// for a save it has never synced that waits ([wait]), under
/// [ServerKind.connection]'s account.
///
/// The runner writes to the store in memory, the only one there is until the
/// engine is wired; [putEngineRemote] then puts the remote in the database.
Future<SyncRemote> engineWaitingRemote(ServerKind kind, EngineWait wait) async {
  const place = RommGameRef(1);
  const file = 'saves/Alpha.srm';
  final game = SaveGame(
    system: 'nes',
    romFileName: 'Alpha.nes',
    extensions: const ['nes', 'zip'],
  );
  final identity = GameSaveIdentity(game.key, SaveKind.save, '.srm');
  final server = ScenarioServer.of(kind)..addGame(place);
  final device = SimulatedDevice.on(
    server,
    kind,
    name: 'deck',
    places: ScenarioPlaces([place]),
    game: game,
  );
  await device.play(file, utf8.encode('blank here'));
  switch (wait) {
    case EngineWait.conflict:
      server.seed(
        place,
        RemoteSaveKind.save,
        'Alpha.srm',
        utf8.encode('on the server'),
        device: 'other',
      );
    case EngineWait.upload:
      device.fakeTransport.failNext(TransportCall.create);
  }
  final step = await device.close();
  expect(step.outcomeOf(identity), SaveRunOutcome.waiting);
  final found = await device.store.findItem(device.path(file));
  final remote = await device.store.remoteOf(
    (found as SyncItemOne).item.id,
    device.connection,
  );
  expect(remote!.state, wait.state.stored);
  return remote;
}

/// Writes the engine's [remote] to the database as the record of the file at
/// [path], under [scope] (its own account's when not given), with what the
/// save is. Returns the item's id.
Future<int> putEngineRemote(
  DatabaseAdapter db,
  String path,
  SyncRemote remote, {
  String? scope,
}) async {
  final item = await SyncRecordRepository.findOrCreateItemForSpelling(path);
  await SyncRecordRepository.setIdentity(
    item.id,
    system: 'nes',
    game: 'Alpha',
    kind: 'save',
    suffix: '.srm',
  );
  await db.insert('app_sync_remotes', {
    'item_id': item.id,
    'provider': remote.provider,
    'scope': scope ?? remote.scope,
    'server_id': remote.serverId,
    'base_revision': remote.baseRevision,
    'base_hash': remote.baseHash,
    'server_time': remote.serverTime,
    'state': remote.state,
    'seen_hash': remote.seenHash,
    'seen_local_token': remote.seenLocalToken,
    'synced_file_time': remote.syncedFileTime,
    'synced_file_size': remote.syncedFileSize,
    'synced_cloud_time': remote.syncedCloudTime,
  });
  return item.id;
}
