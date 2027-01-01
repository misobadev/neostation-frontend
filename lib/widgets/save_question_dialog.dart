import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../l10n/app_locale.dart';
import '../models/game_model.dart';
import '../providers/sqlite_config_provider.dart';
import '../services/gamepad/gamepad_navigation_manager.dart';
import '../sync/engine/sync_decision.dart' show PlayerChoice;
import '../themes/corner_radii.dart';
import '../utils/game_launch_utils.dart';
import '../utils/gamepad_nav.dart';
import '../utils/save_question_view.dart';
import '../utils/time_format.dart';
import 'core_footer.dart';

/// Asks which save to use at a launch of [game]: this device's or the server's.
AskPlayerAtLaunch askWhichSave(GameModel game) =>
    (context, question, withdrawn) async {
      final view = SaveQuestionView.of(question, gameName: _nameOf(game));
      final option = await _ask(
        context,
        withdrawn,
        (asked) => SaveQuestionDialog(view: view, asked: asked),
      );
      return switch (option) {
        TwoWayOption.left => PlayerChoice.thisDevice,
        TwoWayOption.right => PlayerChoice.server,
        null => null,
      };
    };

/// Tells the player that the server's save of [game], which they chose, didn't
/// arrive, and asks whether to launch with this device's.
AskPlayerToLaunchAnyway askToLaunchWithThisDevice(GameModel game) =>
    (context, withdrawn) async {
      final option = await _ask(
        context,
        withdrawn,
        (asked) =>
            SaveNotDownloadedDialog(gameName: _nameOf(game), asked: asked),
      );
      return option == TwoWayOption.left;
    };

String _nameOf(GameModel game) =>
    game.name.isNotEmpty ? game.name : game.romname;

/// Shows the dialog [build] makes, over everything, until it is answered or
/// [withdrawn] completes. Null: neither option.
Future<TwoWayOption?> _ask(
  BuildContext context,
  Future<void> withdrawn,
  Widget Function(AskedTwoWay asked) build,
) {
  final navigator = Navigator.of(context, rootNavigator: true);
  late final DialogRoute<void> route;
  final asked = AskedTwoWay(
    close: () {
      if (route.isActive) navigator.removeRoute(route);
    },
  );
  route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (_) => build(asked),
  );
  unawaited(withdrawn.then((_) => asked.answer(null)));
  // Popped by someone else.
  unawaited(navigator.push(route).then((_) => asked.answer(null)));
  return asked.answered;
}

/// A question on screen: its one answer, and its navigation layer.
///
/// Whatever ends it, the layer is released first, then the dialog closed, with
/// no exit animation, then the answer given. A layer that outlived the answer
/// would hand the controller back in the middle of whatever comes next.
class AskedTwoWay {
  AskedTwoWay({required this._close});

  final VoidCallback _close;
  final _answered = Completer<TwoWayOption?>();
  String? _layerId;

  /// Completes once, with null for neither option.
  Future<TwoWayOption?> get answered => _answered.future;

  /// Gives [navigation] the controller, through a layer named [id].
  void takeController(String id, GamepadNavigation navigation) {
    if (_answered.isCompleted || _layerId != null) return;
    _layerId = id;
    navigation.initialize();
    GamepadNavigationManager.pushLayer(
      id,
      onActivate: navigation.activate,
      onDeactivate: navigation.deactivate,
      // The launch dialog's is: any other would land beneath it.
      modal: true,
    );
  }

  /// Ends the question with [option]; only the first call counts.
  void answer(TwoWayOption? option) => _end(option, _close);

  /// The dialog is gone, however that came about.
  void gone() => _end(null, null);

  void _end(TwoWayOption? option, VoidCallback? close) {
    if (_answered.isCompleted) return;
    if (_layerId case final id?) GamepadNavigationManager.popLayer(id);
    // Before the route goes: that can end the question again.
    _answered.complete(option);
    close?.call();
  }
}

/// "Which save do you want to use?": this device's on the left, the server's on
/// the right. Shows [view], and says nothing of which side is newer.
class SaveQuestionDialog extends StatelessWidget {
  const SaveQuestionDialog({
    super.key,
    required this.view,
    required this.asked,
  });

  final SaveQuestionView view;

  /// Left: this device's save. Right: the server's. Null: don't launch.
  final AskedTwoWay asked;

