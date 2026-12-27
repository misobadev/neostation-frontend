import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/data/datasources/sync_record_copy.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';
import 'support/legacy_sync_repository.dart';

// NEO-320: NeoSync keeps its sync records in the save-sync record
// (app_sync_items, app_sync_remotes) behind the same SyncRepository calls and
// map (RomM too since NEO-321: test/romm_sync_record_test.dart). The records
// belong to the signed-in NeoSync account; one with no account (copied by
// v205) is read until the account's first write claims it.

const _neoSync = 'neosync';

/// The keys of a record NeoSync reads.
const _readKeys = [
  'file_path',
  'local_modified_at',
  'cloud_updated_at',
  'file_size',
  'file_hash',
  'remote_revision',
  'seen_cloud_hash',
  'seen_local_token',
];

Map<String, Object?>? _readable(Map<String, dynamic>? record) =>
    record == null ? null : {for (final key in _readKeys) key: record[key]};

String _md5(String text) => md5.convert(text.codeUnits).toString();

/// The facade as it was (`app_neo_sync_state`) or as it is now.
class _Side {
  const _Side(this.legacy);

  final bool legacy;

  Future<void> save(
    String path,
    int time,
    int cloud,
    int size, {
    String? hash,
    int? revision,
    String? seenHash,
    String? seenToken,
  }) async {
    // A block: the old call's Future<void> held SqliteService's answer.
    if (legacy) {
      await LegacySyncRepository.saveSyncState(
        _neoSync,
        path,
        time,
        cloud,
        size,
        fileHash: hash,
        remoteRevision: revision,
        seenCloudHash: seenHash,
        seenLocalToken: seenToken,
      );
    } else {
      await SyncRepository.saveSyncState(
        _neoSync,
        path,
        time,
        cloud,
        size,
        fileHash: hash,
        remoteRevision: revision,
        seenCloudHash: seenHash,
        seenLocalToken: seenToken,
      );
    }
  }

  /// Returns nothing to compare: the old call returned nothing.
  Future<void> seen(
    String path,
    String hash,
    String token, {
    int? cloud,
  }) async {
    if (legacy) {
      await LegacySyncRepository.recordCloudVersionSeen(
        _neoSync,
        path,
        hash,
        localToken: token,
        cloudUpdatedAt: cloud,
      );
    } else {
      await SyncRepository.recordCloudVersionSeen(
        _neoSync,
        path,
        hash,
        localToken: token,
        cloudUpdatedAt: cloud,
      );
    }
  }

  Future<bool> reset(String path, {String? expectedHash}) => legacy
      ? LegacySyncRepository.resetToFile(
          _neoSync,
          path,
          expectedHash: expectedHash,
        )
      : SyncRepository.resetToFile(_neoSync, path, expectedHash: expectedHash);

  Future<bool> mark(String path) => legacy
      ? LegacySyncRepository.markChangedOnBothSides(_neoSync, path)
      : SyncRepository.markChangedOnBothSides(_neoSync, path);

  /// What NeoSync reads of [path]'s record, through each read.
  Future<Map<String, Object?>> observe(String path) async => {
    'getSyncRecord': _readable(
      legacy
          ? await LegacySyncRepository.getSyncRecord(_neoSync, path)
          : await SyncRepository.getSyncRecord(_neoSync, path),
    ),
    'getSyncState': _readable(
      legacy
          ? await LegacySyncRepository.getSyncState(_neoSync, path)
          : await SyncRepository.getSyncState(_neoSync, path),
    ),
    'knownNeverSynced': legacy
        ? await LegacySyncRepository.knownNeverSynced(_neoSync, path)
        : await SyncRepository.knownNeverSynced(_neoSync, path),
  };
}

typedef _Step = ({
  String name,
  void Function()? before,
  Future<Object?> Function(_Side side) run,
});

