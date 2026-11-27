import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/screens/game_screen/game_details_card/tabs/game_details_game_info_tab.dart';
import 'package:neostation/services/game/rom_file_size.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/themes/chrome_surface.dart';
import 'package:neostation/themes/corner_radii.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The info tab's identity footer shows the ROM's size on disk after its
/// filename, and nothing there when the size can't be read.
SystemModel _system(String folder) => SystemModel(
  id: folder,
  folderName: folder,
  realName: folder,
  iconImage: '',
  color: '#ff006a',
);

GameModel _game(String romname, String romPath) => GameModel(
  romname: romname,
  realname: 'Super Metroid',
  name: 'Super Metroid',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: romPath,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
    SfxService().setEnabled(false);
  });

  tearDown(RomFileSize.resetForTesting);

  Widget panel(SystemModel system, GameModel game) =>
      ChangeNotifierProvider<SqliteConfigProvider>(
        create: (_) => SqliteConfigProvider(),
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
              body: SizedBox(
                width: 1200,
                height: 900,
                child: Stack(
                  children: [
                    GameDetailsGameInfoTab(
                      system: system,
                      game: game,
                      fileProvider: FileProvider(),
                      description: '',
                      isScrapingGame: false,
                      onScrapeGame: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

  Future<void> mount(
    WidgetTester tester,
    SystemModel system,
    GameModel game,
  ) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(panel(system, game));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('the size follows the filename on the same line', (tester) async {
    RomFileSize.isDirectory = (_) async => false;
    RomFileSize.sizeOf = (_) async => 3 * 1024 * 1024;
    final game = _game('Super Metroid (USA).sfc', '/roms/snes/SM.sfc');

    await mount(tester, _system('snes'), game);

    final file = tester.getRect(find.text('Super Metroid (USA).sfc'));
    final size = tester.getRect(find.text('3.0 MB'));
    expect(size.left, greaterThan(file.right));
    expect(size.center.dy, moreOrLessEquals(file.center.dy, epsilon: 1));
  });

  testWidgets('the size follows the title when the filename is hidden', (
    tester,
  ) async {
    RomFileSize.isDirectory = (_) async => false;
    RomFileSize.sizeOf = (_) async => 3 * 1024 * 1024;
    final game = _game(
      'Super Metroid (USA).sfc',
      '/roms/snes/SM.sfc',
    ).copyWith(showRomFileNameInInfo: false);

    await mount(tester, _system('snes'), game);

    expect(find.text(game.romname), findsNothing);
    final name = tester.getRect(find.text(game.name));
    final size = tester.getRect(find.text('3.0 MB'));
    expect(size.left, greaterThan(name.right));
    expect(size.center.dy, moreOrLessEquals(name.center.dy, epsilon: 1));
  });

  testWidgets('a new game reads its own size', (tester) async {
    RomFileSize.isDirectory = (_) async => false;
    RomFileSize.sizeOf = (path) async => path.endsWith('a.sfc') ? 2048 : 512;

    await mount(tester, _system('snes'), _game('A.sfc', '/roms/a.sfc'));
    expect(find.text('2.0 KB'), findsOneWidget);

    await tester.pumpWidget(panel(_system('snes'), _game('B.sfc', '/b.sfc')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('2.0 KB'), findsNothing);
    expect(find.text('512 B'), findsOneWidget);
  });

  testWidgets('no size is drawn when there is none to read', (tester) async {
    RomFileSize.isDirectory = (_) async => false;
    RomFileSize.sizeOf = (_) async => 0;

    await mount(tester, _system('snes'), _game('A.sfc', '/roms/a.sfc'));

    expect(find.text('A.sfc'), findsOneWidget);
    expect(find.byKey(const ValueKey('rom-file-size')), findsNothing);
  });
}
