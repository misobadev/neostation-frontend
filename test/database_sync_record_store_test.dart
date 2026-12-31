import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/sync/engine/database_sync_record_store.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/database_sync_record.dart';
import 'support/sync_record_store_contract.dart';

// The sync record's store over the app's database: the contract every store
// honours, then what only a database can get wrong.

const _store = DatabaseSyncRecordStore(platform: SavePathPlatform.linux);

class _DatabaseHarness implements SyncRecordStoreHarness {
  final SyncRecordDatabase _db = SyncRecordDatabase();

  @override
  SyncRecordStore get store => _store;

  @override
  SyncRecordStore storeOn(SavePathPlatform platform) =>
      DatabaseSyncRecordStore(platform: platform);

  @override
  String path(String name) => '/storage/emulated/0/RetroArch/$name';

  @override
  void failNext() => _db.failNext();

  @override
  Future<SyncItem> addItemBeside(String path) => _db.addItemBeside(path);

  @override
  Future<int> addRawRemote(SyncRemote remote) => _db.addRawRemote(remote);
}

void main() {
  syncRecordStoreContract('The database store', _DatabaseHarness.new);

  final user = SyncConnection.neoSync(SyncScope.neoSync('user'));
  final neoSyncNone = SyncConnection.neoSync();
  final romm = SyncConnection.romm(
    SyncScope.romm(RommAccount(id: 1, createdAt: DateTime.utc(2024, 3, 1))),
  );
  final zelda = GameKey.stem('snes', 'Zelda');
  final srm = GameSaveIdentity(zelda, SaveKind.save, '.srm');

  Future<SyncItem> item(String path) async =>
      ((await _store.createItem(path)) as SyncItemOne).item;

  SyncRemote remote(
    SyncItem item,
    SyncConnection connection, {
    String? baseHash,
  }) => SyncRemote(
    itemId: item.id,
    provider: connection.provider,
    scope: connection.scopeKey,
    baseHash: baseHash,
  );

  group('A write whose second statement fails leaves everything as it '
      'was:', () {
    late SyncRecordDatabase db;
    late SyncItem saved;

    setUp(() async {
      db = SyncRecordDatabase();
      saved = await item('/saves/Zelda.srm');
      await _store.setIdentity(saved.id, srm);
      await _store.setFileCheck(
        saved.id,
        fileTime: 1,
        fileSize: 2,
        fileHash: 'aa',
      );
    });

    Future<void> expectUnchanged(
      String trigger,
      Future<Object?> Function() write,
    ) async {
      await db.execute(
        'CREATE TRIGGER fail_write $trigger '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      final before = db.rows();
      await expectLater(write(), throwsA(isA<SyncRecordException>()));
      expect(db.rows(), before);
      // The same write is made once nothing fails.
      await db.execute('DROP TRIGGER fail_write');
      await write();
      expect(db.rows(), isNot(before));
    }

    test('a remote saved, its leftover unscoped one not set aside', () async {
      await db.addRawRemote(remote(saved, neoSyncNone, baseHash: 'old'));
      await db.addRawRemote(remote(saved, user, baseHash: 'own'));
      await expectUnchanged(
        'BEFORE UPDATE ON app_sync_remotes '
        "WHEN new.scope LIKE '$setAsideScopePrefix%'",
        () => _store.saveRemote(user, remote(saved, user, baseHash: 'new')),
      );
    });

    test('a remote dropped, its item not', () async {
      await db.addRawRemote(remote(saved, user));
      await expectUnchanged(
        'BEFORE DELETE ON app_sync_items',
        () => _store.dropRemote(saved.id, user),
      );
    });

    test('an item read, but not moved', () async {
      await expectUnchanged(
        'BEFORE UPDATE ON app_sync_items',
        () => _store.moveItem(saved.id, '/saves/Zelda (USA).srm'),
      );
    });
  });

  test('paths are keyed as the store\'s platform keys them, moved ones '
      'too', () async {
    SyncRecordDatabase();
    const store = DatabaseSyncRecordStore(platform: SavePathPlatform.windows);
    final made =
        ((await store.createItem(r'C:\Saves\Zelda.srm')) as SyncItemOne).item;
    expect(made.pathKey, r'c:\saves\zelda.srm');
    final found = await store.findItem('C:/Saves/Zelda.srm');
    expect((found as SyncItemOne).item.id, made.id);

    // A rename in letter case alone, its key unchanged.
    var move = await store.moveItem(made.id, r'C:\Saves\ZELDA.srm');
    expect((move as SyncItemMoved).item.path, r'C:\Saves\ZELDA.srm');
    expect(move.item.pathKey, made.pathKey);
    move = await store.moveItem(made.id, r'C:\Saves\Zelda 2.srm');
    expect((move as SyncItemMoved).item.pathKey, r'c:\saves\zelda 2.srm');
  });

  test('a remote of no item is refused even where the database doesn\'t '
      'check foreign keys', () async {
    final db = SyncRecordDatabase();
    await db.execute('PRAGMA foreign_keys = OFF');
    await expectLater(
      _store.saveRemote(
        user,
        SyncRemote(itemId: 999, provider: user.provider, scope: user.scopeKey),
      ),
      throwsA(isA<SyncRecordException>()),
    );
    expect(db.rows(), isEmpty);
  });

  test('the items under folders are read by one search of the key\'s index a '
      'folder, in no transaction', () async {
    final db = SyncRecordDatabase();
    final saved = await item('/saves/Zelda.srm');
    db
      ..transactions.clear()
      ..queries.clear();
    final found = await _store.itemsUnder(['/saves', '/states', '/saves/']);

    expect(found.single.item.id, saved.id);
    expect(db.transactions, isEmpty);
    expect(db.queries, hasLength(2));
    final (sql, arguments) = db.queries.first;
    final plan = await db.rawQuery('EXPLAIN QUERY PLAN $sql', arguments);
    expect(
      plan.map((row) => row['detail']).join(),
      contains('SEARCH app_sync_items USING INDEX idx_sync_items_path_key'),
    );
  });

  test(
    'the remotes under a folder take two queries, however many files',
    () async {
      final db = SyncRecordDatabase();
      final connection = SyncConnection.romm();
      for (var i = 0; i < 20; i++) {
        final saved = await item('/saves/$i.srm');
        await _store.saveRemote(
          connection,
          SyncRemote(itemId: saved.id, provider: SyncRemote.romm),
        );
      }
      db.queries.clear();
      final found = await _store.remotesUnder(['/saves'], connection);
      expect(found.where((f) => f.remote != null), hasLength(20));
      expect(db.queries, hasLength(2));
      for (final (sql, arguments) in db.queries.toList()) {
        final plan = await db.rawQuery('EXPLAIN QUERY PLAN $sql', arguments);
        final detail = plan.map((row) => row['detail']).join(' ');
        expect(detail, contains('INDEX idx_sync_items_path_key'));
        expect(detail, isNot(contains('SCAN')));
      }
    },
  );

  test('every write is one immediate transaction', () async {
    final db = SyncRecordDatabase();
    final made = await item('/saves/Zelda.srm');
    final writes = <String, Future<Object?> Function()>{
      'createItem': () => _store.createItem('/saves/Mario.srm'),
      'setIdentity': () => _store.setIdentity(made.id, srm),
      'setFileCheck': () => _store.setFileCheck(
        made.id,
        fileTime: 1,
        fileSize: 1,
        fileHash: 'aa',
      ),
      'saveRemote': () => _store.saveRemote(user, remote(made, user)),
      'moveItem': () => _store.moveItem(made.id, '/saves/Zelda2.srm'),
      'dropRemote': () => _store.dropRemote(made.id, user),
    };
    for (final MapEntry(key: what, value: write) in writes.entries) {
      db.transactions.clear();
      await write();
      expect(db.transactions, [true], reason: what);
    }
  });

  group('A plain write another task makes while the store answers no stays '
      'written:', () {
    // Every task shares the connection, so such a write joins whatever
    // transaction is open, and a rollback would take it along.
    final bob = SyncConnection.neoSync(SyncScope.neoSync('user-2'));
    late SyncItem made;
    late SyncItem other;
    late int bobs;

    final answers = <String, (Future<Object?> Function(), Matcher)>{
      'a remote of no item': (
        () => _store.saveRemote(
          user,
          SyncRemote(
            itemId: 999,
            provider: user.provider,
            scope: user.scopeKey,
          ),
        ),
        throwsA(isA<SyncRecordException>()),
      ),
      'a remote given to another account': (
        () => _store.saveRemote(
          user,
          SyncRemote(
            id: bobs,
            itemId: made.id,
            provider: user.provider,
            scope: user.scopeKey,
          ),
        ),
        throwsA(isA<SyncRecordException>()),
      ),
      'no remote to drop': (
        () => _store.dropRemote(made.id, user),
        completion(RemoteDrop.none),
      ),
      'no item to move': (
        () => _store.moveItem(999, '/saves/New.srm'),
        completion(isA<SyncItemMoveNoItem>()),
      ),
      'a move onto another item': (
        () => _store.moveItem(made.id, other.path),
        completion(isA<SyncItemMoveRefused>()),
      ),
      'an item that is ambiguous': (
        () => _store.createItem('/saves/Twice.srm'),
        completion(isA<SyncItemAmbiguous>()),
      ),
      'no item to identify': (
        () => _store.setIdentity(999, srm),
        completion(isFalse),
      ),
      'no item to give a file check': (
        () =>
            _store.setFileCheck(999, fileTime: 1, fileSize: 1, fileHash: 'aa'),
        completion(isFalse),
      ),
    };
    for (final MapEntry(key: what, value: (call, answer)) in answers.entries) {
      test(what, () async {
        final db = SyncRecordDatabase();
        made = await item('/saves/Zelda.srm');
        other = await item('/saves/Mario.srm');
        bobs = await db.addRawRemote(remote(made, bob));
        await db.addItemBeside('/saves/Twice.srm');
        await db.addItemBeside('/saves/Twice.srm');

        Future<int>? plain;
        db.onTransaction = () => Zone.root.run(() {
          plain = db.insert('app_sync_items', {
            'path': '/saves/Plain.srm',
            'path_key': '/saves/Plain.srm',
          });
        });
        await expectLater(call(), answer);

        expect(plain, isNotNull, reason: 'the write never met the call');
        await plain;
        expect(await _store.findItem('/saves/Plain.srm'), isA<SyncItemOne>());
      });
    }
  });

  group('A write keeps to the database it began on when a user-data move '
      'opens another:', () {
    final writes = <String, Future<Object?> Function(SyncItem made)>{
      'an item is created': (_) => _store.createItem('/saves/Mario.srm'),
      'an identity is set': (made) => _store.setIdentity(made.id, srm),
      'a file check is set': (made) => _store.setFileCheck(
        made.id,
        fileTime: 1,
        fileSize: 1,
        fileHash: 'aa',
      ),
      'a remote is saved': (made) =>
          _store.saveRemote(user, remote(made, user)),
      'a remote is dropped': (made) => _store.dropRemote(made.id, romm),
      'an item is moved': (made) =>
          _store.moveItem(made.id, '/saves/Zelda2.srm'),
    };
    for (final MapEntry(key: what, value: write) in writes.entries) {
      test(what, () async {
        final moved = SyncRecordDatabase();
        final db = SyncRecordDatabase();
        final made = await item('/saves/Zelda.srm');
        await db.addRawRemote(remote(made, romm));
        final before = db.rows();
        db.onTransaction = moved.use;

        // A call waiting for the lock it holds itself would never end.
        await write(made).timeout(const Duration(seconds: 5));

        expect(db.rows(), isNot(before));
        expect(moved.rows(), isEmpty);
      });
    }
  });

  test('names SQLite wouldn\'t give back as they are read back, and no two '
      'meet', () async {
    SyncRecordDatabase();
    const names = [
      'a',
      '\uFEFFa',
      'a\uFEFF',
      '\uFEFF\uFEFFa',
      r'\ufeffa',
      r'\\ufeffa',
      '\uD800a',
      'a\uDC00',
      '\uDC00\uD800',
      '\uFFFDa',
      r'\ud800a',
      r'a\b',
      r'a\\b',
      r'a\',
      'a\u0000b',
      '\u{1F600}a',
      '',
    ];
    final ids = <SaveIdentity, int>{};
    for (final name in names) {
      for (final identity in [
        GameSaveIdentity(GameKey.stem('nes', name), SaveKind.save, name),
        GameSaveIdentity(GameKey.stem('nes', 'a'), SaveKind.state, name),
        GameSaveIdentity(GameKey.stem('x${name}x', 'a'), SaveKind.save, ''),
        SharedCardIdentity('ps2', name, name),
        SharedCardIdentity('x${name}x', 'a', 'a'),
        FolderFileIdentity(name, name),
      ]) {
        final made = await item('/saves/${ids.length}.srm');
        await _store.setIdentity(made.id, identity);
        ids[identity] = made.id;
      }
    }
    for (final MapEntry(key: identity, value: id) in ids.entries) {
      expect(await _store.identityOf(id), identity);
      expect((await _store.itemsOf(identity)).map((i) => i.id), [id]);
    }
    for (final name in names) {
      expect(
        (await _store.itemsOfGame(GameKey.stem('nes', name))).keys,
        containsAll([
          GameSaveIdentity(GameKey.stem('nes', name), SaveKind.save, name),
        ]),
      );
      final system = GameKey.stem('x${name}x', 'a');
      expect((await _store.itemsOfGame(system)).keys, [
        GameSaveIdentity(system, SaveKind.save, ''),
      ]);
      expect((await _store.itemsOfFolder(name)).keys, [
        FolderFileIdentity(name, name),
      ]);
    }
  });

  group('With another connection writing between any two statements:', () {
    late SyncItem made;

    /// Makes [write] while a second connection, as a dual-screen device's
    /// second engine has, commits whenever it can.
    Future<T> beside<T>(Future<T> Function() write) async {
      final dir = Directory.systemTemp.createTempSync('sync_record_store_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/record.sqlite';
      final raw = sqlite3.open(path)
        ..execute('PRAGMA journal_mode = WAL')
        ..execute('PRAGMA synchronous = OFF')
        ..execute('CREATE TABLE other (n INTEGER)');
      SyncRecordDatabase(raw);
      made = await item('/saves/Zelda.srm');
      await _store.saveRemote(user, remote(made, user));

      final other = sqlite3.open(path);
      addTearDown(other.close);
      var done = false;
      var held = 0;
      final result = write().whenComplete(() => done = true);
      while (!done) {
        try {
          other.execute('INSERT INTO other VALUES (1)');
        } on SqliteException catch (e) {
          expect(e.resultCode, 5, reason: 'busy, and nothing else');
          held++;
        }
        await Future<void>.value();
      }
      expect(held, isPositive, reason: 'never met the write');
      return result;
    }

    test('an item is created', () async {
      expect(
        await beside(() => _store.createItem('/saves/Mario.srm')),
        isA<SyncItemOne>(),
      );
    });

    test('a remote is saved', () async {
      await beside(
        () => _store.saveRemote(user, remote(made, user, baseHash: 'new')),
      );
      expect((await _store.remoteOf(made.id, user))!.baseHash, 'new');
    });

    test('a remote is dropped', () async {
      expect(
        await beside(() => _store.dropRemote(made.id, user)),
        RemoteDrop.remoteAndItem,
      );
    });

    test('an item is moved', () async {
      expect(
        await beside(() => _store.moveItem(made.id, '/saves/Zelda2.srm')),
        isA<SyncItemMoved>(),
      );
    });
  });

  test('an identity that can\'t be read is none, and hides no other '
      'item\'s; only the item\'s id is logged', () async {
    final db = SyncRecordDatabase();
    final bad = await item('/saves/Zelda.srm');
    final good = await item('/saves/core/Zelda.srm');
    final badFile = await item('/dolphin/a.gci');
    final goodFile = await item('/dolphin/b.gci');
    final unknown = await item('/saves/Mario.srm');
    const file = FolderFileIdentity('dolphin', 'b.gci');
    await _store.setIdentity(good.id, srm);
    await _store.setIdentity(goodFile.id, file);
    await db.execute(
      "UPDATE app_sync_items SET system = 'snes', game = 'zelda', "
      "kind = 'save' WHERE id = ?",
      [bad.id],
    );
    await db.execute(
      "UPDATE app_sync_items SET game = 'dolphin', kind = 'folder' "
      'WHERE id = ?',
      [badFile.id],
    );
    await db.execute(
      "UPDATE app_sync_items SET system = 'snes', game = 'mario', "
      "kind = 'other', suffix = '.srm' WHERE id = ?",
      [unknown.id],
    );

    final logger = LoggerService.instance..startCapture();
    final ofGame = await _store.itemsOfGame(zelda);
    final ofFolder = await _store.itemsOfFolder('dolphin');
    final identities = [
      for (final i in [bad, badFile, unknown]) await _store.identityOf(i.id),
    ];
    final log = logger.takeCapture().join('\n');

    expect(ofGame.keys, [srm]);
    expect(ofGame[srm]!.map((i) => i.id), [good.id]);
    expect(ofFolder.keys, [file]);
    expect(ofFolder[file]!.map((i) => i.id), [goodFile.id]);
    expect(identities, [null, null, null]);
    for (final i in [bad, badFile, unknown]) {
      expect(log, contains('item ${i.id} '));
    }
    for (final name in ['zelda', 'mario', 'dolphin', '.srm', '.gci']) {
      expect(log.toLowerCase(), isNot(contains(name)));
    }
  });

  test('an item with no identity logs nothing', () async {
    SyncRecordDatabase();
    final made = await item('/saves/Zelda.srm');
    final logger = LoggerService.instance..startCapture();
    expect(await _store.identityOf(made.id), isNull);
    expect(logger.takeCapture(), isEmpty);
  });

  test(
    'no path, name or account is in what a failure throws or logs',
    () async {
      final db = SyncRecordDatabase();
      final secret = SyncConnection.neoSync(SyncScope.neoSync('secret-user'));
      final other = SyncConnection.neoSync(SyncScope.neoSync('secret-other'));
      final made = await item('/saves/secret-game.srm');
      final identity = GameSaveIdentity(
        GameKey.stem('snes', 'secret-game'),
        SaveKind.save,
        '.srm',
      );
      final otherId = await db.addRawRemote(remote(made, other));
      for (final table in ['app_sync_items', 'app_sync_remotes']) {
        for (final event in ['INSERT', 'UPDATE', 'DELETE']) {
          await db.execute(
            'CREATE TRIGGER fail_${table}_$event BEFORE $event ON $table '
            "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
          );
        }
      }
      final writes = <String, Future<Object?> Function()>{
        'createItem': () => _store.createItem('/saves/secret-new.srm'),
        'setIdentity': () => _store.setIdentity(made.id, identity),
        'setFileCheck': () => _store.setFileCheck(
          made.id,
          fileTime: 1,
          fileSize: 1,
          fileHash: 'secret-hash',
        ),
        'saveRemote': () => _store.saveRemote(secret, remote(made, secret)),
        'saveRemote, relabelled': () => _store.saveRemote(
          secret,
          SyncRemote(
            id: otherId,
            itemId: made.id,
            provider: secret.provider,
            scope: secret.scopeKey,
          ),
        ),
        'dropRemote': () => _store.dropRemote(made.id, other),
        'moveItem': () => _store.moveItem(made.id, '/saves/secret-new.srm'),
      };
      final reads = <String, Future<Object?> Function()>{
        'findItem': () => _store.findItem('/saves/secret-game.srm'),
        'identityOf': () => _store.identityOf(made.id),
        'itemsOfGame': () => _store.itemsOfGame(identity.game),
        'itemsOf': () => _store.itemsOf(identity),
        'itemsOfFolder': () => _store.itemsOfFolder('secret-emulator'),
        'remoteOf': () => _store.remoteOf(made.id, secret),
        'otherRemotes': () => _store.otherRemotes(made.id, secret),
      };

      final logger = LoggerService.instance;
      Future<void> expectNoSecret(
        Map<String, Future<Object?> Function()> calls,
      ) async {
        for (final MapEntry(key: what, value: call) in calls.entries) {
          logger.startCapture();
          Object? thrown;
          try {
            await call();
          } catch (e) {
            thrown = e;
          }
          expect(thrown, isA<SyncRecordException>(), reason: what);
          expect('$thrown', isNot(contains('secret')), reason: what);
          final log = logger.takeCapture().join('\n');
          expect(log, isNot(contains('secret')), reason: what);
        }
      }

      await expectNoSecret(writes);
      // A write to another connection's remote is a caller's mistake.
      expect(
        () => _store.saveRemote(secret, remote(made, other)),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '$e',
            'text',
            isNot(contains('secret')),
          ),
        ),
      );
      await db.execute('DROP TABLE app_sync_remotes');
      await db.execute('DROP TABLE app_sync_items');
      await expectNoSecret(reads);
    },
  );

  group('Beside today\'s provider code', () {
    const path = '/saves/Zelda.srm';
    late SyncRecordDatabase db;

    setUp(() async {
      db = SyncRecordDatabase();
      SavePathPlatform.debugCurrentOverride = SavePathPlatform.linux;
      SyncRepository.registerNeoSyncAccount(() async => user.account);
      await db.execute(SqliteMigrations.createAppRommLinkScopeTableSql);
      await db.insert('app_romm_link_scope', {'id': 1, 'scope': romm.scopeKey});
    });

    tearDown(() {
      SavePathPlatform.debugCurrentOverride = null;
      SyncRepository.registerNeoSyncAccount(null);
    });

    for (final (own, others) in [(user, romm), (romm, user)]) {
      test('the store finds ${own.provider}\'s record by its path and leaves '
          'the other provider\'s alone, and today\'s code still reads '
          'both', () async {
        await SyncRepository.saveSyncState(
          own.provider,
          path,
          10,
          20,
          30,
          fileHash: 'own',
        );
        await SyncRepository.saveSyncState(
          others.provider,
          path,
          11,
          21,
          31,
          fileHash: 'theirs',
        );

        final found = ((await _store.findItem(path)) as SyncItemOne).item;
        expect(await _store.identityOf(found.id), isNull);
        final read = (await _store.remoteOf(found.id, own))!;
        expect((read.scope, read.baseHash), (own.scopeKey, 'own'));
        final theirs = (await _store.otherRemotes(found.id, own)).single;
        expect((theirs.scope, theirs.baseHash), (others.scopeKey, 'theirs'));

        final before = db.rows().last;
        final theirsBefore = await SyncRepository.getSyncState(
          others.provider,
          path,
        );
        await _store.setIdentity(found.id, srm);
        await _store.saveRemote(
          own,
          SyncRemote(
            id: read.id,
            itemId: found.id,
            provider: own.provider,
            scope: own.scopeKey,
            serverId: '7',
            baseHash: 'new',
            syncedFileTime: 12,
            syncedFileSize: 32,
            syncedCloudTime: 22,
          ),
        );

        expect(db.rows().last, before);
        expect(
          await SyncRepository.getSyncState(others.provider, path),
          theirsBefore,
        );
        final now = (await SyncRepository.getSyncState(own.provider, path))!;
        expect(now['file_hash'], 'new');
        expect(now['local_modified_at'], 12);
        expect(now['file_size'], 32);
        expect(now['cloud_updated_at'], 22);

        // And its next write keeps what only the engine sets.
        await SyncRepository.saveSyncState(
          own.provider,
          path,
          13,
          23,
          33,
          fileHash: 'newer',
        );
        final after = (await _store.remoteOf(found.id, own))!;
        expect(
          (after.id, after.serverId, after.baseHash),
          (read.id, '7', 'newer'),
        );
        expect(await _store.identityOf(found.id), srm);
      });
    }

    test('a record made while no account was known is the account\'s to '
        'claim, and today\'s code reads it under the account', () async {
      SyncRepository.registerNeoSyncAccount(null);
      await SyncRepository.saveSyncState(
        user.provider,
        path,
        10,
        20,
        30,
        fileHash: 'carried over',
      );
      final found = ((await _store.findItem(path)) as SyncItemOne).item;
      final read = (await _store.remoteOf(found.id, user))!;
      expect((read.scope, read.baseHash), ('', 'carried over'));

      await _store.saveRemote(user, remote(found, user, baseHash: 'new'));
      expect(db.allRemotes(found.id).single.scope, user.scopeKey);
      SyncRepository.registerNeoSyncAccount(() async => user.account);
      final now = await SyncRepository.getSyncState(user.provider, path);
      expect(now!['file_hash'], 'new');
    });
  });
}
