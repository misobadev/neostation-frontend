import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/data/datasources/sync_record_copy.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/romm_link_scope_repository.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'database_test_helper.dart';
import 'support/legacy_romm_link_scope_repository.dart';
import 'support/legacy_sync_repository.dart';

// NEO-321: RomM keeps its sync records in the save-sync record
// (app_sync_items, app_sync_remotes) behind the same SyncRepository calls and
// map, as NeoSync does since NEO-320. A record belongs to the RomM account
// its account check last recorded (app_romm_link_scope); one written before
// any account was recorded is unscoped, and the first check claims it. The
// check gives the records their account in its own transaction, where the
// old code set RomM's rows aside with the links.

const _romm = 'romm';
const _neoSync = 'neosync';

/// The keys of a record RomM reads.
const _readKeys = [
  'local_modified_at',
  'cloud_updated_at',
  'file_size',
  'file_hash',
];

Map<String, Object?>? _readable(Map<String, dynamic>? record) =>
    record == null ? null : {for (final key in _readKeys) key: record[key]};

String _md5(String text) => md5.convert(text.codeUnits).toString();

const _accountA = 'romm-account:1@1700000000';
const _accountB = 'romm-account:2@1700000000';

/// Account A, its creation time read an hour off (a time zone).
const _accountAShifted = 'romm-account:1@1700003600';

/// Account A, from an answer with no creation time.
const _accountANoTime = 'romm-account:1';

/// Another server's first account: A's id, at a time no time zone explains.
const _otherServerSameId = 'romm-account:1@1700000123';

/// The facade as it was (`app_neo_sync_state`) or as it is now, called as
/// RomM calls it.
class _Side {
  const _Side(this.legacy);

  final bool legacy;

  Future<void> save(
    String path,
    int time,
    int cloud,
    int size, {
    String? hash,
  }) async {
    // A block: the old call's Future<void> held SqliteService's answer.
    if (legacy) {
      await LegacySyncRepository.saveSyncState(
        _romm,
        path,
        time,
        cloud,
        size,
        fileHash: hash,
      );
    } else {
      await SyncRepository.saveSyncState(
        _romm,
        path,
        time,
        cloud,
        size,
        fileHash: hash,
      );
    }
  }

  Future<Map<String, dynamic>?> state(String path) => legacy
      ? LegacySyncRepository.getSyncState(_romm, path)
      : SyncRepository.getSyncState(_romm, path);

  Future<bool> reset(String path, {String? expectedHash}) => legacy
      ? LegacySyncRepository.resetToFile(
          _romm,
          path,
          expectedHash: expectedHash,
        )
      : SyncRepository.resetToFile(_romm, path, expectedHash: expectedHash);

  Future<bool> mark(String path) => legacy
      ? LegacySyncRepository.markChangedOnBothSides(_romm, path)
      : SyncRepository.markChangedOnBothSides(_romm, path);

  Future<bool> neverSynced(String path) => legacy
      ? LegacySyncRepository.knownNeverSynced(_romm, path)
      : SyncRepository.knownNeverSynced(_romm, path);

  /// A state the server holds that another core wrote, refused while the
  /// file changed here since its last sync: as RomM records it, this side
  /// as recorded, the server's time taken.
  Future<void> refusedChangedHere(String path, int serverTime, int size) async {
    final recorded = await state(path);
    await save(
      path,
      (recorded?['local_modified_at'] as int?) ?? 0,
      serverTime,
      (recorded?['file_size'] as int?) ?? size,
      hash: recorded?['file_hash'] as String?,
    );
  }

