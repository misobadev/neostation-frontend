import 'dart:async';
import 'dart:io';

import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

/// The database as the current release leaves it, and the upgrade a device
/// runs on it (see test/release_upgrade_test.dart).
///
/// When a new release ships, make its fixture the way the header of
/// [releaseFixture] describes, add it under test/fixtures/ and point these
/// three constants at it.
const String releaseName = 'v1.0.0-rc.2+3002';

/// The database version [releaseName] ships.
const int releaseDatabaseVersion = 191;

/// A freshly installed database of [releaseName], as SQL.
const String releaseFixture = 'test/fixtures/release_db_v1.0.0-rc.2.sql';

/// The current code's database version, read from `sqlite_service.dart` as
/// test/database_version_covers_migrations_test.dart does, so lib exposes
/// nothing for it.
int currentDatabaseVersion() {
  final service = File('lib/data/datasources/sqlite_service.dart')
      .readAsStringSync();
  return int.parse(
    RegExp(r'static const int _databaseVersion = (\d+);')
        .firstMatch(service)!
        .group(1)!,
  );
}

/// `PRAGMA user_version`: the version the app reads a database as.
int userVersion(Database db) =>
    db.select('PRAGMA user_version').first.values.first! as int;

/// A database of [releaseName] upgraded by the current code, and what the
/// upgrade logged at error level.
class UpgradedRelease {
  UpgradedRelease._(this.db, this.errors, this._root);

  /// The upgraded database, still open in [SqliteService].
  final Database db;

  /// Lines logged at error level while the database was opened and upgraded.
  final List<String> errors;

  final Directory _root;

  /// Closes the database and deletes its folder.
  Future<void> close() async {
    await SqliteService.closeDatabase();
    _root.deleteSync(recursive: true);
  }
}

/// Opens [releaseFixture] with the current code exactly as a device opens
/// its database after updating: the fixture is written to `data.sqlite` in a
/// fresh user-data folder, [seed] may add rows to it as the release would
/// have, and `SqliteService.initDatabase()` then opens it, which runs the
/// current `_onConfigure` (with its own `CREATE … IF NOT EXISTS` and column
/// repairs), every migration from the release's version to the code's in
/// order (`_onUpgrade`), and the version stamp. Needs the test binding.
///
/// With [seedAt], a device that ran a later build first: the migrations
/// after the release's version up to [seedAt] run on the fixture first, as
/// that build ran them, then [seed] adds rows as that build would have, and
/// the database is stamped [seedAt]; the open then runs the steps after it.
/// For rows the release can't hold (a RomM account recorded, rows set
/// aside), so a step is tested on the tables the step before it left. Those
/// steps run after the connection pragmas `_onConfigure` sets
/// ([_configurePragmas]), but not its own `CREATE … IF NOT EXISTS` and
/// column repairs, which are private to `SqliteService`; what they log at
/// error level is in [UpgradedRelease.errors] too.
Future<UpgradedRelease> upgradeReleaseDatabase({
  void Function(Database db)? seed,
  int? seedAt,
}) async {
  // The desktop start-up looks for an older database beside the user-data
  // folder, so its parent is a fresh folder too.
  final root = Directory.systemTemp.createTempSync('release_upgrade_');
  // Every line the logger prints, read where it prints them (in a test its
  // console output goes through `print`), passed on unchanged.
  // `LoggerService.startCapture` would keep only its first 64 lines, and the
  // newest migrations log last.
  final errors = <String>[];
  Future<T> capturing<T>(Future<T> Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        if (_errorLine.hasMatch(line)) errors.add(line);
        parent.print(zone, line);
      },
    ),
  );
  try {
    final userData = Directory('${root.path}/user-data')..createSync();
    final file = sqlite3.open('${userData.path}/data.sqlite');
    try {
      file.execute(File(releaseFixture).readAsStringSync());
      final version = userVersion(file);
      if (version != releaseDatabaseVersion) {
        throw StateError(
          '$releaseFixture is at version $version, not $releaseDatabaseVersion',
        );
      }
      if (seedAt != null) {
        await capturing(() async {
          _configurePragmas(file);
          for (var step = releaseDatabaseVersion + 1; step <= seedAt; step++) {
            await SqliteMigrations.migrateToVersion(file, step);
          }
        });
      }
      seed?.call(file);
      if (seedAt != null) file.execute('PRAGMA user_version = $seedAt');
    } finally {
      file.close();
    }
    SharedPreferences.setMockInitialValues({
      'custom_user_data_path': userData.path,
    });
    final adapter = await capturing(SqliteService.initDatabase);
    return UpgradedRelease._(adapter.rawDb, errors, root);
  } catch (_) {
    await SqliteService.closeDatabase();
    root.deleteSync(recursive: true);
    rethrow;
  }
}

