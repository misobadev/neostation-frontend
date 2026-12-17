import 'package:neostation/services/logger_service.dart';

import '../data/datasources/sqlite_service.dart';
import '../models/play_statistics.dart';

class PlayStatisticsRepository {
  PlayStatisticsRepository._();

  static final _log = LoggerService.instance;

  static Future<void> addPlaytime({
    required String sessionId,
    required String romPath,
    required String gameName,
    required String systemFolder,
    required String systemName,
    required DateTime startedAt,
    required DateTime recordedAt,
    required int durationMs,
  }) async {
    if (durationMs <= 0) return;
    final db = await SqliteService.getDatabase();
    final localDate = _dayKey(recordedAt.toLocal());
    await db.rawInsert(
      '''
      INSERT INTO app_play_sessions (
        session_id, local_day, rom_path, game_name, system_folder,
        system_name, started_at, ended_at, duration_ms
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(session_id, local_day) DO UPDATE SET
        ended_at = excluded.ended_at,
        duration_ms = app_play_sessions.duration_ms + excluded.duration_ms
      ''',
      [
        sessionId,
        localDate,
        romPath,
        gameName,
        systemFolder,
        systemName,
        startedAt.toUtc().toIso8601String(),
        recordedAt.toUtc().toIso8601String(),
        durationMs,
      ],
    );
  }

  static Future<PlayStatistics> range({
    required int days,
    DateTime? today,
  }) async {
    final reference = (today ?? DateTime.now()).toLocal();
    final endDay = DateTime(reference.year, reference.month, reference.day);
    final startDay = DateTime(
      endDay.year,
      endDay.month,
      endDay.day - (days - 1),
    );
    final previousStart = DateTime(
      startDay.year,
      startDay.month,
      startDay.day - days,
    );
    try {
      final db = await SqliteService.getDatabase();
      final rows = await db.rawQuery(
        '''
        SELECT session_id, local_day, rom_path, game_name, system_folder,
               system_name, started_at, ended_at, duration_ms
        FROM app_play_sessions
        WHERE local_day BETWEEN ? AND ?
        ORDER BY ended_at DESC
        ''',
        [_dayKey(previousStart), _dayKey(endDay)],
      );
      final previousRows = rows.where((row) {
        final day = row['local_day']?.toString() ?? '';
        return day.compareTo(_dayKey(startDay)) < 0;
      }).toList();
      final currentRows = rows.where((row) {
        final day = row['local_day']?.toString() ?? '';
        return day.compareTo(_dayKey(startDay)) >= 0;
      }).toList();
      final current = aggregateRows(currentRows, startDay, dayCount: days);
      final previous = aggregateRows(
        previousRows,
        previousStart,
        dayCount: days,
      );
      var streak = 0;
      for (final day in current.days.reversed) {
        if (day.durationSeconds <= 0) break;
        streak++;
      }
      return PlayStatistics(
        rangeDays: current.rangeDays,
        days: current.days,
        topGames: current.topGames,
        platforms: current.platforms,
        recentSessions: current.recentSessions,
        totalSeconds: current.totalSeconds,
        gamesPlayed: current.gamesPlayed,
        sessionCount: current.sessionCount,
        averageSessionSeconds: current.averageSessionSeconds,
        previousTotalSeconds: previous.totalSeconds,
        activeStreakDays: streak,
      );
    } catch (error, stackTrace) {
      _log.e(
        'Could not load weekly play statistics: $error',
        stackTrace: stackTrace,
      );
      return PlayStatistics.empty;
    }
  }

