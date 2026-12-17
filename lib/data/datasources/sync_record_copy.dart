import 'dart:convert';
import 'dart:io';

import 'package:neostation/models/sync_record.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sqlite_migrations.dart';

/// What [SyncRecordCopy.copyProvider] did.
class SyncRecordCopySummary {
  /// Items it created (a row that joined an existing item creates none).
  final int itemsCreated;

  /// Remotes it created.
  final int remotesCreated;

  /// Remotes already there for the item, provider and account, kept as they
  /// were.
  final int remotesKept;

  /// Rows that could not be read (no path, a value of the wrong type, JSON
  /// that does not parse) and were left out.
  final int rowsSkipped;

  /// Keys among those copied that two or more items now share: files whose
  /// spellings could not be told to be one file. The engine leaves them
  /// alone.
  final int ambiguousKeys;

  const SyncRecordCopySummary({
    required this.itemsCreated,
    required this.remotesCreated,
    required this.remotesKept,
    required this.rowsSkipped,
    required this.ambiguousKeys,
  });

  @override
  String toString() =>
      '$itemsCreated item(s) and $remotesCreated remote(s) created, '
      '$remotesKept remote(s) kept, $rowsSkipped row(s) skipped, '
      '$ambiguousKeys ambiguous key(s)';
}

/// Copies one provider's rows of `app_neo_sync_state` into the save-sync
/// record (`app_sync_items`, `app_sync_remotes`; NEO-319), for the migration
/// step that moves that provider over (NEO-320 for NeoSync, NEO-321 for
/// RomM).
///
/// Works on the raw connection a migration gets, synchronously, so nothing
/// else on the connection runs in between. The old tables
/// (`app_neo_sync_state`, `app_romm_parked_rows`, `app_romm_link_scope`) are
/// only read.
class SyncRecordCopy {
  static final _log = LoggerService.instance;

  /// The providers `app_neo_sync_state` holds rows for.
  static const Set<String> providers = {'neosync', 'romm'};

