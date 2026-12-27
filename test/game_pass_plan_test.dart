import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/engine/sync_record_facts.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:neostation/sync/retroarch_state_signature.dart';
import 'package:path/path.dart' as p;

import 'support/engine_pass_fakes.dart';
import 'support/fake_save_transport.dart';
import 'support/memory_sync_record_store.dart';

// The plan of one game's pass through the save sync engine: read-only, on
// the fake transport, the in-memory record and simulated files. Nothing in
// lib/ calls it yet.

const _root = '/home/deck/retroarch';
const _nes = ['nes', 'zip'];
const _place = RommGameRef(1);
const _saveKind = RemoteSaveKind.save;
const _stateKind = RemoteSaveKind.state;

final _alpha = SaveGame(
  system: 'nes',
  romFileName: 'Alpha.nes',
  extensions: _nes,
);

GameSaveIdentity _id(String suffix, {bool state = false}) => GameSaveIdentity(
  _alpha.key,
  state ? SaveKind.state : SaveKind.save,
  suffix,
);

final _srm = _id('.srm');
final _rtc = _id('.rtc');
final _st = _id('.state', state: true);
final _st1 = _id('.state1', state: true);
final _st2 = _id('.state2', state: true);

List<int> _b(String text) => utf8.encode(text);
String _md5(List<int> bytes) => FakeSaveServer.hashOf(bytes);

final _fceumm = File('test/fixtures/fceumm_sample.state').readAsBytesSync();
final _mesen = File('test/fixtures/mesen_sample.state').readAsBytesSync();

/// The two kinds of server: one with revisions and hashed states, like
/// NeoSync; one like RomM, with neither.
enum _Mode { revisions, rommLike }

class _Places implements ServerPlaces {
  _Places();

  /// Row names whose hash is not the MD5 of the file (a zipped save).
  final Set<String> notMd5 = {};

  /// The local file each [hashIsMd5] was given, by row name.
  final Map<String, LocalSaveCandidate<String>?> askedWith = {};

  @override
  List<RemoteGameRef> gamePlaces = const [_place];

  @override
  CardPlace? cardPlace;

  @override
  String? get cardHome => null;

  @override
  CreatePlace createPlaceFor(SaveIdentity identity, String localPath) =>
      CreatePlace(_place);

  @override
  SaveFile rowFile(RemoteSave row) =>
      SaveFile('${row.kind == _stateKind ? 'states' : 'saves'}/${row.name}');

  @override
  Future<bool> hashIsMd5(
    RemoteSave row,
    LocalSaveCandidate<String>? local,
  ) async {
    askedWith[row.name] = local;
    return !notMd5.contains(row.name);
  }
}

class _Layout implements LocalLayout {
  _Layout(this.root);

  final String root;
  final Map<String, EmulatorReads> reads = {};

  @override
  List<LayoutFolder> get folders => [
    LayoutFolder(p.join(root, 'saves')),
    LayoutFolder(p.join(root, 'states')),
  ];

  @override
  SaveFile? saveFileOf(String path) => p.isWithin(root, path)
      ? SaveFile(p.relative(path, from: root).replaceAll('\\', '/'))
      : null;

  @override
  EmulatorReads readsOf(String path) => reads[path] ?? EmulatorReads.unknown;

  /// Where a new save of an identity goes.
  final Map<SaveIdentity, String?> newPaths = {};

  /// Where a save goes when [newPaths] doesn't say: the identity's own name
  /// in `saves/` or `states/` (cards in `saves/`).
  @override
  String? newSavePath(SaveIdentity identity) => newPaths.containsKey(identity)
      ? newPaths[identity]
      : switch (identity) {
          GameSaveIdentity(:final game, :final kind, :final suffix) => p.join(
            root,
            kind == SaveKind.state ? 'states' : 'saves',
            // The games here are Alpha and Beta; a key's name is lower case.
            '${game.name[0].toUpperCase()}${game.name.substring(1)}$suffix',
          ),
          SharedCardIdentity(:final cardName) => p.join(
            root,
            'saves',
            cardName,
          ),
          FolderFileIdentity() => null,
        };
}

/// One device, one server, one connection.
class _Rig {
  _Rig(this.mode, {bool account = true})
    : server = EnginePassServer(
        revisions: mode == _Mode.revisions,
        hashesStates: mode == _Mode.revisions,
      ),
      connection = switch ((mode, account)) {
        (_Mode.revisions, true) => SyncConnection.neoSync(
          SyncScope.neoSync('user-1'),
        ),
        (_Mode.revisions, false) => SyncConnection.neoSync(),
        (_Mode.rommLike, true) => SyncConnection.romm(
          SyncScope.romm(const RommAccount(id: 1)),
        ),
        (_Mode.rommLike, false) => SyncConnection.romm(),
      } {
    transport = EnginePassTransport(server, device: 'deck');
    server.addGame(_place);
  }

  final _Mode mode;
  final EnginePassServer server;
  final SyncConnection connection;
  late final EnginePassTransport transport;
  final files = CountingFileFacts(userName: 'deck');
  final memory = MemorySyncRecordStore();
  late final store = ReadOnlyStore(memory);
  final places = _Places();
  final layout = _Layout(_root);
  LaunchDownloadLookup? launchDownloads;

  /// The game planned.
  SaveGame game = _alpha;

  String path(String relative) => '$_root/$relative';

  void local(String relative, List<int> bytes) =>
      files.write(path(relative), bytes);

  FakeSaveRow row(String name, List<int> bytes, {bool state = false}) =>
      server.seed(
        _place,
        state ? _stateKind : _saveKind,
        name,
        bytes,
        device: 'other',
      );

  /// A record item for [relative], with [identity] set.
  Future<int> item(String relative, SaveIdentity identity) =>
      itemAt(path(relative), identity);

  /// A record item for the absolute [itemPath], with [identity] set.
  Future<int> itemAt(String itemPath, SaveIdentity identity) async {
    final found = await memory.createItem(itemPath);
    final id = (found as SyncItemOne).item.id;
    await memory.setIdentity(id, identity);
    return id;
  }

  /// A record of [relative] synced with [row] when it held [base].
  Future<int> synced(
    String relative,
    SaveIdentity identity,
    FakeSaveRow row,
    List<int> base, {
    String? seenHash,
    String? seenCore,
  }) => syncedAt(
    path(relative),
    identity,
    row,
    base,
    seenHash: seenHash,
    seenCore: seenCore,
  );

  /// [synced], for an item at the absolute [itemPath].
  Future<int> syncedAt(
    String itemPath,
    SaveIdentity identity,
    FakeSaveRow row,
    List<int> base, {
    String? seenHash,
    String? seenCore,
  }) async {
    final id = await itemAt(itemPath, identity);
    await memory.saveRemote(
      connection,
      SyncRemote(
        itemId: id,
        provider: connection.provider,
        scope: connection.scopeKey,
        serverId: row.id,
        baseRevision: mode == _Mode.revisions ? row.revision : null,
        baseHash: _md5(base),
        serverTime: row.serverTime.millisecondsSinceEpoch,
        seenHash: seenHash,
        seenLocalToken: seenCore,
        syncedFileTime: 1,
        syncedFileSize: row.bytes.length,
        syncedCloudTime: row.serverTime.millisecondsSinceEpoch,
      ),
    );
    return id;
  }

  /// This connection's remote, as given.
  Future<void> remote(int itemId, SyncRemote Function(int itemId) make) =>
      memory.saveRemote(connection, make(itemId));

  List<String> serverRows() => [
    for (final row in server.rows) '${server.factsOf(row)} ${_md5(row.bytes)}',
  ];

  /// The largest row the planner fetches (its default when null).
  int? maxFetchBytes;

  Future<GamePassPlan> plan(
    SyncMoment moment, {
    Set<SaveIdentity> launchSynced = const {},
    SyncDeadline? deadline,
    SyncRecordStore? over,
  }) =>
      GamePassPlanner(
        transport: transport,
        store: over ?? store,
        files: files,
        connection: connection,
        launchDownloads: launchDownloads,
        maxFetchBytes: maxFetchBytes ?? defaultMaxFetchBytes,
        clock: () => DateTime.utc(2026, 12, 10, 12),
      ).plan(
        GamePassTarget(
          system: game.system,
          game: game.key,
          library: [game],
          places: places,
          layout: layout,
        ),
        moment,
        launchSynced: launchSynced,
        deadline: deadline,
      );

  /// Plans at [moment], and shows that nothing was written: no file, no
  /// row, no record (the store fails any write).
  Future<GamePassPlan> planWritingNothing(
    SyncMoment moment, {
    Set<SaveIdentity> launchSynced = const {},
  }) async {
    final filesBefore = await files.snapshot();
    final rowsBefore = serverRows();
    final result = await plan(moment, launchSynced: launchSynced);
    expect(await files.snapshot(), filesBefore, reason: 'files changed');
    expect(serverRows(), rowsBefore, reason: 'server rows changed');
    expect(transport.wroteAnything, isFalse, reason: 'a transport write');
    return result;
  }
}

/// A [ReadOnlyStore] that can't tell which remote of item [ambiguous] is the
/// connection's.
class _AmbiguousRemote extends ReadOnlyStore {
  _AmbiguousRemote(super.inner, this.ambiguous);

  final int ambiguous;

  @override
  Future<SyncRemote?> remoteOf(int itemId, SyncConnection connection) async =>
      itemId == ambiguous
      ? throw const SyncRemoteAmbiguous()
      : await super.remoteOf(itemId, connection);
}

