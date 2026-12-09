import 'package:flutter/foundation.dart';

import '../models/play_statistics.dart';
import '../repositories/play_statistics_repository.dart';
import '../services/game/game_session_manager.dart';

class PlayStatisticsProvider extends ChangeNotifier {
  PlayStatistics _statistics = PlayStatistics.empty;
  bool _isLoading = false;

  PlayStatistics get statistics => _statistics;
  bool get isLoading => _isLoading;

  Future<void> load() async {
    if (_isLoading) return;
    _isLoading = true;
    notifyListeners();
    try {
      _statistics = await PlayStatisticsRepository.weekly();
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  void watchSessions() {
    GameSessionManager.addSessionEndListener(_onSessionEnded);
  }

  void _onSessionEnded() => load();

  @override
  void dispose() {
    GameSessionManager.removeSessionEndListener(_onSessionEnded);
    super.dispose();
  }
}
