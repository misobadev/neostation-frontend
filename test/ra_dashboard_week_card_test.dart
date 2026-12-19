import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/database_game_model.dart';
import 'package:neostation/models/retro_achievements_dashboard_models.dart';
import 'package:neostation/models/retro_achievements_gotw.dart';
import 'package:neostation/models/retro_achievements_user.dart';
import 'package:neostation/models/retro_achievements_user_awards.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/providers/retro_achievements_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/screens/retro_achievements_screen/ra_dashboard.dart';

class _DashboardProvider extends RetroAchievementsProvider {
  _DashboardProvider(
    this._owned, {
    this.personalProgress = const AotwPersonalProgress.unknown(),
    this.showAotw = true,
    this.casual = false,
    this.awards,
  });

  final OwnedWeekGameResolution? _owned;
  final AotwPersonalProgress personalProgress;
  final bool showAotw;
  final bool casual;
  final RetroAchievementsUserAwards? awards;

  @override
  RetroAchievementsUser? get user => RetroAchievementsUser(
    user: 'Player',
    ulid: '',
    userPic: '',
    memberSince: '',
    richPresenceMsg: '',
    lastGameId: 0,
    contribCount: 0,
    contribYield: 0,
    totalPoints: casual ? 0 : 1,
    totalCasualPoints: casual ? 1 : 0,
    totalTruePoints: 0,
    permissions: 0,
    untracked: 0,
    id: 1,
    userWallActive: false,
    motto: '',
  );

  @override
  RetroAchievementsUserAwards? get userAwards => awards;

  @override
  RetroAchievementsGOTW? get gotw => showAotw
      ? RetroAchievementsGOTW(
          achievement: Achievement(
            id: 1,
            title: 'Finish the level',
            description: 'Reach the goal.',
            points: 5,
            trueRatio: 12,
            type: '',
            author: '',
            badgeName: '',
            badgeUrl: '',
            dateCreated: '',
            dateModified: '',
          ),
          console: Console(id: 1, title: 'NES'),
          game: Game(id: 42, title: 'Local game'),
          startAt: '2026-09-01T00:00:00Z',
          totalPlayers: 10,
          unlocks: const [],
          unlocksCount: 4,
          unlocksHardcoreCount: 3,
        )
      : null;

  @override
  OwnedWeekGameResolution? get ownedWeekGame => _owned;

