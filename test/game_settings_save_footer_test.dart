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
import 'package:neostation/screens/game_screen/game_settings_dialog/game_settings_dialog.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/chrome_surface.dart';
import 'package:neostation/themes/corner_radii.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

/// Game Settings › Scraping: the metadata fields are saved from the dialog's
/// footer (X / tap), next to Close, rather than from a row at the end of the
/// list. The footer only offers Save while those fields are on screen.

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
              body: GameSettingsDialog(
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

  /// Lets real database work and the test clock take turns until it's done.
  Future<void> settleIo(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
  }

  testWidgets('the footer saves what was typed', (tester) async {
    await mount(tester);
    expect(find.text(en(AppLocale.save)), findsOneWidget);

    await tester.tap(find.text(en(AppLocale.developer)));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Example Studio');
    await tester.pump();

    await tester.runAsync(() => tester.tap(find.text(en(AppLocale.save))));
    await settleIo(tester);

    final row = await tester.runAsync(
      () => ScraperRepository.getGameMetadata('android', 'com.example.app'),
    );
    expect(row?['developer'], 'Example Studio');
  });

  testWidgets('no Save in the list itself any more', (tester) async {
    await mount(tester);

    // The one Save on screen is the footer's, below the scrolling list.
    final save = tester.getRect(find.text(en(AppLocale.save)));
    final close = tester.getRect(find.text(en(AppLocale.close)));
    expect(save.center.dy, closeTo(close.center.dy, 1));
  });

  testWidgets('the Media sub-tab has nothing to save', (tester) async {
    await mount(tester);

    await tester.tap(find.text(en(AppLocale.scrapingMedia).toUpperCase()));
    await tester.pumpAndSettle();
    expect(find.text(en(AppLocale.save)), findsNothing);

    await tester.tap(find.text(en(AppLocale.scrapingData).toUpperCase()));
    await tester.pumpAndSettle();
    expect(find.text(en(AppLocale.save)), findsOneWidget);
  });

  testWidgets('the Manage tab has nothing to save', (tester) async {
    await mount(tester);

    await tester.tap(find.text(en(AppLocale.manage).toUpperCase()));
    await tester.pumpAndSettle();

    expect(find.text(en(AppLocale.save)), findsNothing);
  });
}
