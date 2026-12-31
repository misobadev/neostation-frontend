import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/config_model.dart';
import 'package:sqlite3/sqlite3.dart';

/// Tests for migration v214, which adds `hide_carousel_name_bar` to
/// `user_config`, and for the setting's place in [ConfigModel].
void main() {
  group('migration v214', () {
    late Database db;

    setUp(() {
      // The "old device" case: user_config without the new column.
      db = sqlite3.openInMemory();
      db.execute('CREATE TABLE user_config (id INTEGER PRIMARY KEY)');
      db.execute('INSERT INTO user_config (id) VALUES (1)');
    });

    tearDown(() => db.close());

    Object? stored() => db
        .select('SELECT hide_carousel_name_bar FROM user_config')
        .first['hide_carousel_name_bar'];

    test('adds the column, with the bar shown', () async {
      await SqliteMigrations.migrateToVersion(db, 214);

      expect(stored(), 0);
    });

    test('running it again keeps the choice', () async {
      await SqliteMigrations.migrateToVersion(db, 214);
      db.execute('UPDATE user_config SET hide_carousel_name_bar = 1');

      await SqliteMigrations.migrateToVersion(db, 214);

      expect(stored(), 1);
    });
  });

  test('the setting is off by default and survives a JSON round trip', () {
    expect(const ConfigModel().hideCarouselNameBar, isFalse);

    final hidden = const ConfigModel().copyWith(hideCarouselNameBar: true);
    expect(hidden.hideCarouselNameBar, isTrue);
    expect(ConfigModel.fromJson(hidden.toJson()).hideCarouselNameBar, isTrue);
  });
}
