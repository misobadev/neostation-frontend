import 'dart:convert';

import 'package:sqlite3/sqlite3.dart' show SqliteException;

import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/repositories/romm_link_scope_repository.dart'
    show RommScopeChange;

import 'package:neostation/services/logger_service.dart';

/// `RommLinkScopeRepository` exactly as it was before RomM moved to the
/// save-sync record (NEO-321, upstream `75defd36`), frozen for the account
/// parity test: RomM's rows of `app_neo_sync_state` are set aside with the
/// links. Only the class name, the imports (it uses the current
/// [RommScopeChange]) and this comment differ. Not to be changed: it is what
/// the new account handling is compared with.
///
/// Keeps RomM's game links, queued play sessions, playtime ledger and save
/// baselines with the account they were made with (NEO-311).
///
/// RomM game ids belong to one server, and every one of those rows holds one
/// (or, for a save baseline, describes a save on one server). On another
/// server, or the same server rebuilt, the same id is usually another game,
/// so saves and playtime would go to the wrong game. When another account
/// signs in, its predecessor's rows are set aside under that account's scope,
/// and any rows set aside for the new account come back. Nothing is deleted,
/// so switching back restores everything, links the user picked by hand
/// included. The tables' readers never see another account's rows.
class LegacyRommLinkScopeRepository {
  static final _log = LoggerService.instance;

  /// The rows that belong to one account: each table, and which of its rows
  /// (null: all of them).
  static const Map<String, String?> scopedRows = {
    'app_romm_rom_map': null,
    'app_romm_play_sessions': null,
    'app_romm_playtime_state': null,
    // What RomM's save sync last saw of each save; NeoSync's rows stay.
    'app_neo_sync_state': "provider = 'romm'",
  };

  /// Tables whose own row key is not kept: a row coming back takes a new one,
  /// so it can't collide with a row written while it was set aside.
  static const Set<String> _rekeyed = {
    'app_romm_play_sessions',
    'app_neo_sync_state',
  };

  /// The account the current rows belong to, or null when none is recorded.
  static Future<String?> currentScope() async {
    final db = await SqliteService.getDatabase();
    final rows = await db.query(
      'app_romm_link_scope',
      columns: ['scope'],
      where: 'id = 1',
    );
    return rows.isEmpty ? null : rows.first['scope'] as String?;
  }

