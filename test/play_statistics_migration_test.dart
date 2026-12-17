import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Database db;

  setUp(() => db = sqlite3.openInMemory());
  tearDown(() => db.close());

  Future<void> migrate() => SqliteMigrations.migrateToVersion(db, 208);

  test('creates durable local play-session storage', () async {
    await migrate();

    final columns = db
        .select('PRAGMA table_info(app_play_sessions)')
        .map((row) => row['name']);
    expect(columns, containsAll(['session_id', 'local_day', 'duration_ms']));
  });

  test('creates play-session lookup indexes', () async {
    await migrate();

    final indexes = db
        .select(
          "SELECT name FROM sqlite_master "
          "WHERE type = 'index' AND name LIKE 'idx_app_play_sessions_%'",
        )
        .map((row) => row['name']);
    expect(indexes, hasLength(3));
  });

  test('migration is idempotent', () async {
    await migrate();
    await migrate();

    expect(
      db.select(
        "SELECT name FROM sqlite_master WHERE name = 'app_play_sessions'",
      ),
      hasLength(1),
    );
  });

  test('v209 hides statistics until the user opts in', () async {
    db.execute('''
      CREATE TABLE user_config (
        id INTEGER PRIMARY KEY,
        hide_tab_romm INTEGER DEFAULT 0
      )
    ''');

    await SqliteMigrations.migrateToVersion(db, 209);

    final row = db.select('''
      SELECT dflt_value
      FROM pragma_table_info('user_config')
      WHERE name = 'hide_tab_statistics'
    ''').single;
    expect(row['dflt_value'].toString(), '1');
    await SqliteMigrations.migrateToVersion(db, 209);
  });
}
