import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/constants/secondary_system_art_fits.dart';
import 'package:neostation/data/datasources/sqlite_config_service.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/config_model.dart';
import 'package:neostation/models/secondary_display_state.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/screens/secondary_screen/background_builders.dart';
import 'package:neostation/screens/settings_screen/new_settings_options/secondary_settings_content.dart';
import 'package:neostation/screens/settings_screen/new_settings_options/widgets/setting_row.dart';
import 'package:neostation/widgets/shaders/shader_gif_widget.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final dbHelper = DatabaseTestHelper();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [const MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() async => dbHelper.setUp());
  tearDown(() async => dbHelper.tearDown());

  group('SecondarySystemArtFits & resolveSystemArtFit', () {
    test('normalizes valid values and falls back to cover', () {
      expect(SecondarySystemArtFits.normalize('cover'), 'cover');
      expect(SecondarySystemArtFits.normalize('contain'), 'contain');
      expect(SecondarySystemArtFits.normalize('fill'), 'fill');
      expect(SecondarySystemArtFits.normalize(null), 'cover');
      expect(SecondarySystemArtFits.normalize(''), 'cover');
      expect(SecondarySystemArtFits.normalize('unknown'), 'cover');
    });

    test('maps every persisted value to the matching BoxFit', () {
      expect(resolveSystemArtFit(SecondarySystemArtFits.cover), BoxFit.cover);
      expect(
        resolveSystemArtFit(SecondarySystemArtFits.contain),
        BoxFit.contain,
      );
      expect(resolveSystemArtFit(SecondarySystemArtFits.fill), BoxFit.fill);
      expect(resolveSystemArtFit('unknown'), BoxFit.cover);
    });
  });

  group('ConfigModel & SQLite persistence', () {
    test('defaults to cover', () {
      expect(
        const ConfigModel().secondarySystemArtFit,
        SecondarySystemArtFits.cover,
      );
    });

    test('an old database row reads as cover', () async {
      await SqliteService.saveUserConfig(appLanguage: 'en');

      final loaded = await SqliteConfigService.loadConfig();

      expect(loaded.secondarySystemArtFit, SecondarySystemArtFits.cover);
    });

    test('each scaling mode survives a save and reload', () async {
      for (final mode in SecondarySystemArtFits.values) {
        await SqliteConfigService.saveConfig(
          ConfigModel(secondarySystemArtFit: mode),
        );

        final loaded = await SqliteConfigService.loadConfig();

        expect(loaded.secondarySystemArtFit, mode);
      }
    });

    test('round-trips through JSON in both key forms', () {
      final asCamel = ConfigModel.fromJson(const {
        'secondarySystemArtFit': 'contain',
      });
      final asColumn = ConfigModel.fromJson(const {
        'secondary_system_art_fit': 'fill',
      });
      final absent = ConfigModel.fromJson(const {});
      final invalid = ConfigModel.fromJson(const {
        'secondarySystemArtFit': 'bogus',
      });

      expect(asCamel.secondarySystemArtFit, SecondarySystemArtFits.contain);
      expect(asColumn.secondarySystemArtFit, SecondarySystemArtFits.fill);
      expect(absent.secondarySystemArtFit, SecondarySystemArtFits.cover);
      expect(invalid.secondarySystemArtFit, SecondarySystemArtFits.cover);
      expect(
        ConfigModel.fromJson(
          const ConfigModel(
            secondarySystemArtFit: SecondarySystemArtFits.contain,
          ).toJson(),
        ).secondarySystemArtFit,
        SecondarySystemArtFits.contain,
      );
    });

    test('copyWith updates secondarySystemArtFit without touching others', () {
      const original = ConfigModel(secondaryHideSystemLogo: false);
      final updated = original.copyWith(
        secondarySystemArtFit: SecondarySystemArtFits.contain,
      );

      expect(updated.secondarySystemArtFit, SecondarySystemArtFits.contain);
      expect(updated.secondaryHideSystemLogo, isFalse);
      expect(original.secondarySystemArtFit, SecondarySystemArtFits.cover);
    });
  });

  group('buildSystemBackground scaling', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('neostation_art_fit_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    for (final entry in const {
      SecondarySystemArtFits.cover: BoxFit.cover,
      SecondarySystemArtFits.contain: BoxFit.contain,
      SecondarySystemArtFits.fill: BoxFit.fill,
    }.entries) {
      testWidgets('applies ${entry.value} to asset images', (tester) async {
        final state = SecondaryDisplayStateData(
          systemName: 'snes',
          systemBackground: 'assets/images/snes.png',
          isBackgroundAsset: true,
          systemArtFit: entry.key,
          fanartDimLevel: 0,
        );

        await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: buildSystemBackground(state))),
        );

        final image = tester.widget<Image>(find.byType(Image));
        expect(image.fit, entry.value);
      });

      testWidgets('applies ${entry.value} to file images', (tester) async {
        final file = File('${tempDir.path}/snes.png')..writeAsBytesSync([]);
        final state = SecondaryDisplayStateData(
          systemName: 'snes',
          systemBackground: file.path,
          isBackgroundAsset: false,
          systemArtFit: entry.key,
          fanartDimLevel: 0,
        );

        await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: buildSystemBackground(state))),
        );

        final image = tester.widget<Image>(find.byType(Image));
        expect(image.fit, entry.value);
      });

      testWidgets('applies ${entry.value} to asset GIFs', (tester) async {
        final state = SecondaryDisplayStateData(
          systemName: 'snes',
          systemBackground: 'assets/images/snes.gif',
          isBackgroundAsset: true,
          systemArtFit: entry.key,
          fanartDimLevel: 0,
        );

        await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: buildSystemBackground(state))),
        );

        final gif = tester.widget<ShaderGifWidget>(
          find.byType(ShaderGifWidget),
        );
        expect(gif.fit, entry.value);

        // Unmount and let _GifPlayer's 3s keep-alive release timer finish.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      });

      testWidgets('applies ${entry.value} to file GIFs', (tester) async {
        final file = File('${tempDir.path}/snes.gif')..writeAsBytesSync([]);
        final state = SecondaryDisplayStateData(
          systemName: 'snes',
          systemBackground: file.path,
          isBackgroundAsset: false,
          systemArtFit: entry.key,
          fanartDimLevel: 0,
        );

        await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: buildSystemBackground(state))),
        );

        final gif = tester.widget<ShaderGifWidget>(
          find.byType(ShaderGifWidget),
        );
        expect(gif.fit, entry.value);

        // Unmount and let _GifPlayer's 3s keep-alive release timer finish.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      });
    }
  });

  group('SecondarySettingsContent system art scaling row', () {
    String en(String key) => AppLocale.en[key] as String;

    Future<(SecondarySettingsContentState, SqliteConfigProvider)> pumpSecondary(
      WidgetTester tester, {
      int selectedContentIndex = 0,
    }) async {
      final key = GlobalKey<SecondarySettingsContentState>();
      final provider = SqliteConfigProvider();
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(1920, 1080)),
          child: ScreenUtilInit(
            designSize: const Size(1920, 1080),
            builder: (context, child) =>
                ChangeNotifierProvider<SqliteConfigProvider>.value(
                  value: provider,
                  child: MaterialApp(
                    localizationsDelegates:
                        FlutterLocalization.instance.localizationsDelegates,
                    supportedLocales:
                        FlutterLocalization.instance.supportedLocales,
                    home: Scaffold(
                      body: SecondarySettingsContent(
                        key: key,
                        isContentFocused: true,
                        selectedContentIndex: selectedContentIndex,
                      ),
                    ),
                  ),
                ),
          ),
        ),
      );
      await tester.pump();
      return (key.currentState!, provider);
    }

    int indexOfRow(WidgetTester tester, String localeKey) {
      final rows = tester.widgetList<SettingRow>(find.byType(SettingRow));
      var index = 0;
      for (final row in rows) {
        if (row.title == en(localeKey)) return index;
        index++;
      }
      return -1;
    }

    testWidgets('getItemCount matches the rendered SettingRow count', (
      tester,
    ) async {
      final (state, _) = await pumpSecondary(tester);

      final rowCount = tester
          .widgetList<SettingRow>(find.byType(SettingRow))
          .length;
      expect(state.getItemCount(), rowCount);
      expect(rowCount, 7);
    });

    testWidgets('tapping the row cycles Cover -> Fit -> Stretch -> Cover', (
      tester,
    ) async {
      final (_, provider) = await pumpSecondary(tester);

      expect(find.text(en(AppLocale.secondarySystemArtFit)), findsOneWidget);
      expect(
        find.text(en(AppLocale.secondarySystemArtFitCover)),
        findsOneWidget,
      );

      await tester.tap(find.text(en(AppLocale.secondarySystemArtFit)));
      await tester.pumpAndSettle();
      expect(
        provider.config.secondarySystemArtFit,
        SecondarySystemArtFits.contain,
      );
      expect(
        find.text(en(AppLocale.secondarySystemArtFitContain)),
        findsOneWidget,
      );

      await tester.tap(find.text(en(AppLocale.secondarySystemArtFit)));
      await tester.pumpAndSettle();
      expect(
        provider.config.secondarySystemArtFit,
        SecondarySystemArtFits.fill,
      );
      expect(
        find.text(en(AppLocale.secondarySystemArtFitFill)),
        findsOneWidget,
      );

      await tester.tap(find.text(en(AppLocale.secondarySystemArtFit)));
      await tester.pumpAndSettle();
      expect(
        provider.config.secondarySystemArtFit,
        SecondarySystemArtFits.cover,
      );
      expect(
        find.text(en(AppLocale.secondarySystemArtFitCover)),
        findsOneWidget,
      );
    });

    testWidgets(
      'gamepad selectItem cycles scaling and keeps trailing indices',
      (tester) async {
        final (state, provider) = await pumpSecondary(tester);

        final scalingIndex = indexOfRow(
          tester,
          AppLocale.secondarySystemArtFit,
        );
        final dockIndex = indexOfRow(tester, AppLocale.nowPlayingDockEnabled);
        expect(scalingIndex, 2);
        expect(dockIndex, 5);

        state.selectItem(scalingIndex);
        await tester.pumpAndSettle();
        expect(
          provider.config.secondarySystemArtFit,
          SecondarySystemArtFits.contain,
        );

        // Verify a trailing row still maps to its own setting (no index shift).
        final dockBefore = provider.config.dockEnabled;
        state.selectItem(dockIndex);
        await tester.pumpAndSettle();
        expect(provider.config.dockEnabled, !dockBefore);

        // Verify persisted value survived SQLite write.
        final loaded = await tester.runAsync(SqliteConfigService.loadConfig);
        expect(loaded?.secondarySystemArtFit, SecondarySystemArtFits.contain);
      },
    );
  });
}
