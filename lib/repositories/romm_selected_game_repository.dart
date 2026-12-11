import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Persists the last selected remote ROM for each RomM account and source.
class RommSelectedGameRepository {
  RommSelectedGameRepository._();

  static const String _keyPrefix = 'romm_selected_game:';
  static const String _enabledKey = 'romm_remember_selected_game';

  static String _key(String owner, String source) {
    final encoded = base64Url
        .encode(utf8.encode('$owner\n$source'))
        .replaceAll('=', '');
    return '$_keyPrefix$encoded';
  }

  static Future<int?> read(String owner, String source) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_key(owner, source));
  }

  static Future<void> write(String owner, String source, int romId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_key(owner, source), romId);
  }

  static Future<void> remove(String owner, String source) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key(owner, source));
  }

  static Future<bool> isRememberingEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_enabledKey) ?? true;
  }

  static Future<void> setRememberingEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
  }
}
