import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/services/game/game_session_manager.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/i_sync_provider.dart';
import 'package:neostation/sync/launch_sync.dart';
import 'package:neostation/sync/open_game_guard.dart';
import 'package:neostation/sync/open_game_return.dart';

/// The launch's sync in steps (plan, ask, run) through
/// `OpenGameReturn.syncBeforeLaunch`. Time is faked, the deadlines' clock is
/// not: in these tests a deadline only expires by being cancelled, as when
/// the wall clock steps back during a launch.

const _game = GameModel(
  romname: 'game.gba',
  realname: 'Game',
  name: 'Game',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  systemFolderName: 'gba',
);

const _wait = Duration(seconds: 8);

/// A provider as today's are.
class _TodaySync implements ISyncProvider {
  final deadlines = <SyncDeadline?>[];
  Future<SyncResult> Function()? sync;

  @override
  Future<SyncResult> syncGameSavesBeforeLaunch(
    GameModel game, {
    SyncDeadline? deadline,
  }) {
    deadlines.add(deadline);
    return sync?.call() ?? Future.value(SyncResult.ok(message: 'today'));
  }

  @override
  Future<SyncResult> syncGameSavesAfterClose(GameModel game) =>
      sync?.call() ?? Future.value(SyncResult.ok());

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A provider with the launch steps.
class _PlanningSync extends _TodaySync implements LaunchPassProvider {
  _PlanningSync(this.plan);

  final Future<LaunchPass?> Function() plan;
  final planDeadlines = <SyncDeadline>[];

  @override
  Future<LaunchPass?> planLaunch(
    GameModel game, {
    required SyncDeadline deadline,
  }) {
    planDeadlines.add(deadline);
    return plan();
  }
}

class _Pass implements LaunchPass {
  _Pass({this.question, this.onRun});

  @override
  final LaunchQuestion? question;

  final Future<SyncResult> Function()? onRun;
  final choices = <PlayerChoice>[];
  final deadlines = <SyncDeadline>[];

  @override
  Future<SyncResult> run(
    PlayerChoice choice, {
    required SyncDeadline deadline,
  }) {
    choices.add(choice);
    deadlines.add(deadline);
    return onRun?.call() ?? Future.value(SyncResult.ok(message: 'ran'));
  }
}

/// A run's result that knows of the choice.
class _Said extends SyncResult implements ReportsChoice {
  const _Said({required super.success, required this.choiceMissed});

