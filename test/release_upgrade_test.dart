import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sync_record_copy.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/release_database.dart';

// Upgrading from the current release: a database exactly as a fresh install
// of the release leaves it (test/fixtures/, made by the release's own
// start-up code) is upgraded the way a device upgrades it, every migration in
// order, to the current code's version. This guards that every step runs on
// a real release database, that the result has the schema a fresh install of
// the current code has, and that the save-sync rows a release device holds
// survive the upgrade: NeoSync's copy into the save-sync record (NEO-319) at
// v205 (NEO-320), and RomM's copy as NEO-321's step will copy them.
//
// The fixture's rows are an Android device's, so the upgrade keys their paths
// as Android does (SavePathPlatform.debugCurrentOverride), whatever the test
// host.
//
// The rule: every migration is tested upgrading from the current release.
// When a new release ships, add its fixture and point
// test/support/release_database.dart at it (keep the old fixture only if a
// test still needs it).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SavePathPlatform.debugCurrentOverride = SavePathPlatform.android;
  });

  tearDown(() {
    SavePathPlatform.debugCurrentOverride = null;
  });

  group('upgrading from release $releaseName', () {
    test('every step runs from the release to the current version, logging '
        'no error', () async {
      final upgraded = await upgradeReleaseDatabase();
      addTearDown(upgraded.close);
      final db = upgraded.db;

      expect(upgraded.errors, isEmpty);
      expect(userVersion(db), currentDatabaseVersion());
      expect(db.select('PRAGMA integrity_check').single.values.single, 'ok');
      expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    });

    test('the upgraded schema matches a fresh install of the current code, '
        'apart from the differences listed', () async {
      final release = await upgradeReleaseDatabase();
      final upgraded = schemaOf(release.db);
      await release.close();
      final fresh = await freshInstallSchema();

      final differences = [
        for (final fact in upgraded.difference(fresh))
          'only after upgrade: $fact',
        for (final fact in fresh.difference(upgraded))
          'only in a fresh install: $fact',
      ]..sort();
      // Listed exactly, so a difference that goes away fails here too and
      // is taken off the list.
      expect(differences, _knownSchemaDifferences.toList()..sort());
    });
  });

  group('save-sync records upgraded from release $releaseName', () {
    late Database db;

    // `app_neo_sync_state` as the release has it: no remote_revision (v199),
    // seen_cloud_hash or seen_local_token (v202).
    const releaseRows = <Map<String, Object?>>[
      // NeoSync: one file under two spellings of Android's primary storage,
      // the second written last.
      {
        'id': 1,
        'provider': 'neosync',
        'file_path': '/sdcard/RetroArch/saves/snes/Chrono Trigger.srm',
        'local_modified_at': 1700000000000,
        'cloud_updated_at': 1700000050000,
        'file_size': 8192,
        'file_hash': 'hash-ct-old',
      },
      // NeoSync, changed on both sides: file time 0 and no hash.
      {
        'id': 2,
        'provider': 'neosync',
        'file_path': '/storage/emulated/0/RetroArch/saves/gba/Metroid.srm',
        'local_modified_at': 0,
        'cloud_updated_at': 1700000200000,
        'file_size': 32768,
        'file_hash': null,
      },
      {
        'id': 3,
        'provider': 'neosync',
        'file_path':
            '/storage/emulated/0/RetroArch/saves/snes/Chrono Trigger.srm',
        'local_modified_at': 1700000400000,
        'cloud_updated_at': 1700000450000,
        'file_size': 8200,
        'file_hash': 'hash-ct-new',
      },
      // RomM's row for the same file, under the other spelling.
      {
        'id': 4,
        'provider': 'romm',
        'file_path': '/sdcard/RetroArch/saves/snes/Chrono Trigger.srm',
        'local_modified_at': 1700000500000,
        'cloud_updated_at': 1700000600000,
        'file_size': 8200,
        'file_hash': 'hash-ct-romm',
      },
      // RomM, download again: cloud time 0.
      {
        'id': 5,
        'provider': 'romm',
        'file_path': '/storage/emulated/0/RetroArch/saves/gb/Tetris.srm',
        'local_modified_at': 1700000700000,
        'cloud_updated_at': 0,
        'file_size': 8192,
        'file_hash': 'hash-tetris',
      },
      // RomM, changed on both sides.
      {
        'id': 6,
        'provider': 'romm',
        'file_path': '/storage/emulated/0/RetroArch/saves/nes/Zelda.srm',
        'local_modified_at': 0,
        'cloud_updated_at': 1700000800000,
        'file_size': 8192,
        'file_hash': null,
      },
    ];

    Map<String, Object?> releaseRow(int id) =>
        releaseRows.singleWhere((row) => row['id'] == id);

    late UpgradedRelease upgraded;

    setUp(() async {
      upgraded = await upgradeReleaseDatabase(
        seed: (release) {
          for (final row in releaseRows) {
            release.execute(
              'INSERT INTO app_neo_sync_state (${row.keys.join(', ')}) '
              'VALUES (${List.filled(row.length, '?').join(', ')})',
              row.values.toList(),
            );
          }
        },
      );
      db = upgraded.db;
    });

    tearDown(() => upgraded.close());

    List<Map<String, Object?>> stateRows() => [
      for (final row in db.select(
        'SELECT * FROM app_neo_sync_state ORDER BY id',
      ))
        {for (final column in row.keys) column: row[column]},
    ];

    /// The release's rows, with the columns later versions added empty.
    final upgradedRows = [
      for (final row in releaseRows)
        {
          ...row,
          'remote_revision': null,
          'seen_cloud_hash': null,
          'seen_local_token': null,
        },
    ];

    int count(String table) =>
        db.select('SELECT COUNT(*) AS n FROM $table').single['n'] as int;

    void copyBoth() {
      for (final provider in ['neosync', 'romm']) {
        SyncRecordCopy.copyProvider(
          db,
          provider,
          platform: SavePathPlatform.android,
          sameFile: (a, b) => false,
        );
      }
    }

    List<SyncItem> items() => [
      for (final row in db.select('SELECT * FROM app_sync_items ORDER BY id'))
        SyncItem.fromRow(row),
    ];

    SyncItem itemAt(String path) =>
        items().singleWhere((item) => item.path == path);

    List<SyncRemote> remotesOf(SyncItem item) => [
      for (final row in db.select(
        'SELECT * FROM app_sync_remotes WHERE item_id = ? ORDER BY id',
        [item.id],
      ))
        SyncRemote.fromRow(row),
    ];

    SyncRemote remote(String path, String provider) =>
        remotesOf(itemAt(path)).singleWhere((r) => r.provider == provider);

    void expectCopied(
      SyncRemote copied,
      Map<String, Object?> row, {
      required bool serverTime,
    }) {
      expect(copied.scope, '', reason: 'unscoped');
      expect(copied.serverTime, serverTime ? row['cloud_updated_at'] : isNull);
      expect(copied.syncedCloudTime, row['cloud_updated_at']);
      expect(copied.syncedFileTime, row['local_modified_at']);
      expect(copied.syncedFileSize, row['file_size']);
      expect(copied.baseHash, row['file_hash']);
      expect(copied.baseRevision, isNull);
      expect(copied.seenHash, isNull);
      expect(copied.seenLocalToken, isNull);
      expect(copied.serverId, isNull);
      expect(copied.state, isNull);
    }

    const chronoTrigger =
        '/storage/emulated/0/RetroArch/saves/snes/Chrono Trigger.srm';

    test('the release rows survive the upgrade, with the new columns '
        'empty', () {
      expect(stateRows(), upgradedRows);
    });

    test('the upgrade leaves the RomM account tables empty, and copies '
        "only NeoSync's rows into the record (v205)", () {
      expect(count('app_romm_link_scope'), 0);
      expect(count('app_romm_parked_rows'), 0);
      expect(count('app_sync_items'), 2);
      expect(count('app_sync_remotes'), 2);
      expect(db.select('SELECT DISTINCT provider FROM app_sync_remotes'), [
        {'provider': 'neosync'},
      ], reason: "RomM's rows are NEO-321's step");
    });

    test('v205 copied the NeoSync rows unscoped, without a server time, '
        'exactly as recorded, the two Android spellings as one item', () {
      // The row written last wins, its path included.
      expectCopied(
        remote(chronoTrigger, 'neosync'),
        releaseRow(3),
        serverTime: false,
      );
      expectCopied(
        remote(releaseRow(2)['file_path']! as String, 'neosync'),
        releaseRow(2),
        serverTime: false,
      );
      expect(
        itemAt(chronoTrigger).pathKey,
        '/storage/emulated/0/retroarch/saves/snes/chrono trigger.srm',
      );
      expect(
        items().where((item) => item.path.startsWith('/sdcard/')),
        isEmpty,
        reason: "row 1's spelling joined row 3's item",
      );
      expect(stateRows(), upgradedRows, reason: 'the copy only reads');
    });

    test('copying the NeoSync rows again changes nothing', () {
      final before = [
        for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
      ];

      final summary = SyncRecordCopy.copyProvider(
        db,
        'neosync',
        platform: SavePathPlatform.android,
        sameFile: (a, b) => false,
      );

      expect(summary.itemsCreated, 0);
      expect(summary.remotesCreated, 0);
      expect(summary.remotesKept, 2);
      expect(summary.rowsSkipped, 0);
      expect(summary.ambiguousKeys, 0);
      expect([
        for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
      ], before);
    });

    test('RomM rows copy unscoped, with the recorded cloud time as server '
        'time unless it is 0', () {
      final summary = SyncRecordCopy.copyProvider(
        db,
        'romm',
        platform: SavePathPlatform.android,
        sameFile: (a, b) => false,
      );

      expect(summary.itemsCreated, 2);
      expect(summary.remotesCreated, 3);
      expect(summary.rowsSkipped, 0);
      expect(summary.ambiguousKeys, 0);
      // RomM's row joins the item v205 made for NeoSync's.
      expectCopied(
        remote(chronoTrigger, 'romm'),
        releaseRow(4),
        serverTime: true,
      );
      // Row 5's cloud time is 0, "download again": no time for the engine.
      for (final (id, serverTime) in [(5, false), (6, true)]) {
        expectCopied(
          remote(releaseRow(id)['file_path']! as String, 'romm'),
          releaseRow(id),
          serverTime: serverTime,
        );
      }
      expect(stateRows(), upgradedRows, reason: 'the copy only reads');
    });

    test('both providers and both Android spellings of one file become one '
        'item with two remotes', () {
      copyBoth();

      expect(items().map((item) => item.path), [
        chronoTrigger,
        releaseRow(2)['file_path'],
        releaseRow(5)['file_path'],
        releaseRow(6)['file_path'],
      ]);
      expect(count('app_sync_remotes'), 5);
      final item = itemAt(chronoTrigger);
      expect(
        item.pathKey,
        '/storage/emulated/0/retroarch/saves/snes/chrono trigger.srm',
      );
      expect(remotesOf(item).map((r) => r.provider), ['neosync', 'romm']);
      expectCopied(
        remote(chronoTrigger, 'neosync'),
        releaseRow(3),
        serverTime: false,
      );
      expectCopied(
        remote(chronoTrigger, 'romm'),
        releaseRow(4),
        serverTime: true,
      );
    });

    test('special values carry over unchanged', () {
      copyBoth();

      // Changed on both sides: file time 0, no hash.
      final metroid = remote(releaseRow(2)['file_path']! as String, 'neosync');
      expect(metroid.syncedFileTime, 0);
      expect(metroid.baseHash, isNull);
      final zelda = remote(releaseRow(6)['file_path']! as String, 'romm');
      expect(zelda.syncedFileTime, 0);
      expect(zelda.baseHash, isNull);
      // Download again: cloud time 0.
      final tetris = remote(releaseRow(5)['file_path']! as String, 'romm');
      expect(tetris.syncedCloudTime, 0);
      expect(tetris.serverTime, isNull, reason: 'no time for the engine');
    });
  });
}

/// Schema differences between an upgraded database and a fresh install that
/// predate the save-sync work. Each says since when and why.
const Set<String> _knownSchemaDifferences = {
  // Pre-existing since v193 (#857): fresh installs create
  // user_config.secondary_hide_system_logo with DEFAULT 1, but v193 only adds
  // the column (with DEFAULT 1) when it is missing, and the release already
  // has it from v174 with DEFAULT 0. v193 sets the existing row to 1, so the
  // difference shows only for a row created after the upgrade (a device that
  // had saved no setting yet, or after its user data is cleared): that row
  // shows the logo where a fresh install hides it.
  'only after upgrade: column user_config.secondary_hide_system_logo: '
      'INTEGER DEFAULT 0',
  'only in a fresh install: column user_config.secondary_hide_system_logo: '
      'INTEGER DEFAULT 1',
};
