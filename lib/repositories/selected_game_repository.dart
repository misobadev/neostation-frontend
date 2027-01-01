import 'package:shared_preferences/shared_preferences.dart';

/// Persists the last selected ROM for each browsable system.
class SelectedGameRepository {
  SelectedGameRepository._();

  static const String _keyPrefix = 'selected_game_rom_path:';

  static String _key(String systemFolderName) => '$_keyPrefix$systemFolderName';

  static Future<String?> read(String systemFolderName) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_key(systemFolderName));
  }

  static Future<void> write(String systemFolderName, String romPath) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key(systemFolderName), romPath);
  }
}
