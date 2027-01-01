import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/services/game/game_session_manager.dart';
import 'package:neostation/services/game_launch_manager.dart';
import 'package:neostation/services/game_service.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/i_sync_provider.dart';
import 'package:neostation/sync/launch_sync.dart';
import 'package:neostation/sync/open_game_guard.dart';
import 'package:neostation/sync/open_game_return.dart';
import 'package:neostation/utils/game_launch_utils.dart';
import 'package:neostation/utils/gamepad_nav.dart';
import 'package:neostation/utils/gamepad_translator.dart';
import 'package:neostation/widgets/game_launch_dialog.dart';
import 'package:neostation/widgets/save_question_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// `launchGameWithDialog` from the press to the emulator, with a sync
/// provider and a game the test scripts. The game has no ROM file, so every
/// launch that gets as far as the emulator fails there: "launch" in the
/// events is that attempt.

const _system = SystemModel(
  id: 'snes',
  folderName: 'snes',
  realName: 'Super Nintendo',
  iconImage: '',
  color: '#ff006a',
);

/// Tells when the launch asks for the ROM, the first thing it does.
class _Game extends GameModel {
  _Game(this.onLaunch)
    : super(
        romname: 'game.sfc',
        realname: 'Game',
        name: 'Game',
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '',
        rating: 0,
        systemFolderName: 'snes',
      );

  final void Function() onLaunch;
  var _asked = false;

  @override
  String? get romPath {
    if (!_asked) {
      _asked = true;
      onLaunch();
    }
    return null;
  }
}

/// A provider as today's are: no launch steps of its own.
class _TodaySync implements ISyncProvider {
  _TodaySync(this.sync);

  Future<SyncResult> Function(SyncDeadline? deadline) sync;

  @override
  Future<SyncResult> syncGameSavesBeforeLaunch(
    GameModel game, {
    SyncDeadline? deadline,
  }) => sync(deadline);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A provider that plans [pass] after [planTime] and [planned].
class _PlanningSync extends _TodaySync implements LaunchPassProvider {
  _PlanningSync(this.pass, {this.planTime = Duration.zero, this.planned})
    : super((_) => fail('the provider\'s own pre-launch sync ran'));

  final _Pass pass;
  final Duration planTime;
  final Future<void>? planned;

  @override
  Future<LaunchPass?> planLaunch(
    GameModel game, {
    required SyncDeadline deadline,
  }) async {
    if (planTime > Duration.zero) await Future<void>.delayed(planTime);
    await planned;
    return pass;
  }
}

class _Pass implements LaunchPass {
  _Pass({this.asks = true, this.saves = const [], this.result});

  final bool asks;
  final List<SavePlan> saves;

  /// What the run comes to; a success when null.
  final SyncResult? result;
  final choices = <PlayerChoice>[];

  @override
  LaunchQuestion? get question => asks ? LaunchQuestion(saves) : null;

  @override
  Future<SyncResult> run(
    PlayerChoice choice, {
    required SyncDeadline deadline,
  }) async {
    choices.add(choice);
    return result ?? SyncResult.ok();
  }
}

/// The player: a question over the launch dialog, as a route and a navigation
/// layer of its own, answered by the test.
class _Player {
  final answers = <Completer<PlayerChoice?>>[];
  var withdrawn = 0;
  bool open = false;

  bool get asked => answers.isNotEmpty;

  Future<PlayerChoice?> ask(
    BuildContext context,
    LaunchQuestion question,
    Future<void> gone,
  ) async {
    final answer = Completer<PlayerChoice?>();
    answers.add(answer);
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: Text('which save?')),
    );
    unawaited(navigator.push(route));
    open = true;
    GamepadNavigationManager.pushLayer(
      'question',
      onActivate: () {},
      onDeactivate: () {},
      modal: true,
    );
    void close() {
      if (!open) return;
      open = false;
      GamepadNavigationManager.popLayer('question');
      navigator.removeRoute(route);
    }

    unawaited(
      gone.then((_) {
        withdrawn++;
        close();
      }),
    );
    try {
      return await answer.future;
    } finally {
      close();
    }
  }

  /// The same for launching anyway: this device's save is a yes, the server's
  /// a no.
  Future<bool?> askAnyway(BuildContext context, Future<void> gone) async =>
      switch (await ask(context, LaunchQuestion(const []), gone)) {
        PlayerChoice.thisDevice => true,
        PlayerChoice.server => false,
        _ => null,
      };
}

/// Counts the return syncs that began.
class _Guard extends OpenGameGuard {
  var returnSyncs = 0;

  @override
  Future<void> load() async => returnSyncs++;
}

/// The screen the launch starts from, and what happens during the launch.
class _Rig {
  _Rig(this.tester);

  final WidgetTester tester;
  final events = <String>[];
  late BuildContext context;
  late NavigatorState navigator;
  late Route<void> screen;

  int count(String event) => events.where((e) => e == event).length;

  Finder get dialog => find.byType(GameLaunchDialog);
  bool get screenOpen => screen.isActive;

