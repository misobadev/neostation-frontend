import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/game_launch_manager.dart';

/// On Android, NeoStation coming back to the front before the emulator is
/// known to run means the emulator failed: the session then ends as soon as
/// it starts. Not while the player is being asked something, when no emulator
/// was started yet.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final manager = GameLaunchManager();
  void resume() =>
      manager.didChangeAppLifecycleState(AppLifecycleState.resumed);

  setUp(() async {
    GameLaunchManager.debugAndroidOverride = true;
    await manager.beginSession();
  });

  tearDown(() {
    manager.onDialogDisposed();
    GameLaunchManager.debugAndroidOverride = null;
  });

  test('a resume during the question doesn\'t end the session', () {
    manager.questionOpened('question');
    resume();
    manager.questionClosed('question');
    manager.onGameStarted();
    expect(manager.phase, GameLaunchPhase.playing);
  });

  test('a question closing leaves a newer one open', () {
    manager
      ..questionOpened('older')
      ..questionOpened('newer')
      ..questionClosed('older');
    resume();
    manager
      ..questionClosed('newer')
      ..onGameStarted();
    expect(manager.phase, GameLaunchPhase.playing);
  });

  test('a resume without a question ends it', () {
    resume();
    manager.onGameStarted();
    expect(manager.phase, GameLaunchPhase.syncing);
  });

  test('a resume before or after the question still ends it', () async {
    resume();
    manager
      ..questionOpened('question')
      ..questionClosed('question')
      ..onGameStarted();
    expect(manager.phase, GameLaunchPhase.syncing);

    manager.onDialogDisposed();
    await manager.beginSession();
    manager
      ..questionOpened('question')
      ..questionClosed('question');
    resume();
    manager.onGameStarted();
    expect(manager.phase, GameLaunchPhase.syncing);
  });

  test('a session that ended with its question open leaves nothing to the '
      'next', () async {
    manager
      ..questionOpened('question')
      ..onDialogDisposed();
    await manager.beginSession();
    resume();
    manager.onGameStarted();
    expect(manager.phase, GameLaunchPhase.syncing);
  });
}