/// The pragmas `SqliteService._onConfigure` sets on every connection before
/// it migrates, in its order (a copy: they are private to it).
void _configurePragmas(Database db) {
  for (final pragma in [
    'busy_timeout = 15000',
    'foreign_keys = ON',
    'synchronous = NORMAL',
    'cache_size = 1000',
    'temp_store = memory',
    'journal_mode = WAL',
  ]) {
    db.execute('PRAGMA $pragma');
  }
}

/// A line the logger prints at error level or above: its printer
/// (`SimplePrinter`) tags it `[E]` or `[FATAL]`, after an optional colour
/// code.
final RegExp _errorLine = RegExp(r'^(\x1B\[[0-9;]*m)?\[(E|FATAL)\]');

/// The schema of a database the current code installs fresh, made the way
/// the fixture was: `SqliteService.initDatabase()` over an empty user-data
/// folder (`_onConfigure`, then `_onCreate`). Needs the test binding for the
/// seed assets, and leaves the service closed.
Future<Set<String>> freshInstallSchema() async {
  // The desktop start-up looks for an older database beside the user-data
  // folder, so its parent is a fresh folder too.
  final root = Directory.systemTemp.createTempSync('fresh_install_');
  try {
    final userData = Directory('${root.path}/user-data')..createSync();
    SharedPreferences.setMockInitialValues({
      'custom_user_data_path': userData.path,
    });
    final adapter = await SqliteService.initDatabase();
    try {
      return schemaOf(adapter.rawDb);
    } finally {
      await SqliteService.closeDatabase();
    }
  } finally {
    root.deleteSync(recursive: true);
  }
}

/// [db]'s schema as a set of lines, one per column, index, foreign key,
/// view and trigger, so two schemas compare as sets and differ in readable
/// lines. Read through `PRAGMA table_info`, `index_list`, `index_info` and
/// `foreign_key_list` rather than the stored SQL: a column added by `ALTER
/// TABLE` and the same column in a `CREATE TABLE` are spelt differently but
/// are the same. Indexes compare their key columns with collation and order
/// (`index_xinfo`), and an expression or partial index, a view or a trigger
/// also its SQL with whitespace normalised. Column order is not compared,
/// since a column a migration adds always goes last; SQLite's internal
/// tables are left out. Not compared: a column's `COLLATE` and `CHECK`
/// clauses and `AUTOINCREMENT`, which no pragma reports (they are only in a
/// table's SQL, which `ALTER TABLE` spells differently).
Set<String> schemaOf(Database db) {
  String quote(String name) => '"${name.replaceAll('"', '""')}"';
  final facts = <String>{};
  final objects = db.select(
    "SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' "
    'ORDER BY type, name',
  );
  for (final object in objects) {
    final type = object['type'] as String;
    final name = object['name'] as String;
    if (type == 'view' || type == 'trigger') {
      facts.add('$type $name: ${_normalisedSql(db, name)}');
    }
    if (type != 'table') continue;
    facts.add('table $name');
    for (final column in db.select('PRAGMA table_info(${quote(name)})')) {
      facts.add(
        'column $name.${column['name']}: '
        '${(column['type'] as String).toUpperCase()}'
        '${column['notnull'] == 1 ? ' NOT NULL' : ''}'
        '${column['dflt_value'] == null ? '' : ' DEFAULT ${column['dflt_value']}'}'
        '${column['pk'] == 0 ? '' : ' PK ${column['pk']}'}',
      );
    }
    for (final index in db.select('PRAGMA index_list(${quote(name)})')) {
      final indexName = index['name'] as String;
      // index_xinfo, not index_info: it also gives each key's collation
      // and order. Only the key columns (key = 1), not the row id.
      final columns = [
        for (final part in db.select('PRAGMA index_xinfo(${quote(indexName)})'))
          if (part['key'] == 1)
            '${part['name'] ?? '<expression>'}'
                ' COLLATE ${part['coll']}${part['desc'] == 1 ? ' DESC' : ''}',
      ];
      // An expression or a partial index's WHERE is only in its SQL.
      final hasExpression = columns.any((c) => c.startsWith('<expression>'));
      final sql = hasExpression || index['partial'] == 1
          ? ' sql ${_normalisedSql(db, indexName)}'
          : '';
      facts.add(
        'index $indexName on $name(${columns.join(', ')})'
        '${index['unique'] == 1 ? ' UNIQUE' : ''}'
        ' origin ${index['origin']}'
        '${index['partial'] == 1 ? ' PARTIAL' : ''}$sql',
      );
    }
    for (final key in db.select('PRAGMA foreign_key_list(${quote(name)})')) {
      facts.add(
        'foreign key $name.${key['from']} -> ${key['table']}.${key['to']}'
        ' on update ${key['on_update']} on delete ${key['on_delete']}',
      );
    }
  }
  return facts;
}

/// The stored SQL of the schema object [name], with runs of whitespace made
/// one space, so the same definition written on other lines compares equal.
String _normalisedSql(Database db, String name) {
  final sql =
      db.select('SELECT sql FROM sqlite_master WHERE name = ?', [
            name,
          ]).single['sql']
          as String?;
  return (sql ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
}
