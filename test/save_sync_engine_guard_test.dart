import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/sync/engine/sync_record_facts.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';
import 'support/engine_scenario_fakes.dart';
import 'support/engine_waiting_row.dart';

// NEO-375: a save the save sync engine never synced, and only left waiting,
// reads as "no record" to the provider code from before the engine, were its
// switch ever lost. Read as a record it looked like a save changed on both
// sides, and a new device's blank memory card went up over the server's.

String _md5(String text) => md5.convert(text.codeUnits).toString();

void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory dir;
  late String save;

  setUp(() async {
    db = await helper.setUp();
    dir = await Directory.systemTemp.createTemp('engine_guard_');
    save = p.join(dir.path, 'Game.srm');
    File(save).writeAsStringSync('here');
  });

  tearDown(() async {
    SyncRepository.registerNeoSyncAccount(null);
    await helper.tearDown();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<List<SyncRemote>> remotes() async => [
    for (final row in await db.query('app_sync_remotes', orderBy: 'id'))
      SyncRemote.fromRow(row),
  ];

  for (final kind in ServerKind.values) {
    final provider = kind.connection.provider;
    final account = kind.connection.account!;

    Future<void> signIn() async {
      if (kind == ServerKind.revisions) {
        SyncRepository.registerNeoSyncAccount(() async => account);
      } else {
        await db.insert('app_romm_link_scope', {
          'id': 1,
          'scope': account.key,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    }

    Future<Map<String, dynamic>?> read() =>
        SyncRepository.getSyncState(provider, save);
    Future<bool> neverSynced() =>
        SyncRepository.knownNeverSynced(provider, save);

    /// Adds a remote for [save] as given, whatever its account.
    Future<int> put(SyncRemote remote) => putEngineRemote(db, save, remote);

    SyncRemote row({
      String? scope,
      String? state = 'conflict_waiting',
      String? serverId,
      int? baseRevision,
      String? baseHash,
      int? serverTime,
      String? seenHash,
      String? seenLocalToken,
      int syncedFileTime = 0,
      int syncedFileSize = 0,
      int syncedCloudTime = 0,
    }) => SyncRemote(
      itemId: 0,
      provider: provider,
      scope: scope ?? account.key,
      state: state,
      serverId: serverId,
      baseRevision: baseRevision,
      baseHash: baseHash,
      serverTime: serverTime,
      seenHash: seenHash,
      seenLocalToken: seenLocalToken,
      syncedFileTime: syncedFileTime,
      syncedFileSize: syncedFileSize,
      syncedCloudTime: syncedCloudTime,
    );

    group('$provider:', () {
      setUp(signIn);

      for (final wait in EngineWait.values) {
        test('a save the engine left at ${wait.state.stored} reads as never '
            'synced', () async {
          await put(await engineWaitingRemote(kind, wait));

          expect(await read(), isNull);
          expect(await SyncRepository.getSyncRecord(provider, save), isNull);
          expect(await neverSynced(), isTrue);
        });

        test('a sync after ${wait.state.stored} is written to the same row, '
            'and shows', () async {
          await put(await engineWaitingRemote(kind, wait));
          final before = (await remotes()).single;

          await SyncRepository.saveSyncState(
            provider,
            save,
            1000,
            2000,
            4,
            fileHash: 'synced',
          );

          final after = (await remotes()).single;
          expect(after.id, before.id);
          expect(after.scope, before.scope);
          final record = await read();
          expect(record?['file_hash'], 'synced');
          expect(record?['local_modified_at'], 1000);
          expect(record?['cloud_updated_at'], 2000);
          expect(await neverSynced(), isFalse);
        });
      }

      test('a state no build of today knows waits too', () async {
        await put(row(state: 'from_a_newer_build'));
        expect(await read(), isNull);
      });

      group('a row that holds more than a state stays visible:', () {
        final rows = {
          'no state': row(state: null),
          'a core recorded with a version seen': row(seenLocalToken: 'core'),
          'a cloud time': row(syncedCloudTime: 9),
          'a base hash': row(baseHash: 'aa'),
          'a revision': row(baseRevision: 3),
          'a server id': row(serverId: '12'),
          'a server time': row(serverTime: 9),
          'a file time': row(syncedFileTime: 9),
          'a file size': row(syncedFileSize: 9),
        };
        for (final MapEntry(key: what, value: remote) in rows.entries) {
          test(what, () async {
            await put(remote);
            expect(await read(), isNotNull);
            expect(await neverSynced(), isFalse);
          });
        }

        test('of those, the ones a sync writes are what the engine counts as '
            'ever synced', () {
          // The guard asks the engine's own test; this pins what it says.
          expect(
            [
              for (final MapEntry(:key, :value) in rows.entries)
                if (recordFactsOf(value).everSynced) key,
            ],
            [
              'a base hash',
              'a revision',
              'a server id',
              'a server time',
              'a file time',
              'a file size',
            ],
          );
        });
      });

      group('a blank record this code writes itself stays visible:', () {
        for (final (where, state) in [
          ('its own row', null),
          ('a row the engine left a state on', 'conflict_waiting'),
        ]) {
          test('changed on both sides, on $where', () async {
            await SyncRepository.saveSyncState(
              provider,
              save,
              1000,
              2000,
              4,
              fileHash: 'synced',
            );
            await db.execute('UPDATE app_sync_remotes SET state = ?', [state]);

            expect(
              await SyncRepository.markChangedOnBothSides(provider, save),
              isTrue,
            );

            final record = await read();
            expect(record?['file_hash'], isNull);
            expect(record?['local_modified_at'], 0);
            expect(record?['file_size'], 4);
            expect(await neverSynced(), isFalse);
          });
        }

        // RomM keeps no version seen.
        if (kind == ServerKind.revisions) {
          for (final wait in [null, EngineWait.conflict]) {
            test(
              'a cloud version seen with ${wait == null ? 'no row' : 'a '
                        'row the engine left waiting'}',
              () async {
                if (wait != null) {
                  await put(await engineWaitingRemote(kind, wait));
                }

                expect(
                  await SyncRepository.recordCloudVersionSeen(
                    provider,
                    save,
                    'other-core',
                    localToken: 'core',
                  ),
                  isTrue,
                );

                expect(await remotes(), hasLength(1));
                final record = await read();
                expect(record?['seen_cloud_hash'], 'other-core');
                expect(record?['file_hash'], isNull);
                expect(await neverSynced(), isFalse);
              },
            );
          }
        }
      });

      test('a reset to the file over a waiting row shows', () async {
        await put(await engineWaitingRemote(kind, EngineWait.conflict));

        expect(await SyncRepository.resetToFile(provider, save), isTrue);

        expect(await remotes(), hasLength(1));
        expect((await read())?['file_hash'], _md5('here'));
      });

      group('beside an unscoped remote', () {
        test("the account's own waiting one decides: no record, not the "
            "unscoped one's", () async {
          await put(row());
          await put(row(scope: '', state: null, baseHash: 'whose'));

          expect(await read(), isNull);
          expect(await neverSynced(), isTrue);
        });

        test('that waits, the account\'s own synced one is read', () async {
          await put(row(scope: ''));
          await put(row(baseHash: 'mine', state: 'synced'));

          expect((await read())?['file_hash'], 'mine');
        });

        test(
          'the next sync goes to the account\'s own row, and shows',
          () async {
            await put(row());
            await put(row(scope: '', state: null, baseHash: 'whose'));

            await SyncRepository.saveSyncState(
              provider,
              save,
              1000,
              2000,
              4,
              fileHash: 'mine',
            );

            expect(
              {for (final r in await remotes()) r.scope: r.baseHash},
              {account.key: 'mine', '': 'whose'},
            );
            expect((await read())?['file_hash'], 'mine');
          },
        );
      });

      test('an unscoped waiting remote alone reads as never synced, and the '
          "account's first sync claims it", () async {
        await put(row(scope: ''));
        expect(await read(), isNull);
        expect(await neverSynced(), isTrue);

        await SyncRepository.saveSyncState(
          provider,
          save,
          1000,
          2000,
          4,
          fileHash: 'mine',
        );

        expect((await remotes()).single.scope, account.key);
        expect((await read())?['file_hash'], 'mine');
      });

      test("another account's waiting remote is no more this one's than "
          'before', () async {
        final item = await SyncRecordRepository.findOrCreateItemForSpelling(
          save,
        );
        await db.insert('app_sync_remotes', {
          'item_id': item.id,
          'provider': provider,
          'scope': kind == ServerKind.revisions
              ? 'neosync-user:user-2'
              : 'romm-account:2',
          'state': 'conflict_waiting',
        });
        expect(await read(), isNull);
      });

      test('a record that can\'t be read is still not known never '
          'synced', () async {
        await put(await engineWaitingRemote(kind, EngineWait.conflict));
        await db.execute('DROP TABLE app_sync_remotes');

        expect(await read(), isNull);
        expect(await neverSynced(), isFalse);
      });
    });
  }
}
