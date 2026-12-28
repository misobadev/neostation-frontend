import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/romm_platform.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/system_repository.dart';
import 'package:neostation/services/romm_service.dart';

import 'database_test_helper.dart';

/// Classifying a RomM platform as usable here or not ([RommProvider
/// .isPlatformSupported], applied when the platform list loads).
///
/// RomM serves every platform it has scanned, including ones this build has no
/// system definition — or no slug alias — for. Those used to be
/// indistinguishable from the rest until a download failed at the very end of
/// the flow. They stay listed, because a platform the user knows is on their
/// server should not silently vanish, but they sort last and the browse screen
/// dims them.
///
/// The properties worth pinning are the ones that make marking a platform
/// unusable safe: it must key off the *same* slug candidates the download path
/// resolves with (or it would condemn platforms that in fact work), and it must
/// fail open, because wrongly greying out a working platform is worse than not
/// marking one at all.

class _FakeRommService extends RommService {
  List<RommPlatform> platforms = [];

  @override
  Future<List<RommPlatform>> getPlatforms() async => platforms;
}

/// [RommProvider] with the server substituted; [loadPlatforms] reads the
/// [service] getter precisely so this works.
class _TestProvider extends RommProvider {
  final RommService fakeService;
  _TestProvider(this.fakeService);

  @override
  RommService get service => fakeService;
}

RommPlatform _platform(
  int id,
  String slug, {
  String? fsSlug,
  int romCount = 1,
}) => RommPlatform(
  id: id,
  name: slug.toUpperCase(),
  slug: slug,
  fsSlug: fsSlug,
  romCount: romCount,
);

