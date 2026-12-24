import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/io_save_disk.dart';
import 'package:neostation/sync/engine/kept_copy_writer.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/engine/save_disk.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/utils/kept_save_copy.dart' as kept;
import 'package:path/path.dart' as p;

import 'support/engine_scenario_fakes.dart';
import 'support/fake_save_transport.dart';
import 'support/folder_pass_fakes.dart';

// Save folders that are links (NEO-379), planned and run on a real disk: a
// game's pass follows them, a standalone emulator's folder pass doesn't.

const _place = RommGameRef(1);

final _alpha = SaveGame(
  system: 'nes',
  romFileName: 'Alpha.nes',
  extensions: const ['nes'],
);

final _srm = GameSaveIdentity(_alpha.key, SaveKind.save, '.srm');
final _rtc = GameSaveIdentity(_alpha.key, SaveKind.save, '.rtc');

List<int> _b(String text) => utf8.encode(text);

/// A [DiskDevice] whose games' passes follow links to folders.
class _LinkedDevice extends DiskDevice {
  _LinkedDevice({
    required super.name,
    required super.root,
    required super.transport,
    required super.connection,
    required super.places,
    required super.game,
    required super.copies,
  });

  final _files = IoLocalFileFacts(wait: (_) async {}, followFolderLinks: true);

  @override
  LocalFileFacts get files => _files;

  @override
  SaveDisk get disk => const IoSaveDisk(followFolderLinks: true);
}

