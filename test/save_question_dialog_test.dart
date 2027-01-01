import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/config_model.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/services/gamepad/gamepad_navigation_manager.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/launch_sync.dart';
import 'package:neostation/themes/dark_theme.dart';
import 'package:neostation/utils/gamepad_nav.dart';
import 'package:neostation/utils/gamepad_translator.dart';
import 'package:neostation/utils/time_format.dart';
import 'package:neostation/widgets/core_footer.dart';
import 'package:neostation/widgets/save_question_dialog.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gamepad_test_clock.dart';

/// The two questions of a launch, over the launch dialog: "Which save do you
/// want to use?", and whether to launch without the server's save. Both keep
/// the contract of `AskPlayerAtLaunch`.

const _game = GameModel(
  romname: 'alpha.sfc',
  realname: 'Alpha',
  name: 'Alpha Quest',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
);

const _card = SharedCardIdentity('ps2', retroArchCardHome, 'mcd001.ps2');

/// Two days ago or more, so its text doesn't change as the test runs.
final _here = DateTime(2026, 5, 4, 9, 5);
final _there = DateTime(2026, 5, 3, 21, 40);

SavePlan _save({
  DateTime? here,
  DateTime? there,
  String device = 'there',
  String? name,
  SaveIdentity? identity,
}) => SavePlan(
  identity:
      identity ??
      GameSaveIdentity(GameKey.stem('snes', 'alpha'), SaveKind.save, '.srm'),
  kind: SyncFileKind.save,
  localRead: here == null
      ? null
      : LocalRead(md5: '', size: 1, fileTime: here.millisecondsSinceEpoch),
  listedRow: RemoteSave(
    id: 'row',
    kind: RemoteSaveKind.save,
    name: 'alpha.srm',
    size: 1,
    serverTime: there,
    device: device,
    deviceName: name,
  ),
  decision: const SyncDecision(
    syncCase: SyncCase.changedOnBoth,
    action: SyncAction.ask,
    state: null,
    status: SyncStatus.conflict,
  ),
);

LaunchQuestion _question([List<SavePlan>? saves]) => LaunchQuestion(
  saves ?? [_save(here: _here, there: _there, name: 'Deck')],
  thisDevice: 'here',
);

class _TwelveHours extends SqliteConfigProvider {
  @override
  ConfigModel get config => super.config.copyWith(use12HourClock: true);
}

typedef _Act = Future<void> Function(WidgetTester tester);

