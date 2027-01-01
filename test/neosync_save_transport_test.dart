import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/sync/engine/neosync_save_transport.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:path/path.dart' as p;

import 'fake_credential_backends.dart';
import 'support/runaway_body.dart';
import 'support/fake_neosync_server.dart';

/// NeoSync's transport against a fake of the live API: how each answer maps,
/// the account it belongs to, the rows it leaves out, and what makes a
/// listing incomplete.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final account = SyncScope.neoSync(FakeNeoSyncServer.userId);
  const place = NeoSyncPlaceRef('save', 'snes', 'retroarch.snes9x');
  const statePlace = NeoSyncPlaceRef('state', 'snes', 'retroarch.snes9x');
  String md5Of(List<int> bytes) => md5.convert(bytes).toString();

  late FakeNeoSyncServer server;
  late SyncScope? signedIn;
  late NeoSyncSaveTransport t;
  late Directory tmp;
  var fileSeq = 0;

  setUp(() async {
    FakeNeoSyncServer.signIn();
    server = FakeNeoSyncServer();
    signedIn = account;
    t = NeoSyncSaveTransport(
      server.serviceFor('A'),
      account: account,
      currentAccount: () async => signedIn,
    );
    tmp = await Directory.systemTemp.createTemp('neosync_transport');
  });

  tearDown(() async {
    CredentialStore.debugReset();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<File> local(String name, List<int> bytes) async {
    final dir = Directory(p.join(tmp.path, '${fileSeq++}'));
    await dir.create();
    final file = File(p.join(dir.path, name));
    await file.writeAsBytes(bytes);
    return file;
  }

  Future<RemoteSave> listedRow(String id, [NeoSyncPlaceRef at = place]) async =>
      (await t.listGame(at)).saves.singleWhere((s) => s.id == id);

  Matcher failure(SaveTransportFailureReason reason) =>
      isA<SaveTransportFailure>().having((f) => f.reason, 'reason', reason);

  Matcher writeFailed(SaveTransportFailureReason reason) =>
      isA<SaveWriteFailed>().having((r) => r.failure.reason, 'reason', reason);

  Matcher deleteFailed(SaveTransportFailureReason reason) =>
      isA<SaveDeleteFailed>().having((r) => r.failure.reason, 'reason', reason);

  test('says what NeoSync can do', () {
    final caps = t.capabilities;
    expect(caps.hasRevisions, isTrue);
    expect(caps.hasStateHashes, isTrue);
    expect(caps.hasQuota, isTrue);
    expect(caps.canDelete, isTrue);
    expect(caps.needsLinking, isFalse);
    expect(caps.knowsGames, isFalse);
    expect(caps.listsKindsApart, isFalse);
    expect(caps.deletesCheckedLikeWrites, isFalse);
  });

  group('listing', () {
    test('asks once, unpaged, for the place\'s system and emulator, and '
        'keeps the place exactly', () async {
      server.seed(place, 'snes9x/Game.srm', [1]);
      server.seed(statePlace, 'snes9x/Game.state', [2]);
      server.seed(
        const NeoSyncPlaceRef('shared', 'snes', 'retroarch.snes9x'),
        'snes9x/Card.mcd',
        [3],
      );
      server.seed(
        const NeoSyncPlaceRef('save', 'snes', 'other.emu'),
        'other/Game.srm',
        [4],
      );
      server.seed(const NeoSyncPlaceRef('save', 'snes'), 'flat/Game.srm', [5]);

      final listing = await t.listGame(place);

      expect(listing.saves.map((s) => s.pathHint), ['snes9x/Game.srm']);
      expect(listing.complete, {RemoteSaveKind.save, RemoteSaveKind.state});
      expect(
        server.requests.where((r) => r == 'GET /api/v2/files'),
        hasLength(1),
      );

      final noEmulator = await t.listGame(
        const NeoSyncPlaceRef('save', 'snes'),
      );
      expect(noEmulator.saves.map((s) => s.pathHint), ['flat/Game.srm']);
      expect(
        noEmulator.saves.single.game,
        const NeoSyncPlaceRef('save', 'snes'),
      );
    });

    test('gives each row its facts', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2, 3]);

      final save = (await t.listGame(place)).saves.single;

      expect(save.id, row.id);
      expect(save.kind, RemoteSaveKind.save);
      expect(save.name, 'Game.srm');
      expect(save.pathHint, 'snes9x/Game.srm');
      expect(save.size, 3);
      expect(save.hash, md5Of([1, 2, 3]));
      expect(save.revision, 1);
      expect(save.serverTime, row.contentUpdatedAt);
      expect(save.game, place);
      expect(save.device, isNull);
      final state = server.seed(statePlace, 'snes9x/Game.state', [4]);
      expect(
        (await listedRow(state.id, statePlace)).kind,
        RemoteSaveKind.state,
      );
    });

    test('a row without content_md5 (from before revisions) takes its '
        'file_hash, in lower case', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [7], legacy: true);
      server.rewriteNextListing = (envelope) {
        final rowJson = (envelope['files'] as List).single as Map;
        expect(rowJson.containsKey('content_md5'), isFalse);
        rowJson['file_hash'] = (rowJson['file_hash'] as String).toUpperCase();
        return envelope;
      };

      expect((await listedRow(row.id)).hash, md5Of([7]));
    });

    test('content_md5 wins over file_hash, in lower case', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [7]);
      server.rewriteNextListing = (envelope) {
        final rowJson = (envelope['files'] as List).single as Map;
        rowJson['file_hash'] = md5Of([8]);
        rowJson['content_md5'] = md5Of([7]).toUpperCase();
        return envelope;
      };

      expect((await listedRow(row.id)).hash, md5Of([7]));
    });

    test('reads the device that last wrote, when the row names it', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [7]);
      server.rewriteNextListing = (envelope) {
        ((envelope['files'] as List).single as Map)['updated_by_device'] = {
          'id': 'dev-9',
          'name': 'Deck',
        };
        return envelope;
      };

      final listed = await listedRow(row.id);
      expect(listed.device, 'dev-9');
      expect(listed.deviceName, 'Deck');
      // Shown to the player only: a log says which row, not whose device.
      expect('$listed', isNot(contains('Deck')));
      // A download names its version's own writer.
      server.rewriteNextDownload = (answer) {
        (answer['metadata'] as Map)['updated_by_device'] = {
          'id': 'dev-3',
          'name': 'Phone',
        };
        return answer;
      };
      final fetched = (await t.fetch(listed)).save;
      expect((fetched.device, fetched.deviceName), ('dev-3', 'Phone'));
    });

    test('tells rows apart by their device\'s name too', () async {
      server.seed(place, 'snes9x/Game.srm', [7]);
      Future<RemoteSave> named(String name) async {
        server.rewriteNextListing = (envelope) {
          ((envelope['files'] as List).single as Map)['updated_by_device'] = {
            'id': 'dev-9',
            'name': name,
          };
          return envelope;
        };
        return (await t.listGame(place)).saves.single;
      }

      final deck = await named('Deck');
      expect(await named('Deck'), deck);
      expect((await named('Deck')).hashCode, deck.hashCode);
      final renamed = await named('Phone');
      expect(renamed, isNot(deck));
      expect(renamed.hashCode, isNot(deck.hashCode));
      // Its bytes are as they were.
      expect(renamed.movedOnFrom(deck), isFalse);
    });

    test('gives a device\'s name on one short line, or none', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [7]);
      Future<String?> named(Object? device) async {
        server.rewriteNextListing = (envelope) {
          ((envelope['files'] as List).single as Map)['updated_by_device'] =
              device;
          return envelope;
        };
        return (await listedRow(row.id)).deviceName;
      }

      Future<String?> of(Object? name) => named({'id': 'dev-9', 'name': name});
      expect(await of('  My\r\n\tDeck \u2028 two '), 'My Deck two');
      // Would turn the text after it around.
      expect(await of('\u202eDeck\u2066'), 'Deck');
      expect(await of('\u200bDe\u2060ck\u200f\ufeff'), 'Deck');
      // Joiners are part of some scripts and emoji.
      expect(await of('A\u200cB\u200dC'), 'A\u200cB\u200dC');
      expect(await of('x' * 40), 'x' * 40);
      expect(await of('x' * 41), '${'x' * 39}…');
      expect(await of('🎮' * 5000), '${'🎮' * 39}…');
      for (final none in [
        null,
        '',
        ' \n ',
        '\u202e',
        '\u200b\u2060',
        '\u200d \u200c\ufe0f',
        7,
        <String>[],
      ]) {
        expect(await of(none), isNull, reason: '$none');
      }
      expect(await named('Deck'), isNull);
      expect(await named(null), isNull);
    });

    test('reads times with four to six fractional digits', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [7]);
      server.rewriteNextListing = (envelope) {
        ((envelope['files'] as List).single as Map)['content_updated_at'] =
            '2026-12-09T10:00:00.1234Z';
        return envelope;
      };

      expect(
        (await listedRow(row.id)).serverTime,
        DateTime.utc(2026, 12, 9, 10, 0, 0, 123, 400),
      );
    });

    /// Lists [place] after [change] edits its one row, and returns the
    /// listing.
    Future<RemoteListing> withRow(void Function(Map row) change) async {
      server.seed(place, 'snes9x/Game.srm', [1]);
      server.rewriteNextListing = (envelope) {
        change((envelope['files'] as List).single as Map);
        return envelope;
      };
      return t.listGame(place);
    }

    void leftOut(String what, void Function(Map row) change) {
      test('leaves out a row with $what, and is then incomplete', () async {
        final listing = await withRow(change);
        expect(listing.saves, isEmpty);
        expect(listing.complete, isEmpty);
      });
    }

    leftOut('a revision given as a string', (r) => r['revision'] = '2');
    leftOut('a null revision', (r) => r['revision'] = null);
    leftOut('no revision', (r) => r.remove('revision'));
    leftOut('a revision of 0', (r) => r['revision'] = 0);
    leftOut('an id that is not a uuid', (r) => r['id'] = '../etc');
    leftOut('a size given as a string', (r) => r['file_size'] = '1');
    leftOut('an unknown type', (r) => r['type'] = 'backup');
    leftOut('a content_md5 that is not an MD5', (r) => r['content_md5'] = 'x');
    leftOut('a time that is not one', (r) => r['content_updated_at'] = 'soon');
    leftOut('a path that walks up', (r) => r['file_path'] = 'a/../Game.srm');
    leftOut('a path of dots', (r) => r['file_path'] = '..');
    leftOut('an absolute path', (r) => r['file_path'] = '/etc/Game.srm');
    leftOut('a drive path', (r) => r['file_path'] = 'C:Game.srm');
    leftOut('a backslash', (r) => r['file_path'] = 'a\\Game.srm');
    leftOut('an empty path', (r) => r['file_path'] = '');
    leftOut('a path ending in a slash', (r) => r['file_path'] = 'snes9x/');

    // NEO-343: a kept copy is never a save, so leaving it out hides nothing
    // the engine looks for, and the listing stays complete.
    void keptOut(String what, void Function(Map row) change) {
      test('leaves out a kept copy in $what, and is still complete', () async {
        final listing = await withRow(change);
        expect(listing.saves, isEmpty);
        expect(listing.complete, {RemoteSaveKind.save, RemoteSaveKind.state});
      });
    }

    keptOut('its path', (r) => r['file_path'] = 'snes9x/Game.srm.neosync.bak');
    // Only the row's own path makes it a kept copy at no cost: a save's path
    // with a kept copy's other name may yet be a save.
    leftOut(
      'a save\'s path but a kept copy\'s file name',
      (r) => r['file_name'] = 'Game.srm.neosync.bak',
    );
    leftOut(
      'a save\'s path but a kept copy\'s original name',
      (r) => r['original_name'] = 'Game.srm.neosync.bak',
    );

    leftOut(
      'a kept copy\'s name on an unsafe path',
      (r) => r['file_path'] = '../Game.srm.neosync.bak',
    );
    leftOut('a kept copy\'s name and an id that is not a uuid', (r) {
      r['file_path'] = 'snes9x/Game.srm.neosync.bak';
      r['id'] = 'not-a-uuid';
    });

    test('a kept copy beside a row that can\'t be read: incomplete', () async {
      server.seed(place, 'snes9x/Game.srm', [1]);
      server.seed(place, 'snes9x/Game.srm.neosync.bak', [2]);
      server.seed(place, 'snes9x/Game.sav', [3]);
      server.rewriteNextListing = (envelope) {
        final files = envelope['files'] as List;
        (files.firstWhere((f) => (f as Map)['file_path'] == 'snes9x/Game.sav')
                as Map)['revision'] =
            '2';
        return envelope;
      };

      final listing = await t.listGame(place);

      expect(listing.saves.map((s) => s.name), ['Game.srm']);
      expect(listing.complete, isEmpty);
    });

    test('a kept copy beside saves: the saves, complete', () async {
      server.seed(place, 'snes9x/Game.srm', [1]);
      server.seed(place, 'snes9x/Game.srm.neosync.bak', [2]);

      final listing = await t.listGame(place);

      expect(listing.saves.map((s) => s.name), ['Game.srm']);
      expect(listing.complete, {RemoteSaveKind.save, RemoteSaveKind.state});
    });

    test('a null content_md5 falls back to file_hash', () async {
      final listing = await withRow((r) => r['content_md5'] = null);
      expect(listing.saves.single.hash, md5Of([1]));
      expect(listing.complete, hasLength(2));
    });

    test(
      'without the new fields a row reads, with no time or device',
      () async {
        final listing = await withRow((r) {
          r.remove('content_md5');
          r.remove('content_updated_at');
          r.remove('updated_by_device');
        });
        expect(listing.saves.single.serverTime, isNull);
        expect(listing.saves.single.hash, md5Of([1]));
        expect(listing.complete, hasLength(2));
      },
    );

    for (final (what, change)
        in <(String, void Function(Map<String, Object?>))>[
          (
            'an id listed twice',
            (e) {
              final files = e['files'] as List;
              files.add(files.first);
              e['total'] = files.length;
            },
          ),
          ('fewer rows than its total', (e) => e['total'] = 3),
          ('more rows than its total', (e) => e['total'] = 1),
          ('no total', (e) => e.remove('total')),
          ('a total given as a string', (e) => e['total'] = '2'),
          (
            'a row that is not an object',
            (e) {
              (e['files'] as List).add('row');
              e['total'] = 3;
            },
          ),
        ]) {
      test(
        'a listing with $what is incomplete, never short and complete',
        () async {
          server.seed(place, 'snes9x/Game.srm', [1]);
          server.seed(place, 'snes9x/Game.sav', [2]);
          server.rewriteNextListing = (envelope) {
            change(envelope);
            return envelope;
          };

          final listing = await t.listGame(place);

          expect(listing.complete, isEmpty);
          expect(listing.saves.map((s) => s.name).toSet(), {
            'Game.srm',
            'Game.sav',
          });
          expect(listing.saves, hasLength(2));
        },
      );
    }

    test('the library listing is incomplete on a short total too', () async {
      server.seed(place, 'snes9x/Game.srm', [1]);
      server.rewriteNextListing = (envelope) => envelope..['total'] = 2;

      expect((await t.listAllSaves()).complete, isEmpty);
    });

    for (final (what, answer, reason) in [
      (
        '401',
        const FakeNeoSyncFault.answer(401, {'error': 'no'}),
        SaveTransportFailureReason.auth,
      ),
      (
        '500',
        const FakeNeoSyncFault.answer(500, {'error': 'boom'}),
        SaveTransportFailureReason.server,
      ),
      (
        'a page that is not JSON',
        const FakeNeoSyncFault.answer(200, null),
        SaveTransportFailureReason.server,
      ),
      (
        'no files',
        const FakeNeoSyncFault.answer(200, {'total': 0}),
        SaveTransportFailureReason.server,
      ),
      (
        'no answer',
        const FakeNeoSyncFault.network(),
        SaveTransportFailureReason.network,
      ),
    ]) {
      test('a listing answered with $what fails', () async {
        server.failNext('list', answer);
        await expectLater(t.listGame(place), throwsA(failure(reason)));
      });
    }

    test('signed out (no token) fails as auth, with nothing sent', () async {
      CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
      await expectLater(
        t.listAllSaves(),
        throwsA(failure(SaveTransportFailureReason.auth)),
      );
      expect(server.requests, isEmpty);
    });
  });

  group('the account', () {
    test('another account signed in: every call fails as changed, with '
        'nothing sent', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.requests.clear();
      signedIn = SyncScope.neoSync('someone-else');
      const changed = SaveTransportFailureReason.connectionChanged;

      await expectLater(t.listGame(place), throwsA(failure(changed)));
      await expectLater(t.listAllSaves(), throwsA(failure(changed)));
      await expectLater(t.fetch(save), throwsA(failure(changed)));
      expect(
        await t.create(place, RemoteSaveKind.save, await local('New.srm', [1])),
        writeFailed(changed),
      );
      expect(await t.update(save, await local('x', [2])), writeFailed(changed));
      expect(await t.delete(save), deleteFailed(changed));
      expect(server.requests, isEmpty);
    });

    test('nobody signed in fails as auth, with nothing sent', () async {
      signedIn = null;
      await expectLater(
        t.listGame(place),
        throwsA(failure(SaveTransportFailureReason.auth)),
      );
      expect(
        await t.create(place, RemoteSaveKind.save, await local('New.srm', [1])),
        writeFailed(SaveTransportFailureReason.auth),
      );
      expect(server.requests, isEmpty);
    });

    test('an account that can\'t be told fails as auth', () async {
      final unsure = NeoSyncSaveTransport(
        server.serviceFor('A'),
        account: account,
        currentAccount: () async => throw StateError('keyring'),
      );
      await expectLater(
        unsure.listAllSaves(),
        throwsA(failure(SaveTransportFailureReason.auth)),
      );
      expect(server.requests, isEmpty);
    });

    test('an account changed during an upload fails it as changed', () async {
      server.beforeNextWrite = () =>
          signedIn = SyncScope.neoSync('someone-else');

      final result = await t.create(
        place,
        RemoteSaveKind.save,
        await local('New.srm', [1]),
        pathHint: 'snes9x/New.srm',
      );

      expect(result, writeFailed(SaveTransportFailureReason.connectionChanged));
    });

    test('an account changed during a download that sends too much fails '
        'it as changed', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
      final save = await listedRow(row.id);
      row.servedBytes = [1, 2, 3];
      server.afterNextDownloadNamed = () =>
          signedIn = SyncScope.neoSync('someone-else');

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.connectionChanged)),
      );
    });

    test('is made for the account signed in, with the limit given', () async {
      final made = await NeoSyncSaveTransport.forCurrentAccount(
        server.serviceFor('A'),
        () async => account,
        maxFetchBytes: 7,
      );
      final byDefault = await NeoSyncSaveTransport.forCurrentAccount(
        server.serviceFor('A'),
        () async => account,
      );

      expect(made?.maxFetchBytes, 7);
      expect(byDefault?.maxFetchBytes, defaultMaxFetchBytes);
    });

    test('is made for the account signed in, or none', () async {
      final svc = server.serviceFor('A');
      expect(
        (await NeoSyncSaveTransport.forCurrentAccount(
          svc,
          () async => account,
        ))?.account,
        account,
      );
      expect(
        await NeoSyncSaveTransport.forCurrentAccount(svc, () async => null),
        isNull,
      );
      expect(
        await NeoSyncSaveTransport.forCurrentAccount(
          svc,
          () async => throw StateError('x'),
        ),
        isNull,
      );
    });
  });

  group('create', () {
    /// The fields an upload of [bytes] at [path] from [base] sends, in
    /// order, as today's sync sends them.
    List<(String, String)> fields({
      required String path,
      required String type,
      required String gameName,
      required List<int> bytes,
      required int modified,
      String? system = 'snes',
      String? emulator = 'retroarch.snes9x',
      String? gameHash,
      required bool isState,
      String? scope,
      required int base,
    }) => [
      ('file_path', path),
      ('type', type),
      ('game_name', gameName),
      ('file_hash', md5Of(bytes)),
      ('file_size', '${bytes.length}'),
      ('file_modified_at_timestamp', '$modified'),
      if (system != null) ('system_id', system),
      if (emulator != null) ('emulator_id', emulator),
      if (gameHash != null) ('game_hash', gameHash),
      ('is_state', '$isState'),
      if (scope != null) ('scope', scope),
      ('base_revision', '$base'),
    ];

    Future<int> modifiedOf(File file) async =>
        (await file.lastModified()).millisecondsSinceEpoch;

    test('sends today\'s fields, from revision 0, with the game it was '
        'given', () async {
      final file = await local('Game.state', [1, 2]);
      final result = await t.create(
        statePlace,
        RemoteSaveKind.state,
        file,
        pathHint: 'snes9x/Game.state',
        metadata: const SaveCreateMetadata(
          gameName: 'Game',
          gameHash: 'abc',
          scope: 'game',
        ),
      );

      expect(result, isA<SaveWritten>());
      final row = server.rows.values.single;
      expect(row.place, statePlace);
      expect(server.uploads.single, [
        ...fields(
          path: 'snes9x/Game.state',
          type: 'state',
          gameName: 'Game',
          bytes: [1, 2],
          modified: await modifiedOf(file),
          gameHash: 'abc',
          isState: true,
          scope: 'game',
          base: 0,
        ),
      ]);
      final written = (result as SaveWritten).save;
      expect(written, await listedRow(row.id, statePlace));
    });

    for (final (scope, givenScope) in [
      ('save', 'game'),
      ('save', null),
      ('shared', 'shared'),
      ('custom', null),
    ]) {
      test('a create at a $scope place sends the scope it was given '
          '(${givenScope ?? 'none'}), and an empty game name when it has '
          'none', () async {
        final file = await local('Game.srm', [3]);
        final at = NeoSyncPlaceRef(scope, 'ps2', 'pcsx2');

        expect(
          await t.create(
            at,
            RemoteSaveKind.save,
            file,
            pathHint: 'p/Game.srm',
            metadata: SaveCreateMetadata(scope: givenScope),
          ),
          isA<SaveWritten>(),
        );

        expect(server.uploads.single, [
          ...fields(
            path: 'p/Game.srm',
            type: scope,
            gameName: '',
            bytes: [3],
            modified: await modifiedOf(file),
            system: 'ps2',
            emulator: 'pcsx2',
            isState: false,
            scope: givenScope,
            base: 0,
          ),
        ]);
      });
    }

    test(
      'an empty emulator is no emulator: none is asked for or sent',
      () async {
        const empty = NeoSyncPlaceRef('save', 'snes', '');
        server.seed(const NeoSyncPlaceRef('save', 'snes'), 'flat/Old.srm', [1]);

        final listing = await t.listGame(empty);
        expect(listing.saves.map((s) => s.name), ['Old.srm']);
        expect(server.listings.single, {'system': 'snes'});

        final file = await local('Game.srm', [2]);
        final result = await t.create(
          empty,
          RemoteSaveKind.save,
          file,
          pathHint: 'flat/Game.srm',
        );
        expect(result, isA<SaveWritten>());
        expect(
          (result as SaveWritten).save.game,
          const NeoSyncPlaceRef('save', 'snes'),
        );
        expect(server.uploads.single, [
          ...fields(
            path: 'flat/Game.srm',
            type: 'save',
            gameName: '',
            bytes: [2],
            modified: await modifiedOf(file),
            emulator: null,
            isState: false,
            base: 0,
          ),
        ]);
      },
    );

    for (final (what, name, hint) in [
      (
        'a kept copy\'s path',
        'Game.srm.neosync.bak',
        'snes9x/Game.srm.neosync.bak',
      ),
      ('a kept copy\'s name, with no path', 'Game.srm.neosync.bak', null),
    ]) {
      test('a create at $what is refused, with nothing sent', () async {
        expect(
          await t.create(
            place,
            RemoteSaveKind.save,
            await local(name, [1]),
            pathHint: hint,
          ),
          writeFailed(SaveTransportFailureReason.other),
        );
        expect(server.requests, isEmpty);
      });
    }

    test('a kind the place doesn\'t hold fails, with nothing sent', () async {
      expect(
        await t.create(
          place,
          RemoteSaveKind.state,
          await local('Game.state', [1]),
        ),
        writeFailed(SaveTransportFailureReason.other),
      );
      expect(
        await t.create(
          statePlace,
          RemoteSaveKind.save,
          await local('Game.srm', [1]),
        ),
        writeFailed(SaveTransportFailureReason.other),
      );
      expect(server.requests, isEmpty);
    });

    for (final hint in [
      '../Game.srm',
      '/abs/Game.srm',
      'a\\Game.srm',
      'snes9x/Other.srm',
      'C:Game.srm',
    ]) {
      test('the path hint "$hint" is refused, with nothing sent', () async {
        expect(
          await t.create(
            place,
            RemoteSaveKind.save,
            await local('Game.srm', [1]),
            pathHint: hint,
          ),
          writeFailed(SaveTransportFailureReason.other),
        );
        expect(server.requests, isEmpty);
      });
    }

    test('a place of no use to NeoSync fails cleanly', () async {
      expect(
        await t.create(
          const SharedSystemRef('ps2'),
          RemoteSaveKind.save,
          await local('a', [1]),
        ),
        writeFailed(SaveTransportFailureReason.other),
      );
      expect(
        await t.create(
          const NeoSyncPlaceRef('backup', 'snes'),
          RemoteSaveKind.save,
          await local('a', [1]),
        ),
        writeFailed(SaveTransportFailureReason.other),
      );
      await expectLater(
        t.listGame(const SharedSystemRef('ps2')),
        throwsA(failure(SaveTransportFailureReason.other)),
      );
    });
  });

  group('what an upload\'s answer means', () {
    late RemoteSave base;

    setUp(() async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      base = await listedRow(row.id);
    });

    Future<SaveWriteResult> update([List<int> bytes = const [2]]) async =>
        t.update(base, await local('Game.srm', bytes));

    Future<SaveWriteResult> createAgain() async => t.create(
      place,
      RemoteSaveKind.save,
      await local('Game.srm', [3]),
      pathHint: 'snes9x/Game.srm',
    );

    test('200 written: written, with the row the server holds now', () async {
      final result = await update();
      expect(result, isA<SaveWritten>());
      final written = (result as SaveWritten).save;
      expect(written.revision, 2);
      expect(written.hash, md5Of([2]));
      expect(written, await listedRow(base.id));
    });

    test('200 unchanged: an update is written, a create is stale', () async {
      expect(await update([1]), isA<SaveWritten>());
      server.rewriteNextUpload = (a) => a..['result'] = 'unchanged';
      final again = await t.create(
        const NeoSyncPlaceRef('save', 'snes', 'retroarch.snes9x'),
        RemoteSaveKind.save,
        await local('New.srm', [5]),
        pathHint: 'snes9x/New.srm',
      );
      expect(again, isA<SaveWriteStale>());
    });

    test('200 skipped_remote_newer: stale, with the row kept', () async {
      server.rewriteNextUpload = (a) => a..['result'] = 'skipped_remote_newer';
      expect(await update(), isA<SaveWriteStale>());
    });

    for (final key in ['result', 'revision']) {
      test('200 without $key: a server failure', () async {
        server.rewriteNextUpload = (a) => a..remove(key);
        expect(await update(), writeFailed(SaveTransportFailureReason.server));
      });
    }

    test('200 without metadata: the row is read from a listing', () async {
      server.rewriteNextUpload = (a) => a..remove('metadata');
      final result = await update();
      expect((result as SaveWritten).save, await listedRow(base.id));
    });

    test(
      '409 stale: stale, with the current row from a fresh listing',
      () async {
        server.beforeNextWrite = () => server.write(base.id, [9]);
        final result = await update();
        expect(result, isA<SaveWriteStale>());
        expect((result as SaveWriteStale).current, await listedRow(base.id));
        expect(result.current.revision, 2);
      },
    );

    test('409 stale on a create: stale, with the row at the path', () async {
      final result = await createAgain();
      expect((result as SaveWriteStale).current, base);
    });

    test('409 stale whose row then went: an update is missing, a create '
        'fails as stale', () async {
      // Empties the next two listings: the place's, then the account's.
      void goneFromListings() => server.rewriteNextListing = (e) {
        server.rewriteNextListing = (e) => e
          ..['files'] = []
          ..['total'] = 0;
        return e
          ..['files'] = []
          ..['total'] = 0;
      };
      // The listings after the refusal, not the one before the upload.
      server.beforeNextWrite = () {
        server.write(base.id, [9]);
        goneFromListings();
      };
      expect(await update(), isA<SaveWriteMissing>());
      expect(server.uploads, hasLength(1));

      goneFromListings();
      expect(
        await createAgain(),
        writeFailed(SaveTransportFailureReason.stale),
      );
    });

    test('409 stale naming no row: a server failure', () async {
      server.failNext(
        'upload',
        const FakeNeoSyncFault.answer(409, {
          'error': 'conflict',
          'reason': 'stale',
          'current': null,
        }),
      );
      expect(await update(), writeFailed(SaveTransportFailureReason.server));
    });

    test(
      '409 missing: an update is missing; a create is a server failure',
      () async {
        server.beforeNextWrite = () => server.rows.remove(base.id);
        expect(await update(), isA<SaveWriteMissing>());
        server.failNext(
          'upload',
          const FakeNeoSyncFault.answer(409, {
            'error': 'conflict',
            'reason': 'missing',
            'current': null,
          }),
        );
        expect(
          await createAgain(),
          writeFailed(SaveTransportFailureReason.server),
        );
      },
    );

    test('422: damaged, and the row is unchanged', () async {
      server.failNext(
        'upload',
        FakeNeoSyncFault.answer(422, {
          'error': 'hash_mismatch',
          'content_md5': md5Of([0]),
        }),
      );
      expect(await update(), writeFailed(SaveTransportFailureReason.damaged));
      expect(await listedRow(base.id), base);
    });

    test('a full account (413 with "quota"): quota', () async {
      server.quotaFull = true;
      expect(await update(), writeFailed(SaveTransportFailureReason.quota));
    });

    test('507: quota', () async {
      server.failNext(
        'upload',
        const FakeNeoSyncFault.answer(507, {'error': 'insufficient storage'}),
      );
      expect(await update(), writeFailed(SaveTransportFailureReason.quota));
    });

    for (final (status, reason) in [
      (401, SaveTransportFailureReason.auth),
      (403, SaveTransportFailureReason.auth),
      (500, SaveTransportFailureReason.server),
      (400, SaveTransportFailureReason.server),
    ]) {
      test('$status: ${reason.name}', () async {
        server.failNext(
          'upload',
          FakeNeoSyncFault.answer(status, {'error': 'no'}),
        );
        expect(await update(), writeFailed(reason));
      });
    }

    test('no answer: network', () async {
      server.failNext('upload', const FakeNeoSyncFault.network());
      expect(await update(), writeFailed(SaveTransportFailureReason.network));
    });

    test('no token at upload time: auth, with no upload sent', () async {
      final before = server.requests.length;
      server.rewriteNextListing = (e) {
        CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
        return e;
      };
      expect(await update(), writeFailed(SaveTransportFailureReason.auth));
      expect(server.requests.skip(before), ['GET /api/v2/files']);
    });

    test('an update sends the game\'s name and hash again, from the '
        'revision of its base', () async {
      server.rows[base.id]!
        ..gameName = 'Super Game'
        ..gameHash = 'ra-hash';
      final file = await local('Game.srm', [2]);
      final result = await t.update(base, file);
      expect(result, isA<SaveWritten>());
      expect(server.uploads.single, [
        ('file_path', 'snes9x/Game.srm'),
        ('type', 'save'),
        ('game_name', 'Super Game'),
        ('file_hash', md5Of([2])),
        ('file_size', '1'),
        (
          'file_modified_at_timestamp',
          '${(await file.lastModified()).millisecondsSinceEpoch}',
        ),
        ('system_id', 'snes'),
        ('emulator_id', 'retroarch.snes9x'),
        ('game_hash', 'ra-hash'),
        ('is_state', 'false'),
        // A listing doesn't say a row's scope, so an update sends none.
        ('base_revision', '1'),
      ]);
    });

    test('an update of a row with no game name sends an empty one', () async {
      server.rows[base.id]!.gameName = '';
      expect(await update(), isA<SaveWritten>());
      expect(server.uploads.single[2], ('game_name', ''));
    });

    test('a row deleted and made again at its path, at the base\'s '
        'revision, is never reported written over', () async {
      String? again;
      server.beforeNextWrite = () {
        server.rows.remove(base.id);
        again = server.seed(place, 'snes9x/Game.srm', [8]).id;
      };

      final result = await update();

      expect(again, isNot(base.id));
      expect(result, isA<SaveWriteStale>());
      expect((result as SaveWriteStale).current.id, again);
      expect(result.wroteOver, isTrue);
      expect(result, isNot(isA<SaveWritten>()));
    });

    test('a write whose row does not hold the bytes sent is never reported '
        'written', () async {
      server.rewriteNextUpload = (a) {
        (a['metadata'] as Map)['content_md5'] = md5Of([0]);
        return a..['content_md5'] = md5Of([0]);
      };
      final first = await update();
      expect(first, isA<SaveWriteStale>());
      expect((first as SaveWriteStale).wroteOver, isFalse);

      server.rewriteNextUpload = (a) => a..['content_md5'] = md5Of([0]);
      final second = await update([4]);
      expect(second, isA<SaveWriteStale>());
      expect((second as SaveWriteStale).wroteOver, isFalse);
    });

    test('a write refused as stale before anything is sent never says it '
        'went over another row', () async {
      server.write(base.id, [9]);
      final result = await update();
      expect(result, isA<SaveWriteStale>());
      expect((result as SaveWriteStale).wroteOver, isFalse);
    });

    test('a 409 stale is looked up at the base\'s own place', () async {
      server.listings.clear();
      server.beforeNextWrite = () => server.write(base.id, [9]);
      expect(await update(), isA<SaveWriteStale>());
      expect(server.listings, [
        {'system': 'snes', 'emulator': 'retroarch.snes9x'},
        {'system': 'snes', 'emulator': 'retroarch.snes9x'},
      ]);
    });

    test('a create whose path is held at another place finds that row '
        'across the account', () async {
      final elsewhere = server.seed(
        const NeoSyncPlaceRef('save', 'gba', 'retroarch.mgba'),
        'snes9x/Taken.srm',
        [1],
      );
      server.listings.clear();
      final result = await t.create(
        place,
        RemoteSaveKind.save,
        await local('Taken.srm', [2]),
        pathHint: 'snes9x/Taken.srm',
      );
      expect((result as SaveWriteStale).current.id, elsewhere.id);
      expect(server.listings, [
        {'system': 'snes', 'emulator': 'retroarch.snes9x'},
        <String, String>{},
      ]);
    });

    test(
      'an update of a base without a revision fails, with nothing sent',
      () async {
        server.requests.clear();
        final noRevision = RemoteSave(
          id: base.id,
          kind: base.kind,
          name: base.name,
          size: base.size,
          pathHint: base.pathHint,
          game: base.game,
        );
        expect(
          await t.update(noRevision, await local('Game.srm', [2])),
          writeFailed(SaveTransportFailureReason.other),
        );
        expect(server.requests, isEmpty);
      },
    );

    test(
      'an update the place no longer lists in full can\'t tell, and fails',
      () async {
        server.rewriteNextListing = (e) => e
          ..['files'] = []
          ..['total'] = 1;
        expect(await update(), writeFailed(SaveTransportFailureReason.server));
      },
    );
  });

  group('fetch', () {
    test('gives the bytes, under the facts the download names', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
      final save = await listedRow(row.id);

      final fetched = await t.fetch(save);

      expect(fetched.bytes, [1, 2]);
      expect(fetched.save, save);
    });

    test('bytes that are not the ones named are damaged', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
      final save = await listedRow(row.id);
      row.servedBytes = [9, 9];

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.damaged)),
      );
    });

    test(
      'a row rewritten between the download and its bytes is damaged',
      () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
        final save = await listedRow(row.id);
        server.afterNextDownloadNamed = () => row.bytes = [3, 4];

        await expectLater(
          t.fetch(save),
          throwsA(failure(SaveTransportFailureReason.damaged)),
        );
      },
    );

    test(
      'a row from before revisions is checked against its file_hash',
      () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2], legacy: true);
        final save = await listedRow(row.id);
        expect(save.hash, md5Of([1, 2]));

        final fetched = await t.fetch(save);
        expect(fetched.bytes, [1, 2]);
        expect(fetched.save.hash, md5Of([1, 2]));
        expect(fetched.save.revision, 1);
      },
    );

    test('a row from before revisions whose bytes are not its file_hash, at '
        'the same size, is damaged', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2], legacy: true);
      final save = await listedRow(row.id);
      row.servedBytes = [7, 7];

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.damaged)),
      );
    });

    test('a row the download names by a content_md5 only in its metadata '
        'is checked against that', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
      final save = await listedRow(row.id);
      row.servedBytes = [7, 7];
      server.rewriteNextDownload = (a) => a..remove('content_md5');

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.damaged)),
      );
    });

    test('a download whose two MD5s differ is a server failure', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
      final save = await listedRow(row.id);
      server.rewriteNextDownload = (a) => a..['content_md5'] = md5Of([3, 3]);

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.server)),
      );
    });

    test('a row with no hash at all has its bytes\' hash taken', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2], legacy: true);
      server.rewriteNextListing = (e) {
        ((e['files'] as List).single as Map).remove('file_hash');
        return e;
      };
      final save = await listedRow(row.id);
      expect(save.hash, isNull);
      server.rewriteNextDownload = (a) {
        (a['metadata'] as Map).remove('file_hash');
        return a;
      };

      final fetched = await t.fetch(save);
      expect(fetched.save.hash, md5Of([1, 2]));
    });

    group('reads no more than', () {
      /// A transport that reads no more than [maxFetchBytes] of one row.
      NeoSyncSaveTransport capped(int maxFetchBytes) => NeoSyncSaveTransport(
        server.serviceFor('A'),
        account: account,
        currentAccount: () async => signedIn,
        maxFetchBytes: maxFetchBytes,
      );

      test('256 MiB unless made with another limit', () {
        expect(t.maxFetchBytes, 256 * 1024 * 1024);
        expect(t.maxFetchBytes, defaultMaxFetchBytes);
      });

      test('the size the download names: more bytes are damaged, and a body '
          'that keeps coming is given up', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
        final save = await listedRow(row.id);
        final body = RunawayBody(2);
        row.servedStream = () => body.stream;

        await expectLater(
          t.fetch(save),
          throwsA(failure(SaveTransportFailureReason.damaged)),
        );

        // 2, then 4 bytes: the second chunk passes the 2 the row holds.
        expect(body.chunksSent, 2);
        expect(body.cancelled, isTrue);
      });

      test('the size the download names, not the size listed: a newer, '
          'larger version is fetched', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
        final save = await listedRow(row.id);
        server.write(row.id, [3, 4, 5, 6, 7]);

        final fetched = await t.fetch(save);

        expect(fetched.bytes, [3, 4, 5, 6, 7]);
        expect(fetched.save.size, 5);
        expect(fetched.save.revision, 2);
      });

      test('the transport\'s limit, when the download names a larger '
          'row', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2, 3, 4, 5, 6]);
        final save = await listedRow(row.id);
        final body = RunawayBody(2);
        row.servedStream = () => body.stream;

        await expectLater(
          capped(4).fetch(save),
          throwsA(failure(SaveTransportFailureReason.damaged)),
        );

        // 2, 4, then 6 bytes: the third chunk passes the limit of 4.
        expect(body.chunksSent, 3);
        expect(body.cancelled, isTrue);
      });

      test('the transport\'s limit, which a row of exactly that size is '
          'within', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2, 3, 4]);
        final save = await listedRow(row.id);

        expect((await capped(4).fetch(save)).bytes, [1, 2, 3, 4]);
      });
    });

    group('a body larger than a fetch reads', () {
      test('is not asked about: the place is not listed again', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
        final save = await listedRow(row.id);
        row.servedBytes = [1, 2, 3];
        server.requests.clear();

        await expectLater(
          t.fetch(save),
          throwsA(failure(SaveTransportFailureReason.damaged)),
        );

        expect(server.requests, [
          'POST /api/v2/download',
          'GET /blob/${row.id}',
        ]);
      });

      test('whose download names no row that can be read is a server '
          'failure', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
        final save = await listedRow(row.id);
        row.servedBytes = [1, 2, 3];
        server.rewriteNextDownload = (a) => a..['metadata'] = 'not a row';

        await expectLater(
          NeoSyncSaveTransport(
            server.serviceFor('A'),
            account: account,
            currentAccount: () async => signedIn,
            maxFetchBytes: 2,
          ).fetch(save),
          throwsA(failure(SaveTransportFailureReason.server)),
        );
      });

      test('whose download names another row is a server failure', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
        final other = server.seed(place, 'snes9x/Other.srm', [1, 2]);
        final save = await listedRow(row.id);
        row.servedBytes = [1, 2, 3];
        server.rewriteNextDownload = (a) => a..['metadata'] = other.toJson();

        await expectLater(
          t.fetch(save),
          throwsA(failure(SaveTransportFailureReason.server)),
        );
      });

      test('says sizes, and never the signed address', () async {
        final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
        final save = await listedRow(row.id);
        row.servedBytes = [1, 2, 3];

        final error = await t
            .fetch(save)
            .then<Object?>((_) => null, onError: (Object e) => e);

        expect(error, failure(SaveTransportFailureReason.damaged));
        expect('$error', contains('(2)'));
        expect('$error', isNot(contains('r2.test')));
        expect('$error', isNot(contains('s3cr3t')));
        expect('$error', isNot(contains(FakeNeoSyncServer.token)));
      });
    });

    test('a 400 is asked about at the row\'s own place', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.rows.remove(row.id);
      server.listings.clear();

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.notFound)),
      );
      expect(server.listings, [
        {'system': 'snes', 'emulator': 'retroarch.snes9x'},
      ]);
    });

    test('signed out, nothing is sent for a fetch or a delete', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.requests.clear();
      CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.auth)),
      );
      expect(
        await t.delete(save),
        deleteFailed(SaveTransportFailureReason.auth),
      );
      expect(server.requests, isEmpty);
    });

    test('a row gone (400) is not found', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.rows.remove(row.id);

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.notFound)),
      );
    });

    test('a 400 for a row still listed is a server failure', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.failNext(
        'download',
        const FakeNeoSyncFault.answer(400, {'error': 'bad'}),
      );

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.server)),
      );
    });

    test('a 400 when the listing can\'t tell is a server failure', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.rows.remove(row.id);
      server.rewriteNextListing = (e) => e..['total'] = 1;

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.server)),
      );
    });

    test('401 is auth', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.failNext(
        'download',
        const FakeNeoSyncFault.answer(401, {'error': 'no'}),
      );

      await expectLater(
        t.fetch(save),
        throwsA(failure(SaveTransportFailureReason.auth)),
      );
    });

    test('a signed address that fails never shows in the message', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1]);
      final save = await listedRow(row.id);
      server.failNext('blob', const FakeNeoSyncFault.network());

      final error = await t
          .fetch(save)
          .then<Object?>((_) => null, onError: (Object e) => e);

      expect(error, failure(SaveTransportFailureReason.network));
      expect('$error', isNot(contains('r2.test')));
      expect('$error', isNot(contains('s3cr3t')));
      expect('$error', isNot(contains(FakeNeoSyncServer.token)));
    });

    test('an id that is not a uuid is never sent', () async {
      final odd = RemoteSave(
        id: '../files',
        kind: RemoteSaveKind.save,
        name: 'Game.srm',
        size: 1,
        revision: 1,
        pathHint: 'Game.srm',
        game: place,
      );
      await expectLater(
        t.fetch(odd),
        throwsA(failure(SaveTransportFailureReason.other)),
      );
      expect(
        await t.delete(odd),
        deleteFailed(SaveTransportFailureReason.other),
      );
      expect(
        await t.update(odd, await local('Game.srm', [1])),
        writeFailed(SaveTransportFailureReason.other),
      );
      expect(server.requests, isEmpty);
    });
  });

  group('delete', () {
    late FakeNeoSyncRow row;
    late RemoteSave save;

    setUp(() async {
      row = server.seed(place, 'snes9x/Game.srm', [1]);
      save = await listedRow(row.id);
    });

    test('sends no base, to the row\'s own address', () async {
      expect(await t.delete(save), isA<SaveDeleted>());
      expect(server.requests.last, 'DELETE /api/v2/files/${row.id}');
    });

    test('a 400 for a row gone is missing', () async {
      server.beforeNextWrite = () => server.rows.remove(row.id);
      expect(await t.delete(save), isA<SaveDeleteMissing>());
    });

    test('a 400 for a row still listed is a server failure', () async {
      server.failNext(
        'delete',
        const FakeNeoSyncFault.answer(400, {'error': 'bad'}),
      );
      expect(
        await t.delete(save),
        deleteFailed(SaveTransportFailureReason.server),
      );
    });

    test('401 is auth', () async {
      server.failNext(
        'delete',
        const FakeNeoSyncFault.answer(401, {'error': 'no'}),
      );
      expect(
        await t.delete(save),
        deleteFailed(SaveTransportFailureReason.auth),
      );
    });

    test('a row the place no longer lists in full can\'t tell, and is not '
        'deleted', () async {
      server.rewriteNextListing = (e) => e
        ..['files'] = []
        ..['total'] = 1;
      expect(
        await t.delete(save),
        deleteFailed(SaveTransportFailureReason.server),
      );
      expect(server.rows, contains(row.id));
    });
  });

  group('the service', () {
    test('downloadFile also gives the MD5, the revision and the row, as '
        'the server named them', () async {
      final row = server.seed(place, 'snes9x/Game.srm', [1, 2]);
      final result = await server.serviceFor('A').downloadFile(row.id);
      expect(result['success'], isTrue);
      expect(result['data'], [1, 2]);
      expect(result['revision'], 1);
      expect(result['content_md5'], md5Of([1, 2]));
      expect(result['raw_revision'], 1);
      expect((result['metadata'] as Map)['id'], row.id);

      final legacy = server.seed(place, 'snes9x/Old.srm', [3], legacy: true);
      final old = await server.serviceFor('A').downloadFile(legacy.id);
      expect(old.containsKey('content_md5'), isFalse);
      expect(old.containsKey('revision'), isFalse);
      expect(old['raw_revision'], 1);
    });

    test('downloadFile and deleteFile say how they failed', () async {
      final svc = server.serviceFor('A');
      final gone = await svc.downloadFile(FakeNeoSyncServer.userId);
      expect(gone['status_code'], 400);
      server.failNext('download', const FakeNeoSyncFault.network());
      expect((await svc.downloadFile('x'))['network'], isTrue);

      final deleted = await svc.deleteFile(FakeNeoSyncServer.userId);
      expect(deleted['success'], isFalse);
      expect(deleted['status_code'], 400);
      expect(deleted['message'], 'failed to get file metadata: file not found');
      server.failNext('delete', const FakeNeoSyncFault.network());
      final offline = await svc.deleteFile('x');
      expect(offline['network'], isTrue);
      expect(offline.containsKey('status_code'), isFalse);

      // A proxy's error page is the server answering: its text is never
      // passed on, nor called a network error.
      server.failNext(
        'delete',
        const FakeNeoSyncFault.answer(502, '<html>Bad gateway</html>'),
      );
      final page = await svc.deleteFile('x');
      expect(page['success'], isFalse);
      expect(page['status_code'], 502);
      expect(page['message'], 'Failed to delete file');
      expect(page['network'], isNot(isTrue));
    });

    test(
      'listFilesStrict asks once, unpaged, with the exact filters only',
      () async {
        server.seed(place, 'snes9x/Game.srm', [1]);
        final answer = await server
            .serviceFor('A')
            .listFilesStrict(
              system: 'snes',
              emulator: 'retroarch.snes9x',
              state: false,
            );
        expect(answer.statusCode, 200);
        expect(((answer.json as Map)['files'] as List), hasLength(1));
        expect(server.requests.where((r) => r.startsWith('GET')), hasLength(1));
      },
    );

    test(
      'uploadFile and listFilesStrict send nothing without a token',
      () async {
        CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
        final svc = server.serviceFor('A');
        await expectLater(
          svc.listFilesStrict(),
          throwsA(isA<NeoSyncNoToken>()),
        );
        await expectLater(
          svc.uploadFile(fields: const {}, bytes: Uint8List(0), filePath: 'a'),
          throwsA(isA<NeoSyncNoToken>()),
        );
        expect(server.requests, isEmpty);
      },
    );
  });

  group('NeoSyncFile', () {
    Map<String, dynamic> json([Map<String, dynamic> extra = const {}]) => {
      'id': 'f1',
      'file_path': 'snes9x/Game.srm',
      'file_size': 3,
      'file_hash': 'ABC',
      'created_at': '2026-12-09T10:00:00.123456Z',
      ...extra,
    };

    test('reads the new fields when they are there', () {
      final file = NeoSyncFile.fromJson(
        json({
          'revision': 4,
          'content_md5': 'def',
          'content_updated_at': '2026-12-09T10:00:00.1234Z',
          'updated_by_device': {'id': 'dev-1', 'name': 'Deck'},
        }),
      );
      expect(file.revision, 4);
      expect(file.contentMd5, 'def');
      expect(
        file.contentUpdatedAt,
        DateTime.utc(2026, 12, 9, 10, 0, 0, 123, 400),
      );
      expect(file.updatedByDeviceId, 'dev-1');
      expect(file.updatedByDeviceName, 'Deck');
      expect(file.checksum, 'ABC');
    });

    test('without them, nothing changes', () {
      final file = NeoSyncFile.fromJson(json());
      expect(file.revision, isNull);
      expect(file.contentMd5, isNull);
      expect(file.contentUpdatedAt, isNull);
      expect(file.updatedByDeviceId, isNull);
      expect(file.updatedByDeviceName, isNull);
      expect(file.checksum, 'ABC');
      expect(
        NeoSyncFile.fromJson(json({'checksum': 'x'})..remove('file_hash'))
            .checksum,
        'x',
      );
      expect(file.toJson().keys, [
        'id',
        'file_name',
        'file_path',
        'file_size',
        'game_name',
        'created_at',
        'file_modified_at_timestamp',
        'user_id',
        'file_hash',
      ]);
    });

    for (final (what, value, expected) in [
      ('a string of digits', '3', 3),
      ('a string that is not a number', 'three', null),
      ('null', null, null),
      ('a whole double', 2.0, 2),
      ('a fraction', 2.5, null),
      ('a list', [1], null),
    ]) {
      test('a revision given as $what reads as $expected, never throwing', () {
        expect(
          NeoSyncFile.fromJson(json({'revision': value})).revision,
          expected,
        );
      });
    }

    test('odd shapes of the other new fields read as nothing', () {
      final file = NeoSyncFile.fromJson(
        json({
          'content_md5': 5,
          'content_updated_at': 12,
          'updated_by_device': 'dev-1',
        }),
      );
      expect(file.contentMd5, isNull);
      expect(file.contentUpdatedAt, isNull);
      expect(file.updatedByDeviceId, isNull);
      final partly = NeoSyncFile.fromJson(
        json({
          'content_updated_at': 'soon',
          'updated_by_device': {'id': 3, 'name': ''},
        }),
      );
      expect(partly.contentUpdatedAt, isNull);
      expect(partly.updatedByDeviceId, isNull);
      expect(partly.updatedByDeviceName, isNull);
    });
  });
}
