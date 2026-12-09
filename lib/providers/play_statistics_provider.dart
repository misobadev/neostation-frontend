import 'package:flutter/foundation.dart';

import '../models/play_statistics.dart';
import '../repositories/play_statistics_repository.dart';
import '../services/game/game_session_manager.dart';

class PlayStatisticsProvider extends ChangeNotifier {
  PlayStatistics _statistics = PlayStatistics.empty;
  bool _isLoading = false;
  int _rangeDays = 7;

  PlayStatistics get statistics => _statistics;
  bool get isLoading => _isLoading;
  int get rangeDays => _rangeDays;

  Future<void> load() async {
    if (_isLoading) return;
    _isLoading = true;
    notifyListeners();
    try {
      _statistics = await PlayStatisticsRepository.range(days: _rangeDays);
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> setRangeDays(int days) async {
    if (_rangeDays == days || (days != 7 && days != 30)) return;
    _rangeDays = days;
    await load();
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
