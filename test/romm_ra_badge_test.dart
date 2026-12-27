import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/romm_rom_detail.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/screens/romm_screen/romm_game_info_dialog.dart';
import 'package:neostation/screens/romm_screen/romm_rom_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/plugin_channel_mocks.dart';

class _FakeProvider extends RommProvider {
  @override
  Future<bool> isDownloadedCached(RommRom rom, List<String> romFolders) async =>
      false;

  @override
  Future<RommRomDetail?> loadRomInfo(RommRom rom) async =>
      const RommRomDetail();

  @override
  Future<int?> rommPlaytimeSeconds(RommRom rom) async => null;
}

RommRom _rom(bool? hashMatch) => RommRom(
  id: 1,
  name: 'Game',
  platformId: 1,
  platformSlug: 'snes',
  fsName: 'game.sfc',
  fsNameNoExt: 'game',
  fsExtension: 'sfc',
  raId: 5,
  raTotalAchievements: 42,
  raHashMatch: hashMatch,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final note = AppLocale.en[AppLocale.rommInfoRaUnverified] as String;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    installDefaultPluginMocks();
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  Future<void> pump(
    WidgetTester tester,
    Widget Function(BuildContext context, RommProvider provider) build,
  ) async {
    final provider = _FakeProvider();
    addTearDown(provider.dispose);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(1280, 720),
        builder: (context, child) => MaterialApp(
          localizationsDelegates:
              FlutterLocalization.instance.localizationsDelegates,
          supportedLocales: FlutterLocalization.instance.supportedLocales,
          home: Scaffold(
            body: Builder(builder: (context) => build(context, provider)),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<Color> trophyColor(
    WidgetTester tester,
    RommRomLayout layout,
    bool? hashMatch,
  ) async {
    await pump(
      tester,
      (context, provider) => Center(
        child: SizedBox(
          width: layout == RommRomLayout.grid ? 200 : 900,
          height: layout == RommRomLayout.grid ? 280 : 90,
          child: RommRomCard(
            rom: _rom(hashMatch),
            provider: provider,
            romFolders: const [],
            isFocused: false,
            layout: layout,
            onDownload: () {},
            onCancel: () {},
            onTap: () {},
          ),
        ),
      ),
    );
    expect(find.text('42'), findsOneWidget);
    return tester
        .widget<Icon>(find.byIcon(Symbols.emoji_events_rounded))
        .color!;
  }

  bool isOrange(Color color) =>
      color.withValues(alpha: 1) == Colors.orangeAccent.withValues(alpha: 1);

  for (final layout in RommRomLayout.values) {
    testWidgets('${layout.name}: only a file RomM could not confirm loses the '
        'orange trophy', (tester) async {
      expect(isOrange(await trophyColor(tester, layout, true)), isTrue);
      expect(isOrange(await trophyColor(tester, layout, null)), isTrue);
      expect(isOrange(await trophyColor(tester, layout, false)), isFalse);
    });
  }

  testWidgets('the grid badge says the file is not verified', (tester) async {
    final semantics = tester.ensureSemantics();
    await trophyColor(tester, RommRomLayout.grid, true);
    expect(find.bySemanticsLabel(RegExp(note)), findsNothing);
    await trophyColor(tester, RommRomLayout.grid, false);
    expect(find.bySemanticsLabel(RegExp(note)), findsOneWidget);
    semantics.dispose();
  });

  for (final (hashMatch, expected) in [
    (true, '42'),
    (null, '42'),
    (false, '42 · $note'),
  ]) {
    testWidgets('game info shows "$expected" for hash_match $hashMatch', (
      tester,
    ) async {
      await pump(
        tester,
        (context, provider) => TextButton(
          onPressed: () => RommGameInfoDialog.show(
            context,
            rom: _rom(hashMatch),
            provider: provider,
            onConfirm: () {},
            romFolders: const [],
          ),
          child: const Text('open'),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(expected), findsOneWidget);
    });
  }
}
