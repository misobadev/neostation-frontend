class PlayDay {
  final DateTime date;
  final int durationSeconds;
  final int sessionCount;
  final List<RecentPlaySession> sessions;

  const PlayDay({
    required this.date,
    required this.durationSeconds,
    required this.sessionCount,
    this.sessions = const [],
  });
}

class GamePlaySummary {
  final String romPath;
  final String gameName;
  final String systemFolder;
  final String systemName;
  final int durationSeconds;
  final int sessionCount;

  const GamePlaySummary({
    required this.romPath,
    required this.gameName,
    required this.systemFolder,
    required this.systemName,
    required this.durationSeconds,
    required this.sessionCount,
  });
}

class PlatformPlaySummary {
  final String systemFolder;
  final String systemName;
  final int durationSeconds;
  final int gamesPlayed;
  final int sessionCount;

  const PlatformPlaySummary({
    required this.systemFolder,
    required this.systemName,
    required this.durationSeconds,
    required this.gamesPlayed,
    required this.sessionCount,
  });
}

class RecentPlaySession {
  final String sessionId;
  final String romPath;
  final String gameName;
  final String systemFolder;
  final String systemName;
  final DateTime startedAt;
  final DateTime endedAt;
  final int durationSeconds;

  const RecentPlaySession({
    required this.sessionId,
    required this.romPath,
    required this.gameName,
    required this.systemFolder,
    required this.systemName,
    required this.startedAt,
    required this.endedAt,
    required this.durationSeconds,
  });
}

class PlayStatistics {
  final int rangeDays;
  final List<PlayDay> days;
  final List<GamePlaySummary> topGames;
  final List<PlatformPlaySummary> platforms;
  final List<RecentPlaySession> recentSessions;
  final int totalSeconds;
  final int gamesPlayed;
  final int sessionCount;
  final int averageSessionSeconds;
  final int previousTotalSeconds;
  final int activeStreakDays;

  const PlayStatistics({
    required this.rangeDays,
    required this.days,
    required this.topGames,
    required this.platforms,
    required this.recentSessions,
    required this.totalSeconds,
    required this.gamesPlayed,
    required this.sessionCount,
    required this.averageSessionSeconds,
    required this.previousTotalSeconds,
    required this.activeStreakDays,
  });

  static const empty = PlayStatistics(
    rangeDays: 7,
    days: [],
    topGames: [],
    platforms: [],
    recentSessions: [],
    totalSeconds: 0,
    gamesPlayed: 0,
    sessionCount: 0,
    averageSessionSeconds: 0,
    previousTotalSeconds: 0,
    activeStreakDays: 0,
  );
}