  @override
  AotwPersonalProgress get aotwPersonalProgress => personalProgress;
}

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

  testWidgets('selected owned weekly card opens its local game', (
    tester,
  ) async {
    final owned = OwnedWeekGameResolution(
      raGameId: 42,
      game: DatabaseGameModel(
        filename: 'local.nes',
        romPath: '/roms/local.nes',
      ),
    );
    OwnedWeekGameResolution? opened;

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RetroAchievementsProvider>.value(
            value: _DashboardProvider(owned),
          ),
          ChangeNotifierProvider(create: (_) => RommProvider()),
        ],
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, _) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(
              body: RADashboardHub(
                logoutSelected: false,
                weekCardSelected: true,
                onDisconnectRequested: () {},
                onOwnedWeekGameSelected: (game) => opened = game,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final selectedCard = find.byWidgetPredicate(
      (widget) =>
          widget is Semantics &&
          widget.properties.selected == true &&
          (widget.properties.label ?? '').startsWith('ACHIEVEMENT OF THE WEEK'),
    );
    expect(selectedCard, findsOneWidget);

    await tester.tap(
      find.descendant(of: selectedCard, matching: find.byType(InkWell)),
    );
    expect(opened, same(owned));
  });

  testWidgets('shows documented AOTW metrics and personal status', (
    tester,
  ) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RetroAchievementsProvider>.value(
            value: _DashboardProvider(
              null,
              personalProgress: AotwPersonalProgress(
                state: AotwUserState.earnedHardcoreThisWeek,
                earnedAt: DateTime.utc(2026, 9, 2),
              ),
            ),
          ),
          ChangeNotifierProvider(create: (_) => RommProvider()),
        ],
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, _) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(
              body: RADashboardHub(
                logoutSelected: false,
                weekCardSelected: false,
                onDisconnectRequested: () {},
                onOwnedWeekGameSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // The week start is shown in local time, so west of UTC it is Aug 31.
    final weekStart = DateTime.utc(2026, 9, 1).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');

    expect(find.text('Earned this week · Hardcore'), findsOneWidget);
    // The facts share one line under the achievement.
    final facts = find.textContaining('12 True Ratio');
    expect(facts, findsOneWidget);
    final line = tester.widget<Text>(facts).data!;
    expect(line, contains('4 of 10 players · 40%'));
    expect(
      line,
      contains(
        'Week started ${weekStart.year}-${two(weekStart.month)}-${two(weekStart.day)}',
      ),
    );
    // With RomM not connected the card says the game isn't here and where to
    // connect RomM, without a sign-in button that left the tab.
    expect(find.text('Not in your library'), findsOneWidget);
    expect(
      find.text('Connect to a RomM server in the RomM tab first'),
      findsOneWidget,
    );
    expect(find.text('RomM Login'), findsNothing);
  });

  Future<void> pumpWithRomm(WidgetTester tester, RommProvider romm) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RetroAchievementsProvider>.value(
            value: _DashboardProvider(null),
          ),
          ChangeNotifierProvider<RommProvider>.value(value: romm),
        ],
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, _) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(
              body: RADashboardHub(
                logoutSelected: false,
                weekCardSelected: false,
                onDisconnectRequested: () {},
                onOwnedWeekGameSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets('says the game is not in the library when RomM lacks it', (
    tester,
  ) async {
    final romm = _LookupRommProvider(null);
    addTearDown(romm.dispose);
    await pumpWithRomm(tester, romm);

    expect(romm.lookups, [42]);
    expect(find.text('Not in your library'), findsOneWidget);
    expect(
      find.text('Connect to a RomM server in the RomM tab first'),
      findsNothing,
    );
    expect(find.text('Download from RomM'), findsNothing);
  });

  testWidgets('offers the RomM download when RomM has the game', (
    tester,
  ) async {
    final romm = _LookupRommProvider(
      const RommRom(
        id: 7,
        name: 'Local game',
        platformId: 1,
        platformSlug: 'nes',
        fsName: 'Local game.nes',
        fsNameNoExt: 'Local game',
        fsExtension: 'nes',
        raId: 42,
      ),
    );
    addTearDown(romm.dispose);
    await pumpWithRomm(tester, romm);

    expect(find.text('Download from RomM'), findsOneWidget);
    expect(find.text('Not in your library'), findsNothing);
  });

  testWidgets('keeps AOTW focusable when it is not local or in RomM', (
    tester,
  ) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RetroAchievementsProvider>.value(
            value: _DashboardProvider(null),
          ),
          ChangeNotifierProvider(create: (_) => RommProvider()),
        ],
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, _) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(
              body: RADashboardHub(
                logoutSelected: false,
                weekCardSelected: true,
                onDisconnectRequested: () {},
                onOwnedWeekGameSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final selected = find.byWidgetPredicate(
      (widget) =>
          widget is Semantics &&
          widget.properties.selected == true &&
          (widget.properties.label ?? '').startsWith('ACHIEVEMENT OF THE WEEK'),
    );
    expect(selected, findsOneWidget);
    expect(tester.widget<Semantics>(selected).properties.button, isTrue);
  });

  testWidgets('renders an empty event as a neutral state', (tester) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RetroAchievementsProvider>.value(
            value: _DashboardProvider(null, showAotw: false),
          ),
          ChangeNotifierProvider(create: (_) => RommProvider()),
        ],
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, _) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(
              body: RADashboardHub(
                logoutSelected: false,
                weekCardSelected: false,
                onDisconnectRequested: () {},
                onOwnedWeekGameSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('No current Achievement of the Week'), findsOneWidget);
  });

  testWidgets('shows the mode-appropriate games beaten count', (tester) async {
    final awards = RetroAchievementsUserAwards(
      totalAwardsCount: 0,
      hiddenAwardsCount: 0,
      masteryAwardsCount: 0,
      completionAwardsCount: 0,
      beatenHardcoreAwardsCount: 7,
      beatenCasualAwardsCount: 11,
      eventAwardsCount: 0,
      siteAwardsCount: 0,
      visibleUserAwards: [],
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RetroAchievementsProvider>.value(
            value: _DashboardProvider(null, awards: awards),
          ),
          ChangeNotifierProvider(create: (_) => RommProvider()),
        ],
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, _) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(
              body: RADashboardHub(
                logoutSelected: false,
                weekCardSelected: false,
                onDisconnectRequested: () {},
                onOwnedWeekGameSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.bySemanticsLabel('7 Beaten'), findsOneWidget);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RetroAchievementsProvider>.value(
            value: _DashboardProvider(null, casual: true, awards: awards),
          ),
          ChangeNotifierProvider(create: (_) => RommProvider()),
        ],
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, _) => MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: Scaffold(
              body: RADashboardHub(
                logoutSelected: false,
                weekCardSelected: false,
                onDisconnectRequested: () {},
                onOwnedWeekGameSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.bySemanticsLabel('11 Beaten'), findsOneWidget);
  });
}

/// RomM connected, answering the week's lookup with [rom] (null: a miss).
class _LookupRommProvider extends RommProvider {
  _LookupRommProvider(this.rom);

  final RommRom? rom;
  final List<int> lookups = [];

  @override
  bool get isConnected => true;

  @override
  Future<RommRaLookupResult> findRomByRaGameIdResult(
    int gameId,
    String gameTitle, {
    bool forceRefresh = false,
  }) async {
    lookups.add(gameId);
    return RommRaLookupResult(
      rom == null ? RommRaLookupStatus.missing : RommRaLookupStatus.found,
      rom: rom,
    );
  }
}
