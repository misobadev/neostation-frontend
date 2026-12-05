import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/collections_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/screens/game_screen/android_apps/android_options_dialog.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'gamepad_test_clock.dart';
import 'support/plugin_channel_mocks.dart';

/// The Android board's Start panel is where apps are hidden and restored:
/// the app under the grid's cursor can be hidden or filed in collections, and
/// every hidden app is listed with a way back.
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

  // A dotted package name, as every real one is: hiding must key on the whole
  // package, not on a name with its "extension" stripped.
  const chrome = GameModel(
    romname: 'com.android',
    realname: 'Chrome',
    name: 'Chrome',
    descriptions: {},
    year: '',
    developer: '',
    publisher: '',
    genre: '',
    players: '',
    rating: 0,
    romPath: 'com.android.chrome',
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
    // The collections tables (v139) and their smart columns (v163).
    await SqliteMigrations.migrateToVersion(db.rawDb, 139);
    await SqliteMigrations.migrateToVersion(db.rawDb, 163);
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) "
      "VALUES ('android', 'Android', 'android')",
    );
  });

  tearDown(() async {
    restoreGamepadClock();
    await dbHelper.tearDown();
  });

  Future<void> addApp(String package, String label, {bool hidden = false}) =>
      db.execute(
        'INSERT INTO user_roms (rom_path, filename, app_system_id, title_name, '
        'is_hidden) VALUES (?, ?, ?, ?, ?)',
        [package, package, 'android', label, hidden ? 1 : 0],
      );

  Future<Map<String, int>> hiddenFlags() async {
    final rows = await db.rawQuery(
      "SELECT rom_path, is_hidden FROM user_roms WHERE app_system_id = 'android'",
    );
    return {
      for (final row in rows)
        row['rom_path'] as String: (row['is_hidden'] as int?) ?? 0,
    };
  }

  Future<void> addCollection(String id, String name, {String? rules}) =>
      db.execute(
        'INSERT INTO user_collections (id, name, collection_type, rules_json) '
        'VALUES (?, ?, ?, ?)',
        [id, name, rules == null ? 'manual' : 'smart', rules],
      );

  Future<Map<String, Set<String>>> members() async {
    final rows = await db.rawQuery(
      'SELECT collection_id, rom_path FROM user_collection_items',
    );
    final byCollection = <String, Set<String>>{};
    for (final row in rows) {
      byCollection
          .putIfAbsent(row['collection_id'] as String, () => {})
          .add(row['rom_path'] as String);
    }
    return byCollection;
  }

  /// Opens the panel the way the grid does, from a button on the page.
  Future<int Function()> openPanel(
    WidgetTester tester, {
    GameModel? focusedApp = chrome,
  }) async {
    var changes = 0;
    final collections = CollectionsProvider();
    await collections.load();
    addTearDown(collections.dispose);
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
              ChangeNotifierProvider<CollectionsProvider>.value(
                value: collections,
              ),
            ],
            child: MaterialApp(
              localizationsDelegates:
                  FlutterLocalization.instance.localizationsDelegates,
              supportedLocales: FlutterLocalization.instance.supportedLocales,
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => showAndroidOptionsDialog(
                      context,
                      system: androidSystem,
                      focusedApp: focusedApp,
                      onAppsChanged: () async => changes++,
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    // Past the navigator's activation grace.
    advanceGamepadClock(const Duration(milliseconds: 250));
    await tester.pump();
    return () => changes;
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pump();
    advanceGamepadClock(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
  }

  testWidgets('lists the hidden apps by name, with Unhide All for two', (
    tester,
  ) async {
    await addApp('com.android.chrome', 'Chrome');
    await addApp('org.zeta', 'Zeta', hidden: true);
    await addApp('org.alpha', 'Alpha', hidden: true);

    await openPanel(tester);

    expect(find.text('Hide App'), findsOneWidget);
    expect(find.text('HIDDEN APPS'), findsOneWidget);
    expect(find.text('Unhide All'), findsOneWidget);
    // Sorted by name, whatever order the rows were stored in.
    final alpha = tester.getTopLeft(find.text('Alpha')).dy;
    final zeta = tester.getTopLeft(find.text('Zeta')).dy;
    expect(alpha, lessThan(zeta));
  });

  testWidgets('hides the focused app from the pad and closes', (tester) async {
    await addApp('com.android.chrome', 'Chrome');
    await addApp('com.android', 'Not Chrome');

    final changes = await openPanel(tester);
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.enter);

    expect(await hiddenFlags(), {'com.android.chrome': 1, 'com.android': 0});
    expect(changes(), 1);
    expect(find.text('Hide App'), findsNothing);
  });

  testWidgets('tapping a hidden app restores it and drops Unhide All', (
    tester,
  ) async {
    await addApp('org.alpha', 'Alpha', hidden: true);
    await addApp('org.zeta', 'Zeta', hidden: true);

    final changes = await openPanel(tester);
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();

    expect(await hiddenFlags(), {'org.alpha': 0, 'org.zeta': 1});
    expect(changes(), 1);
    expect(find.text('Alpha'), findsNothing);
    expect(find.text('Zeta'), findsOneWidget);
    expect(find.text('Unhide All'), findsNothing);
  });

  testWidgets('Unhide All restores every hidden app', (tester) async {
    await addApp('com.android.chrome', 'Chrome');
    await addApp('org.alpha', 'Alpha', hidden: true);
    await addApp('org.zeta', 'Zeta', hidden: true);

    await openPanel(tester);
    // Card size, Hide App, New collection, Alpha, Zeta, Unhide All.
    for (var i = 0; i < 5; i++) {
      await press(tester, LogicalKeyboardKey.arrowDown);
    }
    await press(tester, LogicalKeyboardKey.enter);

    expect((await hiddenFlags()).values, everyElement(0));
    expect(find.text('HIDDEN APPS'), findsNothing);
  });

  testWidgets('offers no Hide or Add to rows when the grid is empty', (
    tester,
  ) async {
    await addCollection('c1', 'Couch');
    await openPanel(tester, focusedApp: null);

    expect(find.text('Hide App'), findsNothing);
    expect(find.text('ADD TO…'), findsNothing);
    expect(find.text('Couch'), findsNothing);
    expect(find.text('HIDDEN APPS'), findsNothing);
  });

  testWidgets('lists manual collections, ticked where the app is filed', (
    tester,
  ) async {
    await addApp('com.android.chrome', 'Chrome');
    await addCollection('c1', 'Couch');
    await addCollection('c2', 'Tools');
    await addCollection('c3', 'Smart', rules: '{"match":"all","rules":[]}');
    await db.execute(
      'INSERT INTO user_collection_items (collection_id, rom_path) '
      "VALUES ('c2', 'com.android.chrome')",
    );

    await openPanel(tester);
    await tester.pumpAndSettle();

    expect(find.text('ADD TO…'), findsOneWidget);
    expect(find.text('New collection…'), findsOneWidget);
    // A smart collection is a rule; nothing is filed in it by hand.
    expect(find.text('Smart'), findsNothing);

    Icon boxOf(String name) => tester.widget<Icon>(
      find
          .descendant(
            of: find.ancestor(of: find.text(name), matching: find.byType(Row)),
            matching: find.byType(Icon),
          )
          .last,
    );
    expect(boxOf('Couch').icon, Symbols.check_box_outline_blank_rounded);
    expect(boxOf('Tools').icon, Symbols.check_box_rounded);
  });

  /// Lets a membership write finish: the refresh it awaits runs on a
  /// debounce timer (fake time) and evaluates smart rules off the UI isolate
  /// (real time), so both clocks have to move.
  Future<void> settleWrites(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 400));
    }
    await tester.pumpAndSettle();
  }

  testWidgets('a tap files the app by package, and a second takes it out', (
    tester,
  ) async {
    await addApp('com.android.chrome', 'Chrome');
    await addCollection('c1', 'Couch');

    await openPanel(tester);
    await tester.tap(find.text('Couch'));
    await settleWrites(tester);

    expect(await members(), {
      'c1': {'com.android.chrome'},
    });

    await tester.tap(find.text('Couch'));
    await settleWrites(tester);

    expect(await members(), isEmpty);
    // The panel stays open for the next tick.
    expect(find.text('Couch'), findsOneWidget);
  });

  testWidgets('the pad files the app in a collection and takes it out', (
    tester,
  ) async {
    await addApp('com.android.chrome', 'Chrome');
    await addCollection('c1', 'Couch');

    await openPanel(tester);
    await tester.pumpAndSettle();
    // Card size, Hide App, Couch, New collection.
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.enter);
    await settleWrites(tester);

    expect(await members(), {
      'c1': {'com.android.chrome'},
    });

    advanceGamepadClock(const Duration(milliseconds: 200));
    await press(tester, LogicalKeyboardKey.enter);
    await settleWrites(tester);

    expect(await members(), isEmpty);
    expect(await hiddenFlags(), {'com.android.chrome': 0});
  });

  testWidgets('New collection makes one with the app in it', (tester) async {
    await addApp('com.android.chrome', 'Chrome');

    await openPanel(tester);
    await tester.tap(find.text('New collection…'));
    await settleWrites(tester);

    final rows = await db.rawQuery('SELECT id, name FROM user_collections');
    expect(rows.single['name'], 'Collection 1');
    expect(await members(), {
      rows.single['id']: {'com.android.chrome'},
    });
    // Listed, and ticked, without reopening the panel.
    expect(find.text('Collection 1'), findsOneWidget);
  });
}
