import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/secondary_display_state.dart';
import 'package:neostation/providers/retro_achievements_provider.dart';
import 'package:neostation/services/retro_achievements_resolver.dart';
import 'package:neostation/services/secondary_achievements_controller.dart';

/// A launch pushes its game to the second screen without being waited for. A
/// launch that ends early (cancelled, or failed at once) stops the push that
/// is still in flight: nothing more reaches the screen, and no poll starts.

const _game = GameModel(
  romname: 'game.sfc',
  realname: 'Game',
  name: 'Game',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
);

const _snapshot = SecondaryAchievementsSnapshot(
  gameId: 1,
  gameTitle: 'Game',
  achievements: [],
  earned: 0,
  total: 0,
  points: 0,
  pointsTotal: 0,
  completionPct: '0%',
);

class _State implements SecondaryDisplayState {
  @override
  SecondaryDisplayStateData? value = SecondaryDisplayStateData(
    systemName: 'snes',
    isSecondaryActive: true,
  );

  // Made when first asked for, so in the test's own fake time.
  late final synced = Completer<void>();

  /// What was pushed: `playing`, `panel`, or `off`.
  final pushed = <String>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #initialSync) return synced.future;
    if (invocation.memberName == #updateState) {
      final playing = invocation.namedArguments[#nowPlayingActive];
      final panel = invocation.namedArguments[#showAchievementPanel];
      pushed.add(
        playing == true
            ? 'playing'
            : panel == true
            ? 'panel'
            : 'off',
      );
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

class _Achievements implements RetroAchievementsProvider {
  @override
  bool isConnected = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _State state;
  late _Achievements provider;
  late List<Completer<SecondaryAchievementsSnapshot?>> fetches;
  late SecondaryAchievementsController controller;

  setUp(() {
    state = _State();
    provider = _Achievements();
    fetches = [];
    controller = SecondaryAchievementsController.forTesting(
      fetchSnapshot: ({
        required game,
        required systemFolderName,
        required provider,
        forceRefresh = false,
      }) => (fetches..add(Completer())).last.future,
    );
  });

  void push() => unawaited(
    controller.pushForLaunch(
      state: state,
      provider: provider,
      game: _game,
      systemFolderName: 'snes',
    ),
  );

  test('a launch left alone shows the panel and polls', () {
    fakeAsync((async) {
      push();
      async.flushMicrotasks();
      fetches.single.complete(_snapshot);
      async.flushMicrotasks();
      expect(state.pushed, ['playing', 'panel']);
      expect(controller.isPolling, isTrue);
      controller.stop();
      expect(controller.isPolling, isFalse);
    });
  });

  test('stopped while the second screen isn\'t ready', () {
    fakeAsync((async) {
      final ready = state.value;
      state.value = null;
      push();
      async.flushMicrotasks();
      controller.stop();
      state.value = ready;
      state.synced.complete();
      async.elapse(const Duration(minutes: 1));
      expect(state.pushed, ['off']);
      expect(fetches, isEmpty);
    });
  });

  test('stopped while waiting to be signed in', () {
    fakeAsync((async) {
      provider.isConnected = false;
      push();
      async.elapse(const Duration(seconds: 1));
      controller.stop();
      provider.isConnected = true;
      async.elapse(const Duration(minutes: 1));
      expect(state.pushed, ['playing', 'off']);
      expect(fetches, isEmpty);
      expect(controller.isPolling, isFalse);
    });
  });

  test('stopped while the achievements are fetched', () {
    fakeAsync((async) {
      push();
      async.flushMicrotasks();
      controller.stop();
      fetches.single.complete(_snapshot);
      async.elapse(const Duration(minutes: 1));
      expect(state.pushed, ['playing', 'off']);
      expect(fetches, hasLength(1));
      expect(controller.isPolling, isFalse);
    });
  });

  test('a launch pushed over another is the only one shown', () {
    fakeAsync((async) {
      push();
      async.flushMicrotasks();
      push();
      async.flushMicrotasks();
      fetches.first.complete(_snapshot);
      async.flushMicrotasks();
      expect(state.pushed, ['playing', 'playing']);
      expect(controller.isPolling, isFalse);
      controller.stop();
    });
  });

  test('the next launch is pushed, the one stopped before it isn\'t', () {
    fakeAsync((async) {
      push();
      async.flushMicrotasks();
      controller.stop();
      push();
      async.flushMicrotasks();
      fetches.first.complete(_snapshot);
      async.flushMicrotasks();
      expect(state.pushed, ['playing', 'off', 'playing']);
      fetches.last.complete(_snapshot);
      async.flushMicrotasks();
      expect(state.pushed, ['playing', 'off', 'playing', 'panel']);
      controller.stop();
    });
  });
}
