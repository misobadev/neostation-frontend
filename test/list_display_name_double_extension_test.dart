import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/database_game_model.dart';
import 'package:neostation/services/game/game_list_service.dart';

/// HakuX's converted Xbox images are named `Game.xiso.iso`; once the scan keeps
/// that file (issue #661), its unscraped name must not read "Game .xiso".
void main() {
  String name(String filename, Set<String> extensions) =>
      GameListService.listDisplayName(
        DatabaseGameModel(filename: filename, romPath: '/roms/xbox/$filename'),
        const {},
        extensions,
      );

  const xbox = {'xiso', 'iso'};

  test('hides both parts of a double system extension', () {
    expect(
      name('Grand Theft Auto III (USA).xiso.iso', xbox),
      'Grand Theft Auto III',
    );
  });

  test('a plain iso is unchanged', () {
    expect(name('Halo 2 (USA, Europe).iso', xbox), 'Halo 2');
  });

  test('a dotted name keeps its dots when they are not formats', () {
    expect(name('Dr. Mario.v1.iso', xbox), 'Dr. Mario.v1');
  });

  test('only the system formats are stripped', () {
    expect(name('Game.xiso.iso', {'iso'}), 'Game.xiso');
  });
}
