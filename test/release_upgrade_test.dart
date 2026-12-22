import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/constants/recent_card_sizes.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/data/datasources/sync_record_copy.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/romm_link_scope_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/release_database.dart';
import 'support/sync_remotes_v209.dart';

// Upgrading from the current release: a database exactly as a fresh install
// of the release leaves it (test/fixtures/, made by the release's own
// start-up code) is upgraded the way a device upgrades it, every migration in
// order, to the current code's version. This guards that every step runs on
// a real release database, that the result has the schema a fresh install of
// the current code has, and that the save-sync rows a release device holds
// survive the upgrade: NeoSync's copy into the save-sync record (NEO-319) at
// v205 (NEO-320), and RomM's at v208 (NEO-321). Rows the release can't hold
// (a RomM account recorded, rows set aside for other accounts) are seeded
// at a later step's tables (upgradeReleaseDatabase's seedAt).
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

      await _expectFreshInstallSchema(upgraded);
    });
  });

  group('a settings row created after upgrading from release $releaseName', () {
    // NEO-328: upgraded columns keep the release's defaults (the dual screen
    // shows the logo), so the writer gives a row it creates a fresh
    // install's values. The card size can't regress from this release (its
    // default was already the compact one); the unit tests in
    // test/user_config_new_row_defaults_test.dart cover the older default.
    test('a settings row created after the upgrade hides the logo, as on a '
        'fresh install', () async {
      final upgraded = await upgradeReleaseDatabase();
      addTearDown(upgraded.close);
      final db = upgraded.db;
      // The release creates the row the first time a setting is saved, so
      // this is a device that had saved no setting before it updated.
      expect(db.select('SELECT * FROM user_config'), isEmpty);

      await SqliteService.saveUserConfig(themeName: 'dark');

      final row = db.select('SELECT * FROM user_config').single;
      expect(row['secondary_hide_system_logo'], 1);
      expect(row['recent_card_size'], RecentCardSizes.twoByOne);
      expect(row['theme_name'], 'dark');
    });

    test('a first save that shows the logo still shows it', () async {
      final upgraded = await upgradeReleaseDatabase();
      addTearDown(upgraded.close);
      final db = upgraded.db;
      expect(db.select('SELECT * FROM user_config'), isEmpty);

      await SqliteService.saveUserConfig(secondaryHideSystemLogo: 0);

      expect(
        db
            .select('SELECT secondary_hide_system_logo FROM user_config')
            .single
            .values
            .single,
        0,
      );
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
      // RomM, a shared memory card under both spellings: the row written
      // last (8) has the earlier file time, so RomM's card read chose 7.
      {
        'id': 7,
        'provider': 'romm',
        'file_path': '/sdcard/RetroArch/saves/ps2/Mcd001.ps2',
        'local_modified_at': 1700000990000,
        'cloud_updated_at': 1700000995000,
        'file_size': 8388608,
        'file_hash': 'hash-card-later-time',
      },
      {
        'id': 8,
        'provider': 'romm',
        'file_path': '/storage/emulated/0/RetroArch/saves/ps2/Mcd001.ps2',
        'local_modified_at': 1700000900000,
        'cloud_updated_at': 1700000905000,
        'file_size': 8388608,
        'file_hash': 'hash-card-written-last',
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
      expect(copied.seenServerId, isNull);
      expect(copied.seenServerTime, isNull);
      expect(copied.seenServerSize, isNull);
      expect(copied.serverId, isNull);
      expect(copied.state, isNull);
    }

    const chronoTrigger =
        '/storage/emulated/0/RetroArch/saves/snes/Chrono Trigger.srm';
    const card = '/storage/emulated/0/RetroArch/saves/ps2/Mcd001.ps2';

    test('the release rows survive the upgrade, with the new columns '
        'empty', () {
      expect(stateRows(), upgradedRows);
    });

    test('the upgrade leaves the RomM account tables empty, and copies both '
        "providers' rows into the record (v205, v208)", () {
      expect(count('app_romm_link_scope'), 0);
      expect(count('app_romm_parked_rows'), 0);
      expect(count('app_sync_items'), 5);
      expect(
        db.select(
          'SELECT provider, COUNT(*) AS n FROM app_sync_remotes '
          'GROUP BY provider ORDER BY provider',
        ),
        [
          {'provider': 'neosync', 'n': 2},
          {'provider': 'romm', 'n': 4},
        ],
      );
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

    test('v208 copied the RomM rows unscoped, with the recorded cloud time '
        'as server time unless it is 0', () {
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

    test('copying the RomM rows again changes nothing', () {
      final before = [
        for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
      ];

      final summary = SyncRecordCopy.copyProvider(
        db,
        'romm',
        platform: SavePathPlatform.android,
        sameFile: (a, b) => false,
      );

      expect(summary.itemsCreated, 0);
      expect(summary.remotesCreated, 0);
      expect(summary.remotesKept, 4);
      expect(summary.rowsSkipped, 0);
      expect(summary.ambiguousKeys, 0);
      expect([
        for (final row in db.select('SELECT * FROM app_sync_remotes')) {...row},
      ], before);
    });

    test('both providers and both Android spellings of one file become one '
        'item with two remotes', () {
      expect(items().map((item) => item.path), [
        chronoTrigger,
        releaseRow(2)['file_path'],
        releaseRow(5)['file_path'],
        releaseRow(6)['file_path'],
        card,
      ]);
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

    test("a RomM card kept under both spellings is one record: the row "
        "written last, where RomM's card read chose the later file "
        'time', () async {
      expectCopied(remote(card, 'romm'), releaseRow(8), serverTime: true);
      for (final spelling in [card, releaseRow(7)['file_path']! as String]) {
        final record = await SyncRepository.getSyncState('romm', spelling);
        expect(record?['file_hash'], 'hash-card-written-last');
        expect(record?['local_modified_at'], 1700000900000);
      }
    });

    test('the first RomM account check claims the copied RomM records, and '
        "leaves NeoSync's", () async {
      const account = 'romm-account:1@1700000000';

      final result = await RommLinkScopeRepository.adopt(account);

      expect(result.change, RommScopeChange.adopted);
      expect(
        db.select(
          'SELECT DISTINCT provider, scope FROM app_sync_remotes '
          'ORDER BY provider',
        ),
        [
          {'provider': 'neosync', 'scope': ''},
          {'provider': 'romm', 'scope': account},
        ],
      );
      final record = await SyncRepository.getSyncState(
        'romm',
        releaseRow(4)['file_path']! as String,
      );
      expect(record?['file_hash'], 'hash-ct-romm');
      expect(
        await SyncRepository.knownNeverSynced(
          'romm',
          releaseRow(5)['file_path']! as String,
        ),
        isFalse,
      );
      // Another account meets the saves for the first time.
      await RommLinkScopeRepository.adopt('romm-account:2@1700000000');
      expect(await SyncRepository.getSyncState('romm', chronoTrigger), isNull);
    });

    test('special values carry over unchanged', () {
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

  group('RomM records seeded before v208', () {
    const accountA = 'romm-account:1@1700000000';
    const accountB = 'romm-account:2@1700000000';
    const accountC = 'romm-account:3@1700000000';
    const game = '/storage/emulated/0/RetroArch/saves/snes/Chrono Trigger.srm';
    const other = '/storage/emulated/0/RetroArch/saves/gb/Tetris.srm';

    void state(Database release, String provider, String path, String hash) =>
        release.execute(
          'INSERT INTO app_neo_sync_state (provider, file_path, '
          'local_modified_at, cloud_updated_at, file_size, file_hash) '
          'VALUES (?, ?, 1700000000000, 1700000100000, 8192, ?)',
          [provider, path, hash],
        );

    void park(
      Database release,
      String scope,
      String table,
      Map<String, Object?> row,
    ) => release.execute(
      'INSERT INTO app_romm_parked_rows (scope, source_table, row_json) '
      'VALUES (?, ?, ?)',
      [scope, table, jsonEncode(row)],
    );

    Map<String, Object?> parkedState(int id, String path, String hash) => {
      'id': id,
      'provider': 'romm',
      'file_path': path,
      'local_modified_at': 1600000000000,
      'cloud_updated_at': 0,
      'file_size': 4096,
      'file_hash': hash,
      'remote_revision': null,
      'seen_cloud_hash': null,
      'seen_local_token': null,
    };

    Future<String?> hashRead(String path) async =>
        (await SyncRepository.getSyncState('romm', path))?['file_hash']
            as String?;

    test('at v207: live rows copy under the account recorded, rows set aside '
        "under theirs, and NeoSync's written since v205 are not copied "
        'again', () async {
      final upgraded = await upgradeReleaseDatabase(
        seedAt: 207,
        seed: (release) {
          release.execute(
            'INSERT INTO app_romm_link_scope (id, scope) VALUES (1, ?)',
            [accountA],
          );
          state(release, 'romm', game, 'a');
          state(release, 'neosync', game, 'n');
          park(
            release,
            accountB,
            'app_neo_sync_state',
            parkedState(9, game, 'b'),
          );
          park(
            release,
            accountC,
            'app_neo_sync_state',
            parkedState(10, other, 'c'),
          );
          park(release, accountB, 'app_romm_rom_map', {
            'romname': 'Chrono Trigger.sfc',
            'system_folder': 'snes',
            'romm_rom_id': 7,
            'link_source': 'download',
          });
        },
      );
      addTearDown(upgraded.close);
      final db = upgraded.db;

      expect(upgraded.errors, isEmpty);
      expect(userVersion(db), currentDatabaseVersion());
      expect(
        {
          for (final row in db.select(
            'SELECT provider, scope, base_hash, server_time '
            'FROM app_sync_remotes',
          ))
            row['base_hash']: (
              row['provider'],
              row['scope'],
              row['server_time'],
            ),
        },
        {
          'a': ('romm', accountA, 1700000100000),
          'b': ('romm', accountB, null),
          'c': ('romm', accountC, null),
        },
        reason: "NeoSync's row came after v205",
      );
      expect(await hashRead(game), 'a');
      expect(await hashRead(other), isNull, reason: "C's record");

      final result = await RommLinkScopeRepository.adopt(accountB);

      expect(result.change, RommScopeChange.switched);
      expect(result.restored, 1, reason: 'the link; sync rows stay set aside');
      expect(await hashRead(game), 'b');
      expect(await hashRead(other), isNull);
      expect(
        db.select(
          'SELECT scope FROM app_romm_parked_rows '
          "WHERE source_table = 'app_neo_sync_state' ORDER BY id",
        ),
        [
          {'scope': accountB},
          {'scope': accountC},
        ],
      );
      await RommLinkScopeRepository.adopt(accountC);
      expect(await hashRead(other), 'c');
      expect(await hashRead(game), isNull);
    });

    test('at v205: the upgrade passes 206 and 207 by and copies at '
        '208', () async {
      final upgraded = await upgradeReleaseDatabase(
        seedAt: 205,
        seed: (release) => state(release, 'romm', game, 'r'),
      );
      addTearDown(upgraded.close);

      expect(upgraded.errors, isEmpty);
      expect(userVersion(upgraded.db), currentDatabaseVersion());
      expect(
        upgraded.db.select(
          'SELECT provider, scope, base_hash FROM app_sync_remotes',
        ),
        [
          {'provider': 'romm', 'scope': '', 'base_hash': 'r'},
        ],
      );
    });
  });

  group('a save-sync record as v209 left it', () {
    // A device that ran a build at v209, its records holding what the copies
    // never write (a version seen, an account). Its table is made from its own
    // literal rather than by this build's v203 step, which must build the same
    // one.
    test('at v209: v212 adds the server row, time and size of a version '
        'seen, null, and keeps every record', () async {
      const path = '/storage/emulated/0/RetroArch/states/Tetris.state';
      late final List<Map<String, Object?>> before;
      List<Map<String, Object?>> remotesIn(Database db) => [
        for (final row in db.select(
          'SELECT * FROM app_sync_remotes ORDER BY id',
        ))
          {...row},
      ];

      final upgraded = await upgradeReleaseDatabase(
        seedAt: 209,
        seed: (release) {
          final built = schemaOf(release);
          release.execute('DROP TABLE app_sync_remotes');
          release.execute(createAppSyncRemotesTableAtV209Sql);
          expect(built, schemaOf(release), reason: 'v203 to v209 built it so');
          release.execute(
            'INSERT INTO app_sync_items (id, path, path_key) VALUES (4, ?, ?)',
            [path, savePathKey(path, platform: SavePathPlatform.android)],
          );
          // NeoSync's, with another core's version seen, and RomM's.
          release.execute(
            'INSERT INTO app_sync_remotes (id, item_id, provider, scope, '
            'base_revision, base_hash, server_time, seen_hash, '
            'seen_local_token, synced_file_time, synced_file_size, '
            'synced_cloud_time, updated_at) VALUES '
            "(6, 4, 'neosync', 'neosync-user:user-a', 3, 'n', NULL, 'seen', "
            "'core', 1700000000000, 8192, 1700000100000, "
            "'2026-01-02 03:04:05'), "
            "(8, 4, 'romm', 'romm-account:1@1700000000', NULL, 'r', "
            '1700000200000, NULL, NULL, 1700000000000, 8192, 1700000200000, '
            "'2026-01-02 03:04:06')",
          );
          before = remotesIn(release);
        },
      );
      final db = upgraded.db;
      final errors = upgraded.errors;
      final version = userVersion(db);
      final after = remotesIn(db);
      final items = [
        for (final row in db.select('SELECT id, path FROM app_sync_items'))
          {...row},
      ];
      final schema = schemaOf(db);
      await upgraded.close();

      expect(errors, isEmpty);
      expect(version, currentDatabaseVersion());
      expect(version, greaterThanOrEqualTo(212));
      expect(before, hasLength(2));
      expect(before.first.keys, isNot(contains('seen_server_id')));
      expect(before.first.keys, isNot(contains('seen_server_time')));
      expect(before.first.keys, isNot(contains('seen_server_size')));
      expect(after, [
        for (final row in before)
          {
            ...row,
            'seen_server_id': null,
            'seen_server_time': null,
            'seen_server_size': null,
          },
      ]);
      expect(items, [
        {'id': 4, 'path': path},
      ]);
      await _expectFreshInstallSchema(schema);
    });
  });
}

/// Asserts that [upgraded], an upgraded database's [schemaOf], is a fresh
/// install's but for [_knownSchemaDifferences]. Listed exactly, so a
/// difference that goes away fails here too and is taken off the list. Opens
/// a database of its own, so the upgraded one must be closed first.
Future<void> _expectFreshInstallSchema(Set<String> upgraded) async {
  final fresh = await freshInstallSchema();
  final differences = [
    for (final fact in upgraded.difference(fresh)) 'only after upgrade: $fact',
    for (final fact in fresh.difference(upgraded))
      'only in a fresh install: $fact',
  ]..sort();
  expect(differences, _knownSchemaDifferences.toList()..sort());
}

/// Schema differences between an upgraded database and a fresh install that
/// predate the save-sync work. Each says since when and why.
const Set<String> _knownSchemaDifferences = {
  // Since v193 (#857): fresh installs create
  // user_config.secondary_hide_system_logo with DEFAULT 1, but v193 only adds
  // the column (with DEFAULT 1) when it is missing, and the release already
  // has it from v174 with DEFAULT 0. v193 sets the existing row to 1, and
  // since NEO-328 the settings writer gives a row it creates the new value
  // (SqliteService._newRowDefaults), so no row takes the old default any more
  // ('a settings row created after the upgrade hides the logo', above): the
  // column's default is all that differs.
  'only after upgrade: column user_config.secondary_hide_system_logo: '
      'INTEGER DEFAULT 0',
  'only in a fresh install: column user_config.secondary_hide_system_logo: '
      'INTEGER DEFAULT 1',
};
