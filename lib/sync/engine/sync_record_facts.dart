/// Turns what the sync record holds ([SyncRemote]) into the facts the
/// conflict table reads ([SyncRecordFacts]). Pure: no database.
library;

import '../../models/sync_record.dart';
import 'sync_decision.dart';

/// The conflict table's facts of [remote], one connection's record of a
/// save.
///
/// * [SyncRecordFacts.baseSize] is the remote's synced size
///   ([SyncRemote.syncedFileSize]): the server row's size at the last sync,
///   read only where the server's own time decides. The record stores 0 for
///   none, so 0 reads as unknown.
/// * [SyncRecordFacts.fileTime] is the remote's synced file time
///   ([SyncRemote.syncedFileTime]), 0 for none.
/// * [SyncRecordFacts.scoped] is whether the remote itself holds an
///   account: a record carried over by the update holds none.
/// * [SyncRecordFacts.everSynced] is whether the remote holds any field a
///   sync writes: a base hash, a revision, a server id, a server time, or
///   the file time and size the old provider code records. Its state, its
///   seen version and its cloud time alone don't count: a record made only
///   to wait for a launch at a first meeting holds nothing else.
/// * [SyncRecordFacts.state] is the stored state, or synced when it stores
///   none (or one this build doesn't know).
/// * [SyncRecordFacts.seen] is the version looked at and left alone, when a
///   core is recorded with it. One NeoSync's old code recorded has no server
///   id, time or size ([SeenVersion]).
SyncRecordFacts recordFactsOf(SyncRemote remote) {
  final seenCore = remote.seenLocalToken;
  return SyncRecordFacts(
    baseHash: remote.baseHash,
    baseRevision: remote.baseRevision,
    serverTime: remote.serverTime,
    baseSize: remote.syncedFileSize == 0 ? null : remote.syncedFileSize,
    fileTime: remote.syncedFileTime == 0 ? null : remote.syncedFileTime,
    serverId: remote.serverId,
    scoped: remote.scope.isNotEmpty,
    everSynced:
        remote.baseHash != null ||
        remote.baseRevision != null ||
        remote.serverId != null ||
        remote.serverTime != null ||
        remote.syncedFileTime != 0 ||
        remote.syncedFileSize != 0,
    state: SyncRecordState.fromStored(remote.state) ?? SyncRecordState.synced,
    seen: seenCore == null
        ? null
        : SeenVersion(
            serverId: remote.seenServerId,
            hash: remote.seenHash,
            serverTime: remote.seenServerTime,
            serverSize: remote.seenServerSize,
            localCore: seenCore,
          ),
  );
}

/// Whether a save is in sync with another provider, account or server
/// ([SaveFacts.inSyncElsewhere]): any of [others], its item's other remotes
/// (set-aside ones included), holds a base hash.
bool inSyncElsewhereOf(Iterable<SyncRemote> others) =>
    others.any((remote) => remote.baseHash != null);