Matcher _decided(
  SyncCase syncCase,
  SyncAction action, {
  KeptCopy? kept,
  SyncStatus? status,
}) {
  var m = isA<SyncDecision>()
      .having((d) => d.syncCase, 'case', syncCase)
      .having((d) => d.action, 'action', action);
  if (kept != null) m = m.having((d) => d.kept, 'kept', kept);
  if (status != null) m = m.having((d) => d.status, 'status', status);
  return m;
}

const _stale = SaveTransportFailure(SaveTransportFailureReason.stale, 'stale');

void main() {
  group('The record\'s facts', () {
    SyncRemote remote({
      String scope = 'neosync-user:u',
      String? serverId,
      int? baseRevision,
      String? baseHash,
      int? serverTime,
      String? state,
      String? seenHash,
      String? seenLocalToken,
      String? seenServerId,
      int? seenServerTime,
      int? seenServerSize,
      int syncedFileTime = 0,
      int syncedFileSize = 0,
      int syncedCloudTime = 0,
    }) => SyncRemote(
      itemId: 1,
      provider: SyncRemote.neoSync,
      scope: scope,
      serverId: serverId,
      baseRevision: baseRevision,
      baseHash: baseHash,
      serverTime: serverTime,
      state: state,
      seenHash: seenHash,
      seenLocalToken: seenLocalToken,
      seenServerId: seenServerId,
      seenServerTime: seenServerTime,
      seenServerSize: seenServerSize,
      syncedFileTime: syncedFileTime,
      syncedFileSize: syncedFileSize,
      syncedCloudTime: syncedCloudTime,
    );

    test('carry every field the table reads', () {
      final facts = recordFactsOf(
        remote(
          serverId: '7',
          baseRevision: 3,
          baseHash: 'abc',
          serverTime: 1000,
          state: 'upload_waiting',
          seenHash: 'def',
          seenLocalToken: 'core',
          seenServerId: '8',
          seenServerTime: 2000,
          seenServerSize: 65,
          syncedFileTime: 5,
          syncedFileSize: 64,
        ),
      );
      expect(facts.baseHash, 'abc');
      expect(facts.baseRevision, 3);
      expect(facts.serverTime, 1000);
      expect(facts.baseSize, 64);
      expect(facts.serverId, '7');
      expect(facts.scoped, isTrue);
      expect(facts.everSynced, isTrue);
      expect(facts.state, SyncRecordState.uploadWaiting);
      expect(facts.seen?.hash, 'def');
      expect(facts.seen?.localCore, 'core');
      expect(facts.seen?.serverId, '8');
      expect(facts.seen?.serverTime, 2000);
      expect(facts.seen?.serverSize, 65);
    });

    test('a version seen that the old code recorded has no row, time '
        'or size', () {
      final seen = recordFactsOf(
        remote(serverId: '7', seenHash: 'def', seenLocalToken: 'core'),
      ).seen!;
      expect(seen.serverId, isNull);
      expect(seen.serverTime, isNull);
      expect(seen.serverSize, isNull);
    });

    test('a remote with no scope is not scoped', () {
      expect(recordFactsOf(remote(scope: '', baseHash: 'a')).scoped, isFalse);
    });

    test('every field a sync writes counts as synced, and nothing else', () {
      expect(recordFactsOf(remote()).everSynced, isFalse);
      expect(
        recordFactsOf(remote(state: 'conflict_waiting', syncedCloudTime: 9))
            .everSynced,
        isFalse,
      );
      for (final seen in [
        remote(seenServerId: '8'),
        remote(seenServerTime: 2000),
        remote(seenServerSize: 65),
        remote(seenLocalToken: 'core', seenServerId: '8', seenServerTime: 2000),
      ]) {
        expect(recordFactsOf(seen).everSynced, isFalse);
      }
      for (final synced in [
        remote(baseHash: 'a'),
        remote(baseRevision: 1),
        remote(serverId: '1'),
        remote(serverTime: 1),
        remote(syncedFileTime: 1),
        remote(syncedFileSize: 1),
      ]) {
        expect(recordFactsOf(synced).everSynced, isTrue);
      }
    });

    test('no stored size, state or core reads as none', () {
      final facts = recordFactsOf(remote(state: 'not-a-state', seenHash: 'x'));
      expect(facts.baseSize, isNull);
      expect(facts.state, SyncRecordState.synced);
      expect(facts.seen, isNull);
    });

    test('in sync elsewhere means another remote has a base hash', () {
      expect(inSyncElsewhereOf([remote(serverId: '1')]), isFalse);
      expect(inSyncElsewhereOf([remote(), remote(baseHash: 'a')]), isTrue);
    });
  });

  for (final mode in _Mode.values) {
    group(
      'On a server ${mode == _Mode.revisions ? 'with revisions' : 'like RomM'}',
      () {
        group('each moment', () {
          // .srm changed here only (case 2); .state changed on the server only
          // (case 3), with no core to read.
          Future<_Rig> game() async {
            final rig = _Rig(mode);
            final srm = rig.row('Alpha.srm', _b('srm one'));
            rig.local('saves/Alpha.srm', _b('srm two'));
            await rig.synced('saves/Alpha.srm', _srm, srm, _b('srm one'));
            final st = rig.row('Alpha.state', _b('state one'), state: true);
            rig.local('states/Alpha.state', _b('state one'));
            await rig.synced('states/Alpha.state', _st, st, _b('state one'));
            rig.server.write(st, _b('state two, longer'));
            return rig;
          }

          test('a launch downloads and uploads nothing', () async {
            final rig = await game();
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(plan.failure, isNull);
            expect(plan.complete, isTrue);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.changedHere, SyncAction.none),
            );
            expect(
              plan[_st]!.decision,
              _decided(SyncCase.changedOnServer, SyncAction.download),
            );
            expect(plan.asks, isFalse);
            expect(rig.transport.fetches, 0);
            expect(plan[_srm]!.syncsAtLaunch, isTrue);
            expect(plan[_st]!.syncsAtLaunch, isTrue);
          });

          test('a return uploads, and downloads nothing', () async {
            final rig = await game();
            final plan = await rig.planWritingNothing(SyncMoment.returnOrClose);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.changedHere, SyncAction.upload),
            );
            expect(
              plan[_st]!.decision,
              _decided(SyncCase.changedOnServer, SyncAction.none),
            );
            expect(plan[_srm]!.byChoice, isEmpty);
          });

          test('the sweep uploads, and downloads nothing', () async {
            final rig = await game();
            final plan = await rig.planWritingNothing(SyncMoment.sweep);
            expect(plan[_srm]!.decision!.action, SyncAction.upload);
            expect(plan[_st]!.decision!.action, SyncAction.none);
          });

          test('status only moves nothing and fetches nothing', () async {
            final rig = await game();
            // A first meeting whose hash can't be compared, and another
            // core's state: both would be fetched at a launch.
            rig.row('Alpha.rtc', _b('rtc'));
            rig.local('saves/Alpha.rtc', _b('rtc'));
            rig.places.notMd5.add('Alpha.rtc');
            final st1 = rig.row('Alpha.state1', _fceumm, state: true);
            rig.local('states/Alpha.state1', _fceumm);
            await rig.synced('states/Alpha.state1', _st1, st1, _fceumm);
            rig.server.write(st1, _mesen);

            final plan = await rig.planWritingNothing(SyncMoment.statusOnly);
            expect(rig.transport.fetches, 0);
            for (final save in plan.saves) {
              expect(save.decision!.action, SyncAction.none);
              expect(save.fetched, isNull);
            }
            expect(plan[_srm]!.decision!.status, SyncStatus.uploadDue);
            expect(plan[_st]!.decision!.status, SyncStatus.newerOnServer);
            expect(plan[_rtc]!.decision!.syncCase, SyncCase.uncompared);
          });

          group('changed on both sides, on return', () {
            Future<_Rig> both() async {
              final rig = _Rig(mode);
              final srm = rig.row('Alpha.srm', _b('base'));
              rig.local('saves/Alpha.srm', _b('here'));
              await rig.synced('saves/Alpha.srm', _srm, srm, _b('base'));
              rig.server.write(srm, _b('server'));
              return rig;
            }

            test('uploads when the launch synced the save', () async {
              final rig = await both();
              final plan = await rig.planWritingNothing(
                SyncMoment.returnOrClose,
                launchSynced: {_srm},
              );
              expect(
                plan[_srm]!.decision,
                _decided(
                  SyncCase.changedOnBoth,
                  SyncAction.upload,
                  kept: KeptCopy.server,
                ),
              );
            });

            test('waits when the launch didn\'t sync it', () async {
              final rig = await both();
              final plan = await rig.planWritingNothing(
                SyncMoment.returnOrClose,
                launchSynced: {_st},
              );
              expect(
                plan[_srm]!.decision,
                _decided(SyncCase.changedOnBoth, SyncAction.waitForLaunch),
              );
              expect(plan.notices.map((s) => s.identity), [_srm]);
            });
          });

          test('nothing is written to a real folder', () async {
            final temp = await Directory.systemTemp.createTemp('neo341-');
            addTearDown(() => temp.delete(recursive: true));
            final root = p.join(temp.path, 'retroarch');
            final rig = _Rig(mode);
            final layout = _Layout(root);
            await Directory(p.join(root, 'saves')).create(recursive: true);
            await Directory(p.join(root, 'states')).create(recursive: true);
            final srmPath = p.join(root, 'saves', 'Alpha.srm');
            await File(srmPath).writeAsBytes(_b('old'));
            final row = rig.row('Alpha.srm', _b('old'));
            rig.server.write(row, _b('newer on the server'));
            rig.row('Alpha.rtc', _b('new on the server'));

            Future<Map<String, String>> tree() async => {
              await for (final e in temp.list(recursive: true))
                e.path: e is File
                    ? '${_md5(await e.readAsBytes())} '
                          '${(await e.stat()).modified.microsecondsSinceEpoch}'
                    : e.runtimeType.toString(),
            };

            final before = await tree();
            final plan =
                await GamePassPlanner(
                  transport: rig.transport,
                  store: rig.store,
                  files: IoLocalFileFacts(userName: 'deck'),
                  connection: rig.connection,
                ).plan(
                  GamePassTarget(
                    system: 'nes',
                    game: _alpha.key,
                    library: [_alpha],
                    places: rig.places,
                    layout: layout,
                  ),
                  SyncMoment.launch,
                );
            expect(await tree(), before);
            expect(rig.transport.wroteAnything, isFalse);
            expect(plan[_srm]!.localPath, srmPath);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.firstMeetingDiffers, SyncAction.download),
            );
            expect(
              plan[_rtc]!.decision,
              _decided(SyncCase.newOnServer, SyncAction.download),
            );
          });
        });

        group('fetch, then decide', () {
          Future<_Rig> otherCore() async {
            final rig = _Rig(mode);
            final st = rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', _fceumm);
            await rig.synced('states/Alpha.state', _st, st, _fceumm);
            rig.server.write(st, _mesen);
            return rig;
          }

          test('another core\'s state is fetched once at a launch, then '
              'recorded as seen with the listing\'s hash', () async {
            final rig = await otherCore();
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            final save = plan[_st]!;
            expect(rig.transport.fetches, 1);
            expect(save.fetched!.bytes, _mesen);
            expect(
              save.decision,
              _decided(
                SyncCase.changedOnServer,
                SyncAction.recordSeen,
                status: SyncStatus.otherCore,
              ),
            );
            expect(
              save.seen!.localCore,
              RetroArchStateSignature.token(_fceumm),
            );
            // The hash as the listing gave it: none on a server that hashes
            // no states, never the fetched bytes' MD5.
            expect(save.seen!.hash, save.listedRow!.hash);
            expect(
              save.seen!.hash,
              mode == _Mode.revisions ? _md5(_mesen) : isNull,
            );
            expect(save.seen!.serverId, save.listedRow!.id);
            expect(save.seen!.serverSize, _mesen.length);
            expect(
              save.seen!.serverTime,
              save.listedRow!.serverTime!.millisecondsSinceEpoch,
            );
            expect(plan.asks, isFalse);
          });

          test('another core\'s state is not fetched on return', () async {
            final rig = await otherCore();
            final plan = await rig.planWritingNothing(SyncMoment.returnOrClose);
            expect(rig.transport.fetches, 0);
            expect(plan[_st]!.decision!.action, SyncAction.none);
          });

          Future<_Rig> zipped({bool same = true}) async {
            final rig = _Rig(mode);
            rig.row('Alpha.srm', _b('zipped save'));
            rig.server.reportedHashes[(_saveKind, 'Alpha.srm')] =
                'hash of each entry';
            rig.places.notMd5.add('Alpha.srm');
            rig.local('saves/Alpha.srm', _b(same ? 'zipped save' : 'another'));
            return rig;
          }

          test('an uncompared first meeting is fetched at a launch and '
              'compared by the fetched bytes', () async {
            final rig = await zipped();
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            final save = plan[_srm]!;
            expect(rig.transport.fetches, 1);
            expect(save.listedRow!.hash, 'hash of each entry');
            expect(
              save.decision,
              _decided(SyncCase.firstMeetingSame, SyncAction.adopt),
            );
            final server = save.facts!.server as ServerRow;
            expect(server.hash, _md5(_b('zipped save')));
            expect(server.hashComparable, isTrue);
          });

          test('an uncompared first meeting with other content lets the '
              'server\'s copy win at a launch', () async {
            final rig = await zipped(same: false);
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(rig.transport.fetches, 1);
            expect(
              plan[_srm]!.decision,
              _decided(
                SyncCase.firstMeetingDiffers,
                SyncAction.download,
                kept: KeptCopy.localNeverTidied,
              ),
            );
          });

          test('an uncompared first meeting waits on return', () async {
            final rig = await zipped();
            final plan = await rig.planWritingNothing(SyncMoment.returnOrClose);
            expect(rig.transport.fetches, 0);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.uncompared, SyncAction.none),
            );
          });

          test(
            'a refused fetch lists the game again and fetches once more',
            () async {
              final rig = await zipped();
              rig.transport.failNext(TransportCall.fetch, _stale);
              final plan = await rig.planWritingNothing(SyncMoment.launch);
              expect(rig.transport.calls, [
                TransportCall.listGameSaves,
                TransportCall.listGameStates,
                TransportCall.fetch,
                TransportCall.listGameSaves,
                TransportCall.listGameStates,
                TransportCall.fetch,
              ]);
              expect(plan.complete, isTrue);
              expect(plan[_srm]!.decision!.action, SyncAction.adopt);
            },
          );

          test('a fetch refused twice didn\'t sync', () async {
            final rig = await zipped();
            rig.transport
              ..failNext(TransportCall.fetch, _stale)
              ..failNext(TransportCall.fetch, _stale);
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(rig.transport.fetches, 2);
            expect(plan.complete, isFalse);
            expect(plan[_srm]!.didNotSync, isTrue);
            expect(plan[_srm]!.notes, contains(SaveNote.fetchRefused));
          });

          test('a row written between the listing and the fetch is fetched '
              'as listed again', () async {
            final rig = await zipped();
            final row = rig.server.rows.single;
            var first = true;
            rig.transport.beforeFetch = (_) {
              if (!first) return;
              first = false;
              rig.server.write(row, _b('zipped save'));
            };
            final plan = await rig.plan(SyncMoment.launch);
            // A server with revisions names the version it sends; one without
            // refuses the stale fetch, and the game is listed again.
            expect(rig.transport.fetches, mode == _Mode.revisions ? 1 : 2);
            expect(plan[_srm]!.decision!.action, SyncAction.adopt);
            expect(plan[_srm]!.row!.serverTime, row.serverTime);
          });

          test('a save is fetched at most once, even when another is fetched '
              'again', () async {
            final rig = await zipped();
            rig.row('Alpha.rtc', _b('rtc'));
            rig.places.notMd5.add('Alpha.rtc');
            rig.local('saves/Alpha.rtc', _b('rtc'));
            var fetches = 0;
            rig.transport.beforeFetch = (_) {
              if (++fetches == 2) {
                rig.transport.failNext(TransportCall.fetch, _stale);
              }
            };
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(rig.transport.fetches, 3);
            expect(plan[_srm]!.decision!.action, SyncAction.adopt);
            expect(plan[_rtc]!.decision!.action, SyncAction.adopt);
          });

          test('a row listed larger than the plan fetches isn\'t fetched, '
              'and didn\'t sync', () async {
            final rig = await zipped();
            final st = rig.row('Alpha.state', _b('one'), state: true);
            rig.local('states/Alpha.state', _b('one'));
            await rig.synced('states/Alpha.state', _st, st, _b('one'));
            // The zipped save's row is listed larger than the cap.
            rig.maxFetchBytes = 2;
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(rig.transport.fetches, 0);
            expect(plan[_srm]!.didNotSync, isTrue);
            expect(plan[_srm]!.notes, [SaveNote.fetchTooLarge]);
            expect(plan.complete, isFalse);
          });

          test(
            'a failed fetch didn\'t sync, and leaves the rest planned',
            () async {
              final rig = await zipped();
              final st = rig.row('Alpha.state', _b('one'), state: true);
              rig.local('states/Alpha.state', _b('one'));
              await rig.synced('states/Alpha.state', _st, st, _b('one'));
              rig.transport.failNext(TransportCall.fetch);
              final plan = await rig.planWritingNothing(SyncMoment.launch);
              expect(rig.transport.fetches, 1);
              expect(plan[_srm]!.didNotSync, isTrue);
              expect(plan[_srm]!.notes, [SaveNote.fetchFailed]);
              expect(plan[_st]!.decision!.syncCase, SyncCase.inSync);
              expect(plan.complete, isFalse);
            },
          );
        });

        group('the dialog\'s set', () {
          Future<GamePassPlan> launch() async {
            final rig = _Rig(mode);
            // Case 4: asks.
            final srm = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('here'));
            await rig.synced('saves/Alpha.srm', _srm, srm, _b('base'));
            rig.server.write(srm, _b('server'));
            // Its state, changed here only.
            final st = rig.row('Alpha.state', _b('state base'), state: true);
            rig.local('states/Alpha.state', _b('state here'));
            await rig.synced('states/Alpha.state', _st, st, _b('state base'));
            // An unchanged state.
            final st2 = rig.row('Alpha.state2', _b('same'), state: true);
            rig.local('states/Alpha.state2', _b('same'));
            await rig.synced('states/Alpha.state2', _st2, st2, _b('same'));
            // Another core's state.
            final st1 = rig.row('Alpha.state1', _fceumm, state: true);
            rig.local('states/Alpha.state1', _fceumm);
            await rig.synced('states/Alpha.state1', _st1, st1, _fceumm);
            rig.server.write(st1, _mesen);
            // New on the server (case 6).
            rig.row('Alpha.rtc', _b('clock'));
            return rig.planWritingNothing(SyncMoment.launch);
          }

          test('holds every save whose two sides differ', () async {
            final plan = await launch();
            expect(plan.asks, isTrue);
            expect(plan[_srm]!.decision!.action, SyncAction.ask);
            expect(plan.dialog, {_srm, _st, _rtc});
            expect(plan.dialogSaves.length, 3);
          });

          test('gives each save\'s decision under each choice', () async {
            final plan = await launch();
            expect(
              plan[_srm]!.decisionFor(PlayerChoice.thisDevice),
              _decided(
                SyncCase.changedOnBoth,
                SyncAction.upload,
                kept: KeptCopy.server,
              ),
            );
            expect(
              plan[_srm]!.decisionFor(PlayerChoice.server),
              _decided(
                SyncCase.changedOnBoth,
                SyncAction.download,
                kept: KeptCopy.local,
              ),
            );
            expect(
              plan[_st]!.decisionFor(PlayerChoice.thisDevice)!.action,
              SyncAction.upload,
            );
            expect(
              plan[_st]!.decisionFor(PlayerChoice.server)!.action,
              SyncAction.download,
            );
            expect(
              plan[_rtc]!.decisionFor(PlayerChoice.server),
              _decided(SyncCase.newOnServer, SyncAction.download),
            );
            expect(
              plan[_rtc]!.decisionFor(PlayerChoice.thisDevice)!.action,
              SyncAction.none,
            );
            // Left out: the same under every choice.
            expect(plan[_st1]!.decision!.action, SyncAction.recordSeen);
            expect(
              plan[_st1]!.decisionFor(PlayerChoice.server),
              plan[_st1]!.decision,
            );
            expect(
              plan[_st2]!.decisionFor(PlayerChoice.thisDevice),
              plan[_st2]!.decision,
            );
          });

          test('is empty when nothing asks', () async {
            final rig = _Rig(mode);
            rig.files
              ..makeFolder(rig.path('saves'))
              ..makeFolder(rig.path('states'));
            rig.row('Alpha.rtc', _b('clock'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.dialog, isEmpty);
            expect(plan[_rtc]!.byChoice, isEmpty);
            expect(plan[_rtc]!.decision!.action, SyncAction.download);
          });

          test('fetches a state whose core a choice needs, and keeps it in '
              'the set only when it is this core\'s', () async {
            final rig = _Rig(mode);
            // Case 4: asks.
            final srm = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('here'));
            await rig.synced('saves/Alpha.srm', _srm, srm, _b('base'));
            rig.server.write(srm, _b('server'));
            // A state played on here, by the same core: changed here only.
            final played = [..._fceumm, 1];
            expect(
              RetroArchStateSignature.token(played),
              RetroArchStateSignature.token(_fceumm),
            );
            final st = rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', played);
            await rig.synced('states/Alpha.state', _st, st, _fceumm);
            // The same, with another core's state on the server.
            final st1 = rig.row('Alpha.state1', _mesen, state: true);
            rig.local('states/Alpha.state1', played);
            await rig.synced('states/Alpha.state1', _st1, st1, _fceumm);

            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(rig.transport.fetches, 2);
            for (final save in plan.saves) {
              for (final decision in save.byChoice.values) {
                expect(decision.action, isNot(SyncAction.fetch));
              }
            }
            expect(plan.dialog, {_srm, _st});
            expect(
              plan[_st]!.decisionFor(PlayerChoice.thisDevice)!.action,
              SyncAction.upload,
            );
            expect(
              plan[_st]!.decisionFor(PlayerChoice.server)!.action,
              SyncAction.download,
            );
            final other = plan[_st1]!;
            expect(other.fetched!.bytes, _mesen);
            expect(other.decisionFor(PlayerChoice.server), other.decision);
            expect(other.decisionFor(PlayerChoice.thisDevice), other.decision);
          });
        });

        group('a game held back', () {
          // Case 4 asks; a first meeting whose hash can't be compared has
          // to be fetched; a state is newer on the server.
          Future<_Rig> asking() async {
            final rig = _Rig(mode);
            final srm = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('here'));
            await rig.synced('saves/Alpha.srm', _srm, srm, _b('base'));
            rig.server.write(srm, _b('server'));
            rig.row('Alpha.rtc', _b('zipped'));
            rig.places.notMd5.add('Alpha.rtc');
            rig.local('saves/Alpha.rtc', _b('zipped'));
            final st = rig.row('Alpha.state', _b('one'), state: true);
            rig.local('states/Alpha.state', _b('one'));
            await rig.synced('states/Alpha.state', _st, st, _b('one'));
            rig.server.write(st, _b('two, longer'));
            return rig;
          }

          void expectHeld(GamePassPlan plan, GamePassHold hold) {
            expect(plan.hold, hold);
            expect(plan.dialog, isEmpty);
            expect(plan.asks, isFalse);
            expect(plan.complete, isFalse);
            for (final save in [plan[_srm]!, plan[_st]!]) {
              expect(save.decision!.action, SyncAction.none);
              expect(save.decision!.state, SyncRecordState.synced);
              expect(save.decision!.bell, isFalse);
              expect(save.notes, contains(SaveNote.heldBack));
              expect(save.byChoice, isEmpty);
              expect(save.syncsAtLaunch, isFalse);
            }
            expect(plan[_srm]!.decision!.syncCase, SyncCase.changedOnBoth);
            expect(plan[_rtc]!.didNotSync, isTrue);
          }

          test('when the wait runs out before a fetch', () async {
            final rig = await asking();
            final deadline = SwitchedDeadline();
            rig.transport.afterListGame = () => deadline.expired = true;
            final plan = await rig.plan(SyncMoment.launch, deadline: deadline);
            expectHeld(plan, GamePassHold.deadlinePassed);
            expect(rig.transport.fetches, 0);
            expect(plan[_rtc]!.notes, contains(SaveNote.deadlinePassed));
          });

          test('when a fetch fails', () async {
            final rig = await asking();
            rig.transport.failNext(TransportCall.fetch);
            final plan = await rig.plan(SyncMoment.launch);
            expectHeld(plan, GamePassHold.fetchFailed);
            expect(rig.transport.fetches, 1);
          });

          test('when a fetch fails, nothing more is fetched for a '
              'choice', () async {
            final rig = await asking();
            // A state changed here whose core a choice would have to read.
            final st2 = rig.row('Alpha.state2', _fceumm, state: true);
            rig.local('states/Alpha.state2', [..._fceumm, 1]);
            await rig.synced('states/Alpha.state2', _st2, st2, _fceumm);
            rig.transport.failNext(TransportCall.fetch);
            final plan = await rig.plan(SyncMoment.launch);
            expectHeld(plan, GamePassHold.fetchFailed);
            expect(rig.transport.fetches, 1);
          });

          test('not for a file it may not read: a lasting reason', () async {
            final rig = await asking();
            rig.places.notMd5.clear();
            rig.local('states/Alpha.state1', _b('unread'));
            rig.files.unhashable.add(rig.path('states/Alpha.state1'));
            rig.row('Alpha.state1', _b('server'), state: true);
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.hold, isNull);
            expect(plan.asks, isTrue);
            expect(plan.dialog, isNot(contains(_st1)));
            expect(plan[_st1]!.notes, [SaveNote.unreadable]);
            expect(plan[_st1]!.decision!.action, SyncAction.none);
            expect(plan[_st1]!.byChoice.values.map((d) => d.action), {
              SyncAction.none,
            });
          });

          test('not for a recorded row now paired as another save', () async {
            final rig = await asking();
            rig.places.notMd5.clear();
            // This device recorded the row that now reads as state 2.
            final st2 = rig.row('Alpha.state2', _b('two'), state: true);
            rig.local('states/Alpha.state1', _b('one here'));
            await rig.synced('states/Alpha.state1', _st1, st2, _b('two'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.hold, isNull);
            expect(plan.asks, isTrue);
            expect(plan[_st1]!.notes, contains(SaveNote.serverRowElsewhere));
            expect(plan.dialog, isNot(contains(_st1)));
          });

          test('not for a save left alone for what it is', () async {
            final rig = await asking();
            rig.places.notMd5.clear();
            rig.files.write('/home/deck/elsewhere.state1', _b('elsewhere'));
            rig.files.link(
              rig.path('states/Alpha.state1'),
              '/home/deck/elsewhere.state1',
            );
            rig.row('Alpha.state1', _b('server'), state: true);
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.hold, isNull);
            expect(plan.asks, isTrue);
            expect(plan[_st1]!.notes, [SaveNote.link]);
          });
        });

        group('a save whose file moved', () {
          const oldPath = '/home/deck/old/retroarch/saves/Alpha.srm';

          Future<_Rig> moved({String from = oldPath}) async {
            final rig = _Rig(mode);
            final srm = rig.row('Alpha.srm', _b('base'));
            await rig.syncedAt(from, _srm, srm, _b('base'));
            rig.local('saves/Alpha.srm', _b('played'));
            return rig;
          }

          test('carries its record when the old path is gone', () async {
            final rig = await moved();
            final plan = await rig.planWritingNothing(SyncMoment.sweep);
            final save = plan[_srm]!;
            expect(
              save.decision,
              _decided(SyncCase.changedHere, SyncAction.upload),
            );
            expect(save.moveItem, isTrue);
            expect(save.item!.path, oldPath);
            expect(save.remote, isNotNull);
            expect(save.localPath, rig.path('saves/Alpha.srm'));
            expect(save.downloadPath, rig.path('saves/Alpha.srm'));
          });

          test('carries no file check from the old path', () async {
            final rig = await moved();
            final check = await rig.files.check(
              rig.path('saves/Alpha.srm'),
            ) as FileChecked;
            await rig.memory.setFileCheck(
              (await rig.memory.findItem(oldPath) as SyncItemOne).item.id,
              fileTime: check.fileTime,
              fileSize: check.size,
              fileHash: _md5(_b('base')),
            );
            final plan = await rig.plan(SyncMoment.sweep);
            expect(rig.files.hashed, {rig.path('saves/Alpha.srm'): 1});
            expect(plan[_srm]!.decision!.syncCase, SyncCase.changedHere);
          });

          test('is a first meeting when the old path is still there', () async {
            final rig = await moved();
            rig.files.write(oldPath, _b('base'));
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan[_srm]!.moveItem, isFalse);
            expect(plan[_srm]!.remote, isNull);
            expect(
              plan[_srm]!.decision!.syncCase,
              SyncCase.firstMeetingDiffers,
            );
          });

          test('is a first meeting when the old path can\'t be told', () async {
            final rig = await moved(
              from: '/media/deck/CARD/retroarch/saves/Alpha.srm',
            );
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan[_srm]!.moveItem, isFalse);
            expect(plan[_srm]!.remote, isNull);
            expect(
              plan[_srm]!.decision!.syncCase,
              SyncCase.firstMeetingDiffers,
            );
          });

          test('carries nothing to a link', () async {
            final rig = await moved();
            rig.files.write('/home/deck/elsewhere.srm', _b('played'));
            rig.files.link(
              rig.path('saves/Alpha.srm'),
              '/home/deck/elsewhere.srm',
            );
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan[_srm]!.moveItem, isFalse);
            expect(plan[_srm]!.remote, isNull);
            expect(plan[_srm]!.notes, [SaveNote.link]);
          });

          test('carries nothing when two items could be it', () async {
            final rig = await moved();
            final srm = rig.server.rows.single;
            await rig.syncedAt(
              '/home/deck/older/retroarch/saves/Alpha.srm',
              _srm,
              srm,
              _b('base'),
            );
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan[_srm]!.moveItem, isFalse);
            expect(plan[_srm]!.remote, isNull);
          });

          group('with no file here, the item where a download would go', () {
            /// A server row, a record of it at `saves/FCEUmm/` with the
            /// save's identity, and another at `saves/`, where a download
            /// goes, with [identity].
            Future<(_Rig, int)> twoItems(SaveIdentity? identity) async {
              final rig = _Rig(mode);
              rig.files
                ..makeFolder(rig.path('saves'))
                ..makeFolder(rig.path('states'));
              final srm = rig.row('Alpha.srm', _b('base'));
              await rig.synced('saves/FCEUmm/Alpha.srm', _srm, srm, _b('base'));
              final id = await rig.synced(
                'saves/Alpha.srm',
                _srm,
                srm,
                _b('base'),
              );
              await rig.memory.setIdentity(id, identity);
              return (rig, id);
            }

            for (final (name, identity) in [
              ('with no identity', null),
              ('with the save\'s identity', _srm),
            ]) {
              test('$name is the record, moved nowhere', () async {
                final (rig, id) = await twoItems(identity);
                final plan = await rig.planWritingNothing(SyncMoment.launch);
                final save = plan[_srm]!;
                expect(save.item!.id, id);
                expect(save.remote, isNotNull);
                expect(save.moveItem, isFalse);
                expect(save.downloadPath, rig.path('saves/Alpha.srm'));
                expect(
                  save.decision,
                  _decided(SyncCase.deletedHere, SyncAction.download),
                );
              });
            }

            test('is the record when it is another save\'s too', () async {
              final (rig, id) = await twoItems(_rtc);
              final plan = await rig.planWritingNothing(SyncMoment.launch);
              final save = plan[_srm]!;
              expect(save.item!.id, id);
              expect(save.moveItem, isFalse);
              expect(
                save.decision,
                _decided(SyncCase.deletedHere, SyncAction.download),
              );
              expect(save.goneRecords.map((r) => r.item.path), [
                rig.path('saves/Alpha.srm'),
                rig.path('saves/FCEUmm/Alpha.srm'),
              ]);
            });

            for (final itself in [true, false]) {
              test(
                'when which remote of ${itself ? 'it' : 'another item'} is '
                'this connection\'s can\'t be told, '
                '${itself ? 'leaves the save alone' : 'still decides'}',
                () async {
                  final (rig, id) = await twoItems(null);
                  final other = await rig.memory.findItem(
                    rig.path('saves/FCEUmm/Alpha.srm'),
                  );
                  final plan =
                      await GamePassPlanner(
                        transport: rig.transport,
                        store: _AmbiguousRemote(
                          rig.memory,
                          itself ? id : (other as SyncItemOne).item.id,
                        ),
                        files: rig.files,
                        connection: rig.connection,
                      ).plan(
                        GamePassTarget(
                          system: _alpha.system,
                          game: _alpha.key,
                          library: [_alpha],
                          places: rig.places,
                          layout: rig.layout,
                        ),
                        SyncMoment.launch,
                      );
                  final save = plan[_srm]!;
                  expect(save.notes, [if (itself) SaveNote.ambiguousRemote]);
                  expect(
                    save.decision!.action,
                    itself ? SyncAction.none : SyncAction.download,
                  );
                  expect(save.moveItem, isFalse);
                  // The one that can be told is marked; the other never is.
                  expect(
                    save.goneRecords.single.item.id,
                    isNot(itself ? id : (other as SyncItemOne).item.id),
                  );
                },
              );
            }

            test('missing, leaves the save alone when several items could be '
                'its record', () async {
              final (rig, _) = await twoItems(_srm);
              rig.layout.newPaths[_srm] = rig.path('saves/Mesen/Alpha.srm');
              final plan = await rig.planWritingNothing(SyncMoment.launch);
              final save = plan[_srm]!;
              expect(save.notes, [SaveNote.ambiguousItem]);
              expect(save.decision!.action, SyncAction.none);
              expect(save.item, isNull);
              expect(save.goneRecords, hasLength(2));
            });

            for (final more in [false, true]) {
              test(
                'with another account\'s remote only, leaves the save new '
                'on the server${more ? ', however many others' : ''}',
                () async {
                  final (rig, id) = await twoItems(null);
                  if (more) {
                    await rig.synced(
                      'saves/Mesen/Alpha.srm',
                      _srm,
                      rig.server.rows.single,
                      _b('base'),
                    );
                  }
                  await rig.memory.addRawRemote(
                    SyncRemote(
                      itemId: id,
                      provider: rig.connection.provider,
                      scope: 'set-aside:1',
                      baseHash: _md5(_b('base')),
                    ),
                  );
                  await rig.memory.dropRemote(id, rig.connection);
                  final plan = await rig.planWritingNothing(SyncMoment.launch);
                  final save = plan[_srm]!;
                  expect(
                    save.decision,
                    _decided(SyncCase.newOnServer, SyncAction.download),
                  );
                  expect(save.item, isNull);
                  expect(save.moveItem, isFalse);
                  expect(save.downloadPath, rig.path('saves/Alpha.srm'));
                },
              );
            }

            test('leaves the save alone when two items are there, its own '
                'record still marked', () async {
              final (rig, _) = await twoItems(null);
              await rig.memory.addItemBeside(rig.path('saves/Alpha.srm'));
              final plan = await rig.planWritingNothing(SyncMoment.launch);
              final save = plan[_srm]!;
              expect(save.notes, [SaveNote.ambiguousItem]);
              expect(save.decision!.action, SyncAction.none);
              expect(save.item, isNull);
              expect(save.moveItem, isFalse);
              expect(save.goneRecords.map((r) => r.item.path), [
                rig.path('saves/FCEUmm/Alpha.srm'),
                rig.path('saves/Alpha.srm'),
              ]);
            });

            for (final (what, recorded, decides) in [
              ('one with no identity, elsewhere, decides', [null], true),
              (
                'several with no identity leave the save new on the server',
                [null, null],
                false,
              ),
              (
                'one recorded as another game\'s is only marked',
                [
                  GameSaveIdentity(
                    GameKey.stem('nes', 'Other'),
                    SaveKind.save,
                    '.srm',
                  ),
                ],
                false,
              ),
              ('one known to be the save\'s goes first', [_srm, null], true),
            ]) {
              test('missing: $what', () async {
                final rig = _Rig(mode);
                rig.files.makeFolder(rig.path('saves'));
                final srm = rig.row('Alpha.srm', _b('base'));
                final ids = [
                  for (final (i, identity) in recorded.indexed)
                    await rig
                        .synced('saves/core$i/Alpha.srm', _srm, srm, _b('base'))
                        .then((id) async {
                          await rig.memory.setIdentity(id, identity);
                          return id;
                        }),
                ];
                final plan = await rig.planWritingNothing(SyncMoment.launch);
                final save = plan[_srm]!;
                expect(save.item?.id, decides ? ids.first : null);
                expect(save.moveItem, decides);
                expect(
                  save.decision,
                  _decided(
                    decides ? SyncCase.deletedHere : SyncCase.newOnServer,
                    SyncAction.download,
                  ),
                );
                expect(save.goneRecords.map((r) => r.item.id), ids);

                // Status only writes nothing, so it looks for none.
                rig.store.reads.clear();
                final status = await rig.plan(SyncMoment.statusOnly);
                expect(status[_srm]!.goneRecords, isEmpty);
                expect(rig.store.reads, isNot(contains('itemsUnder')));
              });
            }

            test('missing: one with no identity whose file can\'t be told '
                'stays with it', () async {
              final rig = _Rig(mode);
              rig.files.makeFolder(rig.path('saves/FCEUmm/Alpha.srm'));
              final srm = rig.row('Alpha.srm', _b('base'));
              final id = await rig.synced(
                'saves/FCEUmm/Alpha.srm',
                _srm,
                srm,
                _b('base'),
              );
              await rig.memory.setIdentity(id, null);
              final save = (await rig.plan(SyncMoment.launch))[_srm]!;
              expect(save.item, isNull);
              expect(save.goneRecords, isEmpty);
              expect(save.decision!.syncCase, SyncCase.newOnServer);
            });

            test('with no remote of this connection, isn\'t replaced by one '
                'with no identity elsewhere', () async {
              final rig = _Rig(mode);
              rig.files.makeFolder(rig.path('saves'));
              final srm = rig.row('Alpha.srm', _b('base'));
              await rig.item('saves/Alpha.srm', _srm);
              final id = await rig.synced(
                'saves/FCEUmm/Alpha.srm',
                _srm,
                srm,
                _b('base'),
              );
              await rig.memory.setIdentity(id, null);
              final save = (await rig.plan(SyncMoment.launch))[_srm]!;
              expect(save.item, isNull);
              expect(save.moveItem, isFalse);
              expect(save.goneRecords.single.item.id, id);
            });

            test('with no identity, is this save\'s own whichever row it '
                'names', () async {
              final rig = _Rig(mode);
              rig.files.makeFolder(rig.path('saves'));
              final old = rig.row('Alpha.srm', _b('base'));
              final id = await rig.synced(
                'saves/Alpha.srm',
                _srm,
                old,
                _b('base'),
              );
              await rig.memory.setIdentity(id, null);
              rig.server.rows.remove(old);
              rig.row('Alpha.srm', _b('made again'));
              final save = (await rig.plan(SyncMoment.launch))[_srm]!;
              expect(save.decision!.syncCase, SyncCase.deletedHere);
            });

            test('is passed over when one item there may be another file: the '
                'other record decides', () async {
              final rig = _Rig(mode);
              final store = MemorySyncRecordStore(
                platform: SavePathPlatform.macos,
              );
              final srm = rig.row('Alpha.srm', _b('base'));
              final remote = rig.server.factsOf(srm);
              for (final (at, identity) in [
                ('saves/ALPHA.srm', null),
                ('saves/FCEUmm/Alpha.srm', _srm),
              ]) {
                final made = await store.createItem(rig.path(at));
                final id = (made as SyncItemOne).item.id;
                await store.setIdentity(id, identity);
                await store.saveRemote(
                  rig.connection,
                  SyncRemote(
                    itemId: id,
                    provider: rig.connection.provider,
                    scope: rig.connection.scopeKey,
                    serverId: remote.id,
                    baseHash: _md5(_b('base')),
                  ),
                );
              }
              rig.files.makeFolder(rig.path('saves'));
              final save = (await rig.plan(
                SyncMoment.launch,
                over: store,
              ))[_srm]!;
              expect(save.item!.path, rig.path('saves/FCEUmm/Alpha.srm'));
              expect(save.moveItem, isTrue);
              expect(save.decision!.action, SyncAction.download);
            });
          });

          test('with no file the emulator reads, downloads to the layout\'s '
              'path, and leaves the record of the file it doesn\'t read '
              'alone', () async {
            final rig = _Rig(mode);
            final srm = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('base'));
            await rig.synced('saves/Alpha.srm', _srm, srm, _b('base'));
            rig.layout.reads[rig.path('saves/Alpha.srm')] =
                EmulatorReads.doesNotRead;
            rig.layout.newPaths[_srm] = rig.path('saves/FCEUmm/Alpha.srm');
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            final save = plan[_srm]!;
            expect(
              save.decision,
              _decided(SyncCase.newOnServer, SyncAction.download),
            );
            expect(save.localPath, isNull);
            expect(save.downloadPath, rig.path('saves/FCEUmm/Alpha.srm'));
            expect(save.item, isNull);
            expect(save.moveItem, isFalse);
            expect(save.goneRecords, isEmpty);
          });
        });

        group('the facts', () {
          test('a carried-over record with no account and no id is new here, '
              'not deleted on the server', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            final id = await rig.item('saves/Alpha.srm', _srm);
            await rig.memory.addRawRemote(
              SyncRemote(
                itemId: id,
                provider: rig.connection.provider,
                baseHash: _md5(_b('here')),
                syncedFileTime: 1,
                syncedFileSize: 4,
              ),
            );
            final plan = await rig.plan(SyncMoment.sweep);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.newHere, SyncAction.uploadAsNew),
            );
          });

          Future<_Rig> deleted() async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            final id = await rig.item('saves/Alpha.srm', _srm);
            await rig.remote(
              id,
              (itemId) => SyncRemote(
                itemId: itemId,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                serverId: '99',
                baseHash: _md5(_b('here')),
              ),
            );
            return rig;
          }

          test('a scoped record whose id a complete listing lacks is deleted '
              'on the server', () async {
            final rig = await deleted();
            final plan = await rig.plan(SyncMoment.sweep);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.deletedOnServer, SyncAction.none),
            );
            expect(plan[_srm]!.listedInFull, isTrue);
          });

          test('a listing that isn\'t complete decides nothing', () async {
            final rig = await deleted();
            rig.transport.failNext(TransportCall.listGameSaves);
            final plan = await rig.plan(SyncMoment.sweep);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.undetermined, SyncAction.none),
            );
            expect(plan[_srm]!.listedInFull, isFalse);
            expect(plan[_srm]!.notes, [SaveNote.serverListingIncomplete]);
            expect(plan[_srm]!.syncsAtLaunch, isFalse);
          });

          Future<_Rig> firstMeeting({required bool elsewhere}) async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            rig.row('Alpha.srm', _b('server'));
            final id = await rig.item('saves/Alpha.srm', _srm);
            final other = mode == _Mode.revisions
                ? SyncRemote.romm
                : SyncRemote.neoSync;
            await rig.memory.addRawRemote(
              SyncRemote(
                itemId: id,
                provider: other,
                scope: 'set-aside:1',
                serverId: '4',
                baseHash: elsewhere ? _md5(_b('here')) : null,
              ),
            );
            return rig;
          }

          test('a first meeting in sync elsewhere asks', () async {
            final rig = await firstMeeting(elsewhere: true);
            final plan = await rig.plan(SyncMoment.launch);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.firstMeetingAfterSwitch, SyncAction.ask),
            );
            expect(plan.dialog, {_srm});
          });

          test(
            'a first meeting in sync nowhere takes the server\'s copy',
            () async {
              final rig = await firstMeeting(elsewhere: false);
              final plan = await rig.plan(SyncMoment.launch);
              expect(
                plan[_srm]!.decision,
                _decided(
                  SyncCase.firstMeetingDiffers,
                  SyncAction.download,
                  kept: KeptCopy.localNeverTidied,
                ),
              );
            },
          );

          test('a record that never synced is still a first meeting', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            rig.row('Alpha.srm', _b('server'));
            final id = await rig.item('saves/Alpha.srm', _srm);
            await rig.remote(
              id,
              (itemId) => SyncRemote(
                itemId: itemId,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                state: SyncRecordState.conflictWaiting.stored,
              ),
            );
            final plan = await rig.plan(SyncMoment.sweep);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.firstMeetingDiffers, SyncAction.waitForLaunch),
            );
          });

          test('a version seen and left alone is not fetched again', () async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', _fceumm);
            await rig.synced('states/Alpha.state', _st, row, _fceumm);
            rig.server.write(row, _mesen);
            final listed = rig.server.factsOf(row);
            final item = await rig.item('states/Alpha.state', _st);
            final before = (await rig.memory.remoteOf(item, rig.connection))!;
            await rig.remote(
              item,
              (id) => SyncRemote(
                itemId: id,
                provider: before.provider,
                scope: before.scope,
                serverId: before.serverId,
                baseRevision: before.baseRevision,
                baseHash: before.baseHash,
                serverTime: before.serverTime,
                seenHash: listed.hash,
                seenLocalToken: RetroArchStateSignature.token(_fceumm),
                seenServerId: listed.id,
                seenServerTime: listed.serverTime!.millisecondsSinceEpoch,
                seenServerSize: listed.size,
                syncedFileTime: before.syncedFileTime,
                syncedFileSize: before.syncedFileSize,
              ),
            );
            final plan = await rig.plan(SyncMoment.launch);
            expect(rig.transport.fetches, 0);
            expect(plan[_st]!.decision!.status, SyncStatus.otherCore);
            expect(plan[_st]!.decision!.action, SyncAction.none);
          });

          test('a version the old code recorded as seen is not fetched again, '
              'where the listing gives it a hash', () async {
            final rig = _Rig(mode);
            final st = rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', _fceumm);
            await rig.synced(
              'states/Alpha.state',
              _st,
              st,
              _fceumm,
              // The hash the listing gives the other core's version.
              seenHash: mode == _Mode.revisions ? _md5(_mesen) : null,
              seenCore: RetroArchStateSignature.token(_fceumm),
            );
            rig.server.write(st, _mesen);
            final plan = await rig.plan(SyncMoment.launch);
            if (mode == _Mode.revisions) {
              expect(rig.transport.fetches, 0);
              expect(plan[_st]!.decision!.status, SyncStatus.otherCore);
              expect(plan[_st]!.decision!.action, SyncAction.none);
            } else {
              // Recorded with neither a hash nor a time: looked at again.
              expect(rig.transport.fetches, 1);
              expect(plan[_st]!.decision!.action, SyncAction.recordSeen);
            }
          });

          if (mode == _Mode.rommLike) {
            test('the synced size tells a row moved on, where only the '
                'server\'s time could', () async {
              final rig = _Rig(mode);
              final st = rig.row('Alpha.state', _b('short'), state: true);
              rig.local('states/Alpha.state', _b('short'));
              await rig.synced('states/Alpha.state', _st, st, _b('short'));
              // Rewritten within the same second: only the size moved.
              st.bytes = _b('a longer state');
              final plan = await rig.plan(SyncMoment.launch);
              expect(
                plan[_st]!.decision,
                _decided(SyncCase.changedOnServer, SyncAction.download),
              );
            });
          }

          test('the launch download waiting is read for the file', () async {
            final rig = _Rig(mode);
            final srm = rig.row('Alpha.srm', _b('server'));
            rig.local('saves/Alpha.srm', _b('before'));
            await rig.synced('saves/Alpha.srm', _srm, srm, _b('server'));
            final asked = <String>[];
            rig.launchDownloads = (path) {
              asked.add(path);
              return LaunchDownloadFacts(
                beforeHash: _md5(_b('before')),
                downloadedHash: _md5(_b('server')),
              );
            };
            final plan = await rig.plan(SyncMoment.returnOrClose);
            expect(asked, [rig.path('saves/Alpha.srm')]);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.launchDownloadIgnored, SyncAction.resetRecord),
            );
          });
        });

        group('failures', () {
          test('a save with no file here whose download place holds '
              'something unlisted is unknown', () async {
            final rig = _Rig(mode);
            rig.files
              ..makeFolder(rig.path('saves'))
              ..makeFolder(rig.path('states'));
            rig.row('Alpha.state1', _b('server'), state: true);
            rig.files.makeFolder(rig.path('states/Alpha.state1'));
            final plan = await rig.plan(SyncMoment.launch);
            final save = plan[_st1]!;
            expect(save.notes, [SaveNote.noDownloadPlace]);
            expect(save.decision!.action, SyncAction.none);
          });

          test('a save with no file here and no download place is '
              'unknown', () async {
            final rig = _Rig(mode);
            rig.files
              ..makeFolder(rig.path('saves'))
              ..makeFolder(rig.path('states'));
            rig.row('Alpha.state1', _b('server'), state: true);
            rig.layout.newPaths[_st1] = null;
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_st1]!.notes, [SaveNote.noDownloadPlace]);
            expect(plan[_st1]!.decision!.action, SyncAction.none);
          });

          test('a download place outside the folders scanned, with a file '
              'there, is unknown', () async {
            final rig = _Rig(mode);
            rig.files
              ..makeFolder(rig.path('saves'))
              ..makeFolder(rig.path('states'));
            rig.row('Alpha.state1', _b('server'), state: true);
            const outside = '/home/deck/elsewhere/Alpha.state1';
            rig.files.write(outside, _b('mine'));
            rig.layout.newPaths[_st1] = outside;
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_st1]!.notes, [SaveNote.noDownloadPlace]);
            expect(plan[_st1]!.decision!.action, SyncAction.none);
          });

          test('a listing that throws plans nothing', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            rig.transport
              ..failNext(TransportCall.listGameSaves)
              ..failNext(TransportCall.listGameStates);
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan.failure, GamePassFailure.listingFailed);
            expect(plan.saves, isEmpty);
            expect(plan.complete, isFalse);
          });

          test('a game with no place plans nothing', () async {
            final rig = _Rig(mode);
            rig.places.gamePlaces = const [];
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan.failure, GamePassFailure.noPlace);
            expect(rig.transport.calls, isEmpty);
          });

          test('one kind not read leaves the other planned', () async {
            final rig = _Rig(mode);
            final srm = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('here'));
            await rig.synced('saves/Alpha.srm', _srm, srm, _b('base'));
            final st = rig.row('Alpha.state', _b('state'), state: true);
            rig.local('states/Alpha.state', _b('state'));
            await rig.synced('states/Alpha.state', _st, st, _b('state'));
            rig.server.rows.remove(st);
            rig.transport.failNext(TransportCall.listGameStates);
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan[_srm]!.decision!.action, SyncAction.upload);
            expect(
              plan[_st]!.decision,
              _decided(SyncCase.undetermined, SyncAction.none),
            );
          });

          test('a listing cut short says nothing of what it lacks', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.state', _b('one'), state: true);
            rig.row('Alpha.state1', _b('two'), state: true);
            rig.local('states/Alpha.state2', _b('three'));
            final id = await rig.item('states/Alpha.state2', _st2);
            await rig.remote(
              id,
              (itemId) => SyncRemote(
                itemId: itemId,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                serverId: '99',
                baseHash: _md5(_b('three')),
              ),
            );
            rig.transport.listingLimit = 1;
            final plan = await rig.plan(SyncMoment.sweep);
            expect(plan[_st2]!.decision!.syncCase, SyncCase.undetermined);
            expect(plan[_st2]!.decision!.action, SyncAction.none);
          });

          test('a record that can\'t be read plans nothing', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            rig.row('Alpha.srm', _b('server'));
            rig.memory.failNext();
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.failure, GamePassFailure.recordUnreadable);
            expect(plan.saves, isEmpty);
            expect(plan.complete, isFalse);
          });

          test('an ambiguous item is left alone and not read', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            rig.row('Alpha.srm', _b('server'));
            await rig.memory.addItemBeside(rig.path('saves/Alpha.srm'));
            await rig.memory.addItemBeside(rig.path('saves/Alpha.srm'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.undetermined, SyncAction.none),
            );
            expect(plan[_srm]!.notes, contains(SaveNote.ambiguousItem));
            expect(rig.files.hashed, isEmpty);
          });

          test('no account plans nothing', () async {
            final rig = _Rig(mode, account: false);
            rig.local('saves/Alpha.srm', _b('here'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.failure, GamePassFailure.noAccount);
            expect(rig.transport.calls, isEmpty);
            expect(rig.store.reads, isEmpty);
          });

          test('a launch whose wait already ran out lists nothing', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.srm', _b('server'));
            final plan = await rig.plan(
              SyncMoment.launch,
              deadline: SyncDeadline.passed(),
            );
            expect(plan.failure, GamePassFailure.deadlinePassed);
            expect(rig.transport.calls, isEmpty);
            // Only a launch waits.
            final back = await rig.plan(
              SyncMoment.returnOrClose,
              deadline: SyncDeadline.passed(),
            );
            expect(back.failure, isNull);
          });

          test('a wait that runs out before a fetch fetches nothing', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.srm', _b('zipped'));
            rig.places.notMd5.add('Alpha.srm');
            rig.local('saves/Alpha.srm', _b('zipped'));
            rig.row('Alpha.state', _b('server'), state: true);
            final deadline = SwitchedDeadline();
            rig.transport.afterListGame = () => deadline.expired = true;
            final plan = await rig.plan(SyncMoment.launch, deadline: deadline);
            expect(rig.transport.fetches, 0);
            expect(plan[_srm]!.didNotSync, isTrue);
            expect(plan[_srm]!.notes, [SaveNote.deadlinePassed]);
            expect(plan.complete, isFalse);
            // Planned before the wait ran out: the run checks it again.
            expect(plan[_st]!.decision!.action, SyncAction.download);
          });

          test('a file that can\'t be read stays, and nothing is downloaded '
              'over it', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            rig.files.unhashable.add(rig.path('saves/Alpha.srm'));
            rig.row('Alpha.srm', _b('server'));
            final plan = await rig.plan(SyncMoment.launch);
            final save = plan[_srm]!;
            expect(
              save.decision,
              _decided(SyncCase.undetermined, SyncAction.none),
            );
            expect(save.notes, [SaveNote.unreadable]);
            expect(save.localPath, rig.path('saves/Alpha.srm'));
            expect(save.facts!.here, isA<LocalUnknown>());
            for (final save in plan.saves) {
              expect(save.decision!.action, isNot(SyncAction.download));
            }
          });

          test('a file that can\'t be read is not offered to the server\'s '
              'hash check', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            rig.files.unhashable.add(rig.path('saves/Alpha.srm'));
            rig.row('Alpha.srm', _b('server'));
            rig.local('saves/Alpha.rtc', _b('clock'));
            rig.row('Alpha.rtc', _b('clock'));
            await rig.plan(SyncMoment.launch);
            expect(rig.places.askedWith.containsKey('Alpha.srm'), isTrue);
            expect(rig.places.askedWith['Alpha.srm'], isNull);
            expect(
              rig.places.askedWith['Alpha.rtc']?.handle,
              rig.path('saves/Alpha.rtc'),
            );
          });

          test(
            'a file gone between the scan and its hash stays unknown',
            () async {
              final rig = _Rig(mode);
              rig.local('saves/Alpha.srm', _b('here'));
              // Its folder stays: the file is surely gone, not unknown.
              rig.files.makeFolder(rig.path('saves'));
              rig.files.vanishOnHash.add(rig.path('saves/Alpha.srm'));
              rig.row('Alpha.srm', _b('server'));
              final plan = await rig.plan(SyncMoment.launch);
              expect(
                plan[_srm]!.decision,
                _decided(SyncCase.undetermined, SyncAction.none),
              );
              expect(plan[_srm]!.notes, [SaveNote.unreadable]);
              expect(plan[_srm]!.syncsAtLaunch, isFalse);
            },
          );

          test(
            'a file that can\'t be read, with a record, is left alone',
            () async {
              final rig = _Rig(mode);
              final srm = rig.row('Alpha.srm', _b('base'));
              rig.local('saves/Alpha.srm', _b('here'));
              await rig.synced('saves/Alpha.srm', _srm, srm, _b('base'));
              rig.server.write(srm, _b('server'));
              rig.files.makeUnreadable(rig.path('saves/Alpha.srm'));
              final plan = await rig.plan(SyncMoment.launch);
              expect(
                plan[_srm]!.decision,
                _decided(SyncCase.undetermined, SyncAction.none),
              );
            },
          );

          test('an unsafe row makes its kind incomplete', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('here'));
            final id = await rig.item('saves/Alpha.srm', _srm);
            await rig.remote(
              id,
              (itemId) => SyncRemote(
                itemId: itemId,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                serverId: '99',
                baseHash: _md5(_b('here')),
              ),
            );
            rig.transport.extraRows.add(
              const RemoteSave(
                id: '50',
                kind: _saveKind,
                name: r'..\Alpha.srm',
                size: 4,
              ),
            );
            final plan = await rig.plan(SyncMoment.sweep);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.undetermined, SyncAction.none),
            );
            expect(plan.leftAlone, [LeftAloneReason.unsafeName]);
          });

          test('a link at the save is never read, and nothing is downloaded '
              'over it', () async {
            final rig = _Rig(mode);
            rig.files.write('/home/deck/elsewhere.srm', _b('elsewhere'));
            rig.files.link(
              rig.path('saves/Alpha.srm'),
              '/home/deck/elsewhere.srm',
            );
            rig.row('Alpha.srm', _b('server'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(
              plan[_srm]!.decision,
              _decided(SyncCase.undetermined, SyncAction.none),
            );
            expect(plan[_srm]!.notes, [SaveNote.link]);
            expect(rig.files.hashed, isEmpty);
          });

          test('several files of one save, none the one read, are left '
              'alone', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('one'));
            rig.local('saves/FCEUmm/Alpha.srm', _b('two'));
            rig.row('Alpha.srm', _b('server'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_srm]!.decision!.action, SyncAction.none);
            expect(plan[_srm]!.notes, [SaveNote.severalLocalFiles]);
          });
        });

        group('shared memory cards', () {
          final beta = SaveGame(
            system: 'ps2',
            romFileName: 'Beta.iso',
            extensions: const ['iso'],
          );
          const card = SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2');

          // A card here, and the server's copy filed apart from the game.
          _Rig cards() {
            final rig = _Rig(mode)..game = beta;
            final cardPlace = mode == _Mode.revisions
                ? const SharedSystemRef('ps2')
                : const RommGameRef(2);
            rig.places.cardPlace = mode == _Mode.revisions
                ? const CardPlaceListed(SharedSystemRef('ps2'))
                : const CardPlaceAllSaves();
            rig.server.seed(cardPlace, _saveKind, 'Mcd001.ps2', _b('card'));
            rig.local('saves/Mcd001.ps2', _b('card here'));
            rig.local('states/Beta.state', _b('state'));
            return rig;
          }

          test('with no file here, the item where a download would go is the '
              'record, whatever save it was', () async {
            final rig = cards();
            rig.files.delete(rig.path('saves/Mcd001.ps2'));
            final other = GameSaveIdentity(beta.key, SaveKind.save, '.ps2');
            final id = await rig.synced(
              'saves/mcd001.ps2',
              other,
              rig.server.rows.first,
              _b('card'),
            );
            final save = (await rig.planWritingNothing(
              SyncMoment.launch,
            ))[card]!;
            expect(save.item!.id, id);
            expect(
              save.decision,
              _decided(SyncCase.deletedHere, SyncAction.download),
            );
            expect(save.goneRecords.single.item.id, id);
          });

          for (final (what, stored, taken) in [
            (
              'recorded as another save is what its path means now',
              const FolderFileIdentity('pcsx2', 'mcd001.ps2'),
              card,
            ),
            (
              'recorded as one of the system\'s cards stays that card\'s',
              const SharedCardIdentity('ps2', 'pcsx2', 'mcd001.ps2'),
              const SharedCardIdentity('ps2', 'pcsx2', 'mcd001.ps2'),
            ),
          ]) {
            test('offline, an item $what', () async {
              final rig = cards();
              rig.files.delete(rig.path('saves/Mcd001.ps2'));
              final id = await rig.synced(
                'saves/PCSX2/Mcd001.ps2',
                stored,
                rig.server.rows.first,
                _b('card'),
              );
              rig.transport
                ..failNext(TransportCall.listGameSaves)
                ..failNext(TransportCall.listGameStates);
              final plan = await rig.planWritingNothing(SyncMoment.launch);
              expect(plan.failure, GamePassFailure.listingFailed);
              expect(plan.saves.single.identity, taken);
              expect(plan.saves.single.goneRecords.single.item.id, id);
            });
          }

          test('with no file here, a record of it elsewhere is found and '
              'moved', () async {
            final rig = cards();
            rig.files.delete(rig.path('saves/Mcd001.ps2'));
            final id = await rig.synced(
              'saves/PCSX2/mcd001.ps2',
              card,
              rig.server.rows.first,
              _b('card'),
            );
            final save = (await rig.planWritingNothing(
              SyncMoment.launch,
            ))[card]!;
            expect(save.item!.id, id);
            expect(save.moveItem, isTrue);
            expect(save.goneRecords.single.item.id, id);
          });

          test('are paired with the cards\' listing', () async {
            final rig = cards();
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(
              plan[card]!.decision,
              _decided(SyncCase.firstMeetingDiffers, SyncAction.download),
            );
            expect(plan[card]!.listedInFull, isTrue);
          });

          test('are not listed in full when the cards\' listing holds an '
              'unsafe row', () async {
            final rig = cards();
            const unsafe = RemoteSave(
              id: '70',
              kind: _saveKind,
              name: r'..\Mcd002.ps2',
              size: 4,
            );
            if (mode == _Mode.revisions) {
              rig.transport.extraRowsAt[const SharedSystemRef('ps2')] = [
                unsafe,
              ];
            } else {
              rig.transport.extraAllSaves.add(unsafe);
            }
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[card]!.listedInFull, isFalse);
            final state = GameSaveIdentity(beta.key, SaveKind.state, '.state');
            expect(plan[state]!.listedInFull, isTrue);
          });

          test('are left alone when the cards\' listing fails', () async {
            final rig = cards();
            if (mode == _Mode.revisions) {
              var first = true;
              rig.transport.afterListGame = () {
                if (!first) return;
                first = false;
                rig.transport
                  ..failNext(TransportCall.listGameSaves)
                  ..failNext(TransportCall.listGameStates);
              };
            } else {
              rig.transport.failNext(TransportCall.listAllSaves);
            }
            final plan = await rig.planWritingNothing(SyncMoment.launch);
            expect(plan.failure, isNull);
            expect(
              plan[card]!.decision,
              _decided(SyncCase.undetermined, SyncAction.none),
            );
            expect(plan[card]!.notes, [SaveNote.cardListingFailed]);
            final state = GameSaveIdentity(beta.key, SaveKind.state, '.state');
            expect(plan[state]!.decision!.syncCase, SyncCase.newHere);
          });
        });

        group('the file check', () {
          Future<_Rig> checked() async {
            final rig = _Rig(mode);
            final srm = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('base'));
            final id = await rig.synced(
              'saves/Alpha.srm',
              _srm,
              srm,
              _b('base'),
            );
            final check = await rig.files.check(
              rig.path('saves/Alpha.srm'),
            ) as FileChecked;
            await rig.memory.setFileCheck(
              id,
              fileTime: check.fileTime,
              fileSize: check.size,
              fileHash: _md5(_b('base')),
            );
            return rig;
          }

          test(
            'a matching check is trusted, and the file isn\'t hashed',
            () async {
              final rig = await checked();
              final plan = await rig.plan(SyncMoment.sweep);
              expect(rig.files.hashed, isEmpty);
              expect(plan[_srm]!.localRead!.fromCheck, isTrue);
              expect(plan[_srm]!.decision!.syncCase, SyncCase.inSync);
            },
          );

          test(
            'a check that no longer matches hashes the file again',
            () async {
              final rig = await checked();
              rig.local('saves/Alpha.srm', _b('changed'));
              final plan = await rig.plan(SyncMoment.sweep);
              expect(rig.files.hashed, {rig.path('saves/Alpha.srm'): 1});
              expect(plan[_srm]!.localRead!.fromCheck, isFalse);
              expect(
                plan[_srm]!.localRead!.hashedAt,
                DateTime.utc(2026, 12, 10, 12).millisecondsSinceEpoch,
              );
              expect(plan[_srm]!.decision!.syncCase, SyncCase.changedHere);
            },
          );

          test('a file whose time moved is hashed again', () async {
            final rig = await checked();
            rig.files.touch(rig.path('saves/Alpha.srm'));
            await rig.plan(SyncMoment.sweep);
            expect(rig.files.hashed, {rig.path('saves/Alpha.srm'): 1});
          });
        });
      },
    );
  }

  test('offline, a record spelt another way than the layout\'s folder is '
      'found, and its save identified', () async {
    SavePathPlatform.debugCurrentOverride = SavePathPlatform.android;
    addTearDown(() => SavePathPlatform.debugCurrentOverride = null);
    const root = '/storage/emulated/0/RetroArch';
    final connection = SyncConnection.neoSync(SyncScope.neoSync('user-1'));
    final store = MemorySyncRecordStore(platform: SavePathPlatform.android);
    final made = await store.createItem('/sdcard/RetroArch/Saves/ALPHA.srm');
    final id = (made as SyncItemOne).item.id;
    await store.saveRemote(
      connection,
      SyncRemote(
        itemId: id,
        provider: connection.provider,
        scope: connection.scopeKey,
        baseHash: 'aa',
      ),
    );
    final server = EnginePassServer()..addGame(_place);
    final transport = EnginePassTransport(server, device: 'deck')
      ..failNext(TransportCall.listGameSaves)
      ..failNext(TransportCall.listGameStates);

    final plan =
        await GamePassPlanner(
          transport: transport,
          store: ReadOnlyStore(store),
          files: CountingFileFacts()
            ..makeFolder('$root/saves')
            ..makeFolder('/sdcard/RetroArch/Saves'),
          connection: connection,
        ).plan(
          GamePassTarget(
            system: _alpha.system,
            game: _alpha.key,
            library: [_alpha],
            places: _Places(),
            layout: _Layout(root),
          ),
          SyncMoment.launch,
        );

    expect(plan.failure, GamePassFailure.listingFailed);
    expect(plan.saves.single.identity, _srm);
    expect(plan.saves.single.goneRecords.single.item.id, id);
  });

  test('the folder pass is not this plan\'s', () async {
    final rig = _Rig(_Mode.revisions);
    await expectLater(rig.plan(SyncMoment.folderPass), throwsArgumentError);
  });
}
