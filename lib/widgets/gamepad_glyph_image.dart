import 'package:flutter/material.dart';
import 'package:neostation/utils/gamepad_glyphs.dart';

/// An `Image.asset` for a controller button glyph that follows the active
/// controller's layout.
///
/// Pass the Xbox asset path (`assets/images/gamepad/Xbox_*.png`); on a
/// PlayStation controller the matching PlayStation glyph is drawn instead, and
/// the image swaps live when the player switches controllers.
class GamepadGlyphImage extends StatelessWidget {
  final String asset;
  final double? width;
  final double? height;
  final Color? color;
  final BlendMode? colorBlendMode;

  const GamepadGlyphImage(
    this.asset, {
    super.key,
    this.width,
    this.height,
    this.color,
    this.colorBlendMode,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<GamepadGlyphStyle>(
      valueListenable: GamepadGlyphs.style,
      builder: (context, style, _) => Image.asset(
        GamepadGlyphs.resolve(asset, style),
        width: width,
        height: height,
        color: color,
        colorBlendMode: colorBlendMode,
      ),
    );
  }
}
