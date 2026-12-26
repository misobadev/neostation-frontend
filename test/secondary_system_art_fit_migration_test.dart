import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/constants/secondary_system_art_fits.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:sqlite3/sqlite3.dart';

/// Tests for migration v213, which adds `secondary_system_art_fit` to
/// `user_config` with a `'cover'` default.
void main() {
  late Database db;

  setUp(() {
    // The "old device" case: user_config without the new column.
    db = sqlite3.openInMemory();
    db.execute('''
      CREATE TABLE user_config (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        secondary_hide_system_logo INTEGER DEFAULT 1
      )
    ''');
  });

  tearDown(() {
    db.close();
  });

  List<String> configColumns() => db
      .select('PRAGMA table_info(user_config)')
      .map((c) => c['name'].toString())
      .toList();

  Future<void> runMigration() => SqliteMigrations.migrateToVersion(db, 213);

  group('migration v213', () {
    test('adds secondary_system_art_fit when it is missing', () async {
      expect(configColumns(), isNot(contains('secondary_system_art_fit')));

      await runMigration();

      expect(configColumns(), contains('secondary_system_art_fit'));
    });

    test('defaults to cover on an existing row', () async {
      db.execute('INSERT INTO user_config (id) VALUES (1)');

      await runMigration();

      final rows = db.select(
        'SELECT secondary_system_art_fit FROM user_config WHERE id = 1',
      );
      expect(
        rows.first['secondary_system_art_fit'],
        SecondarySystemArtFits.cover,
      );
    });

    test('is a no-op when the column already exists', () async {
      db.execute(
        "ALTER TABLE user_config ADD COLUMN secondary_system_art_fit "
        "TEXT DEFAULT 'cover'",
      );
      db.execute(
        "INSERT INTO user_config (id, secondary_system_art_fit) "
        "VALUES (1, 'contain')",
      );

      await runMigration();
      await runMigration();

      // A device that already has the column keeps the user's choice.
      final rows = db.select(
        'SELECT secondary_system_art_fit FROM user_config WHERE id = 1',
      );
      expect(
        rows.first['secondary_system_art_fit'],
        SecondarySystemArtFits.contain,
      );
      expect(
        configColumns().where((c) => c == 'secondary_system_art_fit').length,
        1,
        reason: 'the column must not be added twice',
      );
    });

    test('is a no-op without a user_config table', () async {
      db.execute('DROP TABLE user_config');

      await runMigration();

      expect(configColumns(), isEmpty);
    });
  });
}