void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory dir;

  setUp(() async {
    db = await helper.setUp();
    dir = await Directory.systemTemp.createTemp('neosync_sync_record_');
  });

  tearDown(() async {
    SyncRepository.registerNeoSyncAccount(null);
    SavePathPlatform.debugCurrentOverride = null;
    await helper.tearDown();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<List<Map<String, Object?>>> remotes() async => [
    for (final row in await db.query('app_sync_remotes', orderBy: 'id'))
      {...row},
  ];

  Future<List<Map<String, Object?>>> items() async => [
    for (final row in await db.query('app_sync_items', orderBy: 'id')) {...row},
  ];

  Future<List<Map<String, Object?>>> legacyRows(String provider) async => [
    for (final row in await db.query(
      'app_neo_sync_state',
      where: 'provider = ?',
      whereArgs: [provider],
    ))
      {...row},
  ];

  /// Copies NeoSync's rows of `app_neo_sync_state` into the record, as
  /// migration v205 does.
  void copyNeoSync() => SyncRecordCopy.copyProvider(db.rawDb, _neoSync);

  /// Makes every write to [table] fail while reads still work, as a full
  /// disk does.
  Future<void> failWritesTo(String table) async {
    for (final event in ['INSERT', 'UPDATE', 'DELETE']) {
      await db.execute(
        'CREATE TRIGGER fail_${table}_${event.toLowerCase()} BEFORE $event '
        "ON $table BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
    }
  }

  group('parity with the old facade', () {
    late String saveP;
    late String saveQ;
    late String missing;
    late List<_Step> history;

    setUp(() {
      saveP = p.join(dir.path, 'Game.srm');
      saveQ = p.join(dir.path, 'Other.state');
      missing = p.join(dir.path, 'Missing.srm');
      File(saveP).writeAsStringSync('one');
      File(saveQ).writeAsStringSync('other');
      history = [
        (
          name: 'a cloud version seen with no record adds a blank one',
          before: null,
          run: (side) => side.seen(saveP, 'h-blank', 't0', cloud: 500),
        ),
        (
          name: 'a cloud version seen with no cloud time keeps the time',
          before: null,
          run: (side) => side.seen(saveP, 'h-blank2', 't0'),
        ),
        (
          name: 'a sync with a revision and a version seen',
          before: null,
          run: (side) => side.save(
            saveP,
            1000,
            2000,
            10,
            hash: 'a',
            revision: 3,
            seenHash: 'x',
            seenToken: 'y',
          ),
        ),
        (
          name: 'the cloud time seen never moves back',
          before: null,
          run: (side) => side.seen(saveP, 'h2', 't2', cloud: 1500),
        ),
        (
          name: 'the cloud time seen moves forward',
          before: null,
          run: (side) => side.seen(saveP, 'h3', 't3', cloud: 3000),
        ),
        (
          name: 'a sync without a revision or a version seen clears them',
          before: null,
          run: (side) => side.save(saveP, 1100, 2100, 11, hash: 'b'),
        ),
        (
          name: 'changed on both sides',
          before: null,
          run: (side) => side.mark(saveP),
        ),
        (
          name: 'reset to the file',
          before: null,
          run: (side) => side.reset(saveP),
        ),
        (
          name: 'a reset to a file that changed since is refused',
          before: null,
          run: (side) => side.reset(saveP, expectedHash: 'not-its-hash'),
        ),
        (
          name: 'a reset to the file as expected',
          before: () => File(saveP).writeAsStringSync('two'),
          run: (side) => side.reset(saveP, expectedHash: _md5('two')),
        ),
        (
          name: 'changed on both sides with no record does nothing',
          before: null,
          run: (side) => side.mark(saveQ),
        ),
        (
          name: 'a reset with no record records the file',
          before: null,
          run: (side) => side.reset(saveQ),
        ),
        (
          name: 'a reset of a file that is gone does nothing',
          before: null,
          run: (side) => side.reset(missing),
        ),
        (
          name: 'a sync with no hash',
          before: null,
          run: (side) => side.save(saveQ, 5, 6, 7),
        ),
        (
          name: 'changed on both sides after it',
          before: null,
          run: (side) => side.mark(saveQ),
        ),
        (
          name: 'a sync with a revision after a version seen',
          before: null,
          run: (side) async {
            await side.seen(saveQ, 'h4', 't4', cloud: 9);
            await side.save(saveQ, 8, 9, 10, hash: 'c', revision: 12);
            return null;
          },
        ),
      ];
    });

    Future<Map<String, Object?>> observe(_Side side) async => {
      for (final path in [saveP, saveQ, missing])
        p.basename(path): await side.observe(path),
    };

    /// Runs [history] from step [from] on both facades, comparing what each
    /// step returns and what NeoSync then reads.
    Future<void> replay({int from = 0}) async {
      const legacy = _Side(true);
      const current = _Side(false);
      expect(
        await observe(current),
        await observe(legacy),
        reason: 'before step $from',
      );
      for (final step in history.skip(from)) {
        step.before?.call();
        final was = await step.run(legacy);
        final now = await step.run(current);
        expect(now, was, reason: '${step.name}: what it returns');
        expect(
          await observe(current),
          await observe(legacy),
          reason: '${step.name}: what is read after it',
        );
      }
    }

    test('one history of calls reads the same after every step', () async {
      await replay();

      expect(await legacyRows(_neoSync), hasLength(2));
      expect(await items(), hasLength(2));
      expect(await remotes(), hasLength(2));
      for (final remote in await remotes()) {
        expect(remote['scope'], '', reason: 'no account registered');
        expect(remote['server_time'], isNull);
      }
      for (final item in await items()) {
        expect(item['file_time'], isNull, reason: "the engine's, not touched");
        expect(item['file_size'], isNull);
        expect(item['file_hash'], isNull);
      }
    });

    for (final copyAt in [1, 3, 6, 9, 12]) {
      test('written the old way up to step $copyAt, copied as v205 does, then '
          'the new way: reads the same', () async {
        const legacy = _Side(true);
        for (final step in history.take(copyAt)) {
          step.before?.call();
          await step.run(legacy);
        }

        copyNeoSync();

        await replay(from: copyAt);
      });
    }

    test(
      'the fields map onto the remote, the server time left empty',
      () async {
        await SyncRepository.saveSyncState(
          _neoSync,
          saveP,
          1000,
          2000,
          10,
          fileHash: 'a',
          remoteRevision: 3,
          seenCloudHash: 'x',
          seenLocalToken: 'y',
        );

        final remote = SyncRemote.fromRow((await remotes()).single);
        expect(remote.provider, _neoSync);
        expect(remote.scope, '');
        expect(remote.syncedFileTime, 1000);
        expect(remote.syncedCloudTime, 2000);
        expect(remote.syncedFileSize, 10);
        expect(remote.baseHash, 'a');
        expect(remote.baseRevision, 3);
        expect(remote.seenHash, 'x');
        expect(remote.seenLocalToken, 'y');
        expect(remote.serverTime, isNull);
        expect(remote.serverId, isNull);
        expect(remote.state, isNull);
        expect((await items()).single['path'], saveP);
        expect(await legacyRows(_neoSync), isEmpty, reason: 'nothing old');
      },
    );

    test("RomM's records are its own remotes, apart from NeoSync's", () async {
      await SyncRepository.saveSyncState('romm', saveP, 1, 2, 3, fileHash: 'r');

      // In the save-sync record since NEO-321, no longer in the old table.
      expect(await legacyRows('romm'), isEmpty);
      expect((await remotes()).single['provider'], 'romm');
      expect(
        (await SyncRepository.getSyncState('romm', saveP))?['file_hash'],
        'r',
      );
      expect(await SyncRepository.getSyncState(_neoSync, saveP), isNull);
    });
  });

  // Intended differences: one item per file, so spellings of one file share
  // one record.
  group('spellings of one file', () {
    late String listed;
    late String normalised;

    setUp(() {
      listed = p.join(dir.path, 'x', '..', 'Game.srm');
      normalised = p.join(dir.path, 'Game.srm');
    });

    test(
      'share one record, where the old facade kept one per spelling',
      () async {
        for (final side in [const _Side(true), const _Side(false)]) {
          await side.save(normalised, 1, 1, 1, hash: 'normalised');
          await side.save(listed, 2, 2, 2, hash: 'listed');
        }

        expect(
          (await LegacySyncRepository.getSyncState(
            _neoSync,
            normalised,
          ))?['file_hash'],
          'normalised',
        );
        // The later write replaced the one record.
        expect(
          (await SyncRepository.getSyncState(
            _neoSync,
            normalised,
          ))?['file_hash'],
          'listed',
        );
        expect(await items(), hasLength(1));
        expect(await remotes(), hasLength(1));
      },
    );

    test('a file with a record under each spelling reads the one written '
        'last once copied', () async {
      await LegacySyncRepository.saveSyncState(
        _neoSync,
        listed,
        2,
        2,
        2,
        fileHash: 'listed',
      );
      await LegacySyncRepository.saveSyncState(
        _neoSync,
        normalised,
        1,
        1,
        1,
        fileHash: 'normalised',
      );
      // Read first, the listed spelling's record was the one used.
      expect(
        (await LegacySyncRepository.getSyncRecord(
          _neoSync,
          listed,
        ))?['file_hash'],
        'listed',
      );

      copyNeoSync();

      for (final path in [listed, normalised]) {
        expect(
          (await SyncRepository.getSyncRecord(_neoSync, path))?['file_hash'],
          'normalised',
        );
      }
    });

    test('a cloud version seen is written into the one record', () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        normalised,
        1,
        1,
        1,
        fileHash: 'h',
        remoteRevision: 4,
      );

      expect(
        await SyncRepository.recordCloudVersionSeen(
          _neoSync,
          listed,
          'cloud',
          localToken: 't',
        ),
        isTrue,
      );

      final record = await SyncRepository.getSyncState(_neoSync, normalised);
      expect(record?['seen_cloud_hash'], 'cloud');
      expect(record?['remote_revision'], 4);
      expect(await remotes(), hasLength(1));
    });

    test("getSyncState finds the record under Android's other spelling of "
        'the file', () async {
      SavePathPlatform.debugCurrentOverride = SavePathPlatform.android;
      await SyncRepository.saveSyncState(
        _neoSync,
        '/sdcard/RetroArch/saves/Game.srm',
        1,
        2,
        3,
        fileHash: 'h',
      );

      final record = await SyncRepository.getSyncState(
        _neoSync,
        '/storage/emulated/0/RetroArch/saves/Game.srm',
      );
      expect(record?['file_hash'], 'h');
      expect(record?['file_path'], '/sdcard/RetroArch/saves/Game.srm');
      expect(
        await LegacySyncRepository.getSyncState(
          _neoSync,
          '/storage/emulated/0/RetroArch/saves/Game.srm',
        ),
        isNull,
        reason: 'the old facade read the exact spelling only',
      );
    });
  });

  group("the engine's fields", () {
    for (final (name, account) in [
      ('with no account', null),
      ('under an account', SyncScope.neoSync('user-a')),
    ]) {
      test('a write keeps the server id and the state, $name, and replaces '
          'the rest', () async {
        if (account != null) {
          SyncRepository.registerNeoSyncAccount(() async => account);
        }
        final save = p.join(dir.path, 'Game.srm');
        await SyncRepository.saveSyncState(
          _neoSync,
          save,
          100,
          200,
          10,
          fileHash: 'first',
          remoteRevision: 3,
          seenCloudHash: 'seen',
          seenLocalToken: 'core',
        );
        // As the engine will set them (phases D and E).
        await db.execute(
          "UPDATE app_sync_remotes SET server_id = 'file-7', state = 'synced', "
          "seen_server_id = 'file-8', seen_server_time = 77, "
          "seen_server_size = 78",
        );

        await SyncRepository.saveSyncState(
          _neoSync,
          save,
          300,
          400,
          20,
          fileHash: 'second',
        );

        final remote = (await remotes()).single;
        expect(remote['server_id'], 'file-7');
        expect(remote['state'], 'synced');
        expect(remote['base_hash'], 'second');
        expect(remote['base_revision'], isNull, reason: 'replaced, as before');
        expect(remote['seen_hash'], isNull, reason: 'replaced, as before');
        expect(remote['seen_local_token'], isNull);
        expect(remote['seen_server_id'], isNull, reason: 'goes with the hash');
        expect(remote['seen_server_time'], isNull);
        expect(remote['seen_server_size'], isNull);
        expect(remote['synced_file_time'], 300);
        expect(remote['synced_cloud_time'], 400);
        expect(remote['synced_file_size'], 20);
        expect(remote['scope'], account?.key ?? '');
      });
    }
  });

  group('the NeoSync account', () {
    final accountA = SyncScope.neoSync('user-a');
    final accountB = SyncScope.neoSync('user-b');
    SyncScope? signedIn;
    late String save;

    setUp(() async {
      save = p.join(dir.path, 'Game.srm');
      signedIn = accountA;
      SyncRepository.registerNeoSyncAccount(() async => signedIn);
      // A record from before the move, copied by v205 with no account.
      await LegacySyncRepository.saveSyncState(
        _neoSync,
        save,
        100,
        200,
        10,
        fileHash: 'copied',
        remoteRevision: 1,
      );
      copyNeoSync();
    });

    Future<String?> hashRead() async =>
        (await SyncRepository.getSyncRecord(_neoSync, save))?['file_hash']
            as String?;

    test('the record copied with no account is read until the account has '
        'one', () async {
      expect(await hashRead(), 'copied');
      expect(await SyncRepository.knownNeverSynced(_neoSync, save), isFalse);
      expect((await remotes()).single['scope'], '');
    });

    test("the account's first write claims the unscoped remote rather than "
        'adding one', () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        1,
        2,
        3,
        fileHash: 'a',
      );

      final all = await remotes();
      expect(all, hasLength(1));
      expect(all.single['scope'], accountA.key);
      expect(all.single['base_hash'], 'a');
      expect(await hashRead(), 'a');
    });

    test("the account's own remote is read before the unscoped one", () async {
      // An unscoped remote and the account's own, side by side (one written
      // by a second engine, say, with no account registered).
      final item = (await items()).single['id']! as int;
      await SyncRecordRepository.saveRemote(
        SyncRemote(
          itemId: item,
          provider: _neoSync,
          scope: accountA.key,
          baseHash: 'own',
        ),
      );

      expect(await hashRead(), 'own');
    });

    test('after switching accounts each save is met for the first time, and '
        "switching back finds the first account's records as it left "
        'them', () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        1,
        2,
        3,
        fileHash: 'a',
      );

      signedIn = accountB;
      expect(await hashRead(), isNull, reason: "not A's record as B's base");
      expect(await SyncRepository.knownNeverSynced(_neoSync, save), isTrue);
      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        4,
        5,
        6,
        fileHash: 'b',
      );
      expect(await hashRead(), 'b');

      signedIn = accountA;
      expect(await hashRead(), 'a');
      final record = await SyncRepository.getSyncState(_neoSync, save);
      expect(record?['local_modified_at'], 1);
      expect(record?['cloud_updated_at'], 2);
      expect(record?['file_size'], 3);
      expect(
        [for (final r in await remotes()) r['scope']],
        [accountA.key, accountB.key],
      );
    });

    test('a write claims the unscoped remote through every call that '
        'writes', () async {
      File(save).writeAsStringSync('bytes');
      expect(await SyncRepository.resetToFile(_neoSync, save), isTrue);
      expect((await remotes()).single['scope'], accountA.key);

      signedIn = accountB;
      expect(
        await SyncRepository.markChangedOnBothSides(_neoSync, save),
        isFalse,
        reason: 'B has no record of it',
      );
      expect(
        await SyncRepository.recordCloudVersionSeen(
          _neoSync,
          save,
          'cloud',
          localToken: 't',
        ),
        isTrue,
      );
      final mine = await SyncRepository.getSyncState(_neoSync, save);
      expect(mine?['file_hash'], isNull, reason: 'a blank record for B');
      expect(mine?['seen_cloud_hash'], 'cloud');
      expect(await remotes(), hasLength(2));
    });
  });

  group('with no account known', () {
    late String save;

    setUp(() async {
      save = p.join(dir.path, 'Game.srm');
      File(save).writeAsStringSync('bytes');
      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        100,
        200,
        5,
        fileHash: 'unscoped',
      );
      SyncRepository.registerNeoSyncAccount(() async => null);
    });

    Future<List<Map<String, Object?>>> unchanged() async {
      final before = await remotes();
      return before;
    }

    test('saveSyncState writes nothing', () async {
      final before = await unchanged();

      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        1,
        1,
        1,
        fileHash: 'x',
      );
      await SyncRepository.saveSyncState(
        _neoSync,
        p.join(dir.path, 'New.srm'),
        1,
        1,
        1,
      );

      expect(await remotes(), before);
    });

    test('resetToFile, markChangedOnBothSides and recordCloudVersionSeen '
        'report that nothing was written', () async {
      final before = await unchanged();

      expect(await SyncRepository.resetToFile(_neoSync, save), isFalse);
      expect(
        await SyncRepository.markChangedOnBothSides(_neoSync, save),
        isFalse,
      );
      expect(
        await SyncRepository.recordCloudVersionSeen(
          _neoSync,
          save,
          'cloud',
          localToken: 't',
        ),
        isFalse,
      );

      expect(await remotes(), before);
    });

    test('only the unscoped remote is read', () async {
      final item = (await items()).single['id']! as int;
      await SyncRecordRepository.saveRemote(
        SyncRemote(
          itemId: item,
          provider: _neoSync,
          scope: SyncScope.neoSync('user-a').key,
          baseHash: 'scoped',
        ),
      );

      expect(
        (await SyncRepository.getSyncState(_neoSync, save))?['file_hash'],
        'unscoped',
      );
    });

    test('an account that can not be told counts as none', () async {
      SyncRepository.registerNeoSyncAccount(
        () async => throw StateError('keyring locked'),
      );
      final before = await unchanged();

      expect(await SyncRepository.resetToFile(_neoSync, save), isFalse);
      expect(
        (await SyncRepository.getSyncState(_neoSync, save))?['file_hash'],
        'unscoped',
      );
      expect(await remotes(), before);
    });

    test('with no resolver registered, records are written unscoped', () async {
      SyncRepository.registerNeoSyncAccount(null);

      expect(
        await SyncRepository.markChangedOnBothSides(_neoSync, save),
        isTrue,
      );

      final remote = (await remotes()).single;
      expect(remote['scope'], '');
      expect(remote['synced_file_time'], 0);
    });
  });

  // Under a key that can't tell files apart, NeoSync keeps a
  // record per spelling, as it kept a row per spelling.
  group('a key that can not tell files apart', () {
    // macOS folds letter case, and these files don't exist, so nothing shows
    // two spellings to be one file.
    const upper = '/Saves/Game.srm';
    const lower = '/saves/game.srm';

    setUp(() {
      SavePathPlatform.debugCurrentOverride = SavePathPlatform.macos;
    });

    test("each spelling's record is its own item under the key", () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        upper,
        1,
        1,
        1,
        fileHash: 'U',
      );
      await SyncRepository.saveSyncState(
        _neoSync,
        lower,
        2,
        2,
        2,
        fileHash: 'l',
      );

      expect([for (final item in await items()) item['path']], [upper, lower]);
      expect(
        (await SyncRepository.getSyncState(_neoSync, upper))?['file_hash'],
        'U',
      );
      expect(
        (await SyncRepository.getSyncState(_neoSync, lower))?['file_hash'],
        'l',
      );
      // findItem still leaves the key alone.
      expect(
        await SyncRecordRepository.findItem(upper),
        isA<SyncItemAmbiguous>(),
      );
    });

    test('a spelling with no item of its own reads no record, and its first '
        'write adds one beside the others', () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        upper,
        1,
        1,
        1,
        fileHash: 'U',
      );
      await SyncRepository.saveSyncState(
        _neoSync,
        lower,
        2,
        2,
        2,
        fileHash: 'l',
      );
      const third = '/SAVES/GAME.SRM';

      expect(await SyncRepository.getSyncState(_neoSync, third), isNull);
      expect(await SyncRepository.knownNeverSynced(_neoSync, third), isTrue);

      await SyncRepository.saveSyncState(
        _neoSync,
        third,
        3,
        3,
        3,
        fileHash: 'T',
      );

      expect(await items(), hasLength(3));
      expect(
        (await SyncRepository.getSyncState(_neoSync, third))?['file_hash'],
        'T',
      );
      expect(
        (await SyncRepository.getSyncState(_neoSync, upper))?['file_hash'],
        'U',
      );
    });

    test('a spelling that only normalises to an item\'s path is that '
        'item', () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        upper,
        1,
        1,
        1,
        fileHash: 'U',
      );
      await SyncRepository.saveSyncState(
        _neoSync,
        lower,
        2,
        2,
        2,
        fileHash: 'l',
      );

      expect(
        (await SyncRepository.getSyncState(
          _neoSync,
          '/Saves/./Game.srm',
        ))?['file_hash'],
        'U',
      );
    });
  });

  group('errors keep the old contract', () {
    late String save;

    setUp(() async {
      save = p.join(dir.path, 'Game.srm');
      File(save).writeAsStringSync('bytes');
    });

    test('a record that can not be read reads as none, and as not known '
        'never synced', () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        1,
        1,
        1,
        fileHash: 'h',
      );
      await db.execute('DROP TABLE app_sync_remotes');

      expect(await SyncRepository.getSyncState(_neoSync, save), isNull);
      expect(await SyncRepository.getSyncRecord(_neoSync, save), isNull);
      expect(await SyncRepository.knownNeverSynced(_neoSync, save), isFalse);
    });

    test('an item that can not be looked up reads the same', () async {
      await db.execute('DROP TABLE app_sync_remotes');
      await db.execute('DROP TABLE app_sync_items');

      expect(await SyncRepository.getSyncState(_neoSync, save), isNull);
      expect(await SyncRepository.knownNeverSynced(_neoSync, save), isFalse);
    });

    test('a write that fails is not thrown', () async {
      await failWritesTo('app_sync_items');

      await expectLater(
        SyncRepository.saveSyncState(_neoSync, save, 1, 1, 1),
        completes,
      );
      expect(await remotes(), isEmpty);
    });

    test('resetToFile, markChangedOnBothSides and recordCloudVersionSeen '
        'return false when the write fails', () async {
      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        1,
        1,
        1,
        fileHash: 'h',
      );
      await failWritesTo('app_sync_remotes');

      expect(await SyncRepository.resetToFile(_neoSync, save), isFalse);
      expect(
        await SyncRepository.markChangedOnBothSides(_neoSync, save),
        isFalse,
      );
      expect(
        await SyncRepository.recordCloudVersionSeen(
          _neoSync,
          save,
          'cloud',
          localToken: 't',
        ),
        isFalse,
      );
      expect(
        (await SyncRepository.getSyncState(_neoSync, save))?['file_hash'],
        'h',
      );
    });

    test("RomM's resetToFile and markChangedOnBothSides return false when "
        'the write fails, where they returned true', () async {
      await SyncRepository.saveSyncState('romm', save, 1, 1, 1, fileHash: 'h');
      // The old facade's record, for what it answered below.
      await LegacySyncRepository.saveSyncState(
        'romm',
        save,
        1,
        1,
        1,
        fileHash: 'h',
      );
      // RomM's records are in the save-sync record since NEO-321.
      await failWritesTo('app_sync_remotes');

      expect(await SyncRepository.resetToFile('romm', save), isFalse);
      expect(
        await SyncRepository.markChangedOnBothSides('romm', save),
        isFalse,
      );
      expect(
        await SyncRepository.recordCloudVersionSeen(
          'romm',
          save,
          'cloud',
          localToken: 't',
        ),
        isFalse,
      );
      // What the old facade answered.
      expect(await LegacySyncRepository.resetToFile('romm', save), isTrue);
      expect(
        await LegacySyncRepository.markChangedOnBothSides('romm', save),
        isTrue,
      );
    });

    test('they still return true when the write succeeds', () async {
      await SyncRepository.saveSyncState('romm', save, 1, 1, 1, fileHash: 'h');
      await SyncRepository.saveSyncState(
        _neoSync,
        save,
        1,
        1,
        1,
        fileHash: 'h',
      );

      for (final provider in ['romm', _neoSync]) {
        expect(await SyncRepository.resetToFile(provider, save), isTrue);
        expect(
          await SyncRepository.markChangedOnBothSides(provider, save),
          isTrue,
        );
      }
    });
  });
}
