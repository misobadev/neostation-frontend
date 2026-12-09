import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_locale.dart';
import '../../models/game_model.dart';
import '../../models/play_statistics.dart';
import '../../models/system_model.dart';
import '../../providers/file_provider.dart';
import '../../providers/neo_assets_provider.dart';
import '../../providers/play_statistics_provider.dart';
import '../../providers/sqlite_config_provider.dart';
import '../../services/game_service.dart' show GamepadNavigationManager;
import '../../services/sfx_service.dart';
import '../../utils/game_utils.dart';
import '../../utils/gamepad_nav.dart';
import '../../utils/count_label.dart';
import '../../utils/nav_tabs.dart';
import '../../widgets/neo_glass.dart';
import '../app_screen.dart';

class PlayStatisticsScreen extends StatefulWidget {
  const PlayStatisticsScreen({super.key});

  @override
  State<PlayStatisticsScreen> createState() => _PlayStatisticsScreenState();
}

class _PlayStatisticsScreenState extends State<PlayStatisticsScreen> {
  static const String _layerId = 'play_statistics_screen';
  final ScrollController _scrollController = ScrollController();
  late final GamepadNavigation _gamepadNav;

  @override
  void initState() {
    super.initState();
    final provider = context.read<PlayStatisticsProvider>();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _scroll(-120),
      onNavigateDown: () => _scroll(120),
      onSelectItem: () {},
      onBack: () {},
      onPreviousTab: _previousTab,
      onNextTab: _nextTab,
      onLeftBumper: _previousTab,
      onRightBumper: _nextTab,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      provider.load();
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  void _previousTab() {
    _cycleTab(-1);
  }

  void _nextTab() {
    _cycleTab(1);
  }

  void _cycleTab(int step) {
    SfxService().playNavSound();
    final tabs = visibleNavTabs(context.read<SqliteConfigProvider>().config);
    final current = tabs.indexOf(NavTab.statistics);
    if (current == -1 || tabs.isEmpty) return;
    final next = (current + step + tabs.length) % tabs.length;
    AppNavigation.goToTab(tabs[next].index);
  }

  void _scroll(double amount) {
    if (!_scrollController.hasClients) return;
    final target = (_scrollController.offset + amount).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(_layerId);
    _gamepadNav.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<PlayStatisticsProvider>(
      builder: (context, provider, _) {
        final stats = provider.statistics;
        return Padding(
          padding: EdgeInsets.only(top: 52.r, left: 12.r, right: 12.r),
          child: provider.isLoading
              ? const Center(child: CircularProgressIndicator())
              : ListView(
                  controller: _scrollController,
                  padding: EdgeInsets.only(bottom: 18.r),
                  children: [
                    _SummaryRow(statistics: stats),
                    SizedBox(height: 12.r),
                    _WeeklyChart(days: stats.days),
                    SizedBox(height: 12.r),
                    _Platforms(platforms: stats.platforms),
                    SizedBox(height: 12.r),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          flex: 6,
                          child: _TopGames(games: stats.topGames),
                        ),
                        SizedBox(width: 12.r),
                        Expanded(
                          flex: 5,
                          child: _RecentSessions(
                            sessions: stats.recentSessions,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
        );
      },
    );
  }
}

class _SummaryRow extends StatelessWidget {
  final PlayStatistics statistics;

  const _SummaryRow({required this.statistics});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _SummaryCard(
            icon: Symbols.schedule_rounded,
            value: GameUtils.formatPlayTime(statistics.totalSeconds),
            label: AppLocale.statisticsTotalPlaytime.getString(context),
          ),
        ),
        SizedBox(width: 10.r),
        Expanded(
          child: _SummaryCard(
            icon: Symbols.sports_esports_rounded,
            value: '${statistics.gamesPlayed}',
            label: AppLocale.statisticsGamesPlayed.getString(context),
          ),
        ),
        SizedBox(width: 10.r),
        Expanded(
          child: _SummaryCard(
            icon: Symbols.play_circle_rounded,
            value: '${statistics.sessionCount}',
            label: AppLocale.statisticsSessions.getString(context),
          ),
        ),
        SizedBox(width: 10.r),
        Expanded(
          child: _SummaryCard(
            icon: Symbols.timer_rounded,
            value: GameUtils.formatPlayTime(statistics.averageSessionSeconds),
            label: AppLocale.statisticsAverageSession.getString(context),
          ),
        ),
      ],
    );
  }
}