  @override
  Widget build(BuildContext context) {
    String text(String key) => key.getString(context);
    final use12Hour =
        context.read<SqliteConfigProvider?>()?.config.use12HourClock ?? false;
    final now = DateTime.now();
    String? when(DateTime? time) => time == null
        ? null
        : formatSaveTime(time, now: now, use12Hour: use12Hour, text: text);
    final from = view.serverDevice;
    return TwoWayDialog(
      layerId: 'save_question_dialog',
      title: text(AppLocale.saveQuestionTitle),
      subtitle: view.gameName,
      message: text(AppLocale.saveQuestionBody),
      left: TwoWayCard(
        icon: Symbols.sports_esports_rounded,
        title: text(AppLocale.saveQuestionThisDevice),
        lines: [?when(view.deviceTime)],
      ),
      right: TwoWayCard(
        icon: Symbols.cloud_rounded,
        title: text(AppLocale.saveQuestionServer),
        lines: [
          ?when(view.serverTime),
          if (from != null)
            text(AppLocale.saveQuestionFromDevice)
                .replaceFirst('{device}', from),
        ],
      ),
      notes: [
        text(AppLocale.saveQuestionOtherKept),
        if (view.coversMore) text(AppLocale.saveQuestionCoversMore),
        if (view.sharedCard) text(AppLocale.keptCopySharedCard),
      ],
      confirmLabel: text(AppLocale.saveQuestionUse),
      cancelLabel: text(AppLocale.saveQuestionDontLaunch),
      asked: asked,
    );
  }
}

/// The server's save was chosen and didn't arrive: launch with this device's
/// (left), or don't (right, and null).
class SaveNotDownloadedDialog extends StatelessWidget {
  const SaveNotDownloadedDialog({
    super.key,
    required this.gameName,
    required this.asked,
  });

  final String gameName;
  final AskedTwoWay asked;

  @override
  Widget build(BuildContext context) => TwoWayDialog(
    layerId: 'save_not_downloaded_dialog',
    title: gameName,
    message: AppLocale.saveNotDownloaded.getString(context),
    left: TwoWayCard(
      icon: Symbols.sports_esports_rounded,
      title: AppLocale.saveNotDownloadedLaunch.getString(context),
    ),
    right: TwoWayCard(
      icon: Symbols.close_rounded,
      title: AppLocale.saveQuestionDontLaunch.getString(context),
    ),
    confirmLabel: AppLocale.confirm.getString(context),
    asked: asked,
  );
}

/// One of a [TwoWayDialog]'s two options.
enum TwoWayOption { left, right }

/// What an option's card shows.
class TwoWayCard {
  const TwoWayCard({
    required this.icon,
    required this.title,
    this.lines = const [],
  });

  final IconData icon;
  final String title;
  final List<String> lines;
}

/// Two options side by side, neither picked at first: a press held from the
/// screen before, or one made without looking, chooses nothing.
///
/// Left and right pick, A confirms, B answers null, up and down scroll a text
/// that doesn't fit. By touch, a tap picks, and a tap on the picked card or the
/// confirm button confirms.
class TwoWayDialog extends StatefulWidget {
  const TwoWayDialog({
    super.key,
    required this.layerId,
    required this.title,
    this.subtitle,
    required this.message,
    required this.left,
    required this.right,
    this.notes = const [],
    required this.confirmLabel,
    this.cancelLabel,
    required this.asked,
  });

  final String layerId;
  final String title;
  final String? subtitle;
  final String message;
  final TwoWayCard left;
  final TwoWayCard right;

  /// Shown beneath the cards.
  final List<String> notes;
  final String confirmLabel;

  /// The label of B's button; null when an option says it already.
  final String? cancelLabel;
  final AskedTwoWay asked;

  @override
  State<TwoWayDialog> createState() => _TwoWayDialogState();
}

