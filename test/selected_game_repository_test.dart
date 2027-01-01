import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/repositories/selected_game_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('returns null before a system has a remembered game', () async {
    expect(await SelectedGameRepository.read('playstation'), isNull);
  });

  test('remembers games independently per system', () async {
    await SelectedGameRepository.write(
      'playstation',
      '/roms/playstation/Crash.chd',
    );
    await SelectedGameRepository.write('n64', '/roms/n64/Mario 64.z64');

    expect(
      await SelectedGameRepository.read('playstation'),
      '/roms/playstation/Crash.chd',
    );
    expect(await SelectedGameRepository.read('n64'), '/roms/n64/Mario 64.z64');
  });

  test('replaces an existing selection with the latest ROM path', () async {
    await SelectedGameRepository.write('playstation', '/roms/Old.chd');
    await SelectedGameRepository.write('playstation', '/roms/New.chd');

    expect(await SelectedGameRepository.read('playstation'), '/roms/New.chd');
  });
}
