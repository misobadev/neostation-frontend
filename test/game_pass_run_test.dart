import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/io_save_disk.dart';
import 'package:neostation/sync/engine/kept_copy_writer.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_disk.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:neostation/sync/retroarch_state_signature.dart';
import 'package:neostation/utils/kept_save_copy.dart' as kept;
import 'package:path/path.dart' as p;

import 'support/engine_pass_fakes.dart';
import 'support/engine_run_fakes.dart';
import 'support/fake_save_transport.dart';

// The run of one game's pass through the save sync engine: it carries out a
// plan, on the fake transport, the in-memory record, simulated files, kept
// copies and disk (and once on a real disk). Nothing in lib/ calls it yet.

const _root = '/home/deck/retroarch';
const _place = RommGameRef(1);

final _alpha = SaveGame(
  system: 'nes',
  romFileName: 'Alpha.nes',
  extensions: const ['nes', 'zip'],
);

GameSaveIdentity _id(String suffix, {bool state = false}) => GameSaveIdentity(
  _alpha.key,
  state ? SaveKind.state : SaveKind.save,
  suffix,
);

final _srm = _id('.srm');
final _rtc = _id('.rtc');
final _st = _id('.state', state: true);
const _snesCard = SharedCardIdentity('snes', 'retroarch', 'mcd001.ps2');

List<int> _b(String text) => utf8.encode(text);
String _md5(List<int> bytes) => FakeSaveServer.hashOf(bytes);

final _fceumm = File('test/fixtures/fceumm_sample.state').readAsBytesSync();
final _mesen = File('test/fixtures/mesen_sample.state').readAsBytesSync();

/// The two kinds of server: one with revisions and hashed states, like
/// NeoSync; one like RomM, with neither.
enum _Mode { revisions, rommLike }

/// One device, one server, one connection, one game.
class _Rig {
  _Rig(this.mode)
    : server = RunServer(
        revisions: mode == _Mode.revisions,
        hashesStates: mode == _Mode.revisions,
      ),
      connection = mode == _Mode.revisions
          ? SyncConnection.neoSync(SyncScope.neoSync('user-1'))
          : SyncConnection.romm(SyncScope.romm(const RommAccount(id: 1))) {
    transport = RunTransport(server, device: 'deck');
    server.addGame(_place);
    // The emulator's folder is there; its saves/ and states/ need not be.
    files.makeFolder(_root);
    final uploads = Directory.systemTemp.createTempSync('neo344-run-');
    addTearDown(() => uploads.delete(recursive: true));
    disk = FakeSaveDisk(files, copies, uploads);
  }

  final _Mode mode;
  final RunServer server;
  final SyncConnection connection;
  late final RunTransport transport;
  final files = RunFileFacts(userName: 'deck');
  final store = RunStore();
  final places = RunPlaces(_place);
  final layout = RunLayout(_root);
  final copies = FakeKeptCopies();
  late final FakeSaveDisk disk;
  LaunchDownloadLookup? launchDownloads;

  /// Every library game of the system.
  List<SaveGame> library = [_alpha];

  /// What the clocks of the plan and the run read, in milliseconds.
  int now = DateTime.utc(2026, 12, 18, 12).millisecondsSinceEpoch;

  int maxDownloadBytes = defaultMaxDownloadBytes;
  int maxServerCopies = defaultMaxServerCopies;

  DateTime _clock() => DateTime.fromMillisecondsSinceEpoch(now, isUtc: true);

  String path(String relative) => '$_root/$relative';

  void local(String relative, List<int> bytes) =>
      files.write(path(relative), bytes);

  Future<List<int>?> bytesAt(String relative) => files.bytesOf(path(relative));

  FakeSaveRow row(String name, List<int> bytes, {bool state = false}) =>
      server.seed(
        _place,
        state ? RemoteSaveKind.state : RemoteSaveKind.save,
        name,
        bytes,
        device: 'other',
      );

  /// A record item at [relative] with [identity] set, or none: one the old
  /// provider code made.
  Future<int> item(String relative, SaveIdentity? identity) async {
    final found = await store.createItem(path(relative));
    final id = (found as SyncItemOne).item.id;
    if (identity != null) await store.setIdentity(id, identity);
    return id;
  }

  /// A record of [relative] synced with [row] when both held [base], with a
  /// version seen before when [seen].
  Future<int> synced(
    String relative,
    SaveIdentity? identity,
    FakeSaveRow row,
    List<int> base, {
    bool seen = false,
  }) async {
    final id = await item(relative, identity);
    await store.saveRemote(
      connection,
      SyncRemote(
        itemId: id,
        provider: connection.provider,
        scope: connection.scopeKey,
        serverId: row.id,
        baseRevision: mode == _Mode.revisions ? row.revision : null,
        baseHash: _md5(base),
        serverTime: row.serverTime.millisecondsSinceEpoch,
        seenHash: seen ? 'seen' : null,
        seenLocalToken: seen ? 'core' : null,
        seenServerId: seen ? row.id : null,
        seenServerTime: seen ? 1000 : null,
        seenServerSize: seen ? 5 : null,
        syncedFileTime: 1,
        syncedFileSize: base.length,
        syncedCloudTime: row.serverTime.millisecondsSinceEpoch,
      ),
    );
    return id;
  }

  Future<SyncItem?> itemAt(String relative) async =>
      switch (await store.findItem(path(relative))) {
        SyncItemOne(:final item) => item,
        _ => null,
      };

  Future<SyncRemote?> remoteAt(String relative) async {
    final found = await itemAt(relative);
    return found == null ? null : store.remoteOf(found.id, connection);
  }

  GamePassTarget get target => GamePassTarget(
    system: _alpha.system,
    game: _alpha.key,
    library: library,
    places: places,
    layout: layout,
  );

  Future<GamePassPlan> plan(
    SyncMoment moment, {
    Set<SaveIdentity> launchSynced = const {},
    SyncDeadline? deadline,
  }) => GamePassPlanner(
    transport: transport,
    store: store,
    files: files,
    connection: connection,
    launchDownloads: launchDownloads,
    clock: _clock,
  ).plan(target, moment, launchSynced: launchSynced, deadline: deadline);

  GamePassRunner runner({SyncConnection? as}) => GamePassRunner(
    transport: transport,
    store: store,
    files: files,
    connection: as ?? connection,
    copies: copies,
    disk: disk,
    maxDownloadBytes: maxDownloadBytes,
    maxServerCopies: maxServerCopies,
    clock: _clock,
  );

  Future<GamePassResult> run(
    GamePassPlan plan, {
    SyncMoment? moment,
    PlayerChoice choice = PlayerChoice.none,
    Set<SaveIdentity> launchSynced = const {},
    SyncDeadline? deadline,
    SyncConnection? as,
  }) => runner(as: as).run(
    plan,
    moment ?? plan.moment,
    target: target,
    choice: choice,
    launchSynced: launchSynced,
    deadline: deadline,
  );

  /// Plans at [moment], then runs the plan.
  Future<GamePassResult> pass(
    SyncMoment moment, {
    PlayerChoice choice = PlayerChoice.none,
    Set<SaveIdentity> launchSynced = const {},
    SyncDeadline? deadline,
  }) async => run(
    await plan(moment, launchSynced: launchSynced, deadline: deadline),
    choice: choice,
    launchSynced: launchSynced,
    deadline: deadline,
  );

  /// Every file, row, copy and record of [relatives], to show nothing
  /// changed.
  Future<String> world(List<String> relatives) async {
    final records = <String>[];
    for (final relative in relatives) {
      final found = await itemAt(relative);
      final remote = found == null
          ? null
          : await store.remoteOf(found.id, connection);
      records.add(
        '$relative: ${found?.fileTime}/${found?.fileHash} '
        '${remote == null ? 'none' : _fields(remote)}',
      );
    }
    return [
      ...(await files.snapshot()).entries.map((e) => '${e.key} ${e.value}'),
      for (final row in server.rows)
        '${server.factsOf(row)} ${_md5(row.bytes)}',
      ...copies.copies.keys,
      ...records,
    ].join('\n');
  }
}

/// A game that counts how often a file is held against it.
class _CountedGame extends SaveGame {
  _CountedGame(SaveGame game)
    : super(
        system: game.system,
        romFileName: game.romFileName,
        extensions: game.extensions,
      );

  int asked = 0;

  @override
  String get system {
    asked++;
    return super.system;
  }
}

/// Every field of [r] but its id, with [state] in place of its own when
/// given.
String _fields(SyncRemote r, {SyncRecordState? state}) =>
    '${r.scope} ${r.serverId} ${r.baseRevision} ${r.baseHash} '
    '${r.serverTime} ${state?.stored ?? r.state} ${r.seenHash} '
    '${r.seenLocalToken} ${r.seenServerId} ${r.seenServerTime} '
    '${r.seenServerSize} ${r.syncedFileTime} ${r.syncedFileSize} '
    '${r.syncedCloudTime}';

/// The fake's time of the file at [path] (a counter, not a clock).
Future<int> _timeOf(RunFileFacts files, String path) async =>
    ((await files.check(path)) as FileChecked).fileTime;

Matcher _outcome(
  SaveRunOutcome outcome, [
  List<SaveRunNote> notes = const [],
]) => isA<SaveRunResult>()
    .having((r) => r.outcome, 'outcome', outcome)
    .having((r) => r.notes, 'notes', notes);

const _stale = SaveTransportFailure(SaveTransportFailureReason.stale, 'stale');

/// A plan at [moment] of [save] alone, as planned but with [decision]: what
/// no plan of today's table gives, for the run's own guards.
GamePassPlan _handMade(
  SavePlan save,
  SyncDecision decision, {
  SyncMoment moment = SyncMoment.launch,
  bool withFacts = true,
}) => GamePassPlan(
  moment: moment,
  saves: [
    SavePlan(
      identity: save.identity,
      kind: save.kind,
      localPath: save.localPath,
      localRead: save.localRead,
      item: save.item,
      remote: save.remote,
      listedRow: save.listedRow,
      facts: withFacts ? save.facts : null,
      decision: decision,
      listedInFull: true,
      downloadPath: save.downloadPath,
    ),
  ],
);

const _uploadDecision = SyncDecision(
  syncCase: SyncCase.changedHere,
  action: SyncAction.upload,
  state: SyncRecordState.synced,
  status: SyncStatus.uploadDue,
);

