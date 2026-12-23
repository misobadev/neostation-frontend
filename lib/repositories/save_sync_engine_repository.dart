import 'package:shared_preferences/shared_preferences.dart';

import '../services/logger_service.dart';

/// Whether this device uses the save sync engine, kept in preferences: one
/// answer for every sync provider, off until [saveOn].
///
/// One-way: nothing here turns it off, as the sync code from before the
/// engine can misread what the engine records. `SaveSyncEngineSwitch` is what
/// the app asks.
class SaveSyncEngineRepository {
  SaveSyncEngineRepository._();

  static final _log = LoggerService.instance;

  static const String _onPref = 'save_sync_engine_on';

  /// The write in flight, which every caller meanwhile shares.
  static Future<bool>? _saving;

  /// Whether the engine was switched on here. Throws when the preferences
  /// can't be read.
  static Future<bool> isOn() async {
    final prefs = await SharedPreferences.getInstance();
    // The preferences read as on from the start of a write that may yet fail.
    // Last, so none starts between this and the read.
    while (_saving != null) {
      await _saving;
    }
    return prefs.getBool(_onPref) ?? false;
  }

  /// Stores that the engine is on. False (logged) when that can't be stored;
  /// [isOn] then still answers false.
  static Future<bool> saveOn() =>
      _saving ??= _saveOn().whenComplete(() => _saving = null);

  static Future<bool> _saveOn() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_onPref) == true) return true;
      try {
        if (await prefs.setBool(_onPref, true)) return true;
        _log.e('The preferences did not keep that the save sync engine is on');
      } catch (e) {
        // The type only, here and below: an unreadable preferences file is
        // quoted in its error.
        _log.e(
          'Error storing that the save sync engine is on: ${e.runtimeType}',
        );
      }
      // The preferences keep a value they failed to write in memory: it would
      // read as on for the rest of the session, and (on Linux and Windows,
      // whose preferences are one file) be stored after all by the next
      // write of any other setting. The caller was told it isn't on.
      await prefs.remove(_onPref);
    } catch (e) {
      _log.e('Error storing the save sync engine switch: ${e.runtimeType}');
    }
    return false;
  }
}