  @override
  final List<SaveIdentity> choiceMissed;
}

_Pass _asking({Future<SyncResult> Function()? onRun}) =>
    _Pass(question: LaunchQuestion(const []), onRun: onRun);

void main() {
  late OpenGameGuard previous;

  setUp(() {
    OpenGameReturn.resetForTesting();
    previous = OpenGameGuard.instance;
    OpenGameGuard.instance = OpenGameGuard(recordsLaunches: false);
  });

  tearDown(() {
    OpenGameGuard.instance = previous;
    OpenGameReturn.resetForTesting();
  });

  /// Runs the sync; its result, once it has one, is in the returned list.
  List<SyncResult> start(ISyncProvider provider, {AskPlayer? ask}) {
    final results = <SyncResult>[];
    unawaited(
      OpenGameReturn.syncBeforeLaunch(
        _game,
        provider,
        ask: ask,
      ).then(results.add),
    );
    return results;
  }

  Future<PlayerChoice?> neverAsk(LaunchQuestion _) =>
      fail('the player was asked');

  group('a provider without the steps', () {
    test('gets its own pre-launch sync, and never a question', () {
      fakeAsync((async) {
        final provider = _TodaySync();
        final results = start(provider, ask: neverAsk);
        async.flushMicrotasks();
        expect(results.single.message, 'today');
        expect(provider.deadlines.single, isNotNull);
      });
    });

    test('is given up after the wait, its deadline expired whatever the '
        'clock says', () {
      fakeAsync((async) {
        final provider = _TodaySync()
          ..sync = () => Completer<SyncResult>().future;
        final results = start(provider);
        async.elapse(_wait - const Duration(milliseconds: 1));
        expect(results, isEmpty);
        expect(provider.deadlines.single!.isExpired, isFalse);
        async.elapse(const Duration(milliseconds: 1));
        expect(results.single.error, SyncError.networkError);
        expect(provider.deadlines.single!.isExpired, isTrue);
      });
    });
  });

  test(
    'no plan: the provider\'s own pre-launch sync, on the same deadline',
    () {
      fakeAsync((async) {
        final provider = _PlanningSync(() async => null);
        final results = start(provider, ask: neverAsk);
        async.flushMicrotasks();
        expect(results.single.message, 'today');
        expect(provider.deadlines, hasLength(1));
        expect(provider.deadlines.single, same(provider.planDeadlines.single));
      });
    },
  );

  test('a plan that doesn\'t ask runs on the plan\'s deadline', () {
    fakeAsync((async) {
      final pass = _Pass();
      final provider = _PlanningSync(() async => pass);
      final results = start(provider, ask: neverAsk);
      async.flushMicrotasks();
      expect(results.single.message, 'ran');
      expect(pass.choices, [PlayerChoice.none]);
      expect(pass.deadlines.single, same(provider.planDeadlines.single));
      expect(pass.deadlines.single.isExpired, isTrue, reason: 'wait over');
      expect(provider.deadlines, isEmpty);
    });
  });

  test('plan and run without a question share one wait', () {
    fakeAsync((async) {
      final pass = _Pass(onRun: () => Completer<SyncResult>().future);
      final provider = _PlanningSync(
        () => Future.delayed(const Duration(seconds: 5), () => pass),
      );
      final results = start(provider);
      async.elapse(const Duration(milliseconds: 7999));
      expect(pass.choices, hasLength(1));
      expect(results, isEmpty);
      expect(pass.deadlines.single.isExpired, isFalse);
      async.elapse(const Duration(milliseconds: 1));
      expect(results.single.success, isFalse);
      expect(pass.deadlines.single.isExpired, isTrue);
    });
  });

  test('the player\'s time doesn\'t count, and the run gets a full wait', () {
    fakeAsync((async) {
      final answer = Completer<PlayerChoice?>();
      final asked = <LaunchQuestion>[];
      final pass = _asking(onRun: () => Completer<SyncResult>().future);
      final provider = _PlanningSync(
        () => Future.delayed(const Duration(seconds: 7), () => pass),
      );
      final results = start(
        provider,
        ask: (question) {
          asked.add(question);
          return answer.future;
        },
      );
      async.elapse(const Duration(seconds: 7));
      expect(asked.single, same(pass.question));
      expect(provider.planDeadlines.single.isExpired, isTrue);
      async.elapse(const Duration(hours: 1));
      expect(results, isEmpty);
      expect(pass.choices, isEmpty);

      answer.complete(PlayerChoice.server);
      async.flushMicrotasks();
      expect(pass.choices, [PlayerChoice.server]);
      final deadline = pass.deadlines.single;
      expect(deadline, isNot(same(provider.planDeadlines.single)));
      expect(deadline.remaining, greaterThan(const Duration(seconds: 7)));
      async.elapse(_wait - const Duration(milliseconds: 1));
      expect(results, isEmpty);
      expect(deadline.isExpired, isFalse);
      async.elapse(const Duration(milliseconds: 1));
      expect(results.single, isNot(isA<LaunchCancelled>()));
      expect(results.single.success, isFalse);
      expect(deadline.isExpired, isTrue);
      expect(provider.deadlines, isEmpty);
    });
  });

  test('the run\'s result is the sync\'s, and its deadline is over', () {
    fakeAsync((async) {
      final pass = _asking();
      final results = start(
        _PlanningSync(() async => pass),
        ask: (_) async => PlayerChoice.thisDevice,
      );
      async.flushMicrotasks();
      expect(results.single.message, 'ran');
      expect(pass.choices, [PlayerChoice.thisDevice]);
      expect(pass.deadlines.single.isExpired, isTrue);
    });
  });

  test('a cancel runs nothing and says so', () {
    fakeAsync((async) {
      final pass = _asking();
      final provider = _PlanningSync(() async => pass);
      final results = start(provider, ask: (_) async => null);
      async.flushMicrotasks();
      expect(results.single, isA<LaunchCancelled>());
      expect(pass.choices, isEmpty);
      expect(provider.deadlines, isEmpty);
    });
  });

  for (final (name, ask) in <(String, AskPlayer?)>[
    ('nothing to ask with', null),
    ('a question that fails', (_) async => throw StateError('no')),
    ('a question that fails at once', (_) => throw StateError('no')),
    ('an answer that is none', (_) async => PlayerChoice.none),
  ]) {
    test('$name: nothing is run, and the launch goes on', () {
      fakeAsync((async) {
        final pass = _asking();
        final provider = _PlanningSync(() async => pass);
        final results = start(provider, ask: ask);
        async.flushMicrotasks();
        expect(results.single, isNot(isA<LaunchCancelled>()));
        expect(results.single.success, isFalse);
        expect(pass.choices, isEmpty);
        expect(provider.deadlines, isEmpty);
      });
    });
  }

  for (final (name, fails) in <(String, Future<Never> Function())>[
    ('fails', () async => throw StateError('no')),
    ('fails at once', () => throw StateError('no')),
  ]) {
    test('a plan that $name: the launch goes on without syncing', () {
      fakeAsync((async) {
        final provider = _PlanningSync(fails);
        final results = start(provider, ask: neverAsk);
        async.flushMicrotasks();
        expect(results.single.success, isFalse);
        expect(provider.deadlines, isEmpty);
        expect(provider.planDeadlines.single.isExpired, isTrue);
      });
    });

    test('a run that $name, asked or not: the launch goes on', () {
      fakeAsync((async) {
        for (final pass in [_Pass(onRun: fails), _asking(onRun: fails)]) {
          final results = start(
            _PlanningSync(() async => pass),
            ask: (_) async => PlayerChoice.server,
          );
          async.flushMicrotasks();
          expect(results.single, isNot(isA<LaunchCancelled>()));
          expect(results.single.success, isFalse);
          expect(pass.deadlines.single.isExpired, isTrue);
        }
      });
    });
  }

  test('a plan that ends after the wait neither asks, runs nor syncs', () {
    fakeAsync((async) {
      for (final pass in [_Pass(), _asking(), null]) {
        final provider = _PlanningSync(
          () => Future.delayed(const Duration(seconds: 9), () => pass),
        );
        final results = start(provider, ask: neverAsk);
        async.elapse(_wait);
        expect(results.single.error, SyncError.networkError);
        async.elapse(const Duration(seconds: 30));
        expect(results, hasLength(1));
        expect(pass?.choices ?? const <PlayerChoice>[], isEmpty);
        expect(provider.deadlines, isEmpty);
      }
    });
  });

  group(
    'a return sync of the game that started while the player was asked',
    () {
      test('is waited for, and the run still gets its full wait', () {
        fakeAsync((async) {
          final gate = Completer<SyncResult>();
          final returning = _TodaySync()..sync = () => gate.future;
          final pass = _asking(onRun: () => Completer<SyncResult>().future);
          final results = start(
            _PlanningSync(() async => pass),
            ask: (_) async {
              unawaited(OpenGameReturn.syncGame(_game, returning));
              return PlayerChoice.server;
            },
          );
          async.elapse(const Duration(seconds: 4));
          expect(pass.choices, isEmpty);
          gate.complete(SyncResult.ok());
          async.flushMicrotasks();
          expect(pass.choices, [PlayerChoice.server]);
          async.elapse(_wait - const Duration(milliseconds: 1));
          expect(results, isEmpty);
          async.elapse(const Duration(milliseconds: 1));
          expect(results, hasLength(1));
        });
      });

      test('still running after its wait: nothing is run, and the launch goes '
          'on', () {
        fakeAsync((async) {
          final gate = Completer<SyncResult>();
          final returning = _TodaySync()..sync = () => gate.future;
          final pass = _asking();
          final results = start(
            _PlanningSync(() async => pass),
            ask: (_) async {
              unawaited(OpenGameReturn.syncGame(_game, returning));
              return PlayerChoice.server;
            },
          );
          async.elapse(const Duration(milliseconds: 4999));
          expect(results, isEmpty);
          async.elapse(const Duration(milliseconds: 1));
          expect(results.single.success, isTrue);
          expect(pass.choices, isEmpty);
          gate.complete(SyncResult.ok());
          async.elapse(const Duration(minutes: 1));
          expect(pass.choices, isEmpty);
        });
      });
    },
  );

  group('the player\'s choice', () {
    /// What the launch's sync comes to with the server's save chosen.
    SyncResult launch(FakeAsync async, _Pass pass) {
      final results = start(
        _PlanningSync(() async => pass),
        ask: (_) async => PlayerChoice.server,
      );
      async.elapse(_wait);
      return results.single;
    }

    /// A pass whose run comes to [result], or never ends.
    _Pass running(SyncResult? result) => _asking(
      onRun: () => result == null
          ? Completer<SyncResult>().future
          : Future.value(result),
    );

    test('not synced is told apart, with the choice, its saves and what '
        'came of the sync', () {
      fakeAsync((async) {
        final save = SavePlan(
          identity: GameSaveIdentity(
            GameKey.stem('gba', 'game'),
            SaveKind.save,
            '.srm',
          ),
          kind: SyncFileKind.save,
        );
        for (final choice in [PlayerChoice.server, PlayerChoice.thisDevice]) {
          final pass = _Pass(
            question: LaunchQuestion([save]),
            onRun: () async => const SyncResult(
              success: false,
              error: SyncError.quotaExceeded,
              message: 'full',
              data: 7,
            ),
          );
          final results = start(
            _PlanningSync(() async => pass),
            ask: (_) async => choice,
          );
          async.flushMicrotasks();
          final result = results.single as ChoiceNotSynced;
          expect(result.choice, choice);
          expect(result.missed, [save.identity]);
          expect(result.success, isFalse);
          expect(result.error, SyncError.quotaExceeded);
          expect((result.message, result.data), ('full', 7));
        }
      });
    });

    test('is not synced by a run that takes too long', () {
      fakeAsync((async) {
        final result = launch(async, running(null));
        expect(result, isA<ChoiceNotSynced>());
        expect(result.error, SyncError.networkError);
      });
    });

    test('goes by what the run says of it, where it says so', () {
      const card = SharedCardIdentity('ps2', retroArchCardHome, 'mcd001.ps2');
      fakeAsync((async) {
        for (final success in [true, false]) {
          for (final missed in [
            const <SaveIdentity>[],
            const [card],
          ]) {
            final said = _Said(success: success, choiceMissed: missed);
            final result = launch(async, running(said));
            expect(result.success, success);
            if (missed.isEmpty) {
              expect(result, same(said));
            } else {
              // Those the run names, not all that were asked about.
              expect((result as ChoiceNotSynced).missed, missed);
            }
          }
        }
      });
    });

    test('is not synced when a return sync still running skips the run, a '
        'success as it is', () {
      fakeAsync((async) {
        final returning = _TodaySync()
          ..sync = () => Completer<SyncResult>().future;
        final results = start(
          _PlanningSync(() async => _asking()),
          ask: (_) async {
            unawaited(OpenGameReturn.syncGame(_game, returning));
            return PlayerChoice.server;
          },
        );
        async.elapse(const Duration(seconds: 5));
        final result = results.single as ChoiceNotSynced;
        expect(result.choice, PlayerChoice.server);
        expect(result.success, isTrue);
        expect(result.message, contains('Skipped'));
      });
    });

    test('is not in question where the player made none', () {
      fakeAsync((async) {
        for (final (ask, pass) in <(AskPlayer?, _Pass)>[
          (null, _asking()),
          ((_) async => null, _asking()),
          ((_) async => PlayerChoice.none, _asking()),
          (neverAsk, _Pass(onRun: () async => throw StateError('no'))),
        ]) {
          final results = start(_PlanningSync(() async => pass), ask: ask);
          async.flushMicrotasks();
          expect(results.single.success, isFalse);
          expect(results.single, isNot(isA<ChoiceNotSynced>()));
        }
      });
    });
  });

  for (final running in [true, false]) {
    test('a game started before the answer${running ? '' : ', ended again'}: '
        'nothing is run, and the launch is over', () {
      fakeAsync((async) {
        final pass = _asking();
        final results = start(
          _PlanningSync(() async => pass),
          ask: (_) async {
            GameSessionManager.registerGameLaunch(
              const SystemModel(
                folderName: 'gba',
                realName: 'Game Boy Advance',
                iconImage: '',
                color: '#7E57C2',
              ),
              _game,
            );
            if (!running) await GameSessionManager.endGameSession();
            return PlayerChoice.server;
          },
        );
        async.flushMicrotasks();
        expect(results.single, isA<LaunchCancelled>());
        expect(pass.choices, isEmpty);
        unawaited(GameSessionManager.endGameSession());
        async.flushMicrotasks();
        expect(GameSessionManager.isGameLaunched, isFalse);
      });
    });
  }

  test('a game counts as started once its session is set up', () {
    fakeAsync((async) {
      final seen = <Object?>[];
      void look() => seen.add((
        GameSessionManager.isGameLaunched,
        GameSessionManager.launchedEmulatorExe,
        GameSessionManager.runningGame()?.romname,
        async.periodicTimerCount,
      ));
      GameSessionManager.gamesStarted.addListener(look);
      GameSessionManager.registerGameLaunch(
        const SystemModel(
          folderName: 'gba',
          realName: 'Game Boy Advance',
          iconImage: '',
          color: '#7E57C2',
        ),
        _game,
        emulatorExeName: 'emulator',
      );
      GameSessionManager.gamesStarted.removeListener(look);
      expect(seen, [(true, 'emulator', 'game.gba', 1)]);
      unawaited(GameSessionManager.endGameSession());
      async.flushMicrotasks();
    });
  });

  test('a failure is logged by its type only', () {
    final printed = <String>[];
    runZoned(
      () => fakeAsync((async) {
        Never fails() => throw StateError('private text');
        start(_PlanningSync(() async => _asking()), ask: (_) => fails());
        start(
          _PlanningSync(() async => _asking(onRun: () => fails())),
          ask: (_) async => PlayerChoice.server,
        );
        async.flushMicrotasks();
      }),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    expect(printed.where((l) => l.contains('StateError')), hasLength(2));
    expect(printed.join(), isNot(contains('private text')));
  });

  test('nothing is planned while a return sync of the game is running', () {
    fakeAsync((async) {
      final gate = Completer<SyncResult>();
      final returning = _TodaySync()..sync = () => gate.future;
      unawaited(OpenGameReturn.syncGame(_game, returning));
      async.flushMicrotasks();
      final provider = _PlanningSync(() async => _asking());
      final results = start(provider, ask: neverAsk);
      async.elapse(const Duration(seconds: 5));
      expect(results.single.success, isTrue);
      expect(provider.planDeadlines, isEmpty);
      gate.complete(SyncResult.ok());
      async.flushMicrotasks();
    });
  });

  test('syncing without a launch never plans, and has no deadline', () async {
    final provider = _PlanningSync(() => fail('planned'));
    final result = await syncWithoutLaunch(_game, provider);
    expect(result.message, 'today');
    expect(provider.deadlines, [null]);
  });

  group('SyncDeadline', () {
    test('expires once its budget has passed on its clock', () {
      var now = DateTime(2026, 1, 1, 12);
      final deadline = SyncDeadline(_wait, clock: () => now);
      expect(deadline.remaining, _wait);
      now = now.add(_wait);
      expect(deadline.isExpired, isFalse);
      expect(deadline.remaining, Duration.zero);
      now = now.add(const Duration(milliseconds: 1));
      expect(deadline.isExpired, isTrue);
      expect(deadline.remaining, Duration.zero);
    });

    test('stays cancelled when the clock steps back', () {
      var now = DateTime(2026, 1, 1, 12);
      final deadline = SyncDeadline(_wait, clock: () => now)..cancel();
      expect(deadline.isExpired, isTrue);
      now = now.subtract(const Duration(hours: 1));
      expect(deadline.isExpired, isTrue);
      expect(deadline.remaining, Duration.zero);
    });

    test('one already passed is expired', () {
      expect(SyncDeadline.passed().isExpired, isTrue);
      expect(SyncDeadline.passed().remaining, Duration.zero);
    });
  });
}
