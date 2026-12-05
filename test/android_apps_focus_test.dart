import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/screens/game_screen/android_apps/android_apps_grid.dart';

/// The Android board reloads whenever it opens or the app resumes, and after
/// an app is hidden or restored. The cursor has to stay on the app the user
/// was on, not on whatever slid into its index.
void main() {
  GameModel app(String package) => GameModel(
    romname: package,
    realname: package,
    name: package,
    descriptions: const {},
    year: '',
    developer: '',
    publisher: '',
    genre: '',
    players: '',
    rating: 0,
    romPath: package,
  );

  final apps = [app('a'), app('b'), app('c')];

  test('follows the focused app when one is added ahead of it', () {
    final reloaded = [app('0'), ...apps];

    expect(androidAppsFocusIndex(reloaded, 'b', 1), 2);
  });

  test('stays near the old index when the focused app is gone', () {
    final reloaded = [app('a'), app('c')];

    expect(androidAppsFocusIndex(reloaded, 'b', 1), 1);
    expect(androidAppsFocusIndex([app('a')], 'c', 2), 0);
  });

  test('an empty list focuses the first slot', () {
    expect(androidAppsFocusIndex(const [], 'b', 4), 0);
  });

  group('a reload keeps the apps marked as games this visit', () {
    test('puts a marked app back where it was, so its undo still works', () {
      // b was marked: the database list leaves it out.
      final kept = keepMarkedAndroidApps(
        previous: apps,
        loaded: [app('a'), app('c')],
        marked: {'b'},
      );

      expect(kept.map((a) => a.romPath), ['a', 'b', 'c']);
      // So the focus stays on it rather than sliding onto c.
      expect(androidAppsFocusIndex(kept, 'b', 1), 1);
    });

    test('keeps it after the app it followed when one is installed ahead', () {
      final kept = keepMarkedAndroidApps(
        previous: apps,
        loaded: [app('0'), app('a'), app('c')],
        marked: {'b'},
      );

      expect(kept.map((a) => a.romPath), ['0', 'a', 'b', 'c']);
    });

    test('puts a marked first app first, and keeps two in order', () {
      final kept = keepMarkedAndroidApps(
        previous: apps,
        loaded: [app('b')],
        marked: {'a', 'c'},
      );

      expect(kept.map((a) => a.romPath), ['a', 'b', 'c']);
    });

    test('a list with nothing marked is returned as loaded', () {
      final loaded = [app('a')];

      expect(
        keepMarkedAndroidApps(previous: apps, loaded: loaded, marked: {}),
        same(loaded),
      );
    });
  });
}
