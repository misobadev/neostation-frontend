import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/play_statistics.dart';
import '../repositories/play_statistics_repository.dart';
import '../services/game/game_session_manager.dart';

class PlayStatisticsProvider extends ChangeNotifier {
  PlayStatistics _statistics = PlayStatistics.empty;
  bool _isLoading = false;
  bool _reloadPending = false;
  int _rangeDays = 7;

  PlayStatistics get statistics => _statistics;
  bool get isLoading => _isLoading;
  int get rangeDays => _rangeDays;
  static const _rangeKey = 'statistics_range_days';

  Future<void> load() async {
    _reloadPending = true;
    if (_isLoading) return;
    _isLoading = true;
    notifyListeners();
    try {
      do {
        _reloadPending = false;
        final requestedDays = _rangeDays;
        final statistics = await PlayStatisticsRepository.range(
          days: requestedDays,
        );
        if (requestedDays == _rangeDays) {
          _statistics = statistics;
        } else {
          _reloadPending = true;
        }
      } while (_reloadPending);
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> setRangeDays(int days) async {
    if (_rangeDays == days || (days != 7 && days != 30)) return;
    _rangeDays = days;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_rangeKey, days);
    await load();
  }

  Future<void> restoreRange() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getInt(_rangeKey);
    if (saved == 7 || saved == 30) _rangeDays = saved!;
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
