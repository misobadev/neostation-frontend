import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';

import 'support/engine_pass_fakes.dart';
import 'support/engine_scenario_fakes.dart';
import 'support/fake_save_transport.dart';
import 'support/folder_pass_fakes.dart';

// What a launch couldn't see (NEO-379): a folder it may not read, or a card
// that isn't mounted. Each save is judged by its own places, and the blank
// file an emulator makes never goes up over the server's copy.

const _place = RommGameRef(1);

final _alpha = SaveGame(
  system: 'nes',
  romFileName: 'Alpha.nes',
  extensions: const ['nes'],
);

final _srm = GameSaveIdentity(_alpha.key, SaveKind.save, '.srm');
final _state = GameSaveIdentity(_alpha.key, SaveKind.state, '.state');
const _srmFile = 'saves/Alpha.srm';
const _stateFile = 'states/Alpha.state';
const _card = '/media/deck/CARD';

List<int> _b(String text) => utf8.encode(text);

/// A layout that says the emulator reads `saves/FCEUmm/`, and can't tell of
/// any other place.
class _ReadsOne extends ScenarioLayout {
  _ReadsOne(super.root, super.library);

  @override
  EmulatorReads readsOf(String path) =>
      super.readsOf(path) == EmulatorReads.reads
      ? EmulatorReads.reads
      : EmulatorReads.unknown;
}

/// A device whose layout is a [_ReadsOne].
class _ReadsOneDevice extends SimulatedDevice {
  _ReadsOneDevice({
    required super.name,
    required super.root,
    required super.transport,
    required super.connection,
    required super.places,
    required super.game,
  });

  @override
  GamePassTarget get target => GamePassTarget(
    system: game.system,
    game: game.key,
    library: library,
    places: places,
    layout: _ReadsOne(root, library)..savesIn = 'FCEUmm',
  );
}

