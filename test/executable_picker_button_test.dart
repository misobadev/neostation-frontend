import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/themes/app_themes.dart';
import 'package:neostation/widgets/system_emulator_settings_dialog/executable_picker_button.dart';

/// The executable picker sits on an emulator row that turns `onSurface` when
/// selected. Its icon used to be `onSurface` too, so on the selected row it
/// disappeared and users never found where to set the emulator's path.
void main() {
  final themes = <String, ThemeData>{
    'dark': AppThemes.darkTheme,
    'light': AppThemes.lightTheme,
    'oled': AppThemes.oledTheme,
    'valentine': AppThemes.valentineTheme,
    'dracula': AppThemes.draculaTheme,
    'nord': AppThemes.nordTheme,
    'coffee': AppThemes.coffeeTheme,
    'tokyoNight': AppThemes.tokyoNightTheme,
    'retro': AppThemes.retroTheme,
    'abyss': AppThemes.abyssTheme,
    'cyberpunk': AppThemes.cyberpunkTheme,
    'aqua': AppThemes.aquaTheme,
    'palenight': AppThemes.palenightTheme,
    'horizon': AppThemes.horizonTheme,
    'sixteenBit': AppThemes.sixteenBitTheme,
    'sunset': AppThemes.sunsetTheme,
    'neonArcade': AppThemes.neonArcadeTheme,
    'deepSea': AppThemes.deepSeaTheme,
    'matcha': AppThemes.matchaTheme,
    'famicom': AppThemes.famicomTheme,
    'dmg': AppThemes.dmgTheme,
  };

  double contrast(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    final hi = la > lb ? la : lb;
    final lo = la > lb ? lb : la;
    return (hi + 0.05) / (lo + 0.05);
  }

  // WCAG 2.x minimum for meaningful non-text graphics such as icons.
  const minIconContrast = 3.0;

  group('ExecutablePickerButton on a selected row', () {
    for (final entry in themes.entries) {
      final scheme = entry.value.colorScheme;
      final row = scheme.onSurface;

      test('${entry.key}: icon stands out from the row', () {
        final colors = ExecutablePickerButton.colorsFor(
          scheme,
          rowSelected: true,
          pickerFocused: false,
        );
        final fill = Color.alphaBlend(colors.background, row);

        expect(contrast(colors.icon, fill), greaterThan(minIconContrast));
      });

      test('${entry.key}: focused button stands out from the row', () {
        final colors = ExecutablePickerButton.colorsFor(
          scheme,
          rowSelected: true,
          pickerFocused: true,
        );
        final fill = Color.alphaBlend(colors.background, row);

        expect(contrast(fill, row), greaterThan(minIconContrast));
        expect(contrast(colors.icon, fill), greaterThan(minIconContrast));
      });
    }
  });

  testWidgets('tapping runs the picker action', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(640, 360),
        builder: (_, _) => MaterialApp(
          home: Scaffold(
            body: ExecutablePickerButton(
              tooltip: 'Pick',
              rowSelected: true,
              pickerFocused: false,
              margin: EdgeInsets.zero,
              onTap: () => taps++,
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ExecutablePickerButton));

    expect(taps, 1);
  });
}