  static PlayStatistics aggregateRows(
    List<Map<String, Object?>> rows,
    DateTime startDay, {
    int dayCount = 7,
  }) {
    final byDay = <String, int>{};
    final sessionsByDay = <String, Set<String>>{};
    final byGame = <String, _GameAggregate>{};
    final byPlatform = <String, _PlatformAggregate>{};
    final bySession = <String, _SessionAggregate>{};
    final sessionsByDaySegments = <String, List<RecentPlaySession>>{};

    for (final row in rows) {
      final sessionId = row['session_id']?.toString() ?? '';
      final romPath = row['rom_path']?.toString() ?? '';
      final gameName = row['game_name']?.toString() ?? romPath;
      final systemFolder = row['system_folder']?.toString() ?? '';
      final systemName = row['system_name']?.toString() ?? systemFolder;
      final day = row['local_day']?.toString() ?? '';
      final durationMs =
          int.tryParse(row['duration_ms']?.toString() ?? '0') ?? 0;
      final startedAt = DateTime.tryParse(row['started_at']?.toString() ?? '')
          ?.toLocal();
      final endedAt = DateTime.tryParse(row['ended_at']?.toString() ?? '')
          ?.toLocal();
      if (sessionId.isEmpty ||
          romPath.isEmpty ||
          durationMs <= 0 ||
          startedAt == null ||
          endedAt == null) {
        continue;
      }

      byDay.update(
        day,
        (value) => value + durationMs,
        ifAbsent: () => durationMs,
      );
      sessionsByDay.putIfAbsent(day, () => {}).add(sessionId);
      sessionsByDaySegments
          .putIfAbsent(day, () => [])
          .add(
            RecentPlaySession(
              sessionId: sessionId,
              romPath: romPath,
              gameName: gameName,
              systemFolder: systemFolder,
              systemName: systemName,
              startedAt: startedAt,
              endedAt: endedAt,
              durationSeconds: durationMs ~/ 1000,
            ),
          );

      final game = byGame.putIfAbsent(
        romPath,
        () => _GameAggregate(
          romPath: romPath,
          gameName: gameName,
          systemFolder: systemFolder,
          systemName: systemName,
        ),
      );
      game.durationMs += durationMs;
      game.sessions.add(sessionId);

      final platform = byPlatform.putIfAbsent(
        systemFolder,
        () => _PlatformAggregate(
          systemFolder: systemFolder,
          systemName: systemName,
        ),
      );
      platform.durationMs += durationMs;
      platform.games.add(romPath);
      platform.sessions.add(sessionId);

      final session = bySession.putIfAbsent(
        sessionId,
        () => _SessionAggregate(
          sessionId: sessionId,
          romPath: romPath,
          gameName: gameName,
          systemFolder: systemFolder,
          systemName: systemName,
          startedAt: startedAt,
          endedAt: endedAt,
        ),
      );
      session.durationMs += durationMs;
      if (startedAt.isBefore(session.startedAt)) {
        session.startedAt = startedAt;
      }
      if (endedAt.isAfter(session.endedAt)) {
        session.endedAt = endedAt;
      }
    }

    final days = List.generate(dayCount, (index) {
      final date = DateTime(
        startDay.year,
        startDay.month,
        startDay.day + index,
      );
      final key = _dayKey(date);
      return PlayDay(
        date: date,
        durationSeconds: (byDay[key] ?? 0) ~/ 1000,
        sessionCount: sessionsByDay[key]?.length ?? 0,
        sessions: sessionsByDaySegments[key] ?? const [],
      );
    });
    final topGames =
        byGame.values
            .map(
              (game) => GamePlaySummary(
                romPath: game.romPath,
                gameName: game.gameName,
                systemFolder: game.systemFolder,
                systemName: game.systemName,
                durationSeconds: game.durationMs ~/ 1000,
                sessionCount: game.sessions.length,
              ),
            )
            .toList()
          ..sort((a, b) => b.durationSeconds.compareTo(a.durationSeconds));
    final recentSessions =
        bySession.values
            .map(
              (session) => RecentPlaySession(
                sessionId: session.sessionId,
                romPath: session.romPath,
                gameName: session.gameName,
                systemFolder: session.systemFolder,
                systemName: session.systemName,
                startedAt: session.startedAt,
                endedAt: session.endedAt,
                durationSeconds: session.durationMs ~/ 1000,
              ),
            )
            .toList()
          ..sort((a, b) => b.endedAt.compareTo(a.endedAt));
    final platforms =
        byPlatform.values
            .map(
              (platform) => PlatformPlaySummary(
                systemFolder: platform.systemFolder,
                systemName: platform.systemName,
                durationSeconds: platform.durationMs ~/ 1000,
                gamesPlayed: platform.games.length,
                sessionCount: platform.sessions.length,
              ),
            )
            .toList()
          ..sort((a, b) => b.durationSeconds.compareTo(a.durationSeconds));
    final totalMs = bySession.values.fold<int>(
      0,
      (total, session) => total + session.durationMs,
    );

    return PlayStatistics(
      rangeDays: dayCount,
      days: days,
      topGames: topGames.take(10).toList(),
      platforms: platforms,
      recentSessions: recentSessions,
      totalSeconds: totalMs ~/ 1000,
      gamesPlayed: byGame.length,
      sessionCount: bySession.length,
      averageSessionSeconds: bySession.isEmpty
          ? 0
          : totalMs ~/ 1000 ~/ bySession.length,
      previousTotalSeconds: 0,
      activeStreakDays: 0,
    );
  }

  static String _dayKey(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  static Future<void> reconcileSession({
    required String sessionId,
    required String romPath,
    required String gameName,
    required String systemFolder,
    required String systemName,
    required DateTime startedAt,
    required DateTime recordedAt,
    required int totalDurationMs,
  }) async {
    final db = await SqliteService.getDatabase();
    final existing = await db.rawQuery(
      'SELECT COALESCE(SUM(duration_ms), 0) AS duration '
      'FROM app_play_sessions WHERE session_id = ?',
      [sessionId],
    );
    final recorded =
        int.tryParse(existing.first['duration']?.toString() ?? '0') ?? 0;
    final missing = totalDurationMs - recorded;
    if (missing <= 0) return;
    await addPlaytime(
      sessionId: sessionId,
      romPath: romPath,
      gameName: gameName,
      systemFolder: systemFolder,
      systemName: systemName,
      startedAt: startedAt,
      recordedAt: recordedAt,
      durationMs: missing,
    );
  }
}

class _GameAggregate {
  final String romPath;
  final String gameName;
  final String systemFolder;
  final String systemName;
  final Set<String> sessions = {};
  int durationMs = 0;

  _GameAggregate({
    required this.romPath,
    required this.gameName,
    required this.systemFolder,
    required this.systemName,
  });
}

class _SessionAggregate {
  final String sessionId;
  final String romPath;
  final String gameName;
  final String systemFolder;
  final String systemName;
  DateTime startedAt;
  DateTime endedAt;
  int durationMs = 0;

  _SessionAggregate({
    required this.sessionId,
    required this.romPath,
    required this.gameName,
    required this.systemFolder,
    required this.systemName,
    required this.startedAt,
    required this.endedAt,
  });
}

class _PlatformAggregate {
  final String systemFolder;
  final String systemName;
  final Set<String> games = {};
  final Set<String> sessions = {};
  int durationMs = 0;

  _PlatformAggregate({required this.systemFolder, required this.systemName});
}