void main() {
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late _FakeRommService svc;
  late _TestProvider provider;

  /// A locally configured system, i.e. somewhere a ROM could actually land.
  Future<void> localSystem(String folder) => db.execute(
    "INSERT OR IGNORE INTO app_systems (id, folder_name) VALUES ('sys_$folder', '$folder')",
  );

  setUp(() async {
    db = await helper.setUp();
    svc = _FakeRommService();
    provider = _TestProvider(svc);
  });

  tearDown(helper.tearDown);

  group('which platforms are usable', () {
    test(
      'a platform whose slug is a local system folder is supported',
      () async {
        await localSystem('snes');
        svc.platforms = [_platform(1, 'snes')];

        await provider.loadPlatforms();

        expect(provider.isPlatformSupported(1), isTrue);
      },
    );

    test('a platform with no local system at all is unsupported', () async {
      await localSystem('snes');
      svc.platforms = [_platform(1, 'snes'), _platform(2, 'pokemon-mini')];

      await provider.loadPlatforms();

      expect(provider.isPlatformSupported(2), isFalse);
    });

    test('fs_slug resolves a platform whose own slug does not', () async {
      // RomM's slug is IGDB's; what it wrote on disk is what matches here.
      await localSystem('n64');
      svc.platforms = [_platform(1, 'nintendo-64', fsSlug: 'n64')];

      await provider.loadPlatforms();

      expect(provider.isPlatformSupported(1), isTrue);
    });

    test('a slug alias resolves a platform neither slug would', () async {
      // 'atari2600' is aliased to the '2600' folder. Reaching this case is the
      // whole reason the check shares the download path's candidate list.
      await localSystem('2600');
      svc.platforms = [_platform(1, 'atari2600')];

      await provider.loadPlatforms();

      expect(provider.isPlatformSupported(1), isTrue);
    });
  });

  group('platformLabel', () {
    RommRom rom(String slug, {String? name}) => RommRom.fromJson({
      'id': 1,
      'name': 'Game',
      'platform_slug': slug,
      'platform_name': ?name,
    });

    test('the loaded platform list names it first', () async {
      await localSystem('snes');
      svc.platforms = [
        RommPlatform(id: 1, name: 'Super Nintendo', slug: 'snes'),
      ];
      await provider.loadPlatforms();

      expect(
        provider.platformLabel(rom('snes', name: 'Super Famicom')),
        'Super Nintendo',
      );
    });

    test('before the list loads, the name RomM sent with the ROM', () {
      expect(
        provider.platformLabel(rom('genesis-slash-megadrive', name: 'Genesis')),
        'Genesis',
      );
    });

    test('with no name anywhere, the slug', () {
      expect(provider.platformLabel(rom('gba')), 'GBA');
      expect(provider.platformLabel(rom('', name: '  ')), isNull);
    });
  });

  group('systemForPlatform', () {
    // Every case seeds some other system first: an empty app_systems table
    // makes SqliteService re-sync from the JSON assets, which is not what a
    // transient miss looks like and is not available to a unit test anyway.
    test('a null resolution is not cached; the next call resolves', () async {
      await localSystem('genesis');
      final platform = _platform(1, 'snes');

      expect(await provider.systemForPlatform(platform), isNull);
      await localSystem('snes');

      expect((await provider.systemForPlatform(platform))?.folderName, 'snes');
    });

    test('a hit is cached and shared with the ROM-level resolver', () async {
      await localSystem('snes');
      final platform = _platform(1, 'snes');

      expect(await provider.systemForPlatform(platform), isNotNull);
      await db.execute('DELETE FROM app_systems');

      expect(
        await provider.systemForPlatform(platform),
        isNotNull,
        reason: 'served from the per-platform cache',
      );
      final rom = RommRom(
        id: 1,
        name: 'Game',
        platformId: 1,
        platformSlug: 'snes',
        fsName: 'Game.sfc',
        fsNameNoExt: 'Game',
        fsExtension: 'sfc',
      );
      expect(await provider.resolveSystem(rom), isNotNull);
    });

    test('a null the ROM-level resolver cached does not pin it', () async {
      await localSystem('genesis');
      final platform = _platform(1, 'snes');
      final rom = RommRom(
        id: 1,
        name: 'Game',
        platformId: 1,
        platformSlug: 'snes',
        fsName: 'Game.sfc',
        fsNameNoExt: 'Game',
        fsExtension: 'sfc',
      );

      expect(await provider.resolveSystem(rom), isNull);
      await localSystem('snes');

      expect(await provider.resolveSystem(rom), isNull, reason: 'memoised');
      expect(await provider.systemForPlatform(platform), isNotNull);
      expect(
        await provider.resolveSystem(rom),
        isNotNull,
        reason: 'the platform hit replaces the pinned null',
      );
    });
  });

  group('RomM 5.5 arcade boards', () {
    // RomM 5.5 gives CPS1, CPS2, CPS3, Model 1, System 16 and System 32 the
    // one slug `arcade`; the folder it scanned each from still names it.
    // `arcade` here stands for the local Arcade system, which claims that
    // folder name.
    RommRom rom({String slug = 'arcade', String? fsSlug, int platformId = 1}) =>
        RommRom.fromJson({
          'id': 1,
          'name': 'Game',
          'platform_id': platformId,
          'platform_slug': slug,
          'platform_fs_slug': ?fsSlug,
          'fs_name': 'Game.zip',
        });

    setUp(() async {
      await localSystem('arcade');
      await localSystem('cps2');
    });

    test('a platform resolves by the folder it was scanned from', () async {
      expect(
        (await provider.systemForPlatform(
          _platform(1, 'arcade', fsSlug: 'cps2'),
        ))?.folderName,
        'cps2',
      );
    });

    test('a ROM of such a platform resolves the same way', () async {
      // Loaded while neither system exists, so nothing is cached for the
      // platform and the ROM resolver itself has to find it.
      await db.execute('DELETE FROM app_systems');
      await localSystem('genesis');
      svc.platforms = [_platform(1, 'arcade', fsSlug: 'cps2')];
      await provider.loadPlatforms();
      await localSystem('arcade');
      await localSystem('cps2');

      expect((await provider.resolveSystem(rom()))?.folderName, 'cps2');
    });

    test(
      'before the platform list loads, by the folder the ROM names',
      () async {
        expect(
          (await provider.resolveSystem(rom(fsSlug: 'cps2')))?.folderName,
          'cps2',
        );
      },
    );

    test('a board with no local system of its own stays on Arcade', () async {
      expect(
        (await provider.systemForPlatform(
          _platform(1, 'arcade', fsSlug: 'system16'),
        ))?.folderName,
        'arcade',
      );
    });

    test(
      'a MAME or FBNeo folder RomM 5.4 files under arcade stays on Arcade',
      () async {
        await localSystem('mame');
        await localSystem('fbneo');

        final folders = ['mame', 'fbneo', 'naomi'];
        for (final (i, folder) in folders.indexed) {
          expect(
            (await provider.systemForPlatform(
              _platform(10 + i, 'arcade', fsSlug: folder),
            ))?.folderName,
            'arcade',
            reason: folder,
          );
        }
      },
    );

    test('RomM 5.4\'s own slug for the board still resolves', () async {
      expect(
        (await provider.systemForPlatform(_platform(1, 'cps2', fsSlug: 'cps2')))
            ?.folderName,
        'cps2',
      );
    });

    test('any other platform still tries its slug before its folder', () async {
      // A library folder can name a different local system than the slug.
      await localSystem('genesis');
      await localSystem('megadrive');

      expect(
        (await provider.systemForPlatform(
          _platform(1, 'genesis', fsSlug: 'megadrive'),
        ))?.folderName,
        'genesis',
      );
    });

    test('a ROM reads its platform folder, and none when blank', () {
      expect(rom(fsSlug: 'cps2').platformFsSlug, 'cps2');
      expect(rom(fsSlug: '  ').platformFsSlug, isNull);
      expect(rom().platformFsSlug, isNull);
    });
  });

  group('PICO-8 and Sega Pico', () {
    // RomM's slug for PICO-8 is `pico`, which is the folder of the local Sega
    // Pico system; its slug for Sega Pico is `sega-pico`.
    RommRom rom(String slug) => RommRom.fromJson({
      'id': 1,
      'name': 'Game',
      'platform_id': 1,
      'platform_slug': slug,
      'fs_name': 'Game.zip',
    });

    setUp(() async {
      await localSystem('pico');
      await localSystem('pico8');
      await db.execute(
        "INSERT INTO app_system_folders (system_id, folder_name) VALUES ('sys_pico', 'sega-pico')",
      );
    });

    for (final (slug, folder) in [('pico', 'pico8'), ('sega-pico', 'pico')]) {
      test('a `$slug` platform resolves to $folder', () async {
        for (final (i, fsSlug) in [null, 'pico', 'pico8'].indexed) {
          expect(
            (await provider.systemForPlatform(
              _platform(10 + i, slug, fsSlug: fsSlug),
            ))?.folderName,
            folder,
            reason: 'fsSlug: $fsSlug',
          );
        }
      });

      test('a ROM of a `$slug` platform resolves to $folder', () async {
        expect((await provider.resolveSystem(rom(slug)))?.folderName, folder);
      });
    }

    test('a local folder called pico is still Sega Pico', () async {
      expect(
        (await SystemRepository.getSystemByFolderName('pico'))?.folderName,
        'pico',
      );
    });
  });

  group('how they are ordered', () {
    test('unsupported platforms sort last, server order kept within', () async {
      await localSystem('snes');
      await localSystem('genesis');
      svc.platforms = [
        _platform(1, 'pokemon-mini'),
        _platform(2, 'snes'),
        _platform(3, 'gizmondo'),
        _platform(4, 'genesis'),
      ];

      await provider.loadPlatforms();

      expect(provider.platforms.map((p) => p.id), [
        2,
        4,
        1,
        3,
      ], reason: 'supported first, each group in the order the server gave');
    });

    test('unsupported platforms are never dropped from the list', () async {
      await localSystem('snes');
      svc.platforms = [
        _platform(1, 'gizmondo'),
        _platform(2, 'snes'),
        _platform(3, 'pokemon-mini'),
      ];

      await provider.loadPlatforms();

      expect(provider.platforms.map((p) => p.id), unorderedEquals([1, 2, 3]));
    });
  });

  group('when it cannot tell', () {
    test('an unreadable system list marks nothing', () async {
      // The lookup swallows its own exceptions and answers null, so a missing
      // table arrives as "no platform matched" — exactly what a genuinely
      // unusable server looks like. Zero hits is read as the library being
      // unreadable rather than as a verdict on every platform.
      await db.execute('DROP TABLE app_systems');
      svc.platforms = [_platform(1, 'snes'), _platform(2, 'genesis')];

      await provider.loadPlatforms();

      expect(provider.platforms, hasLength(2));
      expect(provider.isPlatformSupported(1), isTrue);
      expect(provider.isPlatformSupported(2), isTrue);
    });

    test('an empty local library marks nothing', () async {
      // First launch against a configured server: no systems set up yet, so
      // every platform would otherwise be condemned on a technicality.
      svc.platforms = [_platform(1, 'snes'), _platform(2, 'genesis')];

      await provider.loadPlatforms();

      expect(provider.isPlatformSupported(1), isTrue);
      expect(provider.isPlatformSupported(2), isTrue);
    });

    test('an unknown platform id reads as supported', () async {
      // Nothing has been classified yet, so nothing can be greyed out.
      expect(provider.isPlatformSupported(999), isTrue);
    });

    test('disconnecting clears the classification', () async {
      await localSystem('snes');
      svc.platforms = [_platform(1, 'snes'), _platform(2, 'pokemon-mini')];
      await provider.loadPlatforms();
      expect(provider.isPlatformSupported(2), isFalse);

      await provider.disconnect();

      expect(
        provider.isPlatformSupported(2),
        isTrue,
        reason: 'a stale verdict must not outlive the server it came from',
      );
    });
  });
}
