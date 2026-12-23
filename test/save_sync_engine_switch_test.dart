import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/data/datasources/sync_record_copy.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/models/user.dart';
import 'package:neostation/repositories/save_sync_engine_repository.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/save_sync_engine_switch.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'support/release_database.dart';

// NEO-375: the one-way switch to the save sync engine. Nothing turns it off,
// so a wrong "on" can't be undone: whatever is in doubt must read as off.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the switch', () {
    late int stores;

    setUp(() => stores = 0);

    SaveSyncEngineSwitch build({
      FutureOr<bool> Function()? read,
      FutureOr<bool> Function()? store,
      FutureOr<bool> Function()? hasRun,
    }) => SaveSyncEngineSwitch(
      readOn: () async => read == null ? false : await read(),
      storeOn: () async {
        stores++;
        return store == null ? true : await store();
      },
      engineHasRun: () async => hasRun == null ? false : await hasRun(),
    );

    test('is off until loaded, and off when nothing says otherwise', () async {
      final engine = build();
      expect(engine.isOn, isFalse);
      await engine.load();
      expect(engine.isOn, isFalse);
      expect(stores, 0);
    });

    test('is on when stored so, without asking the record', () async {
      var asked = false;
      final engine = build(read: () => true, hasRun: () => asked = true);
      var told = 0;
      engine.addListener(() => told++);
      await engine.load();
      expect(engine.isOn, isTrue);
      expect(asked, isFalse);
      expect(stores, 0);
      expect(told, 1);
    });

    test('is turned on and stored when the engine has run', () async {
      final engine = build(hasRun: () => true);
      var told = 0;
      engine.addListener(() => told++);
      LoggerService.instance.startCapture();
      await engine.load();
      final logged = LoggerService.instance.takeCapture();
      expect(engine.isOn, isTrue);
      expect(stores, 1);
      expect(told, 1);
      expect(logged, hasLength(1));
    });

    test('a stored switch that can\'t be read still asks the record', () async {
      final lost = build(
        read: () => throw const FormatException('preferences'),
        hasRun: () => true,
      );
      await lost.load();
      expect(lost.isOn, isTrue);

      final off = build(read: () => throw const FormatException('preferences'));
      await off.load();
      expect(off.isOn, isFalse);
    });

    test('a record that can\'t be read changes nothing', () async {
      final engine = build(
        hasRun: () => throw const SyncRecordException('Could not read'),
      );
      var told = 0;
      engine.addListener(() => told++);
      await engine.load();
      expect(engine.isOn, isFalse);
      expect(stores, 0);
      expect(told, 0);
    });

    for (final (how, store) in <(String, FutureOr<bool> Function())>[
      ('refuses', () => false),
      ('throws', () => throw const FileSystemException('disk full')),
    ]) {
      test('found in the record, is on for the session when storing it '
          '$how', () async {
        final engine = build(hasRun: () => true, store: store);
        await engine.load();
        expect(engine.isOn, isTrue);
        await engine.load();
        expect(engine.isOn, isTrue);
      });

      test('turned on, stays off when storing it $how', () async {
        final engine = build(store: store);
        var told = 0;
        engine.addListener(() => told++);
        expect(await engine.turnOn(), isFalse);
        expect(engine.isOn, isFalse);
        expect(told, 0);
      });
    }

    test('turned on, is stored first and only then on', () async {
      final storing = Completer<bool>();
      final engine = build(store: () => storing.future);
      var told = 0;
      engine.addListener(() => told++);
      final turning = engine.turnOn();
      await pumpEventQueue();
      expect(engine.isOn, isFalse, reason: 'not stored yet');
      expect(told, 0);
      storing.complete(true);
      expect(await turning, isTrue);
      expect(engine.isOn, isTrue);
      expect(told, 1);

      expect(await engine.turnOn(), isTrue);
      expect(stores, 1);
      expect(told, 1);
    });

    test('never goes from on to off, whatever a later load finds', () async {
      var stored = true;
      final engine = build(read: () => stored);
      await engine.load();
      stored = false;
      await engine.load();
      expect(engine.isOn, isTrue);
    });

    test('a load after another database is opened reads again', () async {
      var hasRun = false;
      final engine = build(hasRun: () => hasRun);
      await engine.load();
      hasRun = true;
      await engine.load();
      expect(engine.isOn, isTrue);
    });

    test('a load that starts while one reads the database open before '
        'doesn\'t take its answer', () async {
      final first = Completer<bool>();
      final answers = [() => first.future, () async => true];
      final engine = build(hasRun: () => answers.removeAt(0)());
      final before = engine.load();
      await pumpEventQueue();
      final after = engine.load();
      await after;
      expect(engine.isOn, isTrue);
      first.complete(false);
      await before;
      expect(engine.isOn, isTrue);
    });

    test('loads at the same time tell the listeners once', () async {
      final engine = build(hasRun: () => true);
      var told = 0;
      engine.addListener(() => told++);
      await Future.wait([engine.load(), engine.load(), engine.turnOn()]);
      expect(engine.isOn, isTrue);
      expect(told, 1);
    });

    test('turned on twice at the same time tells the listeners once', () async {
      final engine = build();
      var told = 0;
      engine.addListener(() => told++);
      expect(await Future.wait([engine.turnOn(), engine.turnOn()]), [
        true,
        true,
      ]);
      expect(told, 1);
    });

    test('tells whether the account uses it elsewhere', () async {
      User user(Object? at) => User.fromJson({
        'id': 1,
        'email': 'player@example.com',
        'save_sync_engine_at': at,
      });
      final engine = build();
      expect(engine.accountUsesItElsewhere(null), isNull);
      expect(engine.accountUsesItElsewhere(user(null)), isFalse);
      expect(engine.accountUsesItElsewhere(user('')), isFalse);
      expect(engine.accountUsesItElsewhere(user('2026-12-23')), isTrue);
      await engine.turnOn();
      expect(engine.accountUsesItElsewhere(null), isNull);
      expect(engine.accountUsesItElsewhere(user('2026-12-23')), isFalse);
      expect(engine.accountUsesItElsewhere(user(null)), isFalse);
    });
  });

  group('the stored switch', () {
    tearDown(() => SharedPreferences.setMockInitialValues({}));

    test('is off by default, and survives a restart once on', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await SaveSyncEngineRepository.isOn(), isFalse);
      expect(await SaveSyncEngineRepository.saveOn(), isTrue);
      await (await SharedPreferences.getInstance()).reload();
      expect(await SaveSyncEngineRepository.isOn(), isTrue);

      final restarted = SaveSyncEngineSwitch(engineHasRun: () async => false);
      await restarted.load();
      expect(restarted.isOn, isTrue);
    });

    test('has no way to be turned off', () {
      final repository = File(
        'lib/repositories/save_sync_engine_repository.dart',
      ).readAsStringSync();
      expect(repository, isNot(contains('setBool(_onPref, false)')));
      expect(RegExp(r'setBool\(').allMatches(repository), hasLength(1));
      expect(
        RegExp(r'static Future<bool> (\w+)\(')
            .allMatches(repository)
            .map((m) => m[1]),
        ['isOn', 'saveOn', '_saveOn'],
      );
      final engine = File('lib/services/save_sync_engine_switch.dart')
          .readAsStringSync();
      expect(
        RegExp(r'_isOn = false').allMatches(engine),
        hasLength(1),
        reason: 'only where it starts',
      );
    });
  });

  group('the proof that the engine has run', () {
    final helper = DatabaseTestHelper();
    late DatabaseAdapter db;
    late Directory dir;
    late String save;

    setUp(() async {
      db = await helper.setUp();
      dir = await Directory.systemTemp.createTemp('engine_switch_');
      save = p.join(dir.path, 'Game.srm');
      File(save).writeAsStringSync('here');
    });

    tearDown(() async {
      await helper.tearDown();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    Future<bool> healed() async {
      final engine = SaveSyncEngineSwitch();
      await engine.load();
      expect(await SaveSyncEngineRepository.isOn(), engine.isOn);
      return engine.isOn;
    }

    test('is not an empty record', () async {
      expect(await SyncRecordRepository.engineHasRun(), isFalse);
      expect(await healed(), isFalse);
    });

    for (final state in ['synced', 'conflict_waiting', 'from_a_newer_build']) {
      test('is a remote with the state $state alone', () async {
        final item = await SyncRecordRepository.findOrCreateItemForSpelling(
          save,
        );
        await SyncRecordRepository.saveRemote(
          SyncRemote(itemId: item.id, provider: 'romm', state: state),
        );
        expect(await healed(), isTrue);
      });
    }

    test('is an item that says what its save is alone', () async {
      final item = await SyncRecordRepository.findOrCreateItemForSpelling(save);
      await SyncRecordRepository.setIdentity(item.id, kind: 'save');
      expect(await healed(), isTrue);
    });

    for (final provider in ['neosync', 'romm']) {
      test('is nothing the $provider code of today writes', () async {
        final other = p.join(dir.path, 'Other.state');
        await SyncRepository.recordCloudVersionSeen(
          provider,
          other,
          'seen',
          localToken: 'core',
          cloudUpdatedAt: 9,
        );
        await SyncRepository.saveSyncState(
          provider,
          save,
          1000,
          2000,
          4,
          fileHash: 'synced',
          remoteRevision: 3,
          seenCloudHash: 'seen',
          seenLocalToken: 'core',
        );
        expect(await healed(), isFalse, reason: 'synced');
        await SyncRepository.markChangedOnBothSides(provider, save);
        expect(await healed(), isFalse, reason: 'changed on both sides');
        await SyncRepository.resetToFile(provider, save);
        expect(await healed(), isFalse, reason: 'reset to the file');
        expect(await db.query('app_sync_remotes'), hasLength(2));
      });

      test('is no $provider row copied from the older table', () async {
        await SqliteService.saveSyncState(
          provider,
          save,
          1000,
          2000,
          4,
          fileHash: 'synced',
        );
        SyncRecordCopy.copyProvider(db.rawDb, provider);
        expect(await db.query('app_sync_remotes'), hasLength(1));
        expect(await healed(), isFalse);
      });
    }

    for (final table in ['app_sync_remotes', 'app_sync_items']) {
      test('is unknown, not no and not yes, without $table', () async {
        final item = await SyncRecordRepository.findOrCreateItemForSpelling(
          save,
        );
        await SyncRecordRepository.setIdentity(item.id, kind: 'save');
        await SyncRecordRepository.saveRemote(
          SyncRemote(itemId: item.id, provider: 'romm', state: 'synced'),
        );
        await db.execute('PRAGMA foreign_keys = OFF');
        await db.execute('DROP TABLE $table');

        await expectLater(
          SyncRecordRepository.engineHasRun(),
          throwsA(isA<SyncRecordException>()),
        );
        expect(await healed(), isFalse);
      });
    }
  });

  test('a database of the release upgraded to today is no proof', () async {
    // The groups above leave a database of their own open.
    await SqliteService.closeDatabase();
    final upgraded = await upgradeReleaseDatabase(
      seed: (release) {
        for (final (provider, file) in [
          ('neosync', 'Metroid.srm'),
          ('romm', 'Zelda.srm'),
        ]) {
          release.execute(
            'INSERT INTO app_neo_sync_state (provider, file_path, '
            'local_modified_at, cloud_updated_at, file_size, file_hash) '
            'VALUES (?, ?, 1700000000000, 1700000050000, 8192, ?)',
            [provider, '/storage/emulated/0/RetroArch/saves/$file', 'hash'],
          );
        }
      },
    );
    addTearDown(upgraded.close);
    expect(
      upgraded.db.select('SELECT provider FROM app_sync_remotes'),
      hasLength(2),
    );

    expect(await SyncRecordRepository.engineHasRun(), isFalse);
    final engine = SaveSyncEngineSwitch();
    await engine.load();
    expect(engine.isOn, isFalse);
  });
}
