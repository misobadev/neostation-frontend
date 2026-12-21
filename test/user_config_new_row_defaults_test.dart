import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/constants/recent_card_sizes.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:sqlite3/sqlite3.dart';

/// NEO-328. SQLite can't change a column's default in place, so a database
/// upgraded from an older build keeps a setting column's old default after
/// a later version changes it. The settings row is created the first time
/// a setting is saved, and on such a database it took the old defaults:
/// the dual screen showed the system logo (hidden by default since v193)
/// and the Last Played card was the large one (compact since v190).
void main() {
  late Database db;

  /// `user_config` with the old defaults, as v174 and v146 added them, and
  /// no row yet: a device that had saved no setting before it updated.
  void oldDefaults() {
    db.execute('''
      CREATE TABLE user_config (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        theme_name TEXT DEFAULT 'system',
        secondary_hide_system_logo INTEGER DEFAULT 0,
        recent_card_size TEXT DEFAULT 'default'
      )
    ''');
  }

  Map<String, Object?> row() => db.select('SELECT * FROM user_config').single;

  setUp(() {
    db = sqlite3.openInMemory();
    SqliteService.setTestingDatabase(DatabaseAdapter(db));
  });

  tearDown(() => db.close());

  test(
    'the first save gives the new row a fresh install\'s defaults',
    () async {
      oldDefaults();

      await SqliteService.saveUserConfig(themeName: 'dark');

      final saved = row();
      expect(saved['theme_name'], 'dark');
      expect(saved['secondary_hide_system_logo'], 1);
      expect(saved['recent_card_size'], RecentCardSizes.twoByOne);
    },
  );

  test('a first save that names those settings keeps what it named', () async {
    oldDefaults();

    await SqliteService.saveUserConfig(
      secondaryHideSystemLogo: 0,
      recentCardSize: RecentCardSizes.defaultSize,
    );

    final saved = row();
    expect(saved['secondary_hide_system_logo'], 0);
    expect(saved['recent_card_size'], RecentCardSizes.defaultSize);
  });

  test('a row that already exists is never reset', () async {
    oldDefaults();
    db.execute(
      "INSERT INTO user_config (id, secondary_hide_system_logo, "
      "recent_card_size) VALUES (1, 0, 'default')",
    );

    await SqliteService.saveUserConfig(themeName: 'dark');

    final saved = row();
    expect(saved['theme_name'], 'dark');
    expect(saved['secondary_hide_system_logo'], 0);
    expect(saved['recent_card_size'], RecentCardSizes.defaultSize);
  });

  test('a database missing those columns still saves the setting', () async {
    // Never assume a migration ran: a missing column costs its default
    // only, never the user's own save.
    db.execute(
      'CREATE TABLE user_config (id INTEGER PRIMARY KEY, theme_name TEXT)',
    );

    await SqliteService.saveUserConfig(themeName: 'dark');

    expect(row()['theme_name'], 'dark');
  });
}
