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

enum _StatisticsFocus { range, games, platforms }

class _PlayStatisticsScreenState extends State<PlayStatisticsScreen> {
  static const String _layerId = 'play_statistics_screen';
  final ScrollController _scrollController = ScrollController();
  _StatisticsFocus _focus = _StatisticsFocus.range;
  bool _chartEntered = false;
  int _chartDayIndex = 0;
  late final GamepadNavigation _gamepadNav;

  @override
  void initState() {
    super.initState();
    final provider = context.read<PlayStatisticsProvider>();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _navigateVertical(-1),
      onNavigateDown: () => _navigateVertical(1),
      onNavigateLeft: () => _chartEntered ? _moveChartDay(-1) : _moveFocus(-1),
      onNavigateRight: () => _chartEntered ? _moveChartDay(1) : _moveFocus(1),
      onSelectItem: _activateFocused,
      onBack: _moveFocusBack,
      onPreviousTab: _previousTab,
      onNextTab: _nextTab,
      onLeftBumper: _previousTab,
      onRightBumper: _nextTab,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await provider.restoreRange();
      if (!mounted) return;
      await provider.load();
      if (!mounted) return;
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

  void _scrollPage(double amount) {
    if (!_scrollController.hasClients) return;
    final controller = _scrollController;
    final target = (controller.offset + amount).clamp(
      0.0,
      controller.position.maxScrollExtent,
    );
    controller.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
    );
  }

  void _moveFocus(int delta) {
    if (_chartEntered) {
      _moveChartDay(delta);
      return;
    }
    final total = _StatisticsFocus.values.length;
    final next = (_focus.index + delta + total) % total;
    if (next == _focus.index) return;
    setState(() => _focus = _StatisticsFocus.values[next]);
    SfxService().playNavSound();
  }

  void _moveFocusBack() {
    if (_chartEntered) {
      setState(() => _chartEntered = false);
      return;
    }
    if (_focus == _StatisticsFocus.range) return;
    setState(() => _focus = _StatisticsFocus.values[_focus.index - 1]);
  }

  void _navigateVertical(int delta) {
    if (_chartEntered) {
      _cycleRange();
      return;
    }
    if (delta < 0 && _focus != _StatisticsFocus.range) {
      setState(() => _focus = _StatisticsFocus.range);
      _scrollPage(-120);
      return;
    }
    if (delta > 0 && _focus == _StatisticsFocus.range) {
      setState(() => _focus = _StatisticsFocus.games);
      _scrollPage(120);
      return;
    }
    _scrollPage(delta * 120);
  }

  Future<void> _activateFocused() {
    return switch (_focus) {
      _StatisticsFocus.range =>
        _chartEntered ? _openSelectedDay() : _enterChart(),
      _StatisticsFocus.games => _openTopGames(),
      _StatisticsFocus.platforms => _openPlatformDetails(),
    };
  }

  Future<void> _cycleRange() async {
    final provider = context.read<PlayStatisticsProvider>();
    await provider.setRangeDays(provider.rangeDays == 7 ? 30 : 7);
    if (mounted) {
      final count = provider.statistics.days.length;
      setState(() {
        _chartDayIndex = count == 0 ? 0 : _chartDayIndex.clamp(0, count - 1);
        if (count == 0) _chartEntered = false;
      });
    }
  }

  Future<void> _enterChart() async {
    final days = context.read<PlayStatisticsProvider>().statistics.days;
    if (days.isEmpty) return;
    setState(() {
      _chartEntered = true;
      _chartDayIndex = days.length - 1;
    });
    SfxService().playNavSound();
  }

  void _moveChartDay(int delta) {
    final days = context.read<PlayStatisticsProvider>().statistics.days;
    if (days.isEmpty) return;
    final next = (_chartDayIndex + delta).clamp(0, days.length - 1);
    if (next == _chartDayIndex) return;
    setState(() => _chartDayIndex = next);
    SfxService().playNavSound();
  }

  Future<void> _openSelectedDay() async {
    final days = context.read<PlayStatisticsProvider>().statistics.days;
    if (days.isEmpty) return;
    await _openDayDetails(days[_chartDayIndex.clamp(0, days.length - 1)]);
  }

