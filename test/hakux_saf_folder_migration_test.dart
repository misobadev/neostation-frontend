import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';

void main() {
  late Database db;

  setUp(() {
    db = sqlite3.openInMemory();
    db.execute('''
      CREATE TABLE user_custom_save_folders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        system_folder_name TEXT NOT NULL,
        emulator_slug TEXT NOT NULL,
        folder_path TEXT NOT NULL,
        UNIQUE(system_folder_name, emulator_slug)
      )
    ''');
  });

  tearDown(() => db.close());

  List<String> columns() => db
      .select('PRAGMA table_info(user_custom_save_folders)')
      .map((row) => row['name'].toString())
      .toList();

  test('adds the persisted hakuX SAF tree URI', () async {
    await SqliteMigrations.migrateToVersion(db, 203);

    expect(columns(), contains('saf_tree_uri'));
  });

  test('is idempotent', () async {
    await SqliteMigrations.migrateToVersion(db, 203);
    await SqliteMigrations.migrateToVersion(db, 203);

    expect(columns().where((name) => name == 'saf_tree_uri'), hasLength(1));
  });

  test('leaves a database without custom folders alone', () async {
    db.execute('DROP TABLE user_custom_save_folders');

    await SqliteMigrations.migrateToVersion(db, 203);

    expect(columns(), isEmpty);
  });
}
