import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/engine/romm_save_transport.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/providers/romm_provider.dart';

import 'support/fake_romm_service.dart';

/// RomM's save transport: what it reads from RomM and how it writes, beyond
/// the contract every transport honours (`save_transport_contract_test.dart`).
void main() {
  late FakeRommService svc;
  late RommSaveTransport transport;
  late Directory tmp;
  const game = RommGameRef(7);
  var fileSeq = 0;

  setUp(() async {
    svc = FakeRommService()..addRom(7);
    transport = RommSaveTransport(svc);
    tmp = await Directory.systemTemp.createTemp('romm_save_transport');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<File> local(String fileName, List<int> bytes) async {
    final dir = Directory(p.join(tmp.path, '${fileSeq++}'));
    await dir.create();
    final file = File(p.join(dir.path, fileName));
    await file.writeAsBytes(bytes);
    return file;
  }

  RemoteSave only(RemoteListing listing) => listing.saves.single;

  Matcher writeFailed(SaveTransportFailureReason reason) =>
      isA<SaveWriteFailed>().having((r) => r.failure.reason, 'reason', reason);

  Matcher deleteFailed(SaveTransportFailureReason reason) =>
      isA<SaveDeleteFailed>().having((r) => r.failure.reason, 'reason', reason);

  Matcher failsWith(SaveTransportFailureReason reason) => throwsA(
    isA<SaveTransportFailure>().having((f) => f.reason, 'reason', reason),
  );

  const both = {RemoteSaveKind.save, RemoteSaveKind.state};

  test('RomM needs linking, can delete, and has no quota, revisions or '
      'state hashes', () {
    final caps = transport.capabilities;
    expect(caps.needsLinking, isTrue);
    expect(caps.hasQuota, isFalse);
    expect(caps.canDelete, isTrue);
    expect(caps.hasRevisions, isFalse);
    expect(caps.hasStateHashes, isFalse);
  });

  group('listing', () {
    test('maps a save\'s row to its facts', () async {
      final at = DateTime.utc(2026, 3, 4, 5, 6, 7);
      final asset = svc.seedSave(7, 'Game.srm', [1, 2, 3], updatedAt: at);

      final save = only(await transport.listGame(game));

      expect(save.id, '${asset.id}');
      expect(save.kind, RemoteSaveKind.save);
      expect(save.name, 'Game.srm');
      expect(save.serverTime, at);
      expect(save.hash, FakeRommService.hashOf([1, 2, 3]));
      expect(save.size, 3);
      expect(save.game, game);
      expect(save.location, asset.downloadPath);
      expect(save.revision, isNull);
      expect(save.device, isNull, reason: 'no device id before phase D');
      expect(save.pathHint, isNull);
    });

    test('a state has no hash, even where a row carries one', () async {
      svc.seedState(7, 'Game.state', [1], contentHash: 'abc');

      final state = only(await transport.listGame(game));

      expect(state.kind, RemoteSaveKind.state);
      expect(state.hash, isNull);
    });

    test('a save from before RomM\'s hash backfill has no hash', () async {
      svc.seedSave(7, 'Game.srm', [1], contentHash: null);

      expect(only(await transport.listGame(game)).hash, isNull);
    });

    test(
      'names a dated save as this device writes it, a state as it is',
      () async {
        svc.seedSave(7, 'Game [2026-01-02_03-04-05].srm', [1]);
        svc.seedState(7, 'Game [2026-01-02_03-04-05].state', [2]);

        final names = (await transport.listGame(game)).saves
            .map((s) => '${s.kind.name}:${s.name}');

        expect(
          names,
          unorderedEquals([
            'save:Game.srm',
            'state:Game [2026-01-02_03-04-05].state',
          ]),
        );
      },
    );

    test(
      'names every row as RomMSyncProvider.localNameForAsset does',
      () async {
        const names = [
          'Game.srm',
          'Game [2026-01-02_03-04-05].srm',
          'Game [2026-01-02_03-04-05-123].srm',
          'Game [2026-01-02_03-04-05-12].srm',
          'Pokemon - Pisces [Hack] [2026-07-24_01-20-16].srm',
          'Game [2026-01-02_03-04-05]',
          'Game [2026-07-24].srm',
          'Game [2026-01-02_03-04-05] [2026-01-02_03-04-06].srm',
          'Game.srm [2026-01-02_03-04-05]',
        ];
        final assets = [
          for (final n in names) ...[
            svc.seedSave(7, n, [1]),
            svc.seedState(7, n, [1]),
          ],
        ];

        final listed = (await transport.listGame(game)).saves;

        for (final asset in assets) {
          final kind = asset.isState
              ? RemoteSaveKind.state
              : RemoteSaveKind.save;
          final save = listed.singleWhere(
            (s) => s.kind == kind && s.id == '${asset.id}',
          );
          expect(
            save.name,
            RomMSyncProvider.localNameForAsset(asset),
            reason: asset.fileName,
          );
        }
      },
    );

    test(
      'lists every dated version of one save, for the engine to choose',
      () async {
        final older = svc.seedSave(7, 'Game [2026-01-02_03-04-05].srm', [1]);
        final newer = svc.seedSave(7, 'Game [2026-02-02_03-04-05].srm', [2]);

        final listing = await transport.listGame(game);

        expect(listing.complete, both);
        expect(listing.saves.map((s) => s.id), ['${older.id}', '${newer.id}']);
        expect(listing.saves.map((s) => s.name).toSet(), {'Game.srm'});
      },
    );

    test(
      'reads saves and states apart: a states error leaves the saves',
      () async {
        final save = svc.seedSave(7, 'Game.srm', [1]);
        svc.failNext(
          RommCall.listStates,
          RommException('Request failed (500)', statusCode: 500),
        );

        final listing = await transport.listGame(game);

        expect(listing.saves.map((s) => s.id), ['${save.id}']);
        expect(listing.complete, {RemoteSaveKind.save});
        expect(
          listing.failures[RemoteSaveKind.state]?.reason,
          SaveTransportFailureReason.server,
        );
      },
    );

    group('a game with nothing listed', () {
      test('that RomM doesn\'t have is not found: RomM lists a deleted '
          'game\'s saves as empty', () async {
        await expectLater(
          transport.listGame(const RommGameRef(99)),
          failsWith(SaveTransportFailureReason.notFound),
        );
        expect(svc.romLookups, [99]);
      });

      test('that RomM has is complete and empty, after asking once', () async {
        final listing = await transport.listGame(game);

        expect(listing.saves, isEmpty);
        expect(listing.complete, both);
        expect(svc.romLookups, [7]);
      });

      test('fails when RomM can\'t say whether it has the game', () async {
        svc.failNext(
          RommCall.getRom,
          RommException('Request failed (502)', statusCode: 502),
        );

        await expectLater(
          transport.listGame(game),
          failsWith(SaveTransportFailureReason.server),
        );
      });

      test('a proxy\'s 404 for the game is not "gone"', () async {
        svc.failNext(
          RommCall.getRom,
          RommException('Request failed (404)', statusCode: 404),
        );

        await expectLater(
          transport.listGame(game),
          failsWith(SaveTransportFailureReason.server),
        );
      });

      test('in the one kind that could be read is checked too', () async {
        svc.failNext(
          RommCall.listStates,
          RommException('Request failed (500)', statusCode: 500),
        );

        await expectLater(
          transport.listGame(const RommGameRef(99)),
          failsWith(SaveTransportFailureReason.notFound),
        );
      });

      test('is not asked about when either kind has rows, even left-out '
          'ones', () async {
        svc.seedState(7, '../Game.state', [1]);

        final listing = await transport.listGame(game);

        expect(listing.saves, isEmpty);
        expect(svc.romLookups, isEmpty);
      });
    });

    test('lists the whole library from RomM\'s list of all saves', () async {
      svc.seedSave(7, 'A.srm', [1]);
      svc.seedSave(8, 'B [2026-01-02_03-04-05].srm', [2]);

      final listing = await transport.listAllSaves();

      expect(svc.listings, [RommCall.listAllSaves]);
      expect(listing.complete, {RemoteSaveKind.save});
      expect(listing.saves.map((s) => '${s.game}:${s.name}'), [
        '${const RommGameRef(7)}:A.srm',
        '${const RommGameRef(8)}:B.srm',
      ]);
    });

    // NEO-343: a kept copy is never a save, so leaving it out costs the
    // kind nothing.
    group('leaves out a kept copy, and that kind stays complete:', () {
      for (final (why, name) in [
        ('a kept copy', 'Game.srm.romm-conflict-2026-01-01_00-00-00'),
        ('a NeoSync kept copy', 'Game.srm.neosync.bak'),
        (
          'a name made a kept copy by dropping the tag',
          'Game.srm.romm [2026-01-01_00-00-00]-local-2026-01-01_00-00-00',
        ),
      ]) {
        test('a save with $why', () async {
          final good = svc.seedSave(7, 'Game.srm', [1]);
          svc.seedSave(7, name, [2]);
          svc.seedState(7, 'Game.state', [3]);

          final listing = await transport.listGame(game);

          expect(
            listing.saves
                .where((s) => s.kind == RemoteSaveKind.save)
                .map((s) => s.id),
            ['${good.id}'],
          );
          expect(listing.complete, {RemoteSaveKind.save, RemoteSaveKind.state});
          expect(listing.failures, isEmpty);
        });
      }

      test('a kept copy across the library', () async {
        svc.seedSave(7, 'Game.srm', [1]);
        svc.seedSave(8, 'Game.srm.neosync.bak', [2]);

        final listing = await transport.listAllSaves();

        expect(listing.saves.map((s) => s.name), ['Game.srm']);
        expect(listing.complete, {RemoteSaveKind.save});
      });
    });

    // NEO-383: RomM 5.5 lists what other apps pushed among a game's rows.
    group('leaves out another app\'s snapshot, and that kind stays '
        'complete:', () {
      test('a newer save and state beside this device\'s own', () async {
        final own = svc.seedSave(
          7,
          'Game [2026-01-02_03-04-05-678].srm',
          [1],
          slot: 'autosave',
          channelId: _channel,
        );
        final older = svc.seedSave(7, 'Game.srm', [2]);
        svc.seedSave(7, 'Game [2026-02-02_03-04-05-678].srm', [
          3,
        ], channelId: _channel);
        final state = svc.seedState(7, 'Game.state', [4]);
        svc.seedState(7, 'Game [2026-02-02_03-04-05-678].state', [
          5,
        ], channelId: _channel);

        final listing = await transport.listGame(game);

        expect(listing.saves.map((s) => (s.kind, s.id)), [
          (RemoteSaveKind.save, '${own.id}'),
          (RemoteSaveKind.save, '${older.id}'),
          (RemoteSaveKind.state, '${state.id}'),
        ]);
        expect(listing.complete, both);
        expect(listing.failures, isEmpty);
      });

      test('a game with nothing else is there, and holds no save', () async {
        svc.seedSave(7, 'Game.srm', [1], channelId: _channel);

        final listing = await transport.listGame(game);

        expect(listing.saves, isEmpty);
        expect(listing.complete, both);
        expect(svc.romLookups, isEmpty);
      });

      test('one with an unsafe name hides no save either', () async {
        svc.seedSave(7, '../Game.srm', [1], channelId: _channel);

        final listing = await transport.listGame(game);

        expect(listing.saves, isEmpty);
        expect(listing.complete, both);
      });

      test('across the library', () async {
        svc.seedSave(7, 'Mcd001.ps2', [1]);
        svc.seedSave(8, 'Mcd001.ps2', [2], channelId: _channel);

        final listing = await transport.listAllSaves();

        expect(listing.saves.map((s) => '${s.game}:${s.name}'), [
          '${const RommGameRef(7)}:Mcd001.ps2',
        ]);
        expect(listing.complete, {RemoteSaveKind.save});
      });
    });

    group('leaves out, and is then incomplete for that kind,', () {
      for (final (why, name) in [
        ('an unsafe name', 'saves/Game.srm'),
        ('a name made unsafe by dropping the tag', '.. [2026-01-02_03-04-05]'),
        ('a kept copy\'s name in a folder', 'saves/Game.srm.neosync.bak'),
      ]) {
        test('a save with $why', () async {
          final good = svc.seedSave(7, 'Game.srm', [1]);
          svc.seedSave(7, name, [2]);
          svc.seedState(7, 'Game.state', [3]);

          final listing = await transport.listGame(game);

          expect(
            listing.saves
                .where((s) => s.kind == RemoteSaveKind.save)
                .map((s) => s.id),
            ['${good.id}'],
          );
          expect(listing.complete, {RemoteSaveKind.state});
          expect(listing.failures, isEmpty);
        });
      }

      test('a state with an unsafe name', () async {
        svc.seedSave(7, 'Game.srm', [1]);
        svc.seedState(7, '../Game.state', [3]);

        final listing = await transport.listGame(game);

        expect(listing.saves.map((s) => s.kind), [RemoteSaveKind.save]);
        expect(listing.complete, {RemoteSaveKind.save});
      });
    });

    test('keeps a state whose name would be unsafe only without its '
        'bracket, which a state never loses', () async {
      svc.seedState(7, '.. [2026-01-02_03-04-05]', [3]);

      final listing = await transport.listGame(game);

      expect(only(listing).name, '.. [2026-01-02_03-04-05]');
      expect(listing.complete, both);
    });
  });

  group('create', () {
    test('creates a save in the autosave slot, labelled neostation', () async {
      final result = await transport.create(
        game,
        RemoteSaveKind.save,
        await local('Game.srm', [1, 2]),
      );

      final call = svc.uploads.single;
      expect(call.romId, 7);
      expect(call.isState, isFalse);
      expect(call.fileName, 'Game.srm');
      expect(call.slot, 'autosave');
      expect(call.emulator, 'neostation');
      expect(call.deviceId, isNull, reason: 'no device id before phase D');

      // RomM tags a slotted save; the facts name it as this device does.
      final row = svc.savesByRom[7]!.single;
      expect(row.fileName, isNot('Game.srm'));
      final save = (result as SaveWritten).save;
      expect(save.name, 'Game.srm');
      expect(save.id, '${row.id}');
      expect(save.hash, FakeRommService.hashOf([1, 2]));
    });

    test('creates a state with no slot, labelled neostation', () async {
      final result = await transport.create(
        game,
        RemoteSaveKind.state,
        await local('Game.state', [1]),
      );

      final call = svc.uploads.single;
      expect(call.isState, isTrue);
      expect(call.slot, isNull);
      expect(call.emulator, 'neostation');
      final state = (result as SaveWritten).save;
      expect(state.kind, RemoteSaveKind.state);
      expect(state.name, 'Game.state');
      expect(state.hash, isNull);
    });

    test('lists that kind for the game first', () async {
      await transport.create(
        game,
        RemoteSaveKind.state,
        await local('Game.state', [1]),
      );

      expect(svc.listings, [RommCall.listStates]);
    });

    test(
      'a dated version of the name is the name: stale, with the newest',
      () async {
        svc.seedSave(7, 'Game [2026-01-02_03-04-05].srm', [1]);
        final newest = svc.seedSave(7, 'Game [2026-02-02_03-04-05].srm', [2]);

        final result = await transport.create(
          game,
          RemoteSaveKind.save,
          await local('Game.srm', [3]),
        );

        expect(result, isA<SaveWriteStale>());
        expect((result as SaveWriteStale).current.id, '${newest.id}');
        expect(svc.uploads, isEmpty);
      },
    );

    test('another app\'s snapshot of the name is no clash', () async {
      svc.seedSave(7, 'Game [2026-01-02_03-04-05-678].srm', [
        1,
      ], channelId: _channel);

      final result = await transport.create(
        game,
        RemoteSaveKind.save,
        await local('Game.srm', [2]),
      );

      expect(result, isA<SaveWritten>());
      expect(svc.uploads.single.slot, 'autosave');
    });

    test('a state of the name is no clash for a save', () async {
      svc.seedState(7, 'Game.srm', [1]);

      final result = await transport.create(
        game,
        RemoteSaveKind.save,
        await local('Game.srm', [2]),
      );

      expect(result, isA<SaveWritten>());
    });

    test('a state of the name created after the check is written over, as '
        'RomM does: the race window', () async {
      svc.afterNextListing = () => svc.seedState(7, 'Game.state', [1]);

      final result = await transport.create(
        game,
        RemoteSaveKind.state,
        await local('Game.state', [2]),
      );

      expect(result, isA<SaveWritten>());
      expect(svc.statesByRom[7], hasLength(1));
    });

    test(
      'a 404 for a game RomM no longer has is a failure, not found',
      () async {
        final result = await transport.create(
          const RommGameRef(99),
          RemoteSaveKind.save,
          await local('Game.srm', [1]),
        );

        expect(result, writeFailed(SaveTransportFailureReason.notFound));
      },
    );

    test('a failed check is a failed create, and nothing is written', () async {
      svc.failNext(
        RommCall.listSaves,
        RommException('Request timed out', kind: RommFailure.timeout),
      );

      final result = await transport.create(
        game,
        RemoteSaveKind.save,
        await local('Game.srm', [1]),
      );

      expect(result, writeFailed(SaveTransportFailureReason.network));
      expect(svc.uploads, isEmpty);
    });
  });

  group('update', () {
    test('lists the game again just before writing', () async {
      svc.seedSave(7, 'Game.srm', [1]);
      final base = only(await transport.listGame(game));
      svc.listings.clear();

      final result = await transport.update(base, await local('x', [2]));

      expect(result, isA<SaveWritten>());
      expect(svc.listings, [RommCall.listSaves]);
      expect(svc.updates, [(isState: false, id: int.parse(base.id))]);
    });

    for (final (what, isState, change) in [
      (
        'a save whose time moved, with the same bytes',
        false,
        (RommAsset a) => _with(a, updatedAt: a.updatedAt!.add(_second)),
      ),
      (
        'a save whose hash moved, at the same time',
        false,
        (RommAsset a) => _with(a, contentHash: 'other'),
      ),
      (
        'a save whose size moved, at the same time and hash',
        false,
        (RommAsset a) => _with(a, size: a.fileSizeBytes + 1),
      ),
      (
        'a state whose time moved',
        true,
        (RommAsset a) => _with(a, updatedAt: a.updatedAt!.add(_second)),
      ),
      (
        'a state whose size moved, at the same time',
        true,
        (RommAsset a) => _with(a, size: a.fileSizeBytes + 1),
      ),
    ]) {
      test('$what is stale, and nothing is written', () async {
        final asset = isState
            ? svc.seedState(7, 'Game.x', [1])
            : svc.seedSave(7, 'Game.x', [1]);
        final base = only(await transport.listGame(game));
        svc.alter(asset.id, isState: isState, change: change);

        final result = await transport.update(base, await local('x', [2]));

        expect(result, isA<SaveWriteStale>());
        final current = (result as SaveWriteStale).current;
        expect(current.movedOnFrom(base), isTrue);
        expect(current, _facts(svc.find(asset.id, isState: isState)!, game));
        expect(svc.updates, isEmpty);
      });
    }

    test('a time given in another zone is the same time', () async {
      final asset = svc.seedSave(7, 'Game.srm', [1]);
      final base = only(await transport.listGame(game));
      svc.alter(
        asset.id,
        isState: false,
        change: (a) => _with(a, updatedAt: a.updatedAt!.toLocal()),
      );

      final result = await transport.update(base, await local('x', [2]));

      expect(result, isA<SaveWritten>());
    });

    test(
      'a row gone before the write is missing, and nothing is written',
      () async {
        final asset = svc.seedSave(7, 'Game.srm', [1]);
        final base = only(await transport.listGame(game));
        svc.remove(asset.id, isState: false);

        final result = await transport.update(base, await local('x', [2]));

        expect(result, isA<SaveWriteMissing>());
        expect(svc.updates, isEmpty);
        expect(svc.uploads, isEmpty, reason: 'a missing row is not re-created');
      },
    );

    test('a save and a state share ids, and are told apart', () async {
      final save = svc.seedSave(7, 'Game.srm', [1]);
      final state = svc.seedState(7, 'Game.state', [1]);
      expect(save.id, state.id);
      final baseState = (await transport.listGame(game)).saves
          .singleWhere((s) => s.kind == RemoteSaveKind.state);
      svc.remove(state.id, isState: true);

      final result = await transport.update(baseState, await local('x', [2]));

      expect(result, isA<SaveWriteMissing>());
      expect(svc.updates, isEmpty);
    });

    test('a row deleted between the check and the write is missing', () async {
      svc.seedSave(7, 'Game.srm', [1]);
      final base = only(await transport.listGame(game));
      svc.failNext(RommCall.updateSave, FakeRommService.notFound());

      final result = await transport.update(base, await local('x', [2]));

      expect(result, isA<SaveWriteMissing>());
    });

    test(
      'a proxy\'s 404 on the write is a server failure, not missing',
      () async {
        svc.seedSave(7, 'Game.srm', [1]);
        final base = only(await transport.listGame(game));
        svc.failNext(
          RommCall.updateSave,
          RommException('Update failed (404)', statusCode: 404),
        );

        final result = await transport.update(base, await local('x', [2]));

        expect(result, writeFailed(SaveTransportFailureReason.server));
      },
    );

    test('a failed check is a failed update, and nothing is written', () async {
      svc.seedSave(7, 'Game.srm', [1]);
      final base = only(await transport.listGame(game));
      svc.failNext(
        RommCall.listSaves,
        RommException('Request timed out', kind: RommFailure.timeout),
      );

      final result = await transport.update(base, await local('x', [2]));

      expect(result, writeFailed(SaveTransportFailureReason.network));
      expect(svc.updates, isEmpty);
    });

    // NEO-383: RomM 5.5 holds our first save of a game another app had
    // pushed a snapshot of without naming its emulator.
    test('a save a snapshot holds is written as a new version', () async {
      svc.holdsNewSaves = true;
      final first = await transport.create(
        game,
        RemoteSaveKind.save,
        await local('Game.srm', [1]),
      );
      final base = (first as SaveWritten).save;

      final result = await transport.update(base, await local('Game.srm', [2]));

      final written = (result as SaveWritten).save;
      expect(written.id, isNot(base.id));
      expect((written.name, written.game), ('Game.srm', game));
      expect(svc.uploads.last.slot, 'autosave');
      expect(svc.uploads.last.emulator, 'neostation');
      expect(svc.saveContentById[int.parse(base.id)], [1]);
      expect(svc.saveContentById[int.parse(written.id)], [2]);
      // And so is the next one, over the version just written.
      expect(
        await transport.update(written, await local('Game.srm', [3])),
        isA<SaveWritten>(),
      );
    });

    test('a held save another device has added a version to is stale, with '
        'that version, and nothing is sent', () async {
      svc.holdsNewSaves = true;
      svc.store(7, 'Game.srm', [1], isState: false, slot: 'autosave');
      final base = only(await transport.listGame(game));
      // Their version is a new row: the one this device read hasn't moved.
      final theirs = svc.store(
        7,
        'Game.srm',
        [9],
        isState: false,
        slot: 'autosave',
      );
      svc.seedSave(7, 'Game.srm', [8], channelId: _channel);

      final result = await transport.update(base, await local('Game.srm', [2]));

      expect((result as SaveWriteStale).current.id, '${theirs.id}');
      expect(svc.uploads, isEmpty);
      expect(
        await transport.update(result.current, await local('Game.srm', [2])),
        isA<SaveWritten>(),
      );
    });

    test('an older version beside a held save is no reason to wait', () async {
      svc.holdsNewSaves = true;
      for (final bytes in [
        [1],
        [2],
      ]) {
        svc.store(7, 'Game.srm', bytes, isState: false, slot: 'autosave');
      }
      final base = (await transport.listGame(game)).saves.last;

      expect(
        await transport.update(base, await local('Game.srm', [3])),
        isA<SaveWritten>(),
      );
    });

    test('a game gone before the new version is a failure, not a missing '
        'row', () async {
      svc.seedSave(7, 'Game.srm', [1], slot: 'autosave');
      final base = only(await transport.listGame(game));
      svc.failNext(RommCall.updateSave, FakeRommService.heldBySnapshot());
      svc.failNext(RommCall.uploadSave, FakeRommService.notFound('Rom'));

      expect(
        await transport.update(base, await local('Game.srm', [2])),
        writeFailed(SaveTransportFailureReason.notFound),
      );
    });

    test('a refused state fails: it has no versions', () async {
      svc.seedState(7, 'Game.state', [1]);
      final base = only(await transport.listGame(game));
      svc.failNext(RommCall.updateState, FakeRommService.heldBySnapshot());

      expect(
        await transport.update(base, await local('Game.state', [2])),
        writeFailed(SaveTransportFailureReason.server),
      );
      expect(svc.uploads, isEmpty);
    });

    test('any other refusal fails, and nothing more is sent', () async {
      svc.seedSave(7, 'Game.srm', [1]);
      final base = only(await transport.listGame(game));
      svc.failNext(
        RommCall.updateSave,
        RommException('Update failed (409)', statusCode: 409),
      );

      final result = await transport.update(base, await local('Game.srm', [2]));

      expect(result, writeFailed(SaveTransportFailureReason.server));
      expect(svc.uploads, isEmpty);
    });

    test('a new version that fails to go up is a failed update', () async {
      final row = svc.seedSave(7, 'Game.srm', [1], slot: 'autosave');
      svc.heldSaves.add(row.id);
      final base = only(await transport.listGame(game));
      svc.failNext(
        RommCall.uploadSave,
        RommException('Request timed out', kind: RommFailure.timeout),
      );

      expect(
        await transport.update(base, await local('Game.srm', [2])),
        writeFailed(SaveTransportFailureReason.network),
      );
    });

    test('no new version goes to another connection', () async {
      final row = svc.seedSave(7, 'Game.srm', [1], slot: 'autosave');
      final base = only(await transport.listGame(game));
      svc.failNext(RommCall.updateSave, () {
        svc.configure(serverUrl: 'http://other.test', apiKey: 'k');
        return FakeRommService.heldBySnapshot();
      });

      expect(
        await transport.update(base, await local('Game.srm', [2])),
        writeFailed(SaveTransportFailureReason.connectionChanged),
      );
      expect(svc.uploads, isEmpty);
      expect(svc.saveContentById[row.id], [1]);
    });

    test('updates a state with RomM\'s state route', () async {
      svc.seedState(7, 'Game.state', [1]);
      final base = only(await transport.listGame(game));

      final result = await transport.update(base, await local('x', [2]));

      expect(result, isA<SaveWritten>());
      expect(svc.updates, [(isState: true, id: int.parse(base.id))]);
      expect(svc.listings.last, RommCall.listStates);
    });

    test(
      'a base with no game cannot be checked, so it is not written',
      () async {
        svc.seedSave(7, 'Game.srm', [1]);
        final listed = only(await transport.listGame(game));
        final base = RemoteSave(
          id: listed.id,
          kind: listed.kind,
          name: listed.name,
          size: listed.size,
          serverTime: listed.serverTime,
          hash: listed.hash,
        );

        final result = await transport.update(base, await local('x', [2]));

        expect(result, isA<SaveWriteFailed>());
        expect(svc.updates, isEmpty);
      },
    );
  });

  group('fetch', () {
    test('fetches from the download path, with the listing\'s facts', () async {
      final asset = svc.seedSave(7, 'Game.srm', [1, 2]);
      final save = only(await transport.listGame(game));

      final fetched = await transport.fetch(save);

      expect(fetched.bytes, [1, 2]);
      expect(fetched.save, save);
      expect(svc.downloads, [asset.downloadPath]);
    });

    test(
      'fetches a save with no download path from its content route',
      () async {
        final asset = svc.seedSave(7, 'Game.srm', [3], withDownloadPath: false);

        final fetched = await transport.fetch(
          only(await transport.listGame(game)),
        );

        expect(fetched.bytes, [3]);
        expect(svc.downloads, ['content:${asset.id}']);
      },
    );

    test('content short of the listed size is damaged', () async {
      final asset = svc.seedSave(7, 'Game.srm', [
        3,
        4,
      ], withDownloadPath: false);
      final save = only(await transport.listGame(game));
      svc.saveContentById[asset.id] = [3];

      await expectLater(
        transport.fetch(save),
        failsWith(SaveTransportFailureReason.damaged),
      );
    });

    test(
      'asks RomM again after the download, so the bytes are the facts\'',
      () async {
        svc.seedSave(7, 'Game.srm', [1]);
        final save = only(await transport.listGame(game));
        svc.listings.clear();

        await transport.fetch(save);

        expect(svc.listings, [RommCall.listSaves]);
      },
    );

    test('bytes short of a row that moved on are stale, not damaged', () async {
      final asset = svc.seedSave(7, 'Game.srm', [1, 2]);
      final save = only(await transport.listGame(game));
      svc.rewrite(asset.id, [3, 4, 5], isState: false);

      await expectLater(
        transport.fetch(save),
        failsWith(SaveTransportFailureReason.stale),
      );
    });

    test('a row gone between the download and the check is stale', () async {
      final asset = svc.seedState(7, 'Game.state', [1]);
      final state = only(await transport.listGame(game));
      svc.afterNextDownload = () => svc.remove(asset.id, isState: true);

      await expectLater(
        transport.fetch(state),
        failsWith(SaveTransportFailureReason.stale),
      );
    });

    test(
      'a same-size write between the download and the check is stale',
      () async {
        final asset = svc.seedSave(7, 'Game.srm', [1]);
        final save = only(await transport.listGame(game));
        svc.afterNextDownload = () =>
            svc.rewrite(asset.id, [2], isState: false);

        await expectLater(
          transport.fetch(save),
          failsWith(SaveTransportFailureReason.stale),
        );
      },
    );

    test('a state with no download path cannot be fetched', () async {
      svc.seedState(7, 'Game.state', [3], withDownloadPath: false);

      await expectLater(
        transport.fetch(only(await transport.listGame(game))),
        failsWith(SaveTransportFailureReason.server),
      );
      expect(svc.downloads, isEmpty);
    });

    test('a 404 for a row RomM still lists is a server failure', () async {
      svc.seedSave(7, 'Game.srm', [1]);
      final save = only(await transport.listGame(game));
      svc.failNext(
        RommCall.downloadAssetByPath,
        RommException('Request failed (404)', statusCode: 404),
      );

      await expectLater(
        transport.fetch(save),
        failsWith(SaveTransportFailureReason.server),
      );
    });

    test('a 404 for a row gone from the listing is not found', () async {
      final asset = svc.seedState(7, 'Game.state', [1]);
      final state = only(await transport.listGame(game));
      svc.remove(asset.id, isState: true);

      await expectLater(
        transport.fetch(state),
        failsWith(SaveTransportFailureReason.notFound),
      );
    });

    group('reads no more than', () {
      test('the listed size, from the download path', () async {
        svc.seedState(7, 'Game.state', [1, 2, 3]);

        await transport.fetch(only(await transport.listGame(game)));

        expect(svc.downloadLimits, [3]);
      });

      test('the listed size, from the content route', () async {
        svc.seedSave(7, 'Game.srm', [1, 2], withDownloadPath: false);

        await transport.fetch(only(await transport.listGame(game)));

        expect(svc.downloadLimits, [2]);
      });

      test('the transport\'s limit, from the download path, when the row '
          'is listed larger', () async {
        final capped = RommSaveTransport(svc, maxFetchBytes: 2);
        svc.seedState(7, 'Game.state', [1, 2, 3]);
        final state = only(await capped.listGame(game));

        await expectLater(
          capped.fetch(state),
          failsWith(SaveTransportFailureReason.damaged),
        );

        expect(svc.downloadLimits, [2]);
      });

      test('the transport\'s limit, from the content route, when the row '
          'is listed larger', () async {
        final capped = RommSaveTransport(svc, maxFetchBytes: 2);
        svc.seedSave(7, 'Game.srm', [1, 2, 3], withDownloadPath: false);
        final save = only(await capped.listGame(game));

        await expectLater(
          capped.fetch(save),
          failsWith(SaveTransportFailureReason.damaged),
        );

        expect(svc.downloadLimits, [2]);
      });

      test('256 MiB unless made with another limit', () {
        expect(transport.maxFetchBytes, 256 * 1024 * 1024);
        expect(transport.maxFetchBytes, defaultMaxFetchBytes);
      });
    });

    group('content past the listed size', () {
      test('of an unchanged row is damaged, from the download path', () async {
        final asset = svc.seedState(7, 'Game.state', [1, 2]);
        final state = only(await transport.listGame(game));
        svc.contentByPath[asset.downloadPath!] = [1, 2, 3];
        svc.listings.clear();

        await expectLater(
          transport.fetch(state),
          failsWith(SaveTransportFailureReason.damaged),
        );

        // The row was still asked about: only an unchanged one is damaged.
        expect(svc.listings, [RommCall.listStates]);
      });

      test('of an unchanged row is damaged, from the content route', () async {
        final asset = svc.seedSave(7, 'Game.srm', [
          1,
          2,
        ], withDownloadPath: false);
        final save = only(await transport.listGame(game));
        svc.saveContentById[asset.id] = [1, 2, 3];
        svc.listings.clear();

        await expectLater(
          transport.fetch(save),
          failsWith(SaveTransportFailureReason.damaged),
        );

        expect(svc.listings, [RommCall.listSaves]);
      });

      test('of a row that moved on meanwhile is stale', () async {
        final asset = svc.seedSave(7, 'Game.srm', [1, 2]);
        final save = only(await transport.listGame(game));
        svc.contentByPath[asset.downloadPath!] = [1, 2, 3];
        svc.afterNextDownload = () =>
            svc.rewrite(asset.id, [4, 5, 6], isState: false);

        await expectLater(
          transport.fetch(save),
          failsWith(SaveTransportFailureReason.stale),
        );
      });

      test('of a row that went meanwhile is stale', () async {
        final asset = svc.seedState(7, 'Game.state', [1, 2]);
        final state = only(await transport.listGame(game));
        svc.contentByPath[asset.downloadPath!] = [1, 2, 3];
        svc.afterNextDownload = () => svc.remove(asset.id, isState: true);

        await expectLater(
          transport.fetch(state),
          failsWith(SaveTransportFailureReason.stale),
        );
      });

      test('of a row with no game, which can\'t be listed again, is '
          'damaged', () async {
        final asset = svc.seedSave(7, 'Game.srm', [1, 2]);
        final listed = only(await transport.listGame(game));
        final save = RemoteSave(
          id: listed.id,
          kind: listed.kind,
          name: listed.name,
          size: listed.size,
          serverTime: listed.serverTime,
          hash: listed.hash,
          location: listed.location,
        );
        svc.contentByPath[asset.downloadPath!] = [1, 2, 3];
        svc.listings.clear();

        await expectLater(
          transport.fetch(save),
          failsWith(SaveTransportFailureReason.damaged),
        );

        expect(svc.listings, isEmpty);
      });

      test('says how much it read up to, not what was sent', () async {
        final asset = svc.seedSave(7, 'Game.srm', [1, 2]);
        final save = only(await transport.listGame(game));
        svc.contentByPath[asset.downloadPath!] = [1, 2, 3];

        await expectLater(
          transport.fetch(save),
          throwsA(
            isA<SaveTransportFailure>().having(
              (f) => f.message,
              'message',
              'RomM save ${asset.id}: sent more than 2 bytes, listed 2',
            ),
          ),
        );
      });
    });
  });

  group('delete', () {
    test('deletes one id per request, leaving the other versions', () async {
      final older = svc.seedSave(7, 'Game [2026-01-02_03-04-05].srm', [1]);
      final newer = svc.seedSave(7, 'Game [2026-02-02_03-04-05].srm', [2]);
      final listed = (await transport.listGame(game)).saves;

      final result = await transport.delete(
        listed.firstWhere((s) => s.id == '${older.id}'),
      );

      expect(result, isA<SaveDeleted>());
      expect(svc.deletes, hasLength(1));
      expect(svc.deletes.single.isState, isFalse);
      expect(svc.deletes.single.ids, [older.id]);
      expect(svc.find(newer.id, isState: false), isNotNull);
    });

    test(
      'deletes a state with RomM\'s state route, after listing states',
      () async {
        final state = svc.seedState(7, 'Game.state', [1]);
        final listed = only(await transport.listGame(game));
        svc.listings.clear();

        expect(await transport.delete(listed), isA<SaveDeleted>());

        expect(svc.listings, [RommCall.listStates]);
        expect(svc.deletes.single.isState, isTrue);
        expect(svc.deletes.single.ids, [state.id]);
      },
    );

    test('a row that moved on is stale, and is not deleted', () async {
      final asset = svc.seedState(7, 'Game.state', [1]);
      final listed = only(await transport.listGame(game));
      svc.alter(
        asset.id,
        isState: true,
        change: (a) => _with(a, updatedAt: a.updatedAt!.add(_second)),
      );

      final result = await transport.delete(listed);

      expect(result, isA<SaveDeleteStale>());
      expect(svc.deletes, isEmpty);
    });

    test('a row already gone is missing, and nothing is sent', () async {
      final asset = svc.seedSave(7, 'Game.srm', [1]);
      final listed = only(await transport.listGame(game));
      svc.remove(asset.id, isState: false);

      expect(await transport.delete(listed), isA<SaveDeleteMissing>());
      expect(svc.deletes, isEmpty);
    });

    test('a row deleted between the check and the delete is missing', () async {
      final asset = svc.seedSave(7, 'Game.srm', [1]);
      final listed = only(await transport.listGame(game));
      svc.afterNextListing = () => svc.remove(asset.id, isState: false);

      expect(await transport.delete(listed), isA<SaveDeleteMissing>());
      expect(svc.deletes, hasLength(1), reason: 'the delete was sent');
    });

    test('a 404 for a row RomM still lists is a server failure', () async {
      svc.seedSave(7, 'Game.srm', [1]);
      final listed = only(await transport.listGame(game));
      svc.failNext(
        RommCall.deleteSaves,
        RommException('Delete failed (404)', statusCode: 404),
      );

      expect(
        await transport.delete(listed),
        deleteFailed(SaveTransportFailureReason.server),
      );
    });

    test('a refused delete says why', () async {
      svc.seedSave(7, 'Game.srm', [1]);
      final save = only(await transport.listGame(game));
      svc.failNext(RommCall.deleteSaves, RommException('x', statusCode: 403));

      expect(
        await transport.delete(save),
        deleteFailed(SaveTransportFailureReason.auth),
      );
    });
  });

  // No listing gives one out, so this takes a row that became one.
  test('another app\'s snapshot is never written, deleted or read', () async {
    final row = svc.seedSave(7, 'Game.srm', [1]);
    final listed = only(await transport.listGame(game));
    svc.alter(
      row.id,
      isState: false,
      change: (a) => _with(a, channelId: _channel),
    );

    expect(
      await transport.update(listed, await local('Game.srm', [2])),
      isA<SaveWriteMissing>(),
    );
    expect(await transport.delete(listed), isA<SaveDeleteMissing>());
    await expectLater(
      transport.fetch(listed),
      failsWith(SaveTransportFailureReason.stale),
    );
    expect(svc.updates, isEmpty);
    expect(svc.deletes, isEmpty);
  });

  group('a changed connection', () {
    late RemoteSave save;

    setUp(() async {
      svc.seedSave(7, 'Game.srm', [1]);
      save = only(await transport.listGame(game));
      svc.listings.clear();
    });

    void reconnect() =>
        svc.configure(serverUrl: 'https://other.test', apiKey: 'other');

    test('fails every call, and nothing reaches the server', () async {
      reconnect();
      const changed = SaveTransportFailureReason.connectionChanged;

      await expectLater(transport.listGame(game), failsWith(changed));
      await expectLater(transport.listAllSaves(), failsWith(changed));
      await expectLater(transport.fetch(save), failsWith(changed));
      expect(
        await transport.create(
          game,
          RemoteSaveKind.save,
          await local('New.srm', [1]),
        ),
        writeFailed(changed),
      );
      expect(
        await transport.update(save, await local('x', [2])),
        writeFailed(changed),
      );
      expect(await transport.delete(save), deleteFailed(changed));

      expect(svc.listings, isEmpty);
      expect(svc.downloads, isEmpty);
      expect(svc.uploads, isEmpty);
      expect(svc.updates, isEmpty);
      expect(svc.deletes, isEmpty);
    });

    test('during an update\'s check stops the write', () async {
      svc.afterNextListing = reconnect;

      expect(
        await transport.update(save, await local('x', [2])),
        writeFailed(SaveTransportFailureReason.connectionChanged),
      );
      expect(svc.updates, isEmpty);
    });

    test('during a create\'s check stops the upload', () async {
      svc.afterNextListing = reconnect;

      expect(
        await transport.create(
          game,
          RemoteSaveKind.state,
          await local('New.state', [1]),
        ),
        writeFailed(SaveTransportFailureReason.connectionChanged),
      );
      expect(svc.uploads, isEmpty);
    });

    test('during a delete\'s check stops the delete', () async {
      svc.afterNextListing = reconnect;

      expect(
        await transport.delete(save),
        deleteFailed(SaveTransportFailureReason.connectionChanged),
      );
      expect(svc.deletes, isEmpty);
    });

    test('during a delete\'s check is no answer about the row', () async {
      // The listing came from the new connection, where the old id means
      // nothing: the row's absence there says nothing about it.
      svc.remove(int.parse(save.id), isState: false);
      svc.afterNextListing = reconnect;

      expect(
        await transport.delete(save),
        deleteFailed(SaveTransportFailureReason.connectionChanged),
      );
    });

    test('while a request is under way fails it as changed', () async {
      svc.failNext(RommCall.downloadAssetByPath, () {
        reconnect();
        return RommException('Connection changed');
      });

      await expectLater(
        transport.fetch(save),
        failsWith(SaveTransportFailureReason.connectionChanged),
      );
    });

    test('during a download that sends more than was listed fails it as '
        'changed', () async {
      final path = svc.find(int.parse(save.id), isState: false)!.downloadPath!;
      svc.contentByPath[path] = [1, 2, 3];
      svc.afterNextDownload = reconnect;

      await expectLater(
        transport.fetch(save),
        failsWith(SaveTransportFailureReason.connectionChanged),
      );
      expect(svc.listings, isEmpty);
    });

    test('during a listing fails it', () async {
      svc.afterNextListing = reconnect;

      await expectLater(
        transport.listGame(game),
        failsWith(SaveTransportFailureReason.connectionChanged),
      );
    });
  });

  group('a reference RomM has no use for', () {
    const shared = SharedSystemRef('ps2');

    test('fails cleanly, and nothing reaches the server', () async {
      await expectLater(
        transport.listGame(shared),
        failsWith(SaveTransportFailureReason.other),
      );
      expect(
        await transport.create(
          shared,
          RemoteSaveKind.save,
          await local('Card.ps2', [1]),
        ),
        writeFailed(SaveTransportFailureReason.other),
      );
      final base = RemoteSave(
        id: '1',
        kind: RemoteSaveKind.save,
        name: 'Card.ps2',
        size: 1,
        game: shared,
      );
      expect(
        await transport.update(base, await local('x', [2])),
        writeFailed(SaveTransportFailureReason.other),
      );
      expect(
        await transport.delete(base),
        deleteFailed(SaveTransportFailureReason.other),
      );
      expect(svc.listings, isEmpty);
      expect(svc.uploads, isEmpty);
    });
  });

  group('failures', () {
    SaveTransportFailureReason reasonOf(Object error) =>
        RommSaveTransport.failureOf(error).reason;

    test('say why, so a caller can act', () {
      expect(
        reasonOf(RommException('x', kind: RommFailure.timeout)),
        SaveTransportFailureReason.network,
      );
      expect(
        reasonOf(RommException('x', kind: RommFailure.unreachable)),
        SaveTransportFailureReason.network,
      );
      expect(
        reasonOf(RommException('x', kind: RommFailure.tls)),
        SaveTransportFailureReason.network,
      );
      expect(
        reasonOf(RommException('x', statusCode: 401)),
        SaveTransportFailureReason.auth,
      );
      expect(
        reasonOf(RommException('x', statusCode: 403)),
        SaveTransportFailureReason.auth,
      );
      expect(
        reasonOf(RommException('x', kind: RommFailure.invalidApiKey)),
        SaveTransportFailureReason.auth,
      );
      expect(
        reasonOf(RommException('x', kind: RommFailure.invalidCredentials)),
        SaveTransportFailureReason.auth,
      );
      expect(
        reasonOf(FakeRommService.notFound()),
        SaveTransportFailureReason.notFound,
      );
      expect(
        reasonOf(RommException('x', statusCode: 404)),
        SaveTransportFailureReason.server,
        reason: 'a proxy\'s 404 says nothing about the row',
      );
      expect(
        reasonOf(RommException('x', statusCode: 500)),
        SaveTransportFailureReason.server,
      );
      expect(
        reasonOf(RommException('x', kind: RommFailure.notRomm)),
        SaveTransportFailureReason.server,
      );
      expect(
        reasonOf(const SocketException('down')),
        SaveTransportFailureReason.network,
      );
      expect(
        reasonOf(const FileSystemException('gone', '/x')),
        SaveTransportFailureReason.localFile,
      );
      expect(
        reasonOf(const FormatException('not json')),
        SaveTransportFailureReason.server,
      );
      expect(reasonOf(StateError('x')), SaveTransportFailureReason.other);
    });

    test('carry what the server answered, for the log', () {
      final failure = RommSaveTransport.failureOf(
        RommException(
          'Request failed (502)',
          statusCode: 502,
          serverResponse: '[text/html] <html>Bad gateway</html>',
        ),
      );

      expect(failure.message, contains('Bad gateway'));
    });

    test('keep the status code', () {
      expect(
        RommSaveTransport.failureOf(RommException('x', statusCode: 502))
            .statusCode,
        502,
      );
    });
  });
}

const _second = Duration(seconds: 1);

/// A RomM 5.5 sync channel.
const _channel = '01a2d20e-6358-705b-9324-d5b264c1ab9f';

/// [a] with the fields given changed.
RommAsset _with(
  RommAsset a, {
  DateTime? updatedAt,
  String? contentHash,
  String? channelId,
  int? size,
}) => RommAsset(
  id: a.id,
  romId: a.romId,
  fileName: a.fileName,
  fileSizeBytes: size ?? a.fileSizeBytes,
  isState: a.isState,
  createdAt: a.createdAt,
  updatedAt: updatedAt ?? a.updatedAt,
  emulator: a.emulator,
  slot: a.slot,
  channelId: channelId ?? a.channelId,
  contentHash: contentHash ?? a.contentHash,
  downloadPath: a.downloadPath,
);

/// The facts RomM's transport gives for [a] under [game].
RemoteSave _facts(RommAsset a, RemoteGameRef game) => RemoteSave(
  id: '${a.id}',
  kind: a.isState ? RemoteSaveKind.state : RemoteSaveKind.save,
  name: a.fileName,
  size: a.fileSizeBytes,
  serverTime: a.updatedAt,
  hash: a.isState ? null : a.contentHash,
  game: game,
  location: a.downloadPath,
);
