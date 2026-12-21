import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/repositories/romm_link_scope_repository.dart';

import 'database_test_helper.dart';

// NEO-311: RomM game ids belong to one server. The links, the queued play
// sessions and the playtime ledger all hold such ids, so they belong to the
// account they were made with. Signing in as another account (another server,
// or the same server rebuilt) sets them aside, and brings back whatever was
// set aside for the account now signed in. Nothing is deleted.
void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;

  setUp(() async {
    db = await helper.setUp();
    for (final sql in [
      SqliteMigrations.createAppRommRomMapTableSql,
      SqliteMigrations.createAppRommPlaySessionsTableSql,
      SqliteMigrations.createAppRommPlaytimeStateTableSql,
      SqliteMigrations.createAppRommLinkScopeTableSql,
      SqliteMigrations.createAppRommParkedRowsTableSql,
    ]) {
      await db.execute(sql);
    }
  });

  tearDown(() async => helper.tearDown());

  Future<void> link(String romname, int id, {String source = 'download'}) =>
      db.execute(
        'INSERT INTO app_romm_rom_map '
        '(romname, system_folder, romm_rom_id, romm_fs_name, link_source) '
        'VALUES (?, ?, ?, ?, ?)',
        [romname, 'snes', id, romname, source],
      );

  Future<void> queueSession(int id, String start) => db.execute(
    'INSERT INTO app_romm_play_sessions '
    '(romm_rom_id, rom_path, start_time, end_time, duration_ms) '
    'VALUES (?, ?, ?, ?, ?)',
    [id, '/roms/x.sfc', start, start, 60000],
  );

  Future<void> ledger(int id, int pushed) => db.execute(
    'INSERT INTO app_romm_playtime_state (romm_rom_id, pushed_ms) '
    'VALUES (?, ?)',
    [id, pushed],
  );

  Future<List<String>> links() async => [
    for (final row in await db.query('app_romm_rom_map', orderBy: 'romname'))
      '${row['romname']}=${row['romm_rom_id']}/${row['link_source']}',
  ];

  Future<int> count(String table) async => (await db.query(table)).length;

  const a = 'romm-account:1@1700000000';
  const b = 'romm-account:1@1800000000';

  test('the first account keeps the links already there', () async {
    await link('Chrono Trigger.sfc', 7);

    final result = await RommLinkScopeRepository.adopt(a);

    expect(result.change, RommScopeChange.adopted);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    expect(await RommLinkScopeRepository.currentScope(), a);
  });

  test('the same account again changes nothing', () async {
    await RommLinkScopeRepository.adopt(a);
    await link('Chrono Trigger.sfc', 7);

    final result = await RommLinkScopeRepository.adopt(a);

    expect(result.change, RommScopeChange.unchanged);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
  });

  test('another account sets the links, sessions and ledger aside', () async {
    await RommLinkScopeRepository.adopt(a);
    await link('Chrono Trigger.sfc', 7);
    await link('Zelda.sfc', 9, source: 'manual');
    await queueSession(7, '2026-11-30T10:00:00');
    await ledger(7, 120000);

    final result = await RommLinkScopeRepository.adopt(b);

    expect(result.change, RommScopeChange.switched);
    expect(result.parked, 4);
    expect(await links(), isEmpty);
    expect(await count('app_romm_play_sessions'), 0);
    expect(await count('app_romm_playtime_state'), 0);
    expect(await RommLinkScopeRepository.currentScope(), b);
  });

  test(
    'switching back brings everything back, hand-picked links included',
    () async {
      await RommLinkScopeRepository.adopt(a);
      await link('Chrono Trigger.sfc', 7);
      await link('Zelda.sfc', 9, source: 'manual');
      await queueSession(7, '2026-11-30T10:00:00');
      await ledger(7, 120000);
      await RommLinkScopeRepository.adopt(b);
      await link('Chrono Trigger.sfc', 2);

      final result = await RommLinkScopeRepository.adopt(a);

      expect(result.change, RommScopeChange.switched);
      expect(result.parked, 1, reason: "the other account's own link");
      expect(result.restored, 4);
      expect(await links(), [
        'Chrono Trigger.sfc=7/download',
        'Zelda.sfc=9/manual',
      ]);
      final session = (await db.query('app_romm_play_sessions')).single;
      expect(session['romm_rom_id'], 7);
      expect(session['start_time'], '2026-11-30T10:00:00');
      final row = (await db.query('app_romm_playtime_state')).single;
      expect(row['pushed_ms'], 120000);

      // And the other account's link waits for it in turn.
      await RommLinkScopeRepository.adopt(b);
      expect(await links(), ['Chrono Trigger.sfc=2/download']);
    },
  );

  test('switching back and forth keeps one copy of each row', () async {
    await RommLinkScopeRepository.adopt(a);
    await link('Chrono Trigger.sfc', 7);
    for (var i = 0; i < 3; i++) {
      await RommLinkScopeRepository.adopt(b);
      await RommLinkScopeRepository.adopt(a);
    }

    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    expect(await db.query('app_romm_parked_rows'), isEmpty);
  });

  test('nothing is set aside twice', () async {
    await RommLinkScopeRepository.adopt(a);
    await link('Chrono Trigger.sfc', 7);
    await RommLinkScopeRepository.adopt(b);
    await RommLinkScopeRepository.adopt(b);

    final parked = await db.query('app_romm_parked_rows');
    expect(parked, hasLength(1));
  });

  Future<void> baseline(String provider, String path) => db.execute(
    'INSERT INTO app_neo_sync_state '
    '(provider, file_path, local_modified_at, cloud_updated_at, file_size) '
    'VALUES (?, ?, 1, 1, 1)',
    [provider, path],
  );

  Future<List<String>> baselines() async => [
    for (final row in await db.query(
      'app_neo_sync_state',
      orderBy: 'provider, file_path',
    ))
      '${row['provider']}:${row['file_path']}',
  ];

  Future<void> park(String scope, String table, String json) => db.execute(
    'INSERT INTO app_romm_parked_rows (scope, source_table, row_json) '
    'VALUES (?, ?, ?)',
    [scope, table, json],
  );

  // NEO-321: RomM's sync records are kept per account in the save-sync
  // record (test/romm_sync_record_test.dart), so rows of the old table are
  // no longer set aside, and those set aside before stay set aside.
  test('rows of the old sync table are not set aside, either '
      "provider's", () async {
    await RommLinkScopeRepository.adopt(a);
    await baseline('romm', '/saves/Chrono Trigger.srm');
    await baseline('neosync', '/saves/Chrono Trigger.srm');

    final result = await RommLinkScopeRepository.adopt(b);

    expect(result.parked, 0);
    expect(await baselines(), [
      'neosync:/saves/Chrono Trigger.srm',
      'romm:/saves/Chrono Trigger.srm',
    ]);
    expect(await db.query('app_romm_parked_rows'), isEmpty);
  });

  test('sync rows set aside before are left set aside, unread, when their '
      'account returns', () async {
    await RommLinkScopeRepository.adopt(b);
    await link('Zelda.sfc', 9);
    await RommLinkScopeRepository.adopt('romm-account:5@1700000000');
    final syncRow = jsonEncode({
      'id': 3,
      'provider': 'romm',
      'file_path': '/saves/Chrono Trigger.srm',
      'local_modified_at': 1,
      'cloud_updated_at': 1,
      'file_size': 1,
    });
    await park(a, 'app_neo_sync_state', syncRow);
    await park(
      a,
      'app_romm_rom_map',
      jsonEncode({
        'romname': 'Chrono Trigger.sfc',
        'system_folder': 'snes',
        'romm_rom_id': 7,
        'link_source': 'download',
      }),
    );
    final logged = <String>[];

    final result = await runZoned(
      () => RommLinkScopeRepository.adopt(a),
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) {
          logged.add(line);
          parent.print(zone, line);
        },
      ),
    );

    expect(result.restored, 1, reason: 'the link only');
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    expect(await baselines(), isEmpty);
    final left = [
      for (final row in await db.query('app_romm_parked_rows', orderBy: 'id'))
        '${row['scope']}|${row['source_table']}',
    ];
    expect(left, contains('$a|app_neo_sync_state'));
    expect(
      (await db.query(
        'app_romm_parked_rows',
        where: 'source_table = ?',
        whereArgs: ['app_neo_sync_state'],
      )).single['row_json'],
      syncRow,
    );
    expect(
      logged.where((line) => line.contains('could not be brought back')),
      isEmpty,
      reason: 'left quietly',
    );
  });

  test('a link written while the rows are set aside is neither lost nor set '
      'aside twice', () async {
    await RommLinkScopeRepository.adopt(a);
    await link('Chrono Trigger.sfc', 7);

    // Another task writing at every turn while the rows move: each write
    // lands before the rows are read (set aside with them) or after (kept).
    var done = false;
    var written = 0;
    final switching = RommLinkScopeRepository.adopt(b)
        .whenComplete(() => done = true);
    while (!done) {
      await link('Game $written.sfc', 100 + written);
      written++;
    }
    await switching;

    final kept = [
      for (final row in await db.query('app_romm_rom_map'))
        row['romname'] as String,
    ];
    final parkedRows = await db.query('app_romm_parked_rows');
    final setAside = [
      for (final row in parkedRows)
        (jsonDecode(row['row_json'] as String) as Map)['romname'] as String,
    ];
    expect(written, greaterThan(0));
    expect(
      [...kept, ...setAside]..sort(),
      (['Chrono Trigger.sfc', for (var i = 0; i < written; i++) 'Game $i.sfc'])
        ..sort(),
    );
    expect(setAside, contains('Chrono Trigger.sfc'));
    expect(parkedRows.map((row) => row['scope']).toSet(), {a});
  });

  test('the same account with its creation time in another form keeps its '
      'links', () async {
    await RommLinkScopeRepository.adopt(a);
    await link('Chrono Trigger.sfc', 7);
    // Five hours later: the same instant read once as local time.
    const sameInUtc = 'romm-account:1@1700018000';

    final result = await RommLinkScopeRepository.adopt(sameInUtc);

    expect(result.change, RommScopeChange.unchanged);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    expect(await RommLinkScopeRepository.currentScope(), sameInUtc);
    expect(await db.query('app_romm_parked_rows'), isEmpty);

    final noTime = await RommLinkScopeRepository.adopt('romm-account:1');
    expect(noTime.change, RommScopeChange.unchanged);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
  });

  test('rows set aside under another form of the account\'s time come '
      'back', () async {
    await RommLinkScopeRepository.adopt(a);
    await link('Chrono Trigger.sfc', 7);
    await RommLinkScopeRepository.adopt('romm-account:2@1800000000');

    final result = await RommLinkScopeRepository.adopt(
      'romm-account:1@1700018000',
    );

    expect(result.change, RommScopeChange.switched);
    expect(result.restored, 1);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
  });

  test('a row that cannot be read stays set aside, and the rest come '
      'back', () async {
    await RommLinkScopeRepository.adopt(b);
    await park(a, 'app_romm_rom_map', '{not json');
    await park(
      a,
      'app_romm_rom_map',
      jsonEncode({
        'romname': 'Chrono Trigger.sfc',
        'system_folder': 'snes',
        'romm_rom_id': 7,
        'link_source': 'download',
      }),
    );

    final result = await RommLinkScopeRepository.adopt(a);

    expect(result.change, RommScopeChange.switched);
    expect(result.restored, 1);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    final left = (await db.query('app_romm_parked_rows')).single;
    expect(left['scope'], a);
    expect(left['row_json'], '{not json');
  });

  test('a column the table no longer has is left out, and a row for a table '
      'that is gone stays set aside', () async {
    await RommLinkScopeRepository.adopt(b);
    await park(
      a,
      'app_romm_rom_map',
      jsonEncode({
        'romname': 'Chrono Trigger.sfc',
        'system_folder': 'snes',
        'romm_rom_id': 7,
        'link_source': 'download',
        'dropped_column': 'x',
      }),
    );
    await park(a, 'app_romm_gone', jsonEncode({'romm_rom_id': 7}));
    await db.execute('DROP TABLE app_romm_playtime_state');

    final result = await RommLinkScopeRepository.adopt(a);

    expect(result.restored, 1);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    expect(
      (await db.query('app_romm_parked_rows')).single['source_table'],
      'app_romm_gone',
    );
  });

  test('only the rows put back are counted', () async {
    await RommLinkScopeRepository.adopt(b);
    for (final id in [7, 8]) {
      await park(
        a,
        'app_romm_rom_map',
        jsonEncode({
          'romname': 'Chrono Trigger.sfc',
          'system_folder': 'snes',
          'romm_rom_id': id,
          'link_source': 'download',
        }),
      );
    }

    final result = await RommLinkScopeRepository.adopt(a);

    expect(result.restored, 1, reason: 'one link per game');
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    expect(
      await db.query('app_romm_parked_rows'),
      isEmpty,
      reason: 'the row that gave way is not kept',
    );
  });

  test('a row its table refuses for another reason stays set aside', () async {
    await RommLinkScopeRepository.adopt(b);
    // No game id: the table requires one.
    await park(
      a,
      'app_romm_rom_map',
      jsonEncode({'romname': 'Zelda.sfc', 'system_folder': 'snes'}),
    );
    await park(
      a,
      'app_romm_rom_map',
      jsonEncode({
        'romname': 'Chrono Trigger.sfc',
        'system_folder': 'snes',
        'romm_rom_id': 7,
        'link_source': 'download',
      }),
    );

    final result = await RommLinkScopeRepository.adopt(a);

    expect(result.restored, 1);
    expect(await links(), ['Chrono Trigger.sfc=7/download']);
    final left = (await db.query('app_romm_parked_rows')).single;
    expect(left['scope'], a);
    expect(
      (jsonDecode(left['row_json'] as String) as Map)['romname'],
      'Zelda.sfc',
    );
  });
}
