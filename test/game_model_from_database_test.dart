import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/database_game_model.dart';
import 'package:neostation/models/game_model.dart';

// NEO-300: a game built from a library row (Last Played, search, discovery,
// RomM's upload sweep) carries the same name as the game lists, the ROM's file
// name with its extension. It used to carry the name cut at its last dot, so
// save sync looked "Super Mario Bros. 3" up as "Super Mario Bros" and keyed the
// game's status where the list never read it.
void main() {
  GameModel fromRow(String filename) => GameModel.fromDatabaseModel(
    DatabaseGameModel.fromJson({'filename': filename}),
  );

  test('the name is the file name, extension included', () {
    expect(fromRow('Zelda.nes').romname, 'Zelda.nes');
  });

  test('dots inside the title are kept', () {
    expect(
      fromRow('Super Mario Bros. 3.nes').romname,
      'Super Mario Bros. 3.nes',
    );
    expect(fromRow('F-Zero X v1.1.z64').romname, 'F-Zero X v1.1.z64');
  });

  test('an Android app keeps its whole package name', () {
    expect(fromRow('com.android.chrome').romname, 'com.android.chrome');
  });

  test('the game equals the same game from a list', () {
    final fromList = fromRow('Zelda.nes').copyWith(romname: 'Zelda.nes');
    expect(fromRow('Zelda.nes'), fromList);
  });
}
