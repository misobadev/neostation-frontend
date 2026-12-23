import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/kept_copy_writer.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/utils/kept_save_copy.dart' as kept;
import 'package:path/path.dart' as p;

import 'support/engine_scenario_fakes.dart' hide expectNoSaveLost;
import 'support/engine_scenario_fakes.dart' as fakes show expectNoSaveLost;
import 'support/fake_save_transport.dart';

// Several devices on one fake server, each with its own folder, transport,
// record store and engine (NEO-342): the plan (NEO-341) and the run
// (NEO-344) of one game's pass, step by step, as players move between
// devices. Every scenario runs on a server with revisions and on one like
// RomM, and ends with no save lost.

const _place = RommGameRef(1);

final _alpha = SaveGame(
  system: 'nes',
  romFileName: 'Alpha.nes',
  extensions: const ['nes', 'zip'],
);

final _srm = GameSaveIdentity(_alpha.key, SaveKind.save, '.srm');
const _srmFile = 'saves/Alpha.srm';
const _card = SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2');

List<int> _b(String text) => utf8.encode(text);

/// One server of [kind] and the devices on it, which record every save
/// version they make in [versions].
class _World {
  _World(this.kind) {
    server = ScenarioServer.of(kind, versions: versions)..addGame(_place);
  }

  final ServerKind kind;
  final versions = SaveVersions();
  late final ScenarioServer server;
  final List<ScenarioDevice> devices = [];

  SimulatedDevice device(
    String name, {
    SaveGame? game,
    ScenarioPlaces? places,
    List<SaveGame>? library,
  }) {
    final device = SimulatedDevice.on(
      server,
      kind,
      name: name,
      places: places ?? ScenarioPlaces([_place]),
      game: game ?? _alpha,
      library: library,
      versions: versions,
    );
    devices.add(device);
    return device;
  }

  /// A [device] playing a PS2 game, whose saves share the system's cards.
  SimulatedDevice ps2Device(String name) => device(
    name,
    game: SaveGame(
      system: 'ps2',
      romFileName: 'Beta.iso',
      extensions: const ['iso'],
    ),
    places: ScenarioPlaces([_place], cardPlace: const CardPlaceAllSaves()),
  );

  /// The bytes of the one row of `Alpha.srm`.
  List<int> get row => server.only('Alpha.srm').bytes;

  /// No version made in this world is lost ([fakes.expectNoSaveLost]).
  Future<void> expectNoSaveLost({
    List<FakeSaveServer> alsoOn = const [],
    List<List<int>> exempt = const [],
  }) => fakes.expectNoSaveLost(
    versions,
    devices: devices,
    servers: [server, ...alsoOn],
    exempt: exempt,
  );
}

/// [a] makes [base] and uploads it (case 5), and each of [others] then
/// downloads it (case 6): all in sync.
Future<void> _shareBase(
  SimulatedDevice a,
  List<SimulatedDevice> others,
  List<int> base, {
  String file = _srmFile,
}) async {
  await a.play(file, base);
  await a.launch();
  final up = await a.close();
  expect(up.result.saves.map((s) => s.outcome), [SaveRunOutcome.uploadedAsNew]);
  for (final other in others) {
    final down = await other.launch();
    expect(down.result.saves.map((s) => s.outcome), [
      SaveRunOutcome.downloaded,
    ]);
    await other.close();
  }
}

/// The item [device]'s record holds for [relative], or null.
Future<SyncItem?> _itemAt(ScenarioDevice device, String relative) async =>
    switch (await device.store.findItem(device.path(relative))) {
      SyncItemOne(:final item) => item,
      _ => null,
    };

/// [device]'s remote of [relative] for its connection, or null.
Future<SyncRemote?> _remoteAt(ScenarioDevice device, String relative) async {
  final item = await _itemAt(device, relative);
  return item == null
      ? null
      : device.store.remoteOf(item.id, device.connection);
}

/// [remote] as it was read, whichever store read it.
Matcher _unchanged(SyncRemote remote) =>
    isA<SyncRemote>().having(_fieldsOf, 'every field', _fieldsOf(remote));

List<Object?> _fieldsOf(SyncRemote r) => [
  r.id,
  r.itemId,
  r.provider,
  r.scope,
  r.serverId,
  r.baseRevision,
  r.baseHash,
  r.serverTime,
  r.state,
  r.seenHash,
  r.seenLocalToken,
  r.seenServerId,
  r.seenServerTime,
  r.seenServerSize,
  r.syncedFileTime,
  r.syncedFileSize,
  r.syncedCloudTime,
];

/// The save of [identity], whose record in [file] says it is gone here: the
/// blank file the emulator now makes there waits on return, the next launch
/// brings the server's `v1` back, and the blank one is kept for good.
Future<void> _blankNeverGoesUp(
  _World w,
  SimulatedDevice a,
  SaveIdentity identity,
  String file, {
  FakeSaveRow? of,
}) async {
  final row = of ?? w.server.only(file.split('/').last);
  expect((await _remoteAt(a, file))!.state, SyncRecordState.goneHere.stored);
  await a.play(file, _b('blank'));
  var step = await a.close();
  expect(step.caseOf(identity), SyncCase.goneHereThenFile);
  expect(row.bytes, _b('v1'));

  step = await a.launch();
  expect(step.outcomeOf(identity), SaveRunOutcome.downloaded);
  expect(await a.bytesAt(file), _b('v1'));
  expect(await a.neverTidiedOf(file), [_b('blank')]);
  await w.expectNoSaveLost();
}

/// Points [device] at [server], of [kind], with a transport of its own:
/// a switch of provider (or of server and account).
void _switch(SimulatedDevice device, FakeSaveServer server, ServerKind kind) {
  device
    ..transport = ScenarioTransport(server, device: device.name)
    ..connection = kind.connection;
}