void main() {
  test('a run downloads as large a save as a transport fetches', () {
    expect(defaultMaxDownloadBytes, defaultMaxFetchBytes);
    expect(defaultMaxFetchBytes, 256 * 1024 * 1024);
  });

  for (final mode in _Mode.values) {
    group(
      'On a server ${mode == _Mode.revisions ? 'with revisions' : 'like RomM'}',
      () {
        /// `.srm` in sync, then changed on the server only (case 3).
        Future<(_Rig, FakeSaveRow)> changedOnServer() async {
          final rig = _Rig(mode);
          final row = rig.row('Alpha.srm', _b('base'));
          rig.local('saves/Alpha.srm', _b('base'));
          await rig.synced('saves/Alpha.srm', _srm, row, _b('base'));
          rig.server.write(row, _b('from the server'));
          return (rig, row);
        }

        /// `.srm` in sync, then changed here only (case 2).
        Future<(_Rig, FakeSaveRow)> changedHere() async {
          final rig = _Rig(mode);
          final row = rig.row('Alpha.srm', _b('base'));
          rig.local('saves/Alpha.srm', _b('played here'));
          await rig.synced('saves/Alpha.srm', _srm, row, _b('base'));
          return (rig, row);
        }

        /// `.srm` changed on both sides (case 4).
        Future<(_Rig, FakeSaveRow)> changedOnBoth() async {
          final rig = _Rig(mode);
          final row = rig.row('Alpha.srm', _b('base'));
          rig.local('saves/Alpha.srm', _b('played here'));
          await rig.synced('saves/Alpha.srm', _srm, row, _b('base'));
          rig.server.write(row, _b('played elsewhere'));
          return (rig, row);
        }

        group('each action', () {
          test(
            'a download over a file keeps the file first, renames the '
            'server\'s copy into place and records the fetched row',
            () async {
              final (rig, row) = await changedOnServer();
              final before = await rig.remoteAt('saves/Alpha.srm');
              final result = await rig.pass(SyncMoment.launch);

              final save = result[_srm]!;
              expect(save, _outcome(SaveRunOutcome.downloaded));
              expect(
                await rig.bytesAt('saves/Alpha.srm'),
                _b('from the server'),
              );
              expect(await rig.disk.anySideFile(), isFalse);
              // The before-download slot, staged and then committed.
              expect(rig.copies.calls, ['stage', 'commit']);
              final slot = kept.rommLocalSlotPath(rig.path('saves/Alpha.srm'));
              expect(rig.copies.copies[slot], _b('base'));
              expect(save.keptCopy, slot);
              expect(rig.disk.tidied.single.$1, rig.path('saves/Alpha.srm'));
              expect(rig.disk.tidied.single.$2, {slot});

              final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
              final facts = rig.server.factsOf(row);
              expect(remote.scope, rig.connection.scopeKey);
              expect(remote.serverId, facts.id);
              expect(remote.baseRevision, facts.revision);
              expect(remote.baseHash, _md5(_b('from the server')));
              expect(
                remote.serverTime,
                facts.serverTime!.millisecondsSinceEpoch,
              );
              expect(remote.state, SyncRecordState.synced.stored);
              expect(remote.syncedFileSize, _b('from the server').length);
              expect(
                remote.syncedFileTime,
                await _timeOf(rig.files, rig.path('saves/Alpha.srm')),
              );
              expect(
                remote.syncedCloudTime,
                facts.serverTime!.millisecondsSinceEpoch,
              );
              expect(remote.id, before!.id);
              // Its time is too new to trust: no file check.
              expect((await rig.itemAt('saves/Alpha.srm'))!.fileHash, isNull);

              expect(save.launchSynced, isTrue);
              expect(
                save.launchDownload,
                isA<LaunchDownloadFacts>()
                    .having((f) => f.beforeHash, 'before', _md5(_b('base')))
                    .having(
                      (f) => f.downloadedHash,
                      'downloaded',
                      _md5(_b('from the server')),
                    )
                    .having((f) => f.unsyncedHere, 'unsynced', isFalse)
                    .having((f) => f.chosenServerCopy, 'chosen', isFalse),
              );
              expect(result.wroteAnything, isTrue);

              // The next launch has nothing to download.
              final again = await rig.plan(SyncMoment.launch);
              expect(again[_srm]!.decision!.action, SyncAction.none);
              expect(again[_srm]!.decision!.syncCase, SyncCase.inSync);
            },
          );

          test('a download of a save new on the server makes its folder and '
              'its record', () async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('new on the server'));
            final result = await rig.pass(SyncMoment.launch);

            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(
              await rig.bytesAt('saves/Alpha.srm'),
              _b('new on the server'),
            );
            expect(rig.disk.calls, contains('folder'));
            expect(rig.copies.calls, isEmpty);
            expect(result[_srm]!.launchDownload, isNull);
            final item = (await rig.itemAt('saves/Alpha.srm'))!;
            expect(await rig.store.identityOf(item.id), _srm);
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(remote.serverId, row.id);
            expect(remote.baseHash, _md5(_b('new on the server')));
          });

          test('an upload settles the file, replaces the row and records '
              'what was written', () async {
            final (rig, row) = await changedHere();
            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(result[_srm], _outcome(SaveRunOutcome.uploaded));
            expect(row.bytes, _b('played here'));
            expect(row.device, 'deck');
            final facts = rig.server.factsOf(row);
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(remote.serverId, facts.id);
            expect(remote.baseRevision, facts.revision);
            expect(remote.baseHash, _md5(_b('played here')));
            expect(remote.serverTime, facts.serverTime!.millisecondsSinceEpoch);
            expect(
              remote.syncedCloudTime,
              facts.serverTime!.millisecondsSinceEpoch,
            );
            final time = await _timeOf(rig.files, rig.path('saves/Alpha.srm'));
            expect(remote.syncedFileTime, time);
            expect(remote.syncedFileSize, _b('played here').length);
            expect(result[_srm]!.launchSynced, isFalse);

            final again = await rig.plan(SyncMoment.returnOrClose);
            expect(again[_srm]!.decision!.syncCase, SyncCase.inSync);
            expect(again[_srm]!.decision!.action, SyncAction.none);
          });

          test('a save new here is created where the caller says, named as '
              'the file', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('new here'));
            rig.places.pathHints['Alpha.srm'] = 'nes/Alpha.srm';
            final result = await rig.pass(SyncMoment.sweep);

            expect(result[_srm], _outcome(SaveRunOutcome.uploadedAsNew));
            expect(rig.transport.created, [
              (_place, 'nes/Alpha.srm', 'Alpha.srm'),
            ]);
            final row = rig.server.rows.single;
            expect(row.bytes, _b('new here'));
            final item = (await rig.itemAt('saves/Alpha.srm'))!;
            expect(await rig.store.identityOf(item.id), _srm);
            expect((await rig.remoteAt('saves/Alpha.srm'))!.serverId, row.id);
          });

          test('an upload keeping the server\'s copy fetches and keeps it, '
              'then writes over that version', () async {
            final (rig, row) = await changedOnBoth();
            final result = await rig.pass(
              SyncMoment.returnOrClose,
              launchSynced: {_srm},
            );

            expect(result[_srm], _outcome(SaveRunOutcome.uploaded));
            expect(result[_srm]!.bell, isTrue);
            expect(rig.copies.calls, ['server']);
            final copy = result[_srm]!.keptCopy!;
            expect(rig.copies.copies[copy], _b('played elsewhere'));
            expect(row.bytes, _b('played here'));
            expect(rig.disk.tidied.single.$2, {copy});
          });

          test('the server\'s copy is kept before this device\'s is chosen '
              'at a launch, with no settle', () async {
            final (rig, row) = await changedOnBoth();
            var settled = false;
            rig.files.duringNextSettle = () async => settled = true;
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.asks, isTrue);
            final result = await rig.run(plan, choice: PlayerChoice.thisDevice);

            expect(result[_srm], _outcome(SaveRunOutcome.uploaded));
            expect(settled, isFalse);
            expect(rig.copies.copies.values.single, _b('played elsewhere'));
            expect(row.bytes, _b('played here'));
            expect(result[_srm]!.launchSynced, isTrue);
          });

          test('this device\'s copy is kept before the server\'s is chosen '
              'at a launch', () async {
            final (rig, _) = await changedOnBoth();
            final plan = await rig.plan(SyncMoment.launch);
            final result = await rig.run(plan, choice: PlayerChoice.server);

            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(rig.copies.calls, ['device']);
            expect(rig.copies.copies.values.single, _b('played here'));
            expect(
              await rig.bytesAt('saves/Alpha.srm'),
              _b('played elsewhere'),
            );
            final facts = result[_srm]!.launchDownload!;
            expect(facts.chosenServerCopy, isTrue);
            expect(facts.unsyncedHere, isTrue);
          });

          test('a first meeting with the same bytes adopts the row', () async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('same'));
            rig.local('saves/Alpha.srm', _b('same'));
            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(result[_srm], _outcome(SaveRunOutcome.adopted));
            expect(rig.transport.wroteAnything, isFalse);
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            final facts = rig.server.factsOf(row);
            expect(remote.serverId, row.id);
            expect(remote.baseRevision, facts.revision);
            expect(remote.baseHash, _md5(_b('same')));
            expect(
              remote.syncedFileTime,
              await _timeOf(rig.files, rig.path('saves/Alpha.srm')),
            );
            expect(remote.syncedFileSize, 4);
            expect(
              remote.syncedCloudTime,
              facts.serverTime!.millisecondsSinceEpoch,
            );
            final item = (await rig.itemAt('saves/Alpha.srm'))!;
            expect(await rig.store.identityOf(item.id), _srm);
          });

          test('a row learnt at a launch keeps the base hash, the synced '
              'file time and the state', () async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('played here'));
            final id = await rig.item('saves/Alpha.srm', _srm);
            // Carried over by the update: the row isn't known yet.
            await rig.store.saveRemote(
              rig.connection,
              SyncRemote(
                itemId: id,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                baseHash: _md5(_b('base')),
                state: SyncRecordState.uploadWaiting.stored,
                syncedFileTime: 5,
                syncedFileSize: 3,
                syncedCloudTime: 9,
              ),
            );
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_srm]!.decision!.action, SyncAction.adoptRow);
            final result = await rig.run(plan);

            expect(result[_srm], _outcome(SaveRunOutcome.recorded));
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            final facts = rig.server.factsOf(row);
            expect(remote.serverId, row.id);
            expect(remote.baseRevision, facts.revision);
            expect(remote.serverTime, facts.serverTime!.millisecondsSinceEpoch);
            expect(remote.syncedFileSize, 4);
            expect(remote.baseHash, _md5(_b('base')));
            expect(remote.syncedFileTime, 5);
            expect(remote.state, SyncRecordState.uploadWaiting.stored);
          });

          test('another core\'s state after a sync is recorded as seen, the '
              'base kept', () async {
            final rig = _Rig(mode);
            final st = rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', _fceumm);
            await rig.synced('states/Alpha.state', _st, st, _fceumm);
            rig.server.write(st, _mesen);
            final listed = rig.server.factsOf(st);
            final result = await rig.pass(SyncMoment.launch);

            expect(result[_st], _outcome(SaveRunOutcome.recorded));
            expect(await rig.bytesAt('states/Alpha.state'), _fceumm);
            final remote = (await rig.remoteAt('states/Alpha.state'))!;
            expect(remote.seenHash, listed.hash);
            expect(remote.seenServerId, listed.id);
            expect(remote.seenServerSize, _mesen.length);
            expect(
              remote.seenServerTime,
              listed.serverTime!.millisecondsSinceEpoch,
            );
            expect(
              remote.seenLocalToken,
              RetroArchStateSignature.token(_fceumm),
            );
            expect(remote.baseHash, _md5(_fceumm));
            expect(remote.syncedFileTime, 1);

            // Known by what was recorded: not fetched again.
            final fetches = rig.transport.fetches;
            final again = await rig.pass(SyncMoment.launch);
            expect(again[_st], _outcome(SaveRunOutcome.nothing));
            expect(rig.transport.fetches, fetches);
          });

          test('another core\'s state at a first meeting is recorded as '
              'seen, this device\'s file the base', () async {
            final rig = _Rig(mode);
            final st = rig.row('Alpha.state', _mesen, state: true);
            rig.local('states/Alpha.state', _fceumm);
            final result = await rig.pass(SyncMoment.launch);

            expect(result[_st], _outcome(SaveRunOutcome.recorded));
            final remote = (await rig.remoteAt('states/Alpha.state'))!;
            expect(
              remote.seenLocalToken,
              RetroArchStateSignature.token(_fceumm),
            );
            expect(remote.baseHash, _md5(_fceumm));
            expect(
              remote.syncedFileTime,
              await _timeOf(rig.files, rig.path('states/Alpha.state')),
            );
            expect(remote.syncedFileSize, _fceumm.length);
            expect(
              remote.syncedCloudTime,
              st.serverTime.millisecondsSinceEpoch,
            );
            final listed = rig.server.factsOf(st);
            expect(remote.seenHash, listed.hash);
            expect(remote.seenServerId, listed.id);
            expect(remote.seenServerSize, _mesen.length);
            expect(
              remote.seenServerTime,
              listed.serverTime!.millisecondsSinceEpoch,
            );

            final fetches = rig.transport.fetches;
            final again = await rig.pass(SyncMoment.launch);
            expect(again[_st], _outcome(SaveRunOutcome.nothing));
            expect(rig.transport.fetches, fetches);
          });

          for (final (name, here, onServer, moment, outcome) in [
            (
              'an upload',
              'played here',
              null,
              SyncMoment.returnOrClose,
              SaveRunOutcome.uploaded,
            ),
            (
              'a download',
              'base',
              'from the server',
              SyncMoment.launch,
              SaveRunOutcome.downloaded,
            ),
            (
              'an adoption',
              'same on both',
              'same on both',
              SyncMoment.returnOrClose,
              SaveRunOutcome.adopted,
            ),
          ]) {
            test('$name clears the version seen whole', () async {
              final rig = _Rig(mode);
              final row = rig.row('Alpha.srm', _b('base'));
              rig.local('saves/Alpha.srm', _b(here));
              await rig.synced(
                'saves/Alpha.srm',
                _srm,
                row,
                _b('base'),
                seen: true,
              );
              if (onServer != null) rig.server.write(row, _b(onServer));

              final result = await rig.pass(moment);

              expect(result[_srm], _outcome(outcome));
              final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
              expect(remote.seenHash, isNull);
              expect(remote.seenLocalToken, isNull);
              expect(remote.seenServerId, isNull);
              expect(remote.seenServerTime, isNull);
              expect(remote.seenServerSize, isNull);
            });
          }

          test('a wait records the state only, and the first meeting stays '
              'one at the next plan', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.srm', _b('on the server'));
            rig.local('saves/Alpha.srm', _b('blank here'));
            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(result[_srm], _outcome(SaveRunOutcome.waiting));
            expect(result[_srm]!.bell, isTrue);
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(remote.state, SyncRecordState.conflictWaiting.stored);
            expect(remote.scope, rig.connection.scopeKey);
            expect(remote.serverId, isNull);
            expect(remote.baseHash, isNull);
            expect(remote.syncedFileTime, 0);
            expect(remote.syncedFileSize, 0);
            expect(remote.syncedCloudTime, 0);

            final again = await rig.plan(SyncMoment.launch);
            expect(
              again[_srm]!.decision!.syncCase,
              SyncCase.firstMeetingDiffers,
            );
          });

          test('a save deleted on the server records the state only', () async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('base'));
            await rig.synced('saves/Alpha.srm', _srm, row, _b('base'));
            final before = (await rig.remoteAt('saves/Alpha.srm'))!;
            rig.server.rows.remove(row);
            final result = await rig.pass(SyncMoment.sweep);

            expect(result[_srm], _outcome(SaveRunOutcome.recorded));
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(remote.state, SyncRecordState.deletedOnServer.stored);
            expect(
              _fields(remote),
              _fields(before, state: SyncRecordState.deletedOnServer),
            );
          });

          group('an ignored launch download', () {
            Future<(_Rig, FakeSaveRow)> ignored() async {
              final rig = _Rig(mode);
              final row = rig.row('Alpha.srm', _b('downloaded'));
              rig.local('saves/Alpha.srm', _b('before'));
              await rig.synced('saves/Alpha.srm', _srm, row, _b('downloaded'));
              rig.launchDownloads = (path) =>
                  path == rig.path('saves/Alpha.srm')
                  ? LaunchDownloadFacts(
                      beforeHash: _md5(_b('before')),
                      downloadedHash: _md5(_b('downloaded')),
                    )
                  : null;
              return (rig, row);
            }

            test(
              'resets the record on return, with a cloud time of 0',
              () async {
                final (rig, row) = await ignored();
                final result = await rig.pass(SyncMoment.returnOrClose);

                expect(result[_srm], _outcome(SaveRunOutcome.reset));
                expect(result[_srm]!.notOnServer, isFalse);
                final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
                expect(remote.state, SyncRecordState.downloadAgain.stored);
                expect(remote.baseHash, _md5(_b('before')));
                expect(remote.syncedCloudTime, 0);
                expect(remote.serverId, row.id);
                expect(
                  remote.syncedFileTime,
                  await _timeOf(rig.files, rig.path('saves/Alpha.srm')),
                );
                expect(await rig.bytesAt('saves/Alpha.srm'), _b('before'));
              },
            );

            for (final listed in [true, false]) {
              test('resets with the server\'s copy '
                  '${listed ? 'gone, and says so' : 'not known to be gone'}, '
                  'on return and at a launch', () async {
                for (final moment in [
                  SyncMoment.returnOrClose,
                  SyncMoment.launch,
                ]) {
                  final (rig, row) = await ignored();
                  rig.server.rows.remove(row);
                  // A row left out leaves the listing incomplete.
                  if (!listed) rig.row('../Other.srm', _b('unsafe'));
                  final result = await rig.pass(moment);

                  expect(result[_srm], _outcome(SaveRunOutcome.reset));
                  expect(result[_srm]!.notOnServer, listed);
                }
              });
            }

            test('resets, then downloads again at a launch', () async {
              final (rig, _) = await ignored();
              final result = await rig.pass(SyncMoment.launch);

              expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('downloaded'));
              final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
              expect(remote.state, SyncRecordState.synced.stored);
              expect(remote.syncedCloudTime, isNot(0));
              expect(result[_srm]!.launchDownload!.unsyncedHere, isFalse);
            });

            test('with no record before, the second write is given the id '
                'the first got', () async {
              // So the store can refuse it once that remote was given to
              // another account meanwhile.
              final rig = _Rig(mode);
              rig
                ..row('Alpha.srm', _b('downloaded'))
                ..local('saves/Alpha.srm', _b('before'))
                ..launchDownloads = (_) => LaunchDownloadFacts(
                  beforeHash: _md5(_b('before')),
                  downloadedHash: _md5(_b('downloaded')),
                );
              final result = await rig.pass(SyncMoment.launch);

              expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
              final id = (await rig.remoteAt('saves/Alpha.srm'))!.id;
              expect(rig.store.remoteIdsGiven, [null, id]);
            });

            test('stays reset when the download doesn\'t finish', () async {
              final (rig, _) = await ignored();
              rig.transport.failNext(TransportCall.fetch);
              final result = await rig.pass(SyncMoment.launch);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.reset, [SaveRunNote.fetchFailed]),
              );
              final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
              expect(remote.state, SyncRecordState.downloadAgain.stored);
              expect(result[_srm]!.launchSynced, isFalse);
              // The reset was written: the bell says so, as on return.
              expect(result[_srm]!.bell, isTrue);
            });
          });

          test(
            'a save gone on both sides drops this connection\'s record',
            () async {
              final rig = _Rig(mode);
              final row = rig.row('Alpha.srm', _b('base'));
              await rig.synced('saves/Alpha.srm', _srm, row, _b('base'));
              rig.server.rows.remove(row);
              final result = await rig.pass(SyncMoment.sweep);

              expect(result[_srm], _outcome(SaveRunOutcome.dropped));
              expect(await rig.itemAt('saves/Alpha.srm'), isNull);
            },
          );
        });

        group('a write the server refuses', () {
          test('is decided again once, from the server\'s facts', () async {
            final (rig, row) = await changedHere();
            rig.transport.beforeWrite = () {
              rig.transport.beforeWrite = null;
              rig.server.write(row, _b('played elsewhere'));
            };
            final result = await rig.pass(SyncMoment.returnOrClose);

            // Changed on both now, and the launch didn't sync it: it waits.
            expect(result[_srm], _outcome(SaveRunOutcome.waiting));
            expect(result[_srm]!.decision!.syncCase, SyncCase.changedOnBoth);
            expect(rig.transport.updates, 1);
            expect(row.bytes, _b('played elsewhere'));
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(remote.state, SyncRecordState.conflictWaiting.stored);
          });

          test(
            'decided again, uploads keeping the version that refused it',
            () async {
              final (rig, row) = await changedHere();
              rig.transport.beforeWrite = () {
                rig.transport.beforeWrite = null;
                rig.server.write(row, _b('played elsewhere'));
              };
              final result = await rig.pass(
                SyncMoment.returnOrClose,
                launchSynced: {_srm},
              );

              expect(result[_srm], _outcome(SaveRunOutcome.uploaded));
              expect(rig.transport.updates, 2);
              expect(rig.copies.copies.values.single, _b('played elsewhere'));
              expect(row.bytes, _b('played here'));
            },
          );

          test('twice stops the save', () async {
            final (rig, row) = await changedHere();
            var other = 0;
            rig.transport.beforeWrite = () =>
                rig.server.write(row, _b('elsewhere ${++other}'));
            final result = await rig.pass(
              SyncMoment.returnOrClose,
              launchSynced: {_srm},
            );

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.refusedTwice]),
            );
            expect(rig.transport.updates, 2);
            expect(rig.transport.creates, 0);
            expect(row.device, 'other');
          });

          test('a row gone on update is created', () async {
            final (rig, row) = await changedHere();
            rig.transport.beforeWrite = () {
              rig.transport.beforeWrite = null;
              rig.server.rows.remove(row);
            };
            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(result[_srm], _outcome(SaveRunOutcome.uploadedAsNew));
            final created = rig.server.rows.single;
            expect(created.bytes, _b('played here'));
            expect(
              (await rig.remoteAt('saves/Alpha.srm'))!.serverId,
              created.id,
            );
          });

          test(
            'a written row the server says went over another is adopted',
            () async {
              final (rig, row) = await changedHere();
              rig.transport.wroteOverNext = true;
              final result = await rig.pass(SyncMoment.returnOrClose);

              expect(result[_srm], _outcome(SaveRunOutcome.adopted));
              expect(rig.transport.updates, 1);
              final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
              final facts = rig.server.factsOf(row);
              expect(remote.baseHash, _md5(_b('played here')));
              expect(remote.baseRevision, facts.revision);
              expect(
                remote.serverTime,
                facts.serverTime!.millisecondsSinceEpoch,
              );
            },
          );

          group('a create that finds the name taken is a first meeting', () {
            Future<_Rig> newHere(List<int> theirs) async {
              final rig = _Rig(mode);
              rig.local('saves/Alpha.srm', _b('new here'));
              rig.transport.beforeWrite = () {
                rig.transport.beforeWrite = null;
                rig.row('Alpha.srm', theirs);
              };
              return rig;
            }

            test('with the same bytes: adopted (case 7)', () async {
              final rig = await newHere(_b('new here'));
              final result = await rig.pass(SyncMoment.returnOrClose);
              expect(result[_srm], _outcome(SaveRunOutcome.adopted));
              expect(rig.server.rows, hasLength(1));
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.serverId,
                rig.server.rows.single.id,
              );
            });

            test('with other bytes: waits for a launch (case 8a)', () async {
              final rig = await newHere(_b('theirs'));
              final result = await rig.pass(SyncMoment.returnOrClose);
              expect(result[_srm], _outcome(SaveRunOutcome.waiting));
              expect(
                result[_srm]!.decision!.syncCase,
                SyncCase.firstMeetingDiffers,
              );
              expect(rig.server.rows.single.bytes, _b('theirs'));
            });

            test('after a save deleted on the server: in sync elsewhere '
                '(case 8b), it waits for a launch', () async {
              final rig = _Rig(mode);
              final row = rig.row('Alpha.srm', _b('base'));
              rig.local('saves/Alpha.srm', _b('played here'));
              await rig.synced('saves/Alpha.srm', _srm, row, _b('base'));
              final before = (await rig.remoteAt('saves/Alpha.srm'))!;
              rig.server.rows.remove(row);
              rig.transport.beforeWrite = () {
                rig.transport.beforeWrite = null;
                rig.row('Alpha.srm', _b('theirs'));
              };
              final plan = await rig.plan(SyncMoment.returnOrClose);
              expect(plan[_srm]!.decision!.action, SyncAction.uploadAsNew);
              final result = await rig.run(plan);

              expect(result[_srm], _outcome(SaveRunOutcome.waiting));
              expect(
                result[_srm]!.decision!.syncCase,
                SyncCase.firstMeetingAfterSwitch,
              );
              final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
              expect(
                _fields(remote),
                _fields(before, state: SyncRecordState.conflictWaiting),
              );
            });
          });
        });

        group('a download', () {
          test(
            'whose fetch fails writes nothing and is not tried again',
            () async {
              for (final failure in [
                const SaveTransportFailure(
                  SaveTransportFailureReason.notFound,
                  'gone',
                ),
                const SaveTransportFailure(
                  SaveTransportFailureReason.damaged,
                  'short',
                ),
                _stale,
              ]) {
                final (rig, _) = await changedOnServer();
                final plan = await rig.plan(SyncMoment.launch);
                final before = await rig.world(['saves/Alpha.srm']);
                rig.transport.failNext(TransportCall.fetch, failure);
                final result = await rig.run(plan);

                expect(
                  result[_srm],
                  _outcome(SaveRunOutcome.didNotSync, [
                    SaveRunNote.fetchFailed,
                  ]),
                );
                expect(rig.transport.fetches, 1);
                expect(await rig.world(['saves/Alpha.srm']), before);
                expect(result.wroteAnything, isFalse);
              }
            },
          );

          test('of a row written again since the plan writes the version '
              'fetched, or nothing where the server can\'t name it', () async {
            final (rig, row) = await changedOnServer();
            final plan = await rig.plan(SyncMoment.launch);
            rig.server.write(row, _b('written again'));
            final result = await rig.run(plan);

            if (mode == _Mode.revisions) {
              expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('written again'));
              final again = await rig.plan(SyncMoment.launch);
              expect(again[_srm]!.decision!.action, SyncAction.none);
            } else {
              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.fetchFailed]),
              );
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
            }
          });

          test('of a state uses the plan\'s fetch, never another', () async {
            final rig = _Rig(mode);
            // A first meeting the plan fetched to compare (8a).
            rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', [..._fceumm.take(64), 1, 2, 3]);
            rig.places.notMd5.add('Alpha.state');
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_st]!.fetched, isNotNull);
            expect(plan[_st]!.decision!.action, SyncAction.download);
            final fetches = rig.transport.fetches;
            final result = await rig.run(plan);

            expect(result[_st], _outcome(SaveRunOutcome.downloaded));
            expect(rig.transport.fetches, fetches);
            expect(await rig.bytesAt('states/Alpha.state'), _fceumm);
          });

          test('of a state fetched now from another core than this '
              'device\'s is left', () async {
            final rig = _Rig(mode);
            final st = rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', _fceumm);
            await rig.synced('states/Alpha.state', _st, st, _fceumm);
            rig.server.write(st, _b('changed, same core unknown'));
            final plan = await rig.plan(SyncMoment.launch);
            // A hand-made plan: the server's copy downloads, unfetched.
            final handMade = _handMade(
              plan[_st]!,
              const SyncDecision(
                syncCase: SyncCase.changedOnServer,
                action: SyncAction.download,
                state: SyncRecordState.synced,
                status: SyncStatus.newerOnServer,
              ),
            );
            rig.server.write(st, _mesen);
            final result = await rig.run(handMade);

            if (mode == _Mode.revisions) {
              expect(
                result[_st],
                _outcome(SaveRunOutcome.left, [SaveRunNote.otherCore]),
              );
            } else {
              expect(result[_st]!.outcome, SaveRunOutcome.didNotSync);
            }
            expect(await rig.bytesAt('states/Alpha.state'), _fceumm);
          });

          test('outside a launch writes nothing', () async {
            final (rig, _) = await changedOnServer();
            final atLaunch = await rig.plan(SyncMoment.launch);
            final onReturn = GamePassPlan(
              moment: SyncMoment.returnOrClose,
              saves: atLaunch.saves,
            );
            final before = await rig.world(['saves/Alpha.srm']);
            final result = await rig.run(onReturn);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.notAtLaunch]),
            );
            expect(rig.transport.fetches, 0);
            expect(await rig.world(['saves/Alpha.srm']), before);
          });

          group('keeps one copy first, or writes nothing', () {
            test('a copy refused', () async {
              final (rig, _) = await changedOnServer();
              rig.copies.answer = (_, _) =>
                  const CopyNotWritten(CopyRefusal.notAFile);
              final plan = await rig.plan(SyncMoment.launch);
              final before = await rig.world(['saves/Alpha.srm']);
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.copyRefused]),
              );
              expect(await rig.world(['saves/Alpha.srm']), before);
              expect(rig.disk.calls, isNot(contains('side')));
            });

            test('a copy that throws', () async {
              final (rig, _) = await changedOnServer();
              rig.copies.throwNext = true;
              final plan = await rig.plan(SyncMoment.launch);
              final before = await rig.world(['saves/Alpha.srm']);
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.copyRefused]),
              );
              expect(await rig.world(['saves/Alpha.srm']), before);
            });

            test('a fresh dated copy goes when nothing was renamed, and stays '
                'once a rename was tried', () async {
              final (rig, _) = await changedOnBoth();
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.afterWriteSide = () =>
                  rig.local('saves/Alpha.srm', _b('written meanwhile'));
              final first = await rig.run(plan, choice: PlayerChoice.server);
              expect(
                first[_srm],
                _outcome(SaveRunOutcome.left, [SaveRunNote.changedSincePlan]),
              );
              expect(rig.copies.copies, isEmpty);
              expect(first[_srm]!.keptCopy, isNull);

              final (again, _) = await changedOnBoth();
              final plan2 = await again.plan(SyncMoment.launch);
              again.disk.failReplace = true;
              final second = await again.run(
                plan2,
                choice: PlayerChoice.server,
              );
              expect(
                second[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.writeFailed]),
              );
              expect(again.copies.copies.values.single, _b('played here'));
              expect(
                again.disk.calls.where((c) => c.startsWith('discardFresh')),
                isEmpty,
              );
              expect(await again.disk.anySideFile(), isFalse);
              expect(await again.bytesAt('saves/Alpha.srm'), _b('played here'));
            });

            test('a copy reused is never removed', () async {
              final (rig, _) = await changedOnBoth();
              final plan = await rig.plan(SyncMoment.launch);
              rig.copies.answer = (call, path) {
                rig.copies.copies[path] = _b('played here');
                return CopyReused(path);
              };
              rig.disk.afterWriteSide = () =>
                  rig.local('saves/Alpha.srm', _b('written meanwhile'));
              final result = await rig.run(plan, choice: PlayerChoice.server);

              expect(result[_srm]!.outcome, SaveRunOutcome.left);
              expect(rig.copies.copies, hasLength(1));
              expect(
                rig.disk.calls.where((c) => c.startsWith('discardFresh')),
                isEmpty,
              );
              expect(rig.copies.calls, isNot(contains('discard')));
            });
          });

          group('checks the target again, and writes nothing over', () {
            Future<void> leftAlone(
              _Rig rig,
              GamePassPlan plan,
              String relative,
            ) async {
              final before = await rig.world([relative]);
              final result = await rig.run(plan);
              expect(
                result.saves.single,
                _outcome(SaveRunOutcome.left, [SaveRunNote.changedSincePlan]),
              );
              expect(await rig.world([relative]), before);
              expect(rig.disk.calls, isNot(contains('side')));
              expect(rig.disk.calls, isNot(contains('replace')));
              expect(rig.copies.copies, isEmpty);
            }

            test('a folder', () async {
              final (rig, _) = await changedOnServer();
              final plan = await rig.plan(SyncMoment.launch);
              rig.files
                ..delete(rig.path('saves/Alpha.srm'))
                ..makeFolder(rig.path('saves/Alpha.srm'));
              await leftAlone(rig, plan, 'saves/Alpha.srm');
            });

            test('a pipe', () async {
              final (rig, _) = await changedOnServer();
              final plan = await rig.plan(SyncMoment.launch);
              rig.files.pipe(rig.path('saves/Alpha.srm'));
              await leftAlone(rig, plan, 'saves/Alpha.srm');
            });

            test('a link', () async {
              final (rig, _) = await changedOnServer();
              rig.local('saves/elsewhere.bin', _b('base'));
              final plan = await rig.plan(SyncMoment.launch);
              rig.files.link(
                rig.path('saves/Alpha.srm'),
                rig.path('saves/elsewhere.bin'),
              );
              await leftAlone(rig, plan, 'saves/Alpha.srm');
              expect(await rig.bytesAt('saves/elsewhere.bin'), _b('base'));
            });

            test('a file changed since the plan', () async {
              final (rig, _) = await changedOnServer();
              final plan = await rig.plan(SyncMoment.launch);
              rig.local('saves/Alpha.srm', _b('played just now'));
              await leftAlone(rig, plan, 'saves/Alpha.srm');
            });

            test('a file that appeared since the plan', () async {
              final rig = _Rig(mode);
              rig.row('Alpha.srm', _b('new on the server'));
              final plan = await rig.plan(SyncMoment.launch);
              rig.local('saves/Alpha.srm', _b('made just now'));
              await leftAlone(rig, plan, 'saves/Alpha.srm');
            });

            test('a file changed just before the rename', () async {
              final (rig, _) = await changedOnServer();
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.afterWriteSide = () =>
                  rig.files.touch(rig.path('saves/Alpha.srm'));
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.left, [SaveRunNote.changedSincePlan]),
              );
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
              expect(await rig.disk.anySideFile(), isFalse);
              expect(rig.copies.calls, ['stage', 'discard']);
              expect(rig.copies.copies, isEmpty);
            });

            test('a file that appeared just before the rename', () async {
              final rig = _Rig(mode);
              rig.row('Alpha.srm', _b('new on the server'));
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.afterWriteSide = () =>
                  rig.local('saves/Alpha.srm', _b('made just now'));
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.left, [SaveRunNote.changedSincePlan]),
              );
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('made just now'));
              expect(await rig.disk.anySideFile(), isFalse);
            });
          });

          group('never after the launch\'s wait', () {
            test('before the record\'s item moves', () async {
              final rig = _Rig(mode);
              final row = rig.row('Alpha.srm', _b('base'));
              // The file moved from an old folder, now gone.
              rig.local('saves/Alpha.srm', _b('base'));
              final id = await rig.item('old/Alpha.srm', _srm);
              await rig.store.saveRemote(
                rig.connection,
                SyncRemote(
                  itemId: id,
                  provider: rig.connection.provider,
                  scope: rig.connection.scopeKey,
                  serverId: row.id,
                  baseHash: _md5(_b('base')),
                  syncedFileTime: 1,
                  syncedFileSize: 4,
                ),
              );
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              expect(plan[_srm]!.moveItem, isTrue);
              deadline.expired = true;
              final result = await rig.run(plan, deadline: deadline);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
              );
              expect(rig.store.moves, 0);
              expect(await rig.itemAt('old/Alpha.srm'), isNotNull);
            });

            test('before the fetch', () async {
              final (rig, _) = await changedOnServer();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              deadline.expired = true;
              final before = await rig.world(['saves/Alpha.srm']);
              final result = await rig.run(plan, deadline: deadline);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
              );
              expect(rig.transport.fetches, 0);
              expect(await rig.world(['saves/Alpha.srm']), before);
              expect(result[_srm]!.launchSynced, isFalse);
            });

            test('after the fetch', () async {
              final (rig, _) = await changedOnServer();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              rig.transport.beforeFetch = (_) => deadline.expired = true;
              final before = await rig.world(['saves/Alpha.srm']);
              final result = await rig.run(plan, deadline: deadline);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
              );
              expect(rig.transport.fetches, 1);
              expect(rig.copies.calls, isEmpty);
              expect(await rig.world(['saves/Alpha.srm']), before);
            });

            test('just before the rename', () async {
              final (rig, _) = await changedOnServer();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              rig.disk.afterWriteSide = () => deadline.expired = true;
              final before = await rig.world(['saves/Alpha.srm']);
              final result = await rig.run(plan, deadline: deadline);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
              );
              expect(rig.disk.calls, isNot(contains('replace')));
              expect(await rig.world(['saves/Alpha.srm']), before);
            });

            test('before an upload the player chose', () async {
              final (rig, row) = await changedOnBoth();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              deadline.expired = true;
              final result = await rig.run(
                plan,
                choice: PlayerChoice.thisDevice,
                deadline: deadline,
              );

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
              );
              expect(rig.transport.fetches, 0);
              expect(rig.transport.updates, 0);
              expect(row.bytes, _b('played elsewhere'));
            });

            test('after the server\'s copy to keep is fetched', () async {
              final (rig, row) = await changedOnBoth();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              rig.transport.beforeFetch = (_) => deadline.expired = true;
              final result = await rig.run(
                plan,
                choice: PlayerChoice.thisDevice,
                deadline: deadline,
              );

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
              );
              expect(rig.transport.fetches, 1);
              expect(rig.copies.calls, isEmpty);
              expect(rig.transport.updates, 0);
              expect(row.bytes, _b('played elsewhere'));
            });

            test(
              'before a save new here the player chose is created',
              () async {
                final (rig, _) = await changedOnBoth();
                rig.local('saves/Alpha.rtc', _b('new here'));
                final deadline = SwitchedDeadline();
                final plan = await rig.plan(
                  SyncMoment.launch,
                  deadline: deadline,
                );
                expect(
                  plan[_rtc]!.byChoice[PlayerChoice.thisDevice]!.action,
                  SyncAction.uploadAsNew,
                );
                deadline.expired = true;
                final result = await rig.run(
                  plan,
                  choice: PlayerChoice.thisDevice,
                  deadline: deadline,
                );

                expect(
                  result[_rtc],
                  _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
                );
                expect(rig.transport.creates, 0);
              },
            );

            test('before an upload that keeps no copy', () async {
              final (rig, row) = await changedHere();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              deadline.expired = true;
              final result = await rig.run(
                _handMade(plan[_srm]!, _uploadDecision),
                deadline: deadline,
              );

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.deadline]),
              );
              expect(rig.transport.updates, 0);
              expect(row.bytes, _b('base'));
            });

            test(
              'but after a rename the record is written all the same',
              () async {
                final (rig, _) = await changedOnServer();
                final deadline = SwitchedDeadline();
                final plan = await rig.plan(
                  SyncMoment.launch,
                  deadline: deadline,
                );
                final wrapped = _ExpiringDisk(rig.disk, deadline);
                final result =
                    await GamePassRunner(
                      transport: rig.transport,
                      store: rig.store,
                      files: rig.files,
                      connection: rig.connection,
                      copies: rig.copies,
                      disk: wrapped,
                    ).run(
                      plan,
                      SyncMoment.launch,
                      target: rig.target,
                      deadline: deadline,
                    );

                expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
                expect(
                  (await rig.remoteAt('saves/Alpha.srm'))!.baseHash,
                  _md5(_b('from the server')),
                );
              },
            );
          });

          test('that the record can\'t take after the rename stops the run, '
              'and nothing is undone', () async {
            final (rig, _) = await changedOnServer();
            final rtc = rig.row('Alpha.rtc', _b('rtc base'));
            rig.local('saves/Alpha.rtc', _b('rtc base'));
            await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('rtc base'));
            rig.server.write(rtc, _b('rtc from the server'));
            final plan = await rig.plan(SyncMoment.launch);
            final first = plan.saves.first.identity;
            final second = plan.saves.last.identity;
            rig.store.failRemoteWrites = 1;
            final result = await rig.run(plan);

            expect(
              result[first],
              _outcome(SaveRunOutcome.downloaded, [
                SaveRunNote.recordWriteFailed,
              ]),
            );
            expect(
              result[second],
              _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.stopped]),
            );
            expect(result.stoppedEarly, isTrue);
            expect(result[first]!.launchSynced, isFalse);
            expect(rig.transport.fetches, 1);
            final firstFile = first == _srm
                ? 'saves/Alpha.srm'
                : 'saves/Alpha.rtc';
            final secondFile = first == _srm
                ? 'saves/Alpha.rtc'
                : 'saves/Alpha.srm';
            expect(
              await rig.bytesAt(firstFile),
              first == _srm ? _b('from the server') : _b('rtc from the server'),
            );
            expect(
              await rig.bytesAt(secondFile),
              first == _srm ? _b('rtc base') : _b('base'),
            );
          });

          test('of a row bigger than the cap is never fetched', () async {
            final (rig, _) = await changedOnServer();
            rig.maxDownloadBytes = 8;
            final result = await rig.pass(SyncMoment.launch);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.capped]),
            );
            expect(rig.transport.fetches, 0);
            expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
          });

          test('of bytes bigger than the cap, fetched by the plan, is never '
              'written', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', [..._fceumm.take(64), 1, 2, 3]);
            rig.places.notMd5.add('Alpha.state');
            rig.maxDownloadBytes = 64;
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_st]!.fetched, isNotNull);
            final result = await rig.run(plan);

            expect(
              result[_st],
              _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.capped]),
            );
            expect(rig.copies.calls, isEmpty);
          });

          test('beyond the most a pass downloads didn\'t sync', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.srm', _b('srm on the server'));
            rig.row('Alpha.rtc', _b('rtc on the server'));
            rig.maxServerCopies = 1;
            final result = await rig.pass(SyncMoment.launch);

            expect(result.saves.map((s) => s.outcome), [
              SaveRunOutcome.downloaded,
              SaveRunOutcome.didNotSync,
            ]);
            expect(result.saves.last.notes, [SaveRunNote.capped]);
            expect(rig.transport.fetches, 1);
          });
        });

        group('a save gone here (NEO-366)', () {
          /// `.srm` synced holding `base`, then deleted here; the server
          /// still holds `base` (case 10).
          Future<(_Rig, FakeSaveRow)> goneHere({String? state}) async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('base'));
            final id = await rig.synced(
              'saves/Alpha.srm',
              _srm,
              row,
              _b('base'),
            );
            if (state != null) {
              final remote = (await rig.store.remoteOf(id, rig.connection))!;
              await rig.store.saveRemote(
                rig.connection,
                SyncRemote(
                  id: remote.id,
                  itemId: id,
                  provider: remote.provider,
                  scope: remote.scope,
                  serverId: remote.serverId,
                  baseRevision: remote.baseRevision,
                  baseHash: remote.baseHash,
                  serverTime: remote.serverTime,
                  state: state,
                  syncedFileTime: remote.syncedFileTime,
                  syncedFileSize: remote.syncedFileSize,
                  syncedCloudTime: remote.syncedCloudTime,
                ),
              );
            }
            return (rig, row);
          }

          /// [goneHere], recorded in sync in another folder too, gone from
          /// there as well.
          Future<(_Rig, FakeSaveRow)> goneFromTwo({String? state}) async {
            final (rig, row) = await goneHere(state: state);
            await rig.synced('saves/FCEUmm/Alpha.srm', _srm, row, _b('base'));
            return (rig, row);
          }

          /// The disk, the server and the kept copies, to show none moved.
          Future<String> filesAndServer(_Rig rig) async => [
            ...(await rig.files.snapshot()).entries.map(
              (e) => '${e.key} ${e.value}',
            ),
            for (final row in rig.server.rows)
              '${rig.server.factsOf(row)} ${_md5(row.bytes)}',
            ...rig.copies.copies.keys,
          ].join('\n');

          /// Runs [plan] after [arrange], and checks the save didn't sync
          /// with [notes], that its record says gone here with every other
          /// field as it was, and that no file, row or copy moved (but for
          /// a file [arrange] wrote, which [changes] says).
          Future<void> goneHereAfter(
            _Rig rig,
            GamePassPlan plan,
            SaveRunOutcome outcome,
            List<SaveRunNote> notes, {
            void Function()? arrange,
            SyncDeadline? deadline,
            bool changes = false,
          }) async {
            expect(plan[_srm]!.decision!.syncCase, SyncCase.deletedHere);
            expect(plan[_srm]!.decision!.action, SyncAction.download);
            final before = (await rig.remoteAt('saves/Alpha.srm'))!;
            final world = await filesAndServer(rig);
            arrange?.call();
            final result = await rig.run(plan, deadline: deadline);

            final save = result[_srm]!;
            expect(save, _outcome(outcome, [...notes, SaveRunNote.goneHere]));
            expect(save.launchSynced, isFalse);
            expect(save.bell, isFalse);
            final after = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(after.state, SyncRecordState.goneHere.stored);
            expect(
              _fields(after),
              _fields(before, state: SyncRecordState.goneHere),
            );
            expect(await rig.disk.anySideFile(), isFalse);
            expect(rig.copies.copies, isEmpty);
            expect(rig.transport.wroteAnything, isFalse);
            if (!changes) expect(await filesAndServer(rig), world);
          }

          test('its other record is marked first, the state alone; one that '
              'never synced isn\'t', () async {
            final (rig, _) = await goneFromTwo();
            final waiting = await rig.item('saves/Mesen/Alpha.srm', _srm);
            await rig.store.saveRemote(
              rig.connection,
              SyncRemote(
                itemId: waiting,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                state: SyncRecordState.conflictWaiting.stored,
              ),
            );
            final before = (await rig.remoteAt('saves/FCEUmm/Alpha.srm'))!;
            final own = (await rig.remoteAt('saves/Alpha.srm'))!;

            final result = await rig.pass(SyncMoment.launch);

            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(rig.store.remoteIdsGiven.last, own.id);
            expect(
              _fields((await rig.remoteAt('saves/FCEUmm/Alpha.srm'))!),
              _fields(before, state: SyncRecordState.goneHere),
            );
            expect(
              (await rig.remoteAt('saves/Mesen/Alpha.srm'))!.state,
              SyncRecordState.conflictWaiting.stored,
            );
          });

          test('marking its other record alone is noted too', () async {
            final (rig, _) = await goneFromTwo(
              state: SyncRecordState.goneHere.stored,
            );
            rig.transport.failNext(TransportCall.fetch);
            final result = await rig.pass(SyncMoment.launch);
            expect(result[_srm]!.notes, [
              SaveRunNote.fetchFailed,
              SaveRunNote.goneHere,
            ]);
          });

          test('marking its other record alone counts as written', () async {
            final (rig, _) = await goneFromTwo(
              state: SyncRecordState.goneHere.stored,
            );
            final result = await rig.pass(SyncMoment.sweep);

            expect(result[_srm], _outcome(SaveRunOutcome.recorded));
            expect(result.wroteAnything, isTrue);
          });

          test('it downloads, and its other record is marked, though the scan '
              'missed files', () async {
            final (rig, _) = await goneFromTwo();
            rig.files
              ..makeFolder('/home/deck/elsewhere')
              ..link(rig.path('saves/Linked'), '/home/deck/elsewhere');
            final result = await rig.pass(SyncMoment.launch);

            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(
              (await rig.remoteAt('saves/Alpha.srm'))!.state,
              SyncRecordState.synced.stored,
            );
            expect(
              (await rig.remoteAt('saves/FCEUmm/Alpha.srm'))!.state,
              SyncRecordState.goneHere.stored,
            );
          });

          test('its other record is marked when the game is held '
              'back', () async {
            final (rig, _) = await goneFromTwo();
            // `.rtc` asks, and `.state` can't be fetched to compare.
            final rtc = rig.row('Alpha.rtc', _b('base rtc'));
            rig.local('saves/Alpha.rtc', _b('rtc played here'));
            await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('base rtc'));
            rig.server.write(rtc, _b('rtc played elsewhere'));
            rig.row('Alpha.state', _fceumm, state: true);
            rig.local('states/Alpha.state', [..._fceumm.take(64), 1, 2, 3]);
            rig.places.notMd5.add('Alpha.state');
            rig.transport.failNext(TransportCall.fetch);

            final result = await rig.pass(SyncMoment.launch);

            expect(result.refusal, GamePassRefusal.held);
            for (final at in ['saves/Alpha.srm', 'saves/FCEUmm/Alpha.srm']) {
              expect(
                (await rig.remoteAt(at))!.state,
                SyncRecordState.goneHere.stored,
              );
            }
          });

          for (final offline in [false, true]) {
            test('its other record can\'t be written: the run stops, with '
                'nothing downloaded${offline ? ' (offline)' : ''}', () async {
              final (rig, _) = await goneFromTwo();
              if (offline) {
                rig.transport
                  ..failNext(TransportCall.listGameSaves)
                  ..failNext(TransportCall.listGameStates);
              }
              final plan = await rig.plan(SyncMoment.launch);
              rig.store.failRemoteWrites = 1;
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [
                  if (offline) SaveRunNote.refused,
                  SaveRunNote.recordWriteFailed,
                ]),
              );
              expect(result.stoppedEarly, isTrue);
              expect(result.wroteAnything, isFalse);
              expect(await rig.bytesAt('saves/Alpha.srm'), isNull);
              expect((await rig.remoteAt('saves/Alpha.srm'))!.state, isNull);
            });
          }

          test('its other record is another account\'s than the run\'s: '
              'refused', () async {
            final (rig, _) = await goneFromTwo();
            // Nothing recorded where a download would go.
            await rig.store.dropRemote(
              (await rig.itemAt('saves/Alpha.srm'))!.id,
              rig.connection,
            );
            await rig.item('saves/Alpha.srm', null);
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_srm]!.remote, isNull);
            expect(plan[_srm]!.goneRecords, hasLength(1));

            final result = await rig.run(
              plan,
              as: mode == _Mode.revisions
                  ? SyncConnection.neoSync(SyncScope.neoSync('user-2'))
                  : SyncConnection.romm(
                      SyncScope.romm(const RommAccount(id: 2)),
                    ),
            );

            expect(result.refusal, GamePassRefusal.otherConnection);
            expect(result.wroteAnything, isFalse);
          });

          group('a launch download that doesn\'t land records it, and '
              'writes no file', () {
            test('the fetch fails', () async {
              final (rig, _) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              rig.transport.failNext(TransportCall.fetch);
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.fetchFailed,
              ]);
            });

            test('the wait runs out before the fetch', () async {
              final (rig, _) = await goneHere();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              await goneHereAfter(
                rig,
                plan,
                SaveRunOutcome.didNotSync,
                [SaveRunNote.deadline],
                arrange: () => deadline.expired = true,
                deadline: deadline,
              );
              expect(rig.transport.fetches, 0);
            });

            test('the wait runs out after the fetch', () async {
              final (rig, _) = await goneHere();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              rig.transport.beforeFetch = (_) => deadline.expired = true;
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.deadline,
              ], deadline: deadline);
              expect(rig.transport.fetches, 1);
            });

            test('the wait runs out just before the rename', () async {
              final (rig, _) = await goneHere();
              final deadline = SwitchedDeadline();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              rig.disk.afterWriteSide = () => deadline.expired = true;
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.deadline,
              ], deadline: deadline);
              expect(rig.disk.calls, isNot(contains('replace')));
            });

            test('the row is bigger than a download may be', () async {
              final (rig, _) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              rig.maxDownloadBytes = 2;
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.capped,
              ]);
              expect(rig.transport.fetches, 0);
            });

            test('the pass took as many server copies as it may', () async {
              final (rig, _) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              rig.maxServerCopies = 0;
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.capped,
              ]);
            });

            test('its folder can\'t be made', () async {
              final (rig, _) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.refuseFolders = true;
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.noPlace,
              ]);
            });

            test('the side file can\'t be written', () async {
              final (rig, _) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.failWriteSide = true;
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.writeFailed,
              ]);
            });

            test('the rename fails', () async {
              final (rig, _) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.failReplace = true;
              await goneHereAfter(rig, plan, SaveRunOutcome.didNotSync, [
                SaveRunNote.writeFailed,
              ]);
            });

            test('a file appeared since the plan: it waits on return, and the '
                'next launch keeps it', () async {
              final (rig, row) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              await goneHereAfter(
                rig,
                plan,
                SaveRunOutcome.left,
                [SaveRunNote.changedSincePlan],
                arrange: () => rig.local('saves/Alpha.srm', _b('blank')),
                changes: true,
              );
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('blank'));

              final close = await rig.pass(SyncMoment.returnOrClose);
              expect(
                close[_srm]!.decision!.syncCase,
                SyncCase.goneHereThenFile,
              );
              expect(close[_srm]!.bell, isTrue);
              expect(rig.transport.wroteAnything, isFalse);
              expect(row.bytes, _b('base'));

              final next = await rig.pass(SyncMoment.launch);
              expect(next[_srm], _outcome(SaveRunOutcome.downloaded));
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
              expect(rig.copies.calls, ['firstSync']);
              expect(rig.copies.copies.values, [_b('blank')]);
            });

            test('a file appeared just before the rename', () async {
              final (rig, _) = await goneHere();
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.afterWriteSide = () =>
                  rig.local('saves/Alpha.srm', _b('blank'));
              await goneHereAfter(rig, plan, SaveRunOutcome.left, [
                SaveRunNote.changedSincePlan,
              ], changes: true);
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('blank'));
            });

            test(
              'a record write that fails stops the run, as any does',
              () async {
                final (rig, _) = await goneHere();
                final plan = await rig.plan(SyncMoment.launch);
                rig.transport.failNext(TransportCall.fetch);
                rig.store.failRemoteWrites = 1;
                final result = await rig.run(plan);

                expect(
                  result[_srm],
                  _outcome(SaveRunOutcome.didNotSync, [
                    SaveRunNote.recordWriteFailed,
                  ]),
                );
                expect(rig.transport.fetches, 0, reason: 'marked first');
                expect(result.stoppedEarly, isTrue);
                expect(
                  (await rig.remoteAt('saves/Alpha.srm'))!.state,
                  isNot(SyncRecordState.goneHere.stored),
                );
              },
            );
          });

          test('a record already gone here isn\'t written again', () async {
            final (rig, _) = await goneHere(
              state: SyncRecordState.goneHere.stored,
            );
            final plan = await rig.plan(SyncMoment.launch);
            rig.transport.failNext(TransportCall.fetch);
            final result = await rig.run(plan);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.fetchFailed]),
            );
            expect(result.wroteAnything, isFalse);
          });

          test('a record item that can\'t be moved leaves the save alone, '
              'marked gone where it was', () async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('base'));
            final id = await rig.item('old/Alpha.srm', _srm);
            await rig.store.saveRemote(
              rig.connection,
              SyncRemote(
                itemId: id,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                serverId: row.id,
                baseHash: _md5(_b('base')),
                syncedFileTime: 1,
                syncedFileSize: 4,
              ),
            );
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_srm]!.moveItem, isTrue);
            expect(plan[_srm]!.decision!.syncCase, SyncCase.deletedHere);
            await rig.store.createItem(rig.path('saves/Alpha.srm'));
            final before = (await rig.remoteAt('old/Alpha.srm'))!;
            final world = await filesAndServer(rig);
            final result = await rig.run(plan);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.left, [
                SaveRunNote.moveRefused,
                SaveRunNote.goneHere,
              ]),
            );
            expect(await filesAndServer(rig), world);
            expect(await rig.remoteAt('saves/Alpha.srm'), isNull);
            expect(
              _fields((await rig.remoteAt('old/Alpha.srm'))!),
              _fields(before, state: SyncRecordState.goneHere),
            );
          });

          test('a record whose own file is there, though the emulator doesn\'t '
              'read it, is never marked nor moved: a download gets its own '
              'record', () async {
            for (final (moment, fails) in [
              (SyncMoment.returnOrClose, false),
              (SyncMoment.sweep, false),
              (SyncMoment.launch, true),
              (SyncMoment.launch, false),
            ]) {
              final (rig, row) = await goneHere();
              await rig.store.moveItem(
                (await rig.itemAt('saves/Alpha.srm'))!.id,
                rig.path('saves/FCEUmm/Alpha.srm'),
              );
              rig.local('saves/FCEUmm/Alpha.srm', _b('base'));
              rig.layout.notRead.add(rig.path('saves/FCEUmm/Alpha.srm'));
              final id = (await rig.itemAt('saves/FCEUmm/Alpha.srm'))!.id;
              final before = await rig.world(['saves/FCEUmm/Alpha.srm']);
              final moves = rig.store.moves;
              if (fails) rig.transport.failNext(TransportCall.fetch);

              final result = await rig.pass(moment);

              final lands = moment == SyncMoment.launch && !fails;
              expect(result.wroteAnything, lands);
              expect(result[_srm]!.notes, [if (fails) SaveRunNote.fetchFailed]);
              expect(rig.store.moves, moves);
              expect((await rig.itemAt('saves/FCEUmm/Alpha.srm'))!.id, id);
              if (lands) {
                expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
                final own = (await rig.itemAt('saves/Alpha.srm'))!;
                expect(own.id, isNot(id));
                expect(await rig.store.identityOf(own.id), _srm);
                expect(
                  (await rig.remoteAt('saves/Alpha.srm'))!.serverId,
                  row.id,
                );
                expect(
                  (await rig.remoteAt('saves/FCEUmm/Alpha.srm'))!.state,
                  isNull,
                );
              } else {
                expect(await rig.world(['saves/FCEUmm/Alpha.srm']), before);
              }
            }
          });

          test('its download place can\'t be told: marked where it was, and '
              'left there', () async {
            final (rig, _) = await goneHere();
            await rig.store.moveItem(
              (await rig.itemAt('saves/Alpha.srm'))!.id,
              rig.path('saves/FCEUmm/Alpha.srm'),
            );
            rig.files.makeFolder(rig.path('saves/Alpha.srm'));
            final moves = rig.store.moves;
            final before = (await rig.remoteAt('saves/FCEUmm/Alpha.srm'))!;

            final result = await rig.pass(SyncMoment.launch);

            expect(result[_srm], _outcome(SaveRunOutcome.recorded));
            expect(rig.store.moves, moves);
            expect(
              _fields((await rig.remoteAt('saves/FCEUmm/Alpha.srm'))!),
              _fields(before, state: SyncRecordState.goneHere),
            );
            expect((await rig.pass(SyncMoment.sweep)).wroteAnything, isFalse);
          });

          test('already told it waits for a launch, it stays told', () async {
            final (rig, _) = await goneHere(
              state: SyncRecordState.goneHereTold.stored,
            );
            final result = await rig.pass(SyncMoment.sweep);
            expect(result.wroteAnything, isFalse);
            expect(
              (await rig.remoteAt('saves/Alpha.srm'))!.state,
              SyncRecordState.goneHereTold.stored,
            );
          });

          test('a launch whose download lands clears it', () async {
            final (rig, _) = await goneHere(
              state: SyncRecordState.goneHere.stored,
            );
            final result = await rig.pass(SyncMoment.launch);

            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(result[_srm]!.launchSynced, isTrue);
            expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
            expect(
              (await rig.remoteAt('saves/Alpha.srm'))!.state,
              SyncRecordState.synced.stored,
            );
          });

          test('return and the sweep record it, and write no file', () async {
            for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
              final (rig, _) = await goneHere();
              final world = await filesAndServer(rig);
              final result = await rig.pass(moment);

              expect(result[_srm], _outcome(SaveRunOutcome.recorded));
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHere.stored,
              );
              expect(await filesAndServer(rig), world);
            }
          });

          test('case 11 drops the record', () async {
            final (rig, row) = await goneHere(
              state: SyncRecordState.goneHere.stored,
            );
            rig.server.rows.remove(row);
            final result = await rig.pass(SyncMoment.sweep);

            expect(result[_srm], _outcome(SaveRunOutcome.dropped));
            expect(await rig.remoteAt('saves/Alpha.srm'), isNull);
          });

          group('then a blank file (10b)', () {
            Future<(_Rig, FakeSaveRow)> blank() async {
              final (rig, row) = await goneHere(
                state: SyncRecordState.goneHere.stored,
              );
              rig.local('saves/Alpha.srm', _b('blank'));
              return (rig, row);
            }

            test('on return and in the sweep: nothing uploaded, the server\'s '
                'copy intact, still gone here, and the bell rings as it '
                'starts waiting', () async {
              for (final moment in [
                SyncMoment.returnOrClose,
                SyncMoment.sweep,
              ]) {
                final (rig, row) = await blank();
                final world = await filesAndServer(rig);
                final result = await rig.pass(moment, launchSynced: {_srm});

                expect(
                  result[_srm]!.decision!.syncCase,
                  SyncCase.goneHereThenFile,
                );
                expect(result[_srm], _outcome(SaveRunOutcome.recorded));
                expect(result[_srm]!.bell, isTrue);
                expect(rig.transport.wroteAnything, isFalse);
                expect(row.bytes, _b('base'));
                expect(await filesAndServer(rig), world);
                expect(
                  (await rig.remoteAt('saves/Alpha.srm'))!.state,
                  SyncRecordState.goneHereTold.stored,
                );
              }
            });

            test('at the next launch: the server\'s copy comes down, the '
                'blank file is kept and never tidied away, and the bell '
                'rings', () async {
              final (rig, _) = await blank();
              final result = await rig.pass(SyncMoment.launch);

              final save = result[_srm]!;
              expect(save, _outcome(SaveRunOutcome.downloaded));
              expect(save.decision!.syncCase, SyncCase.goneHereThenFile);
              expect(save.bell, isTrue);
              expect(save.launchSynced, isTrue);
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
              expect(rig.copies.calls, ['firstSync']);
              expect(rig.copies.copies[save.keptCopy], _b('blank'));
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.synced.stored,
              );
              final again = await rig.plan(SyncMoment.launch);
              expect(again[_srm]!.decision!.syncCase, SyncCase.inSync);

              // A choice already made: an emulator that ignores this
              // download (the blank file back) is reset and downloaded
              // again at the next launch, never asked about.
              expect(save.launchDownload!.chosenServerCopy, isTrue);
              rig.local('saves/Alpha.srm', _b('blank'));
              rig.launchDownloads = (path) =>
                  path == rig.path('saves/Alpha.srm')
                  ? save.launchDownload
                  : null;
              final ignored = await rig.plan(SyncMoment.launch);
              expect(ignored.asks, isFalse);
              expect(
                ignored[_srm]!.decision!.syncCase,
                SyncCase.launchDownloadIgnored,
              );
              expect(
                ignored[_srm]!.decision!.action,
                SyncAction.resetThenDownload,
              );
            });

            test('the same bytes as the server\'s are adopted', () async {
              final (rig, _) = await goneHere(
                state: SyncRecordState.goneHere.stored,
              );
              rig.local('saves/Alpha.srm', _b('base'));
              final result = await rig.pass(SyncMoment.sweep);

              expect(result[_srm], _outcome(SaveRunOutcome.adopted));
              expect(rig.transport.wroteAnything, isFalse);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.synced.stored,
              );
            });

            test('with the server\'s copy gone too, it goes up as new on '
                'return', () async {
              final (rig, row) = await blank();
              rig.server.rows.remove(row);
              final result = await rig.pass(SyncMoment.returnOrClose);

              expect(result[_srm], _outcome(SaveRunOutcome.uploadedAsNew));
              expect(rig.transport.creates, 1);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.synced.stored,
              );
            });

            test('with its kind not listed in full, nothing happens', () async {
              final (rig, row) = await blank();
              // Gone from the server too, but the listing can't show it:
              // the saves aren't listed, the states are.
              rig.server.rows.remove(row);
              rig.transport.failNext(TransportCall.listGameSaves);
              final world = await filesAndServer(rig);
              final plan = await rig.plan(SyncMoment.returnOrClose);
              expect(plan.failure, isNull);
              expect(plan[_srm]!.decision!.syncCase, SyncCase.undetermined);
              final result = await rig.run(plan);

              expect(result[_srm], _outcome(SaveRunOutcome.nothing));
              expect(rig.transport.wroteAnything, isFalse);
              expect(await filesAndServer(rig), world);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHere.stored,
              );
            });
          });

          group('while the server can\'t be told', () {
            test('its kind not listed in full: a synced save whose file is '
                'gone here records it, at every moment that writes', () async {
              for (final moment in [
                SyncMoment.launch,
                SyncMoment.returnOrClose,
                SyncMoment.sweep,
              ]) {
                final (rig, _) = await goneHere();
                final before = (await rig.remoteAt('saves/Alpha.srm'))!;
                final world = await filesAndServer(rig);
                rig.transport.failNext(TransportCall.listGameSaves);
                final result = await rig.pass(moment);

                expect(result[_srm]!.decision!.syncCase, SyncCase.undetermined);
                expect(result[_srm], _outcome(SaveRunOutcome.recorded));
                expect(
                  _fields((await rig.remoteAt('saves/Alpha.srm'))!),
                  _fields(before, state: SyncRecordState.goneHere),
                );
                expect(await filesAndServer(rig), world);
                expect(rig.transport.fetches, 0);
              }
            });

            test(
              'the listing failed: the plan holds only the synced saves '
              'gone here, and the run records them and nothing else',
              () async {
                final (rig, _) = await goneHere();
                // Present here: never recorded.
                final rtc = rig.row('Alpha.rtc', _b('base rtc'));
                rig.local('saves/Alpha.rtc', _b('base rtc'));
                await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('base rtc'));
                // A record made only to wait for a first meeting: never synced.
                final id = await rig.item('states/Alpha.state', _st);
                await rig.store.saveRemote(
                  rig.connection,
                  SyncRemote(
                    itemId: id,
                    provider: rig.connection.provider,
                    scope: rig.connection.scopeKey,
                    state: SyncRecordState.conflictWaiting.stored,
                  ),
                );
                final before = (await rig.remoteAt('saves/Alpha.srm'))!;
                final others = await rig.world([
                  'saves/Alpha.rtc',
                  'states/Alpha.state',
                ]);
                final world = await filesAndServer(rig);
                rig.transport
                  ..failNext(TransportCall.listGameSaves)
                  ..failNext(TransportCall.listGameStates);
                final plan = await rig.plan(SyncMoment.sweep);
                expect(plan.failure, GamePassFailure.listingFailed);
                expect(plan.saves.map((s) => s.identity), [_srm]);
                expect(plan[_srm]!.decision!.state, SyncRecordState.goneHere);
                expect(rig.files.hashed, isEmpty);
                final result = await rig.run(plan);

                expect(result.refusal, GamePassRefusal.planFailed);
                expect(
                  result[_srm],
                  _outcome(SaveRunOutcome.didNotSync, [
                    SaveRunNote.refused,
                    SaveRunNote.goneHere,
                  ]),
                );
                expect(result.wroteAnything, isTrue);
                expect(
                  _fields((await rig.remoteAt('saves/Alpha.srm'))!),
                  _fields(before, state: SyncRecordState.goneHere),
                );
                expect(
                  await rig.world(['saves/Alpha.rtc', 'states/Alpha.state']),
                  others,
                );
                expect(await filesAndServer(rig), world);
              },
            );

            test('the listing failed: a save already gone here, or whose '
                'place can\'t be told, is written nothing', () async {
              final (rig, _) = await goneHere(
                state: SyncRecordState.goneHere.stored,
              );
              rig.transport
                ..failNext(TransportCall.listGameSaves)
                ..failNext(TransportCall.listGameStates);
              final plan = await rig.plan(SyncMoment.sweep);
              expect(plan[_srm]!.decision!.state, SyncRecordState.goneHere);
              final result = await rig.run(plan);
              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.refused]),
              );
              expect(result.wroteAnything, isFalse);

              final (other, _) = await goneHere();
              // Something the scan leaves out is where a download would go.
              other.files.makeFolder(other.path('saves/Alpha.srm'));
              other.transport
                ..failNext(TransportCall.listGameSaves)
                ..failNext(TransportCall.listGameStates);
              final unknown = await other.plan(SyncMoment.sweep);
              expect(unknown.saves, isEmpty);

              // The scan isn't complete, but the save's own place could be
              // seen: it is gone here all the same.
              final (partly, _) = await goneHere();
              partly.files
                ..makeFolder('/home/deck/elsewhere')
                ..link(partly.path('saves/Linked'), '/home/deck/elsewhere');
              partly.transport
                ..failNext(TransportCall.listGameSaves)
                ..failNext(TransportCall.listGameStates);
              final incomplete = await partly.plan(SyncMoment.sweep);
              expect(incomplete[_srm]!.goneRecords, hasLength(1));
              await partly.run(incomplete);
              expect(
                (await partly.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHere.stored,
              );
            });

            test('a failed plan records nothing for a file here, nor for a '
                'record that never synced, whatever its decision', () async {
              final (rig, _) = await goneHere();
              rig.transport
                ..failNext(TransportCall.listGameSaves)
                ..failNext(TransportCall.listGameStates);
              final plan = await rig.plan(SyncMoment.sweep);
              final save = plan[_srm]!;
              final remote = save.remote!;
              SavePlan altered({SaveFacts? facts, SyncRemote? record}) =>
                  SavePlan(
                    identity: save.identity,
                    kind: save.kind,
                    item: save.item,
                    remote: record ?? remote,
                    facts: facts ?? save.facts,
                    decision: save.decision,
                    downloadPath: save.downloadPath,
                  );
              final before = await rig.world(['saves/Alpha.srm']);
              for (final changed in [
                altered(
                  facts: SaveFacts(
                    kind: save.kind,
                    here: const LocalPresent('blank'),
                    server: const ServerUnknown(),
                    record: save.facts!.record,
                  ),
                ),
                altered(
                  record: SyncRemote(
                    id: remote.id,
                    itemId: remote.itemId,
                    provider: remote.provider,
                    scope: remote.scope,
                    state: SyncRecordState.conflictWaiting.stored,
                  ),
                ),
              ]) {
                final result = await rig.run(
                  GamePassPlan(
                    moment: SyncMoment.sweep,
                    failure: GamePassFailure.listingFailed,
                    saves: [changed],
                  ),
                );
                expect(result.wroteAnything, isFalse);
              }
              expect(await rig.world(['saves/Alpha.srm']), before);
            });

            group('an item under the game\'s folders, its save known to '
                'nothing else', () {
              final beta = SaveGame(
                system: 'nes',
                romFileName: 'Beta.nes',
                extensions: const ['nes', 'zip'],
              );
              const at = 'saves/FCEUmm/Alpha.srm';

              /// A record at [relative] as the old provider code made it,
              /// unless given an [identity], its file gone.
              Future<(_Rig, int)> unnamed({
                String relative = at,
                SaveIdentity? identity,
              }) async {
                final rig = _Rig(mode)..library = [_alpha, beta];
                rig.files.makeFolder(rig.path('saves'));
                final row = rig.row('Alpha.srm', _b('base'));
                final id = await rig.synced(
                  relative,
                  identity,
                  row,
                  _b('base'),
                );
                return (rig, id);
              }

              Future<GamePassPlan> offline(_Rig rig) {
                rig.transport
                  ..failNext(TransportCall.listGameSaves)
                  ..failNext(TransportCall.listGameStates);
                return rig.plan(SyncMoment.launch);
              }

              test('is marked, the state alone, and once', () async {
                final (rig, id) = await unnamed();
                final before = (await rig.remoteAt(at))!;
                final plan = await offline(rig);
                expect(plan.saves.single.goneRecords.single.item.id, id);
                final result = await rig.run(plan);

                expect(result[_srm]!.notes.first, SaveRunNote.refused);
                expect(
                  _fields((await rig.remoteAt(at))!),
                  _fields(before, state: SyncRecordState.goneHere),
                );
                expect(await rig.store.identityOf(id), isNull);
                expect(rig.store.moves, 0);
                expect(rig.files.hashed, isEmpty);

                final again = await rig.run(await offline(rig));
                expect(again.wroteAnything, isFalse);
              });

              final others = [
                (
                  'recorded as another game\'s',
                  GameSaveIdentity(beta.key, SaveKind.save, '.srm'),
                ),
                (
                  'recorded as a folder file',
                  const FolderFileIdentity('dolphin', 'a.gci'),
                ),
                ('recorded as another system\'s card', _snesCard),
              ];
              for (final (what, identity) in others) {
                test('is marked when its path means the game\'s now, though '
                    '$what, which stays', () async {
                  final (rig, id) = await unnamed(identity: identity);
                  final before = (await rig.remoteAt(at))!;
                  await rig.run(await offline(rig));
                  expect(
                    _fields((await rig.remoteAt(at))!),
                    _fields(before, state: SyncRecordState.goneHere),
                  );
                  expect(await rig.store.identityOf(id), identity);
                  expect(rig.store.moves, 0);
                });
              }

              test('is told from another game\'s without asking the whole '
                  'library about it', () async {
                final asked = <int>[];
                for (final many in [false, true]) {
                  final (rig, _) = await unnamed(relative: 'saves/Beta.srm');
                  if (many) {
                    for (final name in ['Beta.rtc', 'Beta.sav', 'Gamma.srm']) {
                      await rig.item('saves/$name', null);
                    }
                  }
                  final other = _CountedGame(beta);
                  rig.library = [_alpha, other];
                  expect((await offline(rig)).saves, isEmpty);
                  asked.add(other.asked);
                }
                expect(asked.last, asked.first);
              });

              for (final (what, relative, identity) in [
                ('another game\'s by its name', 'saves/Beta.srm', null),
                ('no game\'s', 'saves/Gamma.srm', null),
                for (final (what, identity) in others)
                  (what, 'saves/Beta.srm', identity),
              ]) {
                test('is left alone when it is $what', () async {
                  final (rig, _) = await unnamed(
                    relative: relative,
                    identity: identity,
                  );
                  expect((await offline(rig)).saves, isEmpty);
                });
              }

              test('is left alone when the scan missed files', () async {
                final (rig, _) = await unnamed();
                rig.files
                  ..makeFolder('/home/deck/elsewhere')
                  ..link(rig.path('saves/Linked'), '/home/deck/elsewhere')
                  ..probed.clear();
                expect((await offline(rig)).saves, isEmpty);
                expect(rig.files.probed, isNot(contains(rig.path(at))));
              });

              test('is left alone when its file can\'t be told', () async {
                final (rig, _) = await unnamed();
                rig.files.pipe(rig.path(at));
                expect((await offline(rig)).saves, isEmpty);
              });

              test('is left alone when the scan found its file, without '
                  'asking for it again', () async {
                final (rig, _) = await unnamed();
                rig.local(at, _b('base'));
                rig.files.probed.clear();
                expect((await offline(rig)).saves, isEmpty);
                expect(rig.files.probed, isNot(contains(rig.path(at))));
              });

              test('of another game is not looked for on the disk', () async {
                final (rig, _) = await unnamed(relative: 'saves/Beta.srm');
                rig.files.probed.clear();
                expect((await offline(rig)).saves, isEmpty);
                expect(
                  rig.files.probed,
                  isNot(contains(rig.path('saves/Beta.srm'))),
                );
              });

              test('is marked beside a file here, which isn\'t read', () async {
                final (rig, _) = await unnamed();
                rig.local('saves/Alpha.srm', _b('here'));
                final plan = await offline(rig);
                expect(plan[_srm]!.didNotSync, isTrue);
                final result = await rig.run(plan);
                expect(
                  (await rig.remoteAt(at))!.state,
                  SyncRecordState.goneHere.stored,
                );
                expect(result[_srm]!.notes, [
                  SaveRunNote.refused,
                  SaveRunNote.goneHere,
                ]);
                expect(rig.files.hashed, isEmpty);
              });

              test('is left alone when it never synced', () async {
                final rig = _Rig(mode);
                rig.files.makeFolder(rig.path('saves'));
                final id = await rig.item(at, null);
                await rig.store.saveRemote(
                  rig.connection,
                  SyncRemote(
                    itemId: id,
                    provider: rig.connection.provider,
                    scope: rig.connection.scopeKey,
                    state: SyncRecordState.conflictWaiting.stored,
                  ),
                );
                expect((await offline(rig)).saves, isEmpty);
              });

              test('is left alone when it is another provider\'s '
                  'only', () async {
                final rig = _Rig(mode);
                rig.files.makeFolder(rig.path('saves'));
                final id = await rig.item(at, null);
                await rig.store.addRawRemote(
                  SyncRemote(
                    itemId: id,
                    provider: mode == _Mode.revisions
                        ? SyncRemote.romm
                        : SyncRemote.neoSync,
                    baseHash: _md5(_b('base')),
                  ),
                );
                expect((await offline(rig)).saves, isEmpty);
              });

              test('that can\'t be written stops the run', () async {
                final (rig, _) = await unnamed();
                final row = rig.row('Alpha.rtc', _b('rtc'));
                await rig.synced('saves/Alpha.rtc', _rtc, row, _b('rtc'));
                final plan = await offline(rig);
                expect(plan.saves, hasLength(2));
                rig.store.failRemoteWrites = 1;
                final result = await rig.run(plan);

                expect(result.stoppedEarly, isTrue);
                expect(result.wroteAnything, isFalse);
                expect(result.saves.map((s) => s.notes), [
                  [SaveRunNote.refused, SaveRunNote.recordWriteFailed],
                  [SaveRunNote.refused, SaveRunNote.stopped],
                ]);
              });
            });

            test('a held launch records a save gone here whose server side '
                'can\'t be told', () async {
              final rig = _Rig(mode);
              // `.rtc` changed on both sides asks; `.state` must be fetched
              // to compare, and its fetch fails: the game is held back.
              final rtc = rig.row('Alpha.rtc', _b('base rtc'));
              rig.local('saves/Alpha.rtc', _b('rtc played here'));
              await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('base rtc'));
              rig.server.write(rtc, _b('rtc played elsewhere'));
              rig.row('Alpha.state', _fceumm, state: true);
              rig.local('states/Alpha.state', [..._fceumm.take(64), 1, 2, 3]);
              rig.places.notMd5.add('Alpha.state');
              // `.srm` is gone here, and the row its record names is listed
              // as another save's: its server side can't be told.
              final id = await rig.item('saves/Alpha.srm', _srm);
              await rig.store.saveRemote(
                rig.connection,
                SyncRemote(
                  itemId: id,
                  provider: rig.connection.provider,
                  scope: rig.connection.scopeKey,
                  serverId: rig.server.factsOf(rtc).id,
                  baseHash: _md5(_b('base')),
                  syncedFileTime: 1,
                  syncedFileSize: 4,
                ),
              );
              rig.transport.failNext(TransportCall.fetch);
              final plan = await rig.plan(SyncMoment.launch);
              expect(plan.hold, GamePassHold.fetchFailed);
              expect(plan[_srm]!.decision!.syncCase, SyncCase.undetermined);
              expect(plan[_srm]!.decision!.state, SyncRecordState.goneHere);
              final result = await rig.run(plan);

              expect(result[_srm]!.notes, [
                SaveRunNote.refused,
                SaveRunNote.goneHere,
              ]);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHere.stored,
              );
              expect(rig.transport.wroteAnything, isFalse);
            });

            test(
              'the listing failed at status only: nothing is planned',
              () async {
                final (rig, _) = await goneHere();
                rig.transport
                  ..failNext(TransportCall.listGameSaves)
                  ..failNext(TransportCall.listGameStates);
                final plan = await rig.plan(SyncMoment.statusOnly);
                expect(plan.failure, GamePassFailure.listingFailed);
                expect(plan.saves, isEmpty);
              },
            );

            test('the wait ran out while listing: recorded too', () async {
              final (rig, _) = await goneHere();
              final deadline = SyncDeadline.passed();
              final plan = await rig.plan(
                SyncMoment.launch,
                deadline: deadline,
              );
              expect(plan.failure, GamePassFailure.deadlinePassed);
              final result = await rig.run(plan, deadline: deadline);

              expect(result[_srm]!.notes, [
                SaveRunNote.refused,
                SaveRunNote.goneHere,
              ]);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHere.stored,
              );
              expect(rig.transport.calls, isEmpty);
            });

            test('a failed plan run under another account, at another '
                'moment or with a choice writes nothing', () async {
              final (rig, _) = await goneHere();
              rig.transport
                ..failNext(TransportCall.listGameSaves)
                ..failNext(TransportCall.listGameStates);
              final plan = await rig.plan(SyncMoment.sweep);
              expect(plan.saves, isNotEmpty);
              final before = await rig.world(['saves/Alpha.srm']);
              for (final run in [
                () => rig.run(
                  plan,
                  as: mode == _Mode.revisions
                      ? SyncConnection.neoSync(SyncScope.neoSync('user-2'))
                      : SyncConnection.romm(
                          SyncScope.romm(const RommAccount(id: 2)),
                        ),
                ),
                () => rig.run(plan, moment: SyncMoment.returnOrClose),
                () => rig.run(plan, choice: PlayerChoice.server),
              ]) {
                final result = await run();
                expect(result.wroteAnything, isFalse);
                expect(
                  result[_srm],
                  _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.refused]),
                );
              }
              expect(await rig.world(['saves/Alpha.srm']), before);
            });

            test('offline at the launch, a blank file, back online: nothing '
                'uploaded, one bell while it waits, and the next launch '
                'takes the server\'s copy', () async {
              final (rig, row) = await goneHere();
              // The launch, offline: nothing listed.
              rig.transport
                ..failNext(TransportCall.listGameSaves)
                ..failNext(TransportCall.listGameStates);
              final launch = await rig.pass(SyncMoment.launch);
              expect(launch.refusal, GamePassRefusal.planFailed);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHere.stored,
              );

              // The emulator makes a blank save; the game closes, online.
              rig.local('saves/Alpha.srm', _b('blank'));
              final close = await rig.pass(
                SyncMoment.returnOrClose,
                launchSynced: launch.launchSynced,
              );
              final sweep = await rig.pass(SyncMoment.sweep);
              final again = await rig.pass(SyncMoment.sweep);
              expect(rig.transport.wroteAnything, isFalse);
              expect(row.bytes, _b('base'));
              expect(
                [
                  for (final pass in [close, sweep, again]) pass.notices.length,
                ],
                [1, 0, 0],
              );
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHereTold.stored,
              );

              // The next launch puts the server's copy back, the blank kept
              // and never tidied away, and says so.
              final next = await rig.pass(SyncMoment.launch);
              expect(next[_srm], _outcome(SaveRunOutcome.downloaded));
              expect(next[_srm]!.bell, isTrue);
              expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
              expect(rig.copies.calls, ['firstSync']);
              expect(rig.copies.copies.values, [_b('blank')]);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.synced.stored,
              );
            });
          });

          test('the bug\'s scenario: a launch whose fetch fails, a blank file, '
              'a close; then the next launch', () async {
            final (rig, row) = await goneHere();
            // The launch: the server's copy can't be fetched.
            final plan = await rig.plan(SyncMoment.launch);
            rig.transport.failNext(TransportCall.fetch);
            final launch = await rig.run(plan);
            expect(launch[_srm]!.outcome, SaveRunOutcome.didNotSync);
            expect(await rig.bytesAt('saves/Alpha.srm'), isNull);

            // The emulator makes a blank save; the game closes.
            rig.local('saves/Alpha.srm', _b('blank'));
            final close = await rig.pass(
              SyncMoment.returnOrClose,
              launchSynced: launch.launchSynced,
            );
            expect(close[_srm]!.outcome, isNot(SaveRunOutcome.uploaded));
            expect(rig.transport.wroteAnything, isFalse);
            expect(row.bytes, _b('base'));

            // The close told the player; the sweeps leave it, quietly.
            expect(close.notices.map((s) => s.identity), [_srm]);
            for (var i = 0; i < 2; i++) {
              final sweep = await rig.pass(SyncMoment.sweep);
              expect(sweep.notices, isEmpty);
            }
            expect(rig.transport.wroteAnything, isFalse);

            // The next launch puts the server's copy back, the blank kept.
            final next = await rig.pass(SyncMoment.launch);
            expect(next[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(await rig.bytesAt('saves/Alpha.srm'), _b('base'));
            expect(rig.copies.copies.values, [_b('blank')]);
            expect(next.notices.map((s) => s.identity), [_srm]);
            expect(row.bytes, _b('base'));
          });

          test(
            'a launch held back records it, and nothing else moves',
            () async {
              final (rig, _) = await goneHere();
              // `.rtc` changed on both sides asks; `.state` must be fetched
              // to compare, and its fetch fails: the game is held back.
              final rtc = rig.row('Alpha.rtc', _b('base rtc'));
              rig.local('saves/Alpha.rtc', _b('rtc played here'));
              await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('base rtc'));
              rig.server.write(rtc, _b('rtc played elsewhere'));
              rig.row('Alpha.state', _fceumm, state: true);
              rig.local('states/Alpha.state', [..._fceumm.take(64), 1, 2, 3]);
              rig.places.notMd5.add('Alpha.state');
              rig.transport.failNext(TransportCall.fetch);
              final plan = await rig.plan(SyncMoment.launch);
              expect(plan.hold, GamePassHold.fetchFailed);
              expect(plan[_srm]!.decision!.state, SyncRecordState.goneHere);
              final rtcBefore = await rig.world(['saves/Alpha.rtc']);
              final result = await rig.run(plan);

              expect(result.refusal, GamePassRefusal.held);
              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [
                  SaveRunNote.refused,
                  SaveRunNote.goneHere,
                ]),
              );
              for (final id in [_rtc, _st]) {
                expect(
                  result[id],
                  _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.refused]),
                );
              }
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.state,
                SyncRecordState.goneHere.stored,
              );
              expect(await rig.world(['saves/Alpha.rtc']), rtcBefore);
              expect(rig.transport.wroteAnything, isFalse);
              expect(rig.copies.copies, isEmpty);
            },
          );

          test('a held plan whose record write fails notes every later save '
              'stopped', () async {
            final rig = _Rig(mode);
            for (final (name, id) in [
              ('Alpha.srm', _srm),
              ('Alpha.rtc', _rtc),
            ]) {
              final row = rig.row(name, _b('base $name'));
              await rig.synced('saves/$name', id, row, _b('base $name'));
            }
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.saves.map((s) => s.decision!.syncCase), [
              SyncCase.deletedHere,
              SyncCase.deletedHere,
            ]);
            final held = GamePassPlan(
              moment: SyncMoment.launch,
              hold: GamePassHold.fetchFailed,
              saves: [
                for (final save in plan.saves)
                  SavePlan(
                    identity: save.identity,
                    kind: save.kind,
                    item: save.item,
                    remote: save.remote,
                    listedRow: save.listedRow,
                    facts: save.facts,
                    decision: const SyncDecision(
                      syncCase: SyncCase.deletedHere,
                      action: SyncAction.none,
                      state: SyncRecordState.goneHere,
                      status: SyncStatus.newerOnServer,
                    ),
                    downloadPath: save.downloadPath,
                    goneRecords: save.goneRecords,
                    notes: const [SaveNote.heldBack],
                  ),
              ],
            );
            rig.store.failRemoteWrites = 1;
            final result = await rig.run(held);

            expect(result.refusal, GamePassRefusal.held);
            expect(result.stoppedEarly, isTrue);
            expect(result.saves.map((s) => s.notes), [
              [SaveRunNote.refused, SaveRunNote.recordWriteFailed],
              [SaveRunNote.refused, SaveRunNote.stopped],
            ]);
            expect(
              (await rig.remoteAt('saves/Alpha.rtc'))!.state,
              isNot(SyncRecordState.goneHere.stored),
            );
          });

          test('this device\'s choice at a launch downloads nothing, and '
              'records it', () async {
            final (rig, _) = await goneHere();
            final rtc = rig.row('Alpha.rtc', _b('base rtc'));
            rig.local('saves/Alpha.rtc', _b('rtc played here'));
            await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('base rtc'));
            rig.server.write(rtc, _b('rtc played elsewhere'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.asks, isTrue);
            final result = await rig.run(plan, choice: PlayerChoice.thisDevice);

            expect(result[_srm], _outcome(SaveRunOutcome.recorded));
            expect(await rig.bytesAt('saves/Alpha.srm'), isNull);
            expect(
              (await rig.remoteAt('saves/Alpha.srm'))!.state,
              SyncRecordState.goneHere.stored,
            );
          });
        });

        group('an item with no identity, as the old provider code makes', () {
          /// `.srm` recorded in sync with a row holding `base`, its item with
          /// no identity, and [here] in the file.
          Future<(_Rig, int, FakeSaveRow)> unnamed([
            String here = 'base',
          ]) async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b(here));
            final id = await rig.synced(
              'saves/Alpha.srm',
              null,
              row,
              _b('base'),
            );
            return (rig, id, row);
          }

          for (final moment in [
            SyncMoment.launch,
            SyncMoment.returnOrClose,
            SyncMoment.sweep,
          ]) {
            test('is given its save\'s at a pass that finds it in sync, once '
                '(${moment.name})', () async {
              final (rig, id, _) = await unnamed();
              final plan = await rig.plan(moment);
              expect(plan[_srm]!.decision!.action, SyncAction.none);
              final before = _fields((await rig.remoteAt('saves/Alpha.srm'))!);

              final result = await rig.run(plan);

              expect(result[_srm], _outcome(SaveRunOutcome.nothing));
              expect(result.wroteAnything, isTrue);
              expect(await rig.store.identityOf(id), _srm);
              expect(
                _fields((await rig.remoteAt('saves/Alpha.srm'))!),
                before,
                reason: 'only the item is written',
              );

              // The next pass has nothing left to write.
              final again = await rig.pass(moment);
              expect(again.wroteAnything, isFalse);
              expect(rig.store.identityWrites, 1);
            });
          }

          test('counts as written, with nothing else to write', () async {
            final (rig, id, _) = await unnamed();
            // The file check is recorded at this pass, not at the next.
            await rig.pass(SyncMoment.sweep);
            await rig.store.setIdentity(id, null);

            final result = await rig.pass(SyncMoment.sweep);

            expect(result.wroteAnything, isTrue);
            expect(await rig.store.identityOf(id), _srm);
          });

          test('is given its save\'s when the save goes up', () async {
            final (rig, id, row) = await unnamed('played here');
            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(result[_srm], _outcome(SaveRunOutcome.uploaded));
            expect(row.bytes, _b('played here'));
            expect(
              rig.store.identityReads,
              2,
              reason: 'read once a save by the plan, and once by the run',
            );
            expect(await rig.store.identityOf(id), _srm);
          });

          test('is given its save\'s when the save is downloaded', () async {
            final (rig, id, row) = await unnamed();
            rig.server.write(row, _b('from the server'));
            final result = await rig.pass(SyncMoment.launch);

            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(await rig.store.identityOf(id), _srm);
          });

          test('is given its save\'s where its remote has no account yet, as '
              'the update carried it over', () async {
            final rig = _Rig(mode);
            final row = rig.row('Alpha.srm', _b('base'));
            rig.local('saves/Alpha.srm', _b('base'));
            final id = await rig.item('saves/Alpha.srm', null);
            await rig.store.addRawRemote(
              SyncRemote(
                itemId: id,
                provider: rig.connection.provider,
                baseHash: _md5(_b('base')),
                syncedFileTime: 1,
                syncedFileSize: 4,
              ),
            );

            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(result[_srm], _outcome(SaveRunOutcome.adopted));
            expect(await rig.store.identityOf(id), _srm);
            // The account claimed it in the same pass.
            final remote = rig.store.allRemotes(id).single;
            expect(remote.scope, rig.connection.scopeKey);
            expect(remote.serverId, row.id);
          });

          test('an identity already set stays, whatever it says', () async {
            final other = GameSaveIdentity(
              GameKey.stem('nes', 'Other'),
              SaveKind.save,
              '.srm',
            );
            final (rig, id, _) = await unnamed('played here');
            await rig.store.setIdentity(id, other);
            final writes = rig.store.identityWrites;

            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(result[_srm], _outcome(SaveRunOutcome.uploaded));
            expect(await rig.store.identityOf(id), other);
            expect(rig.store.identityWrites, writes);
          });

          test('an identity already set is replaced once a download '
              'lands', () async {
            final (rig, id, row) = await unnamed();
            final other = GameSaveIdentity(
              GameKey.stem('nes', 'Other'),
              SaveKind.save,
              '.srm',
            );
            await rig.store.setIdentity(id, other);
            rig.server.write(row, _b('from the server'));
            rig.transport.failNext(TransportCall.fetch);
            await rig.pass(SyncMoment.launch);
            expect(await rig.store.identityOf(id), other);

            final result = await rig.pass(SyncMoment.launch);
            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(await rig.store.identityOf(id), _srm);
          });

          test('a refused plan gives none', () async {
            final (rig, id, _) = await unnamed();
            final plan = await rig.plan(SyncMoment.launch);
            final cancelled = await rig.run(plan, choice: PlayerChoice.server);
            expect(cancelled.refusal, GamePassRefusal.choiceWithoutDialog);

            rig.transport.failNext(TransportCall.listGameSaves);
            rig.transport.failNext(TransportCall.listGameStates);
            final failed = await rig.pass(SyncMoment.launch);
            expect(failed.refusal, GamePassRefusal.planFailed);

            expect(await rig.store.identityOf(id), isNull);
            expect(rig.store.identityWrites, 0);
          });

          test('a save with no decision is given none', () async {
            final (rig, id, _) = await unnamed();
            final planned = (await rig.plan(SyncMoment.launch))[_srm]!;
            final result = await rig.run(
              GamePassPlan(
                moment: SyncMoment.launch,
                saves: [
                  SavePlan(
                    identity: planned.identity,
                    kind: planned.kind,
                    localPath: planned.localPath,
                    localRead: planned.localRead,
                    item: planned.item,
                    remote: planned.remote,
                  ),
                ],
              ),
            );

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.notPlanned]),
            );
            expect(result.wroteAnything, isFalse);
            expect(await rig.store.identityOf(id), isNull);
          });

          group('another save\'s record at the file\'s path', () {
            final other = GameSaveIdentity(
              GameKey.stem('nes', 'Other'),
              SaveKind.save,
              '.srm',
            );

            /// The other save's record of a file that holds `base` still, or
            /// is gone; this save's row holds `server`, or there is none.
            Future<(_Rig, SyncRemote)> theirs({
              String? state,
              bool base = true,
              bool upperCase = false,
              bool serverId = true,
              bool here = true,
              bool row = true,
            }) async {
              final rig = _Rig(mode);
              rig.files.makeFolder(rig.path('saves'));
              final theirRow = rig.server.seed(
                const RommGameRef(2),
                RemoteSaveKind.save,
                'Other.srm',
                _b('base'),
              );
              if (row) rig.row('Alpha.srm', _b('server'));
              if (here) rig.local('saves/Alpha.srm', _b('base'));
              final id = await rig.item('saves/Alpha.srm', other);
              await rig.store.saveRemote(
                rig.connection,
                SyncRemote(
                  itemId: id,
                  provider: rig.connection.provider,
                  scope: rig.connection.scopeKey,
                  serverId: serverId ? theirRow.id : null,
                  baseHash: !base
                      ? null
                      : upperCase
                      ? _md5(_b('base')).toUpperCase()
                      : _md5(_b('base')),
                  state: state,
                  syncedFileTime: 1,
                  syncedFileSize: 4,
                ),
              );
              // Its own item elsewhere names the save where no row does.
              await rig.item('saves/FCEUmm/Alpha.srm', _srm);
              return (rig, (await rig.remoteAt('saves/Alpha.srm'))!);
            }

            for (final state in [null, SyncRecordState.synced]) {
              test('nothing here unsynced (${state?.name}): the server\'s copy '
                  'comes down, and until then the record stays', () async {
                final (rig, before) = await theirs(
                  state: state?.stored,
                  upperCase: state == null,
                );
                await rig.pass(SyncMoment.sweep);
                expect(
                  _fields((await rig.remoteAt('saves/Alpha.srm'))!),
                  _fields(before),
                );
                final plan = await rig.plan(SyncMoment.launch);
                expect(plan.asks, isFalse);
                expect(
                  plan[_srm]!.decision!.syncCase,
                  SyncCase.changedOnServer,
                );
                await rig.run(plan);
                expect(await rig.bytesAt('saves/Alpha.srm'), _b('server'));
                expect(rig.copies.copies.values, [_b('base')]);
              });
            }

            for (final (what, state, base) in [
              ('a conflict waiting', SyncRecordState.conflictWaiting, true),
              ('an upload waiting', SyncRecordState.uploadWaiting, true),
              ('to download again', SyncRecordState.downloadAgain, true),
              ('deleted on the server', SyncRecordState.deletedOnServer, true),
              ('synced, its base lost', null, false),
            ]) {
              test('$what: the player is asked', () async {
                final (rig, _) = await theirs(state: state?.stored, base: base);
                final plan = await rig.plan(SyncMoment.launch);
                expect(plan.asks, isTrue);
                expect(
                  plan[_srm]!.decision!.syncCase,
                  SyncCase.firstMeetingAfterSwitch,
                );
              });
            }

            test('is this save\'s once it names its row: uploaded as new, or '
                'found the same', () async {
              final (up, _) = await theirs(row: false);
              up.local('saves/Alpha.srm', _b('played on'));
              final (same, _) = await theirs(row: false);
              same.row('Alpha.srm', _b('base'));
              for (final (rig, outcome) in [
                (up, SaveRunOutcome.uploadedAsNew),
                (same, SaveRunOutcome.adopted),
              ]) {
                final result = await rig.pass(SyncMoment.returnOrClose);
                expect(result[_srm]!.outcome, outcome);
                final id = (await rig.itemAt('saves/Alpha.srm'))!.id;
                expect(await rig.store.identityOf(id), _srm);
              }
            });

            for (final serverId in [true, false]) {
              test('is never dropped, the save gone here and on the server '
                  '(${serverId ? 'its row' : 'no row'} known)', () async {
                final (rig, _) = await theirs(
                  serverId: serverId,
                  here: false,
                  row: false,
                );
                await rig.pass(SyncMoment.sweep);
                await rig.pass(SyncMoment.launch);
                expect(
                  (await rig.remoteAt('saves/Alpha.srm'))!.state,
                  SyncRecordState.goneHere.stored,
                );
              });
            }
          });

          test('another save\'s record at a state\'s path, met with another '
              'core\'s state: it is left as it is', () async {
            final rig = _Rig(mode);
            final theirs = rig.row('Other.state', _fceumm, state: true);
            final row = rig.row('Alpha.state', _mesen, state: true);
            rig.local('states/Alpha.state', _fceumm);
            await rig.synced(
              'states/Alpha.state',
              GameSaveIdentity(
                GameKey.stem('nes', 'Other'),
                SaveKind.state,
                '.state',
              ),
              theirs,
              _fceumm,
            );
            final before = await rig.world(['states/Alpha.state']);

            // Fetched at each launch, as nothing says it was seen.
            for (var launches = 1; launches <= 2; launches++) {
              final result = await rig.pass(SyncMoment.launch);
              expect(result[_st]!.decision!.action, SyncAction.recordSeen);
              expect(result[_st], _outcome(SaveRunOutcome.nothing));
              expect(result.wroteAnything, isFalse);
              expect(rig.transport.fetches, launches);
            }
            expect(await rig.world(['states/Alpha.state']), before);
            expect(row.bytes, _mesen);
          });

          for (final (what, fail) in [
            ('read', (RunStore store) => store.failIdentityReads = 1),
            ('written', (RunStore store) => store.failIdentityWrites = 1),
          ]) {
            test('one that can\'t be $what stops the run, with nothing '
                'transferred', () async {
              final (rig, _, row) = await unnamed('played here');
              final rtc = rig.row('Alpha.rtc', _b('clock'));
              rig.local('saves/Alpha.rtc', _b('clock played'));
              await rig.synced('saves/Alpha.rtc', null, rtc, _b('clock'));
              final plan = await rig.plan(SyncMoment.returnOrClose);
              final before = _fields((await rig.remoteAt('saves/Alpha.srm'))!);
              fail(rig.store);

              final result = await rig.run(plan);

              expect(result.stoppedEarly, isTrue);
              expect(result.wroteAnything, isFalse);
              expect(result.saves.map((s) => s.outcome), [
                SaveRunOutcome.didNotSync,
                SaveRunOutcome.didNotSync,
              ]);
              expect(result.saves.map((s) => s.notes.single), [
                SaveRunNote.recordWriteFailed,
                SaveRunNote.stopped,
              ]);
              expect(rig.transport.wroteAnything, isFalse);
              expect(row.bytes, _b('base'));
              expect(rtc.bytes, _b('clock'));
              expect(_fields((await rig.remoteAt('saves/Alpha.srm'))!), before);
            });
          }
        });

        group('refused up front, writing nothing', () {
          Future<void> refused(
            _Rig rig,
            Future<GamePassResult> Function() run,
            GamePassRefusal refusal,
          ) async {
            final before = await rig.world(['saves/Alpha.srm']);
            final fetches = rig.transport.fetches;
            final result = await run();
            expect(result.refusal, refusal);
            expect(result.wroteAnything, isFalse);
            for (final save in result.saves) {
              expect(
                save,
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.refused]),
              );
              expect(save.launchSynced, isFalse);
            }
            expect(rig.transport.fetches, fetches);
            expect(rig.transport.wroteAnything, isFalse);
            expect(await rig.world(['saves/Alpha.srm']), before);
          }

          test('a plan with a failure', () async {
            final (rig, _) = await changedOnServer();
            rig.transport.failNext(TransportCall.listGameSaves);
            rig.transport.failNext(TransportCall.listGameStates);
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.failure, isNotNull);
            await refused(rig, () => rig.run(plan), GamePassRefusal.planFailed);
          });

          test('no account', () async {
            final (rig, _) = await changedOnServer();
            final plan = await rig.plan(SyncMoment.launch);
            await refused(
              rig,
              () => rig.run(
                plan,
                as: mode == _Mode.revisions
                    ? SyncConnection.neoSync()
                    : SyncConnection.romm(),
              ),
              GamePassRefusal.noAccount,
            );
          });

          test('a plan read under another account', () async {
            final (rig, _) = await changedOnServer();
            final plan = await rig.plan(SyncMoment.launch);
            await refused(
              rig,
              () => rig.run(
                plan,
                as: mode == _Mode.revisions
                    ? SyncConnection.neoSync(SyncScope.neoSync('user-2'))
                    : SyncConnection.romm(
                        SyncScope.romm(const RommAccount(id: 2)),
                      ),
              ),
              GamePassRefusal.otherConnection,
            );
          });

          test('a plan held back', () async {
            final (rig, _) = await changedOnServer();
            final plan = await rig.plan(SyncMoment.launch);
            final held = GamePassPlan(
              moment: SyncMoment.launch,
              saves: plan.saves,
              hold: GamePassHold.fetchFailed,
            );
            await refused(rig, () => rig.run(held), GamePassRefusal.held);
          });

          test('the player\'s Cancel', () async {
            final (rig, _) = await changedOnBoth();
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan.asks, isTrue);
            await refused(rig, () => rig.run(plan), GamePassRefusal.cancelled);
          });

          test('a choice with no dialog', () async {
            final (rig, _) = await changedOnServer();
            final plan = await rig.plan(SyncMoment.launch);
            await refused(
              rig,
              () => rig.run(plan, choice: PlayerChoice.server),
              GamePassRefusal.choiceWithoutDialog,
            );
          });

          test('a moment other than the plan\'s', () async {
            final (rig, _) = await changedHere();
            final plan = await rig.plan(SyncMoment.returnOrClose);
            await refused(
              rig,
              () => rig.run(plan, moment: SyncMoment.sweep),
              GamePassRefusal.otherMoment,
            );
            final status = await rig.plan(SyncMoment.statusOnly);
            await refused(
              rig,
              () => rig.run(status),
              GamePassRefusal.otherMoment,
            );
          });
        });

        group('a file to upload', () {
          test('still being written waits to upload, its record\'s other '
              'fields kept', () async {
            final (rig, row) = await changedHere();
            final before = (await rig.remoteAt('saves/Alpha.srm'))!;
            rig.files.duringNextSettle = () async =>
                rig.local('saves/Alpha.srm', _b('still writing'));
            final result = await rig.pass(SyncMoment.returnOrClose);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.waiting, [SaveRunNote.stillWriting]),
            );
            expect(rig.transport.updates, 0);
            expect(row.bytes, _b('base'));
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(
              _fields(remote),
              _fields(before, state: SyncRecordState.uploadWaiting),
            );
          });

          test('settled, but not what the plan read, is left', () async {
            final (rig, row) = await changedHere();
            final plan = await rig.plan(SyncMoment.returnOrClose);
            rig.local('saves/Alpha.srm', _b('played again'));
            final result = await rig.run(plan);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.left, [SaveRunNote.changedSincePlan]),
            );
            expect(rig.transport.updates, 0);
            expect(row.bytes, _b('base'));
          });

          test('that is now a link is never uploaded', () async {
            final (rig, row) = await changedHere();
            rig.local('saves/elsewhere.bin', _b('played here'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_srm]!.decision!.action, SyncAction.none);
            // A hand-made plan at a launch: an upload, with no settle.
            final handMade = _handMade(plan[_srm]!, _uploadDecision);
            rig.files.link(
              rig.path('saves/Alpha.srm'),
              rig.path('saves/elsewhere.bin'),
            );
            final result = await rig.run(handMade);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.left, [SaveRunNote.changedSincePlan]),
            );
            expect(rig.transport.updates, 0);
            expect(row.bytes, _b('base'));
          });

          test('whose upload fails waits to upload', () async {
            final (rig, _) = await changedHere();
            rig.transport.failNext(TransportCall.update);
            final result = await rig.pass(SyncMoment.sweep);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.waiting, [SaveRunNote.uploadFailed]),
            );
            expect(
              (await rig.remoteAt('saves/Alpha.srm'))!.state,
              SyncRecordState.uploadWaiting.stored,
            );
          });
        });

        group('the item\'s file check', () {
          Future<SyncItem> uploadedAt(int after) async {
            final (rig, _) = await changedHere();
            final time = await _timeOf(rig.files, rig.path('saves/Alpha.srm'));
            rig.now = time + after;
            final result = await rig.pass(SyncMoment.returnOrClose);
            expect(result[_srm]!.outcome, SaveRunOutcome.uploaded);
            return (await rig.itemAt('saves/Alpha.srm'))!;
          }

          test('is recorded when the file\'s time was two seconds older than '
              'its hash', () async {
            final item = await uploadedAt(2000);
            expect(item.fileHash, _md5(_b('played here')));
            expect(item.fileSize, _b('played here').length);
          });

          test('is cleared when the file\'s time was newer', () async {
            final item = await uploadedAt(1999);
            expect(item.fileHash, isNull);
            expect(item.fileTime, isNull);
          });
        });

        group('the cloud time the old code reads', () {
          test(
            'is the row\'s server time, or with none the earlier one',
            () async {
              final (rig, _) = await changedOnServer();
              final earlier = (await rig.remoteAt('saves/Alpha.srm'))!
                  .syncedCloudTime;
              rig.server.noServerTimes = true;
              final result = await rig.pass(SyncMoment.launch);

              expect(result[_srm]!.outcome, SaveRunOutcome.downloaded);
              final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
              expect(remote.serverTime, isNull);
              expect(remote.syncedCloudTime, earlier);
              expect(earlier, isNot(0));
            },
          );

          test(
            'is 1 with no server time and no earlier one, never 0',
            () async {
              final rig = _Rig(mode);
              rig.row('Alpha.srm', _b('new on the server'));
              rig.server.noServerTimes = true;
              final result = await rig.pass(SyncMoment.launch);

              expect(result[_srm]!.outcome, SaveRunOutcome.downloaded);
              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.syncedCloudTime,
                1,
              );
            },
          );
        });

        group('after review', () {
          test('a first meeting with other bytes keeps a first-sync copy '
              '(case 8a)', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.srm', _b('on the server'));
            rig.local('saves/Alpha.srm', _b('blank here'));
            final result = await rig.pass(SyncMoment.launch);

            expect(result[_srm], _outcome(SaveRunOutcome.downloaded));
            expect(result[_srm]!.decision!.kept, KeptCopy.localNeverTidied);
            expect(rig.copies.calls, ['firstSync']);
            expect(rig.copies.copies.values.single, _b('blank here'));
            expect(await rig.bytesAt('saves/Alpha.srm'), _b('on the server'));
          });

          test(
            'a side file that can\'t be written discards the staged copy',
            () async {
              final (rig, _) = await changedOnServer();
              final plan = await rig.plan(SyncMoment.launch);
              final before = await rig.world(['saves/Alpha.srm']);
              rig.disk.failWriteSide = true;
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.writeFailed]),
              );
              expect(rig.copies.calls, ['stage', 'discard']);
              expect(rig.copies.copies, isEmpty);
              expect(await rig.world(['saves/Alpha.srm']), before);
            },
          );

          test(
            'a new save\'s folder that can\'t be made writes nothing',
            () async {
              final rig = _Rig(mode);
              rig.row('Alpha.srm', _b('new on the server'));
              final plan = await rig.plan(SyncMoment.launch);
              rig.disk.refuseFolders = true;
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.noPlace]),
              );
              expect(rig.disk.calls, isNot(contains('side')));
              expect(await rig.bytesAt('saves/Alpha.srm'), isNull);
              expect(await rig.itemAt('saves/Alpha.srm'), isNull);
            },
          );

          test(
            'a record item that can\'t be moved leaves the save alone',
            () async {
              final rig = _Rig(mode);
              final row = rig.row('Alpha.srm', _b('base'));
              rig.local('saves/Alpha.srm', _b('played here'));
              final id = await rig.item('old/Alpha.srm', _srm);
              await rig.store.saveRemote(
                rig.connection,
                SyncRemote(
                  itemId: id,
                  provider: rig.connection.provider,
                  scope: rig.connection.scopeKey,
                  serverId: row.id,
                  baseHash: _md5(_b('base')),
                  syncedFileTime: 1,
                  syncedFileSize: 4,
                ),
              );
              final plan = await rig.plan(SyncMoment.returnOrClose);
              expect(plan[_srm]!.moveItem, isTrue);
              expect(plan[_srm]!.decision!.action, SyncAction.upload);
              // Another item takes the new path's key meanwhile.
              await rig.store.createItem(rig.path('saves/Alpha.srm'));
              final before = await rig.world([
                'saves/Alpha.srm',
                'old/Alpha.srm',
              ]);
              final result = await rig.run(plan);

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.left, [SaveRunNote.moveRefused]),
              );
              expect(rig.store.moves, 1);
              expect(rig.transport.updates, 0);
              expect(
                await rig.world(['saves/Alpha.srm', 'old/Alpha.srm']),
                before,
              );
            },
          );

          test('a create that finds no row waits to upload', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('new here'));
            rig.transport.missingOnNextCreate = true;
            final result = await rig.pass(SyncMoment.sweep);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.waiting, [SaveRunNote.uploadFailed]),
            );
            expect(rig.transport.creates, 1);
            expect(rig.server.rows, isEmpty);
            final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
            expect(remote.state, SyncRecordState.uploadWaiting.stored);
            expect(remote.serverId, isNull);
            expect(remote.syncedFileTime, 0);
          });

          test(
            'a record the run can\'t write after an upload stops the run',
            () async {
              final (rig, row) = await changedHere();
              final rtc = rig.row('Alpha.rtc', _b('rtc base'));
              rig.local('saves/Alpha.rtc', _b('rtc played here'));
              await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('rtc base'));
              final plan = await rig.plan(SyncMoment.returnOrClose);
              final first = plan.saves.first.identity;
              final second = plan.saves.last.identity;
              rig.store.failRemoteWrites = 1;
              final result = await rig.run(plan);

              expect(
                result[first],
                _outcome(SaveRunOutcome.uploaded, [
                  SaveRunNote.recordWriteFailed,
                ]),
              );
              expect(
                result[second],
                _outcome(SaveRunOutcome.didNotSync, [SaveRunNote.stopped]),
              );
              expect(result.stoppedEarly, isTrue);
              expect(rig.transport.updates, 1);
              final secondRow = second == _srm ? row : rtc;
              expect(secondRow.device, 'other');
            },
          );

          test('a link swapped in at the target just before the rename is '
              'never replaced', () async {
            final (rig, _) = await changedOnServer();
            rig.local('saves/elsewhere.bin', _b('not a save'));
            final plan = await rig.plan(SyncMoment.launch);
            rig.disk.afterWriteSide = () => rig.files.link(
              rig.path('saves/Alpha.srm'),
              rig.path('saves/elsewhere.bin'),
            );
            final result = await rig.run(plan);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.left, [SaveRunNote.changedSincePlan]),
            );
            expect(rig.disk.calls, isNot(contains('replace')));
            expect(
              await rig.files.presence(rig.path('saves/Alpha.srm')),
              isA<FilePresent>().having((f) => f.isLink, 'link', isTrue),
            );
            expect(await rig.bytesAt('saves/elsewhere.bin'), _b('not a save'));
            expect(await rig.disk.anySideFile(), isFalse);
          });

          test('a staged copy that can\'t be committed after the rename '
              'leaves the download in place and recorded', () async {
            final (rig, _) = await changedOnServer();
            rig.copies.failCommit = true;
            final result = await rig.pass(SyncMoment.launch);

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.downloaded, [
                SaveRunNote.copyNotCommitted,
              ]),
            );
            // Only the copy is amiss: the step finished.
            expect(result[_srm]!.launchSynced, isTrue);
            expect(result[_srm]!.keptCopy, isNull);
            expect(await rig.bytesAt('saves/Alpha.srm'), _b('from the server'));
            expect(
              (await rig.remoteAt('saves/Alpha.srm'))!.baseHash,
              _md5(_b('from the server')),
            );
            // Nothing to tidy, and the staged copy isn't removed.
            expect(rig.disk.tidied, isEmpty);
            expect(rig.copies.calls, ['stage', 'commit']);
          });

          test('a row learnt with no record of the save is left', () async {
            final rig = _Rig(mode);
            rig.row('Alpha.srm', _b('same'));
            rig.local('saves/Alpha.srm', _b('same'));
            final plan = await rig.plan(SyncMoment.launch);
            expect(plan[_srm]!.remote, isNull);
            final result = await rig.run(
              _handMade(
                plan[_srm]!,
                const SyncDecision(
                  syncCase: SyncCase.changedHere,
                  action: SyncAction.adoptRow,
                  state: SyncRecordState.synced,
                  status: SyncStatus.uploadDue,
                ),
              ),
            );

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.left, [SaveRunNote.noRecord]),
            );
            expect(await rig.itemAt('saves/Alpha.srm'), isNull);
          });

          test(
            'a refusal with no facts to decide again from is left',
            () async {
              final (rig, row) = await changedHere();
              final plan = await rig.plan(SyncMoment.returnOrClose);
              rig.transport.beforeWrite = () {
                rig.transport.beforeWrite = null;
                rig.server.write(row, _b('played elsewhere'));
              };
              final result = await rig.run(
                _handMade(
                  plan[_srm]!,
                  _uploadDecision,
                  moment: SyncMoment.returnOrClose,
                  withFacts: false,
                ),
              );

              expect(
                result[_srm],
                _outcome(SaveRunOutcome.left, [SaveRunNote.unresolved]),
              );
              expect(rig.transport.updates, 1);
              expect(row.bytes, _b('played elsewhere'));
            },
          );

          test('an action whose row the plan lacks is left', () async {
            final rig = _Rig(mode);
            rig.local('saves/Alpha.srm', _b('new here'));
            final plan = await rig.plan(SyncMoment.returnOrClose);
            final result = await rig.run(
              _handMade(
                plan[_srm]!,
                const SyncDecision(
                  syncCase: SyncCase.firstMeetingSame,
                  action: SyncAction.adopt,
                  state: SyncRecordState.synced,
                  status: SyncStatus.inSync,
                ),
                moment: SyncMoment.returnOrClose,
              ),
            );

            expect(
              result[_srm],
              _outcome(SaveRunOutcome.left, [SaveRunNote.noRow]),
            );
            expect(await rig.itemAt('saves/Alpha.srm'), isNull);
          });

          test('the server\'s copies kept before uploads count against the '
              'cap', () async {
            final (rig, _) = await changedOnBoth();
            final rtc = rig.row('Alpha.rtc', _b('rtc base'));
            rig.local('saves/Alpha.rtc', _b('rtc played here'));
            await rig.synced('saves/Alpha.rtc', _rtc, rtc, _b('rtc base'));
            rig.server.write(rtc, _b('rtc played elsewhere'));
            rig.maxServerCopies = 1;
            final result = await rig.pass(
              SyncMoment.returnOrClose,
              launchSynced: {_srm, _rtc},
            );

            expect(result.saves.map((s) => s.outcome), [
              SaveRunOutcome.uploaded,
              SaveRunOutcome.didNotSync,
            ]);
            expect(result.saves.last.notes, [SaveRunNote.capped]);
            expect(rig.transport.fetches, 1);
            expect(rig.transport.updates, 1);
          });

          group('a server time out of bounds is no time for the old code', () {
            for (final (name, sent) in [
              ('before 2000', DateTime.utc(1999, 12, 31)),
              ('more than a day ahead', DateTime.utc(2026, 12, 19, 12, 0, 1)),
            ]) {
              test('$name: the earlier cloud time', () async {
                final (rig, _) = await changedOnServer();
                final earlier = (await rig.remoteAt('saves/Alpha.srm'))!
                    .syncedCloudTime;
                rig.server.sentServerTime = sent;
                final result = await rig.pass(SyncMoment.launch);

                expect(result[_srm]!.outcome, SaveRunOutcome.downloaded);
                final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
                expect(remote.syncedCloudTime, earlier);
                expect(earlier, isNot(sent.millisecondsSinceEpoch));
              });

              test('$name: 1 with no earlier one', () async {
                final rig = _Rig(mode);
                rig.row('Alpha.srm', _b('new on the server'));
                rig.server.sentServerTime = sent;
                final result = await rig.pass(SyncMoment.launch);

                expect(result[_srm]!.outcome, SaveRunOutcome.downloaded);
                expect(
                  (await rig.remoteAt('saves/Alpha.srm'))!.syncedCloudTime,
                  1,
                );
              });
            }

            test('2000-01-01 UTC exactly is still a time', () async {
              final rig = _Rig(mode);
              rig.row('Alpha.srm', _b('new on the server'));
              final sent = DateTime.utc(2000);
              rig.server.sentServerTime = sent;
              await rig.pass(SyncMoment.launch);

              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.syncedCloudTime,
                sent.millisecondsSinceEpoch,
              );
            });

            for (final (name, earlier) in [
              ('far ahead', DateTime.utc(2030).millisecondsSinceEpoch),
              ('before 2000', 5),
            ]) {
              test('an earlier one $name is no time either: 1', () async {
                final (rig, row) = await changedOnServer();
                final remote = (await rig.remoteAt('saves/Alpha.srm'))!;
                await rig.store.saveRemote(
                  rig.connection,
                  SyncRemote(
                    itemId: remote.itemId,
                    provider: remote.provider,
                    scope: remote.scope,
                    serverId: remote.serverId,
                    baseRevision: remote.baseRevision,
                    baseHash: remote.baseHash,
                    serverTime: remote.serverTime,
                    syncedFileTime: remote.syncedFileTime,
                    syncedFileSize: remote.syncedFileSize,
                    syncedCloudTime: earlier,
                  ),
                );
                rig.server.noServerTimes = true;
                final result = await rig.pass(SyncMoment.launch);

                expect(result[_srm]!.outcome, SaveRunOutcome.downloaded);
                expect(
                  (await rig.remoteAt('saves/Alpha.srm'))!.syncedCloudTime,
                  1,
                );
                expect(row.id, remote.serverId);
              });
            }

            test('a day ahead to the second is still a time', () async {
              final rig = _Rig(mode);
              rig.row('Alpha.srm', _b('new on the server'));
              final sent = DateTime.utc(2026, 12, 19, 12);
              rig.server.sentServerTime = sent;
              await rig.pass(SyncMoment.launch);

              expect(
                (await rig.remoteAt('saves/Alpha.srm'))!.syncedCloudTime,
                sent.millisecondsSinceEpoch,
              );
            });
          });
        });

        test('a launch counts a save as synced only where the plan says it '
            'can', () async {
          final (rig, _) = await changedOnServer();
          // .rtc's file is a link: never read, its case undetermined, its
          // step (nothing) finished all the same.
          rig.local('saves/other.bin', _b('rtc'));
          rig.files.link(
            rig.path('saves/Alpha.rtc'),
            rig.path('saves/other.bin'),
          );
          final plan = await rig.plan(SyncMoment.launch);
          expect(plan[_rtc]!.didNotSync, isFalse);
          expect(plan[_rtc]!.syncsAtLaunch, isFalse);
          final result = await rig.run(plan);

          expect(result[_rtc], _outcome(SaveRunOutcome.nothing));
          expect(result.launchSynced, {_srm});
        });
      },
    );
  }

  group('On a real disk', () {
    for (final (name, makeCopies) in <(String, KeptCopyWriter Function())>[
      ('NeoSync', NeoSyncKeptCopyWriter.new),
      ('RomM', RommKeptCopyWriter.new),
    ]) {
      test(
        'a download over a file and an upload, with $name\'s copies',
        () async {
          final temp = await Directory.systemTemp.createTemp('neo344-disk-');
          addTearDown(() => temp.delete(recursive: true));
          final root = p.join(temp.path, 'retroarch');
          final srm = p.join(root, 'saves', 'Alpha.srm');
          final rtc = p.join(root, 'saves', 'Alpha.rtc');
          await Directory(p.dirname(srm)).create(recursive: true);
          await File(srm).writeAsBytes(_b('base'));
          await File(rtc).writeAsBytes(_b('rtc played here'));

          final rig = _Rig(_Mode.revisions);
          final row = rig.row('Alpha.srm', _b('base'));
          final rtcRow = rig.row('Alpha.rtc', _b('rtc base'));
          final files = IoLocalFileFacts(wait: (_) async {});
          Future<void> synced(
            String path,
            SaveIdentity id,
            FakeSaveRow r,
            List<int> base,
          ) async {
            final item = (await rig.store.createItem(path) as SyncItemOne).item;
            await rig.store.setIdentity(item.id, id);
            await rig.store.saveRemote(
              rig.connection,
              SyncRemote(
                itemId: item.id,
                provider: rig.connection.provider,
                scope: rig.connection.scopeKey,
                serverId: r.id,
                baseRevision: r.revision,
                baseHash: _md5(base),
                serverTime: r.serverTime.millisecondsSinceEpoch,
                syncedFileTime: 1,
                syncedFileSize: base.length,
                syncedCloudTime: 1,
              ),
            );
          }

          await synced(srm, _srm, row, _b('base'));
          await synced(rtc, _rtc, rtcRow, _b('rtc base'));
          rig.server.write(row, _b('from the server'));
          final target = GamePassTarget(
            system: _alpha.system,
            game: _alpha.key,
            library: [_alpha],
            places: rig.places,
            layout: RunLayout(root, context: p.context),
          );
          final planner = GamePassPlanner(
            transport: rig.transport,
            store: rig.store,
            files: files,
            connection: rig.connection,
          );
          final runner = GamePassRunner(
            transport: rig.transport,
            store: rig.store,
            files: files,
            connection: rig.connection,
            copies: makeCopies(),
            disk: const IoSaveDisk(),
          );

          final launch = await runner.run(
            await planner.plan(target, SyncMoment.launch),
            SyncMoment.launch,
            target: target,
          );
          expect(launch[_srm], _outcome(SaveRunOutcome.downloaded));
          expect(await File(srm).readAsBytes(), _b('from the server'));
          final keptCopy = launch[_srm]!.keptCopy!;
          expect(await File(keptCopy).readAsBytes(), _b('base'));
          expect(await File(kept.neoSyncPartialPath(srm)).exists(), isFalse);

          final back = await runner.run(
            await planner.plan(target, SyncMoment.returnOrClose),
            SyncMoment.returnOrClose,
            target: target,
          );
          expect(back[_rtc], _outcome(SaveRunOutcome.uploaded));
          expect(back[_srm], _outcome(SaveRunOutcome.nothing));
          expect(rtcRow.bytes, _b('rtc played here'));
          final names = [
            await for (final e in Directory(p.dirname(srm)).list())
              p.basename(e.path),
          ]..sort();
          expect(names, ['Alpha.rtc', 'Alpha.srm', p.basename(keptCopy)]);
        },
      );
    }
  });
}

/// A [SaveDisk] whose rename also runs the launch's wait out, as if the
/// rename had taken the rest of it.
class _ExpiringDisk implements SaveDisk {
  _ExpiringDisk(this.inner, this.deadline);

  final SaveDisk inner;
  final SwitchedDeadline deadline;

  @override
  Future<bool> replace(String sidePath, String target) async {
    final done = await inner.replace(sidePath, target);
    deadline.expired = true;
    return done;
  }

  @override
  Future<DiskFileRead?> readRegular(String path) => inner.readRegular(path);

  @override
  Future<File?> uploadSource(String path) => inner.uploadSource(path);

  @override
  Future<String?> writeSide(String target, List<int> bytes) =>
      inner.writeSide(target, bytes);

  @override
  Future<bool> discardSide(String sidePath) => inner.discardSide(sidePath);

  @override
  Future<bool> discardFreshCopy(String copyPath) =>
      inner.discardFreshCopy(copyPath);

  @override
  Future<bool> ensureFolder(String folder) => inner.ensureFolder(folder);

  @override
  Future<void> tidy(
    String savePath, {
    required Set<kept.KeptCopySource> sources,
    required Set<String> justKept,
  }) => inner.tidy(savePath, sources: sources, justKept: justKept);
}
