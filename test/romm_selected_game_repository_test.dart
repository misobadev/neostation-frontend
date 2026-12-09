import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/repositories/romm_selected_game_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('returns null before a source has a remembered ROM', () async {
    expect(
      await RommSelectedGameRepository.read(
        'https://romm.example|user',
        'platform:1',
      ),
      isNull,
    );
  });

  test('remembering RomM selection is enabled by default', () async {
    expect(await RommSelectedGameRepository.isRememberingEnabled(), isTrue);
  });

  test('remembering RomM selection can be disabled', () async {
    await RommSelectedGameRepository.setRememberingEnabled(false);

    expect(await RommSelectedGameRepository.isRememberingEnabled(), isFalse);
  });

  test('remembers ROMs independently per source and account', () async {
    const owner = 'https://romm.example|user';
    await RommSelectedGameRepository.write(owner, 'platform:1', 11);
    await RommSelectedGameRepository.write(owner, 'platform:2', 22);
    await RommSelectedGameRepository.write(
      'https://other.example|user',
      'platform:1',
      33,
    );

    expect(await RommSelectedGameRepository.read(owner, 'platform:1'), 11);
    expect(await RommSelectedGameRepository.read(owner, 'platform:2'), 22);
    expect(
      await RommSelectedGameRepository.read(
        'https://other.example|user',
        'platform:1',
      ),
      33,
    );
  });

  test('replaces an existing source selection', () async {
    const owner = 'https://romm.example|user';
    await RommSelectedGameRepository.write(owner, 'collection:favorites', 1);
    await RommSelectedGameRepository.write(owner, 'collection:favorites', 9);

    expect(
      await RommSelectedGameRepository.read(owner, 'collection:favorites'),
      9,
    );
  });

  test('can clear a ROM that no longer exists remotely', () async {
    const owner = 'https://romm.example|user';
    await RommSelectedGameRepository.write(owner, 'platform:1', 11);
    await RommSelectedGameRepository.remove(owner, 'platform:1');

    expect(await RommSelectedGameRepository.read(owner, 'platform:1'), isNull);
  });
}