  /// Makes [scope] the account the rows belong to, setting another account's
  /// rows aside first. One transaction: a failure leaves everything as it was.
  ///
  /// Other writers share the connection and are not held off by the
  /// transaction, so each table's rows are read and deleted with nothing in
  /// between (the adapter runs a statement when it is called, so two calls
  /// with no `await` between them can't be split): a row written meanwhile
  /// lands either before the read, and is set aside with the rest, or after
  /// the delete, and stays with the account signing in.
  static Future<({RommScopeChange change, int parked, int restored})> adopt(
    String scope,
  ) async {
    final db = await SqliteService.getDatabase();
    final result = await db.transaction((txn) async {
      final recorded = await txn.query(
        'app_romm_link_scope',
        columns: ['scope'],
        where: 'id = 1',
      );
      final current = recorded.isEmpty
          ? null
          : recorded.first['scope'] as String?;
      if (current == scope) {
        return (change: RommScopeChange.unchanged, parked: 0, restored: 0);
      }
      Future<void> record() => txn.insert('app_romm_link_scope', {
        'id': 1,
        'scope': scope,
        'updated_at': DateTime.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      if (current == null) {
        await record();
        return (change: RommScopeChange.adopted, parked: 0, restored: 0);
      }
      if (RommAccount.sameAccount(current, scope)) {
        // The same account, its time in another form: the rows are its own.
        await record();
        return (change: RommScopeChange.unchanged, parked: 0, restored: 0);
      }
      final columns = await _columnsByTable(txn);
      final parked = await _park(txn, current, columns);
      final restored = await _restore(txn, scope, columns);
      await record();
      return (
        change: RommScopeChange.switched,
        parked: parked,
        restored: restored,
      );
    });
    if (result.change == RommScopeChange.switched) {
      _log.i(
        'RomM: another account signed in; set ${result.parked} row(s) aside '
        'and brought ${result.restored} back',
      );
    }
    return result;
  }

  /// The columns each table in [scopedRows] has now; a table that doesn't
  /// exist is left out.
  static Future<Map<String, Set<String>>> _columnsByTable(
    DatabaseExecutorAdapter txn,
  ) async {
    final columns = <String, Set<String>>{};
    for (final table in scopedRows.keys) {
      final info = await txn.rawQuery('PRAGMA table_info($table)');
      if (info.isEmpty) continue;
      columns[table] = {for (final row in info) row['name'] as String};
    }
    return columns;
  }

  /// Moves the account [scope]'s rows to `app_romm_parked_rows`.
  static Future<int> _park(
    DatabaseExecutorAdapter txn,
    String scope,
    Map<String, Set<String>> columns,
  ) async {
    var parked = 0;
    final inserts = <Future<int>>[];
    for (final MapEntry(key: table, value: where) in scopedRows.entries) {
      if (!columns.containsKey(table)) continue;
      // Read and deleted back to back: see [adopt].
      final reading = txn.query(table, where: where);
      final deleting = txn.delete(table, where: where);
      final rows = await reading;
      await deleting;
      for (final row in rows) {
        inserts.add(
          txn.insert('app_romm_parked_rows', {
            'scope': scope,
            'source_table': table,
            'row_json': jsonEncode(row),
          }),
        );
      }
      parked += rows.length;
    }
    await Future.wait(inserts);
    return parked;
  }

  /// Brings back the rows set aside for [scope] (under any form of its time,
  /// see [RommAccount.sameAccount]), and returns how many went back.
  ///
  /// Row by row: one that can't be read, or that its table can't take any
  /// more, stays set aside (and is logged) rather than failing the switch,
  /// which would keep the account from syncing at all. A row whose game was
  /// linked again while it was set aside gives way to the newer row.
  static Future<int> _restore(
    DatabaseExecutorAdapter txn,
    String scope,
    Map<String, Set<String>> columns,
  ) async {
    final scopes = [
      for (final row in await txn.rawQuery(
        'SELECT DISTINCT scope FROM app_romm_parked_rows',
      ))
        if (row['scope'] case final String parked
            when RommAccount.sameAccount(parked, scope))
          parked,
    ];
    if (scopes.isEmpty) return 0;
    final where = 'scope IN (${List.filled(scopes.length, '?').join(', ')})';
    // Read and deleted back to back, like the rows set aside.
    final reading = txn.query(
      'app_romm_parked_rows',
      where: where,
      whereArgs: scopes,
      orderBy: 'id',
    );
    final deleting = txn.delete(
      'app_romm_parked_rows',
      where: where,
      whereArgs: scopes,
    );
    final waiting = await reading;
    await deleting;

    var restored = 0;
    final kept = <Map<String, Object?>>[];
    final inserts = <Future<void>>[];
    for (final parkedRow in waiting) {
      final table = parkedRow['source_table'] as String?;
      final values = _restorable(parkedRow, columns[table]);
      if (table == null || values == null) {
        _log.w(
          'RomM: a row set aside for $table could not be brought back; '
          'it stays set aside',
        );
        kept.add(parkedRow);
        continue;
      }
      inserts.add(
        txn
            .insert(table, values)
            .then<void>(
              (_) => restored++,
              onError: (Object e) {
                if (e is SqliteException &&
                    (e.extendedResultCode == _constraintUnique ||
                        e.extendedResultCode == _constraintPrimaryKey)) {
                  // Written again while this one was set aside: the newer
                  // row stays.
                  return;
                }
                _log.w(
                  'RomM: a row set aside for $table could not be brought '
                  'back ($e); it stays set aside',
                );
                kept.add(parkedRow);
              },
            ),
      );
    }
    await Future.wait(inserts);
    await Future.wait([
      for (final row in kept)
        txn.insert('app_romm_parked_rows', {
          'scope': row['scope'],
          'source_table': row['source_table'],
          'row_json': row['row_json'],
          'parked_at': row['parked_at'],
        }),
    ]);
    return restored;
  }

  /// SQLite's extended result codes for a UNIQUE and a PRIMARY KEY conflict.
  static const int _constraintUnique = 2067;
  static const int _constraintPrimaryKey = 1555;

  /// The values to insert for [parkedRow], given the [columns] its table has
  /// now, or null when it can't go back (unreadable, its table gone, or
  /// nothing of it left that the table holds).
  static Map<String, Object?>? _restorable(
    Map<String, Object?> parkedRow,
    Set<String>? columns,
  ) {
    if (columns == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(parkedRow['row_json'] as String? ?? '');
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final table = parkedRow['source_table'];
    final values = <String, Object?>{
      for (final MapEntry(:key, :value) in decoded.entries)
        if (columns.contains(key) && !(key == 'id' && _rekeyed.contains(table)))
          key: value,
    };
    return values.isEmpty ? null : values;
  }
}
