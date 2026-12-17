import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/themes/corner_radii.dart';
import 'package:neostation/utils/gamepad_nav.dart';
import 'package:neostation/widgets/notification_bell.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Notifications live in the header's bell. A dialog or a pushed screen
/// covers the bell, so a message posted from one ("Saved", "Image updated",
/// a failure) went unseen: it now also shows briefly as a toast on top.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  tearDown(() {
    GlobalNotificationService().notifier.value = [];
    GamepadNavigation.globalSelectTap = null;
  });

  final navigatorKey = GlobalKey<NavigatorState>();

  Future<void> pumpBell(WidgetTester tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1920, 1080)),
        child: ScreenUtilInit(
          designSize: const Size(1920, 1080),
          builder: (context, child) => MaterialApp(
            navigatorKey: navigatorKey,
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            theme: ThemeData(
              extensions: <ThemeExtension<dynamic>>[CornerRadii.m()],
            ),
            home: const Scaffold(body: Center(child: NotificationBell())),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> openDialog(WidgetTester tester) async {
    showDialog<void>(
      context: navigatorKey.currentContext!,
      builder: (_) => const Dialog(child: Text('Game Settings')),
    );
    await tester.pumpAndSettle();
  }

  void post(
    String message, {
    String id = 'saved',
    bool ongoing = false,
    double? progress,
  }) => GlobalNotificationService().show(
    id: id,
    message: message,
    type: GlobalNotificationType.success,
    ongoing: ongoing,
    progress: progress,
  );

  testWidgets('a message posted under a dialog shows on top of it', (
    tester,
  ) async {
    await pumpBell(tester);
    await openDialog(tester);

    post('Metadata saved');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Metadata saved'), findsOneWidget);
    expect(GlobalNotificationService().notifier.value.map((n) => n.message), [
      'Metadata saved',
    ], reason: 'it is still listed in the bell');
  });

  testWidgets('the toast goes away on its own', (tester) async {
    await pumpBell(tester);
    await openDialog(tester);

    post('Metadata saved');
    await tester.pump();
    await tester.pump(NotificationBell.toastDuration);
    await tester.pumpAndSettle();

    expect(find.text('Metadata saved'), findsNothing);
  });

  testWidgets('it never takes a tap meant for the dialog', (tester) async {
    await pumpBell(tester);
    await openDialog(tester);

    post('Metadata saved');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.ancestor(
        of: find.text('Metadata saved'),
        matching: find.byType(IgnorePointer),
      ),
      findsWidgets,
    );
    await tester.pump(NotificationBell.toastDuration);
    await tester.pumpAndSettle();
  });

  testWidgets('with the bell in view, no toast: the bell shows it', (
    tester,
  ) async {
    await pumpBell(tester);

    post('Metadata saved');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Metadata saved'), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('work still running is not toasted', (tester) async {
    await pumpBell(tester);
    await openDialog(tester);

    post('Scraping…', id: 'scrape', ongoing: true);
    post('Hashing', id: 'hash', progress: 0.2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Scraping…'), findsNothing);
    expect(find.text('Hashing'), findsNothing);
  });

  testWidgets('an update to a listed message is not toasted again', (
    tester,
  ) async {
    post('Image updated', id: 'art');
    await pumpBell(tester);
    await openDialog(tester);

    post('Image updated', id: 'art');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Image updated'), findsNothing);
  });

  testWidgets('a newer message replaces the one on screen', (tester) async {
    await pumpBell(tester);
    await openDialog(tester);

    post('Image updated', id: 'art');
    await tester.pump();
    post('Metadata saved', id: 'saved');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Metadata saved'), findsOneWidget);
    expect(find.text('Image updated'), findsNothing);
    await tester.pump(NotificationBell.toastDuration);
    await tester.pumpAndSettle();
  });
}
