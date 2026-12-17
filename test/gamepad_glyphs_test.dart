import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/utils/gamepad_glyphs.dart';

void main() {
  group('GamepadGlyphs.resolve', () {
    test('leaves Xbox paths untouched on the Xbox style', () {
      expect(
        GamepadGlyphs.resolve(
          'assets/images/gamepad/Xbox_A_button.png',
          GamepadGlyphStyle.xbox,
        ),
        'assets/images/gamepad/Xbox_A_button.png',
      );
    });

    test('maps face buttons to PlayStation symbols', () {
      String ps(String xbox) => GamepadGlyphs.resolve(
        'assets/images/gamepad/$xbox',
        GamepadGlyphStyle.playstation,
      );
      expect(
        ps('Xbox_A_button.png'),
        'assets/images/gamepad/PS_Cross_button.png',
      );
      expect(
        ps('Xbox_B_button.png'),
        'assets/images/gamepad/PS_Circle_button.png',
      );
      expect(
        ps('Xbox_X_button.png'),
        'assets/images/gamepad/PS_Square_button.png',
      );
      expect(
        ps('Xbox_Y_button.png'),
        'assets/images/gamepad/PS_Triangle_button.png',
      );
    });

    test('maps shoulders, triggers and system buttons', () {
      String ps(String xbox) => GamepadGlyphs.resolve(
        'assets/images/gamepad/$xbox',
        GamepadGlyphStyle.playstation,
      );
      expect(
        ps('Xbox_LB_bumper.png'),
        'assets/images/gamepad/PS_L1_bumper.png',
      );
      expect(
        ps('Xbox_RB_bumper_filled.png'),
        'assets/images/gamepad/PS_R1_bumper_filled.png',
      );
      expect(
        ps('Xbox_LT_trigger.png'),
        'assets/images/gamepad/PS_L2_trigger.png',
      );
      expect(
        ps('Xbox_Menu_button.png'),
        'assets/images/gamepad/PS_Options_button.png',
      );
      expect(
        ps('Xbox_View_button.png'),
        'assets/images/gamepad/PS_Create_button.png',
      );
    });

    test('falls back to the original for glyphs shared by both layouts', () {
      const dpad = 'assets/images/gamepad/Xbox_D-pad_ALL.png';
      expect(GamepadGlyphs.resolve(dpad, GamepadGlyphStyle.playstation), dpad);
    });

    test('ignores paths outside the gamepad asset folder', () {
      const other = 'assets/images/icons/foo.png';
      expect(
        GamepadGlyphs.resolve(other, GamepadGlyphStyle.playstation),
        other,
      );
    });
  });

  group('GamepadGlyphs.isPlayStationController', () {
    test('detects Sony by vendor ID, case-insensitively', () {
      expect(GamepadGlyphs.isPlayStationController(vendorId: '054C'), isTrue);
      expect(GamepadGlyphs.isPlayStationController(vendorId: '045e'), isFalse);
    });

    test('falls back to the device name', () {
      expect(
        GamepadGlyphs.isPlayStationController(name: 'DualSense Wireless'),
        isTrue,
      );
      expect(
        GamepadGlyphs.isPlayStationController(name: 'Xbox Controller'),
        isFalse,
      );
    });
  });
}
