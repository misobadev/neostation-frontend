import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/screens/romm_screen/romm_options_menu.dart';
import 'package:neostation/widgets/romm_browse_footer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gamepad_test_clock.dart';
import 'support/plugin_channel_mocks.dart';

/// The RomM browser's Start menu (View Game Info, View Mode, Sync all), which
/// replaced the footer's Y and X buttons.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    installDefaultPluginMocks();
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  String en(String key) => AppLocale.en[key] as String;

  Widget app(Widget home) => ScreenUtilInit(
    designSize: const Size(1280, 720),
    builder: (context, _) => MaterialApp(
      localizationsDelegates:
          FlutterLocalization.instance.localizationsDelegates,
      supportedLocales: FlutterLocalization.instance.supportedLocales,
      home: home,
    ),
  );

  const items = [
    RommMenuItem(
      action: RommMenuAction.gameInfo,
      label: 'View Game Info',
      icon: Symbols.info_rounded,
    ),
    RommMenuItem(
      action: RommMenuAction.viewMode,
      label: 'View Mode',
      description: 'Grid View',
      icon: Symbols.grid_view_rounded,
    ),
    RommMenuItem(
      action: RommMenuAction.syncAll,
      label: 'Sync all',
      icon: Symbols.sync_rounded,
    ),
  ];

  /// Opens the menu and returns what it handed back, once it closes.
  Future<List<RommMenuAction?>> openMenu(WidgetTester tester) async {
    final results = <RommMenuAction?>[];
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async => results.add(
                await showRommOptionsMenu(context: context, items: items),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return results;
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    advanceGamepadClock(const Duration(milliseconds: 400));
    await tester.sendKeyEvent(key);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('lists the entries under the Options title', (tester) async {
    await openMenu(tester);

    expect(find.text(en(AppLocale.hintOptions)), findsOneWidget);
    expect(find.text('View Game Info'), findsOneWidget);
    expect(find.text('View Mode'), findsOneWidget);
    expect(find.text('Grid View'), findsOneWidget);
    expect(find.text('Sync all'), findsOneWidget);
  });

  testWidgets('the D-pad and A pick an entry', (tester) async {
    resetGamepadClock();
    addTearDown(restoreGamepadClock);
    final results = await openMenu(tester);

    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(results, [RommMenuAction.syncAll]);
    expect(find.byType(RommOptionsMenu), findsNothing);
  });

  testWidgets('B closes without picking anything', (tester) async {
    resetGamepadClock();
    addTearDown(restoreGamepadClock);
    final results = await openMenu(tester);

    await press(tester, LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(results, [null]);
    expect(find.byType(RommOptionsMenu), findsNothing);
  });

  testWidgets('a tap picks the entry tapped', (tester) async {
    final results = await openMenu(tester);

    await tester.tap(find.text('View Mode'));
    await tester.pumpAndSettle();

    expect(results, [RommMenuAction.viewMode]);
  });

  group('RommBrowseFooter', () {
    Future<void> pumpFooter(WidgetTester tester, {VoidCallback? onOptions}) =>
        tester.pumpWidget(
          app(
            Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: RommBrowseFooter(
                  label: 'Super Quest',
                  confirmLabel: en(AppLocale.download),
                  onConfirm: () {},
                  onBack: () {},
                  onOptions: onOptions,
                ),
              ),
            ),
          ),
        );

    bool shows(String asset) => find
        .byWidgetPredicate(
          (w) =>
              w is Image &&
              w.image is AssetImage &&
              (w.image as AssetImage).assetName == asset,
        )
        .evaluate()
        .isNotEmpty;

    testWidgets('offers Start for Options, and no Y or X', (tester) async {
      var opened = 0;
      await pumpFooter(tester, onOptions: () => opened++);

      expect(find.text(en(AppLocale.hintOptions)), findsOneWidget);
      expect(shows('assets/images/gamepad/Xbox_Menu_button.png'), isTrue);
      expect(shows('assets/images/gamepad/Xbox_Y_button.png'), isFalse);
      expect(shows('assets/images/gamepad/Xbox_X_button.png'), isFalse);

      await tester.tap(find.text(en(AppLocale.hintOptions)));
      expect(opened, 1);
    });

    testWidgets('leaves Options out with nothing to offer', (tester) async {
      await pumpFooter(tester);

      expect(find.text(en(AppLocale.hintOptions)), findsNothing);
      expect(find.text(en(AppLocale.download)), findsOneWidget);
    });
  });

  group('RommProvider.platformLabelFor', () {
    RommRom rom({String? platformName}) => RommRom(
      id: 1,
      name: 'Game',
      platformId: 7,
      platformSlug: 'gb',
      platformName: platformName,
      fsName: 'Game.gb',
      fsNameNoExt: 'Game',
      fsExtension: 'gb',
    );

    test('names the system RomM gave the game', () {
      final provider = RommProvider();
      addTearDown(provider.dispose);
      expect(
        provider.platformLabelFor(rom(platformName: 'Game Boy')),
        'Game Boy',
      );
    });

    test('falls back to the slug when nothing names it', () {
      final provider = RommProvider();
      addTearDown(provider.dispose);
      expect(provider.platformLabelFor(rom()), 'gb');
    });
  });
}