  /// RomM's read of a shared memory card: under the path as listed and
  /// normalised, the later file time when both are kept.
  Future<Map<String, dynamic>?> card(String path) async {
    final normalised = p.normalize(p.absolute(path));
    Map<String, dynamic>? newest;
    for (final key in {path, normalised}) {
      final record = await state(key);
      if (record == null) continue;
      int at(Map<String, dynamic> r) => (r['local_modified_at'] as int?) ?? 0;
      if (newest == null || at(record) > at(newest)) newest = record;
    }
    return newest;
  }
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
    dir = await Directory.systemTemp.createTemp('romm_sync_record_');
  });

  tearDown(() async {
    SyncRepository.debugRommAfterAccountRead = null;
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

  /// Records [scope] as the RomM account, as an account check left it.
  Future<void> recordAccount(String scope) => db.insert('app_romm_link_scope', {
    'id': 1,
    'scope': scope,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  /// Copies RomM's rows of `app_neo_sync_state` into the record, as
  /// migration v208 does.
  void copyRomm() => SyncRecordCopy.copyProvider(db.rawDb, _romm);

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

  /// Adds RomM's remote for [path] under exactly [scope], with [hash] as its
  /// base. Inserted directly: the repository's own writes take another form
  /// of an account's time for the account.
  Future<int> addRemote(String path, String scope, String hash) async {
    final item = await SyncRecordRepository.findOrCreateItemForSpelling(path);
    return db.insert('app_sync_remotes', {
      'item_id': item.id,
      'provider': _romm,
      'scope': scope,
      'base_hash': hash,
    });
  }

  Future<String?> hashRead(String path) async =>
      (await SyncRepository.getSyncState(_romm, path))?['file_hash'] as String?;

  Future<Map<String, String>> scopesByHash() async => {
    for (final remote in await remotes())
      if (remote['provider'] == _romm)
        remote['base_hash'] as String: remote['scope'] as String,
  };

  group('parity with the old facade', () {
    late String game;
    late String state;
    late String cardListed;
    late String cardNormalised;
    late String missing;
    late List<_Step> history;

    setUp(() {
      game = p.join(dir.path, 'Game.srm');
      state = p.join(dir.path, 'Game.state1');
      // A shared card as a listing gives it, and as a download placed by
      // folder records it.
      cardListed = p.join(dir.path, '.', 'Mcd001.ps2');
      cardNormalised = p.join(dir.path, 'Mcd001.ps2');
      missing = p.join(dir.path, 'Missing.srm');
      File(game).writeAsStringSync('one');
      File(state).writeAsStringSync('state');
      File(cardNormalised).writeAsStringSync('card');
      history = [
        (
          name: 'changed on both sides with no record does nothing',
          before: null,
          run: (side) => side.mark(game),
        ),
        (
          name: 'a reset with no record records the file, download again',
          before: null,
          run: (side) => side.reset(game),
        ),
        (
          name: 'an upload records the file and the server time',
          before: null,
          run: (side) => side.save(game, 1000, 2000, 10, hash: 'a'),
        ),
        (
          name: 'a skip records the file and leaves the server time',
          before: null,
          run: (side) => side.save(game, 1100, 2000, 10, hash: 'a'),
        ),
        (
          name: 'a record from before hashes were kept',
          before: null,
          run: (side) => side.save(state, 5, 6, 7),
        ),
        (
          name: 'a state refused while changed here keeps this side',
          before: null,
          run: (side) => side.refusedChangedHere(state, 9000, 5),
        ),
        (
          name: 'a state refused while unchanged here records the file',
          before: null,
          run: (side) => side.save(state, 9050, 9100, 5, hash: _md5('state')),
        ),
        (
          name: 'a card downloaded by folder records the normalised path',
          before: null,
          run: (side) => side.save(cardNormalised, 3000, 4000, 4, hash: 'c'),
        ),
        (
          name: 'a card changed on both sides, through its listed path',
          before: null,
          run: (side) => side.mark(cardListed),
        ),
        (
          name: 'a card reset through its listed path',
          before: null,
          run: (side) => side.reset(cardListed),
        ),
        (
          name: 'a reset to a file that changed since is refused',
          before: null,
          run: (side) => side.reset(game, expectedHash: 'not-its-hash'),
        ),
        (
          name: 'a reset to the file as expected',
          before: () => File(game).writeAsStringSync('two'),
          run: (side) => side.reset(game, expectedHash: _md5('two')),
        ),
        (
          name: 'a reset of a file that is gone does nothing',
          before: null,
          run: (side) => side.reset(missing),
        ),
        (
          name: 'changed on both sides',
          before: null,
          run: (side) => side.mark(game),
        ),
        (
          name: 'a download to download again: cloud time 0',
          before: null,
          run: (side) => side.save(game, 1200, 0, 12, hash: 'b'),
        ),
        (
          name: 'a sync after it',
          before: null,
          run: (side) => side.save(game, 1300, 5000, 13, hash: 'c'),
        ),
      ];
    });

    /// What RomM reads, through every read it makes.
    Future<Map<String, Object?>> observe(_Side side) async => {
      for (final path in [game, state, missing])
        p.basename(path): {
          'getSyncState': _readable(await side.state(path)),
          'knownNeverSynced': await side.neverSynced(path),
        },
      'card': {
        'getSyncState': _readable(await side.state(cardNormalised)),
        'card record': _readable(await side.card(cardListed)),
        'knownNeverSynced listed': await side.neverSynced(cardListed),
        'knownNeverSynced normalised': await side.neverSynced(cardNormalised),
      },
    };

    /// Runs [history] from step [from] on both facades, comparing what each
    /// step returns and what RomM then reads.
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

    for (final account in [null, _accountA]) {
      final under = account == null ? 'with no account' : 'under an account';

      test('one history of calls reads the same after every step, '
          '$under', () async {
        if (account != null) await recordAccount(account);

        await replay();

        expect(await legacyRows(_romm), isNotEmpty);
        expect(await legacyRows(_neoSync), isEmpty);
        expect(await items(), hasLength(3), reason: 'game, state, card');
        final all = await remotes();
        expect(all, hasLength(3));
        for (final remote in all) {
          expect(remote['provider'], _romm);
          expect(remote['scope'], account ?? '');
        }
        for (final item in await items()) {
          expect(item['file_time'], isNull, reason: "the engine's");
          expect(item['file_size'], isNull);
          expect(item['file_hash'], isNull);
        }
      });

      for (final copyAt in [1, 3, 6, 9, 11, 14]) {
        test('written the old way up to step $copyAt, copied as v208 does, '
            'then the new way: reads the same, $under', () async {
          if (account != null) await recordAccount(account);
          const legacy = _Side(true);
          for (final step in history.take(copyAt)) {
            step.before?.call();
            await step.run(legacy);
          }

          copyRomm();

          await replay(from: copyAt);
          for (final remote in await remotes()) {
            expect(remote['scope'], account ?? '');
          }
        });
      }
    }

    test('nothing is written to the old table', () async {
      await replay();

      expect(
        await legacyRows(_romm),
        isNotEmpty,
        reason: 'the old facade wrote',
      );
      await db.delete('app_neo_sync_state');
      for (final step in history) {
        step.before?.call();
        await step.run(const _Side(false));
      }
      expect(await legacyRows(_romm), isEmpty);
    });
  });

  // Intended differences: one item per file, so spellings of one file share
  // one record.
  group('spellings of one file', () {
    late String listed;
    late String normalised;

    setUp(() {
      listed = p.join(dir.path, 'x', '..', 'Mcd001.ps2');
      normalised = p.join(dir.path, 'Mcd001.ps2');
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
            _romm,
            normalised,
          ))?['file_hash'],
          'normalised',
        );
        // The later write replaced the one record.
        expect(await hashRead(normalised), 'listed');
        expect(await hashRead(listed), 'listed');
        expect(await items(), hasLength(1));
        expect(await remotes(), hasLength(1));
      },
    );

    test('a card kept under both spellings, the one written last with the '
        'earlier file time: the copy keeps the one written last, where '
        "RomM's card read chose the later file time", () async {
      await LegacySyncRepository.saveSyncState(
        _romm,
        listed,
        2000,
        20,
        2,
        fileHash: 'later-time',
      );
      await LegacySyncRepository.saveSyncState(
        _romm,
        normalised,
        1000,
        10,
        1,
        fileHash: 'written-last',
      );
      expect(
        (await const _Side(true).card(listed))?['file_hash'],
        'later-time',
      );

      copyRomm();

      expect(
        (await const _Side(false).card(listed))?['file_hash'],
        'written-last',
      );
      expect(await hashRead(listed), 'written-last');
      expect(await hashRead(normalised), 'written-last');
    });

    test("getSyncState finds the record under Android's other spelling of "
        'the file', () async {
      SavePathPlatform.debugCurrentOverride = SavePathPlatform.android;
      await SyncRepository.saveSyncState(
        _romm,
        '/sdcard/RetroArch/saves/Game.srm',
        1,
        2,
        3,
        fileHash: 'h',
      );

      expect(
        await hashRead('/storage/emulated/0/RetroArch/saves/Game.srm'),
        'h',
      );
      expect(
        await LegacySyncRepository.getSyncState(
          _romm,
          '/storage/emulated/0/RetroArch/saves/Game.srm',
        ),
        isNull,
        reason: 'the old facade read the exact spelling only',
      );
    });
  });

  group('the server time', () {
    late String save;

    setUp(() => save = p.join(dir.path, 'Game.srm'));

    Future<Object?> serverTime() async =>
        (await remotes()).single['server_time'];

    test('follows the cloud time a write records, none for 0', () async {
      await SyncRepository.saveSyncState(
        _romm,
        save,
        1,
        2000,
        3,
        fileHash: 'a',
      );
      expect(await serverTime(), 2000);

      await SyncRepository.saveSyncState(_romm, save, 1, 0, 3, fileHash: 'a');
      expect(await serverTime(), isNull, reason: '0 is "download again"');

      await SyncRepository.saveSyncState(
        _romm,
        save,
        1,
        3000,
        3,
        fileHash: 'a',
      );
      expect(await serverTime(), 3000);
    });

    test('replaces a server time the engine set, as the copy would have '
        'set it', () async {
      await SyncRepository.saveSyncState(
        _romm,
        save,
        1,
        2000,
        3,
        fileHash: 'a',
      );
      await db.execute('UPDATE app_sync_remotes SET server_time = 999');

      await SyncRepository.saveSyncState(_romm, save, 1, 0, 3, fileHash: 'a');
      expect(await serverTime(), isNull);

      await db.execute('UPDATE app_sync_remotes SET server_time = 999');
      await SyncRepository.saveSyncState(
        _romm,
        save,
        1,
        4000,
        3,
        fileHash: 'a',
      );
      expect(await serverTime(), 4000);
    });

    test('a reset, and a save changed on both sides, record none', () async {
      File(save).writeAsStringSync('bytes');
      await SyncRepository.saveSyncState(
        _romm,
        save,
        1,
        2000,
        3,
        fileHash: 'a',
      );

      expect(await SyncRepository.markChangedOnBothSides(_romm, save), isTrue);
      expect(await serverTime(), isNull);

      await db.execute('UPDATE app_sync_remotes SET server_time = 999');
      expect(await SyncRepository.resetToFile(_romm, save), isTrue);
      expect(await serverTime(), isNull);
    });

    test("NeoSync's writes still leave it alone", () async {
      await SyncRepository.saveSyncState(_neoSync, save, 1, 2000, 3);
      expect(await serverTime(), isNull);
      await db.execute('UPDATE app_sync_remotes SET server_time = 999');

      await SyncRepository.saveSyncState(_neoSync, save, 4, 5000, 6);

      expect(await serverTime(), 999);
    });
  });

  group("the engine's fields", () {
    for (final (name, account) in [
      ('with no account', null),
      ('under an account', _accountA),
    ]) {
      test('a write keeps the server id, the state, the base revision and '
          'the seen version, $name, and replaces the rest', () async {
        if (account != null) await recordAccount(account);
        final save = p.join(dir.path, 'Game.srm');
        await SyncRepository.saveSyncState(
          _romm,
          save,
          100,
          200,
          10,
          fileHash: 'first',
        );
        // As the engine will set them (phases D and E).
        await db.execute(
          "UPDATE app_sync_remotes SET server_id = 'asset-7', state = 'synced', "
          "base_revision = 4, seen_hash = 'seen', seen_local_token = 'core', "
          "seen_server_id = 'asset-8', seen_server_time = 77, "
          "seen_server_size = 78",
        );

        await SyncRepository.saveSyncState(
          _romm,
          save,
          300,
          400,
          20,
          fileHash: 'second',
        );

        final remote = (await remotes()).single;
        expect(remote['server_id'], 'asset-7');
        expect(remote['state'], 'synced');
        expect(remote['base_revision'], 4);
        expect(remote['seen_hash'], 'seen');
        expect(remote['seen_local_token'], 'core');
        expect(remote['seen_server_id'], 'asset-8');
        expect(remote['seen_server_time'], 77);
        expect(remote['seen_server_size'], 78);
        expect(remote['base_hash'], 'second');
        expect(remote['synced_file_time'], 300);
        expect(remote['synced_cloud_time'], 400);
        expect(remote['synced_file_size'], 20);
        expect(remote['server_time'], 400);
        expect(remote['scope'], account ?? '');
      });
    }

    test('a write with no hash clears the base hash, as the row was '
        'replaced', () async {
      final save = p.join(dir.path, 'Game.srm');
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'h');

      await SyncRepository.saveSyncState(_romm, save, 4, 5, 6);

      expect((await remotes()).single['base_hash'], isNull);
    });
  });

  group('the RomM account', () {
    late String save;

    setUp(() => save = p.join(dir.path, 'Game.srm'));

    test('with none recorded yet, records are written and read '
        'unscoped', () async {
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'u');

      expect((await remotes()).single['scope'], '');
      expect(await hashRead(save), 'u');
    });

    test('a write under the account recorded claims the unscoped remote '
        'rather than adding one', () async {
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'u');
      await recordAccount(_accountA);
      expect(await hashRead(save), 'u', reason: 'read until claimed');

      await SyncRepository.saveSyncState(_romm, save, 4, 5, 6, fileHash: 'a');

      final all = await remotes();
      expect(all, hasLength(1));
      expect(all.single['scope'], _accountA);
      expect(await hashRead(save), 'a');
    });

    test("the account's own remote is read before the unscoped one", () async {
      await addRemote(save, '', 'unscoped');
      await addRemote(save, _accountA, 'own');
      await recordAccount(_accountA);

      expect(await hashRead(save), 'own');
    });

    test("a remote under another form of the account's time is not read, "
        "and a write adds the account's own under its exact scope", () async {
      // The account check moves an account's remotes to the form it records;
      // one left under another form is not read in this one.
      await addRemote(save, _accountAShifted, 'shifted');
      await recordAccount(_accountA);

      expect(await hashRead(save), isNull);
      expect(await SyncRepository.knownNeverSynced(_romm, save), isTrue);
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'a');
      expect(await scopesByHash(), {
        'shifted': _accountAShifted,
        'a': _accountA,
      });
      expect(await hashRead(save), 'a');
    });

    test("an account recorded with no time reads only its own remote, not "
        "another server's with the same id", () async {
      await addRemote(save, _otherServerSameId, 'other server');
      await recordAccount(_accountANoTime);

      expect(await hashRead(save), isNull);
      expect(await SyncRepository.knownNeverSynced(_romm, save), isTrue);
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'a');
      expect(await scopesByHash(), {
        'other server': _otherServerSameId,
        'a': _accountANoTime,
      });
    });

    test("another account's remote is never read", () async {
      await addRemote(save, _accountB, 'b');
      await recordAccount(_accountA);

      expect(await hashRead(save), isNull);
      expect(await SyncRepository.knownNeverSynced(_romm, save), isTrue);
    });

    for (final (name, recorded) in [
      ('that is no account', 'garbage'),
      ("that is NeoSync's", 'neosync-user:42'),
    ]) {
      test('an account recorded $name reads as no record, not known never '
          'synced, and nothing is written', () async {
        File(save).writeAsStringSync('bytes');
        await addRemote(save, '', 'unscoped');
        await recordAccount(recorded);
        final before = await remotes();

        expect(await SyncRepository.getSyncState(_romm, save), isNull);
        expect(await SyncRepository.knownNeverSynced(_romm, save), isFalse);
        await SyncRepository.saveSyncState(_romm, save, 1, 2, 3);
        expect(await SyncRepository.resetToFile(_romm, save), isFalse);
        expect(
          await SyncRepository.markChangedOnBothSides(_romm, save),
          isFalse,
        );
        expect(await remotes(), before);
        expect(await SyncRepository.rommRecordAccount(), (
          known: false,
          key: null,
        ));
      });
    }

    test('an account that can not be read counts the same', () async {
      File(save).writeAsStringSync('bytes');
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'u');
      await db.execute('DROP TABLE app_romm_link_scope');

      expect(await SyncRepository.getSyncState(_romm, save), isNull);
      expect(await SyncRepository.knownNeverSynced(_romm, save), isFalse);
      expect(await SyncRepository.resetToFile(_romm, save), isFalse);
      expect((await remotes()).single['base_hash'], 'u');
    });

    test('rommRecordAccount tells the account recorded', () async {
      expect(await SyncRepository.rommRecordAccount(), (
        known: true,
        key: null,
      ));
      await recordAccount(_accountA);
      expect(await SyncRepository.rommRecordAccount(), (
        known: true,
        key: _accountA,
      ));
    });

    /// Runs [check] once, between the next RomM call's read of the account
    /// and its use of the record.
    void checkInBetween(Future<void> Function() check) {
      SyncRepository.debugRommAfterAccountRead = () async {
        SyncRepository.debugRommAfterAccountRead = null;
        await check();
      };
    }

    test('a read the first account check overtakes is made again under the '
        'account', () async {
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'u');
      checkInBetween(() => RommLinkScopeRepository.adopt(_accountA));

      expect(await hashRead(save), 'u');
      expect(await scopesByHash(), {'u': _accountA});
    });

    test(
      "a read another account's sign-in overtakes is made again under "
      'that account, and never answers with the first account\'s record',
      () async {
        await RommLinkScopeRepository.adopt(_accountA);
        await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'a');
        checkInBetween(() => RommLinkScopeRepository.adopt(_accountB));

        expect(await hashRead(save), isNull);
        expect(await scopesByHash(), {'a': _accountA});
      },
    );

    test('a read made while another account signs in never sees that '
        "account recorded with the first account's records", () async {
      const bShifted = 'romm-account:2@1700003600';
      await RommLinkScopeRepository.adopt(_accountA);
      for (var i = 0; i < 20; i++) {
        final path = p.join(dir.path, 'Game $i.srm');
        // The first account's record, read through the fallback, and the
        // arriving account's own under another form of its time.
        await addRemote(path, '', 'u$i');
        await addRemote(path, bShifted, 'b$i');
      }
      var done = false;
      final check = RommLinkScopeRepository.adopt(_accountB)
          .whenComplete(() => done = true);
      final wrong = <String>[];
      for (var i = 0; !done && i < 5000; i++) {
        final before = await SyncRepository.rommRecordAccount();
        final hash = await hashRead(p.join(dir.path, 'Game ${i % 20}.srm'));
        final after = await SyncRepository.rommRecordAccount();
        // Recorded as the arriving account from start to end: only its own
        // record may come back.
        if (before.key == _accountB &&
            after.key == _accountB &&
            hash != 'b${i % 20}') {
          wrong.add('$i: $hash');
        }
        if (i % 10 == 9) await Future<void>.delayed(Duration.zero);
      }
      await check;

      expect(wrong, isEmpty);
      for (var i = 0; i < 20; i++) {
        expect(await hashRead(p.join(dir.path, 'Game $i.srm')), 'b$i');
      }
    });

    test('a write that read no account and lands after the first check '
        "claimed the account's record is written into that record; the "
        'unscoped remote it left is read by no one, and goes with the '
        'account at the next switch', () async {
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'u');
      checkInBetween(() => RommLinkScopeRepository.adopt(_accountA));

      await SyncRepository.saveSyncState(
        _romm,
        save,
        4,
        5,
        6,
        fileHash: 'late',
      );

      final left = (await remotes()).singleWhere((r) => r['scope'] == '');
      expect(left['base_hash'], 'late');
      expect(await hashRead(save), 'late', reason: "the account's own");
      final own = (await remotes()).singleWhere((r) => r['scope'] == _accountA);
      expect(own['synced_file_time'], 4);

      await RommLinkScopeRepository.adopt(_accountB);
      expect(await hashRead(save), isNull, reason: "not A's for B");
      expect(await SyncRepository.knownNeverSynced(_romm, save), isTrue);
      expect(
        (await remotes()).where((r) => r['scope'] == ''),
        isEmpty,
        reason: 'set aside with the account leaving',
      );
      await RommLinkScopeRepository.adopt(_accountA);
      expect(await hashRead(save), 'late');
    });

    test('a write that read no account, for a save with no record, lands '
        "where the account reads it", () async {
      checkInBetween(() => RommLinkScopeRepository.adopt(_accountA));

      await SyncRepository.saveSyncState(
        _romm,
        save,
        4,
        5,
        6,
        fileHash: 'late',
      );

      expect(await scopesByHash(), {'late': _accountA});
      expect(await hashRead(save), 'late');
      await RommLinkScopeRepository.adopt(_accountB);
      expect(await hashRead(save), isNull);
    });

    test("a write another account's sign-in overtakes stays with the "
        'account it was made under', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'a');
      checkInBetween(() => RommLinkScopeRepository.adopt(_accountB));

      await SyncRepository.saveSyncState(
        _romm,
        save,
        4,
        5,
        6,
        fileHash: 'late',
      );

      expect(await hashRead(save), isNull);
      expect(await scopesByHash(), {'late': _accountA});
      await RommLinkScopeRepository.adopt(_accountA);
      expect(await hashRead(save), 'late');
    });

    test('a write the check that moves the account to another form '
        'overtakes lands under the new form', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await SyncRepository.saveSyncState(_romm, save, 1, 2, 3, fileHash: 'a');
      checkInBetween(() => RommLinkScopeRepository.adopt(_accountAShifted));

      await SyncRepository.saveSyncState(
        _romm,
        save,
        4,
        5,
        6,
        fileHash: 'late',
      );

      expect(await hashRead(save), 'late');
      final own = (await remotes()).singleWhere(
        (r) => r['scope'] == _accountAShifted,
      );
      expect(own['synced_file_time'], 4);
    });

    test('a read made while the first account check runs always finds the '
        'record', () async {
      for (var i = 0; i < 20; i++) {
        await SyncRepository.saveSyncState(
          _romm,
          p.join(dir.path, 'Game $i.srm'),
          1,
          2,
          3,
          fileHash: 'h$i',
        );
      }
      var done = false;
      final check = RommLinkScopeRepository.adopt(_accountA)
          .whenComplete(() => done = true);
      final read = <String?>[];
      // Reads at every turn while the check runs, and now and then lets a
      // timer run too, so neither can starve the other.
      for (var i = 0; !done && i < 5000; i++) {
        read.add(await hashRead(p.join(dir.path, 'Game ${i % 20}.srm')));
        if (i % 10 == 9) await Future<void>.delayed(Duration.zero);
      }
      await check;

      expect(read, isNotEmpty);
      expect(read, everyElement(isNotNull));
    });
  });

  group('the account check', () {
    late String game;
    late String card;

    setUp(() {
      game = p.join(dir.path, 'Game.srm');
      card = p.join(dir.path, 'Mcd001.ps2');
    });

    test('the first check claims every unscoped RomM remote, and no '
        "NeoSync's", () async {
      await SyncRepository.saveSyncState(_romm, game, 1, 2, 3, fileHash: 'g');
      await SyncRepository.saveSyncState(_romm, card, 1, 2, 3, fileHash: 'c');
      await SyncRepository.saveSyncState(
        _neoSync,
        game,
        1,
        2,
        3,
        fileHash: 'n',
      );

      final result = await RommLinkScopeRepository.adopt(_accountA);

      expect(result.change, RommScopeChange.adopted);
      expect(await scopesByHash(), {'g': _accountA, 'c': _accountA});
      final neoSync = (await remotes()).singleWhere(
        (r) => r['provider'] == _neoSync,
      );
      expect(neoSync['scope'], '');
      expect(await hashRead(game), 'g');
    });

    test('at the first check, an unscoped remote beside the account\'s own '
        'is set aside, not left for the next account', () async {
      await addRemote(game, _accountA, 'own');
      final unscoped = await addRemote(game, '', 'unscoped');

      await RommLinkScopeRepository.adopt(_accountA);

      expect(await scopesByHash(), {
        'own': _accountA,
        'unscoped': '${SyncRecordRepository.setAsidePrefix}$unscoped',
      });
      expect(await hashRead(game), 'own');
      await RommLinkScopeRepository.adopt(_accountB);
      expect(await hashRead(game), isNull);
      expect(await SyncRepository.knownNeverSynced(_romm, game), isTrue);
    });

    test('the same account in another form takes its remotes with it, every '
        'form of it, and leaves other accounts\' alone', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await addRemote(game, _accountA, 'old form');
      await addRemote(card, 'romm-account:1@1700007200', 'another form');
      await addRemote(p.join(dir.path, 'B.srm'), _accountB, 'b');
      await addRemote(p.join(dir.path, 'C.srm'), _otherServerSameId, 'c');

      final result = await RommLinkScopeRepository.adopt(_accountAShifted);

      expect(result.change, RommScopeChange.unchanged);
      expect(await scopesByHash(), {
        'old form': _accountAShifted,
        'another form': _accountAShifted,
        'b': _accountB,
        'c': _otherServerSameId,
      });
      expect(await hashRead(game), 'old form');
      expect(await hashRead(card), 'another form');
    });

    test('the same account in another form, with a remote already under the '
        'new form: the one it read keeps the record, the other is set '
        'aside', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await addRemote(game, _accountA, 'read');
      final other = await addRemote(game, _accountAShifted, 'under new form');
      expect(await hashRead(game), 'read');

      await RommLinkScopeRepository.adopt(_accountAShifted);

      expect(await scopesByHash(), {
        'read': _accountAShifted,
        'under new form': '${SyncRecordRepository.setAsidePrefix}$other',
      });
      expect(await hashRead(game), 'read');
    });

    test('an answer with no time takes the account\'s remotes, not another '
        "server's with the same id", () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await addRemote(game, _accountA, 'a');
      await addRemote(card, _otherServerSameId, 'other server');

      await RommLinkScopeRepository.adopt(_accountANoTime);

      expect(await scopesByHash(), {
        'a': _accountANoTime,
        'other server': _otherServerSameId,
      });
    });

    test('another account: the unscoped remotes go with the account '
        'leaving', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      // Written with no account recorded, as by a second engine.
      await addRemote(game, '', 'unscoped');

      final result = await RommLinkScopeRepository.adopt(_accountB);

      expect(result.change, RommScopeChange.switched);
      expect(await scopesByHash(), {'unscoped': _accountA});
      expect(await hashRead(game), isNull, reason: "not A's record as B's");
      expect(await SyncRepository.knownNeverSynced(_romm, game), isTrue);

      await RommLinkScopeRepository.adopt(_accountA);
      expect(await hashRead(game), 'unscoped');
    });

    test('another account: an unscoped remote beside the leaving account\'s '
        'own is set aside', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await addRemote(game, _accountA, 'own');
      final unscoped = await addRemote(game, '', 'unscoped');

      await RommLinkScopeRepository.adopt(_accountB);

      expect(await scopesByHash(), {
        'own': _accountA,
        'unscoped': '${SyncRecordRepository.setAsidePrefix}$unscoped',
      });
      expect(await hashRead(game), isNull);
      await RommLinkScopeRepository.adopt(_accountA);
      expect(await hashRead(game), 'own');
    });

    test("another account: the arriving account's remotes take the form of "
        'its scope recorded now', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await addRemote(game, 'romm-account:2@1700003600', 'b shifted');
      await addRemote(card, _accountA, 'a');

      await RommLinkScopeRepository.adopt(_accountB);

      expect(await scopesByHash(), {'b shifted': _accountB, 'a': _accountA});
      expect(await hashRead(game), 'b shifted');
      expect(await hashRead(card), isNull);
    });

    test('another account with two remotes under other forms of its time, '
        'neither exact: the older takes its scope, the other stays where it '
        'is, read by no one', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await addRemote(game, 'romm-account:2@1700003600', 'one');
      await addRemote(game, 'romm-account:2@1700007200', 'two');

      await RommLinkScopeRepository.adopt(_accountB);

      expect(await scopesByHash(), {
        'one': _accountB,
        'two': 'romm-account:2@1700007200',
      });
      expect(await hashRead(game), 'one');
    });

    test('at the first check, a remote under another form of the account '
        'does not keep the unscoped one from being claimed', () async {
      await addRemote(game, _accountAShifted, 'shifted');
      await addRemote(game, '', 'unscoped');

      await RommLinkScopeRepository.adopt(_accountA);

      expect(await scopesByHash(), {
        'shifted': _accountAShifted,
        'unscoped': _accountA,
      });
      expect(await hashRead(game), 'unscoped');
    });

    test('a record that can not be relabelled fails the check, changing '
        'nothing', () async {
      await RommLinkScopeRepository.adopt(_accountA);
      await addRemote(game, '', 'unscoped');
      await db.execute(
        'CREATE TABLE app_romm_rom_map (romname TEXT, system_folder TEXT, '
        'romm_rom_id INTEGER, PRIMARY KEY (romname, system_folder))',
      );
      await db.insert('app_romm_rom_map', {
        'romname': 'Game.sfc',
        'system_folder': 'snes',
        'romm_rom_id': 7,
      });
      await failWritesTo('app_sync_remotes');

      await expectLater(
        RommLinkScopeRepository.adopt(_accountB),
        throwsA(isA<SyncRecordException>()),
      );

      expect(await RommLinkScopeRepository.currentScope(), _accountA);
      expect(await db.query('app_romm_rom_map'), hasLength(1));
      expect(await db.query('app_romm_parked_rows'), isEmpty);
      expect(await scopesByHash(), {'unscoped': ''});
    });
  });

  // One history of account checks and writes, on two databases: the old
  // facade and account handling on one, the new on the other. RomM reads
  // the same after every step. Each file is written under one spelling (the
  // two spellings sharing one record is the difference tested above), and
  // read under both.
  group('parity of the accounts with the old code', () {
    late String game;
    late String cardListed;
    late String cardNormalised;
    late DatabaseAdapter legacyDb;
    late DatabaseAdapter current;

    setUp(() async {
      game = p.join(dir.path, 'Game.srm');
      cardListed = p.join(dir.path, '.', 'Mcd001.ps2');
      cardNormalised = p.join(dir.path, 'Mcd001.ps2');
      legacyDb = db;
      current = DatabaseAdapter(sqlite.sqlite3.openInMemory());
      await helper.createMinimalSchema(current);
    });

    tearDown(() => current.close());

    Future<T> on<T>(bool legacy, Future<T> Function() action) async {
      SqliteService.setTestingDatabase(legacy ? legacyDb : current);
      try {
        return await action();
      } finally {
        SqliteService.setTestingDatabase(legacyDb);
      }
    }

    Future<Map<String, Object?>> observe(_Side side) async => {
      'game': _readable(await side.state(game)),
      'game never synced': await side.neverSynced(game),
      'card': _readable(await side.state(cardNormalised)),
      'card read': _readable(await side.card(cardListed)),
      'card never synced, listed': await side.neverSynced(cardListed),
      'card never synced, normalised': await side.neverSynced(cardNormalised),
    };

    /// The same rows in both databases, as a release before v208 kept them,
    /// copied in the new one as v208 does.
    Future<void> seedBoth(void Function(sqlite.Database db) seed) async {
      seed(legacyDb.rawDb);
      seed(current.rawDb);
      SyncRecordCopy.copyProvider(current.rawDb, _romm);
    }

    /// Each step's account check (none for null), then its writes, on both
    /// databases, comparing what RomM reads after each.
    Future<void> replaySteps(
      List<(String?, Future<void> Function(_Side side))> steps,
    ) async {
      var number = 0;
      for (final (account, write) in steps) {
        number++;
        final name = 'step $number (${account ?? 'no account'})';
        if (account != null) {
          final was = await on(
            true,
            () => LegacyRommLinkScopeRepository.adopt(account),
          );
          final now = await on(
            false,
            () => RommLinkScopeRepository.adopt(account),
          );
          expect(now.change, was.change, reason: '$name: the check');
        }
        expect(
          await on(false, () => observe(const _Side(false))),
          await on(true, () => observe(const _Side(true))),
          reason: '$name: read after the check',
        );
        await on(true, () => write(const _Side(true)));
        await on(false, () => write(const _Side(false)));
        expect(
          await on(false, () => observe(const _Side(false))),
          await on(true, () => observe(const _Side(true))),
          reason: '$name: read after its writes',
        );
      }
    }

    Future<void> nothing(_Side side) async {}

    test('writes before any account, then A, B, A again, A an hour off, A '
        'with no time, another server with the same id, B, that server, '
        'and A', () async {
      await replaySteps([
        (
          null,
          (side) async {
            await side.save(game, 100, 200, 1, hash: 'h0');
            await side.save(cardNormalised, 110, 210, 2, hash: 'c0');
          },
        ),
        (_accountA, (side) => side.save(game, 101, 201, 1, hash: 'hA')),
        (
          _accountB,
          (side) => side.save(cardNormalised, 120, 220, 2, hash: 'cB'),
        ),
        (
          _accountA,
          (side) => side.save(cardNormalised, 130, 230, 2, hash: 'cA'),
        ),
        (_accountAShifted, (side) async => side.mark(game)),
        (_accountANoTime, (side) => side.save(game, 140, 0, 1, hash: 'h5')),
        (
          _otherServerSameId,
          (side) => side.save(cardNormalised, 150, 250, 2, hash: 'c6'),
        ),
        (_accountB, (side) => side.save(game, 160, 260, 1, hash: 'hB')),
        (_otherServerSameId, (side) async => side.mark(cardListed)),
        (_accountA, (side) => side.save(game, 170, 270, 1, hash: 'hA2')),
      ]);

      // The old code set RomM's rows aside; the new one sets none aside.
      final parked = await on(
        false,
        () async => (await current.query('app_romm_parked_rows')).length,
      );
      expect(parked, 0);
    });

    test('A, B, another server with the same id writing a save A never '
        'wrote, B, A, then A with no time: A meets that save for the first '
        'time, and its write is its own', () async {
      await replaySteps([
        (_accountA, (side) => side.save(game, 100, 200, 1, hash: 'hA')),
        (_accountB, nothing),
        (
          _otherServerSameId,
          (side) => side.save(cardNormalised, 110, 210, 2, hash: 'cO'),
        ),
        (_accountB, nothing),
        (_accountA, nothing),
        (
          _accountANoTime,
          (side) => side.save(cardNormalised, 120, 220, 2, hash: 'cA'),
        ),
        (_accountB, nothing),
        (_otherServerSameId, nothing),
        (_accountB, nothing),
      ]);

      // A known difference. Bringing the other server's rows back above (no
      // time matches every account with the id), the old code met A's card
      // row too, set aside later, and dropped it; so A with no time now
      // reads the other server's card there. The new code keeps A's write
      // under its exact scope and reads that.
      await on(
        true,
        () => LegacyRommLinkScopeRepository.adopt(_accountANoTime),
      );
      await on(false, () => RommLinkScopeRepository.adopt(_accountANoTime));
      expect(
        await on(true, () => const _Side(true).state(cardNormalised)),
        containsPair('file_hash', 'cO'),
      );
      expect(
        await on(false, () => const _Side(false).state(cardNormalised)),
        containsPair('file_hash', 'cA'),
      );
      expect(
        _readable(await on(false, () => const _Side(false).state(game))),
        _readable(await on(true, () => const _Side(true).state(game))),
        reason: 'the rest reads the same',
      );
    });

    for (final (name, first, second) in [
      ('the exact form set aside first', _accountA, _accountAShifted),
      ('two other forms', _accountAShifted, 'romm-account:1@1700007200'),
    ]) {
      test('rows set aside under two forms of the account before v208, '
          '$name: it reads the one the old code brought back', () async {
        await seedBoth((raw) {
          raw.execute(
            "INSERT INTO app_romm_link_scope (id, scope) VALUES (1, ?)",
            [_accountB],
          );
          for (final (scope, hash) in [(first, 'first'), (second, 'second')]) {
            raw.execute(
              'INSERT INTO app_romm_parked_rows (scope, source_table, '
              "row_json) VALUES (?, 'app_neo_sync_state', ?)",
              [
                scope,
                '{"provider": "romm", "file_path": "$cardNormalised", '
                    '"local_modified_at": 1, "cloud_updated_at": 2, '
                    '"file_size": 3, "file_hash": "$hash"}',
              ],
            );
          }
        });

        await replaySteps([
          (_accountA, nothing),
          (_accountB, nothing),
          (_accountA, nothing),
        ]);
        expect(await on(false, () => hashRead(cardNormalised)), 'first');
      });
    }

    // A known difference: the old code brought back whichever row it had set
    // aside first, whatever its form; the new one keeps the remote under the
    // account's exact scope.
    test('rows set aside under two forms, another form first: the old code '
        'read that one, the new one reads the exact form', () async {
      await seedBoth((raw) {
        raw.execute(
          "INSERT INTO app_romm_link_scope (id, scope) VALUES (1, ?)",
          [_accountB],
        );
        for (final (scope, hash) in [
          (_accountAShifted, 'other form'),
          (_accountA, 'exact'),
        ]) {
          raw.execute(
            'INSERT INTO app_romm_parked_rows (scope, source_table, '
            "row_json) VALUES (?, 'app_neo_sync_state', ?)",
            [
              scope,
              '{"provider": "romm", "file_path": "$cardNormalised", '
                  '"local_modified_at": 1, "cloud_updated_at": 2, '
                  '"file_size": 3, "file_hash": "$hash"}',
            ],
          );
        }
      });

      await on(true, () => LegacyRommLinkScopeRepository.adopt(_accountA));
      await on(false, () => RommLinkScopeRepository.adopt(_accountA));

      expect(
        await on(true, () => const _Side(true).state(cardNormalised)),
        containsPair('file_hash', 'other form'),
      );
      expect(
        await on(false, () => const _Side(false).state(cardNormalised)),
        containsPair('file_hash', 'exact'),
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
      await SyncRepository.saveSyncState(_romm, save, 1, 1, 1, fileHash: 'h');
      await db.execute('DROP TABLE app_sync_remotes');

      expect(await SyncRepository.getSyncState(_romm, save), isNull);
      expect(await SyncRepository.knownNeverSynced(_romm, save), isFalse);
    });

    test('an item that can not be looked up reads the same', () async {
      await db.execute('DROP TABLE app_sync_remotes');
      await db.execute('DROP TABLE app_sync_items');

      expect(await SyncRepository.getSyncState(_romm, save), isNull);
      expect(await SyncRepository.knownNeverSynced(_romm, save), isFalse);
    });

    test('a write that fails is not thrown', () async {
      await failWritesTo('app_sync_items');

      await expectLater(
        SyncRepository.saveSyncState(_romm, save, 1, 1, 1),
        completes,
      );
      expect(await remotes(), isEmpty);
    });

    test('resetToFile and markChangedOnBothSides return false when the write '
        'fails', () async {
      await SyncRepository.saveSyncState(_romm, save, 1, 1, 1, fileHash: 'h');
      await failWritesTo('app_sync_remotes');

      expect(await SyncRepository.resetToFile(_romm, save), isFalse);
      expect(await SyncRepository.markChangedOnBothSides(_romm, save), isFalse);
      expect(await hashRead(save), 'h');
    });

    test('the log names no account and no path', () async {
      final lines = <String>[];
      await runZoned(
        () async {
          await recordAccount('romm-account:12345@1700000000-not-a-scope');
          expect(await SyncRepository.getSyncState(_romm, save), isNull);
          await recordAccount(_accountA);
          await failWritesTo('app_sync_items');
          await SyncRepository.saveSyncState(_romm, save, 1, 1, 1);
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) {
            lines.add(line);
            parent.print(zone, line);
          },
        ),
      );

      expect(lines, isNotEmpty);
      for (final line in lines) {
        expect(line, isNot(contains('romm-account')));
        expect(line, isNot(contains('12345')));
        expect(line, isNot(contains('Game.srm')));
      }
    });
  });
}
