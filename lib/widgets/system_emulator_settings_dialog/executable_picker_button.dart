import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../themes/corner_radii.dart';

/// The button at the end of an emulator row: a folder that picks its executable
/// on desktop, or a pencil that edits a custom emulator.
///
/// A selected row is filled with `onSurface`, so the button switches to
/// `surface` there. Drawn in `onSurface` it vanished into the row, and users
/// could not tell the picker existed.
class ExecutablePickerButton extends StatelessWidget {
  const ExecutablePickerButton({
    super.key,
    required this.tooltip,
    required this.rowSelected,
    required this.pickerFocused,
    required this.margin,
    required this.onTap,
    this.icon = Symbols.folder_open_rounded,
  });

  final IconData icon;

  final String tooltip;

  /// Whether the emulator row holding this button is the selected one.
  final bool rowSelected;

  /// Whether the gamepad cursor is on this button within its row.
  final bool pickerFocused;

  final EdgeInsets margin;
  final VoidCallback onTap;

  /// The button's fill and icon colour for the given row and focus state.
  static ({Color background, Color icon}) colorsFor(
    ColorScheme scheme, {
    required bool rowSelected,
    required bool pickerFocused,
  }) {
    if (pickerFocused) {
      return (background: scheme.surface, icon: scheme.onSurface);
    }
    if (rowSelected) {
      return (
        background: scheme.surface.withValues(alpha: 0.15),
        icon: scheme.surface,
      );
    }
    return (
      background: scheme.onSurface.withValues(alpha: 0.1),
      icon: scheme.onSurface,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final radius =
        theme.extension<CornerRadii>()?.radiusInternal ??
        BorderRadius.circular(9.r);
    final colors = colorsFor(
      theme.colorScheme,
      rowSelected: rowSelected,
      pickerFocused: pickerFocused,
    );

    return Tooltip(
      message: tooltip,
      child: Container(
        margin: margin,
        decoration: BoxDecoration(
          color: colors.background,
          borderRadius: radius,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            canRequestFocus: false,
            focusColor: Colors.transparent,
            hoverColor: Colors.transparent,
            highlightColor: Colors.transparent,
            splashColor: Colors.transparent,
            borderRadius: radius,
            onTap: onTap,
            child: Padding(
              padding: EdgeInsets.all(6.r),
              child: Icon(icon, size: 14.r, color: colors.icon),
            ),
          ),
        ),
      ),
    );
  }
}
