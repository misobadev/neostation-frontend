import 'package:flutter/foundation.dart';

/// Which button-glyph set the on-screen hints use.
///
/// The hints are authored against the Xbox layout (`Xbox_*.png`); every other
/// style is a drop-in replacement resolved by [GamepadGlyphs.resolve], so call
/// sites keep passing the Xbox asset path and never branch on the controller.
enum GamepadGlyphStyle { xbox, playstation }

/// Resolves Xbox glyph asset paths to the active controller's equivalent.
class GamepadGlyphs {
  const GamepadGlyphs._();

  static const String _dir = 'assets/images/gamepad/';

  /// Style of the most recently used controller. Updated by
  /// `GamepadNavigation` whenever it identifies a controller.
  static final ValueNotifier<GamepadGlyphStyle> style = ValueNotifier(
    GamepadGlyphStyle.xbox,
  );

  /// Xbox asset file name -> PlayStation asset file name.
  ///
  /// Anything not listed (D-pad, stick clicks, Home, …) looks the same on both
  /// layouts and is returned unchanged.
  static const Map<String, String> _playstation = {
    'Xbox_A_button.png': 'PS_Cross_button.png',
    'Xbox_B_button.png': 'PS_Circle_button.png',
    'Xbox_X_button.png': 'PS_Square_button.png',
    'Xbox_Y_button.png': 'PS_Triangle_button.png',
    'Xbox_LB_bumper.png': 'PS_L1_bumper.png',
    'Xbox_RB_bumper.png': 'PS_R1_bumper.png',
    'Xbox_LB_bumper_filled.png': 'PS_L1_bumper_filled.png',
    'Xbox_RB_bumper_filled.png': 'PS_R1_bumper_filled.png',
    'Xbox_LT_trigger.png': 'PS_L2_trigger.png',
    'Xbox_RT_trigger.png': 'PS_R2_trigger.png',
    'Xbox_Menu_button.png': 'PS_Options_button.png',
    'Xbox_View_button.png': 'PS_Create_button.png',
    'Xbox_Share_button.png': 'PS_Create_button.png',
  };

  /// The asset to draw for [xboxAsset] under [glyphStyle].
  static String resolve(String xboxAsset, GamepadGlyphStyle glyphStyle) {
    if (glyphStyle != GamepadGlyphStyle.playstation) return xboxAsset;
    if (!xboxAsset.startsWith(_dir)) return xboxAsset;
    final String? replacement = _playstation[xboxAsset.substring(_dir.length)];
    return replacement == null ? xboxAsset : '$_dir$replacement';
  }

  /// Whether a controller reporting [vendorId] / [name] is a Sony pad.
  ///
  /// Vendor ID `054c` is authoritative; the name is a fallback for platforms
  /// that do not report one.
  static bool isPlayStationController({String? vendorId, String? name}) {
    if (vendorId?.toLowerCase() == '054c') return true;
    final String n = (name ?? '').toLowerCase();
    return n.contains('dualsense') ||
        n.contains('dualshock') ||
        n.contains('playstation') ||
        n.contains('sony');
  }
}
