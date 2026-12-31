import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/app_locale.dart';
import '../../services/gamepad/gamepad_navigation_manager.dart';
import '../../services/sfx_service.dart';
import '../../themes/corner_radii.dart';
import '../../utils/gamepad_nav.dart';
import '../../widgets/neo_glass.dart';
import '../../widgets/options_panel_scale.dart';

/// What the RomM browser's Options menu hands back.
enum RommMenuAction { gameInfo, viewMode, syncAll }

/// One row of the menu.
class RommMenuItem {
  const RommMenuItem({
    required this.action,
    required this.label,
    required this.icon,
    this.description,
  });

  final RommMenuAction action;
  final String label;
  final IconData icon;

  /// A second, quieter line: the current view mode, say.
  final String? description;
}

/// Opens the RomM browser's Options menu (Start) from the left edge, in the
/// shape the systems screen's Options menu has, and returns the chosen action.
/// Null when it was closed without one.
Future<RommMenuAction?> showRommOptionsMenu({
  required BuildContext context,
  required List<RommMenuItem> items,
}) {
  SfxService().playNavSound();
  return showGeneralDialog<RommMenuAction>(
    context: context,
    barrierDismissible: true,
    barrierLabel: AppLocale.hintOptions.getString(context),
    barrierColor: Colors.black.withValues(alpha: 0.35),
    transitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (context, animation, secondaryAnimation) =>
        OptionsPanelScale(child: RommOptionsMenu(items: items)),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(-1, 0),
            end: Offset.zero,
          ).animate(curved),
          child: child,
        ),
      );
    },
  );
}

/// A gamepad-navigable one-column menu anchored to the left edge. Up/Down
/// move, A picks, B or Start closes.
class RommOptionsMenu extends StatefulWidget {
  const RommOptionsMenu({super.key, required this.items});

  final List<RommMenuItem> items;

  @override
  State<RommOptionsMenu> createState() => _RommOptionsMenuState();
}

class _RommOptionsMenuState extends State<RommOptionsMenu> {
  static const _layerId = 'romm_options_menu';

  int _index = 0;

  /// A route pops once. A, B, Start and a tap can all land inside the closing
  /// animation; the first owns the pop.
  bool _closing = false;

  late final GamepadNavigation _gamepadNav;

