import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/data/datasources/sync_record_copy.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/repositories/sync_record_repository.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:sqlite3/sqlite3.dart';

// NEO-319: each provider's rows of `app_neo_sync_state` (and RomM's rows set
// aside for other accounts) are copied into the save-sync record when the
// provider moves over. The copy merges two spellings only when they are
// surely one file, keeps the row written last, and never writes the old
// tables.
void main() {
  late Database db;

  const android = SavePathPlatform.android;
  const linux = SavePathPlatform.linux;
  const macos = SavePathPlatform.macos;

  const accountA = 'romm-account:1@1700000000';
  const accountB = 'romm-account:2@1800000000';

  /// `app_neo_sync_state` as each version left it.
  const v198Table = '''
    CREATE TABLE app_neo_sync_state (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      provider TEXT NOT NULL DEFAULT 'neosync',
      file_path TEXT NOT NULL,
      local_modified_at INTEGER NOT NULL,
      cloud_updated_at INTEGER NOT NULL,
      file_size INTEGER NOT NULL,
      file_hash TEXT,
      UNIQUE(provider, file_path)
    )
  ''';
  const v199Table = '''
    CREATE TABLE app_neo_sync_state (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      provider TEXT NOT NULL DEFAULT 'neosync',
      file_path TEXT NOT NULL,
      local_modified_at INTEGER NOT NULL,
      cloud_updated_at INTEGER NOT NULL,
      file_size INTEGER NOT NULL,
      file_hash TEXT,
      remote_revision INTEGER,
      UNIQUE(provider, file_path)
    )
  ''';

  /// Opens a database as an old device has it: [stateTable] for
  /// `app_neo_sync_state` (null: none), the RomM scope tables unless
  /// [rommScopeTables] is false, then migration v203.
  Future<void> open({
    String? stateTable = SqliteMigrations.createAppNeoSyncStateTableSql,
    bool rommScopeTables = true,
    bool migrate = true,
  }) async {
    db = sqlite3.openInMemory();
    db.execute('PRAGMA foreign_keys = ON');
    if (stateTable != null) db.execute(stateTable);
    if (rommScopeTables) {
      db.execute(SqliteMigrations.createAppRommLinkScopeTableSql);
      db.execute(SqliteMigrations.createAppRommParkedRowsTableSql);
    }
    if (migrate) await SqliteMigrations.migrateToVersion(db, 203);
  }

  tearDown(() => db.close());

  List<String> stateColumns() => db
      .select('PRAGMA table_info(app_neo_sync_state)')
      .map((c) => c['name'].toString())
      .toList();

  /// Writes a row of `app_neo_sync_state` the way `saveSyncState` does
  /// (replaced whole), with only the columns the table has.
  void state(
    String provider,
    String path, {
    int modified = 100,
    int cloud = 200,
    int size = 300,
    String? hash = 'hash',
    int? revision,
    String? seenHash,
    String? seenToken,
  }) {
    final columns = stateColumns();
    final values = <String, Object?>{
      'provider': provider,
      'file_path': path,
      'local_modified_at': modified,
      'cloud_updated_at': cloud,
      'file_size': size,
      'file_hash': hash,
      if (columns.contains('remote_revision')) 'remote_revision': revision,
      if (columns.contains('seen_cloud_hash')) 'seen_cloud_hash': seenHash,
      if (columns.contains('seen_local_token')) 'seen_local_token': seenToken,
    };
    db.execute(
      'INSERT OR REPLACE INTO app_neo_sync_state (${values.keys.join(', ')}) '
      'VALUES (${List.filled(values.length, '?').join(', ')})',
      values.values.toList(),
    );
  }

  void linkScope(String scope) => db.execute(
    'INSERT INTO app_romm_link_scope (id, scope) VALUES (1, ?)',
    [scope],
  );

  void park(String scope, Object? row, {String table = 'app_neo_sync_state'}) =>
      db.execute(
        'INSERT INTO app_romm_parked_rows (scope, source_table, row_json) '
        'VALUES (?, ?, ?)',
        [scope, table, row is String ? row : jsonEncode(row)],
      );

  Map<String, Object?> parkedState(
    String path, {
    int? id,
    int modified = 100,
    int cloud = 200,
    int size = 300,
    String? hash = 'hash',
  }) => {
    'id': ?id,
    'provider': 'romm',
    'file_path': path,
    'local_modified_at': modified,
    'cloud_updated_at': cloud,
    'file_size': size,
    'file_hash': hash,
    'remote_revision': null,
    'seen_cloud_hash': null,
    'seen_local_token': null,
  };

  SyncRecordCopySummary copy(
    String provider, {
    SavePathPlatform platform = linux,
    bool Function(String a, String b)? sameFile,
  }) => SyncRecordCopy.copyProvider(
    db,
    provider,
    platform: platform,
    sameFile: sameFile ?? (a, b) => false,
  );

  List<Map<String, Object?>> rows(String table) => [
    for (final row in db.select('SELECT * FROM $table ORDER BY id'))
      {for (final column in row.keys) column: row[column]},
  ];

  List<Map<String, Object?>> items() => rows('app_sync_items');
  List<Map<String, Object?>> remotes() => rows('app_sync_remotes');

  Map<String, Object?> remoteOf(int itemId, String provider, String scope) =>
      db.select(
        'SELECT * FROM app_sync_remotes '
        'WHERE item_id = ? AND provider = ? AND scope = ?',
        [itemId, provider, scope],
      ).single;

  int itemIdOf(String path) =>
      db.select('SELECT id FROM app_sync_items WHERE path = ?', [
            path,
          ]).single['id']
          as int;

  /// Everything of the old tables: their schema and their rows.
  List<Object?> oldTables() => [
    for (final table in [
      'app_neo_sync_state',
      'app_romm_parked_rows',
      'app_romm_link_scope',
    ]) ...[
      db
          .select(
            "SELECT sql FROM sqlite_master WHERE tbl_name = ? ORDER BY name",
            [table],
          )
          .map((r) => r['sql'])
          .toList(),
      if (db.select("SELECT 1 FROM sqlite_master WHERE name = ?", [
        table,
      ]).isNotEmpty)
        rows(table),
    ],
  ];

  group('an old device\'s NeoSync rows', () {
    test('become one item and one unscoped remote each', () async {
      await open();
      state(
        'neosync',
        '/saves/snes/Mario.srm',
        modified: 11,
        cloud: 22,
        size: 33,
        hash: 'abc',
        revision: 4,
        seenHash: 'seen',
        seenToken: 'core',
      );

      final summary = copy('neosync');

      expect(summary.itemsCreated, 1);
      expect(summary.remotesCreated, 1);
      final item = items().single;
      expect(item['path'], '/saves/snes/Mario.srm');
      expect(item['path_key'], '/saves/snes/Mario.srm');
      for (final column in [
        'system',
        'game',
        'kind',
        'suffix',
        'file_time',
        'file_size',
        'file_hash',
      ]) {
        expect(item[column], isNull, reason: column);
      }
      final remote = remotes().single;
      expect(remote['item_id'], item['id']);
      expect(remote['provider'], 'neosync');
      expect(remote['scope'], '');
      expect(remote['base_hash'], 'abc');
      expect(remote['base_revision'], 4);
      // NeoSync's "cloud time" was a device's file time, not the server's:
      // the engine gets none, the old NeoSync paths keep theirs.
      expect(remote['server_time'], isNull);
      expect(remote['synced_cloud_time'], 22);
      expect(remote['synced_file_time'], 11);
      expect(remote['synced_file_size'], 33);
      expect(remote['seen_hash'], 'seen');
      expect(remote['seen_local_token'], 'core');
      expect(remote['server_id'], isNull);
      expect(remote['state'], isNull);
    });

    test('leave RomM\'s rows alone', () async {
      await open();
      state('neosync', '/saves/a.srm');
      state('romm', '/saves/b.srm');

      copy('neosync');

      expect(items().map((i) => i['path']), ['/saves/a.srm']);
      expect(remotes().single['provider'], 'neosync');
    });

    test('copy from a v198 table, before the revision and the versions left '
        'alone', () async {
      await open(stateTable: v198Table);
      state('neosync', '/saves/a.srm', hash: 'h');

      final summary = copy('neosync');

      expect(summary.remotesCreated, 1);
      final remote = remotes().single;
      expect(remote['base_hash'], 'h');
      expect(remote['base_revision'], isNull);
      expect(remote['seen_hash'], isNull);
      expect(remote['seen_local_token'], isNull);
    });

    test('copy from a v199 table, with the revision only', () async {
      await open(stateTable: v199Table);
      state('neosync', '/saves/a.srm', revision: 9);

      copy('neosync');

      expect(remotes().single['base_revision'], 9);
      expect(remotes().single['seen_hash'], isNull);
    });

    test('carry the special values over unchanged', () async {
      await open();
      // A time of 0 with no hash is the old paths' "changed on both sides".
      // A cloud time of 0 is their "download again at the next launch".
      state('neosync', '/saves/a.srm', modified: 0, hash: null, cloud: 0);
      state('neosync', '/saves/b.srm', cloud: 0);

      copy('neosync');

      final a = remoteOf(itemIdOf('/saves/a.srm'), 'neosync', '');
      expect(a['synced_file_time'], 0);
      expect(a['base_hash'], isNull);
      expect(a['server_time'], isNull);
      expect(a['synced_cloud_time'], 0);
      final b = remoteOf(itemIdOf('/saves/b.srm'), 'neosync', '');
      expect(b['synced_cloud_time'], 0);
      expect(b['synced_file_time'], 100);
    });
  });

  group('an old device\'s RomM rows', () {
    test(
      'take the account recorded for them, and RomM\'s server time',
      () async {
        await open();
        linkScope(accountA);
        state('romm', '/saves/a.srm', cloud: 1234, modified: 0, hash: null);

        copy('romm');

        final remote = remotes().single;
        expect(remote['provider'], 'romm');
        expect(remote['scope'], accountA);
        expect(remote['server_time'], 1234);
        expect(remote['synced_cloud_time'], 1234);
        expect(remote['synced_file_time'], 0);
        expect(remote['base_hash'], isNull);
      },
    );

    test('carry a cloud time of 0 ("download again") over unchanged for the '
        'old paths, but give the engine no server time', () async {
      await open();
      linkScope(accountA);
      state('romm', '/saves/a.srm', cloud: 0);

      copy('romm');

      expect(remotes().single['synced_cloud_time'], 0);
      expect(remotes().single['server_time'], isNull);
    });

    test('with no account recorded are unscoped', () async {
      await open();
      state('romm', '/saves/a.srm');

      copy('romm');

      expect(remotes().single['scope'], '');
    });

    test('are unscoped when the scope table is missing', () async {
      await open(rommScopeTables: false);
      state('romm', '/saves/a.srm');

      final summary = copy('romm');

      expect(summary.remotesCreated, 1);
      expect(remotes().single['scope'], '');
    });

    test('leave NeoSync\'s rows alone', () async {
      await open();
      state('neosync', '/saves/a.srm');
      state('romm', '/saves/b.srm');

      copy('romm');

      expect(items().map((i) => i['path']), ['/saves/b.srm']);
    });
  });

  group('rows set aside for other RomM accounts', () {
    test('move with their account', () async {
      await open();
      linkScope(accountA);
      state('romm', '/saves/live.srm');
      park(accountB, parkedState('/saves/parked.srm', id: 7, cloud: 55));

      final summary = copy('romm');

      expect(summary.remotesCreated, 2);
      final parked = remoteOf(itemIdOf('/saves/parked.srm'), 'romm', accountB);
      expect(parked['server_time'], 55);
      expect(parked['synced_cloud_time'], 55);
      expect(
        remoteOf(itemIdOf('/saves/live.srm'), 'romm', accountA)['scope'],
        accountA,
      );
    });

    test('and the live row of the same file share one item', () async {
      await open();
      linkScope(accountA);
      state('romm', '/saves/a.srm', hash: 'live');
      park(accountB, parkedState('/saves/a.srm', id: 1, hash: 'parked'));

      copy('romm');

      final item = items().single;
      expect(
        remoteOf(item['id'] as int, 'romm', accountA)['base_hash'],
        'live',
      );
      expect(
        remoteOf(item['id'] as int, 'romm', accountB)['base_hash'],
        'parked',
      );
    });

    test('are skipped, and logged, when they can\'t be read; the rest still '
        'copy', () async {
      await open();
      park(accountB, 'not json');
      park(accountB, '[1, 2]');
      park(accountB, {'provider': 'romm', 'file_size': 1}); // no file_path
      park(accountB, parkedState('')); // an empty path
      park(accountB, {...parkedState('/saves/x.srm'), 'file_size': 'big'});
      park(accountB, {...parkedState('/saves/y.srm'), 'provider': 'neosync'});
      park(accountB, parkedState('/saves/ok.srm'));

      final summary = copy('romm');

      expect(summary.rowsSkipped, 6);
      expect(items().map((i) => i['path']), ['/saves/ok.srm']);
    });

    test('lacking keys copy with what they have', () async {
      await open();
      park(accountB, {'file_path': '/saves/bare.srm'});

      copy('romm');

      final remote = remotes().single;
      expect(remote['scope'], accountB);
      expect(remote['synced_file_time'], 0);
      expect(remote['synced_file_size'], 0);
      expect(remote['synced_cloud_time'], 0);
      expect(remote['base_hash'], isNull);
      expect(remote['server_time'], isNull);
    });

    test('of another table are not copied', () async {
      await open();
      park(accountB, {
        'romname': 'a.sfc',
        'file_path': '/saves/a.srm',
      }, table: 'app_romm_rom_map');

      final summary = copy('romm');

      expect(summary.remotesCreated, 0);
      expect(summary.rowsSkipped, 0);
      expect(items(), isEmpty);
    });

    test('are not copied for NeoSync', () async {
      await open();
      park(accountB, parkedState('/saves/a.srm'));

      copy('neosync');

      expect(items(), isEmpty);
    });

    test('are copied though the live table is missing', () async {
      await open(stateTable: null);
      park(accountB, parkedState('/saves/a.srm'));

      final summary = copy('romm');

      expect(summary.remotesCreated, 1);
    });
  });

  group('two spellings of one path', () {
    test('an Android alias and its primary storage are one item', () async {
      await open();
      state('neosync', '/sdcard/RetroArch/saves/a.srm', hash: 'first');
      state(
        'neosync',
        '/storage/emulated/0/RetroArch/saves/a.srm',
        hash: 'last',
      );

      final summary = copy('neosync', platform: android);

      expect(summary.itemsCreated, 1);
      expect(summary.remotesCreated, 1);
      final item = items().single;
      expect(item['path'], '/storage/emulated/0/RetroArch/saves/a.srm');
      expect(item['path_key'], '/storage/emulated/0/retroarch/saves/a.srm');
      expect(remotes().single['base_hash'], 'last');
    });

    test('separators and .. are one item', () async {
      await open();
      state('neosync', '/home/deck/x/../saves/a.srm', hash: 'first');
      state('neosync', '/home/deck/saves//a.srm', hash: 'last');

      copy('neosync');

      expect(items().single['path'], '/home/deck/saves//a.srm');
      expect(items().single['path_key'], '/home/deck/saves/a.srm');
      expect(remotes().single['base_hash'], 'last');
    });

    test('differing in letter case are two items under one key when they '
        'can\'t be told to be one file', () async {
      await open();
      state('neosync', '/storage/emulated/0/Saves/A.srm', hash: 'upper');
      state('neosync', '/storage/emulated/0/saves/a.srm', hash: 'lower');

      final summary = copy('neosync', platform: android);

      expect(summary.itemsCreated, 2);
      expect(summary.ambiguousKeys, 1);
      expect(items().map((i) => i['path_key']).toSet(), {
        '/storage/emulated/0/saves/a.srm',
      });
      expect(
        remoteOf(
          itemIdOf('/storage/emulated/0/Saves/A.srm'),
          'neosync',
          '',
        )['base_hash'],
        'upper',
      );

      SqliteService.setTestingDatabase(DatabaseAdapter(db));
      final lookup = await SyncRecordRepository.findItem(
        '/storage/emulated/0/saves/a.srm',
        platform: android,
      );
      expect(lookup, isA<SyncItemAmbiguous>());
      expect((lookup as SyncItemAmbiguous).items, hasLength(2));
    });

    test(
      'differing in letter case are one item when they are one file',
      () async {
        await open();
        state('neosync', '/storage/emulated/0/Saves/A.srm', hash: 'first');
        state('neosync', '/storage/emulated/0/saves/a.srm', hash: 'last');
        final asked = <(String, String)>[];

        final summary = copy(
          'neosync',
          platform: android,
          sameFile: (a, b) {
            asked.add((a, b));
            return true;
          },
        );

        expect(asked, isNotEmpty);
        expect(summary.itemsCreated, 1);
        expect(summary.ambiguousKeys, 0);
        expect(items().single['path'], '/storage/emulated/0/saves/a.srm');
        expect(remotes().single['base_hash'], 'last');
      },
    );

    test('one file is joined through another: A is B, B is C', () async {
      await open();
      state('neosync', '/storage/emulated/0/s/AB.srm', hash: '1');
      state('neosync', '/storage/emulated/0/s/Ab.srm', hash: '2');
      state('neosync', '/storage/emulated/0/s/ab.srm', hash: '3');
      bool pair(String a, String b, String x, String y) =>
          (a.endsWith(x) && b.endsWith(y)) || (a.endsWith(y) && b.endsWith(x));

      copy(
        'neosync',
        platform: android,
        sameFile: (a, b) =>
            pair(a, b, '/AB.srm', '/Ab.srm') ||
            pair(a, b, '/Ab.srm', '/ab.srm'),
      );

      expect(items().single['path'], '/storage/emulated/0/s/ab.srm');
      expect(remotes().single['base_hash'], '3');
    });

    test('the file system is asked only within one key', () async {
      await open();
      state('neosync', '/storage/emulated/0/a.srm');
      state('neosync', '/storage/emulated/0/b.srm');
      var asked = 0;

      copy(
        'neosync',
        platform: android,
        sameFile: (a, b) {
          asked++;
          return true;
        },
      );

      expect(asked, 0);
      expect(items(), hasLength(2));
    });
  });

  group('the file system check by default', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('neo319_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('joins two spellings of one file', () async {
      await open();
      // Two names of one file, as a case-insensitive volume gives a file
      // under either letter case: a hard link (identicalSync does not follow
      // a symbolic one).
      final file = File('${dir.path}/Save.srm')..writeAsStringSync('x');
      final other = '${dir.path}/SAVE.srm';
      expect(Process.runSync('ln', [file.path, other]).exitCode, 0);
      state('neosync', file.path, hash: 'first');
      state('neosync', other, hash: 'last');

      final summary = SyncRecordCopy.copyProvider(
        db,
        'neosync',
        platform: macos,
      );

      expect(summary.itemsCreated, 1);
      expect(items().single['path'], other);
    });

    test('keeps them apart when one does not exist', () async {
      await open();
      final file = File('${dir.path}/Save.srm')..writeAsStringSync('x');
      state('neosync', file.path);
      state('neosync', '${dir.path}/SAVE.srm');

      final summary = SyncRecordCopy.copyProvider(
        db,
        'neosync',
        platform: macos,
      );

      expect(summary.itemsCreated, 2);
      expect(summary.ambiguousKeys, 1);
    });

    test('answers no on any error', () {
      expect(
        SyncRecordCopy.identicalFiles('${dir.path}/a', '${dir.path}/b'),
        isFalse,
      );
      expect(
        SyncRecordCopy.identicalFiles('content://x/y', 'content://x/y'),
        isFalse,
      );
      expect(SyncRecordCopy.identicalFiles('', ''), isFalse);
    });
  });

  group('the row written last', () {
    test('wins: the highest id, not the order of the paths', () async {
      await open();
      state('neosync', '/home/deck/saves//a.srm', hash: '1');
      state('neosync', '/home/deck/./saves/a.srm', hash: '2');
      state('neosync', '/home/deck/x/../saves/a.srm', hash: '3');

      copy('neosync');

      expect(items().single['path'], '/home/deck/x/../saves/a.srm');
      expect(remotes().single['base_hash'], '3');
    });

    test('a row written again replaces itself and wins', () async {
      await open();
      state('neosync', '/home/deck/saves/a.srm', hash: 'old');
      state('neosync', '/home/deck/saves//a.srm', hash: 'middle');
      state('neosync', '/home/deck/saves/a.srm', hash: 'new');

      copy('neosync');

      expect(items().single['path'], '/home/deck/saves/a.srm');
      expect(remotes().single['base_hash'], 'new');
    });

    test('among rows set aside: by their own id', () async {
      await open();
      // Set aside in another order than they were written.
      park(accountB, parkedState('/saves//a.srm', id: 20, hash: 'later'));
      park(accountB, parkedState('/saves/a.srm', id: 10, hash: 'earlier'));

      copy('romm');

      expect(items().single['path'], '/saves//a.srm');
      expect(remotes().single['base_hash'], 'later');
    });

    test('among rows set aside without their own id: by the order set '
        'aside', () async {
      await open();
      park(accountB, parkedState('/saves//a.srm', id: 20, hash: 'first'));
      park(accountB, parkedState('/saves/a.srm', hash: 'second'));

      copy('romm');

      expect(remotes().single['base_hash'], 'second');
    });

    test('rows set aside compete only within their account', () async {
      await open();
      linkScope(accountA);
      state('romm', '/saves/a.srm', hash: 'live');
      park(accountB, parkedState('/saves//a.srm', id: 99, hash: 'parked'));

      copy('romm');

      final item = items().single;
      expect(item['path'], '/saves/a.srm');
      expect(
        remoteOf(item['id'] as int, 'romm', accountA)['base_hash'],
        'live',
      );
      expect(
        remoteOf(item['id'] as int, 'romm', accountB)['base_hash'],
        'parked',
      );
    });
  });

  group('NeoSync, then RomM', () {
    test('one file is one item with two remotes', () async {
      await open();
      linkScope(accountA);
      state('neosync', '/saves/a.srm', hash: 'n');
      state('romm', '/saves/a.srm', hash: 'r');

      copy('neosync');
      final summary = copy('romm');

      expect(summary.itemsCreated, 0);
      expect(summary.remotesCreated, 1);
      final item = items().single;
      expect(remoteOf(item['id'] as int, 'neosync', '')['base_hash'], 'n');
      expect(remoteOf(item['id'] as int, 'romm', accountA)['base_hash'], 'r');
    });

    test(
      'RomM\'s spelling joins NeoSync\'s item, which keeps its path',
      () async {
        await open();
        state('neosync', '/storage/emulated/0/saves/a.srm');
        state('romm', '/sdcard/saves/a.srm');

        copy('neosync', platform: android);
        copy('romm', platform: android);

        expect(items().single['path'], '/storage/emulated/0/saves/a.srm');
        expect(remotes(), hasLength(2));
      },
    );

    test('a RomM spelling that is not surely NeoSync\'s file is its own '
        'item', () async {
      await open();
      state('neosync', '/storage/emulated/0/saves/a.srm');
      state('romm', '/storage/emulated/0/Saves/A.srm');

      copy('neosync', platform: android);
      final summary = copy('romm', platform: android);

      expect(summary.itemsCreated, 1);
      expect(summary.ambiguousKeys, 1);
      expect(items(), hasLength(2));
    });
  });

  group('running it again', () {
    test('changes nothing', () async {
      await open();
      linkScope(accountA);
      state('neosync', '/sdcard/saves/a.srm');
      state('neosync', '/storage/emulated/0/saves/a.srm');
      state('neosync', '/storage/emulated/0/Saves/B.srm');
      state('neosync', '/storage/emulated/0/saves/b.srm');
      state('romm', '/storage/emulated/0/saves/a.srm');
      park(accountB, parkedState('/storage/emulated/0/saves/c.srm', id: 3));
      copy('neosync', platform: android);
      copy('romm', platform: android);
      final itemsBefore = items();
      final remotesBefore = remotes();

      final again = copy('neosync', platform: android);
      final rommAgain = copy('romm', platform: android);

      expect(items(), itemsBefore);
      expect(remotes(), remotesBefore);
      expect(again.itemsCreated + rommAgain.itemsCreated, 0);
      expect(again.remotesCreated + rommAgain.remotesCreated, 0);
      expect(again.remotesKept, 3);
      expect(rommAgain.remotesKept, 2);
    });

    test('keeps a remote already there as it is', () async {
      await open();
      state('neosync', '/saves/a.srm', hash: 'old record');
      db.execute(
        "INSERT INTO app_sync_items (path, path_key) VALUES ('/saves/a.srm', '/saves/a.srm')",
      );
      db.execute(
        "INSERT INTO app_sync_remotes (item_id, provider, scope, base_hash, "
        "server_id, synced_file_time) VALUES (1, 'neosync', '', 'new record', "
        "'srv', 5)",
      );
      final before = remotes();

      final summary = copy('neosync');

      expect(summary.remotesKept, 1);
      expect(summary.remotesCreated, 0);
      expect(remotes(), before);
    });
  });

  group('the old tables', () {
    test('are never written', () async {
      await open();
      linkScope(accountA);
      state('neosync', '/sdcard/saves/a.srm', revision: 2, seenHash: 's');
      state('neosync', '/storage/emulated/0/saves/a.srm');
      state('romm', '/storage/emulated/0/saves/a.srm', cloud: 0);
      park(accountB, parkedState('/storage/emulated/0/saves/c.srm', id: 3));
      park(accountB, 'not json');
      final before = oldTables();

      copy('neosync', platform: android);
      copy('romm', platform: android);

      expect(oldTables(), before);
    });

    test('may all be missing', () async {
      await open(stateTable: null, rommScopeTables: false);

      for (final provider in ['neosync', 'romm']) {
        final summary = copy(provider);

        expect(summary.itemsCreated, 0, reason: provider);
        expect(summary.remotesCreated, 0, reason: provider);
      }
    });
  });

  test('copies a table from before v111, every row NeoSync\'s', () async {
    // v58's table: no provider column.
    await open(
      stateTable: '''
        CREATE TABLE app_neo_sync_state (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          file_path TEXT NOT NULL UNIQUE,
          local_modified_at INTEGER NOT NULL,
          cloud_updated_at INTEGER NOT NULL,
          file_size INTEGER NOT NULL,
          file_hash TEXT
        )
      ''',
    );
    db.execute(
      'INSERT INTO app_neo_sync_state (file_path, local_modified_at, '
      "cloud_updated_at, file_size, file_hash) VALUES ('/saves/a.srm', 1, 2, "
      "3, 'h')",
    );

    expect(copy('romm').remotesCreated, 0);
    expect(copy('neosync').remotesCreated, 1);
    final remote = remoteOf(itemIdOf('/saves/a.srm'), 'neosync', '');
    expect(remote['base_hash'], 'h');
    expect(remote['synced_file_time'], 1);
  });

  group('inside a caller\'s transaction', () {
    test('copies, and the caller commits it', () async {
      await open();
      state('neosync', '/saves/a.srm');
      db.execute('BEGIN');

      copy('neosync');
      db.execute('COMMIT');

      expect(remotes(), hasLength(1));
    });

    test('a copy that fails undoes only itself; the caller can still '
        'commit', () async {
      await open();
      // The first key is copied (an item and a remote written) before the
      // second asks the file system, which fails.
      state('neosync', '/saves/first.srm');
      state('neosync', '/saves/a.srm');
      state('neosync', '/saves/A.srm');
      db.execute('BEGIN');
      db.execute(
        "INSERT INTO app_romm_link_scope (id, scope) VALUES (1, '$accountA')",
      );
      var written = 0;

      expect(
        () => copy(
          'neosync',
          platform: macos,
          sameFile: (a, b) {
            written = db.select('SELECT id FROM app_sync_items').length;
            throw StateError('disk gone');
          },
        ),
        throwsA(isA<SyncRecordException>()),
      );
      expect(written, 1, reason: 'the copy had written before it failed');
      expect(db.autocommit, isFalse, reason: 'the caller\'s is still open');
      db.execute('COMMIT');

      expect(items(), isEmpty);
      expect(remotes(), isEmpty);
      expect(
        db.select('SELECT scope FROM app_romm_link_scope').single['scope'],
        accountA,
      );
    });
  });

  test('with no transaction open, it takes the write lock at once', () async {
    final dir = Directory.systemTemp.createTempSync('sync_record_lock');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = '${dir.path}/data.sqlite';
    db = sqlite3.open(file);
    db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    await SqliteMigrations.migrateToVersion(db, 203);
    // Two spellings under one key, so the copy asks the file system, which
    // is when another connection tries to write.
    state('neosync', '/saves/a.srm');
    state('neosync', '/saves/A.srm');
    final other = sqlite3.open(file);
    addTearDown(other.close);
    var lockedOut = false;

    SyncRecordCopy.copyProvider(
      db,
      'neosync',
      platform: macos,
      sameFile: (a, b) {
        try {
          other.execute('BEGIN IMMEDIATE');
          other.execute('ROLLBACK');
        } on SqliteException {
          lockedOut = true;
        }
        return false;
      },
    );

    expect(
      lockedOut,
      isTrue,
      reason:
          'a deferred transaction would only '
          'take the lock at its first write',
    );
    expect(db.autocommit, isTrue, reason: 'committed');
    expect(items(), hasLength(2));
  });

  test('a write lock it can\'t get is reported as the copy\'s failure, '
      'with nothing started', () async {
    final dir = Directory.systemTemp.createTempSync('sync_record_busy');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = '${dir.path}/data.sqlite';
    db = sqlite3.open(file);
    db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    await SqliteMigrations.migrateToVersion(db, 203);
    state('neosync', '/saves/a.srm');
    // Another connection (a second engine) holds the write lock.
    final other = sqlite3.open(file);
    addTearDown(other.close);
    other.execute('BEGIN IMMEDIATE');
    addTearDown(() => other.execute('ROLLBACK'));

    expect(() => copy('neosync'), throwsA(isA<SyncRecordException>()));
    expect(db.autocommit, isTrue, reason: 'nothing left open');
    expect(items(), isEmpty);
  });

  test('a failure is logged without the statement\'s values', () async {
    await open(migrate: false);
    state('neosync', '/saves/secret-name.srm');
    // Every insert of an item fails, with the path among its values.
    db.execute(
      'CREATE TABLE app_sync_items (id INTEGER PRIMARY KEY, path TEXT, '
      'path_key TEXT, CHECK (path IS NULL))',
    );
    final logger = LoggerService.instance..startCapture();

    Object? thrown;
    try {
      copy('neosync');
    } catch (e) {
      thrown = e;
    }

    final logged = logger.takeCapture().join('\n');
    expect(logged, contains('copying neosync rows failed'));
    expect(logged, isNot(contains('secret-name')));
    // What a migration step would log of it.
    expect(thrown, isA<SyncRecordException>());
    expect('$thrown', contains('CHECK constraint failed'));
    expect('$thrown', isNot(contains('secret-name')));
  });

  test('a failure SQLite already rolled back is reported, with nothing '
      'undone twice', () async {
    await open();
    state('neosync', '/saves/a.srm');
    state('neosync', '/saves/A.srm');
    final logger = LoggerService.instance..startCapture();
    Object? thrown;

    try {
      copy(
        'neosync',
        platform: macos,
        sameFile: (a, b) {
          // As SQLite does itself on a full disk or an I/O error.
          db.execute('ROLLBACK');
          throw StateError('disk gone');
        },
      );
    } catch (e) {
      thrown = e;
    }

    final logged = logger.takeCapture().join('\n');
    expect('$thrown', contains('disk gone'));
    expect(logged, isNot(contains('undoing the copy failed')));
    expect(db.autocommit, isTrue);
    expect(items(), isEmpty);
  });

  test('creates the new tables when v203 was missed', () async {
    await open(migrate: false);
    state('neosync', '/saves/a.srm');

    final summary = copy('neosync');

    expect(summary.remotesCreated, 1);
  });

  test('a failure leaves the new tables as they were', () async {
    await open();
    state('neosync', '/storage/emulated/0/saves/a.srm');
    copy('neosync', platform: android);
    state('romm', '/storage/emulated/0/saves/a.srm');
    state('romm', '/storage/emulated/0/x/b.srm');
    state('romm', '/storage/emulated/0/x/B.srm');
    final itemsBefore = items();
    final remotesBefore = remotes();

    expect(
      () => copy(
        'romm',
        platform: android,
        sameFile: (a, b) => throw StateError('disk gone'),
      ),
      throwsA(isA<SyncRecordException>()),
    );

    expect(items(), itemsBefore);
    expect(remotes(), remotesBefore);
  });
}