void main() {
  late Directory temp;
  late String card;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('neo379-links-');
    card = p.join(temp.path, 'card');
    await Directory(card).create();
  });

  tearDown(() => temp.delete(recursive: true));

  group('A game\'s pass', () {
    for (final kind in ServerKind.values) {
      // The whole saves folder on the card, or one core's folder in it.
      for (final linked in ['saves', 'saves/FCEUmm']) {
        test('syncs both ways through $linked as a link, on '
            '${kind.label}', () async {
          final server = ScenarioServer.of(kind)..addGame(_place);
          final device = _LinkedDevice(
            name: 'A',
            root: p.join(temp.path, 'retroarch'),
            transport: ScenarioTransport(server, device: 'A'),
            connection: kind.connection,
            places: ScenarioPlaces([_place]),
            game: _alpha,
            copies: kind == ServerKind.revisions
                ? NeoSyncKeptCopyWriter()
                : RommKeptCopyWriter(),
          );
          if (linked != 'saves') device.layout.savesIn = 'FCEUmm';
          final link = Link(device.path(linked));
          await link.parent.create(recursive: true);
          await link.create(card);
          final srm = File(p.join(card, 'Alpha.srm'));
          final rtc = File(p.join(card, 'Alpha.rtc'));

          // New on the server: written where the link leads.
          final row = server.seed(
            _place,
            RemoteSaveKind.save,
            'Alpha.srm',
            _b('one'),
            device: 'B',
          );
          var step = await device.launch();
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          expect(await srm.readAsBytes(), _b('one'));

          // Changed here, and one new here.
          await srm.writeAsBytes(_b('two, longer'));
          await rtc.writeAsBytes(_b('clock'));
          step = await device.close();
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
          expect(step.outcomeOf(_rtc), SaveRunOutcome.uploadedAsNew);
          expect(row.bytes, _b('two, longer'));

          // Changed on the server: replaced, the copy kept beside it.
          server.write(row, _b('three'));
          step = await device.launch();
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          expect(await srm.readAsBytes(), _b('three'));
          final copy = step[_srm]!.keptCopy!;
          expect(p.dirname(copy), device.path(linked));
          expect(await File(copy).readAsBytes(), _b('two, longer'));

          // The record is kept by the path the link gives.
          expect(
            await device.store.findItem(device.path('$linked/Alpha.srm')),
            isA<SyncItemOne>(),
          );
          expect(await link.target(), card);
        });
      }
    }

    for (final kind in ServerKind.values) {
      group('on ${kind.label}', () {
        late ScenarioServer server;

        setUp(() => server = ScenarioServer.of(kind)..addGame(_place));

        _LinkedDevice device() => _LinkedDevice(
          name: 'A',
          root: p.join(temp.path, 'retroarch'),
          transport: ScenarioTransport(server, device: 'A'),
          connection: kind.connection,
          places: ScenarioPlaces([_place]),
          game: _alpha,
          copies: kind == ServerKind.revisions
              ? NeoSyncKeptCopyWriter()
              : RommKeptCopyWriter(),
        );

        FakeSaveRow seed(List<int> bytes) => server.seed(
          _place,
          RemoteSaveKind.save,
          'Alpha.srm',
          bytes,
          device: 'B',
        );

        Future<SyncRemote?> remoteAt(_LinkedDevice a, String relative) async =>
            switch (await a.store.findItem(a.path(relative))) {
              SyncItemOne(:final item) => a.store.remoteOf(
                item.id,
                a.connection,
              ),
              _ => null,
            };

        /// A device whose saves folder is a link to the card, in sync.
        Future<(_LinkedDevice, FakeSaveRow)> synced() async {
          final a = device();
          await Link(a.path('saves')).create(card);
          final row = seed(_b('one'));
          final step = await a.launch();
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          await a.close();
          return (a, row);
        }

        for (final emptied in [false, true]) {
          test(
            'the card gone, ${emptied ? 'its mount point left empty' : 'its '
                      'link leading nowhere'}: the save is unknown and waits, and '
            'nothing is asked once it is back',
            () async {
              final (a, row) = await synced();
              final away = await Directory(card).rename('$card-away');
              if (emptied) await Directory(card).create();

              var step = await a.launch();
              expect(step.caseOf(_srm), SyncCase.undetermined);
              expect(step.plan[_srm]!.goneRecords, isEmpty);
              expect(step.bellOf(_srm), isFalse);
              expect(
                (await remoteAt(a, 'saves/Alpha.srm'))!.state,
                SyncRecordState.conflictWaiting.stored,
              );
              expect(
                await Directory(card).exists() &&
                    !await Directory(card).list().isEmpty,
                isFalse,
                reason: 'nothing is written where the card was',
              );

              if (emptied) await Directory(card).delete();
              await away.rename(card);
              step = await a.launch();
              expect(step.plan.asks, isFalse);
              expect(step.caseOf(_srm), SyncCase.inSync);
              expect(
                (await remoteAt(a, 'saves/Alpha.srm'))!.state,
                SyncRecordState.synced.stored,
              );
              expect(row.bytes, _b('one'));
              expect(await a.keptCopies(), isEmpty);
            },
          );
        }

        test('an older save in the folder an unmounted card leaves is never '
            'uploaded, and is asked about', () async {
          final (a, row) = await synced();
          await Directory(card).rename('$card-away');
          await Directory(card).create();
          final under = File(p.join(card, 'Alpha.srm'));
          await under.writeAsBytes(_b('long ago'));
          await under.setLastModified(
            DateTime.now().subtract(const Duration(days: 40, minutes: 7)),
          );
          for (final pass in [a.close, a.sweep]) {
            expect((await pass()).outcomeOf(_srm), SaveRunOutcome.waiting);
            expect(row.bytes, _b('one'));
          }
          expect((await a.launch()).plan.asks, isTrue);
          expect(await under.readAsBytes(), _b('long ago'));
        });

        test('a save restored from Save history goes up as a change made '
            'here, however old its copy', () async {
          final (a, row) = await synced();
          final save = a.path('saves/Alpha.srm');
          final copy = File(kept.rommLocalSlotPath(save));
          await copy.writeAsBytes(_b('an older one'));
          await copy.setLastModified(DateTime(2020));
          await kept.restoreKeptCopy(copy.path);
          final step = await a.close();
          expect(step.caseOf(_srm), SyncCase.changedHere);
          expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
          expect(row.bytes, _b('an older one'));
        });

        test(
          'a new save still downloads into an empty linked folder',
          () async {
            final a = device();
            await Link(a.path('saves')).create(card);
            seed(_b('one'));
            final step = await a.launch();
            expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
          },
        );

        test('a dead link beside it stops no save', () async {
          final a = device();
          await Directory(a.path('saves')).create(recursive: true);
          await Link(a.path('saves/Old.srm')).create(p.join(temp.path, 'none'));
          seed(_b('one'));
          final step = await a.launch();
          expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
        });

        test('the card emptied between the plan and the run: nothing is '
            'written where it was', () async {
          final (a, row) = await synced();
          // Other saves on the card, so this one alone is gone.
          await File(p.join(card, 'Beta.srm')).writeAsBytes(_b('beta'));
          await a.remove('saves/Alpha.srm');
          final target = a.target;
          final plan = await a.planner.plan(target, SyncMoment.launch);
          expect(plan[_srm]!.decision!.action, SyncAction.download);
          await Directory(card).rename('$card-away');
          await Directory(card).create();
          final result = await a.runner.run(
            plan,
            SyncMoment.launch,
            target: target,
          );
          expect(result[_srm]!.outcome, SaveRunOutcome.left);
          expect(await Directory(card).list().isEmpty, isTrue);
          expect(row.bytes, _b('one'));
        });

        test(
          'recorded under a link, the core\'s folder switched while it '
          'leads nowhere: the card\'s unsynced progress is not lost',
          () async {
            final a = device();
            a.layout.savesIn = 'FCEUmm';
            await Directory(a.path('saves')).create(recursive: true);
            await Link(a.path('saves/FCEUmm')).create(card);
            final row = seed(_b('one'));
            await a.launch();
            // Played with the server out of reach, then the card goes.
            final onCard = File(p.join(card, 'Alpha.srm'));
            await onCard.writeAsBytes(_b('progress'));
            final away = await Directory(card).rename('$card-away');
            a.layout.savesIn = '';

            var step = await a.launch();
            expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
            expect(await a.bytesAt('saves/Alpha.srm'), _b('one'));
            // Its record stays with it, and says nothing new.
            expect(
              (await remoteAt(a, 'saves/FCEUmm/Alpha.srm'))!.state,
              SyncRecordState.synced.stored,
            );
            await a.close();

            await away.rename(card);
            await a.launch();
            await a.close();
            expect(await onCard.readAsBytes(), _b('progress'));
            expect(row.bytes, _b('one'));

            // Read again, it is a change made here.
            a.layout.savesIn = 'FCEUmm';
            await a.launch();
            step = await a.close();
            expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
            expect(row.bytes, _b('progress'));
          },
        );

        for (final reads in [true, false]) {
          test(
            'a link added to its folder, ${reads ? 'whose path the '
                      'emulator reads: its record is carried over' : 'which '
                      'nothing says is read: it keeps its path'}, and it stays '
            'in sync',
            () async {
              final a = device();
              a.layout.savesIn = reads ? 'z' : null;
              await a.writeFile('saves/z/Alpha.srm', _b('one'));
              final row = seed(_b('one'));
              await a.launch();
              await a.close();
              final before = (await remoteAt(a, 'saves/z/Alpha.srm'))!;

              // The folder is now `m`, and `z` a link to it.
              await Directory(a.path('saves/z')).rename(a.path('saves/m'));
              await Link(a.path('saves/z')).create(a.path('saves/m'));
              await Link(a.path('saves/a')).create(a.path('saves/m'));
              var step = await a.launch();
              expect(step.caseOf(_srm), SyncCase.inSync);
              expect(step.plan[_srm]!.localPath, a.path('saves/z/Alpha.srm'));
              expect(a.store.moves, 0);

              if (reads) {
                a.layout.savesIn = 'a';
                step = await a.launch();
                expect(step.caseOf(_srm), SyncCase.inSync);
                expect(step.plan[_srm]!.moveItem, isTrue);
                expect(step.plan[_srm]!.localPath, a.path('saves/a/Alpha.srm'));
                expect((await remoteAt(a, 'saves/a/Alpha.srm'))!.id, before.id);
                // The link goes: the save is found by its own folder.
                await Link(a.path('saves/a')).delete();
                a.layout.savesIn = 'm';
                step = await a.launch();
                expect(step.caseOf(_srm), SyncCase.inSync);
                expect((await remoteAt(a, 'saves/m/Alpha.srm'))!.id, before.id);
              }

              await a.writeFile('saves/m/Alpha.srm', _b('two'));
              step = await a.close();
              expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
              expect(row.bytes, _b('two'));
              expect(server.rows, hasLength(1));
            },
          );
        }

        test('a record the old provider code made, at the file\'s other '
            'path, is carried over', () async {
          final a = device();
          await a.writeFile('saves/m/Alpha.srm', _b('one'));
          await Link(a.path('saves/z')).create(a.path('saves/m'));
          final row = seed(_b('one'));
          final item = (await a.store.createItem(
            a.path('saves/z/Alpha.srm'),
          ) as SyncItemOne).item;
          await a.store.saveRemote(
            a.connection,
            SyncRemote(
              itemId: item.id,
              provider: a.connection.provider,
              scope: a.connection.scopeKey,
              serverId: row.id,
              baseHash: FakeSaveServer.hashOf(_b('one')),
              baseRevision: row.revision,
              serverTime: row.serverTime.millisecondsSinceEpoch,
            ),
          );
          a.layout.savesIn = 'm';
          final step = await a.launch();
          expect(step.caseOf(_srm), SyncCase.inSync);
          expect(step.plan[_srm]!.item!.id, item.id);
          expect(await a.store.identityOf(item.id), _srm);
        });
      });
    }
  }, skip: Platform.isWindows ? 'links need rights on Windows' : false);

  group('A standalone emulator\'s folder pass', () {
    late FolderRig rig;
    late String root;

    setUp(() async {
      rig = FolderRig();
      root = p.join(temp.path, 'Dolphin', 'GC');
      await Directory(root).create(recursive: true);
    });

    tearDown(() => rig.dispose());

    FolderPassTarget target() => FolderPassTarget(
      system: folderSystem,
      emulator: folderEmulator,
      root: root,
      place: folderPlace,
      legacyPlace: legacyFolderPlace,
      library: [folderGame],
    );

    final files = IoLocalFileFacts(wait: (_) async {});

    Future<GamePassPlan> plan() => GamePassPlanner(
      transport: rig.transport,
      store: rig.store,
      files: files,
      connection: rig.connection,
    ).planFolder(target(), emulatorMayBeOpen: () => false);

    Future<GamePassResult> run(GamePassPlan plan) => GamePassRunner(
      transport: rig.transport,
      store: rig.store,
      files: files,
      connection: rig.connection,
      copies: NeoSyncKeptCopyWriter(),
      disk: const IoSaveDisk(),
    ).runFolder(plan, target: target(), emulatorMayBeOpen: () => false);

    test('refuses facts, or a disk, that follow links to folders', () async {
      final following = IoLocalFileFacts(followFolderLinks: true);
      await expectLater(
        GamePassPlanner(
          transport: rig.transport,
          store: rig.store,
          files: following,
          connection: rig.connection,
        ).planFolder(target(), emulatorMayBeOpen: () => false),
        throwsStateError,
      );
      final planned = await plan();
      for (final (facts, disk) in [
        (following, const IoSaveDisk()),
        (files, const IoSaveDisk(followFolderLinks: true)),
      ]) {
        await expectLater(
          GamePassRunner(
            transport: rig.transport,
            store: rig.store,
            files: facts,
            connection: rig.connection,
            copies: NeoSyncKeptCopyWriter(),
            disk: disk,
          ).runFolder(
            planned,
            target: target(),
            emulatorMayBeOpen: () => false,
          ),
          throwsStateError,
        );
      }
    });

    test('uploads nothing a link in it leads to, and downloads nothing '
        'new', () async {
      await File(p.join(card, 'private.txt')).writeAsBytes(_b('not a save'));
      await Link(p.join(root, 'card')).create(card);
      rig.row('card/GZLE.gci', _b('theirs'));

      await run(await plan());
      expect(rig.transport.wroteAnything, isFalse);
      expect(await Directory(card).list().length, 1);
    });

    test('a link put there after its plan takes no new file out of the '
        'folder', () async {
      rig.row('card/GZLE.gci', _b('theirs'));
      final planned = await plan();
      expect(planned.saves.single.decision!.action, SyncAction.download);
      await Link(p.join(root, 'card')).create(card);

      final result = await run(planned);
      expect(result.saves.single.outcome, isNot(SaveRunOutcome.downloaded));
      expect(await Directory(card).list().isEmpty, isTrue);
    });
  }, skip: Platform.isWindows ? 'links need rights on Windows' : false);
}
