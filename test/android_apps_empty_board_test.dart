import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/collections_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/screens/game_screen/android_apps/android_apps_grid.dart';
import 'package:neostation/services/gamepad/gamepad_navigation_manager.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'gamepad_test_clock.dart';
import 'support/plugin_channel_mocks.dart';

/// Hiding the last visible app leaves the board with no cards. The grid view
/// that owns the board's controller layer is gone then, so the empty board
/// needs its own: without it Start, the way back to the hidden apps, did
/// nothing.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dbHelper = DatabaseTestHelper();
  late dynamic db;

  const androidSystem = SystemModel(
    id: 'android',
    realName: 'Android',
    folderName: 'android',
    iconImage: '',
    color: '#000000',
  );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    SfxService().setEnabled(false);
    installDefaultPluginMocks();
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() async {
    resetGamepadClock();
    db = await dbHelper.setUp();
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) "
      "VALUES ('android', 'Android', 'android')",
    );
  });

  tearDown(() async {
    restoreGamepadClock();
    await dbHelper.tearDown();
  });

  Future<void> pumpEmptyBoard(
    WidgetTester tester, {
    bool embedded = false,
    VoidCallback? onPreviousTab,
    VoidCallback? onNextTab,
  }) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1920, 1080)),
        child: ScreenUtilInit(
          designSize: const Size(1920, 1080),
          builder: (context, _) => MultiProvider(
            providers: [
              ChangeNotifierProvider<SqliteConfigProvider>(
                create: (_) => SqliteConfigProvider(),
              ),
              ChangeNotifierProvider<CollectionsProvider>(
                create: (_) => CollectionsProvider(),
              ),
            ],
            child: MaterialApp(
              localizationsDelegates:
                  FlutterLocalization.instance.localizationsDelegates,
              supportedLocales: FlutterLocalization.instance.supportedLocales,
              home: AndroidAppsGrid(
                system: androidSystem,
                embedded: embedded,
                onPreviousTab: onPreviousTab,
                onNextTab: onNextTab,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    advanceGamepadClock(const Duration(milliseconds: 250));
    await tester.pump();
  }

  testWidgets('Start opens the options on a board whose apps are all hidden', (
    tester,
  ) async {
    await db.execute(
      'INSERT INTO user_roms (rom_path, filename, app_system_id, title_name, '
      "is_hidden) VALUES ('com.android.chrome', 'com.android.chrome', "
      "'android', 'Chrome', 1)",
    );
    final depthBefore = GamepadNavigationManager.stackDepth;

    await pumpEmptyBoard(tester);

    expect(GamepadNavigationManager.stackDepth, depthBefore + 1);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.text('HIDDEN APPS'), findsOneWidget);
    expect(find.text('Chrome'), findsOneWidget);
  });
  for (final embedded in [false, true]) {
    testWidgets(
      'empty board tab actions are ${embedded ? "enabled in the root tab" : "unbound on a pushed route"}',
      (tester) async {
        var previous = 0;
        var next = 0;
        await pumpEmptyBoard(
          tester,
          embedded: embedded,
          onPreviousTab: () => previous++,
          onNextTab: () => next++,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
        advanceGamepadClock(const Duration(milliseconds: 250));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
        await tester.pump();

        expect(previous, embedded ? 1 : 0);
        expect(next, embedded ? 1 : 0);
      },
    );
  }
}