  @override
  void initState() {
    super.initState();
    _gamepadNav = GamepadNavigation(
      onNavigateUp: () => _move(-1),
      onNavigateDown: () => _move(1),
      onSelectItem: () => _pick(_index),
      onBack: _close,
      onSettings: _close,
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

  @override
  void dispose() {
    GamepadNavigationManager.popLayer(_layerId);
    _gamepadNav.dispose();
    super.dispose();
  }

  void _move(int delta) {
    final count = widget.items.length;
    if (count == 0) return;
    final next = (_index + delta).clamp(0, count - 1);
    if (next == _index) return;
    SfxService().playNavSound();
    setState(() => _index = next);
  }

  void _pick(int index) {
    if (_closing || index < 0 || index >= widget.items.length) return;
    _closing = true;
    Navigator.of(context).pop(widget.items[index].action);
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cornerRadii = theme.extension<CornerRadii>() ?? CornerRadii.m();
    final screen = MediaQuery.sizeOf(context);
    final panelWidth = screen.width * 0.34;
    final divider = Divider(
      height: 1,
      thickness: 1,
      color: theme.colorScheme.outline.withValues(alpha: 0.25),
    );

    return SafeArea(
      child: Align(
        alignment: Alignment.centerLeft,
        child: Padding(
          padding: EdgeInsets.only(left: 16.r, top: 12.r, bottom: 12.r),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: panelWidth,
              maxHeight: screen.height * 0.82,
            ),
            child: SizedBox(
              width: panelWidth,
              child: Material(
                color: Colors.transparent,
                child: NeoGlassRim(
                  cornerRadius: cornerRadii.radiusExternalRadius,
                  child: Container(
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surface,
                      borderRadius: cornerRadii.radiusExternal,
                      border: Border.all(
                        color: theme.colorScheme.outline.withValues(alpha: 0.5),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: theme.colorScheme.shadow.withValues(
                            alpha: 0.5,
                          ),
                          blurRadius: 24.r,
                          offset: Offset(8.r, 0),
                        ),
                      ],
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildHeader(context),
                        divider,
                        Flexible(
                          fit: FlexFit.loose,
                          child: SingleChildScrollView(
                            padding: EdgeInsets.fromLTRB(
                              12.r,
                              10.r,
                              12.r,
                              12.r,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (var i = 0; i < widget.items.length; i++)
                                  _buildRow(context, widget.items[i], i),
                              ],
                            ),
                          ),
                        ),
                        divider,
                        _buildFooter(context),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(8.r, 2.r, 8.r, 2.r),
      child: Row(
        children: [
          SizedBox(width: 26.r),
          Expanded(
            child: Center(
              child: Text(
                AppLocale.hintOptions.getString(context),
                style: TextStyle(
                  fontSize: 13.r,
                  fontWeight: FontWeight.w800,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
          ),
          SizedBox(
            width: 26.r,
            child: InkWell(
              onTap: _close,
              borderRadius: BorderRadius.circular(6.r),
              child: Padding(
                padding: EdgeInsets.all(4.r),
                child: Icon(
                  Symbols.close_rounded,
                  size: 16.r,
                  semanticLabel: AppLocale.close.getString(context),
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRow(BuildContext context, RommMenuItem item, int index) {
    final theme = Theme.of(context);
    final cornerRadii = theme.extension<CornerRadii>() ?? CornerRadii.m();
    final radius = cornerRadii.radiusInternal;
    final focused = _index == index;
    final focusedForeground = theme.colorScheme.surface;
    final idle = theme.colorScheme.onSurface;

    return Padding(
      padding: EdgeInsets.symmetric(vertical: 5.r),
      child: NeoGlassRim(
        cornerRadius: cornerRadii.radiusInternalRadius,
        child: Material(
          color: focused
              ? theme.colorScheme.onSurface
              : theme.colorScheme.surfaceContainerHighest.withValues(
                  alpha: 0.16,
                ),
          borderRadius: radius,
          child: InkWell(
            onTap: () => _pick(index),
            onHover: (hovering) {
              if (hovering && _index != index) setState(() => _index = index);
            },
            focusColor: Colors.transparent,
            hoverColor: Colors.transparent,
            splashColor: Colors.transparent,
            highlightColor: Colors.transparent,
            borderRadius: radius,
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: 10.r,
                vertical: item.description == null ? 8.r : 7.r,
              ),
              decoration: BoxDecoration(
                borderRadius: radius,
                border: Border.all(
                  color: idle.withValues(alpha: 0.12),
                  width: 1,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    item.icon,
                    size: 17.r,
                    color: focused
                        ? focusedForeground
                        : idle.withValues(alpha: 0.6),
                  ),
                  SizedBox(width: 9.r),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          item.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.r,
                            fontWeight: FontWeight.w500,
                            color: focused ? focusedForeground : idle,
                          ),
                        ),
                        if (item.description != null) ...[
                          SizedBox(height: 1.r),
                          Text(
                            item.description!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            softWrap: false,
                            style: TextStyle(
                              fontSize: 9.r,
                              height: 1.25,
                              color: focused
                                  ? focusedForeground.withValues(alpha: 0.6)
                                  : idle.withValues(alpha: 0.5),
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
      ),
    );
  }

  Widget _buildFooter(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 8.r),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _hint(
            context,
            'assets/images/gamepad/Xbox_A_button.png',
            AppLocale.hintSelect.getString(context),
          ),
          SizedBox(width: 18.r),
          _hint(
            context,
            'assets/images/gamepad/Xbox_D-pad_ALL.png',
            AppLocale.hintNavigate.getString(context),
          ),
          SizedBox(width: 18.r),
          _hint(
            context,
            'assets/images/gamepad/Xbox_B_button.png',
            AppLocale.close.getString(context),
          ),
        ],
      ),
    );
  }

  Widget _hint(BuildContext context, String asset, String label) {
    final color = Theme.of(context).colorScheme.onSurface
        .withValues(alpha: 0.6);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ColorFiltered(
          colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
          child: Image.asset(asset, width: 15.r, height: 15.r),
        ),
        SizedBox(width: 5.r),
        Text(
          label,
          style: TextStyle(
            fontSize: 9.r,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ],
    );
  }
}
