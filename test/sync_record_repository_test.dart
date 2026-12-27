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
    String? seenServerId,
    int? seenServerTime,
    int? seenServerSize,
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
    seenServerId: seenServerId,
    seenServerTime: seenServerTime,
    seenServerSize: seenServerSize,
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

  // NEO-320: NeoSync keeps a record per spelling where the key can't tell
  // files apart, as it kept a row per spelling.
  group('the item for a spelling', () {
    test('is the item findItem finds, under another spelling of the same '
        'path', () async {
      final id = await addItem(
        '/storage/emulated/0/Saves/a.srm',
        platform: android,
      );

      for (final find in [
        SyncRecordRepository.findItemForSpelling,
        SyncRecordRepository.findOrCreateItemForSpelling,
      ]) {
        final item = await find('/sdcard/Saves/./a.srm', platform: android);
        expect(item?.id, id);
      }
      expect(await count('app_sync_items'), 1);
    });

    test('under an ambiguous key, is the item spelt the same with letter '
        'case kept', () async {
      await addItem('/storage/emulated/0/Saves/A.srm', platform: android);
      final lower = await addItem(
        '/storage/emulated/0/saves/a.srm',
        platform: android,
      );

      for (final find in [
        SyncRecordRepository.findItemForSpelling,
        SyncRecordRepository.findOrCreateItemForSpelling,
      ]) {
        final item = await find('/sdcard/saves/./a.srm', platform: android);
        expect(item?.id, lower);
      }
      expect(await count('app_sync_items'), 2);
    });

    test('is none to find when no item there is spelt so', () async {
      await addItem('/storage/emulated/0/Saves/a.srm', platform: android);

      expect(
        await SyncRecordRepository.findItemForSpelling(
          '/storage/emulated/0/Saves/A.srm',
          platform: android,
        ),
        isNull,
      );
      expect(
        await SyncRecordRepository.findItemForSpelling(
          '/storage/emulated/0/Other.srm',
          platform: android,
        ),
        isNull,
      );
    });

    test(
      'is created under a key with none, as createItem creates it',
      () async {
        final item = await SyncRecordRepository.findOrCreateItemForSpelling(
          '/sdcard/Saves/a.srm',
          platform: android,
        );

        expect(item.path, '/sdcard/Saves/a.srm');
        expect(item.pathKey, '/storage/emulated/0/saves/a.srm');
        expect(await count('app_sync_items'), 1);
      },
    );

    test('is created beside the others when none is spelt so, leaving the '
        'key ambiguous', () async {
      await addItem('/storage/emulated/0/Saves/A.srm', platform: android);
      await addItem('/storage/emulated/0/saves/a.srm', platform: android);

      final item = await SyncRecordRepository.findOrCreateItemForSpelling(
        '/storage/emulated/0/SAVES/a.srm',
        platform: android,
      );

      expect(item.path, '/storage/emulated/0/SAVES/a.srm');
      expect(item.pathKey, '/storage/emulated/0/saves/a.srm');
      expect(await count('app_sync_items'), 3);
      final lookup = await SyncRecordRepository.findItem(
        '/storage/emulated/0/SAVES/a.srm',
        platform: android,
      );
      expect((lookup as SyncItemAmbiguous).items, hasLength(3));
    });

    test('throws rather than finding none when the items can\'t be '
        'read', () async {
      await db.execute('DROP TABLE app_sync_remotes');
      await db.execute('DROP TABLE app_sync_items');

      await expectLater(
        SyncRecordRepository.findItemForSpelling('/saves/a.srm'),
        throwsA(isA<SyncRecordException>()),
      );
      await expectLater(
        SyncRecordRepository.findOrCreateItemForSpelling('/saves/a.srm'),
        throwsA(isA<SyncRecordException>()),
      );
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
          seenServerId: 's2',
          seenServerTime: 11,
          seenServerSize: 13,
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
      expect(read.seenServerId, 's2');
      expect(read.seenServerTime, 11);
      expect(read.seenServerSize, 13);
      expect(read.syncedFileTime, 20);
      expect(read.syncedFileSize, 30);
      expect(read.syncedCloudTime, 40);
    });

    test('a second write replaces the row whole, keeping its id', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(
        remote(
          id,
          serverId: 's1',
          seenHash: 'seen',
          seenServerId: 's2',
          seenServerTime: 11,
          seenServerSize: 13,
        ),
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
      expect(second.seenServerId, isNull);
      expect(second.seenServerTime, isNull);
      expect(second.seenServerSize, isNull);
      expect(await count('app_sync_remotes'), 1);
    });

    test('a second write that gives every field reads back whole', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveRemote(remote(id));

      await SyncRecordRepository.saveRemote(
        SyncRemote(
          itemId: id,
          provider: 'romm',
          scope: accountA,
          serverId: 's1',
          baseRevision: 3,
          baseHash: 'h2',
          serverTime: 12,
          state: 'synced',
          seenHash: 'seen',
          seenLocalToken: 'core',
          seenServerId: 's2',
          seenServerTime: 11,
          seenServerSize: 13,
          syncedFileTime: 21,
          syncedFileSize: 31,
          syncedCloudTime: 41,
        ),
      );

      final read = (await SyncRecordRepository.getRemote(
        id,
        'romm',
        romm(accountA),
      ))!;
      expect(
        [
          read.serverId,
          read.baseRevision,
          read.baseHash,
          read.serverTime,
          read.state,
          read.seenHash,
          read.seenLocalToken,
          read.seenServerId,
          read.seenServerTime,
          read.seenServerSize,
          read.syncedFileTime,
          read.syncedFileSize,
          read.syncedCloudTime,
        ],
        ['s1', 3, 'h2', 12, 'synced', 'seen', 'core', 's2', 11, 13, 21, 31, 41],
      );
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

  group('writing the provider\'s fields', () {
    const neoA = 'neosync-user:a';

    SyncRemote fields(int itemId, {String scope = '', String? baseHash}) =>
        SyncRemote(
          itemId: itemId,
          provider: 'neosync',
          scope: scope,
          baseHash: baseHash,
          baseRevision: 4,
          seenHash: 'seen',
          seenLocalToken: 'core',
          syncedFileTime: 10,
          syncedFileSize: 20,
          syncedCloudTime: 30,
        );

    Future<Map<String, Object?>> only() async =>
        (await db.query('app_sync_remotes')).single;

    test('adds the remote when there is none', () async {
      final id = await addItem('/saves/a.srm');

      await SyncRecordRepository.saveProviderFields(
        fields(id, scope: neoA, baseHash: 'h'),
      );

      final row = await only();
      expect(row['scope'], neoA);
      expect(row['base_hash'], 'h');
      expect(row['synced_cloud_time'], 30);
      expect(row['server_id'], isNull);
    });

    test("claims the unscoped remote and keeps the engine's fields, in one "
        'write', () async {
      final id = await addItem('/saves/a.srm');
      await db.insert('app_sync_remotes', {
        'item_id': id,
        'provider': 'neosync',
        'scope': '',
        'base_hash': 'copied',
        'server_id': 'file-7',
        'server_time': 99,
        'state': 'synced',
        'seen_hash': 'old seen',
      });

      await SyncRecordRepository.saveProviderFields(
        fields(id, scope: neoA, baseHash: 'new'),
      );

      final row = await only();
      expect(row['scope'], neoA, reason: 'claimed, not a second remote');
      expect(row['base_hash'], 'new');
      expect(row['seen_hash'], 'seen');
      expect(row['server_id'], 'file-7');
      expect(row['server_time'], 99);
      expect(row['state'], 'synced');
    });

    test("an account's own remote is written, and the unscoped one is "
        'left', () async {
      final id = await addItem('/saves/a.srm');
      for (final scope in [neoA, '']) {
        await db.insert('app_sync_remotes', {
          'item_id': id,
          'provider': 'neosync',
          'scope': scope,
          'base_hash': 'was $scope',
        });
      }

      await SyncRecordRepository.saveProviderFields(
        fields(id, scope: neoA, baseHash: 'new'),
      );

      final rows = await db.query('app_sync_remotes', orderBy: 'scope');
      expect(rows.map((r) => (r['scope'], r['base_hash'])), [
        ('', 'was '),
        (neoA, 'new'),
      ]);
    });

    test('null fields clear, as the old row was replaced whole', () async {
      final id = await addItem('/saves/a.srm');
      await SyncRecordRepository.saveProviderFields(fields(id, baseHash: 'h'));

      await SyncRecordRepository.saveProviderFields(
        SyncRemote(itemId: id, provider: 'neosync', syncedFileTime: 1),
      );

      final row = await only();
      expect(row['base_hash'], isNull);
      expect(row['base_revision'], isNull);
      expect(row['seen_hash'], isNull);
      expect(row['synced_file_time'], 1);
    });

    for (final (what, replaced) in [
      ('is replaced whole, its server id, time and size cleared', true),
      ('is left alone whole without the revision and seen version', false),
    ]) {
      test('a version the engine saw $what', () async {
        final id = await addItem('/saves/a.srm');
        await db.insert('app_sync_remotes', {
          'item_id': id,
          'provider': 'neosync',
          'scope': neoA,
          'base_revision': 2,
          'seen_hash': 'engine',
          'seen_local_token': 'its core',
          'seen_server_id': 'file-8',
          'seen_server_time': 77,
          'seen_server_size': 78,
        });

        await SyncRecordRepository.saveProviderFields(
          fields(id, scope: neoA, baseHash: 'new'),
          withRevisionAndSeen: replaced,
        );

        final row = await only();
        expect(row['base_hash'], 'new');
        expect(
          [
            row['base_revision'],
            row['seen_hash'],
            row['seen_local_token'],
            row['seen_server_id'],
            row['seen_server_time'],
            row['seen_server_size'],
          ],
          replaced
              ? [4, 'seen', 'core', null, null, null]
              : [2, 'engine', 'its core', 'file-8', 77, 78],
        );
      });
    }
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
