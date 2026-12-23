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
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:neostation/utils/kept_save_copy.dart' as kept;
import 'package:path/path.dart' as p;

import 'support/engine_pass_fakes.dart';
import 'support/fake_save_transport.dart';
import 'support/folder_pass_fakes.dart';

// The pass of a standalone emulator's save folder through the save sync
// engine, planned and run on the fake transport, the in-memory record and
// simulated files. Nothing in lib/ calls it yet.

List<int> _b(String text) => utf8.encode(text);
String _md5(List<int> bytes) => FakeSaveServer.hashOf(bytes);

FolderRig _rig() {
  final rig = FolderRig();
  addTearDown(rig.dispose);
  return rig;
}

void main() {
  group('each case of the table at the folder pass:', () {
    test('1, in sync: nothing moves', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      rig.local('GZLE.gci', _b('one'));
      await rig.synced('GZLE.gci', row, _b('one'));

      final save = (await rig.pass()).saves.single;
      expect(save.decision!.syncCase, SyncCase.inSync);
      expect(save.outcome, SaveRunOutcome.nothing);
      expect(rig.transport.wroteAnything, isFalse);
      expect(rig.transport.fetches, 0);
    });

    test('1, in sync by a record the old provider code made: its item is '
        'given the folder file\'s identity, once', () async {
      final rig = _rig();
      final row = rig.row('card/GZLE.gci', _b('one'));
      rig.local('card/GZLE.gci', _b('one'));
      final id = await rig.synced('card/GZLE.gci', row, _b('one'));
      await rig.store.setIdentity(id, null);
      expect(await rig.store.itemsOfFolder(folderEmulator), isEmpty);

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.nothing);
      expect(await rig.store.identityOf(id), folderFile('card/GZLE.gci'));
      expect(await rig.store.itemsOfFolder(folderEmulator), hasLength(1));
      expect((await rig.pass()).wroteAnything, isFalse);
    });

    test('2, changed here: the settled file goes up', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      rig.local('GZLE.gci', _b('two'));
      await rig.synced('GZLE.gci', row, _b('one'));

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.uploaded);
      expect(row.bytes, _b('two'));
      expect((await rig.remoteAt('GZLE.gci'))!.baseHash, _md5(_b('two')));
    });

    test('3, changed on the server: it comes down, this device\'s copy kept '
        'first', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      rig.local('GZLE.gci', _b('one'));
      await rig.synced('GZLE.gci', row, _b('one'));
      rig.server.write(row, _b('two'));

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(await rig.bytesAt('GZLE.gci'), _b('two'));
      expect(rig.copies.calls, containsAllInOrder(['stage', 'commit']));
      expect(rig.copies.copies[save.keptCopy], _b('one'));
      expect(save.launchDownload, isNull);
      expect(save.launchSynced, isFalse);
    });

    test('4, changed on both: left alone, waiting, and the bell rings '
        'once', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      rig.local('GZLE.gci', _b('two'));
      await rig.synced('GZLE.gci', row, _b('one'));
      rig.server.write(row, _b('three'));

      final first = (await rig.pass()).saves.single;
      expect(first.decision!.syncCase, SyncCase.changedOnBoth);
      expect(first.outcome, SaveRunOutcome.waiting);
      expect(first.bell, isTrue);
      expect(
        (await rig.remoteAt('GZLE.gci'))!.state,
        SyncRecordState.conflictWaiting.stored,
      );

      final again = (await rig.pass()).saves.single;
      expect(again.outcome, SaveRunOutcome.waiting);
      expect(again.bell, isFalse);
      expect(await rig.bytesAt('GZLE.gci'), _b('two'));
      expect(row.bytes, _b('three'));
      expect(rig.transport.updates, 0);
    });

    test('5, new here: created at the folder\'s own place, under its path in '
        'the folder, with a game name', () async {
      final rig = _rig();
      rig
        ..local('card/GZLE.gci', _b('mine'))
        ..local('.gci', _b('dot'));

      final result = await rig.pass();
      expect(
        result.saves.map((s) => s.outcome),
        everyElement(SaveRunOutcome.uploadedAsNew),
      );
      expect(rig.transport.created, [
        (folderPlace, 'card/GZLE.gci', 'GZLE.gci'),
        (folderPlace, '.gci', '.gci'),
      ]);
      expect(rig.transport.metadata.map((m) => m?.gameName), [
        'GZLE',
        'Shared Save',
      ]);
    });

    test('6, new on the server: it comes down into its subfolder, made for '
        'it', () async {
      final rig = _rig();
      rig.row('card/slot1/GZLE.gci', _b('theirs'));

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(await rig.bytesAt('card/slot1/GZLE.gci'), _b('theirs'));
      expect(rig.disk.calls, contains('folder'));
    });

    test('7, first meeting with the same content: recorded, nothing '
        'moves', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('same'));
      rig.local('GZLE.gci', _b('same'));

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.adopted);
      expect((await rig.remoteAt('GZLE.gci'))!.serverId, row.id);
      expect(rig.transport.wroteAnything, isFalse);
    });

    test('8a, first meeting with other content: the server\'s comes down, '
        'this device\'s kept and never tidied, and the bell rings', () async {
      final rig = _rig();
      rig
        ..row('GZLE.gci', _b('theirs'))
        ..local('GZLE.gci', _b('mine'));

      final save = (await rig.pass()).saves.single;
      expect(save.decision!.syncCase, SyncCase.firstMeetingDiffers);
      expect(save.decision!.kept, KeptCopy.localNeverTidied);
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(save.bell, isTrue);
      expect(await rig.bytesAt('GZLE.gci'), _b('theirs'));
      expect(rig.copies.calls, contains('firstSync'));
      expect(rig.copies.calls, isNot(contains('stage')));
      expect(rig.copies.copies[save.keptCopy], _b('mine'));
    });

    test('8b, first meeting after a switch of account: left alone, waiting, '
        'and the bell rings', () async {
      final rig = _rig();
      rig
        ..row('GZLE.gci', _b('theirs'))
        ..local('GZLE.gci', _b('mine'));
      final item = await rig.itemAt(
        rig.path('GZLE.gci'),
        folderFile('GZLE.gci'),
      );
      await rig.store.addRawRemote(
        SyncRemote(
          itemId: item,
          provider: SyncRemote.neoSync,
          scope: SyncScope.neoSync('user-0').key,
          baseHash: _md5(_b('mine')),
          syncedFileTime: 1,
          syncedFileSize: 4,
          syncedCloudTime: 1,
        ),
      );

      final save = (await rig.pass()).saves.single;
      expect(save.decision!.syncCase, SyncCase.firstMeetingAfterSwitch);
      expect(save.outcome, SaveRunOutcome.waiting);
      expect(save.bell, isTrue);
      expect(await rig.bytesAt('GZLE.gci'), _b('mine'));
    });

    test('9, deleted on the server: kept here, and recorded as such', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      rig.local('GZLE.gci', _b('one'));
      await rig.synced('GZLE.gci', row, _b('one'));
      rig.server.rows.remove(row);

      final save = (await rig.pass()).saves.single;
      expect(save.decision!.syncCase, SyncCase.deletedOnServer);
      expect(save.outcome, SaveRunOutcome.recorded);
      expect(
        (await rig.remoteAt('GZLE.gci'))!.state,
        SyncRecordState.deletedOnServer.stored,
      );
      expect(rig.transport.creates, 0);
      expect(await rig.bytesAt('GZLE.gci'), _b('one'));
    });

    test('9, deleted on the server and changed here since: it goes up as a '
        'new file', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      rig.local('GZLE.gci', _b('two'));
      await rig.synced('GZLE.gci', row, _b('one'));
      rig.server.rows.remove(row);

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.uploadedAsNew);
      expect(rig.transport.creates, 1);
    });

    test('10, deleted here: the server\'s comes down again, where the '
        'record says, as this device spelt it', () async {
      final rig = _rig();
      final row = rig.row('card/gzle.gci', _b('one'));
      await rig.synced('Card/GZLE.gci', row, _b('one'));
      // Another file keeps the folder from reading empty.
      rig.local('Other.gci', _b('other'));

      final save = (await rig.pass())[folderFile('card/gzle.gci')]!;
      expect(save.decision!.syncCase, SyncCase.deletedHere);
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(await rig.bytesAt('Card/GZLE.gci'), _b('one'));
      expect(
        await rig.files.presence(rig.path('card/gzle.gci')),
        isA<FileAbsent>(),
      );
    });

    test('11, gone on both: the record found through the folder\'s records '
        'is dropped', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      await rig.synced('GZLE.gci', row, _b('one'));
      rig.server.rows.remove(row);
      rig.local('Other.gci', _b('other'));

      final reading = ReadOnlyStore(rig.store);
      final plan = await GamePassPlanner(
        transport: rig.transport,
        store: reading,
        files: rig.files,
        connection: rig.connection,
      ).planFolder(rig.target, emulatorMayBeOpen: () => false);
      expect(reading.reads, contains('itemsOfFolder'));
      expect(reading.reads, isNot(contains('itemsOfGame')));
      expect(
        plan[folderFile('GZLE.gci')]!.decision!.syncCase,
        SyncCase.goneOnBoth,
      );

      final save = (await rig.run(plan))[folderFile('GZLE.gci')]!;
      expect(save.outcome, SaveRunOutcome.dropped);
      expect(
        (await rig.store.itemsOfFolder(folderEmulator)).keys,
        isNot(contains(folderFile('GZLE.gci'))),
      );
    });

    test('12, a launch download the emulator ignored: the record is reset '
        'and the server\'s copy comes down again', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('mine'));
      rig.local('GZLE.gci', _b('mine'));
      await rig.synced('GZLE.gci', row, _b('mine'));
      rig.server.write(row, _b('theirs'));
      rig.launchDownloads = (path) => path == rig.path('GZLE.gci')
          ? LaunchDownloadFacts(
              beforeHash: _md5(_b('mine')),
              downloadedHash: _md5(_b('theirs')),
            )
          : null;

      final save = (await rig.pass()).saves.single;
      expect(save.decision!.action, SyncAction.resetThenDownload);
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(save.bell, isTrue);
      expect(await rig.bytesAt('GZLE.gci'), _b('theirs'));
      // Only a launch gives a launch download's facts.
      expect(save.launchDownload, isNull);
    });
  });

  group('the emulator:', () {
    test('open before the plan: the whole folder is skipped, nothing listed, '
        'read or fetched', () async {
      final rig = _rig();
      rig
        ..row('GZLE.gci', _b('theirs'))
        ..local('Mine.gci', _b('mine'))
        ..open = true;

      final plan = await rig.plan();
      expect(plan.failure, GamePassFailure.emulatorMayBeOpen);
      expect(rig.transport.calls, isEmpty);
      expect(rig.files.hashed, isEmpty);

      rig.open = false;
      final result = await rig.run(plan);
      expect(result.refusal, GamePassRefusal.planFailed);
      expect(rig.transport.calls, isEmpty);
    });

    test('open by the time the run starts: nothing is written', () async {
      final rig = _rig();
      rig
        ..row('GZLE.gci', _b('theirs'))
        ..local('Mine.gci', _b('mine'));
      final plan = await rig.plan();
      final before = await rig.files.snapshot();

      rig.open = true;
      final result = await rig.run(plan);
      expect(result.refusal, GamePassRefusal.emulatorMayBeOpen);
      expect(result.wroteAnything, isFalse);
      expect(await rig.files.snapshot(), before);
      expect(rig.transport.wroteAnything, isFalse);
      expect(await rig.store.itemsOfFolder(folderEmulator), isEmpty);
    });

    test('opened during a download: it stops there, and nothing more is '
        'written', () async {
      final rig = _rig();
      rig
        ..row('A.gci', _b('a'))
        ..row('B.gci', _b('b'));
      final plan = await rig.plan();
      rig.transport.beforeFetch = (_) => rig.open = true;

      final result = await rig.run(plan);
      expect(result.stoppedEarly, isTrue);
      expect(result.wroteAnything, isFalse);
      expect(
        result.saves.map((s) => s.outcome),
        everyElement(SaveRunOutcome.didNotSync),
      );
      expect(
        result.saves.map((s) => s.notes.last),
        everyElement(SaveRunNote.emulatorMayBeOpen),
      );
      expect(rig.transport.fetches, 1);
      expect(await rig.bytesAt('A.gci'), isNull);
      expect(await rig.bytesAt('B.gci'), isNull);
      expect(await rig.disk.anySideFile(), isFalse);
      expect(await rig.store.itemsOfFolder(folderEmulator), isEmpty);
    });

    test('opened while a file settles: it isn\'t uploaded, nor anything '
        'after it', () async {
      final rig = _rig();
      rig
        ..local('A.gci', _b('a'))
        ..local('B.gci', _b('b'));
      final plan = await rig.plan();
      rig.files.duringNextSettle = () async => rig.open = true;

      final result = await rig.run(plan);
      expect(rig.transport.creates, 0);
      expect(result.stoppedEarly, isTrue);
      expect(result.saves.map((s) => s.notes.last), [
        SaveRunNote.emulatorMayBeOpen,
        SaveRunNote.emulatorMayBeOpen,
      ]);
    });
  });

  test('opened while a file is still being written: not even its state is '
      'written', () async {
    final rig = _rig();
    final row = rig.row('A.gci', _b('one'));
    rig.local('A.gci', _b('two'));
    await rig.synced('A.gci', row, _b('one'));
    final plan = await rig.plan();
    rig.files.duringNextSettle = () async {
      rig.local('A.gci', _b('three'));
      rig.open = true;
    };

    final save = (await rig.run(plan)).saves.single;
    expect(save.notes, [SaveRunNote.emulatorMayBeOpen]);
    expect((await rig.remoteAt('A.gci'))!.state, isNull);
  });

  test('opened between two saves that write only the record: the second is '
      'left as it is', () async {
    final rig = _rig();
    for (final name in ['A.gci', 'B.gci']) {
      rig
        ..row(name, _b(name))
        ..local(name, _b(name));
    }
    final plan = await rig.plan();
    // Asked once before the run, once before each save.
    rig
      ..asked = 0
      ..openAtAsk = 3;

    final result = await rig.run(plan);
    expect(result[folderFile('A.gci')]!.outcome, SaveRunOutcome.adopted);
    final b = result[folderFile('B.gci')]!;
    expect(b.outcome, SaveRunOutcome.didNotSync);
    expect(b.notes, [SaveRunNote.emulatorMayBeOpen]);
    expect(await rig.remoteAt('B.gci'), isNull);
  });

  test('a game\'s plan is never run as a folder\'s', () async {
    final rig = _rig();
    final gamePlan = await rig.planner.plan(
      GamePassTarget(
        system: folderSystem,
        game: folderGame.key,
        library: [folderGame],
        places: rig.target.places,
        layout: rig.target.layout,
      ),
      SyncMoment.returnOrClose,
    );
    expect((await rig.run(gamePlan)).refusal, GamePassRefusal.otherMoment);
  });

  group('the folder:', () {
    test('missing, with its parent there: skipped, nothing downloaded, the '
        'records untouched', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      await rig.synced('GZLE.gci', row, _b('one'));
      rig.files
        ..removeFolder(folderRoot)
        ..makeFolder('/home/deck/Dolphin');
      final remote = await rig.remoteAt('GZLE.gci');

      final plan = await rig.plan();
      expect(plan.failure, GamePassFailure.folderMissing);
      expect(rig.transport.calls, isEmpty);

      final result = await rig.run(plan);
      expect(result.refusal, GamePassRefusal.planFailed);
      expect(await rig.files.presence(folderRoot), isA<FileAbsent>());
      expect(await rig.remoteAt('GZLE.gci'), isNotNull);
      expect((await rig.remoteAt('GZLE.gci'))!.serverId, remote!.serverId);
    });

    test('gone while it was scanned: skipped, never read as there and '
        'empty', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      await rig.synced('GZLE.gci', row, _b('one'));
      rig.files.beforeNextScan = () => rig.files
        ..removeFolder(folderRoot)
        ..makeFolder('/home/deck/Dolphin');

      final plan = await rig.plan();
      expect(plan.failure, GamePassFailure.folderMissing);
      expect(rig.transport.calls, isEmpty);
    });

    test('that can\'t be told (a folder above it can\'t be read): '
        'skipped', () async {
      final rig = _rig();
      rig.row('GZLE.gci', _b('one'));
      rig.files.makeUnreadable('/home/deck/Dolphin');

      final plan = await rig.plan();
      expect(plan.failure, GamePassFailure.folderUnknown);
      expect(rig.transport.calls, isEmpty);
    });

    test('a file where the folder should be: skipped', () async {
      final rig = _rig();
      rig.row('GZLE.gci', _b('one'));
      rig.files
        ..removeFolder(folderRoot)
        ..write(folderRoot, _b('not a folder'));

      expect((await rig.plan()).failure, GamePassFailure.folderMissing);
    });

    test('a link to a folder in it: the scan is incomplete, so nothing '
        'downloads where a file may be', () async {
      final rig = _rig();
      rig.files.makeFolder('/home/deck/elsewhere');
      rig.files.write('/home/deck/elsewhere/x', _b('x'));
      rig.files.link(rig.path('Linked'), '/home/deck/elsewhere');
      rig
        ..local('A.gci', _b('mine'))
        ..row('B.gci', _b('theirs'));

      final plan = await rig.plan();
      final save = plan[folderFile('B.gci')]!;
      expect(save.notes, contains(SaveNote.localScanIncomplete));
      await rig.run(plan);
      expect(await rig.bytesAt('B.gci'), isNull);
    });

    test('its records only: a record of the same emulator under another '
        'folder is left as it is', () async {
      final rig = _rig();
      // A sibling folder whose name starts as the folder's does.
      const elsewhere = '/home/deck/Dolphin/GC2/Gone.gci';
      final item = await rig.itemAt(elsewhere, folderFile('Gone.gci'));
      await rig.store.saveRemote(
        rig.connection,
        SyncRemote(
          itemId: item,
          provider: rig.connection.provider,
          scope: rig.connection.scopeKey,
          serverId: '99',
          baseHash: _md5(_b('gone')),
          syncedFileTime: 1,
          syncedFileSize: 4,
          syncedCloudTime: 1,
        ),
      );
      // A file here, so the folder doesn't read empty.
      rig.local('Here.gci', _b('here'));

      final plan = await rig.plan();
      expect(plan[folderFile('Gone.gci')], isNull);
      await rig.run(plan);
      expect(await rig.store.remoteOf(item, rig.connection), isNotNull);
    });
  });

  group('rows and files the pass never writes:', () {
    for (final hint in [
      '../Escape.gci',
      '/abs/Abs.gci',
      'content://host/Uri.gci',
      'content:/Uri.gci',
      'C:/Drive.gci',
    ]) {
      test('a row whose path is $hint', () async {
        final rig = _rig();
        rig.row(hint, _b('theirs'));
        final before = await rig.files.snapshot();

        final result = await rig.pass();
        expect(
          result.saves.map((s) => s.outcome),
          isNot(contains(SaveRunOutcome.downloaded)),
        );
        expect(await rig.files.snapshot(), before);
        expect(rig.disk.calls, isNot(contains('side')));
      });
    }

    test('a row with a scheme in its path pairs, but has no place to go '
        'to', () async {
      final rig = _rig();
      rig.row('content:/Uri.gci', _b('theirs'));

      final save = (await rig.plan()).saves.single;
      expect(save.notes, contains(SaveNote.noDownloadPlace));
      expect(save.downloadPath, isNull);
    });

    test('a game\'s save in the folder is left to the game\'s pass', () async {
      final rig = _rig();
      rig
        ..row('Alpha.gci', _b('theirs'))
        ..local('Alpha.gci', _b('mine'));

      final plan = await rig.plan();
      expect(plan.saves, isEmpty);
      expect(plan.leftAlone, contains(LeftAloneReason.gameFile));
      await rig.run(plan);
      expect(await rig.bytesAt('Alpha.gci'), _b('mine'));
      expect(rig.transport.wroteAnything, isFalse);
    });

    test('two files here named alike but for their letter case are left '
        'alone', () async {
      final rig = _rig();
      rig
        ..row('GZLE.gci', _b('theirs'))
        ..local('GZLE.gci', _b('one'))
        ..local('gzle.gci', _b('two'));

      final plan = await rig.plan();
      expect(plan.saves.single.notes, contains(SaveNote.severalLocalFiles));
      await rig.run(plan);
      expect(await rig.bytesAt('GZLE.gci'), _b('one'));
      expect(await rig.bytesAt('gzle.gci'), _b('two'));
      expect(rig.transport.wroteAnything, isFalse);
    });
  });

  group('legacy rows and spellings:', () {
    test('a legacy row with no file here never comes down, and costs the '
        'folder nothing', () async {
      final rig = _rig();
      rig
        ..row(
          'card/GZLE.gci',
          _b('theirs'),
          legacy: true,
          hint: 'v2/custom/dolphin/card/GZLE.gci',
        )
        ..local('New.gci', _b('new'));

      final plan = await rig.plan();
      expect(plan.leftAlone, contains(LeftAloneReason.legacyOnly));
      final result = await rig.run(plan);
      expect(await rig.bytesAt('card/GZLE.gci'), isNull);
      expect(
        result[folderFile('New.gci')]!.outcome,
        SaveRunOutcome.uploadedAsNew,
      );
    });

    test('a legacy row under its v2/custom/<emulator>/ prefix comes down over '
        'the file here it pairs with', () async {
      final rig = _rig();
      rig
        ..row(
          'card/GZLE.gci',
          _b('one'),
          legacy: true,
          hint: 'v2/custom/dolphin/card/GZLE.gci',
        )
        ..local('card/GZLE.gci', _b('mine'));

      final save = (await rig.pass()).saves.single;
      expect(save.decision!.syncCase, SyncCase.firstMeetingDiffers);
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(await rig.bytesAt('card/GZLE.gci'), _b('one'));
      expect(await rig.files.presence(rig.path('v2')), isA<FileAbsent>());
    });

    test('a legacy row whose prefix names another emulator is left alone: the '
        'file here is new to this folder\'s place', () async {
      final rig = _rig();
      final legacy = rig.row(
        'GZLE.gci',
        _b('theirs'),
        legacy: true,
        hint: 'v2/custom/pcsx2/GZLE.gci',
      );
      rig.local('GZLE.gci', _b('mine'));

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.uploadedAsNew);
      expect(await rig.bytesAt('GZLE.gci'), _b('mine'));
      expect(legacy.bytes, _b('theirs'));
    });

    test('a legacy row holding this device\'s bytes is recorded', () async {
      final rig = _rig();
      final row = rig.row('Old.gci', _b('same'), legacy: true);
      rig.local('Old.gci', _b('same'));

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.adopted);
      expect((await rig.remoteAt('Old.gci'))!.serverId, row.id);
    });

    test('a row spelt in another letter case comes down over the file as it '
        'is spelt here', () async {
      final rig = _rig();
      final row = rig.row('card/gzle.GCI', _b('one'));
      rig.local('Card/GZLE.gci', _b('one'));
      await rig.synced('Card/GZLE.gci', row, _b('one'));
      rig.server.write(row, _b('two'));

      final save = (await rig.pass()).saves.single;
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(await rig.bytesAt('Card/GZLE.gci'), _b('two'));
      expect(
        await rig.files.presence(rig.path('card/gzle.GCI')),
        isA<FileAbsent>(),
      );
    });
  });

  group('the caps:', () {
    test('the 33rd download of a folder\'s run doesn\'t sync', () async {
      final rig = _rig();
      for (var i = 0; i < 33; i++) {
        rig.row('F$i.gci', _b('file $i'));
      }

      final result = await rig.pass();
      final downloaded = result.saves.where(
        (s) => s.outcome == SaveRunOutcome.downloaded,
      );
      expect(downloaded, hasLength(32));
      final capped = result.saves.singleWhere(
        (s) => s.outcome != SaveRunOutcome.downloaded,
      );
      expect(capped.outcome, SaveRunOutcome.didNotSync);
      expect(capped.notes, [SaveRunNote.capped]);
    });

    test('a folder\'s plan fetches no more rows than it may', () async {
      final rig = _rig()..maxFolderFetches = 2;
      for (final name in ['A.gci', 'B.gci', 'C.gci']) {
        rig.row(name, _b(name));
        rig.local(name, _b(name));
        rig.server.hashless.add(name);
      }

      final plan = await rig.plan();
      expect(rig.transport.fetches, 2);
      expect(plan.saves.map((s) => s.decision?.syncCase), [
        SyncCase.firstMeetingSame,
        SyncCase.firstMeetingSame,
        null,
      ]);
      expect(plan.saves.last.notes, [SaveNote.fetchCapped]);
    });
  });

  group('fetches, refusals and the wait:', () {
    test('a first meeting whose hash can\'t be compared is fetched, and the '
        'fetched copy comes down (8a)', () async {
      final rig = _rig();
      rig
        ..row('GZLE.gci', _b('theirs'))
        ..local('GZLE.gci', _b('mine'));
      rig.server.hashless.add('GZLE.gci');

      final plan = await rig.plan();
      expect(plan.saves.single.fetched, isNotNull);
      final save = (await rig.run(plan)).saves.single;
      expect(save.outcome, SaveRunOutcome.downloaded);
      expect(rig.transport.fetches, 1);
      expect(rig.copies.calls, contains('firstSync'));
      expect(await rig.bytesAt('GZLE.gci'), _b('theirs'));
    });

    test('an upload refused as stale is decided again, once: changed on both '
        'now, it waits', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      rig.local('GZLE.gci', _b('two'));
      await rig.synced('GZLE.gci', row, _b('one'));
      final plan = await rig.plan();
      rig.transport.beforeWrite = () => rig.server.write(row, _b('three'));

      final save = (await rig.run(plan)).saves.single;
      expect(save.decision!.syncCase, SyncCase.changedOnBoth);
      expect(save.outcome, SaveRunOutcome.waiting);
      expect(row.bytes, _b('three'));
      expect(await rig.bytesAt('GZLE.gci'), _b('two'));
    });

    test('the wait run out before the plan: nothing is planned', () async {
      final rig = _rig();
      rig.row('GZLE.gci', _b('one'));

      final plan = await rig.plan(deadline: SwitchedDeadline()..expired = true);
      expect(plan.failure, GamePassFailure.deadlinePassed);
      expect(rig.transport.calls, isEmpty);
    });

    test('the wait run out before the run: nothing comes down, a record '
        'is still written', () async {
      final rig = _rig();
      rig
        ..row('A.gci', _b('same'))
        ..local('A.gci', _b('same'))
        ..row('B.gci', _b('theirs'));
      final plan = await rig.plan();

      final result = await rig.run(
        plan,
        deadline: SwitchedDeadline()..expired = true,
      );
      expect(result[folderFile('A.gci')]!.outcome, SaveRunOutcome.adopted);
      final b = result[folderFile('B.gci')]!;
      expect(b.outcome, SaveRunOutcome.didNotSync);
      expect(b.notes, [SaveRunNote.deadline]);
      expect(await rig.bytesAt('B.gci'), isNull);
    });
  });

  group('bounds and refusals added after review:', () {
    test('a link where the folder should be: skipped as a link', () async {
      final rig = _rig();
      rig.row('GZLE.gci', _b('one'));
      rig.files
        ..removeFolder(folderRoot)
        ..makeFolder('/home/deck/elsewhere')
        ..link(folderRoot, '/home/deck/elsewhere');

      final plan = await rig.plan();
      expect(plan.failure, GamePassFailure.folderIsLink);
      expect(rig.transport.calls, isEmpty);
    });

    test('seen empty though the record knows files in it: skipped as '
        'unknown, nothing downloaded', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('one'));
      await rig.synced('GZLE.gci', row, _b('one'));

      final plan = await rig.plan();
      expect(plan.failure, GamePassFailure.folderUnknown);
      expect(rig.transport.calls, isEmpty);
      expect(await rig.bytesAt('GZLE.gci'), isNull);
      expect(await rig.remoteAt('GZLE.gci'), isNotNull);
    });

    test('a fetch that would hold more bytes than a folder\'s plan may is '
        'not made', () async {
      final rig = _rig()..maxFolderFetchBytes = 15;
      for (final name in ['A.gci', 'B.gci']) {
        rig
          ..row(name, _b('$name bytes'))
          ..local(name, _b('$name bytes'));
        rig.server.hashless.add(name);
      }

      final plan = await rig.plan();
      expect(rig.transport.fetches, 1);
      expect(
        plan[folderFile('A.gci')]!.decision!.syncCase,
        SyncCase.firstMeetingSame,
      );
      expect(plan[folderFile('B.gci')]!.notes, [SaveNote.fetchCapped]);
    });

    test(
      'fetched bytes past what a folder\'s plan may hold are let go',
      () async {
        final rig = _rig()..maxFolderFetchBytes = 15;
        final row = rig.row('A.gci', _b('A.gci bytes'));
        rig.local('A.gci', _b('A.gci bytes'));
        rig.server.hashless.add('A.gci');
        // Listed within the budget, but more by the time it is fetched.
        rig.transport.beforeFetch = (_) =>
            rig.server.write(row, _b('A.gci bytes and more'));

        final plan = await rig.plan();
        expect(rig.transport.fetches, 1);
        expect(plan.saves.single.fetched, isNull);
        expect(plan.saves.single.notes, [SaveNote.fetchCapped]);
      },
    );

    test('past the most files a folder\'s plan pairs, the rest are left '
        'alone, and the files paired sync as usual', () async {
      final rig = _rig()..maxFolderPairs = 2;
      for (final name in ['C.gci', 'A.gci']) {
        rig.local(name, _b(name));
      }
      rig.row('B.gci', _b('theirs'));

      final plan = await rig.plan();
      expect(plan.saves, hasLength(2));
      expect(plan.leftAlone, [LeftAloneReason.tooMany]);
      final result = await rig.run(plan);
      expect(
        result[folderFile('A.gci')]!.outcome,
        SaveRunOutcome.uploadedAsNew,
      );
      expect(result[folderFile('B.gci')]!.outcome, SaveRunOutcome.downloaded);
      expect(rig.transport.created.map((c) => c.$3), ['A.gci']);
    });

    test('a file here whose path is out of bounds is never uploaded', () async {
      final rig = _rig();
      final deep = '${List.filled(16, 'd').join('/')}/Deep.gci';
      rig
        ..local(deep, _b('deep'))
        ..local('card/Ctl\u0001.gci', _b('control'))
        ..local('Ok.gci', _b('ok'));

      final plan = await rig.plan();
      expect(
        plan.leftAlone.where((r) => r == LeftAloneReason.unsafeName),
        hasLength(2),
      );
      await rig.run(plan);
      expect(rig.transport.created.map((c) => c.$3), ['Ok.gci']);
    });

    test('after a record write fails, the rest stay stopped, whatever the '
        'emulator check says', () async {
      final rig = _rig();
      rig
        ..local('A.gci', _b('a'))
        ..local('B.gci', _b('b'));
      final plan = await rig.plan();
      rig.store.failRemoteWrites = 1;
      // Asked before the run, before A and before A's upload; the next
      // question would open it.
      rig
        ..asked = 0
        ..openAtAsk = 4;

      final result = await rig.run(plan);
      expect(result.stoppedEarly, isTrue);
      expect(result[folderFile('A.gci')]!.notes, [
        SaveRunNote.recordWriteFailed,
      ]);
      expect(result[folderFile('B.gci')]!.notes, [SaveRunNote.stopped]);
    });

    test('the wait run out while the files are read: the rest didn\'t '
        'sync', () async {
      final rig = _rig();
      final deadline = SwitchedDeadline();
      rig
        ..local('A.gci', _b('a'))
        ..local('B.gci', _b('b'));
      rig.files.onHash = (path) {
        if (path == rig.path('A.gci')) deadline.expired = true;
      };

      final plan = await rig.plan(deadline: deadline);
      expect(plan[folderFile('A.gci')]!.decision, isNotNull);
      expect(plan[folderFile('B.gci')]!.notes, [SaveNote.deadlinePassed]);
      expect(rig.files.hashed.keys, isNot(contains(rig.path('B.gci'))));
    });

    test('the wait run out before a file gone here is decided: its record is '
        'still marked so', () async {
      final rig = _rig();
      rig.local('A.gci', _b('one'));
      final row = rig.row('B.gci', _b('two'));
      await rig.synced('B.gci', row, _b('two'));
      final deadline = SwitchedDeadline();
      rig.files.onHash = (_) => deadline.expired = true;

      final plan = await rig.plan(deadline: deadline);
      expect(plan[folderFile('B.gci')]!.didNotSync, isTrue);
      final result = await rig.run(plan, deadline: deadline);

      expect(result[folderFile('B.gci')]!.notes, [
        SaveRunNote.notPlanned,
        SaveRunNote.goneHere,
      ]);
      expect(
        (await rig.remoteAt('B.gci'))!.state,
        SyncRecordState.goneHere.stored,
      );
      expect(await rig.bytesAt('B.gci'), isNull);
    });

    test('the emulator opened while the files are read: the folder is '
        'skipped', () async {
      final rig = _rig();
      rig
        ..local('A.gci', _b('a'))
        ..local('B.gci', _b('b'));
      rig.files.onHash = (_) => rig.open = true;

      expect((await rig.plan()).failure, GamePassFailure.emulatorMayBeOpen);
    });

    test('a plan made for another folder is refused whole', () async {
      final rig = _rig();
      rig.row('GZLE.gci', _b('theirs'));
      final plan = await rig.plan();
      final other = FolderPassTarget(
        system: folderSystem,
        emulator: folderEmulator,
        root: '/home/deck/Dolphin/Wii',
        place: folderPlace,
        library: [folderGame],
        context: p.posix,
      );

      final result = await rig.runner.runFolder(
        plan,
        target: other,
        emulatorMayBeOpen: () => false,
      );
      expect(result.refusal, GamePassRefusal.outsideFolder);
      expect(result.wroteAnything, isFalse);
      expect(await rig.bytesAt('GZLE.gci'), isNull);
    });

    test(
      'a file here bigger than one download may be isn\'t uploaded',
      () async {
        final rig = _rig()..maxDownloadBytes = 4;
        rig
          ..local('Big.gci', _b('too big'))
          ..local('Ok.gci', _b('ok'));

        final result = await rig.pass();
        final big = result[folderFile('Big.gci')]!;
        expect(big.outcome, SaveRunOutcome.didNotSync);
        expect(big.notes, [SaveRunNote.uploadTooLarge]);
        expect(
          result[folderFile('Ok.gci')]!.outcome,
          SaveRunOutcome.uploadedAsNew,
        );
        expect(rig.transport.created.map((c) => c.$3), ['Ok.gci']);
      },
    );

    test('opened just before a reset after an ignored launch download: not '
        'even the reset is written', () async {
      final rig = _rig();
      final row = rig.row('GZLE.gci', _b('mine'));
      rig.local('GZLE.gci', _b('mine'));
      await rig.synced('GZLE.gci', row, _b('mine'));
      rig.server.write(row, _b('theirs'));
      rig.launchDownloads = (path) => LaunchDownloadFacts(
        beforeHash: _md5(_b('mine')),
        downloadedHash: _md5(_b('theirs')),
      );
      final plan = await rig.plan();
      // Asked once before the run, once before the save, then at the reset.
      rig
        ..asked = 0
        ..openAtAsk = 3;

      final save = (await rig.run(plan)).saves.single;
      expect(save.notes, [SaveRunNote.emulatorMayBeOpen]);
      expect((await rig.remoteAt('GZLE.gci'))!.state, isNull);
      expect(await rig.bytesAt('GZLE.gci'), _b('mine'));
    });
  });

  group('on a real disk:', () {
    late Directory temp;
    late String root;
    late FolderRig rig;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('folder-pass-disk-');
      root = p.join(temp.path, 'Dolphin', 'GC');
      rig = FolderRig();
    });

    tearDown(() async {
      rig.dispose();
      await temp.delete(recursive: true);
    });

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

    test('a new file comes down into a nested subfolder made for it, and a '
        'first meeting keeps this device\'s copy beside its save', () async {
      final mine = File(p.join(root, 'card', 'GZLE.gci'));
      await mine.parent.create(recursive: true);
      await mine.writeAsBytes(_b('mine'));
      rig
        ..row('card/GZLE.gci', _b('theirs'))
        ..row('card/slot1/deep/GMSE.gci', _b('new'));

      final result = await run(await plan());
      final first = result[folderFile('card/GZLE.gci')]!;
      expect(first.outcome, SaveRunOutcome.downloaded);
      expect(await mine.readAsBytes(), _b('theirs'));
      expect(await File(first.keptCopy!).readAsBytes(), _b('mine'));
      expect(p.dirname(first.keptCopy!), p.dirname(mine.path));
      expect(
        result[folderFile('card/slot1/deep/GMSE.gci')]!.outcome,
        SaveRunOutcome.downloaded,
      );
      final nested = File(p.join(root, 'card', 'slot1', 'deep', 'GMSE.gci'));
      expect(await nested.readAsBytes(), _b('new'));
      expect(
        await File(kept.neoSyncPartialPath(nested.path)).exists(),
        isFalse,
      );
    });

    test('a folder that isn\'t there, with its parent there: skipped, and '
        'nothing made', () async {
      await Directory(p.dirname(root)).create(recursive: true);
      rig.row('GZLE.gci', _b('theirs'));

      final planned = await plan();
      expect(planned.failure, GamePassFailure.folderMissing);
      final result = await run(planned);
      expect(result.refusal, GamePassRefusal.planFailed);
      expect(await Directory(root).exists(), isFalse);
      expect(rig.transport.calls, isEmpty);
    });
  });

  test('the game pass still refuses the folder pass\'s moment', () async {
    final rig = _rig();
    final plan = await rig.plan();
    final result = await rig.runner.run(
      plan,
      SyncMoment.folderPass,
      target: GamePassTarget(
        system: folderSystem,
        game: folderGame.key,
        library: [folderGame],
        places: rig.target.places,
        layout: rig.target.layout,
      ),
    );
    expect(result.refusal, GamePassRefusal.otherMoment);
  });
}
