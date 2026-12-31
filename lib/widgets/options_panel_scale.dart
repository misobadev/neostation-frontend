import 'package:flutter/material.dart';
import 'package:neostation/utils/narrow_screen_scale.dart';

/// Keeps a left-edge Options panel readable on screens narrower than 16:9.
///
/// `.r` follows the screen's *width* on every handheld (ScreenUtil's
/// split-screen mode treats the height as at least 700), and the panels take a
/// share of the width too. A 4:3 screen as tall as a 16:9 one is a quarter
/// narrower, so its panel text came out a quarter smaller.
///
/// This lays [child] out on a shorter screen, 16:9 for a 4:3 device, and
/// magnifies the result to the real height, so text, icons, spacing and panel
/// width all grow together and nothing that fitted stops fitting. 16:9 and
/// wider screens are left alone.
///
/// [child] must be anchored to the left edge: the magnified layout is wider
/// than the screen, and what overflows on the right is off screen.
class OptionsPanelScale extends StatelessWidget {
  const OptionsPanelScale({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final scale = NarrowScreenScale.of(context);
    // Always the same widget tree, so resizing a window across 16:9 keeps the
    // open panel's state.
    final layout = Size(media.size.width, media.size.height / scale);
    return Transform.scale(
      scale: scale,
      alignment: Alignment.topLeft,
      child: OverflowBox(
        alignment: Alignment.topLeft,
        minWidth: layout.width,
        maxWidth: layout.width,
        minHeight: layout.height,
        maxHeight: layout.height,
        child: MediaQuery(
          data: media.copyWith(
            size: layout,
            padding: media.padding / scale,
            viewPadding: media.viewPadding / scale,
            viewInsets: media.viewInsets / scale,
            // The app already enlarges its text by the same factor (see
            // [NarrowScreenScale.textScaler]); the magnification replaces it.
            textScaler: scale == 1
                ? media.textScaler
                : TextScaler.linear(media.textScaler.scale(1) / scale),
          ),
          child: child,
        ),
      ),
    );
  }
}
