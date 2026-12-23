import 'dart:io';

import 'package:test/test.dart';

/// Turning a game's cloud sync on in the Manage tab syncs its saves with no
/// launch: the provider's pre-launch sync, given no deadline (a deadline
/// means a launch, which allows other writes), and nothing that could ask the
/// player (`syncWithoutLaunch`, tested in `test/launch_sync_test.dart`).
void main() {
  final manageTab = File(
    'lib/screens/game_screen/game_settings_dialog/'
    'game_settings_manage_tab.dart',
  ).readAsStringSync();

  test('the Manage tab syncs the game it updated, with no deadline', () {
    expect(
      'await syncWithoutLaunch(updatedGame, syncProvider);'.allMatches(
        manageTab,
      ),
      hasLength(1),
    );
    expect(manageTab, isNot(contains('syncGameSavesBeforeLaunch')));
    expect(manageTab, isNot(contains('OpenGameReturn')));
    expect(manageTab, isNot(contains('LaunchPass')));
  });

  // The recent games' screen may be gone when the game closes: its context
  // finds no provider then, and the lists were not refreshed.
  for (final name in ['my_systems_grid', 'my_systems_carousel']) {
    test('$name refreshes with the provider read before the launch', () {
      final source = File(
        'lib/screens/systems_screen/my_systems_section/$name.dart',
      ).readAsStringSync();
      final launch = source.indexOf('await launchGameWithDialog(');
      final read = source.indexOf(
        'final databaseProvider = context.read<SqliteDatabaseProvider>();',
      );
      expect(read, isNonNegative);
      expect(read, lessThan(launch));
      final start = source.indexOf('onGameClosed: () {', launch);
      final closed = source.substring(
        start,
        source.indexOf('onLaunchFailed:', start),
      );
      expect(closed, contains('databaseProvider.refresh();'));
      expect(closed, isNot(contains('context')));
    });
  }
}