String _en(String key) => AppLocale.en[key] as String;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    SfxService().setEnabled(false);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('xyz.luan/gamepads'),
          (call) async => <dynamic>[],
        );
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [
        MapLocale('en', AppLocale.en),
        MapLocale('de', AppLocale.de),
        MapLocale('es', AppLocale.es),
        MapLocale('fr', AppLocale.fr),
        MapLocale('id', AppLocale.id),
        MapLocale('it', AppLocale.it),
        MapLocale('ja', AppLocale.ja),
        MapLocale('ko', AppLocale.ko),
        MapLocale('pt', AppLocale.pt),
        MapLocale('ru', AppLocale.ru),
        MapLocale('tr', AppLocale.tr),
        MapLocale('zh', AppLocale.zh),
        MapLocale('zh', AppLocale.zhHant, scriptCode: 'Hant'),
      ],
      initLanguageCode: 'en',
    );
  });

  /// Whether the layer beneath, as the launch dialog's, has the controller.
  late bool beneath;
  late BuildContext context;
  late NavigatorState navigator;

  setUp(() {
    resetGamepadClock();
    GamepadEventTranslator.debugOperatingSystem = 'android';
    beneath = false;
    GamepadNavigationManager.pushLayer(
      'launch',
      onActivate: () => beneath = true,
      onDeactivate: () => beneath = false,
      modal: true,
    );
  });

  tearDown(() {
    GamepadNavigationManager.popLayer('launch');
    expect(GamepadNavigationManager.stackDepth, 0);
    GamepadEventTranslator.debugOperatingSystem = null;
    restoreGamepadClock();
    FlutterLocalization.instance.translate('en', save: false);
  });

  Future<void> sendButton(WidgetTester tester, String key, double value) =>
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'xyz.luan/gamepads',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('onGamepadEvent', {
            'gamepadId': 'pad',
            'time': 0,
            'type': 'button',
            'key': key,
            'value': value,
          }),
        ),
        (_) {},
      );

  Future<void> press(WidgetTester tester, String button) async {
    advanceGamepadClock(const Duration(milliseconds: 600));
    await sendButton(tester, 'KEYCODE_$button', 0);
    await sendButton(tester, 'KEYCODE_$button', 1);
    await tester.pump();
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey key) async {
    advanceGamepadClock(const Duration(milliseconds: 600));
    await tester.sendKeyEvent(key);
    await tester.pump();
  }

  Future<void> open(
    WidgetTester tester, {
    Size window = const Size(1280, 720),
    double textScale = 1,
    SqliteConfigProvider? config,
  }) async {
    tester.view.physicalSize = window;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = MediaQuery(
      data: MediaQueryData(
        size: window,
        textScaler: TextScaler.linear(textScale),
      ),
      child: ScreenUtilInit(
        designSize: const Size(640, 480),
        minTextAdapt: true,
        splitScreenMode: true,
        builder: (_, _) => MaterialApp(
          theme: darkTheme,
          localizationsDelegates:
              FlutterLocalization.instance.localizationsDelegates,
          supportedLocales: FlutterLocalization.instance.supportedLocales,
          home: Builder(
            builder: (c) {
              context = c;
              navigator = Navigator.of(c);
              return const Scaffold(body: Text('games'));
            },
          ),
        ),
      ),
    );
    await tester.pumpWidget(
      config == null
          ? app
          : ChangeNotifierProvider<SqliteConfigProvider>.value(
              value: config,
              child: app,
            ),
    );
    await tester.pump();
  }

  final question = find.byType(SaveQuestionDialog);
  final notDownloaded = find.byType(SaveNotDownloadedDialog);
  Finder card(TwoWayOption option) => find.byKey(ValueKey(option));
  bool picked(WidgetTester tester, TwoWayOption option) =>
      tester.getSemantics(card(option)).flagsCollection.isSelected ==
      Tristate.isTrue;

  /// Asks which save; what is answered goes into the list returned.
  Future<List<PlayerChoice?>> ask(
    WidgetTester tester, {
    LaunchQuestion? about,
    Future<void>? withdrawn,
  }) async {
    final answers = <PlayerChoice?>[];
    unawaited(
      askWhichSave(_game)(
        context,
        about ?? _question(),
        withdrawn ?? Completer<void>().future,
      ).then(answers.add),
    );
    await tester.pumpAndSettle();
    return answers;
  }

  /// Asks whether to launch anyway.
  Future<List<bool?>> askAnyway(WidgetTester tester) async {
    final answers = <bool?>[];
    unawaited(
      askToLaunchWithThisDevice(_game)(
        context,
        Completer<void>().future,
      ).then(answers.add),
    );
    await tester.pumpAndSettle();
    return answers;
  }

  /// The question is over: gone, with the controller back beneath it.
  void expectOver() {
    expect(question, findsNothing);
    expect(notDownloaded, findsNothing);
    expect(beneath, isTrue);
    expect(find.text('games'), findsOneWidget);
  }

  group('the question shows', () {
    testWidgets('both sides, each with its time, and where the server\'s came '
        'from', (tester) async {
      await open(tester);
      await ask(tester);
      expect(find.text(_en(AppLocale.saveQuestionTitle)), findsOneWidget);
      expect(find.text('Alpha Quest'), findsOneWidget);
      expect(find.text(_en(AppLocale.saveQuestionBody)), findsOneWidget);
      Finder on(TwoWayOption option, String text) =>
          find.descendant(of: card(option), matching: find.text(text));
      expect(on(TwoWayOption.left, 'This device'), findsOneWidget);
      expect(on(TwoWayOption.left, '2026-05-04 9:05'), findsOneWidget);
      expect(on(TwoWayOption.right, 'Server'), findsOneWidget);
      expect(on(TwoWayOption.right, '2026-05-03 21:40'), findsOneWidget);
      expect(on(TwoWayOption.right, 'From Deck'), findsOneWidget);
      expect(find.text(_en(AppLocale.saveQuestionOtherKept)), findsOneWidget);
      expect(find.text(_en(AppLocale.saveQuestionCoversMore)), findsNothing);
      expect(find.text(_en(AppLocale.keptCopySharedCard)), findsNothing);
    });

    testWidgets('no time and no device where none is known', (tester) async {
      await open(tester);
      await ask(tester, about: _question([_save()]));
      for (final option in TwoWayOption.values) {
        expect(
          find.descendant(of: card(option), matching: find.byType(Text)),
          findsOneWidget,
        );
      }
    });

    testWidgets('what else the choice covers', (tester) async {
      await open(tester);
      await ask(tester, about: _question([_save(), _save(identity: _card)]));
      expect(find.text(_en(AppLocale.saveQuestionCoversMore)), findsOneWidget);
      expect(find.text(_en(AppLocale.keptCopySharedCard)), findsOneWidget);
    });

    testWidgets('times by the 12-hour clock where it is set', (tester) async {
      final config = _TwelveHours();
      addTearDown(config.dispose);
      await open(tester, config: config);
      await ask(tester);
      expect(find.text('2026-05-03 9:40 PM'), findsOneWidget);
    });

    testWidgets('today as today', (tester) async {
      await open(tester);
      final now = DateTime.now();
      final midnight = DateTime(now.year, now.month, now.day);
      await ask(tester, about: _question([_save(here: midnight)]));
      expect(
        find.text(
          formatSaveTime(midnight, now: now, use12Hour: false, text: _en),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('Today'), findsOneWidget);
    });

    testWidgets('neither side picked', (tester) async {
      final semantics = tester.ensureSemantics();
      await open(tester);
      await ask(tester);
      expect(picked(tester, TwoWayOption.left), isFalse);
      expect(picked(tester, TwoWayOption.right), isFalse);
      await press(tester, 'DPAD_RIGHT');
      expect(picked(tester, TwoWayOption.left), isFalse);
      expect(picked(tester, TwoWayOption.right), isTrue);
      await press(tester, 'DPAD_LEFT');
      expect(picked(tester, TwoWayOption.left), isTrue);
      expect(picked(tester, TwoWayOption.right), isFalse);
      semantics.dispose();
      await press(tester, 'BUTTON_B');
    });
  });

  group('the answer', () {
    final confirms = <(String, _Act)>[
      ('A', (t) => press(t, 'BUTTON_A')),
      ('Enter', (t) => key(t, LogicalKeyboardKey.enter)),
      ('Space', (t) => key(t, LogicalKeyboardKey.space)),
      ('the keypad\'s Enter', (t) => key(t, LogicalKeyboardKey.numpadEnter)),
      ('a remote\'s centre', (t) => key(t, LogicalKeyboardKey.select)),
      ('A as a key', (t) => key(t, LogicalKeyboardKey.gameButtonA)),
    ];
    final cancels = <(String, _Act)>[
      ('B', (t) => press(t, 'BUTTON_B')),
      ('Start', (t) => press(t, 'BUTTON_START')),
      ('Backspace', (t) => key(t, LogicalKeyboardKey.backspace)),
      ('Escape', (t) => key(t, LogicalKeyboardKey.escape)),
      ('a remote\'s menu', (t) => key(t, LogicalKeyboardKey.contextMenu)),
      ('B as a key', (t) => key(t, LogicalKeyboardKey.gameButtonB)),
      (
        'Back as a key',
        (t) async {
          await t.sendKeyEvent(
            LogicalKeyboardKey.goBack,
            physicalKey: PhysicalKeyboardKey.escape,
            platform: 'android',
          );
          await t.pump();
        },
      ),
      (
        'the system\'s back',
        (t) async {
          await t.binding.handlePopRoute();
          await t.pump();
        },
      ),
      (
        'the back swipe',
        (t) async {
          expect(GamepadNavigation.triggerBack(), isTrue);
          await t.pump();
        },
      ),
    ];
    final picks = <(String, _Act, _Act)>[
      (
        'the D-pad',
        (t) => press(t, 'DPAD_LEFT'),
        (t) => press(t, 'DPAD_RIGHT'),
      ),
      (
        'the arrow keys',
        (t) => key(t, LogicalKeyboardKey.arrowLeft),
        (t) => key(t, LogicalKeyboardKey.arrowRight),
      ),
    ];

    for (final (what, left, right) in picks) {
      testWidgets('is left for this device\'s and right for the server\'s, by '
          '$what', (tester) async {
        await open(tester);
        for (final (act, choice) in [
          (left, PlayerChoice.thisDevice),
          (right, PlayerChoice.server),
        ]) {
          final answers = await ask(tester);
          expect(beneath, isFalse);
          await act(tester);
          expect(answers, isEmpty);
          await press(tester, 'BUTTON_A');
          expect(answers, [choice]);
          expectOver();
        }
      });
    }

    testWidgets('is the one picked last, and picking one twice keeps it', (
      tester,
    ) async {
      await open(tester);
      final answers = await ask(tester);
      for (final button in ['DPAD_LEFT', 'DPAD_RIGHT', 'DPAD_RIGHT']) {
        await press(tester, button);
      }
      await press(tester, 'BUTTON_A');
      expect(answers, [PlayerChoice.server]);
    });

    for (final (name, confirm) in confirms) {
      testWidgets('is confirmed by $name, which does nothing while neither is '
          'picked', (tester) async {
        await open(tester);
        final answers = await ask(tester);
        await confirm(tester);
        expect(answers, isEmpty);
        expect(question, findsOneWidget);
        await press(tester, 'DPAD_RIGHT');
        await confirm(tester);
        expect(answers, [PlayerChoice.server]);
        expectOver();
      });
    }

    for (final (name, cancel) in cancels) {
      testWidgets('is none by $name, picked or not', (tester) async {
        await open(tester);
        for (final pick in [false, true]) {
          final answers = await ask(tester);
          if (pick) await press(tester, 'DPAD_RIGHT');
          await cancel(tester);
          expect(answers, [null]);
          expectOver();
        }
      });
    }

    testWidgets('by touch: a tap picks, the next on that card confirms', (
      tester,
    ) async {
      await open(tester);
      final answers = await ask(tester);
      await tester.tap(card(TwoWayOption.left));
      await tester.pump();
      await tester.tap(card(TwoWayOption.right));
      await tester.pump();
      expect(answers, isEmpty);
      await tester.tap(card(TwoWayOption.right));
      await tester.pump();
      expect(answers, [PlayerChoice.server]);
      expectOver();
    });

    testWidgets(
      'by touch: "Use this save" confirms the card picked, and "Don\'t '
      'launch" is none',
      (tester) async {
        await open(tester);
        final use = find.text(_en(AppLocale.saveQuestionUse));
        final dont = find.text(_en(AppLocale.saveQuestionDontLaunch));
        var answers = await ask(tester);
        await tester.tap(use, warnIfMissed: false);
        await tester.pump();
        expect(answers, isEmpty);
        await tester.tap(card(TwoWayOption.left));
        await tester.pump();
        await tester.tap(use);
        await tester.pump();
        expect(answers, [PlayerChoice.thisDevice]);
        expectOver();

        answers = await ask(tester);
        await tester.tap(dont);
        await tester.pump();
        expect(answers, [null]);
        expectOver();
      },
    );

    testWidgets('isn\'t given by a tap outside, nor by Select, which opens '
        'nothing', (tester) async {
      var opened = false;
      GamepadNavigation.globalSelectTap = () => opened = true;
      // Off Android, Select isn't reported the other way round.
      Future<void> select() async {
        advanceGamepadClock(const Duration(seconds: 1));
        await sendButton(tester, 'KEYCODE_BUTTON_SELECT', 1);
        await sendButton(tester, 'KEYCODE_BUTTON_SELECT', 0);
        await tester.pump();
      }

      addTearDown(() => GamepadNavigation.globalSelectTap = null);
      await open(tester);
      final answers = await ask(tester);
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      await select();
      expect(opened, isFalse);
      expect(answers, isEmpty);
      expect(question, findsOneWidget);
      await press(tester, 'BUTTON_B');
      // Elsewhere it does open.
      final elsewhere = GamepadNavigation();
      elsewhere
        ..initialize()
        ..activate();
      addTearDown(elsewhere.dispose);
      await tester.pump();
      await select();
      expect(opened, isTrue);
    });

    testWidgets('isn\'t given by a button or a key held since before', (
      tester,
    ) async {
      await open(tester);
      advanceGamepadClock(const Duration(seconds: 1));
      final answers = await ask(tester);
      // Off Android a button acts when let go: not one pressed before the
      // question came. That Android's repeats of a held button are no presses
      // is android_keycode_buttons_test's to show.
      // Past the pause every new layer makes.
      advanceGamepadClock(const Duration(milliseconds: 500));
      await tester.tap(card(TwoWayOption.left));
      await sendButton(tester, 'KEYCODE_BUTTON_A', 1);
      await tester.pump();
      expect(answers, isEmpty);

      await press(tester, 'BUTTON_B');
      expect(answers, [null]);

      for (final held in [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.space,
        LogicalKeyboardKey.select,
      ]) {
        final answers = await ask(tester);
        // No card takes the focus, where a held key would press it.
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        advanceGamepadClock(const Duration(seconds: 1));
        await tester.sendKeyDownEvent(held);
        await tester.tap(card(TwoWayOption.left));
        await tester.pump();
        for (var i = 0; i < 5; i++) {
          advanceGamepadClock(const Duration(milliseconds: 200));
          await tester.sendKeyRepeatEvent(held);
        }
        await tester.sendKeyUpEvent(held);
        await tester.pump();
        expect(answers, isEmpty, reason: '$held');
        await press(tester, 'BUTTON_B');
        expect(answers, [null]);
      }
    });
  });

  group('the contract', () {
    testWidgets('the layer is over a modal one, and released before the '
        'answer is given', (tester) async {
      await open(tester);
      for (final end in ['BUTTON_A', 'BUTTON_B', 'withdrawn']) {
        final withdrawn = Completer<void>();
        (bool, bool)? atAnswer;
        unawaited(
          askWhichSave(_game)(context, _question(), withdrawn.future).then(
            (_) => atAnswer = (beneath, ModalRoute.of(context)!.isCurrent),
          ),
        );
        await tester.pumpAndSettle();
        expect(beneath, isFalse);
        await press(tester, 'DPAD_LEFT');
        if (end == 'withdrawn') {
          withdrawn.complete();
          // No frame needed.
          await tester.idle();
        } else {
          await press(tester, end);
        }
        expect(atAnswer, (true, true), reason: end);
        await tester.pump();
        expectOver();
      }
    });

    testWidgets('withdrawn before its first frame, it never shows', (
      tester,
    ) async {
      await open(tester);
      final answers = <PlayerChoice?>[];
      unawaited(
        askWhichSave(_game)(
          context,
          _question(),
          Future.value(),
        ).then(answers.add),
      );
      await tester.idle();
      expect(answers, [null]);
      await tester.pumpAndSettle();
      expectOver();
    });

    testWidgets('it answers once, whatever comes after', (tester) async {
      await open(tester);
      final withdrawn = Completer<void>();
      final answers = await ask(tester, withdrawn: withdrawn.future);
      await press(tester, 'DPAD_RIGHT');
      advanceGamepadClock(const Duration(seconds: 1));
      // The key reaches the dialog twice, and the question is withdrawn.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
      withdrawn.complete();
      await tester.pumpAndSettle();
      expect(answers, [PlayerChoice.server]);
      expectOver();
    });

    testWidgets('it answers when someone else takes it off the screen', (
      tester,
    ) async {
      for (final remove in <void Function()>[
        () => navigator.pop(),
        () => navigator.popUntil((route) => route.isFirst),
        () => navigator.removeRoute(ModalRoute.of(tester.element(question))!),
      ]) {
        await open(tester);
        final answers = await ask(tester);
        remove();
        await tester.pumpAndSettle();
        expect(answers, [null]);
        expectOver();
      }
    });

    testWidgets('it answers when the app\'s whole tree goes', (tester) async {
      await open(tester);
      final answers = await ask(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(answers, [null]);
      expect(beneath, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('it leaves a dialog opened over it', (tester) async {
      await open(tester);
      final withdrawn = Completer<void>();
      final answers = await ask(tester, withdrawn: withdrawn.future);
      unawaited(
        showDialog<void>(context: context, builder: (_) => const Text('other')),
      );
      await tester.pumpAndSettle();
      withdrawn.complete();
      await tester.pumpAndSettle();
      expect(answers, [null]);
      expect(question, findsNothing);
      expect(find.text('other'), findsOneWidget);
    });

    testWidgets('a game with no name is called by its file', (tester) async {
      await open(tester);
      unawaited(
        askWhichSave(_game.copyWith(name: ''))(
          context,
          _question(),
          Completer<void>().future,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('alpha.sfc'), findsOneWidget);
      await press(tester, 'BUTTON_B');
    });
  });

  group('the server\'s save not downloaded', () {
    testWidgets('says so and what comes of it, with neither picked', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await open(tester);
      await askAnyway(tester);
      expect(find.text('Alpha Quest'), findsOneWidget);
      expect(find.text(_en(AppLocale.saveNotDownloaded)), findsOneWidget);
      expect(find.text(_en(AppLocale.saveNotDownloadedLaunch)), findsOneWidget);
      expect(find.text(_en(AppLocale.saveQuestionDontLaunch)), findsOneWidget);
      expect(picked(tester, TwoWayOption.left), isFalse);
      expect(picked(tester, TwoWayOption.right), isFalse);
      semantics.dispose();
      await press(tester, 'BUTTON_B');
    });

    testWidgets('launches only when that is picked and confirmed', (
      tester,
    ) async {
      await open(tester);
      for (final (buttons, launches) in [
        (['BUTTON_A', 'DPAD_LEFT', 'BUTTON_A'], true),
        (['DPAD_LEFT', 'DPAD_RIGHT', 'BUTTON_A'], false),
        (['DPAD_LEFT', 'BUTTON_B'], false),
        (['BUTTON_B'], false),
      ]) {
        final answers = await askAnyway(tester);
        for (final button in buttons) {
          expect(answers, isEmpty);
          await press(tester, button);
        }
        expect(answers, [launches], reason: '$buttons');
        expectOver();
      }
    });

    testWidgets('by touch', (tester) async {
      await open(tester);
      final answers = await askAnyway(tester);
      await tester.tap(card(TwoWayOption.left));
      await tester.pump();
      expect(answers, isEmpty);
      await tester.tap(find.text(_en(AppLocale.confirm)));
      await tester.pump();
      expect(answers, [true]);
      expectOver();
    });
  });

  group('fits', () {
    final long = _game.copyWith(
      name:
          'The Legendary Adventures of the Extremely Long Title: Chapter Two, '
          'Gold Edition (Europe) (En,Fr,De,Es,It)',
    );
    final everything = _question([
      _save(here: _here, there: _there, name: 'M' * 40),
      _save(identity: _card),
    ]);

    // The Thor's main screen and its small second one, and the smallest seen.
    for (final (window, scale) in const [
      (Size(832, 468), 1.3),
      (Size(620, 540), 1.3),
      (Size(640, 480), 1.4),
      (Size(480, 320), 1.3),
      (Size(1920, 1080), 1.0),
    ]) {
      final name = '${window.width.toInt()}×${window.height.toInt()} at $scale';
      testWidgets('$name, in every language', (tester) async {
        await open(tester, window: window, textScale: scale);
        final screen = Offset.zero & window;
        void expectInView(Finder finder) {
          final rect = tester.getRect(finder);
          expect(screen.contains(rect.topLeft), isTrue, reason: '$rect');
          expect(
            screen.contains(rect.bottomRight - const Offset(1, 1)),
            isTrue,
            reason: '$rect',
          );
        }

        for (final language in AppLocale.supportedLanguages.keys) {
          FlutterLocalization.instance.translate(language, save: false);
          final withdrawn = Completer<void>();
          unawaited(askWhichSave(long)(context, everything, withdrawn.future));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: language);
          expect(find.byType(GamepadControl), findsNWidgets(2));
          expectInView(find.byType(GamepadControl).first);
          expectInView(find.byType(GamepadControl).last);
          // Both sides can be compared without scrolling.
          for (final option in TwoWayOption.values) {
            expect(
              tester.getRect(card(option)).bottom,
              lessThan(tester.getRect(find.byType(GamepadControl).first).top),
              reason: language,
            );
          }
          withdrawn.complete();
          await tester.pumpAndSettle();

          final over = Completer<void>();
          unawaited(askToLaunchWithThisDevice(long)(context, over.future));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: language);
          expectInView(find.byType(GamepadControl));
          over.complete();
          await tester.pumpAndSettle();
        }
      });
    }

    testWidgets('a text too long for the screen scrolls with up and down', (
      tester,
    ) async {
      await open(tester, window: const Size(480, 272), textScale: 1.4);
      FlutterLocalization.instance.translate('de', save: false);
      final answers = <PlayerChoice?>[];
      unawaited(
        askWhichSave(long)(
          context,
          everything,
          Completer<void>().future,
        ).then(answers.add),
      );
      await tester.pumpAndSettle();
      final scroll = tester
          .state<ScrollableState>(
            find.descendant(of: question, matching: find.byType(Scrollable)),
          )
          .position;
      expect(scroll.maxScrollExtent, greaterThan(0));
      for (var i = 0; i < 10; i++) {
        await press(tester, 'DPAD_DOWN');
        await tester.pumpAndSettle();
      }
      expect(scroll.pixels, scroll.maxScrollExtent);
      for (var i = 0; i < 10; i++) {
        await press(tester, 'DPAD_UP');
        await tester.pumpAndSettle();
      }
      expect(scroll.pixels, 0);
      expect(answers, isEmpty);
      await press(tester, 'BUTTON_B');
      expect(answers, [null]);
    });
  });
}
