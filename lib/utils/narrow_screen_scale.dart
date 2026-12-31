import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

/// Makes up for the size text loses on screens narrower than 16:9.
///
/// `.r` follows the screen's *width* on every handheld (ScreenUtil's
/// split-screen mode treats the height as at least 700). A 4:3 screen as tall
/// as a 16:9 one is a quarter narrower, so its text came out a quarter
/// smaller.
abstract final class NarrowScreenScale {
  static const double _referenceAspect = 16 / 9;

  /// The 4:3 factor, also the limit for squarer screens, where a larger one
  /// would leave too little width for the text.
  static const double _maxScale = _referenceAspect / (4 / 3);

  /// The range the app's layouts are built to take, OS font size included.
  static const double _minTextScale = 0.6;
  static const double _maxTextScale = 1.4;

  /// What `.r` has to be multiplied by, on a screen of [size], to match a
  /// 16:9 screen of the same height. 1 on 16:9 and wider screens.
  ///
  /// `.r` is the smaller of ScreenUtil's two factors, so on a large 4:3
  /// window, where the height already limits it, there is little or nothing
  /// left to make up.
  static double factorFor(
    Size size, {
    required double scaleWidth,
    required double scaleHeight,
  }) {
    if (size.isEmpty) return 1;
    final widen = (_referenceAspect / size.aspectRatio).clamp(1.0, _maxScale);
    final current = math.min(scaleWidth, scaleHeight);
    return math.min(scaleWidth * widen, scaleHeight) / current;
  }

  /// [factorFor] this screen.
  static double of(BuildContext context) {
    final screen = ScreenUtil();
    return factorFor(
      MediaQuery.sizeOf(context),
      scaleWidth: screen.scaleWidth,
      scaleHeight: screen.scaleHeight,
    );
  }

  /// How much to enlarge icons that share a tight row, such as the header's:
  /// three quarters of what the text gains, which their boxes have room for.
  static double iconScaleOf(BuildContext context) =>
      1 + (of(context) - 1) * 0.75;

  /// The app's text scaler: the OS font size setting times the factor above,
  /// kept within what the layouts take.
  static TextScaler textScaler(BuildContext context) {
    final os = MediaQuery.textScalerOf(context)
        .clamp(minScaleFactor: _minTextScale, maxScaleFactor: _maxTextScale);
    final factor = of(context);
    // Left untouched where there is nothing to make up: Android's own scaler
    // is not linear.
    if (factor == 1) return os;
    return TextScaler.linear(math.min(os.scale(1) * factor, _maxTextScale));
  }
}
