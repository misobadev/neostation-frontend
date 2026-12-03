import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/repositories/romm_playtime_repository.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';

import 'database_test_helper.dart';

/// The writes NEO-315 makes when a link names a game the RomM server no longer
/// has: moving an automatic link to the file's new entry, removing it, and
/// moving the play sessions queued for the gone id. Each is guarded, so a row
/// the user picked, or one another writer changed meanwhile, stays as it is.
void main() {
  final helper = DatabaseTestHelper();

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    await db.execute(SqliteMigrations.createAppRommPlaySessionsTableSql);
  });

  tearDown(() async => helper.tearDown());

  Future<void> link(
    String romname,
    int id, {
    RommLinkSource source = RommLinkSource.download,
  }) => source == RommLinkSource.manual
      ? RommSaveMapRepository.putManualMapping(
          romname: romname,
          systemFolder: 'snes',
          rommRomId: id,
          fsName: 'Old.sfc',
        )
      : RommSaveMapRepository.putMapping(
          source: source,
          romname: romname,
          systemFolder: 'snes',
          rommRomId: id,
          fsName: 'Old.sfc',
        );

  Future<RommSaveMapping?> mapping(String romname) =>
      RommSaveMapRepository.getMapping(romname, 'snes');

  group('repointAutomaticLink', () {
    for (final source in [RommLinkSource.download, RommLinkSource.auto]) {
      test('moves a ${source.dbValue} link and keeps its source', () async {
        await link('Zelda.sfc', 1, source: source);

        final moved = await RommSaveMapRepository.repointAutomaticLink(
          romname: 'Zelda.sfc',
          systemFolder: 'snes',
          fromRomId: 1,
          toRomId: 2,
          fsName: 'Zelda.sfc',
        );

        expect(moved, isTrue);
        final row = await mapping('Zelda.sfc');
        expect(row?.rommRomId, 2);
        expect(row?.source, source);
        expect(row?.fsName, 'Zelda.sfc');
      });
    }

    test('leaves a link picked by hand', () async {
      await link('Zelda.sfc', 1, source: RommLinkSource.manual);

      final moved = await RommSaveMapRepository.repointAutomaticLink(
        romname: 'Zelda.sfc',
        systemFolder: 'snes',
        fromRomId: 1,
        toRomId: 2,
      );

      expect(moved, isFalse);
      expect((await mapping('Zelda.sfc'))?.rommRomId, 1);
    });

    test('leaves a link that names another game by now', () async {
      await link('Zelda.sfc', 3);

      final moved = await RommSaveMapRepository.repointAutomaticLink(
        romname: 'Zelda.sfc',
        systemFolder: 'snes',
        fromRomId: 1,
        toRomId: 2,
      );

      expect(moved, isFalse);
      expect((await mapping('Zelda.sfc'))?.rommRomId, 3);
    });

    test('finds a row stored under the short name', () async {
      await link('Zelda', 1);

      final moved = await RommSaveMapRepository.repointAutomaticLink(
        romname: 'Zelda.sfc',
        systemFolder: 'snes',
        fromRomId: 1,
        toRomId: 2,
      );

      expect(moved, isTrue);
      expect((await mapping('Zelda'))?.rommRomId, 2);
    });
  });

  group('removeAutomaticLink', () {
    test('removes an automatic link to the gone game', () async {
      await link('Zelda.sfc', 1);

      expect(
        await RommSaveMapRepository.removeAutomaticLink(
          romname: 'Zelda.sfc',
          systemFolder: 'snes',
          romId: 1,
        ),
        isTrue,
      );
      expect(await mapping('Zelda.sfc'), isNull);
    });

    test('leaves a link picked by hand', () async {
      await link('Zelda.sfc', 1, source: RommLinkSource.manual);

      expect(
        await RommSaveMapRepository.removeAutomaticLink(
          romname: 'Zelda.sfc',
          systemFolder: 'snes',
          romId: 1,
        ),
        isFalse,
      );
      expect((await mapping('Zelda.sfc'))?.rommRomId, 1);
    });

    test('leaves a link that names another game by now', () async {
      await link('Zelda.sfc', 3);

      expect(
        await RommSaveMapRepository.removeAutomaticLink(
          romname: 'Zelda.sfc',
          systemFolder: 'snes',
          romId: 1,
        ),
        isFalse,
      );
      expect((await mapping('Zelda.sfc'))?.rommRomId, 3);
    });
  });

  group('queued play sessions', () {
    Future<void> queue(int romId, String romPath, int hour) =>
        RommPlaytimeRepository.enqueueSession(
          rommRomId: romId,
          romPath: romPath,
          startTime: DateTime.utc(2026, 12, 1, hour),
          endTime: DateTime.utc(2026, 12, 1, hour, 30),
          durationMs: 1800000,
        );

    Future<List<(int, String)>> queued() async => [
      for (final row in await RommPlaytimeRepository.pendingSessions())
        (int.parse(row['romm_rom_id'].toString()), row['rom_path'].toString()),
    ];

    test('queuedRomIds names each queued game id once, but those it is '
        'told to leave out', () async {
      await queue(1, '/roms/snes/Zelda.sfc', 10);
      await queue(1, '/roms/snes/Zelda.sfc', 11);
      await queue(3, '/roms/snes/Mario.sfc', 12);
      await queue(5, '/roms/snes/Contra.sfc', 13);

      expect(await RommPlaytimeRepository.queuedRomIds(exclude: {5}), {1, 3});
    });

    test('pendingSessions leaves out the ids it is told to', () async {
      await queue(1, '/roms/snes/Zelda.sfc', 10);
      await queue(3, '/roms/snes/Mario.sfc', 11);

      final rows = await RommPlaytimeRepository.pendingSessions(
        excludeRomIds: {1},
      );

      expect([for (final r in rows) r['romm_rom_id']], [3]);
    });

    test('retargetSessions moves only that game\'s sessions of those '
        'ids', () async {
      await queue(1, '/roms/snes/Zelda.sfc', 10);
      await queue(1, '/roms/snes/Zelda (Rev 1).sfc', 11);
      await queue(3, '/roms/snes/Zelda.sfc', 12);

      final moved = await RommPlaytimeRepository.retargetSessions(
        fromRomIds: {1},
        romPath: '/roms/snes/Zelda.sfc',
        toRomId: 2,
      );

      expect(moved, 1);
      expect(await queued(), [
        (2, '/roms/snes/Zelda.sfc'),
        (1, '/roms/snes/Zelda (Rev 1).sfc'),
        (3, '/roms/snes/Zelda.sfc'),
      ]);
    });

    test('retargetSessions folds a session already queued under the new '
        'id', () async {
      await queue(1, '/roms/snes/Zelda.sfc', 10);
      await queue(2, '/roms/snes/Zelda.sfc', 10);

      await RommPlaytimeRepository.retargetSessions(
        fromRomIds: {1},
        romPath: '/roms/snes/Zelda.sfc',
        toRomId: 2,
      );

      expect([for (final s in await queued()) s.$1], [2]);
    });
  });
}