class _SummaryCard extends StatelessWidget {
  final IconData icon;
  final String value;
  final String label;

  const _SummaryCard({
    required this.icon,
    required this.value,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return NeoGlass(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 12.r, vertical: 10.r),
        child: Row(
          children: [
            Icon(icon, color: scheme.primary, size: 22.r),
            SizedBox(width: 9.r),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 18.r,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 9.r,
                      color: scheme.onSurface.withValues(alpha: 0.68),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WeeklyChart extends StatelessWidget {
  final List<PlayDay> days;

  const _WeeklyChart({required this.days});

  @override
  Widget build(BuildContext context) {
    return NeoGlass(
      child: Padding(
        padding: EdgeInsets.all(14.r),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              AppLocale.statisticsThisWeek.getString(context),
              style: TextStyle(fontSize: 15.r, fontWeight: FontWeight.w700),
            ),
            SizedBox(height: 10.r),
            SizedBox(
              height: 112.r,
              child: CustomPaint(
                painter: _WeeklyChartPainter(
                  days: days,
                  scheme: Theme.of(context).colorScheme,
                  weekdayLabels: MaterialLocalizations.of(context)
                      .narrowWeekdays,
                ),
                size: Size.infinite,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WeeklyChartPainter extends CustomPainter {
  final List<PlayDay> days;
  final ColorScheme scheme;
  final List<String> weekdayLabels;

  const _WeeklyChartPainter({
    required this.days,
    required this.scheme,
    required this.weekdayLabels,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final maxSeconds = days.fold<int>(
      1,
      (max, day) => day.durationSeconds > max ? day.durationSeconds : max,
    );
    final barAreaHeight = size.height - 20.r;
    final slot = size.width / 7;
    final barWidth = slot * 0.48;
    final barPaint = Paint()..color = scheme.primary;
    final guidePaint = Paint()
      ..color = scheme.outline.withValues(alpha: 0.2)
      ..strokeWidth = 1;
    for (var line = 1; line <= 3; line++) {
      final y = barAreaHeight * line / 3;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), guidePaint);
    }
    for (var index = 0; index < 7; index++) {
      final day = index < days.length
          ? days[index]
          : PlayDay(
              date: DateTime.now().add(Duration(days: index)),
              durationSeconds: 0,
            );
      final height = barAreaHeight * day.durationSeconds / maxSeconds;
      final left = index * slot + (slot - barWidth) / 2;
      final top = barAreaHeight - height;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, top, barWidth, height.clamp(2.0, barAreaHeight)),
          Radius.circular(5.r),
        ),
        barPaint,
      );
      final label = TextPainter(
        text: TextSpan(
          text: weekdayLabels[day.date.weekday % 7],
          style: TextStyle(
            color: scheme.onSurface.withValues(alpha: 0.65),
            fontSize: 9.r,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      label.paint(
        canvas,
        Offset(index * slot + (slot - label.width) / 2, barAreaHeight + 7.r),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WeeklyChartPainter oldDelegate) =>
      oldDelegate.days != days || oldDelegate.scheme != scheme;
}

class _TopGames extends StatelessWidget {
  final List<GamePlaySummary> games;

  const _TopGames({required this.games});

  @override
  Widget build(BuildContext context) {
    return _Panel(
      title: AppLocale.statisticsTopGames.getString(context),
      child: games.isEmpty
          ? _Empty()
          : Column(
              children: [
                for (var index = 0; index < games.length; index++) ...[
                  _GameRow(index: index + 1, game: games[index]),
                  if (index != games.length - 1) const Divider(height: 1),
                ],
              ],
            ),
    );
  }
}

class _GameRow extends StatelessWidget {
  final int index;
  final GamePlaySummary game;

  const _GameRow({required this.index, required this.game});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 7.r),
      child: Row(
        children: [
          _GameArtwork(
            romPath: game.romPath,
            systemFolder: game.systemFolder,
            gameName: game.gameName,
          ),
          SizedBox(width: 9.r),
          Text(
            '$index',
            style: TextStyle(
              color: scheme.primary,
              fontWeight: FontWeight.w800,
            ),
          ),
          SizedBox(width: 10.r),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  game.gameName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.r, fontWeight: FontWeight.w700),
                ),
                Text(
                  game.systemName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 8.r,
                    color: scheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
          ),
          Text(
            GameUtils.formatPlayTime(game.durationSeconds),
            style: TextStyle(fontSize: 11.r, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}

class _RecentSessions extends StatelessWidget {
  final List<RecentPlaySession> sessions;

  const _RecentSessions({required this.sessions});

  @override
  Widget build(BuildContext context) {
    final material = MaterialLocalizations.of(context);
    return _Panel(
      title: AppLocale.statisticsRecentSessions.getString(context),
      child: sessions.isEmpty
          ? _Empty()
          : Column(
              children: [
                for (var index = 0; index < sessions.length; index++) ...[
                  _SessionRow(
                    session: sessions[index],
                    date: material.formatMediumDate(sessions[index].endedAt),
                  ),
                  if (index != sessions.length - 1) const Divider(height: 1),
                ],
              ],
            ),
    );
  }
}

class _SessionRow extends StatelessWidget {
  final RecentPlaySession session;
  final String date;

  const _SessionRow({required this.session, required this.date});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 7.r),
      child: Row(
        children: [
          _GameArtwork(
            romPath: session.romPath,
            systemFolder: session.systemFolder,
            gameName: session.gameName,
          ),
          SizedBox(width: 8.r),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  session.gameName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.r, fontWeight: FontWeight.w700),
                ),
                Text(
                  '${session.systemName} · $date',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 8.r,
                    color: scheme.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
          ),
          Text(
            GameUtils.formatPlayTime(session.durationSeconds),
            style: TextStyle(fontSize: 10.r, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}

class _Platforms extends StatelessWidget {
  final List<PlatformPlaySummary> platforms;

  const _Platforms({required this.platforms});

  @override
  Widget build(BuildContext context) {
    return _Panel(
      title: AppLocale.statisticsByPlatform.getString(context),
      child: platforms.isEmpty
          ? _Empty()
          : Wrap(
              spacing: 10.r,
              runSpacing: 10.r,
              children: [
                for (final platform in platforms)
                  SizedBox(
                    width: 250.r,
                    child: _PlatformTile(platform: platform),
                  ),
              ],
            ),
    );
  }
}

class _PlatformTile extends StatelessWidget {
  final PlatformPlaySummary platform;

  const _PlatformTile({required this.platform});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final systems = context.watch<SqliteConfigProvider>().detectedSystems;
    SystemModel? system;
    for (final candidate in systems) {
      if (candidate.folderName == platform.systemFolder) {
        system = candidate;
        break;
      }
    }
    final customBackground = system?.customBackgroundPath;
    final themeBackground = context
        .read<NeoAssetsProvider>()
        .getBackgroundForSystemSync(platform.systemFolder);
    final backgroundPath =
        customBackground != null &&
            customBackground.isNotEmpty &&
            File(customBackground).existsSync()
        ? customBackground
        : themeBackground;
    final hasBackground =
        backgroundPath != null && File(backgroundPath).existsSync();
    return ClipRRect(
      borderRadius: BorderRadius.circular(10.r),
      child: SizedBox(
        height: 64.r,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (hasBackground)
              Image.file(
                File(backgroundPath),
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => _platformTint(scheme, system),
              )
            else
              _platformTint(scheme, system),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [
                    scheme.surface.withValues(alpha: 0.94),
                    scheme.surface.withValues(alpha: 0.7),
                    scheme.surface.withValues(alpha: 0.32),
                  ],
                  stops: const [0, 0.52, 1],
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 12.r, vertical: 8.r),
              child: Row(
                children: [
                  _PlatformLogo(
                    system: system,
                    systemFolder: platform.systemFolder,
                  ),
                  SizedBox(width: 11.r),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          platform.systemName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.r,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        SizedBox(height: 2.r),
                        Text(
                          gamesCountLabel(context, platform.gamesPlayed),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 8.r,
                            color: scheme.onSurface.withValues(alpha: 0.65),
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(width: 8.r),
                  Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: 8.r,
                      vertical: 4.r,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surface.withValues(alpha: 0.82),
                      borderRadius: BorderRadius.circular(100.r),
                    ),
                    child: Text(
                      GameUtils.formatPlayTime(platform.durationSeconds),
                      style: TextStyle(
                        fontSize: 10.r,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Widget _platformTint(ColorScheme scheme, SystemModel? system) => Stack(
  fit: StackFit.expand,
  children: [
    ColoredBox(color: scheme.surface),
    ColoredBox(
      color: (system?.color1AsColor ?? scheme.primary).withValues(alpha: 0.34),
    ),
  ],
);

class _PlatformLogo extends StatelessWidget {
  final SystemModel? system;
  final String systemFolder;

  const _PlatformLogo({required this.system, required this.systemFolder});

  @override
  Widget build(BuildContext context) {
    final customPath = system?.customLogoPath;
    final fallback = Icon(
      Symbols.videogame_asset_rounded,
      size: 23.r,
      color: Theme.of(context).colorScheme.onSurface,
    );
    Widget image =
        customPath != null &&
            customPath.isNotEmpty &&
            File(customPath).existsSync()
        ? Image.file(File(customPath), fit: BoxFit.contain)
        : Image.asset(
            'assets/images/logos/$systemFolder.webp',
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => fallback,
          );
    image = ColorFiltered(
      colorFilter: ColorFilter.mode(
        Theme.of(context).colorScheme.onSurface,
        BlendMode.srcIn,
      ),
      child: image,
    );
    return SizedBox(width: 58.r, height: 34.r, child: image);
  }
}

class _GameArtwork extends StatelessWidget {
  final String romPath;
  final String systemFolder;
  final String gameName;

  const _GameArtwork({
    required this.romPath,
    required this.systemFolder,
    required this.gameName,
  });

  @override
  Widget build(BuildContext context) {
    final fileProvider = context.watch<FileProvider>();
    String decodedPath;
    try {
      decodedPath = Uri.decodeComponent(romPath);
    } on FormatException {
      decodedPath = romPath;
    }
    final romName = decodedPath.split('/').last;
    final game = GameModel(
      romname: romName,
      realname: gameName,
      name: gameName,
      year: '',
      developer: '',
      publisher: '',
      genre: '',
      players: '',
      rating: 0,
      romPath: romPath,
      systemFolderName: systemFolder,
    );
    final candidate = game.getImagePath(systemFolder, 'box2d', fileProvider);
    final hasArtwork = File(candidate).existsSync();
    return SizedBox(
      width: 30.r,
      height: 40.r,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5.r),
        child: hasArtwork
            ? Image.file(File(candidate), fit: BoxFit.contain)
            : ColoredBox(
                color: Theme.of(context).colorScheme.surfaceContainerHighest
                    .withValues(alpha: 0.65),
                child: Icon(
                  Symbols.sports_esports_rounded,
                  size: 17.r,
                  color: Theme.of(context).colorScheme.onSurface
                      .withValues(alpha: 0.55),
                ),
              ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  final String title;
  final Widget child;

  const _Panel({required this.title, required this.child});

  @override
  Widget build(BuildContext context) {
    return NeoGlass(
      child: Padding(
        padding: EdgeInsets.all(12.r),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(fontSize: 14.r, fontWeight: FontWeight.w700),
            ),
            SizedBox(height: 6.r),
            child,
          ],
        ),
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 20.r),
      child: Center(
        child: Text(
          AppLocale.statisticsNoData.getString(context),
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 10.r,
            color: Theme.of(context).colorScheme.onSurface
                .withValues(alpha: 0.6),
          ),
        ),
      ),
    );
  }
}