class _TwoWayDialogState extends State<TwoWayDialog> {
  late final GamepadNavigation _gamepadNav;
  final _scroll = ScrollController();
  TwoWayOption? _picked;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateLeft: () => _pick(TwoWayOption.left),
      onNavigateRight: () => _pick(TwoWayOption.right),
      onNavigateUp: () => _scrollBy(-1),
      onNavigateDown: () => _scrollBy(1),
      onSelectItem: _confirm,
      onBack: _cancel,
      // Escape, Start and a remote's menu button.
      onSettings: _cancel,
      // Unbound, Select would open the notifications.
      onSelectButton: () {},
      allowRepeat: false,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.asked.takeController(widget.layerId, _gamepadNav);
    });
  }

  @override
  void dispose() {
    widget.asked.gone();
    _gamepadNav.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _cancel() => widget.asked.answer(null);

  void _confirm() {
    if (_picked case final picked?) widget.asked.answer(picked);
  }

  /// Whether that changed anything, for the sound of a move.
  bool _pick(TwoWayOption option) {
    if (_picked == option) return false;
    setState(() => _picked = option);
    return true;
  }

  void _tap(TwoWayOption option) =>
      _picked == option ? _confirm() : _pick(option);

  bool _scrollBy(int direction) {
    if (!_scroll.hasClients) return false;
    final position = _scroll.position;
    final target =
        (position.pixels + direction * position.viewportDimension / 2).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
    if (target == position.pixels) return false;
    unawaited(
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
      ),
    );
    return true;
  }

  /// The keys [GamepadNavigation] leaves alone: Space, and those of a device
  /// Android doesn't take for a gamepad (a remote's centre button is select).
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space) {
      _confirm();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.gameButtonB ||
        key == LogicalKeyboardKey.goBack) {
      _cancel();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final radii = theme.extension<CornerRadii>() ?? CornerRadii.m();
    final muted = scheme.onSurface.withValues(alpha: 0.7);
    final subtitle = widget.subtitle;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _cancel();
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: _onKey,
        child: Dialog(
          backgroundColor: theme.cardColor,
          insetPadding: EdgeInsets.all(8.r),
          shape: RoundedRectangleBorder(
            borderRadius: radii.radiusExternal,
            side: BorderSide(color: scheme.primary.withValues(alpha: 0.3)),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 520.r),
            child: Padding(
              padding: EdgeInsets.all(12.r),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    widget.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.r,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  if (subtitle != null) ...[
                    SizedBox(height: 2.r),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.r,
                        fontWeight: FontWeight.w600,
                        color: scheme.primary,
                      ),
                    ),
                  ],
                  SizedBox(height: 6.r),
                  // Scrolls where the screen is too short, so the buttons
                  // below always stay in view.
                  Flexible(
                    child: SingleChildScrollView(
                      controller: _scroll,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            widget.message,
                            style: TextStyle(
                              fontSize: 10.r,
                              color: scheme.onSurface,
                            ),
                          ),
                          SizedBox(height: 8.r),
                          IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(
                                  child: _card(
                                    theme,
                                    radii,
                                    TwoWayOption.left,
                                    widget.left,
                                  ),
                                ),
                                SizedBox(width: 8.r),
                                Expanded(
                                  child: _card(
                                    theme,
                                    radii,
                                    TwoWayOption.right,
                                    widget.right,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          for (final note in widget.notes) ...[
                            SizedBox(height: 4.r),
                            Text(
                              note,
                              style: TextStyle(fontSize: 9.r, color: muted),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  SizedBox(height: 10.r),
                  _buttons(theme),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _card(
    ThemeData theme,
    CornerRadii radii,
    TwoWayOption option,
    TwoWayCard card,
  ) {
    final scheme = theme.colorScheme;
    final picked = _picked == option;
    final radius = radii.radiusInternal;
    return Semantics(
      button: true,
      selected: picked,
      child: Material(
        color: picked
            ? scheme.primary.withValues(alpha: 0.18)
            : scheme.surface.withValues(alpha: 0.6),
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          // One width for both, so nothing moves when a card is picked.
          side: BorderSide(
            width: 2.r,
            color: picked
                ? scheme.primary
                : scheme.outline.withValues(alpha: 0.35),
          ),
        ),
        child: InkWell(
          key: ValueKey(option),
          onTap: () => _tap(option),
          // The dialog keeps the focus: a focused card would take a held Enter.
          canRequestFocus: false,
          customBorder: RoundedRectangleBorder(borderRadius: radius),
          child: Padding(
            padding: EdgeInsets.all(10.r),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  picked ? Symbols.check_circle_rounded : card.icon,
                  size: 16.r,
                  color: picked ? scheme.primary : scheme.onSurface,
                ),
                SizedBox(width: 8.r),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        card.title,
                        style: TextStyle(
                          fontSize: 12.r,
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      for (final line in card.lines) ...[
                        SizedBox(height: 3.r),
                        Text(
                          line,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.r,
                            color: scheme.onSurface.withValues(alpha: 0.85),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buttons(ThemeData theme) {
    final scheme = theme.colorScheme;
    final cancelLabel = widget.cancelLabel;
    final ready = _picked != null;
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 8.r,
      runSpacing: 6.r,
      children: [
        if (cancelLabel != null)
          GamepadControl(
            iconPath: 'assets/images/gamepad/Xbox_B_button.png',
            label: cancelLabel,
            onTap: _cancel,
            textColor: scheme.onSurface,
          ),
        Opacity(
          opacity: ready ? 1 : 0.4,
          child: GamepadControl(
            iconPath: 'assets/images/gamepad/Xbox_A_button.png',
            label: widget.confirmLabel,
            onTap: ready ? _confirm : null,
            backgroundColor: scheme.primary,
            textColor: scheme.onPrimary,
          ),
        ),
      ],
    );
  }
}
