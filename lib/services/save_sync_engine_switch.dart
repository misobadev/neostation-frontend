import 'package:flutter/foundation.dart';

import '../models/user.dart';
import '../repositories/save_sync_engine_repository.dart';
import '../repositories/sync_record_repository.dart';
import 'logger_service.dart';

/// Whether this device syncs saves with the save sync engine rather than each
/// provider's own code: one switch for every provider, off by default.
///
/// One-way. Once the engine has run here its record holds things the old code
/// misreads, so nothing turns the switch off, and a switch that was lost (on
/// Android a reinstall loses the preferences while a data folder kept
/// elsewhere survives) is turned on again from the record ([load]).
/// Because it can't be undone, whatever is in doubt reads as off.
class SaveSyncEngineSwitch extends ChangeNotifier {
  SaveSyncEngineSwitch({
    @visibleForTesting Future<bool> Function()? readOn,
    @visibleForTesting Future<bool> Function()? storeOn,
    @visibleForTesting Future<bool> Function()? engineHasRun,
  }) : _readOn = readOn ?? SaveSyncEngineRepository.isOn,
       _storeOn = storeOn ?? SaveSyncEngineRepository.saveOn,
       _engineHasRun = engineHasRun ?? SyncRecordRepository.engineHasRun;

  static final _log = LoggerService.instance;

  /// The switch the app asks. Tests replace it.
  static SaveSyncEngineSwitch instance = SaveSyncEngineSwitch();

  final Future<bool> Function() _readOn;
  final Future<bool> Function() _storeOn;
  final Future<bool> Function() _engineHasRun;

  bool _isOn = false;

  /// Whether the engine is on here. False until [load] or [turnOn] finds or
  /// makes it so; never goes back to false.
  bool get isOn => _isOn;

  /// Reads the stored switch and, when it isn't on, whether the engine has
  /// already run on the database open now; if it has, turns on and stores it.
  ///
  /// Called at start-up, once the setup wizard has finished with a data
  /// folder, and when a database that failed to open at start-up is open
  /// after all, so each call reads again. A stored switch that can't be read
  /// still asks the record; a record that can't be read changes nothing; a
  /// switch turned on from the record that can't be stored is on for this
  /// session, and the next start finds the record again. Never throws, and
  /// calls may overlap.
  Future<void> load() async {
    if (_isOn) return;
    try {
      if (await _readOn()) {
        _set();
        return;
      }
    } catch (e) {
      _log.w('Could not read the save sync engine switch: ${e.runtimeType}');
    }
    if (_isOn) return;
    try {
      if (!await _engineHasRun()) return;
    } catch (e) {
      // No guess: a wrong "on" can't be undone.
      _log.w('Could not tell whether the save sync engine has run here: $e');
      return;
    }
    if (_isOn) return;
    _log.i('The save sync engine has run on this device before: switched on');
    _set();
    try {
      await _storeOn();
    } catch (e) {
      _log.w('Could not store the save sync engine switch: ${e.runtimeType}');
    }
  }

  /// Switches the engine on for good: stored first, then on. False, and still
  /// off, when it can't be stored: a switch lost at the next start would hand
  /// the engine's record back to the old code. Must succeed before the
  /// engine's first write.
  Future<bool> turnOn() async {
    if (_isOn) return true;
    try {
      if (!await _storeOn()) return _isOn;
    } catch (e) {
      _log.e('Could not store the save sync engine switch: ${e.runtimeType}');
      return _isOn;
    }
    _set();
    return true;
  }

  /// Whether [user]'s NeoSync account is marked as using the engine while
  /// this device doesn't. Null with no [user]: nothing is known then.
  ///
  /// The server says only that some device marked the account, not which: it
  /// can be this one, before its switch was lost.
  bool? accountUsesItElsewhere(User? user) =>
      user == null ? null : user.usesSaveSyncEngine && !_isOn;

  void _set() {
    if (_isOn) return;
    _isOn = true;
    notifyListeners();
  }
}