  /// Copies [provider]'s rows (`neosync` or `romm`) into the record, in one
  /// transaction: a failure leaves the new tables as they were, and throws
  /// (see below). With no transaction open it takes the write lock at once
  /// (`BEGIN IMMEDIATE`), so another connection (a dual-screen device's
  /// second engine opening the same database) waits for it rather than
  /// failing part-way; inside a caller's transaction it uses a savepoint.
  ///
  /// **Frozen to v203's tables.** The migration steps of NEO-320 and NEO-321
  /// call this, and a device upgrading from an older release runs those
  /// steps before any later one: the copy writes exactly the columns v203
  /// created, so a column a later step adds must never be written here, and
  /// v203's `CREATE` constants must not change. Later changes to the record
  /// go in their own steps.
  ///
  /// - **Sources:** the provider's rows of `app_neo_sync_state`, and for
  ///   RomM also its rows set aside for other accounts in
  ///   `app_romm_parked_rows`. Any table may be missing, and so may the
  ///   columns later versions added; a row set aside that can't be read is
  ///   skipped and logged.
  /// - **Account:** NeoSync's rows have none (`''`). RomM's live rows take
  ///   the account recorded in `app_romm_link_scope` (`''` when none is), and
  ///   rows set aside the account they were set aside for.
  /// - **One file:** rows of one account whose paths share a [savePathKey]
  ///   for [platform] are one item only when they are surely one file: the
  ///   same path once its spelling is normalised with letter case kept, or
  ///   [sameFile] says so (by default [identicalFiles]), joined
  ///   transitively. A row that is surely the file of an item already under
  ///   its key joins that item, so the second provider's copy attaches to the
  ///   first's items. Spellings that can't be told apart become separate
  ///   items under one key (ambiguous).
  /// - **Winner:** among the rows of one file, the one written last: the
  ///   highest `app_neo_sync_state.id`, since a write replaces the row whole.
  ///   Rows set aside compare their own id as kept in the JSON, or, unless
  ///   every one of them has it, the order they were set aside in. A new
  ///   item takes the winner's path; an existing item keeps its own.
  /// - **Idempotent:** a remote already there for the item, provider and
  ///   account is kept as it is, so a second run changes nothing.
  ///
  /// Each remote takes the winner's hash as its base hash, its revision as
  /// its base revision, and its cloud time as its server time: RomM's only,
  /// as NeoSync's was a device's file time, and not RomM's 0 ("download
  /// again"), which is no time. Its recorded file time, size and cloud time
  /// become the remote's synced file time, size and cloud time, for the old
  /// provider paths, NeoSync's included and special values (a time of 0)
  /// unchanged. Its server id and state stay null, as do the item's identity
  /// and per-file check.
  ///
  /// Throws a [SyncRecordException] when the copy fails, naming what failed
  /// but none of the rows' values (SQLite's own exception lists a
  /// statement's values: paths, accounts), so the migration step that calls
  /// it can log it.
  static SyncRecordCopySummary copyProvider(
    Database db,
    String provider, {
    SavePathPlatform? platform,
    bool Function(String a, String b)? sameFile,
  }) {
    if (!providers.contains(provider)) {
      throw ArgumentError.value(provider, 'provider', 'Not a sync provider');
    }
    final ownTransaction = db.autocommit;
    try {
      // Waiting for the write lock can time out (a dual-screen device's
      // second engine holding it): nothing has started then.
      db.execute(
        ownTransaction ? 'BEGIN IMMEDIATE' : 'SAVEPOINT sync_record_copy',
      );
    } catch (e, stackTrace) {
      _fail(provider, e, stackTrace);
    }
    final SyncRecordCopySummary summary;
    try {
      summary = _Copy(
        db,
        provider,
        platform ?? SavePathPlatform.current,
        sameFile ?? identicalFiles,
      ).run();
      db.execute(ownTransaction ? 'COMMIT' : 'RELEASE sync_record_copy');
    } catch (e, stackTrace) {
      _undo(db, ownTransaction);
      _fail(provider, e, stackTrace);
    }
    _log.i('SyncRecordCopy: $provider: $summary');
    return summary;
  }

  /// Logs [error] and throws it as a [SyncRecordException] carrying its
  /// description (no statement values) and its stack trace, which names no
  /// value either.
  static Never _fail(String provider, Object error, StackTrace stackTrace) {
    final cause = _describe(error);
    _log.e(
      'SyncRecordCopy: copying $provider rows failed: $cause',
      stackTrace: stackTrace,
    );
    Error.throwWithStackTrace(
      SyncRecordException('Could not copy $provider rows', cause),
      stackTrace,
    );
  }

  /// Undoes a failed copy. SQLite may already have rolled the transaction
  /// back itself (a full disk, an I/O error): then there is nothing to undo,
  /// and trying must not hide the error that caused it.
  static void _undo(Database db, bool ownTransaction) {
    if (db.autocommit) return;
    try {
      if (ownTransaction) {
        db.execute('ROLLBACK');
      } else {
        db.execute('ROLLBACK TO sync_record_copy');
        db.execute('RELEASE sync_record_copy');
      }
    } catch (e) {
      _log.e('SyncRecordCopy: undoing the copy failed: ${_describe(e)}');
    }
  }

  /// [error] without the values a statement was given: a [SqliteException]
  /// lists them (paths, accounts), so only its message and code are logged.
  static String _describe(Object error) => error is SqliteException
      ? 'SqliteException(${error.extendedResultCode}): ${error.message}'
      : '$error';

  /// Whether [a] and [b] are one file on this device: both exist and
  /// [FileSystemEntity.identicalSync] says so. False on any error. A
  /// symbolic link and its target are two (identicalSync doesn't follow
  /// links); a file a case-insensitive volume finds under either spelling is
  /// one.
  static bool identicalFiles(String a, String b) {
    try {
      if (FileSystemEntity.typeSync(a) == FileSystemEntityType.notFound ||
          FileSystemEntity.typeSync(b) == FileSystemEntityType.notFound) {
        return false;
      }
      return FileSystemEntity.identicalSync(a, b);
    } catch (_) {
      return false;
    }
  }
}

