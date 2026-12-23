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
          'launch offline, isn\'t known to be gone (a known limit)', () async {
        // With no row, no file and no identity, nothing names the save to the
        // pass, so its record can't be marked, and the emulator's blank file
        // counts as this device's change.
        final (w, a, _) = await carriedOver();
        await a.remove(_srmFile);
        a.fakeTransport.offline = true;
        var step = await a.launch();
        expect(step.plan.saves, isEmpty);
        a.fakeTransport.offline = false;

        await a.play(_srmFile, _b('blank'));
        step = await a.close();
        expect(step.caseOf(_srm), SyncCase.changedHere);
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(w.row, _b('blank'));

        await w.expectNoSaveLost(exempt: [_b('v1')]);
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
          expect(save.alsoGone.single.item.path, a.path(inCore));
          Future<String?> stateAt(String at) async =>
              (await _remoteAt(a, at))!.state;
          final gone = SyncRecordState.goneHere.stored;
          expect(
            await stateAt(_srmFile),
            lands ? SyncRecordState.synced.stored : gone,
          );
          expect(await stateAt(inCore), gone);
          // Nothing moved or learnt.
          expect(a.store.moves, 0);
          expect(
            await a.store.identityOf((await _itemAt(a, _srmFile))!.id),
            isNull,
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

      test('on ${kind.label}: while the save has a file here, its record at '
          'the other place isn\'t marked', () async {
        final (w, a, _) = await recordedTwice(kind);
        await a.remove(_srmFile);
        final before = await _remoteAt(a, _srmFile);

        await a.launch();
        w.versions.add(_b('A2'), parent: _b('v1'));
        await a.play(inCore, _b('A2'));
        final step = await a.close();

        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
        expect(step.plan[_srm]!.alsoGone, isEmpty);
        expect(await _remoteAt(a, _srmFile), _unchanged(before!));

        await w.expectNoSaveLost();
      });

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
          expect(step.notesOf(_srm), [SaveRunNote.fetchFailed]);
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
