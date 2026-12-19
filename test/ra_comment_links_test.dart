import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/retro_achievement_comment.dart';
import 'package:neostation/models/retro_achievements_game_info.dart';
import 'package:neostation/providers/retro_achievements_provider.dart';
import 'package:neostation/screens/retro_achievements_screen/ra_achievement_browser.dart';
import 'package:neostation/widgets/comment_text.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Issue #909: links in RetroAchievements comments open from the controller.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final opened = <String>[];

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() {
    opened.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/url_launcher'),
          (call) async {
            if (call.method == 'canLaunch') return true;
            opened.add((call.arguments as Map)['url'] as String);
            return true;
          },
        );
  });

  int? focusedLinkOf(WidgetTester tester, String text) => tester
      .widget<CommentText>(
        find.byWidgetPredicate((w) => w is CommentText && w.text == text),
      )
      .focusedLink;

  testWidgets(
    'left/right walks the thread links and A opens the selected one',
    (tester) async {
      const first = 'Map: https://example.org/map and www.example.org/guide.';
      const second = 'No links here.';
      const third = 'Video https://youtu.be/abc';
      final browser = GlobalKey<RaAchievementBrowserState>();
      await _pump(tester, browser, [first, second, third]);

      browser.currentState!.selectCurrent(); // open the achievement
      await tester.pump();
      browser.currentState!.selectCurrent(); // show its comments
      await tester.pumpAndSettle();

      expect(find.text(AppLocale.en[AppLocale.raSelectLink]!), findsOneWidget);
      expect(focusedLinkOf(tester, first), isNull);

      browser.currentState!.move(1, 0);
      await tester.pumpAndSettle();
      expect(focusedLinkOf(tester, first), 0);

      browser.currentState!.move(1, 0);
      await tester.pumpAndSettle();
      expect(focusedLinkOf(tester, first), 1);

      browser.currentState!.move(1, 0);
      await tester.pumpAndSettle();
      expect(focusedLinkOf(tester, first), isNull);
      expect(focusedLinkOf(tester, third), 0);

      browser.currentState!.move(1, 0); // wraps to the first link
      await tester.pumpAndSettle();
      expect(focusedLinkOf(tester, first), 0);

      browser.currentState!.move(-1, 0); // and back to the last
      await tester.pumpAndSettle();
      expect(focusedLinkOf(tester, third), 0);

      browser.currentState!.selectCurrent();
      await tester.pumpAndSettle();
      expect(opened, ['https://youtu.be/abc']);

      // B drops the link cursor before it closes the comments.
      expect(browser.currentState!.back(), isTrue);
      await tester.pump();
      expect(focusedLinkOf(tester, third), isNull);
      expect(find.byType(CommentText), findsNWidgets(3));
    },
  );

  testWidgets('a thread without links shows no link hint', (tester) async {
    final browser = GlobalKey<RaAchievementBrowserState>();
    await _pump(tester, browser, ['Just text.']);
    browser.currentState!.selectCurrent();
    await tester.pump();
    browser.currentState!.selectCurrent();
    await tester.pumpAndSettle();

    expect(find.text(AppLocale.en[AppLocale.raSelectLink]!), findsNothing);
    expect(browser.currentState!.move(1, 0), isTrue);
    await tester.pump();
    expect(focusedLinkOf(tester, 'Just text.'), isNull);
  });
}

Future<void> _pump(
  WidgetTester tester,
  GlobalKey<RaAchievementBrowserState> key,
  List<String> comments,
) async {
  tester.view.physicalSize = const Size(1280, 720);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final info = GameInfoAndUserProgress.fromJson({
    'ID': 1,
    'Title': 'Game',
    'Achievements': {
      '7': {'ID': 7, 'Title': 'Bell ringer', 'Description': 'Ring it'},
    },
  });
  await tester.pumpWidget(
    ChangeNotifierProvider<RetroAchievementsProvider>.value(
      value: _CommentsProvider(comments),
      child: ScreenUtilInit(
        designSize: const Size(1280, 720),
        builder: (context, _) => MaterialApp(
          localizationsDelegates:
              FlutterLocalization.instance.localizationsDelegates,
          supportedLocales: FlutterLocalization.instance.supportedLocales,
          home: Scaffold(
            body: RaAchievementBrowser(key: key, info: info),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

class _CommentsProvider extends RetroAchievementsProvider {
  _CommentsProvider(this.comments);

  final List<String> comments;

  @override
  Future<RetroAchievementCommentsPage> getAchievementComments(
    int achievementId, {
    int offset = 0,
  }) async => RetroAchievementCommentsPage(
    count: comments.length,
    total: comments.length,
    results: [
      for (final (i, text) in comments.indexed)
        RetroAchievementComment(
          user: 'player$i',
          ulid: '$i',
          submitted: DateTime.utc(2026, 1, 1),
          commentText: text,
        ),
    ],
  );
}