/// A row of `app_neo_sync_state` to copy, live or set aside.
class _Row {
  final String path;
  final String scope;

  /// Its `app_neo_sync_state.id` (for a row set aside, as kept in its JSON);
  /// null when unknown.
  final int? stateId;

  /// The order it was read in among its kind: a live row's id, or the
  /// parked row's id.
  final int readOrder;

  final int? modified;
  final int? cloud;
  final int? size;
  final String? hash;
  final int? revision;
  final String? seenHash;
  final String? seenToken;

  const _Row({
    required this.path,
    required this.scope,
    required this.stateId,
    required this.readOrder,
    this.modified,
    this.cloud,
    this.size,
    this.hash,
    this.revision,
    this.seenHash,
    this.seenToken,
  });
}

/// An item of `app_sync_items`.
typedef _Item = ({int id, String path});

/// One run of [SyncRecordCopy.copyProvider].
class _Copy {
  _Copy(this.db, this.provider, this.platform, this.sameFile);

  static final _log = LoggerService.instance;

  final Database db;
  final String provider;
  final SavePathPlatform platform;
  final bool Function(String a, String b) sameFile;

  int _itemsCreated = 0;
  int _remotesCreated = 0;
  int _remotesKept = 0;
  int _skipped = 0;

  /// The items under each key looked at so far, with those this run created.
  final Map<String, List<_Item>> _items = {};

  SyncRecordCopySummary run() {
    // v203 may have been missed (a database's version is a floor, not a
    // promise that every step ran).
    db.execute(SqliteMigrations.createAppSyncItemsTableSql);
    db.execute(SqliteMigrations.createAppSyncItemsPathKeyIndexSql);
    db.execute(SqliteMigrations.createAppSyncRemotesTableSql);

    final byScope = <String, List<_Row>>{};
    for (final row in [
      ..._liveRows(),
      if (provider == 'romm') ..._parkedRows(),
    ]) {
      (byScope[row.scope] ??= []).add(row);
    }
    final keys = <String>{};
    for (final MapEntry(key: scope, value: rows) in byScope.entries) {
      final byKey = <String, List<_Row>>{};
      for (final row in rows) {
        (byKey[savePathKey(row.path, platform: platform)] ??= []).add(row);
      }
      for (final MapEntry(key: key, value: group) in byKey.entries) {
        keys.add(key);
        _copyKey(scope, key, group);
      }
    }
    return SyncRecordCopySummary(
      itemsCreated: _itemsCreated,
      remotesCreated: _remotesCreated,
      remotesKept: _remotesKept,
      rowsSkipped: _skipped,
      ambiguousKeys: keys.where((key) => _itemsAt(key).length > 1).length,
    );
  }

  /// The columns [table] has; empty when it doesn't exist.
  Set<String> _columns(String table) => {
    for (final row in db.select('PRAGMA table_info($table)'))
      row['name'] as String,
  };

  static const List<String> _stateColumns = [
    'file_path',
    'local_modified_at',
    'cloud_updated_at',
    'file_size',
    'file_hash',
    'remote_revision',
    'seen_cloud_hash',
    'seen_local_token',
  ];

  /// The provider's rows of `app_neo_sync_state`, in the order written.
  List<_Row> _liveRows() {
    final columns = _columns('app_neo_sync_state');
    if (!columns.contains('file_path') || !columns.contains('id')) return [];
    final select = [
      'id',
      for (final column in _stateColumns)
        columns.contains(column) ? column : 'NULL AS $column',
    ].join(', ');
    // Before v111 there was no provider column: every row was NeoSync's.
    final ResultSet result;
    if (columns.contains('provider')) {
      result = db.select(
        'SELECT $select FROM app_neo_sync_state WHERE provider = ? ORDER BY id',
        [provider],
      );
    } else if (provider == 'neosync') {
      result = db.select('SELECT $select FROM app_neo_sync_state ORDER BY id');
    } else {
      return [];
    }
    final scope = provider == 'romm' ? _linkScope() : '';
    final rows = <_Row>[];
    for (final row in result) {
      final id = row['id'];
      final read = id is int ? _read(row, scope, id, id) : null;
      if (read == null) {
        _skipped++;
        _log.w('SyncRecordCopy: a $provider row could not be read; skipped');
        continue;
      }
      rows.add(read);
    }
    return rows;
  }

