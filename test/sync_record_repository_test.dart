import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/sync_scope.dart';

import 'database_test_helper.dart';

// NEO-319: the save-sync record's repository. A file is found by its key;
// two items under one key are ambiguous and the engine leaves them alone. A
// remote belongs to an item, a provider and an account; RomM accounts match
// across time-zone shifts. A read that fails is never taken for "no record".
void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;

  const android = SavePathPlatform.android;
  const linux = SavePathPlatform.linux;

  setUp(() async {
    db = await helper.setUp();
    // As the app runs it.
    await db.execute('PRAGMA foreign_keys = ON');
    await SqliteMigrations.migrateToVersion(db.rawDb, 203);
  });

  tearDown(() async => helper.tearDown());

  Future<int> addItem(String path, {SavePathPlatform platform = linux}) =>
      db.insert('app_sync_items', {
        'path': path,
        'path_key': savePathKey(path, platform: platform),
      });

  Future<int> count(String table) async => (await db.query(table)).length;

  SyncScope romm(String key) => SyncScope.parse(key)!;

  const accountA = 'romm-account:1@1700000000';

  SyncRemote remote(
    int itemId, {
    String provider = 'romm',
    String scope = accountA,
    String? baseHash = 'h',
    int? baseRevision,
    int? serverTime = 10,
    String? serverId,
    String? state,
    String? seenHash,
    String? seenLocalToken,
    int syncedFileTime = 20,
    int syncedFileSize = 30,
    int syncedCloudTime = 40,
  }) => SyncRemote(
    itemId: itemId,
    provider: provider,
    scope: scope,
    serverId: serverId,
    baseRevision: baseRevision,
    baseHash: baseHash,
    serverTime: serverTime,
    state: state,
    seenHash: seenHash,
    seenLocalToken: seenLocalToken,
    syncedFileTime: syncedFileTime,
    syncedFileSize: syncedFileSize,
    syncedCloudTime: syncedCloudTime,
  );

  group('finding an item', () {
    test('finds none for an unknown path', () async {
      expect(
        await SyncRecordRepository.findItem('/saves/a.srm', platform: linux),
        isA<SyncItemNone>(),
      );
    });

    test(
      'finds it by its key under another spelling of the same path',
      () async {
        final id = await addItem(
          '/storage/emulated/0/Saves/a.srm',
          platform: android,
        );

        final lookup = await SyncRecordRepository.findItem(
          '/sdcard/Saves/./a.srm',
          platform: android,
        );

        expect(lookup, isA<SyncItemOne>());
        final item = (lookup as SyncItemOne).item;
        expect(item.id, id);
        expect(item.path, '/storage/emulated/0/Saves/a.srm');
      },
    );

    test('is ambiguous when the one item there differs in letter case and '
        'may be another file', () async {
      // On a case-sensitive volume (an ext4 SD card) these are two files.
      await addItem('/storage/emulated/0/Saves/a.srm', platform: android);

      final lookup = await SyncRecordRepository.findItem(
        '/sdcard/saves/A.srm',
        platform: android,
      );

      expect(lookup, isA<SyncItemAmbiguous>());
      expect(
        (lookup as SyncItemAmbiguous).items.single.path,
        '/storage/emulated/0/Saves/a.srm',
      );
    });

    test('finds the one item in another letter case when the disk shows it '
        'is this file', () async {
      final dir = Directory.systemTemp.createTempSync('sync_record_case');
      addTearDown(() => dir.deleteSync(recursive: true));
      final upper = File('${dir.path}/A.srm')..writeAsStringSync('save');
      // A hard link: one file under two names, as a case-insensitive volume
      // finds one file under either letter case.
      final lower = '${dir.path}/a.srm';
      final link = Process.runSync('ln', [upper.path, lower]);
      expect(link.exitCode, 0, reason: '${link.stderr}');
      const macos = SavePathPlatform.macos;
      final id = await addItem(upper.path, platform: macos);

      final lookup = await SyncRecordRepository.findItem(
        lower,
        platform: macos,
      );

      expect((lookup as SyncItemOne).item.id, id);
    });

    test('is ambiguous when two items share the key, even one with exactly '
        'this path', () async {
      await addItem('/storage/emulated/0/Saves/A.srm', platform: android);
      await addItem('/storage/emulated/0/saves/a.srm', platform: android);

      final lookup = await SyncRecordRepository.findItem(
        '/storage/emulated/0/saves/a.srm',
        platform: android,
      );

      expect(lookup, isA<SyncItemAmbiguous>());
      expect(
        (lookup as SyncItemAmbiguous).items.map((i) => i.path),
        containsAll([
          '/storage/emulated/0/Saves/A.srm',
          '/storage/emulated/0/saves/a.srm',
        ]),
      );
    });
  });

  group('creating an item', () {
    test('creates one when the key has none', () async {
      final lookup = await SyncRecordRepository.createItem(
        '/sdcard/Saves/a.srm',
        platform: android,
      );

      final item = (lookup as SyncItemOne).item;
      expect(item.path, '/sdcard/Saves/a.srm');
      expect(item.pathKey, '/storage/emulated/0/saves/a.srm');
      expect(item.system, isNull);
      expect(item.fileHash, isNull);
      expect(await count('app_sync_items'), 1);
    });

    test('gives back the item already under the key', () async {
      final id = await addItem(
        '/storage/emulated/0/Saves/a.srm',
        platform: android,
      );

      final lookup = await SyncRecordRepository.createItem(
        '/sdcard/Saves/a.srm',
        platform: android,
      );

      expect((lookup as SyncItemOne).item.id, id);
      expect(await count('app_sync_items'), 1);
    });

    test('refuses when the one item there may be another file', () async {
      await addItem('/storage/emulated/0/Saves/a.srm', platform: android);

      final lookup = await SyncRecordRepository.createItem(
        '/storage/emulated/0/Saves/A.srm',
        platform: android,
      );

      expect(lookup, isA<SyncItemAmbiguous>());
      expect(await count('app_sync_items'), 1);
    });

    test('refuses when the key is ambiguous', () async {
      await addItem('/storage/emulated/0/Saves/A.srm', platform: android);
      await addItem('/storage/emulated/0/saves/a.srm', platform: android);

      final lookup = await SyncRecordRepository.createItem(
        '/storage/emulated/0/SAVES/a.srm',
        platform: android,
      );

      expect(lookup, isA<SyncItemAmbiguous>());
      expect(await count('app_sync_items'), 2);
    });
  });

  group('an item\'s fields', () {
    test('the identity is set whole', () async {
      final id = await addItem('/saves/a.srm');

      expect(
        await SyncRecordRepository.setIdentity(
          id,
          system: 'snes',
          game: 'Chrono Trigger',
          kind: 'save',
          suffix: '.srm',
        ),
        isTrue,
      );
      var item = ((await SyncRecordRepository.findItem(
        '/saves/a.srm',
        platform: linux,
      )) as SyncItemOne).item;
      expect(
        [item.system, item.game, item.kind, item.suffix],
        ['snes', 'Chrono Trigger', 'save', '.srm'],
      );

      await SyncRecordRepository.setIdentity(id, system: 'sfc');
      item = ((await SyncRecordRepository.findItem(
        '/saves/a.srm',
        platform: linux,
      )) as SyncItemOne).item;
      expect(
        [item.system, item.game, item.kind, item.suffix],
        ['sfc', null, null, null],
      );
    });

    test('the per-file check is set whole', () async {
      final id = await addItem('/saves/a.srm');

      await SyncRecordRepository.setFileCheck(
        id,
        fileTime: 1,
        fileSize: 2,
        fileHash: 'md5',
      );

      final item = ((await SyncRecordRepository.findItem(
        '/saves/a.srm',
        platform: linux,
      )) as SyncItemOne).item;
      expect([item.fileTime, item.fileSize, item.fileHash], [1, 2, 'md5']);
    });

    test('setting them on a missing item answers false', () async {
      expect(await SyncRecordRepository.setIdentity(99, system: 'x'), isFalse);
      expect(
        await SyncRecordRepository.setFileCheck(
          99,
          fileTime: 1,
          fileSize: 2,
          fileHash: 'h',
        ),
        isFalse,
      );
    });
  });

  group('remotes', () {
    test('a written remote reads back whole', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(
        remote(
          id,
          serverId: 's1',
          baseRevision: 3,
          state: 'synced',
          seenHash: 'seen',
          seenLocalToken: 'core',
        ),
      );

      final read = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm(accountA),
      );

      expect(read, isNotNull);
      expect(read!.id, isNotNull);
      expect(read.itemId, id);
      expect(read.provider, 'romm');
      expect(read.scope, accountA);
      expect(read.serverId, 's1');
      expect(read.baseRevision, 3);
      expect(read.baseHash, 'h');
      expect(read.serverTime, 10);
      expect(read.state, 'synced');
      expect(read.seenHash, 'seen');
      expect(read.seenLocalToken, 'core');
      expect(read.syncedFileTime, 20);
      expect(read.syncedFileSize, 30);
      expect(read.syncedCloudTime, 40);
    });

    test('a second write replaces the row whole, keeping its id', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(
        remote(id, serverId: 's1', seenHash: 'seen'),
      );
      final first = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm(accountA),
      );

      await SyncRecordRepository.saveRemote(
        remote(id, baseHash: 'h2', syncedCloudTime: 0),
      );

      final second = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm(accountA),
      );
      expect(second!.id, first!.id);
      expect(second.baseHash, 'h2');
      expect(second.syncedCloudTime, 0);
      expect(second.serverId, isNull);
      expect(second.seenHash, isNull);
      expect(await count('app_sync_remotes'), 1);
    });

    test('a RomM account matches across whole quarter hours', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(remote(id));

      final shifted = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm('romm-account:1@1700003600'),
      );
      final untimed = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm('romm-account:1'),
      );
      final rebuilt = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm('romm-account:1@1700000001'),
      );
      final otherAccount = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm('romm-account:2@1700000000'),
      );

      expect(shifted?.scope, accountA);
      expect(untimed?.scope, accountA);
      expect(rebuilt, isNull);
      expect(otherAccount, isNull);
    });

    test(
      'a write under a shifted RomM time updates that account\'s row',
      () async {
        final id = await addItem('/saves/a.srm');
        await SyncRecordRepository.saveRemote(remote(id));

        await SyncRecordRepository.saveRemote(
          remote(id, scope: 'romm-account:1@1700003600', baseHash: 'h2'),
        );

        expect(await count('app_sync_remotes'), 1);
        final read = await SyncRecordRepository.getRemote(
          id,
          'romm',
          romm(accountA),
        );
        expect(read!.baseHash, 'h2');
        expect(read.scope, 'romm-account:1@1700003600');
      },
    );

    test('the exact account wins over one that only matches', () async {
      final id = await addItem('/saves/a.srm');
      // Two forms of one account, as a copy can leave them (the live rows'
      // account and a set-aside one's).
      await db.insert('app_sync_remotes', {
        'item_id': id,
        'provider': 'romm',
        'scope': accountA,
        'base_hash': 'exact',
      });
      await db.insert('app_sync_remotes', {
        'item_id': id,
        'provider': 'romm',
        'scope': 'romm-account:1@1700003600',
        'base_hash': 'shifted',
      });

      final read = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm(accountA),
      );

      expect(read!.baseHash, 'exact');
    });

    group('an account that matches two remotes, neither exactly', () {
      // A rebuilt server: its first admin is id 1 again, created at another
      // time. The copy leaves the old server's rows (set aside) and the new
      // one's (live) under the same item; an answer without a creation time
      // matches both.
      const oldServer = 'romm-account:1@1600000001';
      const newServer = 'romm-account:1@1700000000';
      const timeless = 'romm-account:1';
      late int id;

      setUp(() async {
        id = await addItem('/saves/a.srm');
        for (final (scope, hash) in [(newServer, 'new'), (oldServer, 'old')]) {
          await db.insert('app_sync_remotes', {
            'item_id': id,
            'provider': 'romm',
            'scope': scope,
            'base_hash': hash,
          });
        }
      });

      Future<List<Map<String, Object?>>> stored() =>
          db.query('app_sync_remotes', orderBy: 'id');

      test('is refused on read', () async {
        await expectLater(
          SyncRecordRepository.getRemote(id, 'romm', romm(timeless)),
          throwsA(isA<SyncRemoteAmbiguous>()),
        );
      });

      test('is refused on write, writing nothing', () async {
        final before = await stored();

        await expectLater(
          SyncRecordRepository.saveRemote(
            remote(id, scope: timeless, baseHash: 'x'),
          ),
          throwsA(isA<SyncRemoteAmbiguous>()),
        );

        expect(await stored(), before);
      });

      test('is refused on claim, claiming nothing', () async {
        await db.insert('app_sync_remotes', {
          'item_id': id,
          'provider': 'romm',
          'scope': '',
          'base_hash': 'unscoped',
        });
        final before = await stored();

        await expectLater(
          SyncRecordRepository.claimRemote(id, 'romm', romm(timeless)),
          throwsA(isA<SyncRemoteAmbiguous>()),
        );

        expect(await stored(), before);
      });

      test('each server\'s own account still finds its own', () async {
        expect(
          (await SyncRecordRepository.getRemote(
            id,
            'romm',
            romm(newServer),
          ))!.baseHash,
          'new',
        );
        expect(
          (await SyncRecordRepository.getRemote(
            id,
            'romm',
            romm(oldServer),
          ))!.baseHash,
          'old',
        );
      });
    });

    test('a NeoSync user matches only itself', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(
        remote(id, provider: 'neosync', scope: 'neosync-user:u1'),
      );

      expect(
        await SyncRecordRepository.getRemote(
          id,
          'neosync',
          SyncScope.neoSync('u1'),
        ),
        isNotNull,
      );
      expect(
        await SyncRecordRepository.getRemote(
          id,
          'neosync',
          SyncScope.neoSync('u2'),
        ),
        isNull,
      );
    });

    test('one provider\'s remote is not another\'s', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(remote(id));
      await SyncRecordRepository.saveRemote(
        remote(id, provider: 'neosync', scope: 'neosync-user:u1'),
      );

      expect(
        await SyncRecordRepository.getUnscopedRemote(id, 'neosync'),
        isNull,
      );
      expect(await SyncRecordRepository.getUnscopedRemote(id, 'romm'), isNull);
      expect(
        (await SyncRecordRepository.getRemote(
          id,
          'romm',
          romm(accountA),
        ))?.provider,
        'romm',
      );
      expect(
        (await SyncRecordRepository.getRemote(
          id,
          'neosync',
          SyncScope.neoSync('u1'),
        ))?.provider,
        'neosync',
      );
    });

    test(
      'a provider asked with another provider\'s account is refused',
      () async {
        final id = await addItem('/saves/a.srm');

        expect(
          () => SyncRecordRepository.getRemote(id, 'neosync', romm(accountA)),
          throwsArgumentError,
        );
        expect(
          () => SyncRecordRepository.saveRemote(
            remote(id, provider: 'neosync', scope: accountA),
          ),
          throwsArgumentError,
        );
        expect(
          () => SyncRecordRepository.getUnscopedRemote(id, 'dropbox'),
          throwsArgumentError,
        );
      },
    );

    test('an unscoped remote is read only as such', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(remote(id, scope: ''));

      expect(
        await SyncRecordRepository.getRemote(id, 'romm', romm(accountA)),
        isNull,
      );
      final unscoped = await SyncRecordRepository.getUnscopedRemote(id, 'romm');
      expect(unscoped?.scope, '');
      expect(unscoped?.baseHash, 'h');
    });

    test('an unscoped remote can be claimed by an account', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(remote(id, scope: ''));

      expect(
        await SyncRecordRepository.claimRemote(id, 'romm', romm(accountA)),
        isTrue,
      );

      expect(await SyncRecordRepository.getUnscopedRemote(id, 'romm'), isNull);
      final claimed = await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm(accountA),
      );
      expect(claimed?.baseHash, 'h');
      expect(claimed?.scope, accountA);
    });

    test('claiming with no unscoped remote answers false', () async {
      final id = await addItem('/saves/a.srm');

      expect(
        await SyncRecordRepository.claimRemote(id, 'romm', romm(accountA)),
        isFalse,
      );
    });

    test('claiming for an account that already has a remote answers false '
        'and changes nothing', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(
        remote(id, scope: '', baseHash: 'unscoped'),
      );
      await SyncRecordRepository.saveRemote(remote(id, baseHash: 'scoped'));

      expect(
        await SyncRecordRepository.claimRemote(
          id,
          'romm',
          romm('romm-account:1@1700003600'),
        ),
        isFalse,
      );

      expect(
        (await SyncRecordRepository.getUnscopedRemote(id, 'romm'))?.baseHash,
        'unscoped',
      );
      expect(
        (await SyncRecordRepository.getRemote(
          id,
          'romm',
          romm(accountA),
        ))?.baseHash,
        'scoped',
      );
    });

    test('a scope that is not one is refused', () async {
      final id = await addItem('/saves/a.srm');

      expect(
        () => SyncRecordRepository.saveRemote(remote(id, scope: 'nobody')),
        throwsArgumentError,
      );
    });
  });

  test('deleting an item deletes its remotes, and nothing else', () async {
    final id = await addItem('/saves/a.srm');
    final other = await addItem('/saves/b.srm');
    await SyncRecordRepository.saveRemote(remote(id));
    await SyncRecordRepository.saveRemote(
      remote(id, provider: 'neosync', scope: ''),
    );
    await SyncRecordRepository.saveRemote(remote(other));

    await SyncRecordRepository.deleteItem(id);

    expect(
      await SyncRecordRepository.findItem('/saves/a.srm', platform: linux),
      isA<SyncItemNone>(),
    );
    expect(await count('app_sync_items'), 1);
    expect(await count('app_sync_remotes'), 1);
    expect(
      await SyncRecordRepository.getRemote(other, 'romm', romm(accountA)),
      isNotNull,
    );
  });

  group('a read that fails', () {
    test('finding an item throws rather than finding none', () async {
      await db.execute('DROP TABLE app_sync_remotes');
      await db.execute('DROP TABLE app_sync_items');

      await expectLater(
        SyncRecordRepository.findItem('/saves/a.srm', platform: linux),
        throwsA(isA<SyncRecordException>()),
      );
    });

    test('reading a remote throws rather than reading none', () async {
      final id = await addItem('/saves/a.srm');
      await db.execute('DROP TABLE app_sync_remotes');

      await expectLater(
        SyncRecordRepository.getRemote(id, 'romm', romm(accountA)),
        throwsA(isA<SyncRecordException>()),
      );
      await expectLater(
        SyncRecordRepository.getUnscopedRemote(id, 'romm'),
        throwsA(isA<SyncRecordException>()),
      );
    });

    test('a write that fails throws too', () async {
      final id = await addItem('/saves/a.srm');
      await db.execute('DROP TABLE app_sync_remotes');

      await expectLater(
        SyncRecordRepository.saveRemote(remote(id)),
        throwsA(isA<SyncRecordException>()),
      );
    });

    test('names what failed, never a path or an account', () async {
      // Every insert of an item fails, with the path among its values.
      await db.execute('DROP TABLE app_sync_items');
      await db.execute(
        'CREATE TABLE app_sync_items (id INTEGER PRIMARY KEY, path TEXT, '
        'path_key TEXT, system TEXT, game TEXT, kind TEXT, suffix TEXT, '
        'file_time INTEGER, file_size INTEGER, file_hash TEXT, '
        'updated_at TEXT, CHECK (path IS NULL))',
      );
      final logger = LoggerService.instance..startCapture();
      Object? thrown;

      try {
        await SyncRecordRepository.createItem(
          '/saves/secret-name.srm',
          platform: linux,
        );
      } catch (e) {
        thrown = e;
      }

      expect(thrown, isA<SyncRecordException>());
      expect('$thrown', contains('CHECK constraint failed'));
      expect('$thrown', isNot(contains('secret-name')));
      expect(logger.takeCapture().join('\n'), isNot(contains('secret-name')));
    });
  });
}
