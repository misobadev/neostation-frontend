import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/sync/engine/save_transport.dart';

import 'support/fake_save_transport.dart';

/// The controls and server modes the fake transport gives the engine's tests,
/// beyond the contract it shares with the real transports
/// (`save_transport_contract_test.dart`).
void main() {
  late Directory tmp;
  const game = RommGameRef(1);
  var fileSeq = 0;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('fake_save_transport');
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

  group('a server with revisions', () {
    late FakeSaveServer server;
    late FakeSaveTransport a;
    late FakeSaveTransport b;

    setUp(() {
      server = FakeSaveServer()..addGame(game);
      a = FakeSaveTransport(server, device: 'A');
      b = FakeSaveTransport(server, device: 'B');
    });

    test('moves the revision and the server time on with each write', () async {
      final created = (await a.create(
        game,
        RemoteSaveKind.save,
        await local('G.srm', [1]),
      )) as SaveWritten;
      final updated =
          (await b.update(created.save, await local('x', [2]))) as SaveWritten;

      expect(created.save.revision, 1);
      expect(updated.save.revision, 2);
      expect(
        updated.save.serverTime!.isAfter(created.save.serverTime!),
        isTrue,
      );
      expect(created.save.device, 'A');
      expect(updated.save.device, 'B');
    });

    test('refuses a stale revision alone', () async {
      final row = server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      final base = server.factsOf(row);
      row.revision += 1;

      final result = await a.update(base, await local('x', [2]));

      expect(result, isA<SaveWriteStale>());
      expect((result as SaveWriteStale).current.revision, 2);
      expect(row.bytes, [1]);
    });

    test('compares server times as instants', () async {
      final row = server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      final listed = server.factsOf(row);
      final base = RemoteSave(
        id: listed.id,
        kind: listed.kind,
        name: listed.name,
        size: listed.size,
        serverTime: listed.serverTime!.toLocal(),
        hash: listed.hash,
        revision: listed.revision,
        device: listed.device,
        game: listed.game,
      );

      expect(await a.update(base, await local('x', [2])), isA<SaveWritten>());
    });

    test('checks the base again as it writes, so a write in the race window '
        'is refused', () async {
      final row = server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      final base = server.factsOf(row);
      server.beforeNextWrite = () => server.find(row.kind, row.id)!
        ..bytes = [9]
        ..revision += 1;

      final result = await a.update(base, await local('x', [2]));

      expect(result, isA<SaveWriteStale>());
      expect(row.bytes, [9]);
    });

    test('refuses a create whose name appears in the race window', () async {
      server.beforeNextWrite = () =>
          server.seed(game, RemoteSaveKind.state, 'G.state', [9]);

      final result = await a.create(
        game,
        RemoteSaveKind.state,
        await local('G.state', [1]),
      );

      expect(result, isA<SaveWriteStale>());
      expect(server.rows.single.bytes, [9]);
    });
  });

  group('a RomM-like server', () {
    test('writes over a row changed in the race window, unseen', () async {
      final server = FakeSaveServer(revisions: false)..addGame(game);
      final a = FakeSaveTransport(server, device: 'A');
      final row = server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      final base = server.factsOf(row);
      server.beforeNextWrite = () => row.bytes = [9, 9];

      final result = await a.update(base, await local('x', [2]));

      expect(result, isA<SaveWritten>());
      expect(row.bytes, [2]);
      expect((result as SaveWritten).save.revision, isNull);
    });

    test(
      'can write over states and add versions of saves, as RomM does',
      () async {
        final server = FakeSaveServer(
          revisions: false,
          savesOverExisting: CreateOverExisting.dated,
          statesOverExisting: CreateOverExisting.overwrite,
        )..addGame(game);
        final a = FakeSaveTransport(server, device: 'A');

        for (final (kind, name) in [
          (RemoteSaveKind.save, 'G.srm'),
          (RemoteSaveKind.state, 'G.state'),
        ]) {
          server.beforeNextWrite = () => server.seed(game, kind, name, [9]);
          expect(
            await a.create(game, kind, await local(name, [1])),
            isA<SaveWritten>(),
          );
        }

        expect(server.rows.map((r) => '${r.kind.name}:${r.name}:${r.bytes}'), [
          'save:G.srm:[9]',
          'save:G.srm:[1]',
          'state:G.state:[1]',
        ]);
      },
    );

    test('a create over a name with several versions is stale with the '
        'newest, by time and then id', () async {
      final server = FakeSaveServer(revisions: false)..addGame(game);
      final a = FakeSaveTransport(server, device: 'A');
      final r1 = server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      final r2 = server.seed(game, RemoteSaveKind.save, 'G.srm', [2]);
      final r3 = server.seed(game, RemoteSaveKind.save, 'G.srm', [3]);
      Future<String> staleWith() async {
        final result = await a.create(
          game,
          RemoteSaveKind.save,
          await local('G.srm', [4]),
        );
        return (result as SaveWriteStale).current.id;
      }

      // The newest by time, though not the last created.
      r2.serverTime = r3.serverTime.add(const Duration(seconds: 9));
      expect(await staleWith(), r2.id);

      // A tie in time goes to the higher id.
      r1.serverTime = r2.serverTime;
      expect(await staleWith(), r2.id);
    });

    test('numbers saves and states apart, so they can share an id', () {
      final server = FakeSaveServer(revisions: false);
      final save = server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      final state = server.seed(game, RemoteSaveKind.state, 'G.state', [1]);

      expect(save.id, state.id);
      expect(server.find(RemoteSaveKind.state, state.id), same(state));
    });
  });

  group('the most actionable failure', () {
    SaveTransportFailure of(SaveTransportFailureReason reason) =>
        SaveTransportFailure(reason, reason.name);

    test('is the first, in this order, of the reasons given', () {
      const order = [
        SaveTransportFailureReason.connectionChanged,
        SaveTransportFailureReason.auth,
        SaveTransportFailureReason.quota,
        SaveTransportFailureReason.network,
        SaveTransportFailureReason.notFound,
        SaveTransportFailureReason.server,
        SaveTransportFailureReason.stale,
        SaveTransportFailureReason.damaged,
        SaveTransportFailureReason.localFile,
        SaveTransportFailureReason.other,
      ];
      expect(order.toSet(), SaveTransportFailureReason.values.toSet());
      for (var i = 0; i < order.length; i++) {
        final rest = order.sublist(i).reversed.map(of);
        expect(mostActionable(rest).reason, order[i], reason: order[i].name);
      }
    });
  });

  group('controls', () {
    late FakeSaveServer server;
    late FakeSaveTransport a;
    late FakeSaveTransport b;

    setUp(() {
      server = FakeSaveServer()..addGame(game);
      a = FakeSaveTransport(server, device: 'A');
      b = FakeSaveTransport(server, device: 'B');
    });

    test(
      'a kind over the listing limit is incomplete and holds the limit',
      () async {
        for (var i = 0; i < 3; i++) {
          server.seed(game, RemoteSaveKind.save, 'G$i.srm', [i]);
        }
        server.seed(game, RemoteSaveKind.state, 'G.state', [1]);
        a.listingLimit = 2;

        final listing = await a.listGame(game);
        final all = await a.listAllSaves();

        expect(listing.complete, {RemoteSaveKind.state});
        expect(
          listing.saves
              .where((s) => s.kind == RemoteSaveKind.save)
              .map((s) => s.name),
          ['G0.srm', 'G1.srm'],
        );
        expect(all.complete, isEmpty);
        expect(all.saves, hasLength(2));
      },
    );

    test('a listing within its limit is complete', () async {
      server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      a.listingLimit = 1;

      expect((await a.listGame(game)).isComplete(RemoteSaveKind.save), isTrue);
    });

    test(
      'a failure is injected into one call, once, with its reason',
      () async {
        final row = server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
        final save = server.factsOf(row);
        const auth = SaveTransportFailure(
          SaveTransportFailureReason.auth,
          'no',
        );
        for (final call in TransportCall.values) {
          a.failNext(call, auth);
        }

        Matcher authFailure() => throwsA(
          isA<SaveTransportFailure>().having(
            (f) => f.reason,
            'reason',
            SaveTransportFailureReason.auth,
          ),
        );
        await expectLater(a.listGame(game), authFailure());
        await expectLater(a.listAllSaves(), authFailure());
        await expectLater(a.fetch(save), authFailure());
        expect(
          await a.delete(save),
          isA<SaveDeleteFailed>().having((r) => r.failure, 'failure', auth),
        );
        expect(
          await a.create(game, RemoteSaveKind.save, await local('H.srm', [1])),
          isA<SaveWriteFailed>().having((r) => r.failure, 'failure', auth),
        );
        expect(
          await a.update(save, await local('x', [2])),
          isA<SaveWriteFailed>().having((r) => r.failure, 'failure', auth),
        );

        // Once each, and only on the device it was injected into.
        expect((await a.listGame(game)).saves, [save]);
        expect((await b.listGame(game)).saves, [save]);
        expect((await a.fetch(save)).bytes, [1]);
      },
    );

    test('devices given one failure queue share it', () async {
      final shared = FakeFailures();
      final c = FakeSaveTransport(server, device: 'C', failures: shared);
      final d = FakeSaveTransport(server, device: 'D', failures: shared);
      c.failNext(TransportCall.listAllSaves);

      await expectLater(d.listAllSaves(), throwsA(isA<SaveTransportFailure>()));
      expect(await c.listAllSaves(), isA<RemoteListing>());
    });

    test('a game removed from the server is not found', () async {
      server.seed(game, RemoteSaveKind.save, 'G.srm', [1]);
      server.removeGame(game);

      await expectLater(
        a.listGame(game),
        throwsA(
          isA<SaveTransportFailure>().having(
            (f) => f.reason,
            'reason',
            SaveTransportFailureReason.notFound,
          ),
        ),
      );
      expect(server.rows, isEmpty);
    });

    test('capabilities follow the server', () {
      expect(a.capabilities.hasRevisions, isTrue);
      expect(a.capabilities.hasStateHashes, isTrue);
      final romLike = FakeSaveTransport(
        FakeSaveServer(hashesStates: false, revisions: false),
        device: 'C',
      ).capabilities;
      expect(romLike.hasStateHashes, isFalse);
      expect(romLike.hasRevisions, isFalse);
    });
  });
}
