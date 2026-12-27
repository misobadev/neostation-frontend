import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/sqlite_database_provider.dart';
import 'package:neostation/repositories/game_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';

import 'database_test_helper.dart';

/// Turning a game's cloud sync off for a cloud save being deleted reaches
/// every copy of the setting a launch reads, not only the database: left on in
/// the library's cached games, a game launched from the Recent card still
/// read as synced, uploaded its save again, and the deleted save came back.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dbHelper = DatabaseTestHelper();

  setUp(() async {
    final db = await dbHelper.setUp();
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('snes', 'Super Nintendo', 'snes')",
    );
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('nes', 'Nintendo', 'nes')",
    );
    // The same scraped title in two systems, both synced.
    for (final (system, filename) in [
      ('snes', 'alpha-quest-usa.sfc'),
      ('nes', 'alpha-quest-usa.nes'),
    ]) {
      await db.execute(
        'INSERT INTO user_roms (filename, rom_path, app_system_id, '
        'cloud_sync_enabled, last_played) VALUES (?, ?, ?, 1, ?)',
        [filename, '/roms/$system/$filename', system, '2026-01-01T00:00:00'],
      );
      await db.execute(
        'INSERT INTO user_screenscraper_metadata (app_system_id, filename, '
        "real_name) VALUES (?, ?, 'Alpha Quest')",
        [system, filename],
      );
    }
  });

  tearDown(() async {
    await dbHelper.tearDown();
  });

  NeoSyncFile cloudSave(String gameName) => NeoSyncFile(
    id: 'save-1',
    fileName: 'alpha-quest-usa.srm',
    filePath: 'nestopia/alpha-quest-usa.srm',
    fileSize: 1,
    gameName: gameName,
    uploadedAt: DateTime.utc(2026),
    userId: 'user-1',
    systemName: 'nes',
  );

  bool? cachedSyncOn(SqliteDatabaseProvider library, String system) =>
      library.getGamesForSystem(system).single.cloudSyncEnabled;

  test(
    'turns the game off in the database, the sync state and the '
    "library's cached games, and leaves the other system's game on",
    () async {
      final library = SqliteDatabaseProvider();
      await library.loadGamesForSystem('snes');
      await library.loadGamesForSystem('nes');
      final neoSync = NeoSyncProvider(NeoSyncService());

      final disabled = await neoSync.disableCloudSyncForSave(
        cloudSave('Alpha Quest'),
        library: library,
      );

      expect(disabled, isTrue);
      expect(
        await GameRepository.isCloudSyncEnabled('nes', 'alpha-quest-usa.nes'),
        isFalse,
      );
      expect(
        await GameRepository.isCloudSyncEnabled('snes', 'alpha-quest-usa.sfc'),
        isTrue,
      );
      expect(cachedSyncOn(library, 'nes'), isFalse);
      expect(cachedSyncOn(library, 'snes'), isTrue);
      final state = neoSync.getGameSyncState('alpha-quest-usa.nes');
      expect(state?.status, GameSyncStatus.disabled);
      expect(neoSync.getGameSyncState('alpha-quest-usa.sfc'), isNull);
    },
  );

  test('changes nothing and says so when no game matches', () async {
    final library = SqliteDatabaseProvider();
    await library.loadGamesForSystem('nes');
    final neoSync = NeoSyncProvider(NeoSyncService());

    final disabled = await neoSync.disableCloudSyncForSave(
      cloudSave('Gamma Force'),
      library: library,
    );

    expect(disabled, isFalse);
    expect(
      await GameRepository.isCloudSyncEnabled('nes', 'alpha-quest-usa.nes'),
      isTrue,
    );
    expect(cachedSyncOn(library, 'nes'), isTrue);
    expect(neoSync.getGameSyncState('alpha-quest-usa.nes'), isNull);
  });

  test('leaves out of the library a system it had not loaded', () async {
    final library = SqliteDatabaseProvider();
    final neoSync = NeoSyncProvider(NeoSyncService());

    final disabled = await neoSync.disableCloudSyncForSave(
      cloudSave('Alpha Quest'),
      library: library,
    );

    expect(disabled, isTrue);
    expect(library.database, isEmpty);
  });

  test('works without a library', () async {
    final neoSync = NeoSyncProvider(NeoSyncService());

    final disabled = await neoSync.disableCloudSyncForSave(
      cloudSave('Alpha Quest'),
    );

    expect(disabled, isTrue);
    expect(
      await GameRepository.isCloudSyncEnabled('nes', 'alpha-quest-usa.nes'),
      isFalse,
    );
  });
}