  /// The RomM account the live rows belong to, or `''` when none is
  /// recorded.
  String _linkScope() {
    if (!_columns('app_romm_link_scope').contains('scope')) return '';
    final rows = db.select(
      'SELECT scope FROM app_romm_link_scope WHERE id = 1',
    );
    if (rows.isEmpty) return '';
    final scope = rows.first['scope'];
    return scope is String ? scope : '';
  }

  /// RomM's rows of `app_neo_sync_state` set aside for other accounts, in
  /// the order set aside.
  List<_Row> _parkedRows() {
    final columns = _columns('app_romm_parked_rows');
    if (!{'id', 'scope', 'source_table', 'row_json'}.every(columns.contains)) {
      return [];
    }
    final rows = <_Row>[];
    for (final parked in db.select(
      'SELECT id, scope, row_json FROM app_romm_parked_rows '
      "WHERE source_table = 'app_neo_sync_state' ORDER BY id",
    )) {
      final parkedId = parked['id'] as int;
      final scope = parked['scope'];
      Object? decoded;
      try {
        final json = parked['row_json'];
        decoded = json is String ? jsonDecode(json) : null;
      } on FormatException {
        decoded = null;
      }
      final read = scope is String && decoded is Map<String, dynamic>
          ? _readParked(decoded, scope, parkedId)
          : null;
      if (read == null) {
        _skipped++;
        _log.w(
          'SyncRecordCopy: RomM row $parkedId set aside could not be read; '
          'skipped',
        );
        continue;
      }
      rows.add(read);
    }
    return rows;
  }

  _Row? _readParked(Map<String, dynamic> json, String scope, int parkedId) {
    // Only RomM's rows are set aside, but the JSON is not trusted to say so.
    final rowProvider = json['provider'];
    if (rowProvider != null && rowProvider != provider) return null;
    final stateId = json['id'];
    if (stateId != null && stateId is! int) return null;
    return _read(json, scope, stateId as int?, parkedId);
  }

  /// [row] as a [_Row], or null when it has no path or a value of the wrong
  /// type.
  _Row? _read(Map<String, Object?> row, String scope, int? stateId, int order) {
    final path = row['file_path'];
    if (path is! String || path.isEmpty) return null;
    const ints = [
      'local_modified_at',
      'cloud_updated_at',
      'file_size',
      'remote_revision',
    ];
    const strings = ['file_hash', 'seen_cloud_hash', 'seen_local_token'];
    for (final column in ints) {
      final value = row[column];
      if (value != null && value is! int) return null;
    }
    for (final column in strings) {
      final value = row[column];
      if (value != null && value is! String) return null;
    }
    return _Row(
      path: path,
      scope: scope,
      stateId: stateId,
      readOrder: order,
      modified: row['local_modified_at'] as int?,
      cloud: row['cloud_updated_at'] as int?,
      size: row['file_size'] as int?,
      hash: row['file_hash'] as String?,
      revision: row['remote_revision'] as int?,
      seenHash: row['seen_cloud_hash'] as String?,
      seenToken: row['seen_local_token'] as String?,
    );
  }

  /// The items under [key], read once and kept up to date as this run adds
  /// to them.
  List<_Item> _itemsAt(String key) => _items[key] ??= [
    for (final row in db.select(
      'SELECT id, path FROM app_sync_items WHERE path_key = ? ORDER BY id',
      [key],
    ))
      (id: row['id'] as int, path: row['path'] as String),
  ];