  /// The systems screen, and the games screen pushed over it.
  Future<void> open() async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1920, 1080)),
        child: ScreenUtilInit(
          designSize: const Size(1920, 1080),
          builder: (context, child) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Builder(
              builder: (context) {
                navigator = Navigator.of(context);
                return const Scaffold(body: Text('systems'));
              },
            ),
          ),
        ),
      ),
    );
    screen = MaterialPageRoute<void>(
      builder: (_) => Builder(
        builder: (c) {
          context = c;
          return const Scaffold(body: Text('games'));
        },
      ),
    );
    unawaited(navigator.push(screen));
    await tester.pumpAndSettle();
  }

  Future<void> launch(
    ISyncProvider provider, {
    AskPlayerAtLaunch? askPlayer,
    AskPlayerToLaunchAnyway? askToLaunchAnyway,
    void Function()? onLaunch,
  }) {
    return launchGameWithDialog(
      context: context,
      game: _Game(() {
        events.add('launch');
        onLaunch?.call();
      }),
      system: _system,
      fileProvider: FileProvider(),
      syncProvider: provider,
      onGameClosed: () {
        events.add('closed');
        GamepadNavigationManager.restoreFocusOwner();
      },
      onLaunchFailed: (_, _) async => events.add('failed'),
      askPlayer: askPlayer,
      askToLaunchAnyway: askToLaunchAnyway,
    ).then((_) => events.add('returned'));
  }

  /// Checks that [launch] has returned, rather than wait for one that never
  /// will.
  Future<void> ended(Future<void> launch) async {
    var over = false;
    unawaited(launch.whenComplete(() => over = true));
    await tester.pump();
    expect(over, isTrue, reason: 'the launch has not returned');
    await launch;
  }

  /// Time passing, a frame each 100 ms.
  Future<void> wait(Duration time) async {
    const step = Duration(milliseconds: 100);
    for (var t = Duration.zero; t < time; t += step) {
      await tester.pump(step);
    }
  }

  Future<void> tapBarrier() async {
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late OpenGameGuard previous;
  late _Guard guard;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('xyz.luan/gamepads'),
          (call) async => <dynamic>[],
        );
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() {
    OpenGameReturn.resetForTesting();
    previous = OpenGameGuard.instance;
    OpenGameGuard.instance = guard = _Guard();
    SfxService().setEnabled(true);
  });

  tearDown(() {
    OpenGameGuard.instance = previous;
    OpenGameReturn.resetForTesting();
    GameLaunchManager().onDialogDisposed();
    GameService.clearLaunchPending();
  });

  group('with today\'s providers', () {
    testWidgets('the launch is pending and its session open before the dialog '
        'and the sync, and the emulator starts last', (tester) async {
      final rig = _Rig(tester);
      await rig.open();
      final gate = Completer<SyncResult>();
      // Looked at after the call: a failed expectation in it would only fail
      // the sync.
      Object? atSync;
      final provider = _TodaySync((deadline) {
        rig.events.add('sync');
        atSync = (
          pending: GameService.isGameLaunchInProgress,
          phase: GameLaunchManager().phase,
          sfx: SfxService().isEnabled,
          expired: deadline?.isExpired,
        );
        return gate.future;
      });
      expect(GameService.isGameLaunchInProgress, isFalse);
      final launched = rig.launch(provider);
      expect(GameService.isGameLaunchInProgress, isTrue);
      expect(GameLaunchManager().phase, GameLaunchPhase.launching);
      expect(rig.dialog, findsNothing);
      await tester.pump();
      await tester.pump();
      expect(rig.dialog, findsOneWidget);
      expect(rig.events, ['sync']);
      expect(atSync, (
        pending: true,
        phase: GameLaunchPhase.launching,
        sfx: false,
        expired: false,
      ));

      // The 2 s are over, the sync isn't.
      await rig.wait(const Duration(seconds: 3));
      expect(rig.events, ['sync']);
      gate.complete(SyncResult.ok());
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(rig.events, ['sync', 'launch', 'failed', 'returned', 'closed']);
    });

    testWidgets('a quick sync still leaves the dialog up for 2 s', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final launched = rig.launch(_TodaySync((_) async => SyncResult.ok()));
      await rig.wait(const Duration(milliseconds: 1900));
      expect(rig.events, isEmpty);
      await rig.wait(const Duration(milliseconds: 200));
      expect(rig.events, contains('launch'));
      await tester.pumpAndSettle();
      await rig.ended(launched);
    });

    for (final (name, sync) in <(String, Future<SyncResult> Function())>[
      ('fails', () async => SyncResult.fail(SyncError.networkError)),
      ('throws', () async => throw StateError('no')),
      ('throws at once', () => throw StateError('no')),
      ('never ends', () => Completer<SyncResult>().future),
    ]) {
      testWidgets('a sync that $name doesn\'t stop the launch', (tester) async {
        final rig = _Rig(tester);
        await rig.open();
        final launched = rig.launch(_TodaySync((_) => sync()));
        await rig.wait(const Duration(milliseconds: 7900));
        if (name == 'never ends') expect(rig.count('launch'), 0);
        await rig.wait(const Duration(milliseconds: 300));
        expect(rig.count('launch'), 1);
        await tester.pumpAndSettle();
        await rig.ended(launched);
      });
    }

    testWidgets('a failed launch closes the dialog and tells the caller once', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final launched = rig.launch(_TodaySync((_) async => SyncResult.ok()));
      await rig.wait(const Duration(milliseconds: 2100));
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(rig.dialog, findsNothing);
      expect(rig.screenOpen, isTrue);
      expect(rig.count('failed'), 1);
      expect(rig.count('closed'), 1);
      await rig.wait(const Duration(seconds: 4));
      expect(guard.returnSyncs, 0);
      expect(GameService.isGameLaunchInProgress, isFalse);
      expect(GameLaunchManager().isActive, isFalse);
      expect(SfxService().isEnabled, isTrue);
    });

    testWidgets('a dialog clicked away doesn\'t stop the launch', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final launched = rig.launch(_TodaySync((_) async => SyncResult.ok()));
      await rig.wait(const Duration(milliseconds: 500));
      await rig.tapBarrier();
      await tester.pumpAndSettle();
      expect(rig.events, ['closed']);
      await rig.wait(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(rig.events, ['closed', 'launch', 'failed', 'returned']);
    });

    testWidgets('a launch that fails after its dialog was clicked away leaves '
        'the screen underneath open', (tester) async {
      final rig = _Rig(tester);
      await rig.open();
      final launched = rig.launch(_TodaySync((_) async => SyncResult.ok()));
      await rig.wait(const Duration(milliseconds: 500));
      await rig.tapBarrier();
      await rig.wait(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(rig.count('failed'), 1);
      expect(rig.count('closed'), 1);
      expect(rig.screenOpen, isTrue);
      expect(find.text('games'), findsOneWidget);
    });

    testWidgets('the launching screen gone, nothing is launched', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final launched = rig.launch(_TodaySync((_) async => SyncResult.ok()));
      await rig.wait(const Duration(milliseconds: 500));
      rig.navigator.removeRoute(rig.screen);
      await rig.wait(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(rig.count('launch'), 0);
      expect(rig.count('failed'), 0);
      expect(GameService.isGameLaunchInProgress, isFalse);
      expect(rig.dialog, findsNothing);
      expect(rig.count('closed'), 1);
      expect(GameLaunchManager().isActive, isFalse);
      expect(SfxService().isEnabled, isTrue);
    });
  });

  group('with a question', () {
    /// Nothing was launched, and all is as before the launch.
    void expectCancelled(_Rig rig, _Pass pass) {
      expect(pass.choices, isEmpty);
      expect(rig.count('launch'), 0);
      expect(rig.count('failed'), 0);
      expect(rig.count('closed'), 1);
      expect(rig.count('returned'), 1);
      expect(rig.dialog, findsNothing);
      expect(GameService.isGameLaunchInProgress, isFalse);
      expect(GameLaunchManager().isActive, isFalse);
      expect(SfxService().isEnabled, isTrue);
    }

    testWidgets('answered: the choice is run, then the game launched', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final pass = _Pass();
      final player = _Player();
      final launched = rig.launch(
        _PlanningSync(pass),
        askPlayer: player.ask,
        // The launch's own game: nothing to withdraw the question for.
        onLaunch: () =>
            GameSessionManager.registerGameLaunch(_system, _Game(() {})),
      );
      await rig.wait(const Duration(minutes: 1));
      expect(player.answers, hasLength(1));
      expect(rig.events, isEmpty);
      expect(rig.dialog, findsOneWidget);
      expect(GameService.isGameLaunchInProgress, isTrue);

      player.answers.single.complete(PlayerChoice.server);
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(pass.choices, [PlayerChoice.server]);
      expect(rig.events, ['launch', 'failed', 'returned', 'closed']);
      expect(rig.screenOpen, isTrue);
      expect(player.withdrawn, 0);
    });

    testWidgets('cancelled: all as before, at once, with the controller back '
        'at the screen that launched', (tester) async {
      final rig = _Rig(tester);
      await rig.open();
      var input = false;
      GamepadNavigationManager.pushLayer(
        'games',
        onActivate: () => input = true,
        onDeactivate: () => input = false,
      );
      addTearDown(() => GamepadNavigationManager.popLayer('games'));
      GamepadNavigationManager.rememberFocusOwner('games');
      final pass = _Pass();
      final player = _Player();
      final launched = rig.launch(_PlanningSync(pass), askPlayer: player.ask);
      await rig.wait(const Duration(milliseconds: 300));
      expect(player.asked, isTrue);
      expect(input, isFalse);
      // Another screen registers behind the dialogs, over the owner.
      GamepadNavigationManager.pushLayer(
        'other',
        onActivate: () {},
        onDeactivate: () {},
      );
      addTearDown(() => GamepadNavigationManager.popLayer('other'));

      player.answers.single.complete(null);
      await tester.pump();
      expect(rig.events, ['returned']);
      expect(GameService.isGameLaunchInProgress, isFalse);
      expect(GameLaunchManager().isActive, isFalse);
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expectCancelled(rig, pass);
      expect(rig.screenOpen, isTrue);
      expect(input, isTrue);
      // Nothing more comes once the 2 s are over but the return sync, which
      // the pending launch held off.
      expect(guard.returnSyncs, 0);
      await rig.wait(const Duration(seconds: 4));
      expectCancelled(rig, pass);
      expect(guard.returnSyncs, 1);
    });

    testWidgets('the question\'s layer is over the dialog\'s', (tester) async {
      final rig = _Rig(tester);
      await rig.open();
      final pass = _Pass();
      var hasInput = false;
      final answer = Completer<PlayerChoice?>();
      final launched = rig.launch(
        _PlanningSync(pass),
        askPlayer: (_, _, _) {
          GamepadNavigationManager.pushLayer(
            'question',
            onActivate: () => hasInput = true,
            onDeactivate: () => hasInput = false,
            modal: true,
          );
          return answer.future;
        },
      );
      await rig.wait(const Duration(milliseconds: 300));
      expect(hasInput, isTrue);
      GamepadNavigationManager.popLayer('question');
      answer.complete(null);
      await tester.pumpAndSettle();
      await rig.ended(launched);
      await rig.wait(const Duration(seconds: 4));
    });

    testWidgets('a cancel leaves a dialog opened over the launch\'s', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final pass = _Pass();
      final player = _Player();
      final launched = rig.launch(_PlanningSync(pass), askPlayer: player.ask);
      await rig.wait(const Duration(milliseconds: 300));
      unawaited(
        showDialog<void>(
          context: rig.context,
          builder: (_) => const Text('something else'),
        ),
      );
      await tester.pump();
      player.answers.single.complete(null);
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expectCancelled(rig, pass);
      expect(find.text('something else'), findsOneWidget);
      await rig.wait(const Duration(seconds: 4));
    });

    for (final early in [true, false]) {
      final when = early ? 'before' : 'during';
      for (final (what, end) in <(String, Future<void> Function(_Rig))>[
        (
          'the dialog dismissed',
          (rig) async {
            if (early) return rig.tapBarrier();
            // The question covers it: only the app can remove it.
            final dialog = ModalRoute.of(rig.tester.element(rig.dialog))!;
            rig.navigator.removeRoute(dialog);
          },
        ),
        (
          'the launching screen gone',
          (rig) async => rig.navigator.removeRoute(rig.screen),
        ),
      ]) {
        testWidgets('$what $when the question: a cancel', (tester) async {
          final rig = _Rig(tester);
          await rig.open();
          final pass = _Pass();
          final player = _Player();
          final launched = rig.launch(
            _PlanningSync(pass, planTime: const Duration(seconds: 1)),
            askPlayer: player.ask,
          );
          await rig.wait(Duration(milliseconds: early ? 500 : 1500));
          expect(player.asked, !early);
          await end(rig);
          await rig.wait(const Duration(seconds: 1));
          await tester.pumpAndSettle();
          await rig.ended(launched);
          expect(player.asked, !early);
          expect(player.withdrawn, early ? 0 : 1);
          expect(find.text('which save?'), findsNothing);
          expectCancelled(rig, pass);
          await rig.wait(const Duration(seconds: 4));
          expectCancelled(rig, pass);
        });
      }
    }

    testWidgets('an answer given as the dialog goes is not run', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final pass = _Pass();
      final player = _Player();
      final launched = rig.launch(_PlanningSync(pass), askPlayer: player.ask);
      await rig.wait(const Duration(milliseconds: 300));
      final dialog = ModalRoute.of(tester.element(rig.dialog))!;
      player.answers.single.complete(PlayerChoice.server);
      rig.navigator.removeRoute(dialog);
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expectCancelled(rig, pass);
      await rig.wait(const Duration(seconds: 4));
    });

    for (final dismissed in [false, true]) {
      testWidgets('a question that fails '
          '${dismissed ? 'with its dialog gone is a cancel' : 'doesn\'t stop '
                    'the launch'}', (tester) async {
        final rig = _Rig(tester);
        await rig.open();
        final pass = _Pass();
        final launched = rig.launch(
          _PlanningSync(pass),
          askPlayer: (_, _, _) {
            if (dismissed) rig.navigator.pop();
            throw StateError('no');
          },
        );
        await rig.wait(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        await rig.ended(launched);
        await rig.wait(const Duration(seconds: 4));
        if (dismissed) return expectCancelled(rig, pass);
        expect(pass.choices, isEmpty);
        expect(rig.count('launch'), 1);
      });
    }

    testWidgets('no way to ask: nothing is run, and the game launched', (
      tester,
    ) async {
      final rig = _Rig(tester);
      await rig.open();
      final pass = _Pass();
      final launched = rig.launch(_PlanningSync(pass));
      await rig.wait(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(pass.choices, isEmpty);
      expect(rig.count('launch'), 1);
    });

    testWidgets('a plan that doesn\'t ask runs, and a dialog clicked away '
        'still launches', (tester) async {
      final rig = _Rig(tester);
      await rig.open();
      final pass = _Pass(asks: false);
      final player = _Player();
      final launched = rig.launch(
        _PlanningSync(pass, planTime: const Duration(seconds: 1)),
        askPlayer: player.ask,
      );
      await rig.wait(const Duration(milliseconds: 500));
      await rig.tapBarrier();
      await rig.wait(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      await rig.ended(launched);
      expect(player.asked, isFalse);
      expect(pass.choices, [PlayerChoice.none]);
      expect(rig.count('launch'), 1);
      expect(rig.screenOpen, isTrue);
    });

    testWidgets('a launch dismissed while it plans leaves the next one alone '
        'when it ends', (tester) async {
      final rig = _Rig(tester);
      await rig.open();
      final pass = _Pass();
      final player = _Player();
      final first = rig.launch(
        _PlanningSync(pass, planTime: const Duration(seconds: 2)),
        askPlayer: player.ask,
      );
      await rig.wait(const Duration(milliseconds: 500));
      await rig.tapBarrier();
      await tester.pumpAndSettle();
      expect(rig.events, ['closed']);

      final gate = Completer<SyncResult>();
      final second = rig.launch(_TodaySync((_) => gate.future));
      await rig.wait(const Duration(seconds: 3));
      await rig.ended(first);
      expect(player.asked, isFalse);
      expect(rig.events, ['closed', 'returned']);
      expect(rig.dialog, findsOneWidget);
      expect(GameService.isGameLaunchInProgress, isTrue);
      expect(GameLaunchManager().phase, GameLaunchPhase.launching);
      expect(SfxService().isEnabled, isFalse);

      gate.complete(SyncResult.ok());
      await tester.pumpAndSettle();
      await rig.ended(second);
      expect(rig.count('launch'), 1);
      await rig.wait(const Duration(seconds: 4));
    });

    testWidgets('a launch dismissed while it plans leaves the next one\'s '
        'question alone', (tester) async {
      GameLaunchManager.debugAndroidOverride = true;
      addTearDown(() => GameLaunchManager.debugAndroidOverride = null);
      final manager = GameLaunchManager();
      final rig = _Rig(tester);
      await rig.open();
      final first = rig.launch(
        _PlanningSync(_Pass(), planTime: const Duration(seconds: 3)),
        askPlayer: (_, _, _) => fail('the dismissed launch asked'),
      );
      await rig.wait(const Duration(milliseconds: 500));
      await rig.tapBarrier();
      await tester.pumpAndSettle();

      final player = _Player();
      GameLaunchPhase? started;
      final second = rig.launch(
        _PlanningSync(_Pass()),
        askPlayer: player.ask,
        onLaunch: () {
          manager.onGameStarted();
          started = manager.phase;
        },
      );
      await rig.wait(const Duration(seconds: 1));
      expect(player.asked, isTrue);
      expect(rig.count('returned'), 0);
      await rig.wait(const Duration(seconds: 3));
      await rig.ended(first);
      manager.didChangeAppLifecycleState(AppLifecycleState.resumed);
      player.answers.single.complete(PlayerChoice.server);
      await tester.pumpAndSettle();
      await rig.ended(second);
      expect(started, GameLaunchPhase.playing);
      await rig.wait(const Duration(seconds: 4));
    });

    testWidgets('a dismissed launch\'s plan that asks never hides a resume '
        'from the next one', (tester) async {
      GameLaunchManager.debugAndroidOverride = true;
      addTearDown(() => GameLaunchManager.debugAndroidOverride = null);
      final manager = GameLaunchManager();
      final rig = _Rig(tester);
      await rig.open();
      final planned = Completer<void>();
      final first = rig.launch(
        _PlanningSync(_Pass(), planned: planned.future),
        askPlayer: (_, _, _) => fail('the dismissed launch asked'),
      );
      await rig.wait(const Duration(milliseconds: 500));
      await rig.tapBarrier();
      await tester.pumpAndSettle();

      GameLaunchPhase? started;
      final second = rig.launch(
        _TodaySync((_) async => SyncResult.ok()),
        onLaunch: () {
          manager.onGameStarted();
          started = manager.phase;
        },
      );
      await rig.wait(const Duration(seconds: 1));
      planned.complete();
      // No frame in between.
      await tester.idle();
      manager.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await rig.wait(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await rig.ended(first);
      await rig.ended(second);
      expect(started, GameLaunchPhase.syncing);
      await rig.wait(const Duration(seconds: 4));
    });

    for (final before in [true, false]) {
      testWidgets('a dismissed launch that starts its game '
          '${before ? 'before' : 'during'} the next one\'s question ends that '
          'launch, and keeps its session', (tester) async {
        final rig = _Rig(tester);
        await rig.open();
        final gate = Completer<SyncResult>();
        final first = rig.launch(
          _TodaySync((_) => gate.future),
          onLaunch: () =>
              GameSessionManager.registerGameLaunch(_system, _Game(() {})),
        );
        await rig.wait(const Duration(milliseconds: 500));
        await rig.tapBarrier();
        await tester.pumpAndSettle();
        expect(rig.count('closed'), 1);

        final pass = _Pass();
        final player = _Player();
        final second = rig.launch(
          _PlanningSync(pass, planTime: const Duration(seconds: 3)),
          askPlayer: player.ask,
        );
        await rig.wait(Duration(seconds: before ? 2 : 4));
        expect(player.asked, !before);
        gate.complete(SyncResult.ok());
        await rig.wait(const Duration(seconds: 2));
        expect(rig.count('launch'), 1);
        await rig.ended(first);
        await rig.ended(second);
        expect(player.asked, !before);
        expect(player.withdrawn, before ? 0 : 1);
        expect(player.open, isFalse);
        expect(pass.choices, isEmpty);
        // The game that runs keeps the session, and the dialog that ends it.
        expect(rig.count('launch'), 1);
        expect(rig.count('closed'), 1);
        expect(rig.dialog, findsOneWidget);
        expect(GameSessionManager.isGameLaunched, isTrue);
        expect(GameLaunchManager().isActive, isTrue);
        expect(SfxService().isEnabled, isFalse);

        rig.navigator.pop();
        await tester.pumpAndSettle();
        expect(GameSessionManager.isGameLaunched, isFalse);
        expect(rig.count('closed'), 2);
        await rig.wait(const Duration(seconds: 4));
        expect(guard.returnSyncs, 0);
      });
    }

    group('a dismissed launch whose game starts', () {
      /// The screen that launches holds the controller through this layer.
      var input = false;
      var clock = DateTime(2026, 1, 1, 12);

      setUp(() {
        input = false;
        GamepadNavigation.debugSetClock(() => clock);
        GamepadNavigationManager.pushLayer(
          'games',
          onActivate: () => input = true,
          onDeactivate: () => input = false,
        );
        final launcher = GameService.launcher;
        // As an emulator that starts on desktop.
        GameService.launcher = (_, system, game) async {
          GamepadNavigationManager.deactivateAll();
          GameSessionManager.registerGameLaunch(system, game);
          return GameLaunchResult.success();
        };
        addTearDown(() {
          GameService.launcher = launcher;
          GamepadNavigation.debugResetClock();
          GamepadNavigationManager.popLayer('games');
        });
      });

      /// A press of a pad's [button], through the plugin's channel.
      Future<void> press(WidgetTester tester, String button) async {
        for (final value in [1.0, 0.0]) {
          clock = clock.add(const Duration(seconds: 1));
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            'xyz.luan/gamepads',
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('onGamepadEvent', {
                'gamepadId': 'pad',
                'time': 0,
                'type': 'button',
                'key': button,
                'value': value,
              }),
            ),
            (_) {},
          );
          await tester.pump();
        }
      }

      Future<(Future<void>,)> launchAndDismiss(
        _Rig rig,
        Future<SyncResult> sync,
      ) async {
        await rig.open();
        GamepadNavigationManager.rememberFocusOwner('games');
        final launched = rig.launch(_TodaySync((_) => sync));
        await rig.wait(const Duration(milliseconds: 500));
        await rig.tapBarrier();
        await rig.tester.pumpAndSettle();
        expect(rig.count('closed'), 1);
        return (launched,);
      }

      for (final (name, button) in [('A', 'button-0'), ('B', 'button-1')]) {
        testWidgets('during the next one\'s question: $name doesn\'t end its '
            'session, and the dialog closes with the game', (tester) async {
          final manager = GameLaunchManager();
          final rig = _Rig(tester);
          final gate = Completer<SyncResult>();
          final (first,) = await launchAndDismiss(rig, gate.future);

          final pass = _Pass();
          final player = _Player();
          GamepadNavigationManager.rememberFocusOwner('games');
          final second = rig.launch(_PlanningSync(pass), askPlayer: player.ask);
          await rig.wait(const Duration(seconds: 2));
          expect(player.open, isTrue);

          gate.complete(SyncResult.ok());
          await rig.wait(const Duration(milliseconds: 300));
          await rig.ended(first);
          await rig.ended(second);
          expect(player.open, isFalse);
          expect(pass.choices, isEmpty);
          expect(manager.phase, GameLaunchPhase.playing);

          await press(tester, button);
          expect(GamepadNavigation.triggerBack(), isFalse);
          expect(manager.phase, GameLaunchPhase.playing);
          expect(GameSessionManager.isGameLaunched, isTrue);
          expect(rig.dialog, findsOneWidget);
          expect(input, isFalse);

          // The emulator exits.
          await GameSessionManager.endGameSession();
          await rig.wait(const Duration(seconds: 2));
          expect(rig.dialog, findsNothing);
          expect(rig.count('closed'), 2);
          expect(rig.count('failed'), 0);
          expect(rig.screenOpen, isTrue);
          expect(manager.isActive, isFalse);
          expect(SfxService().isEnabled, isTrue);
          expect(input, isTrue);
        });
      }

      testWidgets('and ends while the next one plans: that one ends with the '
          'controller left at the launching screen', (tester) async {
        final rig = _Rig(tester);
        final gate = Completer<SyncResult>();
        final (first,) = await launchAndDismiss(rig, gate.future);

        final planned = Completer<void>();
        GamepadNavigationManager.rememberFocusOwner('games');
        final second = rig.launch(
          _PlanningSync(_Pass(), planned: planned.future),
          askPlayer: (_, _, _) => fail('asked'),
        );
        await rig.wait(const Duration(seconds: 2));
        gate.complete(SyncResult.ok());
        await rig.wait(const Duration(milliseconds: 300));
        await rig.ended(first);
        await GameSessionManager.endGameSession();
        await rig.wait(const Duration(seconds: 2));
        expect(rig.dialog, findsNothing);
        expect(input, isTrue);

        planned.complete();
        await rig.wait(const Duration(milliseconds: 300));
        await rig.ended(second);
        expect(input, isTrue);
        await rig.wait(const Duration(seconds: 4));
      });

      testWidgets('and the next one, dismissed too, takes the controller from '
          'nobody', (tester) async {
        final rig = _Rig(tester);
        final gate = Completer<SyncResult>();
        final (first,) = await launchAndDismiss(rig, gate.future);

        final planned = Completer<void>();
        final second = rig.launch(
          _PlanningSync(_Pass(), planned: planned.future),
          askPlayer: (_, _, _) => fail('asked'),
        );
        await rig.wait(const Duration(milliseconds: 500));
        await rig.tapBarrier();
        await tester.pumpAndSettle();
        gate.complete(SyncResult.ok());
        await rig.wait(const Duration(seconds: 2));
        await rig.ended(first);
        expect(GameSessionManager.isGameLaunched, isTrue);

        // What a third launch asks, say.
        var third = false;
        GamepadNavigationManager.pushLayer(
          'third',
          onActivate: () => third = true,
          onDeactivate: () => third = false,
          modal: true,
        );
        addTearDown(() => GamepadNavigationManager.popLayer('third'));
        expect(third, isTrue);
        planned.complete();
        await rig.wait(const Duration(milliseconds: 300));
        await rig.ended(second);
        expect(third, isTrue);
        await GameSessionManager.endGameSession();
        await rig.wait(const Duration(seconds: 4));
      });
    });

    group('whose answer isn\'t synced', () {
      final failed = SyncResult.fail(SyncError.networkError);
      final bell = GlobalNotificationService();

      setUp(() => bell.notifier.value = []);

      Future<PlayerChoice?> chooseServer(_, _, _) async => PlayerChoice.server;

      for (final (name, answer, launches) in [
        ('yes: the game is launched', PlayerChoice.thisDevice, true),
        ('no: a cancel', PlayerChoice.server, false),
        ('none: a cancel', null, false),
      ]) {
        testWidgets('the server\'s chosen: told so and asked, $name', (
          tester,
        ) async {
          final rig = _Rig(tester);
          await rig.open();
          final player = _Player();
          final launched = rig.launch(
            _PlanningSync(_Pass(result: failed)),
            askPlayer: chooseServer,
            askToLaunchAnyway: player.askAnyway,
          );
          await rig.wait(const Duration(minutes: 1));
          expect(player.answers, hasLength(1));
          expect(rig.events, isEmpty);
          expect(rig.dialog, findsOneWidget);

          player.answers.single.complete(answer);
          await tester.pumpAndSettle();
          await rig.ended(launched);
          expect(player.withdrawn, 0);
          expect(rig.count('launch'), launches ? 1 : 0);
          expect(rig.count('closed'), 1);
          expect(rig.dialog, findsNothing);
          expect(rig.screenOpen, isTrue);
          expect(GameService.isGameLaunchInProgress, isFalse);
          expect(GameLaunchManager().isActive, isFalse);
          // They were told already.
          expect(bell.notifier.value, isEmpty);
          await rig.wait(const Duration(seconds: 4));
        });
      }

      testWidgets('the server\'s chosen, with nothing to ask with: launched '
          'as ever', (tester) async {
        final rig = _Rig(tester);
        await rig.open();
        final launched = rig.launch(
          _PlanningSync(_Pass(result: failed)),
          askPlayer: chooseServer,
        );
        await rig.wait(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        await rig.ended(launched);
        expect(rig.count('launch'), 1);
        expect(bell.notifier.value, isEmpty);
      });

      testWidgets('nobody is asked twice when the save arrived, or when the '
          'player chose nothing', (tester) async {
        var asked = 0;
        for (final (pass, choice) in [
          (_Pass(), PlayerChoice.server),
          (_Pass(asks: false, result: failed), null),
          (_Pass(result: failed), PlayerChoice.none),
        ]) {
          final rig = _Rig(tester);
          await rig.open();
          final launched = rig.launch(
            _PlanningSync(pass),
            askPlayer: (_, _, _) async => choice,
            // A failure here would be taken for a question that failed.
            askToLaunchAnyway: (_, _) async => ++asked == 0,
          );
          await rig.wait(const Duration(seconds: 3));
          await tester.pumpAndSettle();
          await rig.ended(launched);
          expect(rig.count('launch'), 1);
        }
        expect(asked, 0);
      });

      testWidgets('a second question that fails doesn\'t stop the launch', (
        tester,
      ) async {
        final rig = _Rig(tester);
        await rig.open();
        final launched = rig.launch(
          _PlanningSync(_Pass(result: failed)),
          askPlayer: chooseServer,
          askToLaunchAnyway: (_, _) => throw StateError('no'),
        );
        await rig.wait(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        await rig.ended(launched);
        expect(rig.count('launch'), 1);
      });

      for (final (what, end) in <(String, void Function(_Rig))>[
        (
          'the dialog dismissed',
          (rig) => rig.navigator.removeRoute(
            ModalRoute.of(rig.tester.element(rig.dialog))!,
          ),
        ),
        (
          'the launching screen gone',
          (rig) => rig.navigator.removeRoute(rig.screen),
        ),
      ]) {
        testWidgets('$what during the second question withdraws it: a '
            'cancel', (tester) async {
          final rig = _Rig(tester);
          await rig.open();
          final player = _Player();
          final launched = rig.launch(
            _PlanningSync(_Pass(result: failed)),
            askPlayer: chooseServer,
            askToLaunchAnyway: player.askAnyway,
          );
          await rig.wait(const Duration(milliseconds: 500));
          expect(player.open, isTrue);
          end(rig);
          await rig.wait(const Duration(seconds: 1));
          await tester.pumpAndSettle();
          await rig.ended(launched);
          expect(player.withdrawn, 1);
          expect(player.open, isFalse);
          expect(rig.count('launch'), 0);
          expect(rig.count('failed'), 0);
          expect(rig.count('closed'), 1);
          expect(GameService.isGameLaunchInProgress, isFalse);
          await rig.wait(const Duration(seconds: 4));
          expect(rig.count('launch'), 0);
        });
      }

      testWidgets('another game started during the second question ends this '
          'launch, and keeps its session', (tester) async {
        final rig = _Rig(tester);
        await rig.open();
        final player = _Player();
        final launched = rig.launch(
          _PlanningSync(_Pass(result: failed)),
          askPlayer: chooseServer,
          askToLaunchAnyway: player.askAnyway,
        );
        await rig.wait(const Duration(seconds: 1));
        expect(player.open, isTrue);
        GameSessionManager.registerGameLaunch(_system, _Game(() {}));
        await rig.wait(const Duration(milliseconds: 200));
        await rig.ended(launched);
        expect(player.withdrawn, 1);
        expect(rig.count('launch'), 0);
        expect(rig.dialog, findsOneWidget);
        expect(GameSessionManager.isGameLaunched, isTrue);
        rig.navigator.pop();
        await tester.pumpAndSettle();
        expect(GameSessionManager.isGameLaunched, isFalse);
        await rig.wait(const Duration(seconds: 4));
      });

      testWidgets('this device\'s chosen: launched unasked, and the bell says '
          'so', (tester) async {
        final rig = _Rig(tester);
        await rig.open();
        final pass = _Pass(
          result: failed,
          saves: [
            SavePlan(
              identity: GameSaveIdentity(
                GameKey.stem('snes', 'game'),
                SaveKind.save,
                '.srm',
              ),
              kind: SyncFileKind.save,
            ),
          ],
        );
        var asked = 0;
        final launched = rig.launch(
          _PlanningSync(pass),
          askPlayer: (_, _, _) async => PlayerChoice.thisDevice,
          askToLaunchAnyway: (_, _) async => ++asked == 0,
        );
        await rig.wait(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        await rig.ended(launched);
        expect(rig.count('launch'), 1);
        expect(asked, 0);
        final entry = bell.notifier.value.single;
        expect(entry.title, 'Game');
        expect(
          entry.message,
          AppLocale.en[AppLocale.saveNoticeChoiceNotSynced],
        );
      });
    });

    group('of the app\'s own', () {
      var clock = DateTime(2026, 1, 1, 12);

      setUp(() {
        GamepadNavigation.debugSetClock(() => clock);
        GamepadEventTranslator.debugOperatingSystem = 'android';
      });
      tearDown(() {
        GamepadNavigation.debugResetClock();
        GamepadEventTranslator.debugOperatingSystem = null;
      });

      /// A press of a handheld's [button]: Android reports a press as 0.
      Future<void> press(WidgetTester tester, String button) async {
        for (final value in [0.0, 1.0]) {
          clock = clock.add(const Duration(seconds: 1));
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            'xyz.luan/gamepads',
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('onGamepadEvent', {
                'gamepadId': 'pad',
                'time': 0,
                'type': 'button',
                'key': button,
                'value': value,
              }),
            ),
            (_) {},
          );
          await tester.pump();
        }
      }

      final game = _Game(() {});
      final which = find.text(
        AppLocale.en[AppLocale.saveQuestionTitle] as String,
      );
      final anyway = find.text(
        AppLocale.en[AppLocale.saveNotDownloaded] as String,
      );

      for (final (launches, last) in [
        (true, 'KEYCODE_DPAD_LEFT'),
        (false, 'KEYCODE_DPAD_RIGHT'),
      ]) {
        testWidgets('with a pad: the server\'s, which doesn\'t arrive, then '
            '${launches ? 'this device\'s' : 'not to launch'}', (tester) async {
          final rig = _Rig(tester);
          await rig.open();
          final pass = _Pass(result: SyncResult.fail(SyncError.networkError));
          final launched = rig.launch(
            _PlanningSync(pass),
            askPlayer: askWhichSave(game),
            askToLaunchAnyway: askToLaunchWithThisDevice(game),
          );
          await rig.wait(const Duration(milliseconds: 500));
          expect(which, findsOneWidget);
          // The press that launched the game, still going, picks nothing.
          await press(tester, 'KEYCODE_BUTTON_A');
          expect(pass.choices, isEmpty);
          expect(which, findsOneWidget);

          await press(tester, 'KEYCODE_DPAD_RIGHT');
          await press(tester, 'KEYCODE_BUTTON_A');
          await rig.wait(const Duration(milliseconds: 300));
          expect(pass.choices, [PlayerChoice.server]);
          expect(which, findsNothing);
          expect(anyway, findsOneWidget);
          await press(tester, 'KEYCODE_BUTTON_A');
          expect(anyway, findsOneWidget);
          expect(rig.events, isEmpty);

          await press(tester, last);
          await press(tester, 'KEYCODE_BUTTON_A');
          await tester.pumpAndSettle();
          expect(anyway, findsNothing);
          await rig.wait(const Duration(seconds: 3));
          await rig.ended(launched);
          expect(rig.count('launch'), launches ? 1 : 0);
          expect(rig.count('closed'), 1);
          await rig.wait(const Duration(seconds: 4));
        });
      }
    });

    for (final when in ['before', 'during', 'after']) {
      final during = when == 'during';
      testWidgets('NeoStation resumed $when the '
          'question ${during ? 'doesn\'t end' : 'ends'} the session as the '
          'game starts', (tester) async {
        GameLaunchManager.debugAndroidOverride = true;
        addTearDown(() => GameLaunchManager.debugAndroidOverride = null);
        final manager = GameLaunchManager();
        final rig = _Rig(tester);
        await rig.open();
        final player = _Player();
        GameLaunchPhase? started;
        final launched = rig.launch(
          _PlanningSync(_Pass(), planTime: const Duration(seconds: 1)),
          askPlayer: player.ask,
          onLaunch: () {
            manager.onGameStarted();
            started = manager.phase;
          },
        );
        void resume() =>
            manager.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await rig.wait(const Duration(milliseconds: 500));
        expect(player.asked, isFalse);
        if (when == 'before') resume();
        await rig.wait(const Duration(seconds: 1));
        expect(player.asked, isTrue);
        if (during) resume();
        player.answers.single.complete(PlayerChoice.thisDevice);
        await rig.wait(const Duration(milliseconds: 200));
        expect(started, isNull);
        if (when == 'after') resume();
        await rig.wait(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        await rig.ended(launched);
        expect(
          started,
          during ? GameLaunchPhase.playing : GameLaunchPhase.syncing,
        );
      });
    }
  });
}
