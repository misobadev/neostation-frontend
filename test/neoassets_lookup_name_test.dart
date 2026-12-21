import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/neoassets_scraper/neoassets_scrape_service.dart';

import 'database_test_helper.dart';

/// NeoAssets matches a game by name when no checksum does. The server drops
/// the ROM extensions it knows but not a launcher's own, so the system's
/// extension comes off on our side, as it does for ScreenScraper.
void main() {
  final dbHelper = DatabaseTestHelper();
  late dynamic db;

  setUp(() async {
    db = await dbHelper.setUp();
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('dos', 'MS-DOS', 'dos')",
    );
    for (final ext in ['zip', 'boomdroid']) {
      await db.execute(
        'INSERT INTO app_system_extensions (system_id, extension) VALUES (?, ?)',
        ['dos', ext],
      );
    }
  });

  tearDown(() => dbHelper.tearDown());

  test('a BoomDroid shortcut is looked up by its profile name', () async {
    expect(
      await NeoAssetsScrapeService.lookupName('Heretic.boomdroid', 'dos'),
      'Heretic',
    );
    expect(
      await NeoAssetsScrapeService.lookupName('Chex Quest.BOOMDROID', 'dos'),
      'Chex Quest',
    );
  });

  test('a DOS archive is looked up without its extension too', () async {
    expect(await NeoAssetsScrapeService.lookupName('DOOM.zip', 'dos'), 'DOOM');
  });

  test('a title with dots keeps them', () async {
    expect(
      await NeoAssetsScrapeService.lookupName(
        'Dr. Mario (USA).boomdroid',
        'dos',
      ),
      'Dr. Mario (USA)',
    );
  });
}
