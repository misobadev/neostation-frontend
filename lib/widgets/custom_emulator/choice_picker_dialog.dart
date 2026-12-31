import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/services/gamepad/gamepad_navigation_manager.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/utils/gamepad_nav.dart';

import '../../themes/corner_radii.dart';

/// One row of a [ChoicePickerDialog].
class PickerChoice<T> {
  final T value;
  final String label;
  final String? subtitle;

  /// Builds the leading icon, only once its row is on screen.
  final WidgetBuilder? leading;

  const PickerChoice({
    required this.value,
    required this.label,
    this.subtitle,
    this.leading,
  });
}

/// Gamepad-navigable list that resolves to the picked value, or null when the
/// user backs out. LB/RB move a page at a time, for long lists of apps.
class ChoicePickerDialog<T> extends StatefulWidget {
  final String title;
  final List<PickerChoice<T>> choices;
  final int initialIndex;

  const ChoicePickerDialog({
    super.key,
    required this.title,
    required this.choices,
    this.initialIndex = 0,
  });

  static Future<PickerChoice<T>?> show<T>(
    BuildContext context, {
    required String title,
    required List<PickerChoice<T>> choices,
    int initialIndex = 0,
  }) => showDialog<PickerChoice<T>>(
    context: context,
    builder: (_) => ChoicePickerDialog<T>(
      title: title,
      choices: choices,
      initialIndex: initialIndex,
    ),
  );

  @override
  State<ChoicePickerDialog<T>> createState() => _ChoicePickerDialogState<T>();
}

class _ChoicePickerDialogState<T> extends State<ChoicePickerDialog<T>> {
  static const int _pageSize = 6;
  static int _navLayerSeq = 0;
  late final String _navLayerId = 'choice_picker_dialog#${++_navLayerSeq}';

  late final GamepadNavigation _gamepadNav;
  late int _index = widget.choices.isEmpty
      ? 0
      : widget.initialIndex.clamp(0, widget.choices.length - 1);
  late final ScrollController _scroll;

  double get _rowHeight => 38.r;

  @override
  void initState() {
    super.initState();
    _scroll = ScrollController(initialScrollOffset: _index * _rowHeight);
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onPreviousTab: () => _move(-_pageSize),
      onNextTab: () => _move(_pageSize),
      onSelectItem: () => _pick(_index),
      onBack: _close,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _gamepadNav.initialize();
      GamepadNavigationManager.pushLayer(
        _navLayerId,
        onActivate: () => _gamepadNav.activate(),
        onDeactivate: () => _gamepadNav.deactivate(),
      );
    });
  }

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(_navLayerId);
    _gamepadNav.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _move(int delta) {
    final last = widget.choices.length - 1;
    if (last < 0) return;
    // Single steps wrap around; a page jump stops at the ends.
    final next = delta.abs() == 1
        ? (_index + delta) % (last + 1)
        : (_index + delta).clamp(0, last);
    if (next == _index) return;
    setState(() => _index = next);
    if (!_scroll.hasClients) return;
    final viewport = _scroll.position.viewportDimension;
    _scroll.animateTo(
      (next * _rowHeight - (viewport - _rowHeight) / 2).clamp(
        0.0,
        _scroll.position.maxScrollExtent,
      ),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
  }

  void _pick(int index) {
    if (!mounted || index >= widget.choices.length) return;
    Navigator.of(context).pop(widget.choices[index]);
  }

  void _close() {
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      backgroundColor: theme.cardColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12.r),
        side: BorderSide(
          color: theme.colorScheme.primary.withValues(alpha: 0.3),
        ),
      ),
      title: Text(
        widget.title,
        style: theme.textTheme.titleMedium?.copyWith(
          fontSize: 14.r,
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
      contentPadding: EdgeInsets.all(12.r),
      content: SizedBox(
        width: 360.r,
        height: 240.r,
        child: widget.choices.isEmpty
            ? Center(
                child: Text(
                  AppLocale.customEmulatorNoApps.getString(context),
                  style: TextStyle(fontSize: 12.r),
                ),
              )
            : ListView.builder(
                controller: _scroll,
                itemExtent: _rowHeight,
                itemCount: widget.choices.length,
                itemBuilder: _buildRow,
              ),
      ),
    );
  }

  Widget _buildRow(BuildContext context, int index) {
    final theme = Theme.of(context);
    final choice = widget.choices[index];
    final isSelected = index == _index;
    final color = isSelected
        ? theme.colorScheme.surface
        : theme.colorScheme.onSurface;
    final radius =
        theme.extension<CornerRadii>()?.radiusInternal ??
        BorderRadius.circular(9.r);

    return Material(
      color: isSelected ? theme.colorScheme.onSurface : Colors.transparent,
      borderRadius: radius,
      child: InkWell(
        canRequestFocus: false,
        borderRadius: radius,
        onTap: () {
          SfxService().playEnterSound();
          _pick(index);
        },
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 8.r),
          child: Row(
            children: [
              if (choice.leading != null) ...[
                SizedBox.square(
                  dimension: 24.r,
                  child: Builder(builder: choice.leading!),
                ),
                SizedBox(width: 10.r),
              ],
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      choice.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.r,
                        fontWeight: FontWeight.w600,
                        color: color,
                      ),
                    ),
                    if (choice.subtitle != null)
                      Text(
                        choice.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9.r,
                          color: color.withValues(alpha: 0.7),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
