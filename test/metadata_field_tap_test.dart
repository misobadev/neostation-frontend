import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/scraper_repository.dart';
import 'package:neostation/screens/game_screen/game_settings_dialog/game_settings_scrapping_tab.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/chrome_surface.dart';
import 'package:neostation/themes/corner_radii.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

/// Editing a game's metadata by touch (Scrapping tab): a tap on a field
/// opens it for typing, as A does from the controller. Reported on a Galaxy
/// Tab editing an installed Android app, where tapping did nothing.

const _android = SystemModel(
  id: 'android',
  folderName: 'android',
  realName: 'Android',
  iconImage: '',
  color: '#000000',
  folders: ['android'],
);

const _app = GameModel(
  romname: 'com.example.app',
  realname: 'Example App',
  name: 'Example App',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: 'com.example.app',
  systemId: 'android',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final helper = DatabaseTestHelper();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
    SfxService().setEnabled(false);
  });

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
  });

  tearDown(() async => helper.tearDown());

  String en(String key) => AppLocale.en[key] as String;
  final tabKey = GlobalKey<GameSettingsScrappingTabState>();

  Future<void> mount(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ChangeNotifierProvider<RommProvider>.value(
        value: RommProvider(),
        child: ScreenUtilInit(
          designSize: const Size(640, 480),
          builder: (context, child) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            theme: ThemeData(
              extensions: [ChromeSurface.standard(), CornerRadii.m()],
            ),
            home: Scaffold(
              body: GameSettingsScrappingTab(
                key: tabKey,
                game: _app,
                system: _android,
                fileProvider: FileProvider(),
                isAllMode: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a tap on a field opens it for typing', (tester) async {
    await mount(tester);
    expect(find.byType(TextField), findsNothing);

    await tester.tap(find.text(en(AppLocale.developer)));
    await tester.pumpAndSettle();

    final field = find.byType(TextField);
    expect(field, findsOneWidget, reason: 'the row stayed read-only');
    expect(
      tester.widget<TextField>(field).focusNode!.hasFocus,
      isTrue,
      reason: 'the keyboard opens on the focused field',
    );
  });

  testWidgets('what is typed after a tap is saved', (tester) async {
    await mount(tester);

    await tester.tap(find.text(en(AppLocale.developer)));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Example Studio');
    await tester.pump();

    // Save is the host dialog's footer action, which calls the tab's save.
    // It waits on real database work, which the test clock doesn't run:
    // real I/O and the test clock's microtasks take turns until it's done.
    await tester.runAsync(() async => tabKey.currentState!.save());
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }

    final row = await tester.runAsync(
      () => ScraperRepository.getGameMetadata('android', 'com.example.app'),
    );
    expect(row?['developer'], 'Example Studio');
  });

  testWidgets('a tap on another field moves the typing there', (tester) async {
    await mount(tester);

    await tester.tap(find.text(en(AppLocale.developer)));
    await tester.pumpAndSettle();
    await tester.tap(find.text(en(AppLocale.publisher)));
    await tester.pumpAndSettle();

    final field = find.byType(TextField);
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(
      find
          .ancestor(of: field, matching: find.byType(Row))
          .evaluate()
          .any(
            (row) => find
                .descendant(
                  of: find.byWidget(row.widget),
                  matching: find.text(en(AppLocale.publisher)),
                )
                .evaluate()
                .isNotEmpty,
          ),
      isTrue,
      reason: 'the open field is the publisher',
    );
  });
}
