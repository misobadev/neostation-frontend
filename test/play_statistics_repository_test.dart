import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/repositories/play_statistics_repository.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:neostation/data/datasources/sqlite_service.dart';

void main() {
  test('aggregates a week, games, and sessions from durable rows', () {
    final monday = DateTime(2026, 12, 7);
    final stats = PlayStatisticsRepository.aggregateRows([
      {
        'session_id': 's1',
        'local_day': '2026-12-07',
        'rom_path': '/roms/psx/Crash.chd',
        'game_name': 'Crash Bandicoot',
        'system_folder': 'psx',
        'system_name': 'PlayStation',
        'started_at': DateTime(2026, 12, 7, 23, 55).toIso8601String(),
        'ended_at': DateTime(2026, 12, 7, 23, 59).toIso8601String(),
        'duration_ms': 240000,
      },
      {
        'session_id': 's1',
        'local_day': '2026-12-08',
        'rom_path': '/roms/psx/Crash.chd',
        'game_name': 'Crash Bandicoot',
        'system_folder': 'psx',
        'system_name': 'PlayStation',
        'started_at': DateTime(2026, 12, 8).toIso8601String(),
        'ended_at': DateTime(2026, 12, 8, 0, 10).toIso8601String(),
        'duration_ms': 600000,
      },
      {
        'session_id': 's2',
        'local_day': '2026-12-08',
        'rom_path': '/roms/n64/Mario.z64',
        'game_name': 'Mario 64',
        'system_folder': 'n64',
        'system_name': 'Nintendo 64',
        'started_at': DateTime(2026, 12, 8, 12).toIso8601String(),
        'ended_at': DateTime(2026, 12, 8, 12, 5).toIso8601String(),
        'duration_ms': 300000,
      },
    ], monday);

    expect(stats.totalSeconds, 1140);
    expect(stats.gamesPlayed, 2);
    expect(stats.sessionCount, 2);
    expect(stats.averageSessionSeconds, 570);
    expect(stats.days.map((day) => day.durationSeconds), [
      240,
      900,
      0,
      0,
      0,
      0,
      0,
    ]);
    expect(stats.days.map((day) => day.sessionCount), [1, 2, 0, 0, 0, 0, 0]);
    expect(stats.topGames.first.gameName, 'Crash Bandicoot');
    expect(stats.topGames.first.sessionCount, 1);
    expect(stats.platforms.first.systemName, 'PlayStation');
    expect(stats.platforms.first.durationSeconds, 840);
    expect(stats.platforms.first.gamesPlayed, 1);
    expect(stats.recentSessions.first.gameName, 'Mario 64');
  });

  test('returns an empty seven-day series when no sessions exist', () {
    final stats = PlayStatisticsRepository.aggregateRows(
      const [],
      DateTime(2026, 12, 7),
    );

    expect(stats.days, hasLength(7));
    expect(stats.totalSeconds, 0);
    expect(stats.topGames, isEmpty);
    expect(stats.recentSessions, isEmpty);
  });

  test('supports a 30 day range', () {
    final stats = PlayStatisticsRepository.aggregateRows(
      const [],
      DateTime(2026, 11, 10),
      dayCount: 30,
    );

    expect(stats.rangeDays, 30);
    expect(stats.days, hasLength(30));
  });

  test('keeps per-day session segments for midnight drill-down', () {
    final stats = PlayStatisticsRepository.aggregateRows([
      {
        'session_id': 'cross-midnight',
        'local_day': '2026-12-10',
        'rom_path': '/roms/game.iso',
        'game_name': 'Game',
        'system_folder': 'ps2',
        'system_name': 'PlayStation 2',
        'started_at': DateTime(2026, 12, 10, 23, 30).toIso8601String(),
        'ended_at': DateTime(2026, 12, 10, 23, 59).toIso8601String(),
        'duration_ms': 1800000,
      },
      {
        'session_id': 'cross-midnight',
        'local_day': '2026-12-11',
        'rom_path': '/roms/game.iso',
        'game_name': 'Game',
        'system_folder': 'ps2',
        'system_name': 'PlayStation 2',
        'started_at': DateTime(2026, 12, 11).toIso8601String(),
        'ended_at': DateTime(2026, 12, 11, 0, 30).toIso8601String(),
        'duration_ms': 1800000,
      },
    ], DateTime(2026, 12, 10));

    expect(stats.days[0].sessions.single.durationSeconds, 1800);
    expect(stats.days[1].sessions.single.durationSeconds, 1800);
  });

  test('crash recovery only inserts the missing session duration', () async {
    final db = sqlite.sqlite3.openInMemory();
    SqliteService.setTestingDatabase(DatabaseAdapter(db));
    db.execute(SqliteMigrations.createAppPlaySessionsTableSql);
    addTearDown(() {
      db.close();
      SqliteService.setTestingDatabase(
        DatabaseAdapter(sqlite.sqlite3.openInMemory()),
      );
    });

    final startedAt = DateTime(2026, 12, 10, 12);
    await PlayStatisticsRepository.addPlaytime(
      sessionId: 'recover-me',
      romPath: '/roms/game.iso',
      gameName: 'Game',
      systemFolder: 'ps2',
      systemName: 'PlayStation 2',
      startedAt: startedAt,
      recordedAt: startedAt.add(const Duration(minutes: 1)),
      durationMs: 60000,
    );
    await PlayStatisticsRepository.reconcileSession(
      sessionId: 'recover-me',
      romPath: '/roms/game.iso',
      gameName: 'Game',
      systemFolder: 'ps2',
      systemName: 'PlayStation 2',
      startedAt: startedAt,
      recordedAt: startedAt.add(const Duration(minutes: 2)),
      totalDurationMs: 120000,
    );

    final row = db
        .select('SELECT SUM(duration_ms) AS duration FROM app_play_sessions')
        .single;
    expect(row['duration'], 120000);
  });

  test('keeps current-period comparison and streak independent', () {
    final stats = PlayStatisticsRepository.aggregateRows([
      for (var day = 10; day <= 16; day++)
        {
          'session_id': 'session-$day',
          'local_day': '2026-12-${day.toString().padLeft(2, '0')}',
          'rom_path': '/roms/game.iso',
          'game_name': 'Game',
          'system_folder': 'ps2',
          'system_name': 'PlayStation 2',
          'started_at': DateTime(2026, 12, day).toIso8601String(),
          'ended_at': DateTime(2026, 12, day, 1).toIso8601String(),
          'duration_ms': 60000,
        },
    ], DateTime(2026, 12, 10));

    expect(stats.days.map((day) => day.sessionCount), everyElement(1));
    expect(stats.totalSeconds, 7 * 60);
    expect(stats.previousTotalSeconds, 0);
    expect(stats.activeStreakDays, 0);
  });

  test('caps the most-played ranking at ten games', () {
    final rows = List.generate(12, (index) {
      return {
        'session_id': 'session-$index',
        'local_day': '2026-12-07',
        'rom_path': '/roms/game-$index.iso',
        'game_name': 'Game $index',
        'system_folder': 'psx',
        'system_name': 'PlayStation',
        'started_at': DateTime(2026, 12, 7, index).toIso8601String(),
        'ended_at': DateTime(2026, 12, 7, index + 1).toIso8601String(),
        'duration_ms': (12 - index) * 1000,
      };
    });

    final stats = PlayStatisticsRepository.aggregateRows(
      rows,
      DateTime(2026, 12, 7),
    );

    expect(stats.topGames, hasLength(10));
    expect(stats.topGames.first.gameName, 'Game 0');
    expect(stats.topGames.last.gameName, 'Game 9');
  });
}