void main() {
  group('Three devices taking turns on one save', () {
    for (final kind in ServerKind.values) {
      test('on ${kind.label}', () async {
        final w = _World(kind);
        final a = w.device('A');
        final b = w.device('B');
        final c = w.device('C');

        // A: new here, uploaded on close (case 5).
        await a.play(_srmFile, _b('A1'));
        var step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.newHere);
        expect(step.actionOf(_srm), SyncAction.none);
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.newHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploadedAsNew);
        expect(w.row, _b('A1'));

        // B, with no file: new on the server, downloaded with no copy
        // (case 6).
        step = await b.launch();
        expect(step.caseOf(_srm), SyncCase.newOnServer);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await b.bytesAt(_srmFile), _b('A1'));
        expect(await b.keptCopies(), isEmpty);
        await b.play(_srmFile, _b('B1'));
        step = await b.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('B1'));

        // C, with the blank file its emulator made: a first meeting, the
        // server's wins and the blank is kept, never tidied (case 8a).
        await c.play(_srmFile, _b('C blank'));
        step = await c.launch();
        expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(step.bellOf(_srm), isTrue);
        expect(await c.bytesAt(_srmFile), _b('B1'));
        expect(await c.neverTidiedOf(_srmFile), [_b('C blank')]);
        expect(await c.slotOf(_srmFile), isNull);
        await c.play(_srmFile, _b('C1'));
        step = await c.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('C1'));

        // A again: changed on the server only, downloaded over a copy in
        // the before-download slot (case 3), then changed here (case 2).
        step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.changedOnServer);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(_srmFile), _b('C1'));
        expect(await a.slotOf(_srmFile), _b('A1'));
        await a.play(_srmFile, _b('A2'));
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('A2'));

        // B and C both start from A2 and both play.
        step = await b.launch();
        expect(step.caseOf(_srm), SyncCase.changedOnServer);
        expect(await b.slotOf(_srmFile), _b('B1'));
        step = await c.launch();
        expect(step.caseOf(_srm), SyncCase.changedOnServer);
        expect(await c.slotOf(_srmFile), _b('C1'));
        await b.play(_srmFile, _b('B2'));
        await c.play(_srmFile, _b('C2'));

        // B returns first: changed here only.
        step = await b.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('B2'));

        // C returns second: changed on both, and its launch synced, so its
        // line is the newest: it goes up, B2 is kept on C, and the bell
        // rings (case 4 on return).
        step = await c.close();
        expect(step.caseOf(_srm), SyncCase.changedOnBoth);
        expect(step.decisionOf(_srm)!.kept, KeptCopy.server);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(step.bellOf(_srm), isTrue);
        expect(await c.serverCopiesOf(_srmFile), [_b('B2')]);
        expect(w.row, _b('C2'));
        expect(w.server.rowsNamed('Alpha.srm'), hasLength(1));

        await w.expectNoSaveLost();
      });
    }
  });

  group('A long time offline', () {
    for (final kind in ServerKind.values) {
      for (final choice in [PlayerChoice.thisDevice, PlayerChoice.server]) {
        test('on ${kind.label}: played offline while another device played, '
            'then the player picks ${choice.name}', () async {
          final w = _World(kind);
          final a = w.device('A');
          final b = w.device('B');
          await _shareBase(a, [b], _b('base'));

          // A launches with the server out of reach: nothing is planned,
          // and the run is refused.
          a.fakeTransport.offline = true;
          var step = await a.launch();
          expect(step.plan.failure, GamePassFailure.listingFailed);
          expect(step.result.refusal, GamePassRefusal.planFailed);
          expect(a.launchSynced, isEmpty);
          await a.play(_srmFile, _b('A offline'));

          // Meanwhile B plays and uploads.
          await b.launch();
          await b.play(_srmFile, _b('B meanwhile'));
          await b.close();
          expect(w.row, _b('B meanwhile'));

          // A is back in reach as the game closes: changed on both, and the
          // launch didn't sync, so it waits for a launch; the bell rings the
          // first time only (case 4).
          a.fakeTransport.offline = false;
          step = await a.close();
          expect(step.caseOf(_srm), SyncCase.changedOnBoth);
          expect(step.actionOf(_srm), SyncAction.waitForLaunch);
          expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
          expect(step.bellOf(_srm), isTrue);
          expect(
            (await _remoteAt(a, _srmFile))!.state,
            SyncRecordState.conflictWaiting.stored,
          );
          step = await a.sweep();
          expect(step.caseOf(_srm), SyncCase.changedOnBoth);
          expect(step.actionOf(_srm), SyncAction.waitForLaunch);
          expect(step.bellOf(_srm), isFalse);
          step = await a.close();
          expect(step.bellOf(_srm), isFalse);
          expect(w.row, _b('B meanwhile'));
          expect(await a.bytesAt(_srmFile), _b('A offline'));

          // The next launch asks. Cancelled, nothing changes.
          step = await a.launch();
          expect(step.plan.asks, isTrue);
          expect(step.plan.dialog, {_srm});
          expect(step.result.refusal, GamePassRefusal.cancelled);

          step = await a.launch(choice: choice);
          expect(step.result[_srm]!.bell, isTrue);
          if (choice == PlayerChoice.thisDevice) {
            expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
            expect(w.row, _b('A offline'));
            expect(await a.serverCopiesOf(_srmFile), [_b('B meanwhile')]);
          } else {
            expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
            expect(await a.bytesAt(_srmFile), _b('B meanwhile'));
            expect(await a.deviceCopiesOf(_srmFile), [_b('A offline')]);
          }
          expect(
            (await _remoteAt(a, _srmFile))!.state,
            SyncRecordState.synced.stored,
          );

          await w.expectNoSaveLost();
        });
      }

      test('on ${kind.label}: unchanged offline, the next launch downloads '
          'over a slot copy', () async {
        final w = _World(kind);
        final a = w.device('A');
        final b = w.device('B');
        await _shareBase(a, [b], _b('base'));

        a.fakeTransport.offline = true;
        expect((await a.launch()).result.refusal, GamePassRefusal.planFailed);
        await b.launch();
        await b.play(_srmFile, _b('B meanwhile'));
        await b.close();

        a.fakeTransport.offline = false;
        var step = await a.close();
        expect(step.caseOf(_srm), SyncCase.changedOnServer);
        expect(step.decisionOf(_srm)!.status, SyncStatus.newerOnServer);
        expect(step.outcomeOf(_srm), SaveRunOutcome.nothing);
        expect(await a.bytesAt(_srmFile), _b('base'));

        step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.changedOnServer);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(_srmFile), _b('B meanwhile'));
        expect(await a.slotOf(_srmFile), _b('base'));

        await w.expectNoSaveLost();
      });
    }
  });

  group('A switch of provider and back', () {
    final bravo = SaveGame(
      system: 'nes',
      romFileName: 'Bravo.nes',
      extensions: const ['nes', 'zip'],
    );
    final bravoSrm = GameSaveIdentity(bravo.key, SaveKind.save, '.srm');
    const bravoPlace = RommGameRef(2);

    for (final first in ServerKind.values) {
      final second = ServerKind.values.firstWhere((k) => k != first);
      test('from ${first.label} to ${second.label} and back', () async {
        final w = _World(first);
        final p1 = w.server..addGame(bravoPlace);
        final p2 = ScenarioServer.of(second, versions: w.versions)
          ..addGame(_place)
          ..addGame(bravoPlace);
        final a = w.device('A');
        final b = w.device('B');
        await _shareBase(a, [b], _b('v1'));
        final d = w.device(
          'D',
          game: bravo,
          places: ScenarioPlaces([bravoPlace]),
        );
        await d.play('saves/Bravo.srm', _b('Bravo v1'));
        await d.launch();
        await d.close();

        // The second server already holds a copy an older client made.
        p2.seed(
          _place,
          RemoteSaveKind.save,
          'Alpha.srm',
          _b('second server old'),
          device: 'old',
        );

        // A new device on the second server, with a blank file and an
        // empty record: case 8a.
        final c = w.device('C');
        _switch(c, p2, second);
        await c.play(_srmFile, _b('C blank'));
        var step = await c.launch();
        expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await c.neverTidiedOf(_srmFile), [_b('C blank')]);

        // A, in sync with the first server, switches: case 8b waits on
        // return and in the sweep, and asks at the launch.
        _switch(a, p2, second);
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.firstMeetingAfterSwitch);
        expect(step.actionOf(_srm), SyncAction.waitForLaunch);
        expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
        expect(step.bellOf(_srm), isTrue);
        step = await a.sweep();
        expect(step.caseOf(_srm), SyncCase.firstMeetingAfterSwitch);
        expect(step.actionOf(_srm), SyncAction.waitForLaunch);
        expect(step.bellOf(_srm), isFalse);
        step = await a.launch(choice: PlayerChoice.thisDevice);
        expect(step.plan.dialog, {_srm});
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(await a.serverCopiesOf(_srmFile), [_b('second server old')]);
        expect(p2.only('Alpha.srm').bytes, _b('v1'));

        // B, in sync with the first server too, meets the same bytes on the
        // second: case 7, recorded with no transfer.
        _switch(b, p2, second);
        final writesBefore = p2.only('Alpha.srm').serverTime;
        step = await b.launch();
        expect(step.caseOf(_srm), SyncCase.firstMeetingSame);
        expect(step.outcomeOf(_srm), SaveRunOutcome.adopted);
        expect(p2.only('Alpha.srm').serverTime, writesBefore);
        await b.close();

        // D's save has no row on the second server: case 5.
        _switch(d, p2, second);
        step = await d.close();
        expect(step.caseOf(bravoSrm), SyncCase.newHere);
        expect(step.outcomeOf(bravoSrm), SaveRunOutcome.uploadedAsNew);
        expect(p2.only('Bravo.srm').bytes, _b('Bravo v1'));

        // A plays on the second server, then switches back. The first
        // server's remote was left untouched, so it is plain case 2.
        await a.play(_srmFile, _b('A on the second'));
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(p2.only('Alpha.srm').bytes, _b('A on the second'));
        _switch(a, p1, first);
        step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(p1.only('Alpha.srm').bytes, _b('A on the second'));

        // B played too, and goes back after A: changed on both against its
        // first server's record (case 4), and the player takes the
        // server's.
        await b.play(_srmFile, _b('B late'));
        _switch(b, p1, first);
        step = await b.launch(choice: PlayerChoice.server);
        expect(step.caseOf(_srm), SyncCase.changedOnBoth);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await b.bytesAt(_srmFile), _b('A on the second'));
        expect(await b.deviceCopiesOf(_srmFile), [_b('B late')]);

        // Each provider keeps its own remote of the save.
        final item = (await _itemAt(a, _srmFile))!;
        expect(a.store.allRemotes(item.id).map((r) => r.provider).toSet(), {
          first.connection.provider,
          second.connection.provider,
        });

        await w.expectNoSaveLost(alsoOn: [p2]);
      });
    }
  });

  group('An older build over the new database', () {
    for (final kind in ServerKind.values) {
      for (final build in ['rc.2', 'v203+']) {
        /// A and B in sync; A goes back to an older build, which recreates
        /// the database (records lost; saves, copies and side files stay),
        /// plays, uploads its own way and records it its own way.
        Future<(_World, SimulatedDevice, SimulatedDevice, FakeSaveRow)>
        downgraded() async {
          final w = _World(kind);
          final a = w.device('A');
          final b = w.device('B');
          await _shareBase(a, [b], _b('v1'));
          a.forgetRecords();
          await a.play(_srmFile, _b('old build'));
          final row = w.server.only('Alpha.srm');
          w.server.write(row, _b('old build'), device: 'old');
          final item = ((await a.store.createItem(
            a.path(_srmFile),
          )) as SyncItemOne).item;
          final romm = kind == ServerKind.rommLike;
          final time = row.serverTime.millisecondsSinceEpoch;
          // RomM's server time is its cloud time; NeoSync's never is.
          final remote = SyncRemote(
            itemId: item.id,
            provider: a.connection.provider,
            scope: build == 'rc.2' ? '' : a.connection.scopeKey,
            baseRevision: romm ? null : row.revision,
            baseHash: FakeSaveServer.hashOf(row.bytes),
            serverTime: romm ? time : null,
            syncedFileTime: 1,
            syncedFileSize: row.bytes.length,
            syncedCloudTime: time,
          );
          if (build == 'rc.2') {
            await a.store.addRawRemote(remote);
          } else {
            await a.store.saveRemote(a.connection, remote);
          }
          // A download the old build left half done.
          await a.play('$_srmFile${kept.neoSyncPartialMarker}', _b('half'));
          return (w, a, b, row);
        }

        test('on ${kind.label}, a $build build: the engine reads its record '
            'and carries on', () async {
          final (w, a, b, _) = await downgraded();

          // The record, read (an unscoped one through the fallback), names
          // no row: the first launch adopts the row, which claims the
          // remote.
          var step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.inSync);
          expect(
            step.plan[_srm]!.remote!.scope,
            build == 'rc.2' ? '' : a.connection.scopeKey,
          );
          expect(step.actionOf(_srm), SyncAction.adopt);
          final item = (await _itemAt(a, _srmFile))!;
          var remotes = a.store.allRemotes(item.id);
          expect(remotes, hasLength(1));
          expect(remotes.single.scope, a.connection.scopeKey);
          expect(remotes.single.serverId, w.server.only('Alpha.srm').id);
          await a.close();

          // B, on the engine all along, takes the old build's save, plays
          // and uploads.
          step = await b.launch();
          expect(step.caseOf(_srm), SyncCase.changedOnServer);
          expect(await b.slotOf(_srmFile), _b('v1'));
          await b.play(_srmFile, _b('B new'));
          await b.close();

          // A downloads it over a slot copy, and the leftover side file
          // goes.
          step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.changedOnServer);
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          expect(await a.bytesAt(_srmFile), _b('B new'));
          expect(await a.slotOf(_srmFile), _b('old build'));
          expect(
            await a.bytesAt('$_srmFile${kept.neoSyncPartialMarker}'),
            isNull,
          );
          remotes = a.store.allRemotes(item.id);
          expect(remotes, hasLength(1));
          expect(remotes.single.scope, a.connection.scopeKey);
          expect(remotes.single.serverId, w.server.only('Alpha.srm').id);

          await w.expectNoSaveLost();
        });

        test('on ${kind.label}, a $build build, its save gone from the '
            'server: ${build == 'rc.2' ? 'case 5' : 'case 9'}', () async {
          final (w, a, _, row) = await downgraded();
          w.server.rows.remove(row);

          var step = await a.launch();
          if (build == 'rc.2') {
            // A record with no account and no server id: new here (case 5),
            // uploaded on return, and the remote claimed.
            expect(step.caseOf(_srm), SyncCase.newHere);
            expect(step.actionOf(_srm), SyncAction.none);
            step = await a.close();
            expect(step.caseOf(_srm), SyncCase.newHere);
            expect(step.outcomeOf(_srm), SaveRunOutcome.uploadedAsNew);
            expect(w.row, _b('old build'));
            final item = (await _itemAt(a, _srmFile))!;
            expect(
              a.store.allRemotes(item.id).single.scope,
              a.connection.scopeKey,
            );
          } else {
            // A record that belongs to the account: deleted on the server
            // (case 9), kept here, uploaded only once it changes.
            expect(step.caseOf(_srm), SyncCase.deletedOnServer);
            expect(step.actionOf(_srm), SyncAction.none);
            expect(
              step.decisionOf(_srm)!.state,
              SyncRecordState.deletedOnServer,
            );
            // Only the record's state is written.
            expect(step.outcomeOf(_srm), SaveRunOutcome.recorded);
            expect(
              (await _remoteAt(a, _srmFile))!.state,
              SyncRecordState.deletedOnServer.stored,
            );
            step = await a.close();
            expect(step.caseOf(_srm), SyncCase.deletedOnServer);
            expect(step.outcomeOf(_srm), SaveRunOutcome.nothing);
            expect(w.server.rowsNamed('Alpha.srm'), isEmpty);
            await a.play(_srmFile, _b('A after'));
            step = await a.close();
            expect(step.caseOf(_srm), SyncCase.deletedOnServer);
            expect(step.outcomeOf(_srm), SaveRunOutcome.uploadedAsNew);
            expect(w.row, _b('A after'));
          }
          // A side file is removed only by a download.
          expect(
            await a.bytesAt('$_srmFile${kept.neoSyncPartialMarker}'),
            _b('half'),
          );

          await w.expectNoSaveLost();
        });
      }
    }
  });

  group('A renamed ROM', () {
    for (final kind in ServerKind.values) {
      test('on ${kind.label}: a rename in letter case only moves the record '
          'and transfers nothing', () async {
        final w = _World(kind);
        final a = w.device('A');
        final b = w.device('B');
        await _shareBase(a, [b], _b('v1'));

        final renamed = SaveGame(
          system: 'nes',
          romFileName: 'ALPHA.nes',
          extensions: const ['nes', 'zip'],
        );
        expect(renamed.key, _alpha.key);
        a
          ..game = renamed
          ..library.setAll(0, [renamed]);
        await a.remove(_srmFile);
        await a.play('saves/ALPHA.srm', _b('v1'));
        final calls = a.fakeTransport.calls.length;

        var step = await a.launch();
        expect(step.plan[_srm]!.moveItem, isTrue);
        expect(step.caseOf(_srm), SyncCase.inSync);
        expect(step.result.wroteAnything, isTrue);
        expect(a.store.moves, 1);
        // Only the listings: no fetch, no write.
        expect(
          a.fakeTransport.calls.skip(calls),
          everyElement(
            isIn([TransportCall.listGameSaves, TransportCall.listGameStates]),
          ),
        );
        expect(
          (await _itemAt(a, 'saves/ALPHA.srm'))!.path,
          a.path('saves/ALPHA.srm'),
        );

        await a.play('saves/ALPHA.srm', _b('A2'));
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.server.rows, hasLength(1));
        expect(w.row, _b('A2'));

        await w.expectNoSaveLost();
      });

      test('on ${kind.label}: a real rename is a new save, and the devices '
          'split silently with nothing lost (a known limit)', () async {
        final w = _World(kind);
        final a = w.device('A');
        final b = w.device('B');
        await _shareBase(a, [b], _b('v1'));

        final renamed = SaveGame(
          system: 'nes',
          romFileName: 'Alpha (Europe).nes',
          extensions: const ['nes', 'zip'],
        );
        final renamedSrm = GameSaveIdentity(renamed.key, SaveKind.save, '.srm');
        a
          ..game = renamed
          ..library.setAll(0, [renamed]);
        await a.remove(_srmFile);
        await a.play('saves/Alpha (Europe).srm', _b('v1'));

        var step = await a.launch();
        // The old row is no save of the renamed game, and costs the
        // listing nothing.
        expect(step.plan.saves.map((s) => s.identity), [renamedSrm]);
        expect(step.plan[renamedSrm]!.listedInFull, isTrue);
        expect(step.plan.leftAlone, [LeftAloneReason.noIdentity]);
        expect(step.caseOf(renamedSrm), SyncCase.newHere);
        await a.play('saves/Alpha (Europe).srm', _b('A2'));
        step = await a.close();
        expect(step.outcomeOf(renamedSrm), SaveRunOutcome.uploadedAsNew);
        expect(step.result.notices, isEmpty);

        // B carries on with the old name: the old row, left alone by A.
        expect(w.row, _b('v1'));
        await b.launch();
        await b.play(_srmFile, _b('B2'));
        step = await b.close();
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('B2'));
        expect(w.server.only('Alpha (Europe).srm').bytes, _b('A2'));

        await w.expectNoSaveLost();
      });
    }
  });

  group('Shared memory cards', () {
    final beta = SaveGame(
      system: 'ps2',
      romFileName: 'Beta.iso',
      extensions: const ['iso'],
    );
    final gamma = SaveGame(
      system: 'ps2',
      romFileName: 'Gamma.iso',
      extensions: const ['iso'],
    );
    const card = SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2');
    const cardFile = 'saves/Mcd001.ps2';
    const betaPlace = RommGameRef(2);
    const gammaPlace = RommGameRef(3);
    const ownPlace = SharedSystemRef('ps2');

    for (final kind in ServerKind.values) {
      for (final ownFiling in [true, false]) {
        final filing = ownFiling ? 'a place of its own' : 'under each game';
        test(
          'on ${kind.label}, filed $filing: two games over one card',
          () async {
            final w = _World(kind);
            w.server
              ..addGame(betaPlace)
              ..addGame(gammaPlace)
              ..addGame(ownPlace);
            final CardPlace cardPlace = ownFiling
                ? const CardPlaceListed(ownPlace)
                : const CardPlaceAllSaves();
            ScenarioPlaces placesOf(RemoteGameRef place) =>
                ScenarioPlaces([place], cardPlace: cardPlace);
            final a = w.device(
              'A',
              game: beta,
              places: placesOf(betaPlace),
              library: [beta, gamma],
            );
            final b = w.device(
              'B',
              game: gamma,
              places: placesOf(gammaPlace),
              library: [beta, gamma],
            );

            // A's card is new: uploaded on return (case 5), filed where the
            // caller says.
            await a.play(cardFile, _b('card A'));
            var step = await a.launch();
            expect(step.caseOf(card), SyncCase.newHere);
            step = await a.close();
            expect(step.outcomeOf(card), SaveRunOutcome.uploadedAsNew);
            final row = w.server.only('Mcd001.ps2');
            expect(row.game, ownFiling ? ownPlace : betaPlace);

            // B launches the other game with a blank card: the first-card
            // rule (case 8a), its card kept and never tidied.
            await b.play(cardFile, _b('card blank'));
            step = await b.launch();
            expect(step.caseOf(card), SyncCase.firstMeetingDiffers);
            expect(step.outcomeOf(card), SaveRunOutcome.downloaded);
            expect(step.bellOf(card), isTrue);
            expect(await b.bytesAt(cardFile), _b('card A'));
            expect(await b.neverTidiedOf(cardFile), [_b('card blank')]);
            await b.play(cardFile, _b('card B'));
            step = await b.close();
            expect(step.caseOf(card), SyncCase.changedHere);
            expect(step.outcomeOf(card), SaveRunOutcome.uploaded);

            // The one row moved on, wherever it is filed.
            expect(w.server.only('Mcd001.ps2'), same(row));
            expect(row.bytes, _b('card B'));

            // A launches the other game over the same card (case 3), plays,
            // and updates the row again (case 2).
            a
              ..game = gamma
              ..places = placesOf(gammaPlace);
            step = await a.launch();
            expect(step.caseOf(card), SyncCase.changedOnServer);
            expect(await a.bytesAt(cardFile), _b('card B'));
            expect(await a.slotOf(cardFile), _b('card A'));
            await a.play(cardFile, _b('card A2'));
            step = await a.close();
            expect(step.caseOf(card), SyncCase.changedHere);
            expect(step.outcomeOf(card), SaveRunOutcome.uploaded);
            expect(w.server.only('Mcd001.ps2'), same(row));
            expect(row.bytes, _b('card A2'));
            expect(row.game, ownFiling ? ownPlace : betaPlace);

            await w.expectNoSaveLost();
          },
        );
      }
    }
  });

  group('Save states from two cores', () {
    final fceumm = File('test/fixtures/fceumm_sample.state').readAsBytesSync();
    final mesen = File('test/fixtures/mesen_sample.state').readAsBytesSync();
    // The same cores' states, played on: their heads, which name the core,
    // unchanged.
    final fceumm2 = [...fceumm, 1, 2, 3];
    final mesen2 = [...mesen, 4, 5, 6];
    final st = GameSaveIdentity(_alpha.key, SaveKind.state, '.state');
    const stFile = 'states/Alpha.state';

    test('on ${ServerKind.revisions.label}: another core\'s state is seen '
        'and left alone, and each device\'s own goes up', () async {
      final w = _World(ServerKind.revisions);
      final a = w.device('A');
      final b = w.device('B');
      await a.play(stFile, fceumm);
      await a.launch();
      await a.close();
      expect(
        w.server.only('Alpha.state', kind: RemoteSaveKind.state).bytes,
        fceumm,
      );

      // B, on another core, fetches the server's state at its launch, reads
      // its core, and records it as seen.
      await b.play(stFile, mesen);
      final fetches = b.fakeTransport.fetches;
      var step = await b.launch();
      expect(b.fakeTransport.fetches, fetches + 1);
      expect(step.actionOf(st), SyncAction.recordSeen);
      expect(step.outcomeOf(st), SaveRunOutcome.recorded);
      expect(await b.bytesAt(stFile), mesen);

      // B's own state, changed, goes up (case 2).
      await b.play(stFile, mesen2);
      step = await b.close();
      expect(step.caseOf(st), SyncCase.changedHere);
      expect(step.outcomeOf(st), SaveRunOutcome.uploaded);
      expect(await b.copiesOf(stFile), isEmpty);
      final row = w.server.only('Alpha.state', kind: RemoteSaveKind.state);
      expect(row.bytes, mesen2);

      // A meets B's state at its launch: fetched, seen, never written over
      // A's own.
      step = await a.launch();
      expect(step.actionOf(st), SyncAction.recordSeen);
      expect(await a.bytesAt(stFile), fceumm);
      expect(await a.copiesOf(stFile), isEmpty);

      // A's state changes and goes up, with no copy of B's kept: B keeps
      // its own.
      await a.play(stFile, fceumm2);
      step = await a.close();
      // The version seen counts as no change on the server: case 2.
      expect(step.caseOf(st), SyncCase.changedHere);
      expect(step.outcomeOf(st), SaveRunOutcome.uploaded);
      expect(step.decisionOf(st)!.kept, KeptCopy.none);
      expect(row.bytes, fceumm2);
      expect(await a.copiesOf(stFile), isEmpty);
      expect(await b.bytesAt(stFile), mesen2);

      // B's next launch leaves A's state alone too.
      step = await b.launch();
      expect(step.actionOf(st), SyncAction.recordSeen);
      expect(await b.bytesAt(stFile), mesen2);

      // Both play on from there. B returns first: its own goes up.
      step = await a.launch();
      expect(step.caseOf(st), SyncCase.inSync);
      final mesen3 = [...mesen, 7, 8, 9];
      final fceumm3 = [...fceumm, 7, 8, 9];
      await b.play(stFile, mesen3);
      await a.play(stFile, fceumm3);
      step = await b.close();
      expect(step.caseOf(st), SyncCase.changedHere);
      expect(row.bytes, mesen3);

      // A returns second: changed on both against another core's state.
      // The table's exception (upload, keep no copy) needs the row's core,
      // which the plan reads only at a launch, so today this is a plain
      // case 4 on return: A's goes up, B's state is kept on A as the
      // server's copy, and the bell rings. Nothing is lost; asserted as it
      // is.
      step = await a.close();
      expect(step.caseOf(st), SyncCase.changedOnBoth);
      expect(step.decisionOf(st)!.kept, KeptCopy.server);
      expect(step.bellOf(st), isTrue);
      expect(step.outcomeOf(st), SaveRunOutcome.uploaded);
      expect(row.bytes, fceumm3);
      expect(await a.serverCopiesOf(stFile), [mesen3]);
      expect(await b.bytesAt(stFile), mesen3);

      await w.expectNoSaveLost();
    });

    for (final sweep in [false, true]) {
      test('on ${ServerKind.rommLike.label}: another core\'s state is seen '
          'and left alone, and this device\'s own goes up '
          '${sweep ? 'in the sweep' : 'on return'} (NEO-367)', () async {
        // The server gives states no hash, so the version seen is known by
        // its row and the server's time.
        final w = _World(ServerKind.rommLike);
        final a = w.device('A');
        final b = w.device('B');
        await a.play(stFile, fceumm);
        await a.launch();
        await a.close();
        final row = w.server.only('Alpha.state', kind: RemoteSaveKind.state);

        await b.play(stFile, mesen);
        var step = await b.launch();
        expect(step.actionOf(st), SyncAction.recordSeen);
        expect(await b.bytesAt(stFile), mesen);
        if (sweep) {
          // Returned with nothing changed: nothing to upload yet.
          step = await b.close();
          expect(step.caseOf(st), SyncCase.inSync);
          expect(step.outcomeOf(st), SaveRunOutcome.nothing);
        }

        // Seen, so not fetched again at the next launch.
        final fetches = b.fakeTransport.fetches;
        step = await b.launch();
        expect(step.caseOf(st), SyncCase.inSync);
        expect(b.fakeTransport.fetches, fetches);

        // B's own state, changed, goes up (case 2), no copy kept.
        await b.play(stFile, mesen2);
        step = sweep ? await b.sweep() : await b.close();
        expect(step.caseOf(st), SyncCase.changedHere);
        expect(step.outcomeOf(st), SaveRunOutcome.uploaded);
        expect(step.decisionOf(st)!.kept, KeptCopy.none);
        expect(await b.copiesOf(stFile), isEmpty);
        expect(row.bytes, mesen2);
        expect(w.server.rows, hasLength(1));

        // A meets B's state at its launch, and keeps its own.
        step = await a.launch();
        expect(step.actionOf(st), SyncAction.recordSeen);
        expect(await b.bytesAt(stFile), mesen2);
        expect(await a.bytesAt(stFile), fceumm);
        expect(await a.copiesOf(stFile), isEmpty);

        await w.expectNoSaveLost();
      });
    }

    test('on ${ServerKind.rommLike.label}: the server\'s state moves on '
        'after it was seen: not written over unseen on return, and looked at '
        'afresh at the next launch', () async {
      final w = _World(ServerKind.rommLike);
      final a = w.device('A');
      final b = w.device('B');
      await a.play(stFile, fceumm);
      await a.launch();
      await a.close();
      final row = w.server.only('Alpha.state', kind: RemoteSaveKind.state);
      await b.play(stFile, mesen);
      expect((await b.launch()).actionOf(st), SyncAction.recordSeen);

      // A plays on and uploads while B plays: not the version B saw.
      await a.launch();
      await a.play(stFile, fceumm2);
      expect((await a.close()).outcomeOf(st), SaveRunOutcome.uploaded);
      await b.play(stFile, mesen2);
      // B met the save first with another core's state, so it has no server
      // version of its own to compare with: nothing is written over.
      var step = await b.close();
      expect(step.caseOf(st), SyncCase.uncompared);
      expect(step.outcomeOf(st), SaveRunOutcome.nothing);
      expect(row.bytes, fceumm2);

      // The next launch fetches it, and B's own then goes up.
      final fetches = b.fakeTransport.fetches;
      step = await b.launch();
      expect(b.fakeTransport.fetches, fetches + 1);
      expect(step.actionOf(st), SyncAction.recordSeen);
      step = await b.close();
      expect(step.caseOf(st), SyncCase.changedHere);
      expect(step.outcomeOf(st), SaveRunOutcome.uploaded);
      expect(row.bytes, mesen2);

      // Once more, now that B has synced the row: A sees B's, plays and
      // uploads, B sees that, and A uploads again while B plays. The two
      // sides changed (case 4), so the server's copy is kept first.
      expect((await a.launch()).actionOf(st), SyncAction.recordSeen);
      final fceumm3 = [...fceumm, 7, 8, 9];
      await a.play(stFile, fceumm3);
      expect((await a.close()).outcomeOf(st), SaveRunOutcome.uploaded);
      expect((await b.launch()).actionOf(st), SyncAction.recordSeen);
      await a.launch();
      final fceumm4 = [...fceumm, 10, 11, 12];
      await a.play(stFile, fceumm4);
      expect((await a.close()).outcomeOf(st), SaveRunOutcome.uploaded);
      final mesen3 = [...mesen, 7, 8, 9];
      await b.play(stFile, mesen3);
      step = await b.close();
      expect(step.caseOf(st), SyncCase.changedOnBoth);
      expect(step.decisionOf(st)!.kept, KeptCopy.server);
      expect(step.outcomeOf(st), SaveRunOutcome.uploaded);
      expect(await b.serverCopiesOf(stFile), [fceumm4]);
      expect(row.bytes, mesen3);
      expect(await a.bytesAt(stFile), fceumm4);

      await w.expectNoSaveLost();
    });
  });

  group('A record the old provider code made (NEO-368)', () {
    const movedFile = 'saves/FCEUmm/Alpha.srm';

    for (final kind in ServerKind.values) {
      /// A in sync with the server's `v1`, by a record of the old code's:
      /// its item has no identity.
      Future<(_World, SimulatedDevice, FakeSaveRow)> carriedOver() async {
        final w = _World(kind);
        final a = w.device('A');
        final row = w.server.seed(
          _place,
          RemoteSaveKind.save,
          'Alpha.srm',
          _b('v1'),
        );
        await a.play(_srmFile, _b('v1'));
        await recordByOldCode(a, _srmFile, row);
        expect(
          await a.store.identityOf((await _itemAt(a, _srmFile))!.id),
          isNull,
        );
        return (w, a, row);
      }

      /// The save moves to another folder of the emulator's, played on.
      Future<void> moveWithProgress(_World w, SimulatedDevice a) async {
        await a.remove(_srmFile);
        w.versions.add(_b('A2'), parent: _b('v1'));
        await a.play(movedFile, _b('A2'));
      }

      test('on ${kind.label}: one pass learns whose save it is, and the '
          'save then moved with progress goes up', () async {
        final (w, a, _) = await carriedOver();
        await a.launch();
        final item = (await _itemAt(a, _srmFile))!;
        expect(await a.store.identityOf(item.id), _srm);

        await moveWithProgress(w, a);
        final step = await a.close();

        expect(step.plan[_srm]!.moveItem, isTrue);
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('A2'));
        expect(w.server.rows, hasLength(1));
        expect((await _itemAt(a, movedFile))!.id, item.id);
        expect(await a.copiesOf(movedFile), isEmpty);

        await w.expectNoSaveLost();
      });

      test('on ${kind.label}: one pass learns whose save it is, and the '
          'record goes once the save is gone here and on the server', () async {
        final (w, a, row) = await carriedOver();
        await a.sweep();
        final item = (await _itemAt(a, _srmFile))!;

        await a.remove(_srmFile);
        w.server.rows.remove(row);
        final step = await a.sweep();

        expect(step.caseOf(_srm), SyncCase.goneOnBoth);
        expect(step.outcomeOf(_srm), SaveRunOutcome.dropped);
        expect(await _itemAt(a, _srmFile), isNull);
        expect(a.store.allRemotes(item.id), isEmpty);

        // Deleted on both sides by the player.
        await w.expectNoSaveLost(exempt: [_b('v1')]);
      });

      test('on ${kind.label}: a save gone here before any pass comes down '
          'again, and until it does a blank file never goes up', () async {
        final (w, a, _) = await carriedOver();
        final item = (await _itemAt(a, _srmFile))!;
        await a.remove(_srmFile);

        // Its record is found where a download would go (case 10).
        a.fakeTransport.failNext(TransportCall.fetch);
        var step = await a.launch();
        expect(step.plan[_srm]!.item!.id, item.id);
        expect(step.caseOf(_srm), SyncCase.deletedHere);
        expect(step.notesOf(_srm), [
          SaveRunNote.fetchFailed,
          SaveRunNote.goneHere,
        ]);
        // Whose save it is is learnt from its file only.
        expect(await a.store.identityOf(item.id), isNull);

        await a.play(_srmFile, _b('blank'));
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.goneHereThenFile);
        expect(w.row, _b('v1'));

        step = await a.launch();
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(_srmFile), _b('v1'));
        expect(await a.neverTidiedOf(_srmFile), [_b('blank')]);

        await w.expectNoSaveLost();
      });

      test('on ${kind.label}: a save gone here before any pass, its first '
          'launch offline, is known to be gone: a blank file never goes '
          'up', () async {
        // With no row, no file and no identity, nothing names the save to the
        // pass but its record under the game's folders.
        final (w, a, _) = await carriedOver();
        final item = (await _itemAt(a, _srmFile))!;
        await a.remove(_srmFile);
        a.fakeTransport.offline = true;
        await a.launch();
        // Nothing but the state is written, and once.
        expect(await a.store.identityOf(item.id), isNull);
        expect((await a.sweep()).result.wroteAnything, isFalse);
        a.fakeTransport.offline = false;

        await _blankNeverGoesUp(w, a, _srm, _srmFile);
      });

      test('on ${kind.label}: a save moved before any pass is a first '
          'meeting (a known limit)', () async {
        final (w, a, _) = await carriedOver();
        await moveWithProgress(w, a);

        var step = await a.close();
        expect(step.plan[_srm]!.moveItem, isFalse);
        expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
        expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
        expect(w.row, _b('v1'));

        // The launch takes the server's copy, and keeps this device's for
        // good.
        step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(movedFile), _b('v1'));
        expect(await a.neverTidiedOf(movedFile), [_b('A2')]);

        await w.expectNoSaveLost();
      });
    }
  });

  group('One save recorded at two places (a folder per core, switched)', () {
    const perCore = 'FCEUmm';

    /// The save of [identity] goes from both [file] and [inCore], and the
    /// emulator keeps its saves in `saves/` again. The next launch downloads
    /// it there; when that [fails], the save is recorded as gone here, so the
    /// emulator's blank file waits for a launch rather than going up.
    Future<void> goneFromBoth(
      _World w,
      SimulatedDevice a,
      SaveIdentity identity,
      String file,
      String inCore, {
      required bool fails,
    }) async {
      await a.remove(file);
      await a.remove(inCore);
      a.layout.savesIn = '';
      final item = (await _itemAt(a, file))!;

      if (fails) a.fakeTransport.failNext(TransportCall.fetch);
      var step = await a.launch();
      expect(step.plan[identity]!.item!.id, item.id);
      expect(step.caseOf(identity), SyncCase.deletedHere);
      if (fails) {
        expect(step.notesOf(identity), [
          SaveRunNote.fetchFailed,
          SaveRunNote.goneHere,
        ]);
        expect(
          (await _remoteAt(a, file))!.state,
          SyncRecordState.goneHere.stored,
        );

        await a.play(file, _b('blank'));
        step = await a.close();
        expect(step.caseOf(identity), SyncCase.goneHereThenFile);
        expect(w.server.rows.single.bytes, _b('v1'));

        step = await a.launch();
        expect(await a.neverTidiedOf(file), [_b('blank')]);
      }
      expect(step.outcomeOf(identity), SaveRunOutcome.downloaded);
      expect(await a.bytesAt(file), _b('v1'));
      expect(await a.bytesAt(inCore), isNull);
      expect(a.store.moves, 0);

      await w.expectNoSaveLost();
    }

    const inCore = 'saves/$perCore/Alpha.srm';

    /// A's save in sync with the server's `v1`, recorded by the old provider
    /// code in `saves/` and in the core's folder, where the emulator keeps it
    /// and a pass has learnt whose it is. The record in `saves/` is another
    /// provider's when [otherProvider].
    Future<(_World, SimulatedDevice, FakeSaveRow)> recordedTwice(
      ServerKind kind, {
      bool otherProvider = false,
    }) async {
      final w = _World(kind);
      final a = w.device('A');
      final row = w.server.seed(
        _place,
        RemoteSaveKind.save,
        'Alpha.srm',
        _b('v1'),
      );
      await a.play(_srmFile, _b('v1'));
      await a.play(inCore, _b('v1'));
      if (otherProvider) {
        a.connection = ServerKind.values
            .firstWhere((k) => k != kind)
            .connection;
      }
      await recordByOldCode(a, _srmFile, row);
      a.connection = kind.connection;
      await recordByOldCode(a, inCore, row);
      a.layout.savesIn = perCore;
      await a.launch();
      return (w, a, row);
    }

    for (final kind in ServerKind.values) {
      for (final (how, where, file, folder) in [
        ('offline', 'where a download would go', _srmFile, ''),
        ('offline', 'at the other place', inCore, perCore),
        ('whose download fails', 'where it would go', _srmFile, ''),
        ('whose download fails', 'at the other place', inCore, perCore),
        // Downloaded to saves/, which the emulator doesn't read after all.
        ('whose download lands', 'at the other place', inCore, perCore),
      ]) {
        test('on ${kind.label}: gone from both at a launch $how, a blank '
            'file made $where never goes up', () async {
          final (w, a, _) = await recordedTwice(kind);
          await a.remove(_srmFile);
          await a.remove(inCore);
          a.layout.savesIn = '';

          final offline = how == 'offline';
          final lands = how == 'whose download lands';
          a.fakeTransport.offline = offline;
          if (!offline && !lands) a.fakeTransport.failNext(TransportCall.fetch);
          var step = await a.launch();
          final save = step.plan.saves.single;
          expect(save.item!.path, a.path(_srmFile));
          expect(save.goneRecords.map((r) => r.item.path), [
            a.path(_srmFile),
            a.path(inCore),
          ]);
          Future<String?> stateAt(String at) async =>
              (await _remoteAt(a, at))!.state;
          final gone = SyncRecordState.goneHere.stored;
          expect(
            await stateAt(_srmFile),
            lands ? SyncRecordState.synced.stored : gone,
          );
          expect(await stateAt(inCore), gone);
          // Nothing moved, nor learnt before the save is there.
          expect(a.store.moves, 0);
          expect(
            await a.store.identityOf((await _itemAt(a, _srmFile))!.id),
            lands ? _srm : isNull,
          );
          if (!lands) {
            // Marked already: the next pass writes nothing.
            expect((await a.sweep()).result.wroteAnything, isFalse);
          }
          a.fakeTransport.offline = false;

          a.layout.savesIn = folder;
          await a.play(file, _b('blank'));
          step = await a.close();
          expect(step.caseOf(_srm), SyncCase.goneHereThenFile);
          expect(w.row, _b('v1'));

          // The next launch takes the server's copy, and keeps the blank one.
          step = await a.launch();
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          expect(await a.bytesAt(file), _b('v1'));
          expect(await a.neverTidiedOf(file), [_b('blank')]);

          await w.expectNoSaveLost();
        });
      }

      for (final offline in [false, true]) {
        test('on ${kind.label}: while the save has a file here, its record at '
            'the other place is marked once that file is gone'
            '${offline ? ' (offline)' : ''}', () async {
          final (w, a, _) = await recordedTwice(kind);
          await a.remove(_srmFile);
          final active = (await _remoteAt(a, inCore))!;

          a.fakeTransport.offline = offline;
          await a.launch();
          a.fakeTransport.offline = false;
          expect(
            (await _remoteAt(a, _srmFile))!.state,
            SyncRecordState.goneHere.stored,
          );
          expect(await _remoteAt(a, inCore), _unchanged(active));

          // The file here syncs as ever, and the mark is written once.
          w.versions.add(_b('A2'), parent: _b('v1'));
          await a.play(inCore, _b('A2'));
          final step = await a.close();
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
          expect(w.row, _b('A2'));
          expect((await a.sweep()).result.wroteAnything, isFalse);

          await w.expectNoSaveLost();
        });
      }

      for (final (what, identity, name) in [
        ('a save', _srm, 'Alpha.srm'),
        ('a card', _card, 'mcd001.ps2'),
      ]) {
        test('on ${kind.label}: $what switched to one folder and back, its '
            'old file deleted meanwhile: a blank one there never goes '
            'up', () async {
          final w = _World(kind);
          final a = identity == _srm ? w.device('A') : w.ps2Device('A');
          a.layout.savesIn = perCore;
          await _shareBase(a, [], _b('v1'), file: 'saves/$perCore/$name');
          a.layout.savesIn = '';
          expect(
            (await a.launch()).outcomeOf(identity),
            SaveRunOutcome.downloaded,
          );
          await a.remove('saves/$perCore/$name');
          await a.close();

          a.layout.savesIn = perCore;
          await _blankNeverGoesUp(w, a, identity, 'saves/$perCore/$name');
        });

        test('on ${kind.label}: $what switched to one folder and back, its '
            'old file still there: progress in it goes up', () async {
          final w = _World(kind);
          final a = identity == _srm ? w.device('A') : w.ps2Device('A');
          a.layout.savesIn = perCore;
          await _shareBase(a, [], _b('v1'), file: 'saves/$perCore/$name');
          a.layout.savesIn = '';
          await a.launch();
          await a.close();

          a.layout.savesIn = perCore;
          await a.play('saves/$perCore/$name', _b('A2'));
          final step = await a.close();
          expect(step.caseOf(identity), SyncCase.changedHere);
          expect(w.server.only(name).bytes, _b('A2'));

          await w.expectNoSaveLost();
        });
      }

      test('on ${kind.label}: gone from both at a launch offline, with only '
          'another provider\'s record where a download would go: the other '
          'record is still marked', () async {
        final (w, a, _) = await recordedTwice(kind, otherProvider: true);
        final item = (await _itemAt(a, _srmFile))!;
        final theirs = a.store.allRemotes(item.id).single;
        await a.remove(_srmFile);
        await a.remove(inCore);
        a.layout.savesIn = '';

        a.fakeTransport.offline = true;
        await a.launch();
        a.fakeTransport.offline = false;
        expect(
          (await _remoteAt(a, inCore))!.state,
          SyncRecordState.goneHere.stored,
        );
        expect(a.store.allRemotes(item.id), [_unchanged(theirs)]);

        a.layout.savesIn = perCore;
        await a.play(inCore, _b('blank'));
        final step = await a.close();
        expect(step.caseOf(_srm), SyncCase.goneHereThenFile);
        expect(w.row, _b('v1'));

        await w.expectNoSaveLost();
      });

      test('on ${kind.label}: at a launch offline, a record whose file is '
          'still there, though not read, isn\'t marked gone', () async {
        final (w, a, _) = await recordedTwice(kind);
        await a.remove(_srmFile);
        a.layout.savesIn = '';
        final before = await _remoteAt(a, inCore);

        a.fakeTransport.offline = true;
        final step = await a.launch();

        expect(step.plan.saves.map((s) => s.item!.path), [a.path(_srmFile)]);
        expect(
          (await _remoteAt(a, _srmFile))!.state,
          SyncRecordState.goneHere.stored,
        );
        expect(await _remoteAt(a, inCore), _unchanged(before!));

        await w.expectNoSaveLost();
      });

      for (final how in [
        'at a launch offline',
        'at a launch whose download fails',
        'at a launch whose download lands',
        'on return',
      ]) {
        test('on ${kind.label}: the folder switched $how, the old file still '
            'there and not read: once switched back, progress in it goes '
            'up', () async {
          final w = _World(kind);
          final a = w.device('A');
          a.layout.savesIn = '';
          await _shareBase(a, [], _b('v1'));
          final before = (await _remoteAt(a, _srmFile))!;

          a.layout.savesIn = perCore;
          a.fakeTransport.offline = how.endsWith('offline');
          if (how.endsWith('fails')) {
            a.fakeTransport.failNext(TransportCall.fetch);
          }
          how == 'on return' ? await a.close() : await a.launch();
          a.fakeTransport.offline = false;
          expect(
            await a.bytesAt(inCore),
            how.endsWith('lands') ? _b('v1') : isNull,
          );
          expect(await _remoteAt(a, _srmFile), _unchanged(before));

          a.layout.savesIn = '';
          await a.play(_srmFile, _b('A2'));
          final step = await a.close();
          expect(step.caseOf(_srm), SyncCase.changedHere);
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
          expect(w.row, _b('A2'));

          await w.expectNoSaveLost();
        });
      }

      test('on ${kind.label}: the folder switched, the old file still there, '
          'and the download fails: a blank file at the new place is a first '
          'meeting, and never goes up', () async {
        final w = _World(kind);
        final a = w.device('A');
        a.layout.savesIn = '';
        await _shareBase(a, [], _b('v1'));
        a.layout.savesIn = perCore;
        a.fakeTransport.failNext(TransportCall.fetch);
        await a.launch();

        await a.play(inCore, _b('blank'));
        var step = await a.close();
        expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
        expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
        expect(w.row, _b('v1'));

        step = await a.launch();
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(inCore), _b('v1'));
        expect(await a.neverTidiedOf(inCore), [_b('blank')]);

        await w.expectNoSaveLost();
      });

      for (final why in [
        'its record\'s move refused',
        'no place for a new save known',
        'a folder where a download would go',
      ]) {
        test('on ${kind.label}: gone here with $why: a blank file where it '
            'was never goes up', () async {
          final w = _World(kind);
          final a = w.device('A');
          a.layout.savesIn = perCore;
          await _shareBase(a, [], _b('v1'), file: inCore);
          await a.remove(inCore);

          a.layout.savesIn = '';
          switch (why) {
            case 'no place for a new save known':
              a.layout.noNewPlace = true;
            case 'a folder where a download would go':
              a.fakeFiles.makeFolder(a.path(_srmFile));
          }
          final plan = await a.planner.plan(a.target, SyncMoment.launch);
          final refused = why.endsWith('refused');
          if (refused) await a.store.createItem(a.path(_srmFile));
          final result = await a.runner.run(
            plan,
            SyncMoment.launch,
            target: a.target,
          );
          expect(result[_srm]!.notes, [
            if (refused) ...[SaveRunNote.moveRefused, SaveRunNote.goneHere],
          ]);
          expect(await a.bytesAt(_srmFile), isNull);

          a.layout
            ..savesIn = perCore
            ..noNewPlace = false;
          await _blankNeverGoesUp(w, a, _srm, inCore);
        });
      }

      test('on ${kind.label}: the folder switched to a third place, both old '
          'files still there and not read: the save comes down', () async {
        final (w, a, _) = await recordedTwice(kind);
        a.layout.savesIn = 'Mesen';
        final step = await a.launch();
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt('saves/Mesen/Alpha.srm'), _b('v1'));
        for (final old in [_srmFile, inCore]) {
          expect(
            (await _remoteAt(a, old))!.state,
            isNot(SyncRecordState.goneHere.stored),
          );
        }
        await w.expectNoSaveLost();
      });

      for (final held in [false, true]) {
        test('on ${kind.label}: moved to the other folder and launched '
            '${held ? 'with the game held back' : 'offline'}, then switched '
            'back: a blank file at the old place never goes up', () async {
          final w = _World(kind);
          final a = w.device('A');
          a.layout.savesIn = perCore;
          await _shareBase(a, [], _b('v1'), file: inCore);
          final item = (await _itemAt(a, inCore))!;
          final before = (await _remoteAt(a, inCore))!;
          await a.remove(inCore);
          await a.play(_srmFile, _b('v1'));
          a.layout.savesIn = '';

          final GamePassResult result;
          if (held) {
            final plan = await a.planner.plan(a.target, SyncMoment.launch);
            result = await a.runner.run(
              GamePassPlan(
                moment: SyncMoment.launch,
                saves: plan.saves,
                hold: GamePassHold.fetchFailed,
              ),
              SyncMoment.launch,
              target: a.target,
            );
          } else {
            a.fakeTransport.offline = true;
            result = (await a.launch()).result;
            // Known now: nothing more to write.
            expect((await a.launch()).result.wroteAnything, isFalse);
            a.fakeTransport.offline = false;
          }
          expect(result[_srm]!.notes, [SaveRunNote.refused]);
          expect(result.wroteAnything, isTrue);
          expect((await _itemAt(a, _srmFile))!.id, item.id);
          expect(await _remoteAt(a, _srmFile), _unchanged(before));

          a.layout.savesIn = perCore;
          await a.play(inCore, _b('blank'));
          var step = await a.close();
          expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
          expect(w.row, _b('v1'));
          step = await a.launch();
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          expect(await a.neverTidiedOf(inCore), [_b('blank')]);
          await w.expectNoSaveLost();
        });
      }

      test('on ${kind.label}: gone here and on the server, each pass drops '
          'one record, and nothing else', () async {
        final (w, a, row) = await recordedTwice(kind);
        const rtcFile = 'saves/$perCore/Alpha.rtc';
        await a.play(rtcFile, _b('clock'));
        await a.close();
        final rtc = (await _itemAt(a, rtcFile))!;
        final rtcRemote = await _remoteAt(a, rtcFile);
        final other = (await _itemAt(a, inCore))!;

        await a.remove(_srmFile);
        await a.remove(inCore);
        a.layout.savesIn = null;
        w.server.rows.remove(row);

        var step = await a.sweep();
        expect(step.caseOf(_srm), SyncCase.goneOnBoth);
        expect(step.outcomeOf(_srm), SaveRunOutcome.dropped);
        expect(await _itemAt(a, _srmFile), isNull);
        expect(await a.store.identityOf(other.id), _srm);
        expect(
          (await _remoteAt(a, inCore))!.state,
          SyncRecordState.goneHere.stored,
        );

        step = await a.sweep();
        expect(step.outcomeOf(_srm), SaveRunOutcome.dropped);
        expect(await a.store.itemsOf(_srm), isEmpty);
        expect(a.store.allRemotes(other.id), isEmpty);

        step = await a.sweep();
        expect(step.plan[_srm], isNull);
        expect(await _remoteAt(a, rtcFile), _unchanged(rtcRemote!));
        expect((await _itemAt(a, rtcFile))!.id, rtc.id);
        expect(w.server.rows.single.name, 'Alpha.rtc');

        // The player deleted it on both sides.
        await w.expectNoSaveLost(exempt: [_b('v1')]);
      });
    }

    for (final (kind, fails) in [
      for (final kind in ServerKind.values)
        for (final fails in [false, true]) (kind, fails),
    ]) {
      final then = fails ? 'whose download fails' : 'downloaded again';

      for (final both in [false, true]) {
        test('on ${kind.label}: recorded by the old provider code, '
            '${both ? 'both places' : 'only the other place'} since known to '
            'be the save\'s, $then', () async {
          final w = _World(kind);
          final a = w.device('A');
          final row = w.server.seed(
            _place,
            RemoteSaveKind.save,
            'Alpha.srm',
            _b('v1'),
          );
          for (final file in [_srmFile, inCore]) {
            await a.play(file, _b('v1'));
            await recordByOldCode(a, file, row);
          }
          a.layout.savesIn = perCore;
          await a.launch();
          if (both) {
            a.layout.savesIn = '';
            await a.launch();
          }
          expect(
            [
              for (final file in [_srmFile, inCore])
                await a.store.identityOf((await _itemAt(a, file))!.id),
            ],
            [both ? _srm : null, _srm],
          );

          await goneFromBoth(w, a, _srm, _srmFile, inCore, fails: fails);
        });
      }

      test('on ${kind.label}: recorded by the engine, $then', () async {
        final w = _World(kind);
        final a = w.device('A');
        a.layout.savesIn = '';
        await _shareBase(a, [], _b('v1'));
        // The folder per core switched on, the save copied there and the old
        // one left: a first meeting with the same bytes.
        a.layout.savesIn = perCore;
        await a.play(inCore, _b('v1'));
        final step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.firstMeetingSame);
        expect(await a.store.itemsOf(_srm), hasLength(2));

        await goneFromBoth(w, a, _srm, _srmFile, inCore, fails: fails);
      });

      test('on ${kind.label}: only another provider\'s record where the '
          'emulator keeps it now, $then', () async {
        final (w, a, row) = await recordedTwice(kind, otherProvider: true);
        final item = (await _itemAt(a, _srmFile))!;
        final theirs = a.store.allRemotes(item.id).single;

        await a.remove(_srmFile);
        await a.remove(inCore);
        a.layout.savesIn = '';
        if (fails) a.fakeTransport.failNext(TransportCall.fetch);
        var step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.newOnServer);
        if (fails) {
          // The note is of the record at the other place.
          expect(step.notesOf(_srm), [
            SaveRunNote.fetchFailed,
            SaveRunNote.goneHere,
          ]);
          expect(a.store.allRemotes(item.id), [_unchanged(theirs)]);

          // The emulator's blank file is a first meeting: never uploaded
          // before the player is asked.
          await a.play(_srmFile, _b('blank'));
          step = await a.close();
          expect(step.caseOf(_srm), SyncCase.firstMeetingAfterSwitch);
          expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
          expect(w.row, _b('v1'));
          step = await a.launch(choice: PlayerChoice.server);
        }
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(_srmFile), _b('v1'));

        // This connection's remote joins the other's, left as it was.
        final remotes = a.store.allRemotes(item.id);
        expect(remotes, hasLength(2));
        expect(remotes.first, _unchanged(theirs));
        expect(remotes.last.scope, a.connection.scopeKey);
        expect(remotes.last.serverId, row.id);
        expect(await a.store.identityOf(item.id), _srm);

        // And serves from then on.
        w.versions.add(_b('A2'), parent: _b('v1'));
        await a.play(_srmFile, _b('A2'));
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('A2'));

        await w.expectNoSaveLost();
      });

      test('on ${kind.label}: a shared memory card, recorded by the old '
          'provider code, $then', () async {
        const card = SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2');
        const cardFile = 'saves/mcd001.ps2';
        const cardInCore = 'saves/$perCore/mcd001.ps2';
        final w = _World(kind);
        final a = w.device(
          'A',
          game: SaveGame(
            system: 'ps2',
            romFileName: 'Beta.iso',
            extensions: const ['iso'],
          ),
          places: ScenarioPlaces([
            _place,
          ], cardPlace: const CardPlaceAllSaves()),
        );
        final row = w.server.seed(
          _place,
          RemoteSaveKind.save,
          'mcd001.ps2',
          _b('v1'),
        );
        for (final (file, folder) in [(cardFile, ''), (cardInCore, perCore)]) {
          await a.play(file, _b('v1'));
          await recordByOldCode(a, file, row);
          a.layout.savesIn = folder;
          await a.launch();
          expect(
            await a.store.identityOf((await _itemAt(a, file))!.id),
            card,
            reason: 'given at the first pass that finds its file',
          );
        }

        await goneFromBoth(w, a, card, cardFile, cardInCore, fails: fails);
      });
    }
  });

  group('A shared memory card gone here', () {
    const card = SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2');
    const cardFile = 'saves/mcd001.ps2';
    for (final kind in ServerKind.values) {
      for (final (how, known) in [
        for (final how in ['offline', 'that can\'t list the cards'])
          for (final known in [true, false]) (how, known),
      ]) {
        test('on ${kind.label}, at a launch $how: its record '
            '${known ? 'known to be' : 'not yet known to be'} the card\'s, a '
            'blank card never goes up', () async {
          final w = _World(kind);
          final a = w.device(
            'A',
            game: SaveGame(
              system: 'ps2',
              romFileName: 'Beta.iso',
              extensions: const ['iso'],
            ),
            places: ScenarioPlaces([
              _place,
            ], cardPlace: const CardPlaceAllSaves()),
          );
          final row = w.server.seed(
            _place,
            RemoteSaveKind.save,
            'mcd001.ps2',
            _b('v1'),
          );
          await a.play(cardFile, _b('v1'));
          await recordByOldCode(a, cardFile, row);
          if (known) await a.launch();
          expect(
            await a.store.identityOf((await _itemAt(a, cardFile))!.id),
            known ? card : isNull,
          );

          await a.remove(cardFile);
          if (how == 'offline') {
            a.fakeTransport.offline = true;
          } else {
            // The card's row is filed under another game than the one played.
            a.places = ScenarioPlaces([
              const RommGameRef(9),
            ], cardPlace: const CardPlaceAllSaves());
            w.server.addGame(const RommGameRef(9));
            a.fakeTransport.failNext(TransportCall.listAllSaves);
          }
          final step = await a.launch();
          a.fakeTransport.offline = false;
          expect(step.plan.failure == null, how != 'offline');

          await _blankNeverGoesUp(w, a, card, cardFile);
        });
      }

      test('on ${kind.label}, at a launch of one game: the next launch, of '
          'another, brings it back, for both', () async {
        SaveGame ps2(String name) => SaveGame(
          system: 'ps2',
          romFileName: name,
          extensions: const ['iso'],
        );
        final beta = ps2('Beta.iso');
        final gamma = ps2('Gamma.iso');
        const gammaPlace = RommGameRef(2);
        ScenarioPlaces at(RommGameRef place) =>
            ScenarioPlaces([place], cardPlace: const CardPlaceAllSaves());
        final w = _World(kind);
        w.server.addGame(gammaPlace);
        final a = w.device(
          'A',
          game: beta,
          library: [beta, gamma],
          places: at(_place),
        );
        await a.play(cardFile, _b('v1'));
        await a.launch();
        await a.close();
        await a.remove(cardFile);
        a.fakeTransport.failNext(TransportCall.listAllSaves);
        await a.launch();
        expect(
          (await _remoteAt(a, cardFile))!.state,
          SyncRecordState.goneHere.stored,
        );

        a
          ..game = gamma
          ..places = at(gammaPlace);
        var step = await a.launch();
        expect(step.outcomeOf(card), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(cardFile), _b('v1'));
        a
          ..game = beta
          ..places = at(_place);
        step = await a.launch();
        expect(step.caseOf(card), SyncCase.inSync);
        await w.expectNoSaveLost();
      });

      for (final known in [true, false]) {
        test('on ${kind.label}: gone from the server too, its record '
            '${known ? 'known to be' : 'not yet known to be'} the card\'s '
            'goes', () async {
          final w = _World(kind);
          final a = w.device(
            'A',
            game: SaveGame(
              system: 'ps2',
              romFileName: 'Beta.iso',
              extensions: const ['iso'],
            ),
            places: ScenarioPlaces([
              _place,
            ], cardPlace: const CardPlaceAllSaves()),
          );
          const inCore = 'saves/PCSX2/mcd001.ps2';
          final row = w.server.seed(
            _place,
            RemoteSaveKind.save,
            'mcd001.ps2',
            _b('v1'),
          );
          await a.play(inCore, _b('v1'));
          await recordByOldCode(a, inCore, row);
          if (known) await a.launch();
          final item = (await _itemAt(a, inCore))!;
          await a.remove(inCore);
          w.server.rows.remove(row);

          final step = await a.sweep();
          expect(step.caseOf(card), SyncCase.goneOnBoth);
          expect(step.outcomeOf(card), SaveRunOutcome.dropped);
          expect(a.store.allRemotes(item.id), isEmpty);

          await w.expectNoSaveLost(exempt: [_b('v1')]);
        });
      }
    }
  });

  group('A record not yet known to be the save\'s, its file gone', () {
    const inCore = 'saves/FCEUmm/Alpha.srm';
    for (final kind in ServerKind.values) {
      for (final (how, file) in [
        ('that can\'t list its kind', _srmFile),
        ('that can\'t list its kind', inCore),
        ('whose download fails', inCore),
      ]) {
        test('on ${kind.label}, at a launch $how: a blank file at $file never '
            'goes up', () async {
          final w = _World(kind);
          final a = w.device('A');
          final row = w.server.seed(
            _place,
            RemoteSaveKind.save,
            'Alpha.srm',
            _b('v1'),
          );
          await a.play(file, _b('v1'));
          await recordByOldCode(a, file, row);
          await a.remove(file);

          a.fakeTransport.failNext(
            how.endsWith('fails')
                ? TransportCall.fetch
                : TransportCall.listGameSaves,
          );
          // The states are listed: the pass is planned.
          expect((await a.launch()).plan.failure, isNull);

          // The record of the save moved to where a download goes, so a
          // blank file elsewhere is met as a new one.
          if (file == inCore) {
            expect(
              (await _remoteAt(a, _srmFile))!.state,
              SyncRecordState.goneHere.stored,
            );
            await a.play(file, _b('blank'));
            final step = await a.close();
            expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
            expect(row.bytes, _b('v1'));
            await a.launch();
            expect(await a.bytesAt(file), _b('v1'));
            expect(await a.neverTidiedOf(file), [_b('blank')]);
            await w.expectNoSaveLost();
          } else {
            await _blankNeverGoesUp(w, a, _srm, file);
          }
        });
      }

      test('on ${kind.label}: gone from the server too, it goes', () async {
        final w = _World(kind);
        final a = w.device('A');
        final row = w.server.seed(
          _place,
          RemoteSaveKind.save,
          'Alpha.srm',
          _b('v1'),
        );
        await a.play(inCore, _b('v1'));
        await recordByOldCode(a, inCore, row);
        final item = (await _itemAt(a, inCore))!;
        await a.remove(inCore);
        w.server.rows.remove(row);

        final step = await a.sweep();
        expect(step.outcomeOf(_srm), SaveRunOutcome.dropped);
        expect(a.store.allRemotes(item.id), isEmpty);

        await w.expectNoSaveLost(exempt: [_b('v1')]);
      });
    }
  });

  group('The place a download would go held by another save\'s record', () {
    // `Alpha_1.srm` was Alpha's `_1.srm` until the game Alpha_1 joined the
    // library.
    final alpha1 = SaveGame(
      system: 'nes',
      romFileName: 'Alpha_1.nes',
      extensions: const ['nes', 'zip'],
    );
    final before = GameSaveIdentity(_alpha.key, SaveKind.save, '_1.srm');
    final now = GameSaveIdentity(alpha1.key, SaveKind.save, '.srm');
    const file = 'saves/Alpha_1.srm';
    const inCore = 'saves/FCEUmm/Alpha_1.srm';
    const ps2File = 'saves/Beta_1.srm';
    const place1 = RommGameRef(2);

    for (final kind in ServerKind.values) {
      for (final how in ['lands', 'fails', 'can\'t be tried, offline']) {
        test('on ${kind.label}, and the download $how', () async {
          final w = _World(kind);
          w.server.addGame(place1);
          final a = w.device('A');
          await a.play(file, _b('old'));
          await a.launch();
          await a.close();
          final item = (await _itemAt(a, file))!;
          expect(await a.store.identityOf(item.id), before);

          // The game joins, with a save of its own on the server.
          a
            ..library.add(alpha1)
            ..game = alpha1
            ..places = ScenarioPlaces([place1]);
          final row = w.server.seed(
            place1,
            RemoteSaveKind.save,
            'Alpha_1.srm',
            _b('v1'),
          );
          final offline = how.endsWith('offline');
          if (offline) {
            // Offline, only a record of its own names the save.
            await recordByOldCode(a, inCore, row);
            await a.store.setIdentity((await _itemAt(a, inCore))!.id, now);
          }
          await a.remove(file);

          a.fakeTransport.offline = offline;
          if (how == 'fails') a.fakeTransport.failNext(TransportCall.fetch);
          await a.launch();
          a.fakeTransport.offline = false;

          if (how != 'lands') {
            expect(await a.store.identityOf(item.id), before);
            expect(
              (await _remoteAt(a, file))!.state,
              SyncRecordState.goneHere.stored,
            );
            await a.play(file, _b('blank'));
            final step = await a.close();
            expect(step.caseOf(now), SyncCase.goneHereThenFile);
            expect(row.bytes, _b('v1'));
            await a.launch();
            expect(await a.neverTidiedOf(file), [_b('blank')]);
          }
          expect(await a.bytesAt(file), _b('v1'));
          expect((await _itemAt(a, file))!.id, item.id);
          expect(await a.store.identityOf(item.id), now);
          final remote = (await _remoteAt(a, file))!;
          expect(remote.serverId, row.id);

          // The other save's own passes leave it alone, here or not.
          a
            ..game = _alpha
            ..places = ScenarioPlaces([_place]);
          await a.sweep();
          a.fakeTransport.offline = true;
          await a.launch();
          a.fakeTransport.offline = false;
          expect(await _remoteAt(a, file), _unchanged(remote));

          await w.expectNoSaveLost();
        });
      }

      for (final (base, launched) in [
        // The row holds what the old record last synced, or another version.
        ('v1', alpha1),
        ('old', alpha1),
        // The other game's own launch, before this one's.
        ('v1', _alpha),
      ]) {
        test('on ${kind.label}, at a launch of ${launched.romFileName} offline '
            'with no other record of the save, last synced at $base: a blank '
            'file never goes up', () async {
          final w = _World(kind);
          w.server.addGame(place1);
          final a = w.device('A');
          await a.play(file, _b(base));
          await a.launch();
          await a.close();
          final item = (await _itemAt(a, file))!;
          a
            ..library.add(alpha1)
            ..game = launched;
          final row = w.server.seed(
            place1,
            RemoteSaveKind.save,
            'Alpha_1.srm',
            _b('v1'),
          );

          // Still there, it is marked by neither game.
          a.fakeTransport.offline = true;
          expect((await a.launch()).result.wroteAnything, isFalse);
          await a.remove(file);
          await a.launch();
          a.fakeTransport.offline = false;
          expect(await a.store.identityOf(item.id), before);

          a
            ..game = alpha1
            ..places = ScenarioPlaces([place1]);
          await _blankNeverGoesUp(w, a, now, file, of: row);
          expect(await a.store.identityOf(item.id), now);
        });
      }

      /// Beta_1's save on a PS2, at a path recorded as Beta's `_1.srm` until
      /// Beta_1 joined the library, the row of that record listed with every
      /// other save of the account. The file here holds [here], or is gone.
      Future<(_World, SimulatedDevice, SaveIdentity, FakeSaveRow)> listed(
        String? here,
      ) async {
        SaveGame ps2(String name) => SaveGame(
          system: 'ps2',
          romFileName: name,
          extensions: const ['iso'],
        );
        final beta1 = ps2('Beta_1.iso');
        final w = _World(kind);
        w.server.addGame(place1);
        ScenarioPlaces at(RommGameRef place) =>
            ScenarioPlaces([place], cardPlace: const CardPlaceAllSaves());
        final a = w.device('A', game: ps2('Beta.iso'), places: at(_place));
        await a.play(ps2File, _b('old'));
        await a.launch();
        await a.close();
        a
          ..library.add(beta1)
          ..game = beta1
          ..places = at(place1);
        final row = w.server.seed(
          place1,
          RemoteSaveKind.save,
          'Beta_1.srm',
          _b('v1'),
        );
        if (here == null) {
          await a.remove(ps2File);
        } else if (here != 'old') {
          await a.play(ps2File, _b(here));
        }
        return (w, a, GameSaveIdentity(beta1.key, SaveKind.save, '.srm'), row);
      }

      test('on ${kind.label}, that record\'s row still listed: the save comes '
          'down, and syncs from then on', () async {
        final (w, a, id, row) = await listed(null);
        var step = await a.launch();
        expect(step.plan[id]!.notes, isEmpty);
        expect(step.outcomeOf(id), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(ps2File), _b('v1'));

        await a.play(ps2File, _b('A2'));
        step = await a.close();
        expect(step.caseOf(id), SyncCase.changedHere);
        expect(row.bytes, _b('A2'));
        await w.expectNoSaveLost();
      });

      test('on ${kind.label}, that record\'s row still listed, and a file '
          'here unchanged since: the save comes down unasked', () async {
        final (w, a, id, row) = await listed('old');
        // Nothing here is unsynced: on return there is nothing to do.
        var step = await a.close();
        expect(step.result.wroteAnything, isFalse);
        expect(step.bellOf(id), isFalse);

        step = await a.launch();
        expect(step.plan.asks, isFalse);
        expect(step.caseOf(id), SyncCase.changedOnServer);
        expect(step.outcomeOf(id), SaveRunOutcome.downloaded);
        expect(step.bellOf(id), isFalse);
        expect(await a.bytesAt(ps2File), _b('v1'));
        expect(await a.slotOf(ps2File), _b('old'));

        await a.play(ps2File, _b('A2'));
        step = await a.close();
        expect(step.caseOf(id), SyncCase.changedHere);
        expect(row.bytes, _b('A2'));
        await w.expectNoSaveLost();
      });

      test('on ${kind.label}, that record\'s row still listed, and a file '
          'here played on: the player is asked, and the save syncs from '
          'then on', () async {
        const here = 'A2';
        final (w, a, id, row) = await listed(here);
        // What the other save last synced is no base of this one.
        var step = await a.close();
        expect(step.caseOf(id), SyncCase.firstMeetingAfterSwitch);
        expect(step.outcomeOf(id), SaveRunOutcome.waiting);
        expect(step.bellOf(id), isTrue);
        expect((await a.sweep()).bellOf(id), isFalse);
        expect(row.bytes, _b('v1'));

        step = await a.launch(choice: PlayerChoice.thisDevice);
        expect(step.outcomeOf(id), SaveRunOutcome.uploaded);
        expect(row.bytes, _b(here));
        expect(await a.serverCopiesOf(ps2File), [_b('v1')]);

        // The record names this save's row now, and is its own.
        await a.play(ps2File, _b('A3'));
        step = await a.close();
        expect(step.caseOf(id), SyncCase.changedHere);
        expect(row.bytes, _b('A3'));
        await w.expectNoSaveLost();
      });

      test('on ${kind.label}, that record\'s row still listed, and a file '
          'here the server has no row of: it goes up once played on', () async {
        final (w, a, id, row) = await listed('old');
        w.server.rows.remove(row);
        expect((await a.close()).outcomeOf(id), isNot(SaveRunOutcome.uploaded));

        await a.play(ps2File, _b('A2'));
        final step = await a.close();
        expect(step.outcomeOf(id), SaveRunOutcome.uploadedAsNew);
        // The other save's row is left alone.
        expect(
          [for (final r in w.server.rows) (r.game, utf8.decode(r.bytes))],
          [(_place, 'old'), (place1, 'A2')],
        );
        await w.expectNoSaveLost(exempt: [_b('v1')]);
      });

      test('on ${kind.label}, the save on neither side: the other save\'s '
          'record is not dropped', () async {
        final (w, a, id, row) = await listed(null);
        final item = (await _itemAt(a, ps2File))!;
        w.server.rows.remove(row);
        final step = await a.sweep();
        expect(step.outcomeOf(id), isNot(SaveRunOutcome.dropped));
        expect(a.store.allRemotes(item.id), hasLength(1));
        // The seeded row was taken away on the server.
        await w.expectNoSaveLost(exempt: [_b('v1')]);
      });

      test('on ${kind.label}: a record still surely the other game\'s is not '
          'taken at a launch offline', () async {
        // Named as Alpha's `_1.srm` would be, but the longer name is Alpha_1's.
        final w = _World(kind);
        w.server.addGame(place1);
        final a = w.device(
          'A',
          game: alpha1,
          library: [_alpha, alpha1],
          places: ScenarioPlaces([place1]),
        );
        await a.play(file, _b('v1'));
        await a.launch();
        await a.close();
        final remote = (await _remoteAt(a, file))!;
        await a.remove(file);

        a
          ..game = _alpha
          ..places = ScenarioPlaces([_place])
          ..fakeTransport.offline = true;
        final step = await a.launch();

        expect(step.plan.saves, isEmpty);
        expect(await _remoteAt(a, file), _unchanged(remote));

        await w.expectNoSaveLost();
      });

      test('on ${kind.label}: held by two records, nothing comes down there, '
          'and the game\'s other saves still sync', () async {
        final w = _World(kind);
        final a = w.device('A');
        await _shareBase(a, [], _b('v1'));
        await a.play('saves/Alpha.rtc', _b('clock'));
        await a.close();
        await a.store.addItemBeside(a.path(_srmFile));
        await a.remove(_srmFile);
        final rtc = GameSaveIdentity(_alpha.key, SaveKind.save, '.rtc');
        w.server.write(w.server.only('Alpha.rtc'), _b('clock 2'));

        var step = await a.launch();
        expect(step.plan[_srm]!.notes, [SaveNote.ambiguousItem]);
        expect(step.outcomeOf(rtc), SaveRunOutcome.downloaded);
        expect(step.result.stoppedEarly, isFalse);
        expect(await a.bytesAt(_srmFile), isNull);

        await a.play(_srmFile, _b('blank'));
        await a.close();
        step = await a.launch();
        expect(step.plan[_srm]!.notes, [SaveNote.ambiguousItem]);
        expect(await a.bytesAt(_srmFile), _b('blank'));
        expect(w.row, _b('v1'));

        await w.expectNoSaveLost();
      });
    }
  });

  group('Two games of two systems over one save file', () {
    SaveGame sonic(String system) => SaveGame(
      system: system,
      romFileName: 'Sonic.$system',
      extensions: [system],
    );
    const file = 'saves/Sonic.srm';

    for (final (kind, first, second) in [
      for (final kind in ServerKind.values) ...[
        (kind, 'genesis', 'sms'),
        // A PS2 game's pass lists every save of the account, for the cards:
        // the other game's row too.
        (kind, 'ps2', 'genesis'),
        (kind, 'genesis', 'ps2'),
      ],
    ]) {
      final places = {
        first: const RommGameRef(11),
        second: const RommGameRef(12),
      };
      ScenarioPlaces placesOf(String system) => ScenarioPlaces([
        places[system]!,
      ], cardPlace: system == 'ps2' ? const CardPlaceAllSaves() : null);
      test('on ${kind.label}, $first and $second: played in turn, each launch '
          'has its own game\'s save, unasked, until the file changes '
          'unsynced', () async {
        final w = _World(kind);
        places.values.forEach(w.server.addGame);
        final games = {for (final s in places.keys) s: sonic(s)};
        final a = w.device(
          'A',
          game: games[first],
          library: [...games.values],
          places: placesOf(first),
        );
        GameSaveIdentity turnOf(String system) {
          a
            ..game = games[system]!
            ..places = placesOf(system);
          return GameSaveIdentity(games[system]!.key, SaveKind.save, '.srm');
        }

        List<int>? rowOf(String system) => w.server.rows
            .where((r) => r.game == places[system])
            .singleOrNull
            ?.bytes;

        for (var round = 1; round <= 5; round++) {
          for (final system in places.keys) {
            final id = turnOf(system);
            var step = await a.launch();
            expect(step.plan.asks, isFalse, reason: '$system $round');
            expect(step.result.notices, isEmpty);
            if (round > 1) {
              expect(await a.bytesAt(file), _b('$system ${round - 1}'));
            }
            // The first time, the server has none: the file is left alone.
            expect(rowOf(system), round == 1 ? isNull : isNotNull);
            await a.play(file, _b('$system $round'));
            step = await a.close();
            expect(step.bellOf(id), isFalse);
            for (final other in places.keys) {
              expect(
                rowOf(other) == null ? null : utf8.decode(rowOf(other)!),
                anyOf(isNull, startsWith(other)),
              );
            }
            expect(rowOf(system), _b('$system $round'));
          }
        }

        // One game played on offline, then the other launched.
        turnOf(first);
        await a.launch();
        await a.play(file, _b('$first offline'));
        final id = turnOf(second);
        var step = await a.launch();
        expect(step.plan.asks, isTrue);
        expect(step.caseOf(id), SyncCase.firstMeetingAfterSwitch);
        step = await a.launch(choice: PlayerChoice.server);
        expect(await a.bytesAt(file), _b('$second 5'));
        expect(await a.deviceCopiesOf(file), [_b('$first offline')]);
        expect(rowOf(first), _b('$first 5'));
        turnOf(first);
        step = await a.launch();
        expect(step.plan.asks, isFalse);
        expect(await a.bytesAt(file), _b('$first 5'));

        await w.expectNoSaveLost();
      });
    }

    for (final kind in ServerKind.values) {
      /// Two games of one name, on `genesis` and `sms`, over one emulator's
      /// folder, each with a place of its own.
      (_World, SimulatedDevice, void Function(String system)) shared() {
        final w = _World(kind);
        const places = {'genesis': RommGameRef(11), 'sms': RommGameRef(12)};
        places.values.forEach(w.server.addGame);
        final games = {for (final s in places.keys) s: sonic(s)};
        final a = w.device(
          'A',
          game: games['genesis'],
          library: [...games.values],
          places: ScenarioPlaces([places['genesis']!]),
        );
        return (
          w,
          a,
          (system) => a
            ..game = games[system]!
            ..places = ScenarioPlaces([places[system]!]),
        );
      }

      for (final closes in [false, true]) {
        test('on ${kind.label}: one state file, two cores: progress made '
            'offline goes up on its own game\'s row, the other game '
            '${closes ? 'launched and closed' : 'launched'} '
            'meanwhile', () async {
          final fceumm = File('test/fixtures/fceumm_sample.state')
              .readAsBytesSync();
          final mesen = File('test/fixtures/mesen_sample.state')
              .readAsBytesSync();
          const file = 'states/Sonic.state';
          final (w, a, turn) = shared();
          await a.play(file, fceumm);
          await a.launch();
          await a.close();
          final own = w.server.rows.single;
          final other = w.server.seed(
            const RommGameRef(12),
            RemoteSaveKind.state,
            'Sonic.state',
            mesen,
          );
          final played = [...fceumm, 1, 2, 3];
          a.fakeTransport.offline = true;
          await a.launch();
          await a.play(file, played);
          await a.close();
          a.fakeTransport.offline = false;

          // The other game's state is another core's: it is left alone, and
          // so is the record, which is the first game's.
          final before = (await _remoteAt(a, file))!;
          turn('sms');
          final id = GameSaveIdentity(a.game.key, SaveKind.state, '.state');
          for (var i = 0; i < 2; i++) {
            final step = await a.launch();
            expect(step.actionOf(id), SyncAction.recordSeen);
            expect(step.result.wroteAnything, isFalse);
            expect(await _remoteAt(a, file), _unchanged(before));
          }
          if (closes) await a.close();
          expect(await a.bytesAt(file), played);

          turn('genesis');
          // Closed, the other game's pass left the file waiting where the
          // states can be told apart by their hash: asked once.
          final asks = closes && kind == ServerKind.revisions;
          expect((await a.launch()).plan.asks, asks);
          final step = asks
              ? await a.launch(choice: PlayerChoice.thisDevice)
              : await a.close();
          expect(step.result.saves.single.outcome, SaveRunOutcome.uploaded);
          expect(own.bytes, played);
          expect(other.bytes, mesen);
          await w.expectNoSaveLost();
        });
      }

      for (final choice in [PlayerChoice.thisDevice, PlayerChoice.server]) {
        test('on ${kind.label}: one game\'s save deleted on the server, maybe '
            'its last copy here: the other game\'s launch asks, and it '
            'survives the answer ${choice.name}', () async {
          const file = 'saves/Sonic.srm';
          final (w, a, turn) = shared();
          await a.play(file, _b('last copy'));
          await a.launch();
          await a.close();
          w.server.rows.clear();
          await a.launch();
          expect(
            (await _remoteAt(a, file))!.state,
            SyncRecordState.deletedOnServer.stored,
          );
          w.server.seed(
            const RommGameRef(12),
            RemoteSaveKind.save,
            'Sonic.srm',
            _b('other game'),
          );

          turn('sms');
          final asked = await a.launch();
          expect(asked.plan.asks, isTrue);
          expect(await a.bytesAt(file), _b('last copy'));
          await a.launch(choice: choice);
          final kept = choice == PlayerChoice.server;
          expect(await a.bytesAt(file), _b(kept ? 'other game' : 'last copy'));
          expect(await a.deviceCopiesOf(file), [if (kept) _b('last copy')]);
          await w.expectNoSaveLost();
        });
      }
    }
  });

  group('Two rows of one save on the server', () {
    for (final kind in ServerKind.values) {
      test('on ${kind.label}: the name seeded twice, the newest row by the '
          'server\'s time wins', () async {
        final w = _World(kind);
        final first = w.server.seed(
          _place,
          RemoteSaveKind.save,
          'Alpha.srm',
          _b('created first'),
        );
        final second = w.server.seed(
          _place,
          RemoteSaveKind.save,
          'Alpha.srm',
          _b('created second'),
        );
        // The row created first has the later server time (and the lower
        // id): the time decides, not the order or the id.
        first.serverTime = second.serverTime.add(const Duration(minutes: 1));
        final a = w.device('A');
        final b = w.device('B');

        var step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.newOnServer);
        expect(await a.bytesAt(_srmFile), _b('created first'));
        await b.play(_srmFile, _b('B blank'));
        step = await b.launch();
        expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
        expect(await b.bytesAt(_srmFile), _b('created first'));
        expect(await b.neverTidiedOf(_srmFile), [_b('B blank')]);

        await a.play(_srmFile, _b('A2'));
        step = await a.close();
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(first.bytes, _b('A2'));
        step = await b.launch();
        expect(step.caseOf(_srm), SyncCase.changedOnServer);
        expect(await b.bytesAt(_srmFile), _b('A2'));
        expect((await _remoteAt(b, _srmFile))!.serverId, first.id);
        expect(second.bytes, _b('created second'));

        await w.expectNoSaveLost();
      });
    }

    for (final kind in ServerKind.values) {
      test('on ${kind.label}: two creates in the race window', () async {
        // Only a server like RomM adds a second row there; a server with
        // revisions refuses the second create.
        final w = _World(kind);
        final a = w.device('A');
        final b = w.device('B');
        final c = w.device('C');
        await a.play(_srmFile, _b('A new'));
        await b.play(_srmFile, _b('B new'));

        // B's create lands after A's transport checked the name and before
        // the server writes A's.
        late RemoteSave bWrote;
        w.server.beforeNextWrite = () => bWrote = w.server.factsOf(
          w.server.seed(
            _place,
            RemoteSaveKind.save,
            'Alpha.srm',
            _b('B new'),
            device: 'B',
          ),
        );
        var step = await a.close();
        await recordWritten(b, _srmFile, _srm, bWrote);

        if (kind == ServerKind.rommLike) {
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploadedAsNew);
          final rows = w.server.rowsNamed('Alpha.srm');
          expect(rows.map((r) => r.bytes), [_b('B new'), _b('A new')]);

          // The newest row by the server's time wins everywhere. B's own
          // row is still listed, but B now holds its bytes only in the
          // before-download slot, which the next download replaces: a
          // decided limit (fragile but passing).
          step = await b.launch();
          expect(step.caseOf(_srm), SyncCase.changedOnServer);
          expect(await b.bytesAt(_srmFile), _b('A new'));
          expect(await b.slotOf(_srmFile), _b('B new'));
          step = await c.launch();
          expect(step.caseOf(_srm), SyncCase.newOnServer);
          expect(await c.bytesAt(_srmFile), _b('A new'));
          step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.inSync);
          expect(rows.first.bytes, _b('B new'));
        } else {
          // Refused, decided again as a first meeting: it waits for a
          // launch, where the server's copy wins and A's is kept.
          expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
          expect(w.server.rowsNamed('Alpha.srm'), hasLength(1));
          step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
          expect(await a.bytesAt(_srmFile), _b('B new'));
          expect(await a.neverTidiedOf(_srmFile), [_b('A new')]);
        }

        await w.expectNoSaveLost();
      });
    }
  });

  group('A launch download that didn\'t land (NEO-366)', () {
    for (final kind in ServerKind.values) {
      test('on ${kind.label}: the emulator\'s blank file never goes up over '
          'the server\'s copy', () async {
        // The file is gone here (case 10), the download fails, and the
        // emulator makes a blank file. The save was recorded as gone here,
        // so on return the blank file is no change of this device's (case
        // 10b): it waits, and the next launch takes the server's copy and
        // keeps the blank one.
        final w = _World(kind);
        final a = w.device('A');
        await a.play(_srmFile, _b('h0'));
        await a.launch();
        await a.close();
        await a.remove(_srmFile);

        a.fakeTransport.failNext(TransportCall.fetch);
        var step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.deletedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.didNotSync);
        expect(step.notesOf(_srm), [
          SaveRunNote.fetchFailed,
          SaveRunNote.goneHere,
        ]);
        expect(a.launchSynced, isEmpty);

        await a.play(_srmFile, _b('blank'));
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.goneHereThenFile);
        expect(step.outcomeOf(_srm), SaveRunOutcome.recorded);
        expect(await a.bytesAt(_srmFile), _b('blank'));
        expect(w.row, _b('h0'), reason: 'the server keeps its copy');

        step = await a.launch();
        expect(step.caseOf(_srm), SyncCase.goneHereThenFile);
        expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        expect(await a.bytesAt(_srmFile), _b('h0'));
        expect(await a.neverTidiedOf(_srmFile), [_b('blank')]);
        expect(w.row, _b('h0'));

        await w.expectNoSaveLost();
      });
    }
  });

  group('Fragile but passing', () {
    for (final kind in ServerKind.values) {
      test('on ${kind.label}: another device\'s write in the window before '
          'an update', () async {
        final w = _World(kind);
        final a = w.device('A');
        final b = w.device('B');
        await _shareBase(a, [b], _b('v1'));
        final row = w.server.only('Alpha.srm');

        await b.play(_srmFile, _b('B2'));
        await a.play(_srmFile, _b('A2'));
        // B's update lands after A's transport checked the row and before
        // the server writes A's.
        late RemoteSave bWrote;
        w.server.beforeNextWrite = () {
          w.server.write(row, _b('B2'), device: 'B');
          bWrote = w.server.factsOf(row);
        };
        var step = await a.close();
        await recordWritten(b, _srmFile, _srm, bWrote);

        if (kind == ServerKind.rommLike) {
          // Without revisions the server writes what it is sent: B2 is
          // written over on the server. B still has it, but after its next
          // launch only in the before-download slot (a decided limit).
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
          expect(row.bytes, _b('A2'));
          step = await b.launch();
          expect(step.caseOf(_srm), SyncCase.changedOnServer);
          expect(await b.bytesAt(_srmFile), _b('A2'));
          expect(await b.slotOf(_srmFile), _b('B2'));
        } else {
          // With revisions the server refuses A's write; decided again, it
          // waits for a launch, which asks.
          expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
          expect(row.bytes, _b('B2'));
          step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.changedOnBoth);
          expect(step.plan.asks, isTrue);
        }

        await w.expectNoSaveLost();
      });
    }
  });

  group('Three devices taking turns on a real disk', () {
    for (final kind in ServerKind.values) {
      test(
        'on ${kind.label}, kept copies written and tidied for real',
        () async {
          final temp = Directory.systemTemp.createTempSync('neo342-disk-');
          addTearDown(() => temp.delete(recursive: true));
          final versions = SaveVersions();
          final server = ScenarioServer.of(kind, versions: versions)
            ..addGame(_place);
          KeptCopyWriter writer() => kind == ServerKind.revisions
              ? NeoSyncKeptCopyWriter()
              : RommKeptCopyWriter();
          DiskDevice device(String name) => DiskDevice(
            name: name,
            root: p.join(temp.path, name, 'retroarch'),
            transport: ScenarioTransport(server, device: name),
            connection: kind.connection,
            places: ScenarioPlaces([_place]),
            game: _alpha,
            copies: writer(),
          )..versions = versions;
          final a = device('A');
          final b = device('B');
          final c = device('C');
          List<int> row() => server.only('Alpha.srm').bytes;

          await a.play(_srmFile, _b('A1'));
          await a.launch();
          var step = await a.close();
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploadedAsNew);

          step = await b.launch();
          expect(step.caseOf(_srm), SyncCase.newOnServer);
          expect(await b.keptCopies(), isEmpty);
          await b.play(_srmFile, _b('B1'));
          await b.close();
          expect(row(), _b('B1'));

          await c.play(_srmFile, _b('C blank'));
          step = await c.launch();
          expect(step.caseOf(_srm), SyncCase.firstMeetingDiffers);
          expect(await c.neverTidiedOf(_srmFile), [_b('C blank')]);
          await c.play(_srmFile, _b('C1'));
          await c.close();

          // A takes several turns: each download replaces its slot.
          for (final turn in ['A2', 'A3', 'A4']) {
            step = await a.launch();
            expect(step.caseOf(_srm), SyncCase.changedOnServer);
            await a.play(_srmFile, _b(turn));
            step = await a.close();
            expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
            step = await b.launch();
            expect(step.caseOf(_srm), SyncCase.changedOnServer);
            await b.play(_srmFile, _b('B after $turn'));
            await b.close();
          }
          expect(await a.slotOf(_srmFile), _b('A3'));
          expect((await a.copiesOf(_srmFile)).length, 1);

          // B and C start each round from one base and both play; C
          // returns second each time: case 4 keeps B's version on C, as a
          // dated copy. Four rounds pass the limit of three dated copies.
          // C's dated copies of the save, by path.
          Future<Map<String, List<int>>> datedOnC() async => {
            for (final e in (await c.copiesOf(_srmFile)).entries)
              if (const {
                kept.KeptCopySource.otherDevice,
                kept.KeptCopySource.serverConflict,
              }.contains(kept.parseKeptCopyPath(e.key)!.source))
                e.key: e.value,
          };
          // The tidy keeps the newest by file time: each round's copy is
          // given a time a minute after the last one's, so no two tie on a
          // file system with coarse times.
          final start = DateTime.now().subtract(const Duration(hours: 1));
          for (var round = 1; round <= 4; round++) {
            await b.launch();
            await c.launch();
            await b.play(_srmFile, _b('B round $round'));
            await c.play(_srmFile, _b('C round $round'));
            step = await b.close();
            expect(step.caseOf(_srm), SyncCase.changedHere);
            step = await c.close();
            expect(step.caseOf(_srm), SyncCase.changedOnBoth);
            expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
            expect(row(), _b('C round $round'));
            for (final e in (await datedOnC()).entries) {
              final from = int.parse(utf8.decode(e.value).split(' ').last);
              await File(e.key)
                  .setLastModified(start.add(Duration(minutes: from)));
            }
          }

          // The real tidy left the three newest of C's dated copies, and the
          // copy of its blank file, which is never tidied.
          expect(
            (await datedOnC()).values,
            unorderedEquals([
              _b('B round 2'),
              _b('B round 3'),
              _b('B round 4'),
            ]),
          );
          expect(await c.neverTidiedOf(_srmFile), [_b('C blank')]);

          // Nothing half-written is left on any device.
          for (final d in [a, b, c]) {
            expect(
              (await d.filesHeld()).keys.where(
                (k) => k.endsWith(kept.neoSyncPartialMarker),
              ),
              isEmpty,
            );
          }

          // B's first round was kept only as C's oldest dated copy (B's
          // slot moved on), and the tidy's limit removed it: a decided
          // limit, the one version let go.
          await fakes.expectNoSaveLost(
            versions,
            devices: [a, b, c],
            servers: [server],
            exempt: [_b('B round 1')],
          );
        },
      );
    }
  });
}