  Future<void> _openTopGames() async {
    final stats = context.read<PlayStatisticsProvider>().statistics;
    final games = stats.topGames;
    if (games.isEmpty) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (context) =>
          _TopGamesDialog(games: games, totalSeconds: stats.totalSeconds),
    );
  }

  Future<void> _openPlatformDetails() async {
    final platforms = context
        .read<PlayStatisticsProvider>()
        .statistics
        .platforms;
    if (platforms.isEmpty) return;
    final stats = context.read<PlayStatisticsProvider>().statistics;
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (context) => _PlatformsDialog(
        platforms: platforms,
        totalSeconds: stats.totalSeconds,
      ),
    );
  }

  Future<void> _openDayDetails(PlayDay day) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (context) => _DayDetailsDialog(day: day, sessions: day.sessions),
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
                    _WeeklyChart(
                      days: stats.days,
                      rangeDays: stats.rangeDays,
                      focused: _focus == _StatisticsFocus.range,
                      entered: _chartEntered,
                      selectedDayIndex: _chartDayIndex,
                      activeStreakDays: stats.activeStreakDays,
                      onRangeChanged: (days) => context
                          .read<PlayStatisticsProvider>()
                          .setRangeDays(days),
                      onDayTap: _openDayDetails,
                    ),
                    SizedBox(height: 12.r),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          flex: 6,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _openTopGames,
                            child: _TopGames(
                              games: stats.topGames.take(5).toList(),
                              canExpand: stats.topGames.length > 5,
                              focused: _focus == _StatisticsFocus.games,
                            ),
                          ),
                        ),
                        SizedBox(width: 12.r),
                        Expanded(
                          flex: 5,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _openPlatformDetails,
                            child: _Platforms(
                              platforms: stats.platforms.take(3).toList(),
                              focused: _focus == _StatisticsFocus.platforms,
                              canExpand: stats.platforms.length > 3,
                            ),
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
    final scheme = Theme.of(context).colorScheme;
    final delta = statistics.previousTotalSeconds == 0
        ? null
        : ((statistics.totalSeconds - statistics.previousTotalSeconds) *
                  100 /
                  statistics.previousTotalSeconds)
              .round();
    return NeoGlass(
      child: IntrinsicHeight(
        child: Row(
          children: [
            Expanded(
              child: _SummaryCard(
                icon: Symbols.schedule_rounded,
                value: GameUtils.formatPlayTime(statistics.totalSeconds),
                label: AppLocale.statisticsTotalPlaytime.getString(context),
                detail: delta == null
                    ? AppLocale.statisticsNoPreviousPeriod.getString(context)
                    : '${delta >= 0 ? '+' : ''}$delta%',
              ),
            ),
            VerticalDivider(
              width: 1.r,
              color: scheme.outline.withValues(alpha: 0.28),
            ),
            Expanded(
              child: _SummaryCard(
                icon: Symbols.sports_esports_rounded,
                value: '${statistics.gamesPlayed}',
                label: AppLocale.statisticsGamesPlayed.getString(context),
              ),
            ),
            VerticalDivider(
              width: 1.r,
              color: scheme.outline.withValues(alpha: 0.28),
            ),
            Expanded(
              child: _SummaryCard(
                icon: Symbols.play_circle_rounded,
                value: '${statistics.sessionCount}',
                label: AppLocale.statisticsSessions.getString(context),
              ),
            ),
            VerticalDivider(
              width: 1.r,
              color: scheme.outline.withValues(alpha: 0.28),
            ),
            Expanded(
              child: _SummaryCard(
                icon: Symbols.timer_rounded,
                value: GameUtils.formatPlayTime(
                  statistics.averageSessionSeconds,
                ),
                label: AppLocale.statisticsAverageSession.getString(context),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  final IconData icon;
  final String value;
  final String label;
  final String? detail;

  const _SummaryCard({
    required this.icon,
    required this.value,
    required this.label,
    this.detail,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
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
                  style: TextStyle(fontSize: 18.r, fontWeight: FontWeight.w800),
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
                if (detail != null)
                  Text(
                    detail!,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 7.r,
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WeeklyChart extends StatelessWidget {
  final List<PlayDay> days;
  final int rangeDays;
  final bool focused;
  final bool entered;
  final int selectedDayIndex;
  final ValueChanged<int> onRangeChanged;
  final ValueChanged<PlayDay> onDayTap;
  final int activeStreakDays;

  const _WeeklyChart({
    required this.days,
    required this.rangeDays,
    required this.focused,
    required this.entered,
    required this.selectedDayIndex,
    required this.onRangeChanged,
    required this.onDayTap,
    required this.activeStreakDays,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14.r),
        border: Border.all(
          color: focused
              ? Theme.of(context).colorScheme.primary
              : Colors.transparent,
          width: 2.r,
        ),
      ),
      child: NeoGlass(
        child: Padding(
          padding: EdgeInsets.all(focused ? 12.r : 14.r),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      rangeDays == 7
                          ? AppLocale.statisticsLast7Days.getString(context)
                          : AppLocale.statisticsLast30Days.getString(context),
                      style: TextStyle(
                        fontSize: 15.r,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Icon(
                    Symbols.play_circle_rounded,
                    size: 12.r,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  SizedBox(width: 4.r),
                  Text(
                    AppLocale.statisticsSessions.getString(context),
                    style: TextStyle(
                      fontSize: 8.r,
                      color: Theme.of(context).colorScheme.onSurface
                          .withValues(alpha: 0.65),
                    ),
                  ),
                  SizedBox(width: 8.r),
                  _RangeSelector(
                    days: rangeDays,
                    focused: focused,
                    onChanged: onRangeChanged,
                  ),
                  if (activeStreakDays > 0) ...[
                    SizedBox(width: 8.r),
                    _StreakPill(days: activeStreakDays),
                  ],
                ],
              ),
              SizedBox(height: 10.r),
              SizedBox(
                height: 112.r,
                child: LayoutBuilder(
                  builder: (context, constraints) => GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: days.isEmpty
                        ? null
                        : (details) {
                            final index =
                                (details.localPosition.dx /
                                        constraints.maxWidth *
                                        days.length)
                                    .floor()
                                    .clamp(0, days.length - 1);
                            onDayTap(days[index]);
                          },
                    child: CustomPaint(
                      painter: _WeeklyChartPainter(
                        days: days,
                        selectedDayIndex: entered ? selectedDayIndex : null,
                        scheme: Theme.of(context).colorScheme,
                        weekdayLabels: MaterialLocalizations.of(context)
                            .narrowWeekdays,
                      ),
                      size: Size.infinite,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StreakPill extends StatelessWidget {
  final int days;

  const _StreakPill({required this.days});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8.r, vertical: 4.r),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(100.r),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Symbols.local_fire_department_rounded,
            size: 12.r,
            color: scheme.primary,
          ),
          SizedBox(width: 3.r),
          Text(
            '$days',
            style: TextStyle(
              fontSize: 8.r,
              color: scheme.primary,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    );
  }
}

class _DayDetailsDialog extends StatefulWidget {
  final PlayDay day;
  final List<RecentPlaySession> sessions;

  const _DayDetailsDialog({required this.day, required this.sessions});

  @override
  State<_DayDetailsDialog> createState() => _DayDetailsDialogState();
}

class _DayDetailsDialogState extends State<_DayDetailsDialog> {
  static const String _layerId = 'statistics_day_details_dialog';
  late final GamepadNavigation _gamepadNav;
  final ScrollController _scrollController = ScrollController();
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onSelectItem: _close,
      onBack: _close,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        modal: true,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  void _close() => Navigator.of(context).pop();

  void _move(int delta) {
    if (widget.sessions.isEmpty) return;
    final next = (_selected + delta).clamp(0, widget.sessions.length - 1);
    if (next == _selected) return;
    setState(() => _selected = next);
    SfxService().playNavSound();
    if (_scrollController.hasClients) {
      final position = _scrollController.position;
      final target = next * 49.r - (position.viewportDimension - 44.r) / 2;
      _scrollController.animateTo(
        target.clamp(0.0, position.maxScrollExtent),
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
      );
    }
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
    final day = widget.day;
    final sessions = widget.sessions;
    final material = MaterialLocalizations.of(context);
    return Dialog(
      insetPadding: EdgeInsets.symmetric(horizontal: 70.r, vertical: 40.r),
      backgroundColor: Colors.transparent,
      child: NeoGlass(
        child: SizedBox(
          width: 470.r,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(18.r, 14.r, 18.r, 10.r),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        material.formatFullDate(day.date),
                        style: TextStyle(
                          fontSize: 16.r,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    Text(
                      GameUtils.formatPlayTime(day.durationSeconds),
                      style: TextStyle(
                        fontSize: 14.r,
                        fontWeight: FontWeight.w800,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: sessions.isEmpty
                    ? _Empty()
                    : ListView.separated(
                        controller: _scrollController,
                        padding: EdgeInsets.fromLTRB(14.r, 0, 14.r, 14.r),
                        itemCount: sessions.length,
                        itemBuilder: (context, index) {
                          final session = sessions[index];
                          final selected = index == _selected;
                          return Container(
                            height: 44.r,
                            padding: EdgeInsets.symmetric(horizontal: 8.r),
                            decoration: BoxDecoration(
                              color: selected
                                  ? Theme.of(context).colorScheme.primary
                                        .withValues(alpha: 0.1)
                                  : Colors.transparent,
                              border: Border.all(
                                color: selected
                                    ? Theme.of(context).colorScheme.primary
                                    : Colors.transparent,
                                width: 1.5.r,
                              ),
                              borderRadius: BorderRadius.circular(8.r),
                            ),
                            child: Row(
                              children: [
                                _GameArtwork(
                                  romPath: session.romPath,
                                  systemFolder: session.systemFolder,
                                  gameName: session.gameName,
                                ),
                                SizedBox(width: 10.r),
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        session.gameName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.r,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                      Text(
                                        session.systemName,
                                        style: TextStyle(fontSize: 8.r),
                                      ),
                                    ],
                                  ),
                                ),
                                Text(
                                  GameUtils.formatPlayTime(
                                    session.durationSeconds,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                        separatorBuilder: (_, _) => SizedBox(height: 5.r),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RangeSelector extends StatelessWidget {
  final int days;
  final bool focused;
  final ValueChanged<int> onChanged;

  const _RangeSelector({
    required this.days,
    required this.focused,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(100.r),
        border: Border.all(
          color: focused ? scheme.primary : Colors.transparent,
          width: 2.r,
        ),
      ),
      child: Row(
        children: [
          for (final option in [7, 30])
            InkWell(
              borderRadius: BorderRadius.circular(100.r),
              onTap: () => onChanged(option),
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: 8.r, vertical: 3.r),
                decoration: BoxDecoration(
                  color: days == option
                      ? scheme.primary.withValues(alpha: 0.18)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(100.r),
                ),
                child: Text(
                  option == 7
                      ? AppLocale.statisticsLast7Days.getString(context)
                      : AppLocale.statisticsLast30Days.getString(context),
                  style: TextStyle(
                    fontSize: 8.r,
                    fontWeight: days == option
                        ? FontWeight.w800
                        : FontWeight.w500,
                    color: days == option ? scheme.primary : scheme.onSurface,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _WeeklyChartPainter extends CustomPainter {
  final List<PlayDay> days;
  final ColorScheme scheme;
  final List<String> weekdayLabels;
  final int? selectedDayIndex;

  const _WeeklyChartPainter({
    required this.days,
    required this.scheme,
    required this.weekdayLabels,
    this.selectedDayIndex,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final maxSeconds = days.fold<int>(
      1,
      (max, day) => day.durationSeconds > max ? day.durationSeconds : max,
    );
    final barAreaHeight = size.height - 20.r;
    final slot = size.width / days.length;
    final barWidth = slot * 0.48;
    final barPaint = Paint()..color = scheme.primary;
    final guidePaint = Paint()
      ..color = scheme.outline.withValues(alpha: 0.2)
      ..strokeWidth = 1;
    for (var line = 1; line <= 3; line++) {
      final y = barAreaHeight * line / 3;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), guidePaint);
    }
    final compact = days.length > 7;
    for (var index = 0; index < days.length; index++) {
      final day = days[index];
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
      if (selectedDayIndex == index) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left - 3.r, 0, barWidth + 6.r, barAreaHeight),
            Radius.circular(7.r),
          ),
          Paint()
            ..color = scheme.primary.withValues(alpha: 0.32)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.r,
        );
      }
      if (!compact && day.durationSeconds > 0) {
        final duration = TextPainter(
          text: TextSpan(
            text: GameUtils.formatPlayTime(day.durationSeconds),
            style: TextStyle(
              color: scheme.onSurface.withValues(alpha: 0.82),
              fontSize: 8.r,
              fontWeight: FontWeight.w700,
            ),
          ),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout(maxWidth: slot - 4.r);
        duration.paint(
          canvas,
          Offset(
            index * slot + (slot - duration.width) / 2,
            (top - duration.height - 3.r).clamp(0.0, barAreaHeight),
          ),
        );
      }
      final showLabel = !compact || index % 5 == 0 || index == days.length - 1;
      final label = TextPainter(
        text: TextSpan(
          text: compact
              ? '${day.date.day}'
              : weekdayLabels[day.date.weekday % 7],
          style: TextStyle(
            color: scheme.onSurface.withValues(alpha: 0.65),
            fontSize: 9.r,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      if (showLabel) {
        label.paint(
          canvas,
          Offset(index * slot + (slot - label.width) / 2, barAreaHeight + 7.r),
        );
      }
      if (!compact) {
        final sessions = TextPainter(
          text: TextSpan(
            text: '${day.sessionCount}×',
            style: TextStyle(
              color: day.sessionCount > 0
                  ? scheme.primary
                  : scheme.onSurface.withValues(alpha: 0.35),
              fontSize: 7.r,
              fontWeight: FontWeight.w700,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        sessions.paint(
          canvas,
          Offset(
            index * slot + (slot - sessions.width) / 2,
            barAreaHeight + 17.r,
          ),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _WeeklyChartPainter oldDelegate) =>
      oldDelegate.days != days ||
      oldDelegate.scheme != scheme ||
      oldDelegate.selectedDayIndex != selectedDayIndex;
}

class _TopGames extends StatelessWidget {
  final List<GamePlaySummary> games;
  final bool canExpand;
  final bool focused;

  const _TopGames({
    required this.games,
    this.canExpand = false,
    this.focused = false,
  });

  @override
  Widget build(BuildContext context) {
    return _Panel(
      focused: focused,
      title: AppLocale.statisticsTopGames.getString(context),
      trailing: canExpand
          ? Icon(
              Symbols.open_in_full_rounded,
              size: 15.r,
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: 0.7),
            )
          : null,
      child: games.isEmpty
          ? SizedBox(height: 214.r, child: _Empty())
          : SizedBox(
              height: 214.r,
              child: Column(
                children: [
                  for (var index = 0; index < games.length; index++) ...[
                    _GameRow(index: index + 1, game: games[index]),
                    if (index != games.length - 1) SizedBox(height: 4.r),
                  ],
                ],
              ),
            ),
    );
  }
}

class _TopGamesDialog extends StatefulWidget {
  final List<GamePlaySummary> games;
  final int totalSeconds;

  const _TopGamesDialog({required this.games, required this.totalSeconds});

  @override
  State<_TopGamesDialog> createState() => _TopGamesDialogState();
}

class _TopGamesDialogState extends State<_TopGamesDialog> {
  static const String _layerId = 'statistics_top_games_dialog';
  late final GamepadNavigation _gamepadNav;
  final ScrollController _scrollController = ScrollController();
  int _selected = 0;
  int? _expanded;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onSelectItem: _toggleExpanded,
      onBack: _back,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        modal: true,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  void _move(int delta) {
    final next = (_selected + delta).clamp(0, widget.games.length - 1);
    if (next == _selected) return;
    setState(() => _selected = next);
    SfxService().playNavSound();
    final key = _rowKeys[next];
    if (key?.currentContext case final context?) {
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        alignment: 0.5,
      );
    }
  }

  final Map<int, GlobalKey> _rowKeys = {};

  void _toggleExpanded([int? index]) {
    final target = index ?? _selected;
    setState(() {
      _selected = target;
      _expanded = _expanded == target ? null : target;
    });
    SfxService().playNavSound();
  }

  void _back() {
    if (_expanded != null) {
      setState(() => _expanded = null);
    } else {
      Navigator.of(context).pop();
    }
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
    return Dialog(
      insetPadding: EdgeInsets.symmetric(horizontal: 70.r, vertical: 34.r),
      backgroundColor: Colors.transparent,
      child: NeoGlass(
        child: SizedBox(
          width: 470.r,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(18.r, 14.r, 18.r, 10.r),
                child: Text(
                  AppLocale.statisticsTopGames.getString(context),
                  style: TextStyle(fontSize: 17.r, fontWeight: FontWeight.w800),
                ),
              ),
              Expanded(
                child: Scrollbar(
                  controller: _scrollController,
                  child: ListView.separated(
                    controller: _scrollController,
                    padding: EdgeInsets.fromLTRB(14.r, 0, 14.r, 14.r),
                    itemCount: widget.games.length,
                    itemBuilder: (context, index) {
                      final key = _rowKeys.putIfAbsent(
                        index,
                        () => GlobalKey(),
                      );
                      return _ExpandedGameRow(
                        key: key,
                        index: index + 1,
                        game: widget.games[index],
                        selected: index == _selected,
                        expanded: index == _expanded,
                        totalSeconds: widget.totalSeconds,
                        onTap: () => _toggleExpanded(index),
                      );
                    },
                    separatorBuilder: (_, _) => SizedBox(height: 8.r),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ExpandedGameRow extends StatelessWidget {
  final int index;
  final GamePlaySummary game;
  final bool selected;
  final bool expanded;
  final int totalSeconds;
  final VoidCallback onTap;

  const _ExpandedGameRow({
    super.key,
    required this.index,
    required this.game,
    required this.selected,
    required this.expanded,
    required this.totalSeconds,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: expanded ? 118.r : 64.r,
      child: Container(
        padding: EdgeInsets.all(8.r),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primary.withValues(alpha: 0.16)
              : scheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(10.r),
          border: Border.all(
            color: selected
                ? scheme.primary
                : scheme.outline.withValues(alpha: 0.2),
            width: selected ? 2.r : 1.r,
          ),
        ),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10.r),
          child: Column(
            children: [
              Expanded(
                child: Row(
                  children: [
                    _GameArtwork(
                      romPath: game.romPath,
                      systemFolder: game.systemFolder,
                      gameName: game.gameName,
                    ),
                    SizedBox(width: 12.r),
                    Text(
                      '$index',
                      style: TextStyle(
                        color: scheme.primary,
                        fontSize: 16.r,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    SizedBox(width: 12.r),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            game.gameName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.r,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          Text(
                            game.systemName,
                            style: TextStyle(
                              fontSize: 9.r,
                              color: scheme.onSurface.withValues(alpha: 0.65),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: 9.r,
                        vertical: 4.r,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surface.withValues(alpha: 0.8),
                        borderRadius: BorderRadius.circular(100.r),
                      ),
                      child: Text(
                        GameUtils.formatPlayTime(game.durationSeconds),
                        style: TextStyle(
                          fontSize: 11.r,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (expanded) ...[
                SizedBox(height: 6.r),
                Row(
                  children: [
                    _GameStat(
                      label: AppLocale.statisticsSessions.getString(context),
                      value: '${game.sessionCount}',
                    ),
                    SizedBox(width: 8.r),
                    _GameStat(
                      label: AppLocale.statisticsAverageSession.getString(
                        context,
                      ),
                      value: GameUtils.formatPlayTime(
                        game.sessionCount == 0
                            ? 0
                            : game.durationSeconds ~/ game.sessionCount,
                      ),
                    ),
                    SizedBox(width: 8.r),
                    _GameStat(
                      label: AppLocale.statisticsShare.getString(context),
                      value: totalSeconds == 0
                          ? '0%'
                          : '${(game.durationSeconds * 100 / totalSeconds).round()}%',
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _GameStat extends StatelessWidget {
  final String label;
  final String value;

  const _GameStat({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Expanded(
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 8.r, vertical: 5.r),
        decoration: BoxDecoration(
          color: scheme.surface.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(8.r),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 7.r,
                color: scheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
            Text(
              value,
              maxLines: 1,
              style: TextStyle(fontSize: 11.r, fontWeight: FontWeight.w800),
            ),
          ],
        ),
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
    return SizedBox(
      height: 38.r,
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: 2.r),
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
                    style: TextStyle(
                      fontSize: 12.r,
                      fontWeight: FontWeight.w700,
                    ),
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
      ),
    );
  }
}

class _Platforms extends StatelessWidget {
  final List<PlatformPlaySummary> platforms;
  final bool focused;
  final bool canExpand;

  const _Platforms({
    required this.platforms,
    required this.focused,
    this.canExpand = false,
  });

  @override
  Widget build(BuildContext context) {
    return _Panel(
      title: AppLocale.statisticsByPlatform.getString(context),
      trailing: canExpand
          ? Icon(
              Symbols.open_in_full_rounded,
              size: 15.r,
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: 0.7),
            )
          : null,
      focused: focused,
      child: platforms.isEmpty
          ? SizedBox(height: 214.r, child: _Empty())
          : SizedBox(
              height: 214.r,
              child: Column(
                children: [
                  for (var index = 0; index < platforms.length; index++) ...[
                    _PlatformTile(platform: platforms[index]),
                    if (index != platforms.length - 1) SizedBox(height: 8.r),
                  ],
                ],
              ),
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
    final label = system?.shortName?.isNotEmpty == true
        ? system!.shortName!
        : platform.systemName;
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
                    scheme.surface.withValues(alpha: 0.9),
                    scheme.surface.withValues(alpha: 0.68),
                    scheme.surface.withValues(alpha: 0.22),
                  ],
                  stops: const [0, 0.58, 1],
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 10.r, vertical: 6.r),
              child: Row(
                children: [
                  _PlatformLogo(
                    system: system,
                    systemFolder: platform.systemFolder,
                  ),
                  SizedBox(width: 10.r),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.r,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          gamesCountLabel(context, platform.gamesPlayed),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 8.r,
                            color: scheme.onSurface.withValues(alpha: 0.62),
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(width: 8.r),
                  _PlatformPill(
                    text: GameUtils.formatPlayTime(platform.durationSeconds),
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

class _PlatformsDialog extends StatefulWidget {
  final List<PlatformPlaySummary> platforms;
  final int totalSeconds;

  const _PlatformsDialog({required this.platforms, required this.totalSeconds});

  @override
  State<_PlatformsDialog> createState() => _PlatformsDialogState();
}

class _PlatformsDialogState extends State<_PlatformsDialog> {
  static const String _layerId = 'statistics_platforms_dialog';
  late final GamepadNavigation _gamepadNav;
  final ScrollController _scrollController = ScrollController();
  int _selected = 0;
  int? _expanded;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onSelectItem: _toggleExpanded,
      onBack: _back,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _layerId,
        modal: true,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  void _move(int delta) {
    final next = (_selected + delta).clamp(0, widget.platforms.length - 1);
    if (next == _selected) return;
    setState(() => _selected = next);
    SfxService().playNavSound();
    final key = _rowKeys[next];
    if (key?.currentContext case final context?) {
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        alignment: 0.5,
      );
    }
  }

  final Map<int, GlobalKey> _rowKeys = {};

  void _toggleExpanded() {
    setState(() => _expanded = _expanded == _selected ? null : _selected);
    SfxService().playNavSound();
  }

  void _back() {
    if (_expanded != null) {
      setState(() => _expanded = null);
    } else {
      Navigator.of(context).pop();
    }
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
    final maxWidth = (MediaQuery.sizeOf(context).width - 40.r).clamp(
      280.r,
      720.r,
    );
    return Dialog(
      insetPadding: EdgeInsets.symmetric(horizontal: 20.r, vertical: 24.r),
      backgroundColor: Colors.transparent,
      child: NeoGlass(
        child: SizedBox(
          width: maxWidth,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(18.r, 14.r, 18.r, 10.r),
                child: Text(
                  AppLocale.statisticsByPlatform.getString(context),
                  style: TextStyle(fontSize: 17.r, fontWeight: FontWeight.w800),
                ),
              ),
              Expanded(
                child: Scrollbar(
                  controller: _scrollController,
                  child: ListView.separated(
                    controller: _scrollController,
                    padding: EdgeInsets.fromLTRB(14.r, 0, 14.r, 14.r),
                    itemCount: widget.platforms.length,
                    itemBuilder: (context, index) {
                      final key = _rowKeys.putIfAbsent(
                        index,
                        () => GlobalKey(),
                      );
                      return _ExpandedPlatformRow(
                        key: key,
                        platform: widget.platforms[index],
                        selected: index == _selected,
                        expanded: index == _expanded,
                        totalSeconds: widget.totalSeconds,
                        onTap: () => setState(() {
                          _selected = index;
                          _expanded = _expanded == index ? null : index;
                        }),
                      );
                    },
                    separatorBuilder: (_, _) => SizedBox(height: 8.r),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ExpandedPlatformRow extends StatelessWidget {
  final PlatformPlaySummary platform;
  final bool selected;
  final bool expanded;
  final int totalSeconds;
  final VoidCallback onTap;

  const _ExpandedPlatformRow({
    super.key,
    required this.platform,
    required this.selected,
    required this.expanded,
    required this.totalSeconds,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: EdgeInsets.all(8.r),
      decoration: BoxDecoration(
        color: selected
            ? scheme.primary.withValues(alpha: 0.14)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(10.r),
        border: Border.all(
          color: selected
              ? scheme.primary
              : scheme.outline.withValues(alpha: 0.2),
          width: selected ? 2.r : 1.r,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10.r),
        child: Column(
          children: [
            _PlatformTile(platform: platform),
            if (expanded) ...[
              SizedBox(height: 6.r),
              Row(
                children: [
                  _GameStat(
                    label: AppLocale.statisticsGamesPlayed.getString(context),
                    value: '${platform.gamesPlayed}',
                  ),
                  SizedBox(width: 8.r),
                  _GameStat(
                    label: AppLocale.statisticsSessions.getString(context),
                    value: '${platform.sessionCount}',
                  ),
                  SizedBox(width: 8.r),
                  _GameStat(
                    label: AppLocale.statisticsShare.getString(context),
                    value: totalSeconds == 0
                        ? '0%'
                        : '${(platform.durationSeconds * 100 / totalSeconds).round()}%',
                  ),
                ],
              ),
            ],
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
    return SizedBox(width: 50.r, height: 34.r, child: image);
  }
}

class _PlatformPill extends StatelessWidget {
  final String text;

  const _PlatformPill({required this.text});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 8.r, vertical: 3.r),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: 0.84),
        borderRadius: BorderRadius.circular(100.r),
        border: Border.all(
          color: scheme.outline.withValues(alpha: 0.5),
          width: 1.r,
        ),
      ),
      child: Text(
        text.toUpperCase(),
        maxLines: 1,
        style: TextStyle(
          fontSize: 8.r,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.5,
        ),
      ),
    );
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
      width: 24.r,
      height: 34.r,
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
  final Widget? trailing;
  final bool focused;

  const _Panel({
    required this.title,
    required this.child,
    this.trailing,
    this.focused = false,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14.r),
        border: Border.all(
          color: focused
              ? Theme.of(context).colorScheme.primary
              : Colors.transparent,
          width: 2.r,
        ),
      ),
      child: NeoGlass(
        child: Padding(
          padding: EdgeInsets.all(focused ? 10.r : 12.r),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 14.r,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  ?trailing,
                ],
              ),
              SizedBox(height: 6.r),
              child,
            ],
          ),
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
