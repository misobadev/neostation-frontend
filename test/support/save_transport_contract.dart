import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/sync/engine/save_transport.dart';

import 'fake_save_transport.dart';

/// What the contract suite needs from a transport under test: two devices
/// sharing one server, two games on it, and ways to make the server
/// misbehave.
abstract class SaveTransportHarness {
  /// The first simulated device.
  SaveTransport get deviceA;

  /// A second device on the same server.
  SaveTransport get deviceB;

  /// A game the server knows, with nothing saved yet.
  RemoteGameRef get game;

  /// Another game on the same server.
  RemoteGameRef get otherGame;

  /// Makes the next [call] on a save (or, for a listing, the kind it names)
  /// fail for [reason]: the network, a refusal ([SaveTransportFailureReason.auth])
  /// or a server error.
  void failNext(
    TransportCall call, {
    SaveTransportFailureReason reason = SaveTransportFailureReason.network,
  });

  /// Removes [game] from the server, with everything saved under it, as a
  /// game deleted on the server leaves a link to it behind.
  void removeGame(RemoteGameRef game);

  /// Runs [action] once, in the window between the next write's or delete's
  /// check and its act, as another device acting then would.
  void raceBeforeNextWrite(void Function() action);

  /// Writes [bytes] over [row] on the server, as another device would.
  /// Synchronous, for [raceBeforeNextWrite].
  void serverWrite(RemoteSave row, List<int> bytes);

  /// Creates [name] under [game] on the server, as another device would.
  /// Synchronous, for [raceBeforeNextWrite].
  void serverCreate(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  );

  /// Deletes [row] on the server, as another device would.
  void serverDelete(RemoteSave row);

  /// What this server does with a create of a [kind] name it already holds
  /// that appeared after the transport's check.
  CreateOverExisting overExisting(RemoteSaveKind kind);

  /// Plants a row named exactly [name] under [game], as another client could:
  /// the server takes any name.
  void plant(
    RemoteGameRef game,
    RemoteSaveKind kind,
    String name,
    List<int> bytes,
  );

  /// Makes every fetch of [save]'s row receive fewer bytes than it holds.
  void cutShort(RemoteSave save);
}

