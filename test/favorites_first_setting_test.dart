import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_config_service.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/config_model.dart';

import 'database_test_helper.dart';

void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  setUp(() async => db = await helper.setUp());
  tearDown(helper.tearDown);

  test(
    'favorites-on-top defaults on, persists both states, and NULL reads on',
    () async {
      expect(
        (await SqliteConfigService.loadConfig()).favoritesFirstInGameSort,
        true,
      );
      await SqliteConfigService.saveConfig(
        const ConfigModel(favoritesFirstInGameSort: false),
      );
      expect(
        (await SqliteConfigService.loadConfig()).favoritesFirstInGameSort,
        false,
      );

      // A missing value keeps the long-standing favorites-first order.
      await db.execute(
        'UPDATE user_config SET favorites_first_in_game_sort = NULL',
      );
      expect(
        (await SqliteConfigService.loadConfig()).favoritesFirstInGameSort,
        true,
      );
    },
  );

  test('a config JSON without the key reads favorites-on-top as on', () {
    expect(ConfigModel.fromJson(const {}).favoritesFirstInGameSort, true);
    expect(
      ConfigModel.fromJson(const {'favoritesFirstInGameSort': false})
          .favoritesFirstInGameSort,
      false,
    );
  });
}
