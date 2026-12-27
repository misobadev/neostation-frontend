import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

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

  static const double _referenceAspect = 16 / 9;

  /// The 4:3 factor, also the limit for squarer screens, where a larger one
  /// would let the panel cover most of the width.
  static const double _maxScale = _referenceAspect / (4 / 3);

  /// How much the panel is magnified on a screen of [size], given ScreenUtil's
  /// two factors for that screen.
  ///
  /// `.r` is the smaller of the two, so on a large 4:3 window, where the
  /// height already limits it, there is little or nothing left to make up.
  static double scaleFor(
    Size size, {
    required double scaleWidth,
    required double scaleHeight,
  }) {
    if (size.isEmpty) return 1;
    final widen = (_referenceAspect / size.aspectRatio).clamp(1.0, _maxScale);
    final current = math.min(scaleWidth, scaleHeight);
    return math.min(scaleWidth * widen, scaleHeight) / current;
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final screen = ScreenUtil();
    final scale = scaleFor(
      media.size,
      scaleWidth: screen.scaleWidth,
      scaleHeight: screen.scaleHeight,
    );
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
          ),
          child: child,
        ),
      ),
    );
  }
}