  /// Copies the [rows] of one account ([scope]) that share [key].
  void _copyKey(String scope, String key, List<_Row> rows) {
    // A copy: items created below join the cached list, not this one.
    final existing = List.of(_itemsAt(key));
    final paths = [
      for (final item in existing) item.path,
      for (final row in rows) row.path,
    ];
    final parent = List<int>.generate(paths.length, (i) => i);
    int find(int i) {
      while (parent[i] != i) {
        parent[i] = parent[parent[i]];
        i = parent[i];
      }
      return i;
    }

    void join(int a, int b) {
      final rootA = find(a);
      final rootB = find(b);
      // The lower index stays the root, so an existing item roots its set.
      if (rootA < rootB) {
        parent[rootB] = rootA;
      } else if (rootB < rootA) {
        parent[rootA] = rootB;
      }
    }

    // Surely one file: the same spelling with letter case kept...
    final kept = [
      for (final path in paths)
        savePathKey(path, platform: platform, foldCase: false),
    ];
    final firstOfSpelling = <String, int>{};
    for (var i = 0; i < paths.length; i++) {
      final first = firstOfSpelling.putIfAbsent(kept[i], () => i);
      if (first != i) join(first, i);
    }
    // ...or the file system says so. Two existing items are never compared:
    // they stay apart unless a row is surely the file of both.
    for (var i = 0; i < paths.length; i++) {
      for (var j = i + 1; j < paths.length; j++) {
        if (j < existing.length) continue;
        if (kept[i] == kept[j] || find(i) == find(j)) continue;
        if (sameFile(paths[i], paths[j])) join(i, j);
      }
    }

    final clusters = <int, List<_Row>>{};
    for (var i = 0; i < rows.length; i++) {
      (clusters[find(existing.length + i)] ??= []).add(rows[i]);
    }
    for (final MapEntry(key: root, value: cluster) in clusters.entries) {
      final winner = _winner(cluster);
      // An existing item roots its set at its own (lowest) index; with two,
      // the older one takes the row.
      final itemId = root < existing.length
          ? existing[root].id
          : _itemFor(winner.path, key);
      _addRemote(itemId, winner);
    }
  }

  /// The row of one file written last.
  static _Row _winner(List<_Row> cluster) {
    final byStateId = cluster.every((row) => row.stateId != null);
    int compare(_Row a, _Row b) {
      if (byStateId) {
        final order = a.stateId!.compareTo(b.stateId!);
        if (order != 0) return order;
      }
      return a.readOrder.compareTo(b.readOrder);
    }

    return cluster.reduce((a, b) => compare(a, b) >= 0 ? a : b);
  }

  /// The item at [path], created under [key] when there is none.
  int _itemFor(String path, String key) {
    final found = db.select('SELECT id FROM app_sync_items WHERE path = ?', [
      path,
    ]);
    if (found.isNotEmpty) return found.first['id'] as int;
    db.execute('INSERT INTO app_sync_items (path, path_key) VALUES (?, ?)', [
      path,
      key,
    ]);
    final id = db.lastInsertRowId;
    _itemsAt(key).add((id: id, path: path));
    _itemsCreated++;
    return id;
  }

  void _addRemote(int itemId, _Row row) {
    db.execute(
      'INSERT INTO app_sync_remotes (item_id, provider, scope, base_revision, '
      'base_hash, server_time, seen_hash, seen_local_token, synced_file_time, '
      'synced_file_size, synced_cloud_time) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(item_id, provider, scope) DO NOTHING',
      [
        itemId,
        provider,
        row.scope,
        row.revision,
        row.hash,
        // The engine's server time: NeoSync's recorded cloud time was the
        // uploading device's file time, so it has none, and RomM's 0 means
        // "download again", not a time (it stays in synced_cloud_time).
        provider == 'romm' && row.cloud != 0 ? row.cloud : null,
        row.seenHash,
        row.seenToken,
        row.modified ?? 0,
        row.size ?? 0,
        // The old provider paths' own cloud time, NeoSync's included,
        // exactly as recorded.
        row.cloud ?? 0,
      ],
    );
    if (db.updatedRows > 0) {
      _remotesCreated++;
    } else {
      _remotesKept++;
    }
  }
}