void main() {
  for (final kind in ServerKind.values) {
    group('On ${kind.label},', () {
      late ScenarioServer server;
      late SaveVersions versions;
      late SimulatedDevice a;

      setUp(() {
        versions = SaveVersions();
        server = ScenarioServer.of(kind, versions: versions)..addGame(_place);
        a = SimulatedDevice(
          name: 'A',
          root: '$_card/retroarch',
          transport: ScenarioTransport(server, device: 'A'),
          connection: kind.connection,
          places: ScenarioPlaces([_place]),
          game: _alpha,
        )..versions = versions;
        // Another folder on the same mount point: `/media/deck` is there.
        a.fakeFiles.makeFolder('/media/deck/OTHER');
      });

      Future<void> nothingLost() =>
          expectNoSaveLost(versions, devices: [a], servers: [server]);

      Future<SyncRemote> remoteAt(String relative) async {
        final item =
            (await a.store.findItem(a.path(relative)) as SyncItemOne).item;
        return (await a.store.remoteOf(item.id, a.connection))!;
      }

      Future<String?> state([String relative = _srmFile]) async =>
          (await remoteAt(relative)).state;

      Future<void> setState(String? to, {String relative = _srmFile}) async {
        final r = await remoteAt(relative);
        await a.store.saveRemote(
          a.connection,
          SyncRemote(
            id: r.id,
            itemId: r.itemId,
            provider: r.provider,
            scope: r.scope,
            serverId: r.serverId,
            baseRevision: r.baseRevision,
            baseHash: r.baseHash,
            serverTime: r.serverTime,
            state: to,
            syncedFileTime: r.syncedFileTime,
            syncedFileSize: r.syncedFileSize,
            syncedCloudTime: r.syncedCloudTime,
          ),
        );
      }

      Future<void> synced(String file) async {
        await a.play(file, _b('v1'));
        await a.launch();
        await a.close();
        expect(server.rows.single.bytes, _b('v1'));
      }

      /// The card goes; its files as they were, to put back.
      Future<Map<String, List<int>>> unmount() async {
        final files = await a.filesHeld();
        a.fakeFiles.removeFolder(_card);
        return files;
      }

      void mount(Map<String, List<int>> files) =>
          files.forEach(a.fakeFiles.write);

      for (final lands in [true, false]) {
        test('a save gone beside a folder that can\'t be read '
            '${lands ? 'comes down' : 'is marked when its download fails, and '
                      'a blank file never goes up'}', () async {
          await synced(_srmFile);
          await a.remove(_srmFile);
          a.fakeFiles
            ..makeFolder(a.path('saves/lost+found'))
            ..makeUnreadable(a.path('saves/lost+found'));

          if (!lands) a.fakeTransport.failNext(TransportCall.fetch);
          var step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.deletedHere);
          if (!lands) {
            expect(await state(), SyncRecordState.goneHere.stored);
            await a.play(_srmFile, _b('blank'));
            step = await a.close();
            expect(step.caseOf(_srm), SyncCase.goneHereThenFile);
            expect(server.rows.single.bytes, _b('v1'));
            step = await a.launch();
            expect(await a.neverTidiedOf(_srmFile), [_b('blank')]);
          }
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          expect(await a.bytesAt(_srmFile), _b('v1'));
          await nothingLost();
        });
      }

      group('a save with no record, a copy of it in a folder that can\'t be '
          'read, comes down beside it, and', () {
        const unseen = 'saves/FCEUmm/Alpha.srm';

        Future<void> downloadedBeside() async {
          server.seed(
            _place,
            RemoteSaveKind.save,
            'Alpha.srm',
            _b('v1'),
            device: 'B',
          );
          await a.play(unseen, _b('unseen'));
          a.fakeFiles.makeUnreadable(a.path('saves/FCEUmm'));
          final step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.newOnServer);
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          await a.close();
          a.fakeFiles.makeReadable(a.path('saves/FCEUmm'));
        }

        test('once seen, the file the emulator reads is the save', () async {
          a.layout.savesIn = '';
          await downloadedBeside();
          await a.launch();
          await a.play(_srmFile, _b('v2'));
          final step = await a.close();
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
          expect(await a.bytesAt(unseen), _b('unseen'));

          // Read instead, the unseen one is a first meeting: kept for good.
          a.layout.savesIn = 'FCEUmm';
          await a.launch();
          expect(await a.bytesAt(unseen), _b('v2'));
          expect(await a.neverTidiedOf(unseen), [_b('unseen')]);
          await nothingLost();
        });

        test(
          'with nothing to say which is read, both are left alone',
          () async {
            await downloadedBeside();
            await a.launch();
            final step = await a.close();
            expect(step.caseOf(_srm), SyncCase.undetermined);
            expect(await a.bytesAt(unseen), _b('unseen'));
            expect(await a.bytesAt(_srmFile), _b('v1'));
            expect(server.rows.single.bytes, _b('v1'));
            await nothingLost();
          },
        );
      });

      for (final how in ['online', 'offline', 'its wait run out']) {
        test('a save on a card that isn\'t mounted, at a launch $how: a blank '
            'file waits for a launch, which asks', () async {
          await synced(_srmFile);
          await unmount();

          a.fakeTransport.offline = how == 'offline';
          var step = await a.launch(
            deadline: how == 'its wait run out'
                ? (SwitchedDeadline()..expired = true)
                : null,
          );
          expect(await state(), SyncRecordState.conflictWaiting.stored);
          expect(step.bellOf(_srm), isFalse);
          expect(step.result.wroteAnything, isTrue);
          if (how == 'online') {
            expect(step.outcomeOf(_srm), SaveRunOutcome.recorded);
          }
          expect(step.result.launchSynced, isEmpty);
          // Said once.
          step = await a.launch();
          expect(step.result.wroteAnything, isFalse);

          a.fakeTransport.offline = false;
          await a.play(_srmFile, _b('blank'));
          for (final pass in [a.close, a.sweep]) {
            step = await pass();
            expect(step.caseOf(_srm), SyncCase.changedOnBoth);
            expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
            expect(step.bellOf(_srm), isFalse);
            expect(server.rows.single.bytes, _b('v1'));
          }
          step = await a.launch();
          expect(step.plan.asks, isTrue);
          step = await a.launch(choice: PlayerChoice.server);
          expect(await a.bytesAt(_srmFile), _b('v1'));
          await nothingLost();
        });
      }

      for (final (what, identity, file) in [
        ('a save', _srm, _srmFile),
        // A server like RomM gives states no hash to compare.
        ('a state', _state, _stateFile),
      ]) {
        for (final first in ['launch', 'return', 'sweep']) {
          test('the card taken out and put back, nothing changed: $what seen '
              'first at a $first is in sync with nothing asked', () async {
            await synced(file);
            final files = await unmount();
            await a.launch();
            expect(await state(file), SyncRecordState.conflictWaiting.stored);
            mount(files);

            final bells = <bool>[];
            if (first == 'return') {
              bells.add((await a.close()).bellOf(identity));
            }
            if (first == 'sweep') {
              bells.add((await a.sweep()).bellOf(identity));
            }
            final step = await a.launch();
            bells.add(step.bellOf(identity));
            expect(step.plan.asks, isFalse);
            expect(step.caseOf(identity), SyncCase.inSync);
            expect(a.fakeTransport.fetches, 0);
            expect(bells, everyElement(isFalse));
            expect(await state(file), SyncRecordState.synced.stored);
            expect(a.fakeTransport.updates, 0);
            expect(a.fakeTransport.creates, 1);
            expect(await a.keptCopies(), isEmpty);
          });
        }
      }

      for (final (what, identity, file) in [
        ('a save', _srm, _srmFile),
        ('a state', _state, _stateFile),
      ]) {
        test('the card put back unchanged after another device played: $what '
            'comes down with nothing asked', () async {
          await synced(file);
          final files = await unmount();
          await a.launch();
          expect(await state(file), SyncRecordState.conflictWaiting.stored);

          versions.add(_b('v2'), parent: _b('v1'));
          server.write(server.rows.single, _b('v2'));
          mount(files);
          final back = await a.close();
          expect(back.outcomeOf(identity), SaveRunOutcome.nothing);
          expect(back.bellOf(identity), isFalse);

          final step = await a.launch();
          expect(step.plan.asks, isFalse);
          expect(step.outcomeOf(identity), SaveRunOutcome.downloaded);
          expect(await a.bytesAt(file), _b('v2'));
          expect((await a.keptCopies()).values, [_b('v1')]);
          expect(await state(file), SyncRecordState.synced.stored);
          await nothingLost();
        });
      }

      /// 2026, and a day and a bit before it.
      const synced2 = 1767225600000;
      const older = synced2 - 100000000;

      /// `v1` and `v2` synced in turn, the last at [synced2].
      Future<void> syncedTwice() async {
        await synced(_srmFile);
        await a.play(_srmFile, _b('v2'));
        a.fakeFiles.setTime(a.path(_srmFile), synced2);
        await a.launch();
        final step = await a.close();
        expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
      }

      for (final when in ['before a launch', 'after a synced launch']) {
        test('a card swapped $when for one with an older save: nothing goes '
            'up, and the next launch asks', () async {
          await syncedTwice();
          if (when == 'after a synced launch') {
            expect((await a.launch()).result.launchSynced, {_srm});
          }
          await a.writeFile(_srmFile, _b('v1'));
          a.fakeFiles.setTime(a.path(_srmFile), older);

          final bells = <bool>[];
          for (final pass in [a.close, a.sweep]) {
            final step = await pass();
            expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
            expect(server.rows.single.bytes, _b('v2'));
            bells.add(step.bellOf(_srm));
          }
          expect(bells, [true, false]);
          final step = await a.launch();
          expect(step.plan.asks, isTrue);
          expect(await a.bytesAt(_srmFile), _b('v1'));
          await a.launch(choice: PlayerChoice.server);
          expect(await a.bytesAt(_srmFile), _b('v2'));
          await nothingLost();
        });
      }

      test('a save played as usual never waits nor asks, turn after '
          'turn', () async {
        await syncedTwice();
        for (var turn = 0; turn < 3; turn++) {
          var step = await a.launch();
          expect(step.plan.asks, isFalse);
          await a.play(_srmFile, _b('turn $turn'));
          step = await (turn == 1 ? a.sweep() : a.close());
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
          expect(step.bellOf(_srm), isFalse);
          expect(server.rows.single.bytes, _b('turn $turn'));
        }
        await nothingLost();
      });

      for (final how in ['online', 'offline', 'its wait run out']) {
        for (final blank in [true, false]) {
          test('progress whose upload waits, its card out at a launch $how: '
              '${blank ? 'a blank file never goes up' : 'the card back, it is '
                        'kept'}, and the next launch asks', () async {
            await synced(_srmFile);
            // The upload fails, so it waits.
            await a.play(_srmFile, _b('progress'));
            a.fakeTransport.failNext(TransportCall.update);
            await a.close();
            expect(await state(), SyncRecordState.uploadWaiting.stored);

            final files = await unmount();
            a.fakeTransport.offline = how == 'offline';
            var step = await a.launch(
              deadline: how == 'its wait run out'
                  ? (SwitchedDeadline()..expired = true)
                  : null,
            );
            a.fakeTransport.offline = false;
            expect(await state(), SyncRecordState.conflictWaiting.stored);
            expect(step.bellOf(_srm), isFalse);

            final here = blank ? _b('blank') : _b('progress');
            if (blank) {
              await a.play(_srmFile, here);
            } else {
              mount(files);
            }
            for (final pass in [a.close, a.sweep]) {
              step = await pass();
              expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
              expect(server.rows.single.bytes, _b('v1'));
              expect(await a.bytesAt(_srmFile), here);
            }

            step = await a.launch();
            expect(step.plan.asks, isTrue);
            expect(await a.bytesAt(_srmFile), here);
            if (blank) {
              await a.launch(choice: PlayerChoice.server);
              expect(await a.bytesAt(_srmFile), _b('v1'));
              // The progress is on the card, wherever that is.
              mount(files);
            } else {
              await a.launch(choice: PlayerChoice.thisDevice);
              expect(server.rows.single.bytes, _b('progress'));
            }
            await nothingLost();
          });
        }
      }

      test('progress made on the card meanwhile is asked about, never '
          'overwritten', () async {
        await synced(_srmFile);
        await unmount();
        await a.launch();
        await a.play(_srmFile, _b('played elsewhere'));
        var step = await a.launch();
        expect(step.plan.asks, isTrue);
        step = await a.launch(choice: PlayerChoice.thisDevice);
        expect(server.rows.single.bytes, _b('played elsewhere'));
        await nothingLost();
      });

      for (final waiting in SyncRecordState.values) {
        // These two are marked.
        if (waiting == SyncRecordState.synced ||
            waiting == SyncRecordState.uploadWaiting) {
          continue;
        }
        test(
          'a record that says ${waiting.stored} is not marked over',
          () async {
            await synced(_srmFile);
            await setState(waiting.stored);
            await unmount();
            final step = await a.launch();
            expect(step.plan[_srm]!.unseenRecords, isEmpty);
            expect(await state(), waiting.stored);
          },
        );
      }

      test('a state another core\'s version was looked at for is not '
          'marked', () async {
        await synced(_stateFile);
        final r = await remoteAt(_stateFile);
        await a.store.saveRemote(
          a.connection,
          SyncRemote(
            id: r.id,
            itemId: r.itemId,
            provider: r.provider,
            scope: r.scope,
            serverId: r.serverId,
            baseHash: r.baseHash,
            baseRevision: r.baseRevision,
            serverTime: r.serverTime,
            state: r.state,
            seenHash: 'abc',
            seenLocalToken: 'core',
          ),
        );
        await unmount();
        expect((await a.launch()).plan[_state]!.unseenRecords, isEmpty);
      });

      test('a shared memory card on a card that isn\'t mounted is marked at '
          'a launch offline too', () async {
        const file = 'saves/Mcd001.ps2';
        a = SimulatedDevice(
          name: 'A',
          root: '$_card/retroarch',
          transport: ScenarioTransport(server, device: 'A'),
          connection: kind.connection,
          places: ScenarioPlaces([
            _place,
          ], cardPlace: const CardPlaceAllSaves()),
          game: SaveGame(
            system: 'ps2',
            romFileName: 'Beta.iso',
            extensions: const ['iso'],
          ),
        )..versions = versions;
        a.fakeFiles.makeFolder('/media/deck/OTHER');
        await synced(file);
        await unmount();
        a.fakeTransport.offline = true;
        await a.launch();
        expect(await state(file), SyncRecordState.conflictWaiting.stored);
      });

      test('a record that never synced is not marked', () async {
        await synced(_srmFile);
        final r = await remoteAt(_srmFile);
        await a.store.saveRemote(
          a.connection,
          SyncRemote(
            id: r.id,
            itemId: r.itemId,
            provider: r.provider,
            scope: r.scope,
          ),
        );
        await unmount();
        expect((await a.launch()).plan[_srm]!.unseenRecords, isEmpty);
      });

      test('a status pass marks nothing', () async {
        await synced(_srmFile);
        await unmount();
        final status = await a.planner.plan(a.target, SyncMoment.statusOnly);
        expect(status[_srm]!.unseenRecords, isEmpty);
      });

      for (final first in ['a return', 'a sweep']) {
        for (final offline in [false, true]) {
          test('progress made offline, then $first '
              '${offline ? 'offline ' : ''}before the card is mounted: once it '
              'is, the progress goes up with no question', () async {
            await synced(_srmFile);
            a.fakeTransport.offline = true;
            await a.launch();
            await a.play(_srmFile, _b('played offline'));
            await a.close();

            final files = await unmount();
            a.fakeTransport.offline = offline;
            final before = await state();
            await (first == 'a return' ? a.close() : a.sweep());
            expect(await state(), before);

            a.fakeTransport.offline = false;
            mount(files);
            final launch = await a.launch();
            expect(launch.plan.asks, isFalse);
            final step = await a.close();
            expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
            expect(step.bellOf(_srm), isFalse);
            expect(server.rows.single.bytes, _b('played offline'));
            await nothingLost();
          });
        }
      }

      for (final offline in [false, true]) {
        group('a file that is there but can\'t be read, at a launch '
            '${offline ? 'offline' : 'online'},', () {
          Future<void> unreadable({required bool checked}) async {
            await synced(_srmFile);
            final item =
                (await a.store.findItem(a.path(_srmFile)) as SyncItemOne).item;
            final file = await a.fakeFiles.md5(a.path(_srmFile)) as FileHashed;
            await a.store.setFileCheck(
              item.id,
              fileTime: checked ? file.fileTime : null,
              fileSize: checked ? file.size : null,
              fileHash: checked ? file.md5 : null,
            );
            a.fakeFiles.makeUnreadable(a.path(_srmFile));
            a.fakeTransport.offline = offline;
          }

          test('waits: a blank file made there never goes up', () async {
            await unreadable(checked: false);
            var step = await a.launch();
            if (!offline) {
              expect(step.plan[_srm]!.notes, [SaveNote.unreadable]);
            }
            expect(await state(), SyncRecordState.conflictWaiting.stored);
            expect(step.bellOf(_srm), isFalse);

            a.fakeTransport.offline = false;
            a.fakeFiles.makeReadable(a.path(_srmFile));
            await a.play(_srmFile, _b('blank'));
            step = await a.close();
            expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
            expect(server.rows.single.bytes, _b('v1'));
          });

          test('is in sync again once read, with nothing asked', () async {
            await unreadable(checked: false);
            await a.launch();
            a.fakeTransport.offline = false;
            a.fakeFiles.makeReadable(a.path(_srmFile));
            final step = await a.launch();
            expect(step.plan.asks, isFalse);
            expect(step.caseOf(_srm), SyncCase.inSync);
            expect(await state(), SyncRecordState.synced.stored);
          });

          test('is not marked while its file check still matches', () async {
            await unreadable(checked: true);
            await a.launch();
            expect(await state(), SyncRecordState.synced.stored);
          });
        });
      }

      for (final strays in [1, 2]) {
        for (final offline in [false, true]) {
          test('the save\'s own folder can\'t be read, and $strays other '
              'file${strays > 1 ? 's' : ''} of its name can: a launch '
              '${offline ? 'offline' : 'online'} marks it, and a blank file '
              'never goes up', () async {
            const file = 'saves/FCEUmm/Alpha.srm';
            a = _ReadsOneDevice(
              name: 'A',
              root: '$_card/retroarch',
              transport: ScenarioTransport(server, device: 'A'),
              connection: kind.connection,
              places: ScenarioPlaces([_place]),
              game: _alpha,
            )..versions = versions;
            await synced(file);
            for (var i = 0; i < strays; i++) {
              await a.play('saves/backup$i/Alpha.srm', _b('stray $i'));
            }
            a.fakeFiles.makeUnreadable(a.path('saves/FCEUmm'));
            a.fakeTransport.offline = offline;
            await a.launch();
            a.fakeTransport.offline = false;
            expect(await state(file), SyncRecordState.conflictWaiting.stored);
            // Waiting already, a launch that syncs the other file doesn't
            // count as this one's.
            expect((await a.launch()).result.launchSynced, isEmpty);

            a.fakeFiles.makeReadable(a.path('saves/FCEUmm'));
            await a.play(file, _b('blank'));
            final step = await a.close();
            expect(step.outcomeOf(_srm), SaveRunOutcome.waiting);
            expect(server.rows.single.bytes, _b('v1'));
          });
        }
      }
    });
  }

  test('a standalone emulator\'s folder pass marks no file it couldn\'t see: '
      'no launch would settle it', () async {
    final rig = FolderRig();
    addTearDown(rig.dispose);
    final row = rig.row('card/GZLE.gci', _b('one'));
    rig
      ..local('card/GZLE.gci', _b('one'))
      ..local('A.gci', _b('a'));
    await rig.synced('card/GZLE.gci', row, _b('one'));
    rig.files.makeUnreadable(rig.path('card'));
    final plan = await rig.plan();
    expect(plan[folderFile('card/GZLE.gci')]!.unseenRecords, isEmpty);
    await rig.run(plan);
    expect(
      (await rig.remoteAt('card/GZLE.gci'))!.state,
      isNot(SyncRecordState.conflictWaiting.stored),
    );
  });

  test('a standalone emulator\'s folder pass uploads an old backup put back: '
      'no launch would settle it', () async {
    final rig = FolderRig();
    addTearDown(rig.dispose);
    const synced = 1767225600000;
    final row = rig.row('GZLE.gci', _b('one'));
    rig.local('GZLE.gci', _b('two'));
    rig.files.setTime(rig.path('GZLE.gci'), synced);
    await rig.synced('GZLE.gci', row, _b('one'));
    expect((await rig.pass()).saves.single.outcome, SaveRunOutcome.uploaded);
    expect((await rig.remoteAt('GZLE.gci'))!.syncedFileTime, synced);

    rig.local('GZLE.gci', _b('backup'));
    rig.files.setTime(rig.path('GZLE.gci'), synced - 100000000);
    final save = (await rig.pass()).saves.single;
    expect(save.decision!.syncCase, SyncCase.changedHere);
    expect(save.outcome, SaveRunOutcome.uploaded);
    expect(save.bell, isFalse);
    expect(row.bytes, _b('backup'));
  });
}
