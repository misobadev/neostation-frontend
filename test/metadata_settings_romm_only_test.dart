import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/providers/scraping_provider.dart';
import 'package:neostation/screens/settings_screen/new_settings_options/metadata_settings_content.dart';
import 'package:neostation/services/metadata_provider_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

/// Settings → Metadata with no provider signed in: the chooser offers
/// scraping from RomM alone while a RomM server is connected, and that
/// option opens the scraping page with RomM as its source.
// Governing: ADR-0006, SPEC-0006 (a RomM-only install can scrape)
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final dbHelper = DatabaseTestHelper();
  String en(String key) => AppLocale.en[key] as String;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() async {
    await dbHelper.setUp();
    SfxService().setEnabled(false);
    MetadataProviderService.activeOverride = () async => null;
  });

  tearDown(() async {
    MetadataProviderService.activeOverride = null;
    await dbHelper.tearDown();
  });

  Future<GlobalKey<MetadataSettingsContentState>> pumpPage(
    WidgetTester tester, {
    bool rommConnected = false,
    _FakeRomm? romm,
  }) async {
    final key = GlobalKey<MetadataSettingsContentState>();
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1920, 1080)),
        child: ScreenUtilInit(
          designSize: const Size(1920, 1080),
          builder: (context, child) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: MultiProvider(
              providers: [
                ChangeNotifierProvider<RommProvider>.value(
                  value: romm ?? _FakeRomm(connected: rommConnected),
                ),
                ChangeNotifierProvider<ScrapingProvider>(
                  create: (_) => ScrapingProvider(),
                ),
              ],
              child: Scaffold(
                body: MetadataSettingsContent(key: key, isContentFocused: true),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    return key;
  }

  testWidgets('without RomM the chooser has its two providers only', (
    tester,
  ) async {
    final key = await pumpPage(tester, rommConnected: false);

    expect(find.text(en(AppLocale.metadataRommOnly)), findsNothing);
    expect(key.currentState!.getItemCount(), 2);
    key.currentState!.navigateDown();
    expect(key.currentState!.navigateDown(), isFalse);
  });

  testWidgets('with RomM connected the chooser offers RomM alone', (
    tester,
  ) async {
    final key = await pumpPage(tester, rommConnected: true);

    expect(find.text(en(AppLocale.metadataRommOnly)), findsOneWidget);
    expect(key.currentState!.getItemCount(), 3);
  });

  testWidgets(
    'choosing RomM alone opens the scraping page without an account',
    (tester) async {
      final key = await pumpPage(tester, rommConnected: true);

      key.currentState!.navigateDown();
      expect(key.currentState!.navigateDown(), isTrue);
      key.currentState!.selectItem();
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }

      // The scraping page, with the ScreenScraper sign-in offered as a
      // fallback rather than required.
      expect(find.text(en(AppLocale.metadataRommOnly)), findsNothing);
      expect(
        find.text(en(AppLocale.scraperLoginToScreenscraper)),
        findsOneWidget,
      );
    },
  );
  testWidgets('RomM disconnecting with RomM alone selected moves the cursor', (
    tester,
  ) async {
    final romm = _FakeRomm(connected: true);
    final key = await pumpPage(tester, romm: romm);

    key.currentState!.navigateDown();
    expect(key.currentState!.navigateDown(), isTrue);
    romm.dropConnection();
    await tester.pump();

    expect(find.text(en(AppLocale.metadataRommOnly)), findsNothing);
    expect(key.currentState!.getItemCount(), 2);
    // The cursor sits on the last remaining row, not past the end.
    expect(key.currentState!.navigateDown(), isFalse);
    expect(key.currentState!.navigateUp(), isTrue);
  });

  testWidgets('RomM reconnecting does not put the cursor back on its row', (
    tester,
  ) async {
    final romm = _FakeRomm(connected: true);
    final key = await pumpPage(tester, romm: romm);

    key.currentState!.navigateDown();
    key.currentState!.navigateDown();
    romm.dropConnection();
    await tester.pump();
    romm.reconnect();
    await tester.pump();

    expect(key.currentState!.getItemCount(), 3);
    // On ScreenScraper's row: one step down reaches the RomM row.
    expect(key.currentState!.navigateDown(), isTrue);
    expect(key.currentState!.navigateDown(), isFalse);
  });

  testWidgets('RomM disconnecting on the RomM-alone page returns to the '
      'chooser', (tester) async {
    final romm = _FakeRomm(connected: true);
    final key = await pumpPage(tester, romm: romm);

    key.currentState!.navigateDown();
    key.currentState!.navigateDown();
    key.currentState!.selectItem();
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(
      find.text(en(AppLocale.scraperLoginToScreenscraper)),
      findsOneWidget,
    );

    romm.dropConnection();
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }

    expect(find.text(en(AppLocale.scraperLoginToScreenscraper)), findsNothing);
    expect(key.currentState!.getItemCount(), 2);
  });
}

class _FakeRomm extends RommProvider {
  _FakeRomm({required this.connected});

  bool connected;

  @override
  bool get isConnected => connected;

  void dropConnection() {
    connected = false;
    notifyListeners();
  }

  void reconnect() {
    connected = true;
    notifyListeners();
  }
}
