import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/romm_rom_detail.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/screens/romm_screen/romm_game_info_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gamepad_test_clock.dart';
import 'support/plugin_channel_mocks.dart';

/// A provider whose detail and playtime answers are set by the test, so the
/// panel is drawn without a server.
class _FakeInfoProvider extends RommProvider {
  final RommRomDetail? detail;
  final int? playtime;
  final bool onDisk;
  _FakeInfoProvider({this.detail, this.playtime, this.onDisk = false});

  @override
  Future<bool> isDownloadedCached(RommRom rom, List<String> romFolders) async =>
      onDisk;

  @override
  Future<RommRomDetail?> loadRomInfo(RommRom rom) async => detail;

  @override
  Future<int?> rommPlaytimeSeconds(RommRom rom) async => playtime;
}

const _rom = RommRom(
  id: 42,
  name: 'Super Test Quest',
  platformId: 1,
  platformSlug: 'snes',
  platformName: 'Super Nintendo',
  fsName: 'quest.sfc',
  fsNameNoExt: 'quest',
  fsExtension: 'sfc',
  fsSizeBytes: 2 * 1024 * 1024,
  genres: ['Role-playing (RPG)'],
  releaseYear: '1994',
);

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

  group('RommRomDetail.fromJson', () {
    test('reads what RomM sends for a matched game', () {
      final d = RommRomDetail.fromJson({
        'summary': '  A quest.  ',
        'metadatum': {
          'genres': ['RPG', 'Adventure'],
          'companies': ['Squaresoft'],
          'franchises': ['Quest'],
          'game_modes': ['Single player'],
          'age_ratings': ['PEGI 7'],
          'player_count': '1',
          'average_rating': 8.75,
          'first_release_date': 765158400000, // 1994-04-01 UTC
        },
        'alternative_names': ['Kuesuto'],
        'regions': ['USA'],
        'merged_screenshots': ['/assets/a.png', '/assets/b.png'],
        'hltb_metadata': {
          'main_story': 36000,
          'main_plus_extra': 54000,
          'completionist': 0,
        },
        'has_manual': true,
      });
      expect(d.summary, 'A quest.');
      expect(d.genres, ['RPG', 'Adventure']);
      expect(d.companies, ['Squaresoft']);
      expect(d.franchises, ['Quest']);
      expect(d.gameModes, ['Single player']);
      expect(d.ageRatings, ['PEGI 7']);
      expect(d.playerCount, '1');
      expect(d.averageRating, 8.75, reason: 'out of 10 stays as it is');
      expect(
        RommRomDetail.fromJson({
          'metadatum': {'average_rating': 72.8},
        }).averageRating,
        closeTo(7.28, 1e-9),
        reason: "RomM's 0-100 ratings are scaled to out of 10",
      );
      expect(d.releaseDate, DateTime.utc(1994, 4, 1));
      expect(d.alternativeNames, ['Kuesuto']);
      expect(d.regions, ['USA']);
      expect(d.screenshots, ['/assets/a.png', '/assets/b.png']);
      expect(d.hltbMainSeconds, 36000);
      expect(d.hltbExtraSeconds, 54000);
      expect(d.hltbCompletionistSeconds, isNull, reason: '0 means unknown');
      expect(d.hasTimeToBeat, isTrue);
      expect(d.hasManual, isTrue);
    });

    test('an unmatched game gives empty fields, never blanks', () {
      final d = RommRomDetail.fromJson({
        'summary': '',
        'metadatum': {
          'genres': ['', null, 'RPG', 'RPG'],
          'player_count': ' ',
          'average_rating': 0,
        },
        'hltb_metadata': null,
      });
      expect(d.summary, isNull);
      expect(d.genres, ['RPG'], reason: 'blanks and repeats dropped');
      expect(d.playerCount, isNull);
      expect(d.averageRating, isNull, reason: '0 means not rated');
      expect(d.releaseDate, isNull);
      expect(d.hasTimeToBeat, isFalse);
      expect(d.hasManual, isFalse);
      expect(RommRomDetail.fromJson({}).genres, isEmpty);
    });
  });

  group('RommGameInfoDialog', () {
    Future<List<int>> pumpPanel(
      WidgetTester tester,
      RommProvider provider,
    ) async {
      final confirmed = <int>[];
      provider.service.configure(
        serverUrl: 'https://romm.local',
        apiKey: 'test-key',
      );
      addTearDown(provider.dispose);
      await tester.pumpWidget(
        ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, child) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => RommGameInfoDialog.show(
                    context,
                    rom: _rom,
                    provider: provider,
                    onConfirm: () => confirmed.add(_rom.id),
                    romFolders: const [],
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      return confirmed;
    }

    testWidgets('shows RomM\'s details and the user\'s playtime', (
      tester,
    ) async {
      await pumpPanel(
        tester,
        _FakeInfoProvider(
          detail: const RommRomDetail(
            summary: 'Save the kingdom.',
            companies: ['Test Soft'],
            playerCount: '1-2',
            averageRating: 8.4,
            franchises: ['Quest'],
            hltbMainSeconds: 36000,
          ),
          playtime: 5400,
        ),
      );
      expect(find.text('Super Test Quest'), findsOneWidget);
      expect(find.textContaining('Super Nintendo'), findsOneWidget);
      expect(find.text('Save the kingdom.'), findsOneWidget);
      expect(find.text('Test Soft'), findsOneWidget);
      expect(find.text('1-2'), findsOneWidget);
      expect(find.text('8.4 / 10'), findsOneWidget);
      expect(find.text('Quest'), findsOneWidget);
      expect(find.text('Main 10h 0m'), findsOneWidget);
      expect(find.text('1h 30m'), findsOneWidget);
      // The tile's genre shows while RomM's list is empty.
      expect(find.text('Role-playing (RPG)'), findsOneWidget);
    });

    testWidgets('says so when RomM could not be asked, and hides an unknown '
        'playtime', (tester) async {
      await pumpPanel(tester, _FakeInfoProvider());
      expect(
        find.text(AppLocale.en[AppLocale.rommInfoUnavailable] as String),
        findsOneWidget,
      );
      expect(
        find.text(AppLocale.en[AppLocale.playTime] as String),
        findsNothing,
      );
      // The tile's own fields still show.
      expect(find.text('Super Test Quest'), findsOneWidget);
    });

    testWidgets('Download closes the panel, then downloads', (tester) async {
      final confirmed = await pumpPanel(
        tester,
        _FakeInfoProvider(detail: const RommRomDetail()),
      );
      await tester.tap(find.text(AppLocale.en[AppLocale.download] as String));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(confirmed, [_rom.id]);
      expect(find.byType(RommGameInfoDialog), findsNothing);
    });

    testWidgets('a game already on disk reads as downloaded', (tester) async {
      final confirmed = await pumpPanel(
        tester,
        _FakeInfoProvider(detail: const RommRomDetail(), onDisk: true),
      );
      final downloaded = AppLocale.en[AppLocale.rommDownloaded] as String;
      expect(find.text(downloaded), findsOneWidget);
      expect(
        find.text(AppLocale.en[AppLocale.download] as String),
        findsNothing,
      );
      // A still hands over to the browser, which links the copy on disk.
      await tester.tap(find.text(downloaded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(confirmed, [_rom.id]);
    });

    testWidgets('the controller reaches the screenshots and both buttons', (
      tester,
    ) async {
      resetGamepadClock();
      addTearDown(restoreGamepadClock);
      final confirmed = await pumpPanel(
        tester,
        _FakeInfoProvider(
          detail: const RommRomDetail(
            summary: 'Short.',
            screenshots: ['/shots/1.png', '/shots/2.png'],
          ),
        ),
      );
      Future<void> press(LogicalKeyboardKey key) async {
        advanceGamepadClock(const Duration(milliseconds: 400));
        await tester.sendKeyEvent(key);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }

      // The details are short, so down steps straight onto the first
      // screenshot; right moves to the second and A enlarges it.
      await press(LogicalKeyboardKey.arrowDown);
      await press(LogicalKeyboardKey.arrowRight);
      await press(LogicalKeyboardKey.enter);
      expect(find.text('2 / 2'), findsOneWidget);
      expect(confirmed, isEmpty, reason: 'A on a screenshot only enlarges it');

      // B closes the enlarged view and leaves the panel open.
      await press(LogicalKeyboardKey.escape);
      expect(find.text('2 / 2'), findsNothing);
      expect(find.byType(RommGameInfoDialog), findsOneWidget);

      // Down reaches the buttons (Download first); left picks Close.
      await press(LogicalKeyboardKey.arrowDown);
      await press(LogicalKeyboardKey.arrowLeft);
      await press(LogicalKeyboardKey.enter);
      expect(confirmed, isEmpty);
      expect(find.byType(RommGameInfoDialog), findsNothing);
    });

    testWidgets('Close leaves without downloading', (tester) async {
      final confirmed = await pumpPanel(
        tester,
        _FakeInfoProvider(detail: const RommRomDetail()),
      );
      await tester.tap(find.text(AppLocale.en[AppLocale.close] as String));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(confirmed, isEmpty);
      expect(find.byType(RommGameInfoDialog), findsNothing);
    });
  });
}
