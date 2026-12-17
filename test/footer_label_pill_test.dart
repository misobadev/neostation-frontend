import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/widgets/footer_label_pill.dart';

void main() {
  const secondary = Color(0xFF2196F3);
  const onSecondary = Color(0xFFFFFFFF);
  const surface = Color(0xFF121212);
  const onSurface = Color(0xFFEEEEEE);

  testWidgets('the system label uses surface; its count chip uses secondary', (
    tester,
  ) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1920, 1080)),
        child: ScreenUtilInit(
          designSize: const Size(1920, 1080),
          builder: (context, child) => MaterialApp(
            theme: ThemeData.from(
              colorScheme: const ColorScheme.dark(
                secondary: secondary,
                onSecondary: onSecondary,
                surface: surface,
                onSurface: onSurface,
              ),
            ),
            home: const Scaffold(
              body: FooterLabelPill(
                label: 'Atari 2600',
                countText: '88 Games',
                backgroundColor: surface,
                foregroundColor: onSurface,
                countBackgroundColor: secondary,
                countForegroundColor: onSecondary,
              ),
            ),
          ),
        ),
      ),
    );

    final labelText = tester.widget<Text>(find.text('Atari 2600'));
    expect(labelText.style?.color, onSurface);

    final labelContainer = tester.widget<Container>(
      find
          .ancestor(
            of: find.text('Atari 2600'),
            matching: find.byType(Container),
          )
          .first,
    );
    expect((labelContainer.decoration as BoxDecoration).color, surface);

    final countText = tester.widget<Text>(find.text('88 Games'));
    expect(countText.style?.color, onSecondary);

    final countContainer = tester.widget<Container>(
      find
          .ancestor(of: find.text('88 Games'), matching: find.byType(Container))
          .first,
    );
    expect((countContainer.decoration as BoxDecoration).color, secondary);
  });

  testWidgets('a long chip shrinks before the name disappears', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const name = 'ActRaiser 2';
    const chip = 'Super Nintendo Entertainment System';
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(1920, 1080),
        builder: (context, child) => const MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: 260,
                child: FooterLabelPill(label: name, countText: chip),
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull, reason: 'no overflow');
    expect(
      tester.getSize(find.text(name)).width,
      greaterThan(80),
      reason: 'the name keeps most of the room',
    );
    expect(tester.getSize(find.text(chip)).width, greaterThan(0));
  });
}
