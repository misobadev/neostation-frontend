import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/database_game_model.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/my_systems.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/utils/android_app_icon_paths.dart';
import 'package:path/path.dart' as p;

/// Answers like [GameModel.getImagePath]: the art it has, otherwise the
/// default destination, which does not exist.
class _ArtGame extends GameModel {
  final Directory media;
  final Map<String, String> art;

  _ArtGame(this.media, this.art, {String systemFolderName = 'android_games'})
    : super(
        romname: 'com.example.game',
        realname: 'Example',
        name: 'Example',
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '',
        rating: 0,
        systemFolderName: systemFolderName,
      );

  @override
  String getImagePath(
    String systemFolderName,
    String imageType, [
    FileProvider? fileProvider,
  ]) => art[imageType] ?? p.join(media.path, 'android', imageType, 'none.png');
}

void main() {
  late Directory media;

  setUp(() => media = Directory.systemTemp.createTempSync('ns_recent_art_'));
  tearDown(() => media.deleteSync(recursive: true));

  String file(String relative) {
    final f = File(p.join(media.path, relative))..createSync(recursive: true);
    return f.path;
  }

  SystemInfo cardFor(Map<String, String> art) =>
      SystemInfo.fromGameModel(_ArtGame(media, art));

  test('manually assigned box art fills the card', () {
    final box = file('android/box2d/com.example.game.png');

    final card = cardFor({'box2d': box});

    expect(card.customBackgroundPath, box);
    expect(card.customWheelImage, isNull);
  });

  test('missing fanart falls back to the screenshot, not a dead path', () {
    final shot = file('android/screenshots/com.example.game.png');
    final wheel = file('android/wheels/com.example.game.png');

    final card = cardFor({'screenshots': shot, 'wheels': wheel});

    expect(card.customBackgroundPath, shot);
    expect(card.customWheelImage, wheel);
  });

  test('box art sits in front of fanart when there is no wheel', () {
    final fanart = file('android/fanarts/com.example.game.png');
    final box = file('android/box2d/com.example.game.png');

    final card = cardFor({'fanarts': fanart, 'box2d': box});

    expect(card.customBackgroundPath, fanart);
    expect(card.customWheelImage, box);
  });

  test('an app icon is shown in front, never stretched behind', () {
    final icon = file('${AndroidAppIconPaths.folder}/com.example.game.png');

    final card = cardFor({'box2d': icon, 'wheels': icon});

    expect(card.customBackgroundPath, isNull);
    expect(card.customWheelImage, icon);
  });

  test('no art at all leaves both paths empty for the tinted fallback', () {
    final card = cardFor({});

    expect(card.customBackgroundPath, isNull);
    expect(card.customWheelImage, isNull);
  });

  test('isIconPath tells the icon cache from real artwork', () {
    expect(
      AndroidAppIconPaths.isIconPath(
        AndroidAppIconPaths.iconPath(media.path, 'com.example.game'),
      ),
      isTrue,
    );
    expect(
      AndroidAppIconPaths.isIconPath(
        p.join(media.path, 'android', 'box2d', 'com.example.game.png'),
      ),
      isFalse,
    );
  });

  group('romname of a database row', () {
    DatabaseGameModel row(String filename, String folder) => DatabaseGameModel(
      filename: filename,
      romPath: filename,
      systemFolderName: folder,
    );

    test('an Android game keeps its whole package name', () {
      const package = 'io.github.itsretropup.boomdroid';

      expect(row(package, 'android_games').romname, package);
      expect(row(package, 'android').romname, package);
      expect(
        GameModel.fromDatabaseModel(row(package, 'android_games')).romname,
        package,
      );
    });

    test('a ROM still loses its file extension', () {
      expect(row('Mega Man X4 (USA).chd', 'ps1').romname, 'Mega Man X4 (USA)');
    });
  });
}