/// The behaviour every [SaveTransport] must show, run against the harness
/// [makeHarness] builds afresh for each test.
void saveTransportContract(
  String name,
  SaveTransportHarness Function() makeHarness,
) {
  group('$name honours the save transport contract:', () {
    late SaveTransportHarness h;
    late Directory tmp;
    var fileSeq = 0;

    setUp(() async {
      h = makeHarness();
      tmp = await Directory.systemTemp.createTemp('save_transport_contract');
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    /// A local file named [fileName] holding [bytes], in a folder of its own
    /// so one name can hold different bytes.
    Future<File> local(String fileName, List<int> bytes) async {
      final dir = Directory(p.join(tmp.path, '${fileSeq++}'));
      await dir.create();
      final file = File(p.join(dir.path, fileName));
      await file.writeAsBytes(bytes);
      return file;
    }

    /// Creates [fileName] with [bytes] through [t] and returns its facts.
    Future<RemoteSave> created(
      SaveTransport t,
      RemoteSaveKind kind,
      String fileName,
      List<int> bytes, {
      RemoteGameRef? game,
    }) async {
      final result = await t.create(
        game ?? h.game,
        kind,
        await local(fileName, bytes),
      );
      expect(result, isA<SaveWritten>());
      return (result as SaveWritten).save;
    }

    Matcher failsWith(SaveTransportFailureReason reason) => throwsA(
      isA<SaveTransportFailure>().having((f) => f.reason, 'reason', reason),
    );

    Matcher writeFailed(SaveTransportFailureReason reason) =>
        isA<SaveWriteFailed>().having(
          (r) => r.failure.reason,
          'reason',
          reason,
        );

    String md5Of(List<int> bytes) => md5.convert(bytes).toString();

    const both = {RemoteSaveKind.save, RemoteSaveKind.state};

    group('listing', () {
      test('a game with nothing saved is complete and empty', () async {
        final listing = await h.deviceA.listGame(h.game);
        expect(listing.complete, both);
        expect(listing.failures, isEmpty);
        expect(listing.saves, isEmpty);
      });

      test('lists what was created, complete, with its facts', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
          2,
          3,
        ]);
        final state = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [4, 5, 6, 7],
        );

        final listing = await h.deviceA.listGame(h.game);

        expect(listing.complete, both);
        expect(listing.saves, unorderedEquals([save, state]));
        expect(save.kind, RemoteSaveKind.save);
        expect(save.name, 'Game.srm');
        expect(save.size, 3);
        expect(save.serverTime, isNotNull);
        expect(save.game, h.game);
        expect(state.kind, RemoteSaveKind.state);
        expect(state.name, 'Game.state');
        expect(state.size, 4);
        expect(state.game, h.game);
        expect((await h.deviceA.listGame(h.otherGame)).saves, isEmpty);
      });

      test('reports hashes and revisions as its capabilities say', () async {
        final caps = h.deviceA.capabilities;
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
          2,
          3,
        ]);
        final state = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [9, 9],
        );
        final listed = (await h.deviceA.listGame(h.game)).saves;

        for (final s in [save, state, ...listed]) {
          expect(
            s.revision != null,
            caps.hasRevisions,
            reason: 'revision of ${s.name}',
          );
        }
        for (final s in [save, ...listed.where((s) => s.name == 'Game.srm')]) {
          expect(s.hash, md5Of([1, 2, 3]));
        }
        for (final s in [
          state,
          ...listed.where((s) => s.name == 'Game.state'),
        ]) {
          expect(
            s.hash,
            caps.hasStateHashes ? md5Of([9, 9]) : isNull,
            reason: 'a state has a hash only where the server computes one',
          );
        }
      });

      test(
        'a listing that fails for both kinds is a failure, never empty',
        () async {
          await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
          h.failNext(TransportCall.listGameSaves);
          h.failNext(TransportCall.listGameStates);

          await expectLater(
            h.deviceA.listGame(h.game),
            failsWith(SaveTransportFailureReason.network),
          );

          final again = await h.deviceA.listGame(h.game);
          expect(again.complete, both);
          expect(again.saves, hasLength(1));
        },
      );

      test('a listing that fails for both kinds reports the failure a caller '
          'can best act on', () async {
        h.failNext(TransportCall.listGameSaves);
        h.failNext(
          TransportCall.listGameStates,
          reason: SaveTransportFailureReason.auth,
        );

        await expectLater(
          h.deviceA.listGame(h.game),
          failsWith(SaveTransportFailureReason.auth),
        );
      });

      test('a game gone from the server is not found, never complete and '
          'empty', () async {
        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
        h.removeGame(h.game);

        await expectLater(
          h.deviceA.listGame(h.game),
          failsWith(SaveTransportFailureReason.notFound),
        );
      });

      test('a game gone from the server is not found even when one kind '
          "can't be read", () async {
        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
        h.removeGame(h.game);
        h.failNext(TransportCall.listGameStates);

        await expectLater(
          h.deviceA.listGame(h.game),
          failsWith(SaveTransportFailureReason.notFound),
        );
      });

      test('saves that fail leave the states, and say so', () async {
        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
        final state = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [2],
        );
        h.failNext(TransportCall.listGameSaves);

        final listing = await h.deviceA.listGame(h.game);

        expect(listing.saves, [state]);
        expect(listing.complete, {RemoteSaveKind.state});
        expect(listing.isComplete(RemoteSaveKind.save), isFalse);
        expect(
          listing.failures[RemoteSaveKind.save]?.reason,
          SaveTransportFailureReason.network,
        );
      });

      test('states that fail leave the saves, and say so', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        await created(h.deviceA, RemoteSaveKind.state, 'Game.state', [2]);
        h.failNext(TransportCall.listGameStates);

        final listing = await h.deviceA.listGame(h.game);

        expect(listing.saves, [save]);
        expect(listing.complete, {RemoteSaveKind.save});
        expect(listing.failures.keys, [RemoteSaveKind.state]);
      });

      test('leaves out unsafe names and kept copies, and its kind is then '
          'incomplete', () async {
        final kept = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        h.plant(h.game, RemoteSaveKind.save, '..', [6]);
        h.plant(h.game, RemoteSaveKind.state, 'Game.state.neosync.bak', [7]);

        final listing = await h.deviceA.listGame(h.game);

        expect(listing.saves, [kept]);
        expect(listing.complete, isEmpty);
        expect(listing.failures, isEmpty);
      });

      test(
        'lists every game\'s saves, and no states, across the library',
        () async {
          final mine = await created(
            h.deviceA,
            RemoteSaveKind.save,
            'Game.srm',
            [1],
          );
          final theirs = await created(
            h.deviceB,
            RemoteSaveKind.save,
            'Other.srm',
            [2],
            game: h.otherGame,
          );
          await created(h.deviceA, RemoteSaveKind.state, 'Game.state', [3]);

          final listing = await h.deviceA.listAllSaves();

          expect(listing.complete, {RemoteSaveKind.save});
          expect(listing.saves, unorderedEquals([mine, theirs]));
          expect(
            listing.saves.map((s) => s.game),
            unorderedEquals([h.game, h.otherGame]),
          );
        },
      );

      test('the library listing leaves out unsafe names, incomplete', () async {
        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
        h.plant(h.otherGame, RemoteSaveKind.save, '..', [2]);

        final listing = await h.deviceA.listAllSaves();

        expect(listing.saves.map((s) => s.name), ['Game.srm']);
        expect(listing.isComplete(RemoteSaveKind.save), isFalse);
      });

      test('a failed list of all saves is a failure, never empty', () async {
        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
        h.failNext(TransportCall.listAllSaves);

        await expectLater(
          h.deviceA.listAllSaves(),
          failsWith(SaveTransportFailureReason.network),
        );
      });
    });

    group('create', () {
      test('a failed create is reported, not thrown', () async {
        h.failNext(TransportCall.create);

        final result = await h.deviceA.create(
          h.game,
          RemoteSaveKind.save,
          await local('Game.srm', [1]),
        );

        expect(result, writeFailed(SaveTransportFailureReason.network));
        expect((await h.deviceA.listGame(h.game)).saves, isEmpty);
      });

      test('a create from a file that is not there fails as local', () async {
        final result = await h.deviceA.create(
          h.game,
          RemoteSaveKind.save,
          File(p.join(tmp.path, 'absent', 'Game.srm')),
        );

        expect(result, writeFailed(SaveTransportFailureReason.localFile));
      });

      for (final kind in RemoteSaveKind.values) {
        test('a create of a ${kind.name} over a name the game already has is '
            'stale, and writes nothing', () async {
          final name = kind == RemoteSaveKind.save ? 'Game.srm' : 'Game.state';
          final byB = await created(h.deviceB, kind, name, [1, 1]);

          final result = await h.deviceA.create(
            h.game,
            kind,
            await local(name, [2]),
          );

          expect(result, isA<SaveWriteStale>());
          expect((result as SaveWriteStale).current, byB);
          expect((await h.deviceA.listGame(h.game)).saves, [byB]);
          expect((await h.deviceA.fetch(byB)).bytes, [1, 1]);
        });
      }

      test('the same name under another game is no clash', () async {
        await created(h.deviceB, RemoteSaveKind.save, 'Game.srm', [1]);

        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          2,
        ], game: h.otherGame);
      });
    });

    group('fetch', () {
      test('fetches back exactly the bytes, with their facts', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
          2,
          3,
        ]);
        final state = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [4, 5],
        );

        for (final s in [
          save,
          state,
          ...(await h.deviceA.listGame(h.game)).saves,
        ]) {
          final fetched = await h.deviceA.fetch(s);
          expect(
            fetched.bytes,
            s.kind == RemoteSaveKind.save ? [1, 2, 3] : [4, 5],
          );
          expect(fetched.save, s);
        }
      });

      test('bytes short of the listed size are damaged', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
          2,
          3,
        ]);
        h.cutShort(save);

        await expectLater(
          h.deviceA.fetch(save),
          failsWith(SaveTransportFailureReason.damaged),
        );
      });

      test('after another device\'s write gives the new bytes only under '
          'their own facts', () async {
        final save = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [1, 1],
        );
        // The same size: only the server's time (or revision) tells.
        final byB = await h.deviceB.update(save, await local('b', [2, 2]));
        expect(byB, isA<SaveWritten>());

        if (h.deviceA.capabilities.hasRevisions) {
          final fetched = await h.deviceA.fetch(save);
          expect(fetched.bytes, [2, 2]);
          expect(fetched.save, (byB as SaveWritten).save);
        } else {
          await expectLater(
            h.deviceA.fetch(save),
            failsWith(SaveTransportFailureReason.stale),
          );
        }
      });

      test('a row deleted meanwhile is not found', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        expect(await h.deviceB.delete(save), isA<SaveDeleted>());

        await expectLater(
          h.deviceA.fetch(save),
          failsWith(SaveTransportFailureReason.notFound),
        );
      });

      test('a failed fetch throws a failure', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        h.failNext(TransportCall.fetch);

        await expectLater(
          h.deviceA.fetch(save),
          failsWith(SaveTransportFailureReason.network),
        );
      });
    });

    group('update', () {
      test('updates from the base it read, and the server moves on', () async {
        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
        final base = (await h.deviceA.listGame(h.game)).saves.single;

        final result = await h.deviceA.update(base, await local('x', [2, 2]));

        expect(result, isA<SaveWritten>());
        final written = (result as SaveWritten).save;
        expect(written.id, base.id);
        expect(written.kind, RemoteSaveKind.save);
        expect(written.name, 'Game.srm');
        expect(written.size, 2);
        expect(written.serverTime!.isAfter(base.serverTime!), isTrue);
        expect(written.hash, md5Of([2, 2]));
        expect((await h.deviceA.listGame(h.game)).saves, [written]);
        expect((await h.deviceA.fetch(written)).bytes, [2, 2]);

        // What a write gives back is a base for the next one.
        final next = await h.deviceA.update(written, await local('x', [3]));
        expect(next, isA<SaveWritten>());
        expect((await h.deviceA.fetch((next as SaveWritten).save)).bytes, [3]);
      });

      for (final kind in RemoteSaveKind.values) {
        test('refuses an update of a ${kind.name} from a base another device '
            'has moved on, giving the current facts', () async {
          await created(h.deviceA, kind, 'Game.x', [1]);
          final baseA = (await h.deviceA.listGame(h.game)).saves.single;
          final baseB = (await h.deviceB.listGame(h.game)).saves.single;
          final byB = await h.deviceB.update(baseB, await local('b', [2]));
          expect(byB, isA<SaveWritten>());

          final result = await h.deviceA.update(baseA, await local('a', [3]));

          expect(result, isA<SaveWriteStale>());
          expect((result as SaveWriteStale).current, (byB as SaveWritten).save);
          expect((await h.deviceA.fetch(result.current)).bytes, [2]);
        });
      }

      test('reports an update of a row deleted meanwhile as missing', () async {
        await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
        final baseA = (await h.deviceA.listGame(h.game)).saves.single;
        final baseB = (await h.deviceB.listGame(h.game)).saves.single;
        expect(await h.deviceB.delete(baseB), isA<SaveDeleted>());

        final result = await h.deviceA.update(baseA, await local('a', [3]));

        expect(result, isA<SaveWriteMissing>());
        expect((await h.deviceA.listGame(h.game)).saves, isEmpty);
      });

      test(
        'a failed update is reported, not thrown, and writes nothing',
        () async {
          await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [1]);
          final base = (await h.deviceA.listGame(h.game)).saves.single;
          h.failNext(TransportCall.update);

          final result = await h.deviceA.update(base, await local('a', [2]));

          expect(result, writeFailed(SaveTransportFailureReason.network));
          expect((await h.deviceA.listGame(h.game)).saves, [base]);
        },
      );
    });

    group('delete', () {
      test('deletes one row and leaves the rest', () async {
        final gone = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        final kept = await created(h.deviceA, RemoteSaveKind.save, 'Game.sav', [
          2,
        ]);
        final state = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [3],
        );

        expect(await h.deviceA.delete(gone), isA<SaveDeleted>());

        expect(
          (await h.deviceA.listGame(h.game)).saves,
          unorderedEquals([kept, state]),
        );
        expect(await h.deviceA.delete(state), isA<SaveDeleted>());
        expect((await h.deviceA.listGame(h.game)).saves, [kept]);
      });

      test('a row already gone is missing', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        expect(await h.deviceB.delete(save), isA<SaveDeleted>());

        expect(await h.deviceA.delete(save), isA<SaveDeleteMissing>());
      });

      test('a row another device moved on is stale, and stays', () async {
        final save = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [1],
        );
        final byB = await h.deviceB.update(save, await local('b', [2]));

        final result = await h.deviceA.delete(save);

        expect(result, isA<SaveDeleteStale>());
        final current = (byB as SaveWritten).save;
        expect((result as SaveDeleteStale).current, current);
        expect((await h.deviceA.listGame(h.game)).saves, [current]);
      });

      test(
        'a failed delete is reported, not thrown, and deletes nothing',
        () async {
          final save = await created(
            h.deviceA,
            RemoteSaveKind.save,
            'Game.srm',
            [1],
          );
          h.failNext(TransportCall.delete);

          final result = await h.deviceA.delete(save);

          expect(
            result,
            isA<SaveDeleteFailed>().having(
              (r) => r.failure.reason,
              'reason',
              SaveTransportFailureReason.network,
            ),
          );
          expect((await h.deviceA.listGame(h.game)).saves, [save]);
        },
      );
    });

    group('in the race window between check and act', () {
      bool atomic() => h.deviceA.capabilities.hasRevisions;

      test('an update over another device\'s write is refused only with '
          'revisions; without, that write is lost', () async {
        final base = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        h.raceBeforeNextWrite(() => h.serverWrite(base, [9]));

        final result = await h.deviceA.update(base, await local('a', [2]));

        final now = (await h.deviceA.listGame(h.game)).saves.single;
        if (atomic()) {
          expect(result, isA<SaveWriteStale>());
          expect((await h.deviceA.fetch(now)).bytes, [9]);
        } else {
          expect(result, isA<SaveWritten>());
          expect((await h.deviceA.fetch(now)).bytes, [2]);
        }
      });

      test('an update of a row deleted then is missing', () async {
        final base = await created(
          h.deviceA,
          RemoteSaveKind.state,
          'Game.state',
          [1],
        );
        h.raceBeforeNextWrite(() => h.serverDelete(base));

        final result = await h.deviceA.update(base, await local('a', [2]));

        expect(result, isA<SaveWriteMissing>());
        expect((await h.deviceA.listGame(h.game)).saves, isEmpty);
      });

      for (final kind in RemoteSaveKind.values) {
        test('a create of a ${kind.name} name another device creates then '
            'does what the server does with a name it holds', () async {
          final name = kind == RemoteSaveKind.save ? 'Game.srm' : 'Game.state';
          h.raceBeforeNextWrite(() => h.serverCreate(h.game, kind, name, [9]));

          final result = await h.deviceA.create(
            h.game,
            kind,
            await local(name, [2]),
          );

          final rows = (await h.deviceA.listGame(h.game)).saves;
          final bytes = [
            for (final r in rows) (await h.deviceA.fetch(r)).bytes.toList(),
          ];
          switch (h.overExisting(kind)) {
            case CreateOverExisting.refuse:
              expect(result, isA<SaveWriteStale>());
              expect(bytes, [
                [9],
              ]);
            case CreateOverExisting.overwrite:
              expect(result, isA<SaveWritten>());
              expect(bytes, [
                [2],
              ]);
            case CreateOverExisting.dated:
              expect(result, isA<SaveWritten>());
              expect(
                bytes,
                unorderedEquals([
                  [9],
                  [2],
                ]),
              );
              expect(rows.map((r) => r.name).toSet(), {name});
          }
        });
      }

      test('a delete over another device\'s write is refused only with '
          'revisions; without, that write goes with the row', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        h.raceBeforeNextWrite(() => h.serverWrite(save, [9]));

        final result = await h.deviceA.delete(save);

        final rows = (await h.deviceA.listGame(h.game)).saves;
        if (atomic()) {
          expect(result, isA<SaveDeleteStale>());
          expect(rows, hasLength(1));
        } else {
          expect(result, isA<SaveDeleted>());
          expect(rows, isEmpty);
        }
      });

      test('a delete of a row deleted then is missing', () async {
        final save = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
          1,
        ]);
        h.raceBeforeNextWrite(() => h.serverDelete(save));

        expect(await h.deviceA.delete(save), isA<SaveDeleteMissing>());
      });
    });

    test('two devices share one server', () async {
      final byA = await created(h.deviceA, RemoteSaveKind.save, 'Game.srm', [
        1,
        1,
      ]);

      final seenByB = (await h.deviceB.listGame(h.game)).saves.single;
      expect(seenByB, byA);
      expect((await h.deviceB.fetch(seenByB)).bytes, [1, 1]);

      final byB = await h.deviceB.update(seenByB, await local('b', [2, 2]));
      expect(byB, isA<SaveWritten>());

      final seenByA = (await h.deviceA.listGame(h.game)).saves.single;
      expect(seenByA, (byB as SaveWritten).save);
      expect((await h.deviceA.fetch(seenByA)).bytes, [2, 2]);
    });
  });
}
