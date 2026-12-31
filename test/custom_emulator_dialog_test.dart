import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/custom_emulator_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/services/launcher_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/widgets/custom_emulator/custom_emulator_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'gamepad_test_clock.dart';

/// The add/edit form, driven with a keyboard the way a controller drives it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final dbHelper = DatabaseTestHelper();
  late DatabaseAdapter db;
  const system = SystemModel(
    id: 'psp',
    folderName: 'psp',
    realName: 'PSP',
    iconImage: '',
    color: '#000000',
    extensions: ['iso', 'cso'],
  );
  var activities = <Map<String, Object>>[];

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    SfxService().setEnabled(false);
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [const MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() async {
    resetGamepadClock();
    db = await dbHelper.setUp();
    await db.execute(
      "INSERT OR IGNORE INTO app_os (id, name) VALUES (2, 'android')",
    );
    LauncherService.platformOverride = 'android';
    // Leaves the asset in the bundle's cache: reading it takes real I/O, which
    // never finishes under a widget test's fake clock.
    await LauncherService.instance.loadSystemConfig('psp.json');
    activities = [
      {'name': 'org.fork.Home', 'isLauncher': true, 'opensFiles': false},
      {
        'name': 'org.ppsspp.ppsspp.PpssppActivity',
        'isLauncher': false,
        'opensFiles': false,
      },
    ];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('xyz.luan/gamepads'),
      (call) async => <dynamic>[],
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.neogamelab.neostation/game'),
      (call) async => switch (call.method) {
        'getInstalledApps' => [
          {'name': 'Calculator', 'package': 'com.calc'},
          {'name': 'PSP Fork', 'package': 'org.fork'},
        ],
        'getPackageActivities' => activities,
        _ => null,
      },
    );
  });

  tearDown(() async {
    LauncherService.platformOverride = null;
    await dbHelper.tearDown();
  });

  CustomEmulatorResult? result;

  Future<void> settle(WidgetTester tester) async {
    // Real I/O: the systems JSON and the database. Each await in the form
    // needs its own turn outside the fake clock, hence the rounds.
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester tester, {
    CustomEmulatorModel? existing,
  }) async {
    result = null;
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(640, 360),
        builder: (context, _) => MaterialApp(
          localizationsDelegates:
              FlutterLocalization.instance.localizationsDelegates,
          supportedLocales: FlutterLocalization.instance.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async => result = await CustomEmulatorDialog.show(
                  context,
                  system: system,
                  existing: existing,
                  isAndroid: true,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await settle(tester);
    advanceGamepadClock(const Duration(seconds: 1));
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    advanceGamepadClock(const Duration(seconds: 1));
    await tester.sendKeyEvent(key);
    await settle(tester);
  }

  String text(WidgetTester tester, String field) =>
      tester.widget<TextField>(find.byKey(ValueKey(field))).controller!.text;

  Future<List<Map<String, Object?>>> saved() =>
      db.query('user_custom_emulators');

  testWidgets('adds a fork using only the D-pad and A', (tester) async {
    await open(tester);
    expect(find.text('Add Custom Emulator'), findsOneWidget);

    await press(tester, LogicalKeyboardKey.enter); // open the app list
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.enter); // PSP Fork

    expect(text(tester, 'name'), 'PSP Fork');
    expect(find.textContaining('This app launches like'), findsOneWidget);

    for (var i = 0; i < 4; i++) {
      await press(tester, LogicalKeyboardKey.arrowDown);
    }
    await press(tester, LogicalKeyboardKey.enter); // Save

    expect(find.byType(CustomEmulatorDialog), findsNothing);
    expect(result?.deleted, isFalse);
    final emulator = CustomEmulatorModel.fromMap(
      (await tester.runAsync(saved))!.single,
    );
    expect(emulator.name, 'PSP Fork');
    expect(emulator.androidComponent, (
      package: 'org.fork',
      activity: 'org.ppsspp.ppsspp.PpssppActivity',
    ));
    expect(emulator.basedOn, startsWith('psp.'));
  });

  testWidgets('warns about an app that opens no files', (tester) async {
    activities = [
      {'name': 'com.calc.Home', 'isLauncher': true, 'opensFiles': false},
    ];
    await open(tester);
    await press(tester, LogicalKeyboardKey.enter);
    await press(tester, LogicalKeyboardKey.enter); // Calculator

    expect(
      find.textContaining('does not say it can open game files'),
      findsOneWidget,
    );
  });

  testWidgets('will not save without an app, or without the game', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.byKey(const ValueKey('save')));
    await settle(tester);
    expect(find.text('Choose the emulator first.'), findsOneWidget);

    await press(tester, LogicalKeyboardKey.enter);
    await press(tester, LogicalKeyboardKey.enter);
    await tester.enterText(find.byKey(const ValueKey('arguments')), '--x');
    await tester.tap(find.byKey(const ValueKey('save')));
    await settle(tester);

    expect(find.textContaining('must include the game'), findsOneWidget);
    expect(await tester.runAsync(saved), isEmpty);
  });

  group('editing', () {
    const existing = CustomEmulatorModel(
      uniqueId: 'psp.custom.mine-1',
      systemFolderName: 'psp',
      osName: 'android',
      name: 'Mine',
      basedOn: 'psp.gone',
      launchConfig: {
        'keep_saf_uri': true,
        'launch_arguments': '-n org.fork/org.fork.Hidden -d "{file.uri}"',
      },
    );

    testWidgets('saving untouched changes nothing', (tester) async {
      await open(tester, existing: existing);
      // Not a screen the form would find itself, so it is shown.
      expect(text(tester, 'arguments'), startsWith('-n org.fork/'));

      await tester.tap(find.byKey(const ValueKey('save')));
      await settle(tester);
      expect(result?.emulator.toMap(), existing.toMap());
    });

    testWidgets('delete asks first', (tester) async {
      await open(tester, existing: existing);
      await tester.tap(find.byKey(const ValueKey('delete')));
      await settle(tester);
      expect(find.text('Delete custom emulator?'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.enter);
      expect(result?.deleted, isTrue);
    });
  });
}
