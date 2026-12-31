import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/utils/narrow_screen_scale.dart';
import 'package:neostation/widgets/options_panel_scale.dart';

/// The Options panels used to follow the screen's width alone, so a 4:3
/// handheld drew their text a quarter smaller than a 16:9 one of the same
/// height.
void main() {
  /// A stand-in panel sized like the real ones, on a [screen] of logical
  /// pixels with the app's own ScreenUtil settings. Not a real panel because
  /// the test font is too wide for their footer hints.
  Future<void> pumpPanel(
    WidgetTester tester,
    Size screen, {
    VoidCallback? onTap,
    VoidCallback? onTapBeside,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = screen;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(640, 480),
        minTextAdapt: true,
        splitScreenMode: true,
        builder: (context, _) => MaterialApp(
          // As in main.dart.
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: NarrowScreenScale.textScaler(context)),
            child: child!,
          ),
          home: Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTapBeside,
              ),
              OptionsPanelScale(
                child: Builder(
                  builder: (context) {
                    final size = MediaQuery.sizeOf(context);
                    return Align(
                      alignment: Alignment.centerLeft,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onTap,
                        child: SizedBox(
                          key: const Key('panel'),
                          width: size.width * 0.34,
                          height: size.height * 0.82,
                          child: Align(
                            alignment: Alignment.bottomRight,
                            child: Text('A', style: TextStyle(fontSize: 12.r)),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('4:3 draws the panel as large as 16:9 of the same height', (
    tester,
  ) async {
    await pumpPanel(tester, const Size(1280, 720) * (2 / 3));
    final wideText = tester.getRect(find.text('A')).height;
    final widePanel = tester.getRect(find.byKey(const Key('panel')));

    await pumpPanel(tester, const Size(640, 480));
    final text = tester.getRect(find.text('A')).height;
    final panel = tester.getRect(find.byKey(const Key('panel')));

    expect(text, moreOrLessEquals(wideText, epsilon: 1.5));
    expect(panel.width, moreOrLessEquals(widePanel.width, epsilon: 1));
    expect(panel.height, moreOrLessEquals(480 * 0.82, epsilon: 1));
    expect(panel.center.dy, moreOrLessEquals(240, epsilon: 1));
  });

  testWidgets('taps land on the magnified panel and pass beside it', (
    tester,
  ) async {
    var panelTaps = 0;
    var besideTaps = 0;
    await pumpPanel(
      tester,
      const Size(640, 480),
      onTap: () => panelTaps++,
      onTapBeside: () => besideTaps++,
    );

    // Inside only because of the magnification: 0.34 of 640 is 218.
    await tester.tapAt(const Offset(280, 240));
    expect((panelTaps, besideTaps), (1, 0));

    await tester.tapAt(const Offset(600, 240));
    expect((panelTaps, besideTaps), (1, 1));
  });

  testWidgets('text outside the panels grows too, up to the app limit', (
    tester,
  ) async {
    Future<double> scaleWith(Size screen, double osScale) async {
      tester.platformDispatcher.textScaleFactorTestValue = osScale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpPanel(tester, screen);
      final context = tester.element(find.byType(OptionsPanelScale));
      return MediaQuery.textScalerOf(context).scale(1);
    }

    const narrow = Size(640, 480);
    const wide = Size(831, 467);
    expect(await scaleWith(wide, 1), 1);
    expect(await scaleWith(wide, 1.3), moreOrLessEquals(1.3));
    expect(await scaleWith(narrow, 1), moreOrLessEquals(4 / 3));
    expect(await scaleWith(narrow, 0.85), moreOrLessEquals(0.85 * 4 / 3));
    expect(await scaleWith(narrow, 1.3), moreOrLessEquals(1.4));
  });

  group('scaleFor', () {
    // The app's factors: 640x480 design, height counted as at least 700.
    double scaleFor(double width, double height) => NarrowScreenScale.factorFor(
      Size(width, height),
      scaleWidth: width / 640,
      scaleHeight: (height < 700 ? 700 : height) / 480,
    );

    test('leaves 16:9 and wider screens alone', () {
      expect(scaleFor(831, 467), 1); // AYN Thor
      expect(scaleFor(1920, 1080), 1);
      expect(scaleFor(960, 432), 1);
    });

    test('makes up the missing width on 4:3 handhelds', () {
      expect(scaleFor(640, 480), moreOrLessEquals(4 / 3));
      expect(scaleFor(512, 384), moreOrLessEquals(4 / 3));
    });

    test('squarer screens stop at the 4:3 factor', () {
      expect(scaleFor(480, 480), moreOrLessEquals(4 / 3));
    });

    test('a large screen is already limited by its height', () {
      expect(scaleFor(1440, 1080), 1);
      expect(scaleFor(1280, 800), 1); // Steam Deck
    });
  });
}
