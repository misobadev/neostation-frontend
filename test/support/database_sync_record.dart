import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// The sync record's tables in a database of their own, made the app's
/// database until the test ends.
class SyncRecordDatabase extends DatabaseAdapter {
  /// In memory, or [raw], which is given the tables.
  factory SyncRecordDatabase([Database? raw]) {
    final db = raw ?? sqlite3.openInMemory();
    db.execute('PRAGMA foreign_keys = ON');
    for (final sql in [
      SqliteMigrations.createAppSyncItemsTableSql,
      SqliteMigrations.createAppSyncItemsPathKeyIndexSql,
      SqliteMigrations.createAppSyncRemotesCurrentTableSql,
    ]) {
      db.execute(sql);
    }
    final adapter = SyncRecordDatabase._(db)..use();
    addTearDown(() {
      db.close();
      SqliteService.setTestingDatabase(DatabaseAdapter(sqlite3.openInMemory()));
    });
    return adapter;
  }

  SyncRecordDatabase._(super.db);

  /// Whether each transaction begun was immediate, in order. A nested call
  /// begins none.
  final List<bool> transactions = [];

  /// Each read made outside a transaction, with its arguments, in order.
  final List<(String, List<Object?>?)> queries = [];

  /// Called once, as the next transaction's action starts.
  void Function()? onTransaction;

  bool _failNext = false;

  /// Makes this the app's database.
  void use() => SqliteService.setTestingDatabase(this);

  /// Makes the next read, or the next transaction as it would commit, fail.
  void failNext() => _failNext = true;

  void _failIfAsked() {
    if (!_failNext) return;
    _failNext = false;
    throw SqliteException(extendedResultCode: 10, message: 'disk I/O error');
  }

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    // Inside a transaction, its commit is what fails.
    if (rawDb.autocommit) {
      queries.add((sql, arguments));
      _failIfAsked();
    }
    return super.rawQuery(sql, arguments);
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function(TransactionAdapter) action, {
    bool immediate = false,
  }) {
    if (rawDb.autocommit) transactions.add(immediate);
    return super.transaction((txn) async {
      final hook = onTransaction;
      onTransaction = null;
      hook?.call();
      final result = await action(txn);
      _failIfAsked();
      return result;
    }, immediate: immediate);
  }

  /// Adds an item for [path], keyed for Linux, spelt another way where an
  /// item has that path already (it can be stored only once).
  Future<SyncItem> addItemBeside(String path) async {
    var spelling = path;
    while (rawDb.select('SELECT 1 FROM app_sync_items WHERE path = ?', [
      spelling,
    ]).isNotEmpty) {
      spelling = '${p.posix.dirname(spelling)}/./${p.posix.basename(path)}';
    }
    final key = savePathKey(spelling, platform: SavePathPlatform.linux);
    final id = await insert('app_sync_items', {
      'path': spelling,
      'path_key': key,
    });
    return SyncItem(id: id, path: spelling, pathKey: key);
  }

  /// Adds [remote] with its scope as given, and returns its id.
  Future<int> addRawRemote(SyncRemote remote) => insert('app_sync_remotes', {
    'item_id': remote.itemId,
    'provider': remote.provider,
    'scope': remote.scope,
    'server_id': remote.serverId,
    'base_revision': remote.baseRevision,
    'base_hash': remote.baseHash,
    'server_time': remote.serverTime,
    'state': remote.state,
    'seen_hash': remote.seenHash,
    'seen_local_token': remote.seenLocalToken,
    'seen_server_id': remote.seenServerId,
    'seen_server_time': remote.seenServerTime,
    'seen_server_size': remote.seenServerSize,
    'synced_file_time': remote.syncedFileTime,
    'synced_file_size': remote.syncedFileSize,
    'synced_cloud_time': remote.syncedCloudTime,
  });

  /// Every remote of item [itemId], whoever's, in the order added.
  List<SyncRemote> allRemotes(int itemId) => [
    for (final row in rawDb.select(
      'SELECT * FROM app_sync_remotes WHERE item_id = ? ORDER BY id',
      [itemId],
    ))
      SyncRemote.fromRow(row),
  ];

  /// Every row of both tables, to compare before and after.
  List<Map<String, Object?>> rows() => [
    for (final table in ['app_sync_items', 'app_sync_remotes'])
      for (final row in rawDb.select('SELECT * FROM $table ORDER BY id'))
        {'table': table, ...row},
  ];
}
