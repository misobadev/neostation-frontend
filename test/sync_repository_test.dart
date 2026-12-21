import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';

void main() {
  final dbHelper = DatabaseTestHelper();
  late DatabaseAdapter db;

  setUp(() async {
    db = await dbHelper.setUp();
  });

  tearDown(() async {
    await dbHelper.tearDown();
  });

  group('SyncRepository', () {
    test('getSyncState returns null when no state exists', () async {
      final state = await SyncRepository.getSyncState(
        'neosync',
        '/save/file.srm',
      );
      expect(state, isNull);
    });

    test('saveSyncState persists sync metadata', () async {
      await SyncRepository.saveSyncState(
        'neosync',
        '/save/file.srm',
        1700000000,
        1700000100,
        1024,
        fileHash: 'abc123',
      );

      final state = await SyncRepository.getSyncState(
        'neosync',
        '/save/file.srm',
      );
      expect(state, isNotNull);
      expect(state!['file_path'], '/save/file.srm');
      expect(state['local_modified_at'], 1700000000);
      expect(state['cloud_updated_at'], 1700000100);
      expect(state['file_size'], 1024);
      expect(state['file_hash'], 'abc123');
    });

    test(
      'sync state is isolated per provider for the same file path',
      () async {
        await SyncRepository.saveSyncState(
          'neosync',
          '/save/shared.srm',
          1700000000,
          1700000100,
          1024,
        );
        await SyncRepository.saveSyncState(
          'romm',
          '/save/shared.srm',
          1800000000,
          1800000100,
          2048,
        );

        final neosync = await SyncRepository.getSyncState(
          'neosync',
          '/save/shared.srm',
        );
        final romm = await SyncRepository.getSyncState(
          'romm',
          '/save/shared.srm',
        );
        expect(neosync!['cloud_updated_at'], 1700000100);
        expect(romm!['cloud_updated_at'], 1800000100);
      },
    );

    test('saveSyncState without hash allows null hash', () async {
      await SyncRepository.saveSyncState(
        'neosync',
        '/save/no_hash.srm',
        1700000000,
        1700000100,
        512,
      );

      final state = await SyncRepository.getSyncState(
        'neosync',
        '/save/no_hash.srm',
      );
      expect(state, isNotNull);
      expect(state!['file_hash'], isNull);
    });
  });

  // NEO-283: a first sync keeps this device's save as a copy that is never
  // tidied away, so only a record known to be absent may count as one; a
  // read that fails looks the same as "never synced" to getSyncState.
  group('knownNeverSynced', () {
    final listed = p.join(p.current, 'saves', '.', 'Game.srm');
    final normalised = p.normalize(p.absolute(listed));

    test('is true when there is no record', () async {
      expect(await SyncRepository.knownNeverSynced('neosync', listed), isTrue);
    });

    test('is false with a record under the listed path', () async {
      await SyncRepository.saveSyncState('neosync', listed, 1, 1, 1);
      expect(await SyncRepository.knownNeverSynced('neosync', listed), isFalse);
    });

    test('is false with a record only under the normalised path', () async {
      expect(normalised, isNot(listed));
      await SyncRepository.saveSyncState('neosync', normalised, 1, 1, 1);
      expect(await SyncRepository.knownNeverSynced('neosync', listed), isFalse);
    });

    test('goes by the provider\'s own record only', () async {
      await SyncRepository.saveSyncState('romm', listed, 1, 1, 1);
      expect(await SyncRepository.knownNeverSynced('neosync', listed), isTrue);
    });

    test('is false when the record can\'t be read', () async {
      // NeoSync's records are in the save-sync record since NEO-320.
      await db.execute('DROP TABLE app_sync_remotes');
      await db.execute('DROP TABLE app_sync_items');
      // What getSyncState can't tell apart from no record.
      expect(await SyncRepository.getSyncState('neosync', listed), isNull);
      expect(await SyncRepository.knownNeverSynced('neosync', listed), isFalse);
    });

    test('SqliteService tells no record from one it couldn\'t read', () async {
      // Neither provider writes app_neo_sync_state since NEO-321: the row is
      // written there directly.
      expect(await SqliteService.hasNoSyncState('romm', [listed]), isTrue);
      await SqliteService.saveSyncState('romm', normalised, 1, 1, 1);
      expect(
        await SqliteService.hasNoSyncState('romm', [listed, normalised]),
        isFalse,
      );
      await db.execute('DROP TABLE app_neo_sync_state');
      expect(await SqliteService.hasNoSyncState('romm', [listed]), isFalse);
    });
  });
}
