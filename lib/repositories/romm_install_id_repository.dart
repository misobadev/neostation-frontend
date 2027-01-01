import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/logger_service.dart';

/// The random id this install tells itself apart by when it registers with a
/// RomM server as a device. Made once and kept in preferences; it says
/// nothing about the player or the machine.
class RommInstallIdRepository {
  RommInstallIdRepository._();

  static final _log = LoggerService.instance;

  static const String _pref = 'romm_install_id';

  /// 128 bits, in hex.
  static final RegExp _shape = RegExp(r'^[0-9a-f]{32}$');

  /// The read (or the making) in flight, which every caller meanwhile shares.
  static Future<String?>? _reading;

  /// This install's id, made and stored the first time. Null (logged) when it
  /// can't be read or stored: an id that isn't kept would be a new device at
  /// every start.
  static Future<String?> getOrCreate() =>
      _reading ??= _getOrCreate().whenComplete(() => _reading = null);

  static Future<String?> _getOrCreate() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(_pref);
      if (stored != null && _shape.hasMatch(stored)) return stored;
      final made = _newId();
      try {
        if (await prefs.setString(_pref, made)) return made;
        _log.w('The preferences did not keep the RomM install id');
      } catch (e) {
        // The type only, here and below: an unreadable preferences file is
        // quoted in its error.
        _log.w('Could not store the RomM install id: ${e.runtimeType}');
      }
      // The preferences keep a value they failed to write in memory, where the
      // next call would read it as stored.
      await prefs.remove(_pref);
    } catch (e) {
      _log.w('Could not read the RomM install id: ${e.runtimeType}');
    }
    return null;
  }

  static String _newId() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }
}
