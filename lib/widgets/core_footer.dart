import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:neostation/utils/color.dart';
import 'package:neostation/app_version.dart';

import '../themes/corner_radii.dart';

/// Height of every [CoreFooter] strip, in logical (pre-`.r`) units.
///
/// Exposed so screens that float the footer over their content can pad the
/// scrollable by exactly the strip it sits on.
const double kCoreFooterHeight = 42;

/// Base footer class that eliminates duplicated code between games_footer and systems_footer.
abstract class CoreFooter extends StatefulWidget {
  const CoreFooter({super.key});

  /// Subclasses must implement this to define their controls (buttons).
  List<Widget> buildControls(BuildContext context);

  /// Optional left-side content (e.g. app name, system name).
  Widget? buildLeftContent(BuildContext context) => null;

  /// Whether controls should be centered (true) or right-aligned (false).
  bool get centerControls => true;

  /// Whether to show the app version (useful for hiding it in dense footers).
  bool get showVersion => centerControls;

  @override
  State<CoreFooter> createState() => _CoreFooterState();
}

class _CoreFooterState extends State<CoreFooter> {
  /// From pubspec.yaml ([appVersion]): macOS keeps only numbers in its own
  /// version string, so a release candidate would show as `1.0.0.1`.
  final String _appVersion = 'v$appVersion';

  @override
  void initState() {
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      height: kCoreFooterHeight.r,
      decoration: BoxDecoration(
        color: widget.centerControls
            ? Theme.of(context).scaffoldBackgroundColor.withValues(alpha: 0.5)
            : Colors.transparent,
      ),
      padding: EdgeInsets.symmetric(horizontal: 12.r),
      child: widget.centerControls
          ? _buildCenteredLayout()
          : _buildSplitLayout(),
    );
  }

  Widget _buildCenteredLayout() {
    return Stack(
      children: [
        // Centered controls
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: widget.buildControls(context),
          ),
        ),
        // Version label on the right
        if (widget.showVersion && _appVersion.isNotEmpty)
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            child: Center(
              child: Text(
                _appVersion,
                style: TextStyle(
                  fontSize: 12.r,
                  color: Theme.of(context).colorScheme.onSurface,
                  letterSpacing: 0.3.r,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildSplitLayout() {
    return Row(
      children: [
        // Left content
        Expanded(child: widget.buildLeftContent(context) ?? const SizedBox()),
        // Controls on the right
        Row(
          mainAxisSize: MainAxisSize.min,
          children: widget.buildControls(context),
        ),
      ],
    );
  }
}

/// Shared gamepad controls widget used by both footers.
class GamepadControl extends StatelessWidget {
  final dynamic iconPath; // Can be a String (asset path) or IconData
  final String label;
  final IconData? icon;
  final VoidCallback? onTap;
  final Color? backgroundColor;
  final Color? textColor;
  final Gradient? gradient;

  /// Shows a spinner in place of the glyph and disables the tap while work is
  /// in flight (e.g. a download or a folder picker).
  final bool busy;

  /// An icon after the button glyph, before any [label] text. An empty
  /// [label] shows no text.
  final IconData? trailingIcon;

  /// The control's full name, for a [label] that is empty or shortened to
  /// fit: shown as a tooltip, and read by screen readers in place of the
  /// visible text.
  final String? semanticLabel;

  /// A widget drawn in place of [icon] or [iconPath], in an 18 box. With an
  /// empty [label] and no [trailingIcon] the control becomes a square of the
  /// same height as a labelled one, glyph only.
  final Widget? glyph;

  /// Enlarges the [glyph] or [iconPath] box, for a row that scales its icons.
  final double glyphScale;

  const GamepadControl({
    super.key,
    this.iconPath,
    required this.label,
    this.icon,
    this.onTap,
    this.backgroundColor,
    this.textColor,
    this.gradient,
    this.busy = false,
    this.trailingIcon,
    this.semanticLabel,
    this.glyph,
    this.glyphScale = 1,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    // Default to a subtle semi-transparent style when no background color is provided.
    final Color buttonBg =
        backgroundColor ?? theme.colorScheme.onSurface.withValues(alpha: 0.1);
    final Color contentColor = textColor ?? theme.colorScheme.onPrimary;
    final bool glyphOnly =
        glyph != null && label.isEmpty && trailingIcon == null;

    final control = Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: busy ? null : onTap,
        canRequestFocus: false,
        splashColor: contentColor.withValues(alpha: 0.2),
        highlightColor: Colors.transparent,
        borderRadius:
            Theme.of(context).extension<CornerRadii>()?.radiusInternal ??
            BorderRadius.circular(6.r),

        child: Container(
          padding: glyphOnly
              ? EdgeInsets.all(4.r)
              : EdgeInsets.symmetric(horizontal: 6.r, vertical: 4.r),
          decoration: BoxDecoration(
            color: gradient == null ? buttonBg : null,
            gradient: gradient,
            borderRadius:
                Theme.of(context).extension<CornerRadii>()?.radiusInternal ??
                BorderRadius.circular(6.r),
            border: Border.all(color: lightenColor(buttonBg, 0.05), width: 1.r),
            boxShadow: [
              BoxShadow(
                color: theme.colorScheme.shadow.withValues(alpha: 0.1),
                blurRadius: 4.r,
                offset: Offset(2.0.r, 2.0.r),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy)
                SizedBox(
                  width: 14.r,
                  height: 14.r,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.r,
                    valueColor: AlwaysStoppedAnimation<Color>(contentColor),
                  ),
                )
              else if (glyph != null)
                SizedBox(
                  width: 18.r * glyphScale,
                  height: 18.r * glyphScale,
                  child: glyph,
                )
              // Material Design icon
              else if (icon != null)
                Icon(icon, size: 12.r, color: contentColor)
              // Asset image
              else if (iconPath is String)
                SizedBox(
                  width: 18.r * glyphScale,
                  height: 18.r * glyphScale,
                  child: Image.asset(
                    iconPath,
                    color: contentColor,
                    colorBlendMode: BlendMode.srcIn,
                  ),
                ),
              if (trailingIcon != null) ...[
                SizedBox(width: 2.r),
                Icon(trailingIcon, size: 14.r, color: contentColor),
              ],
              if (label.isNotEmpty) ...[
                SizedBox(width: 4.r),
                Text(
                  label,
                  style: TextStyle(
                    fontSize:
                        12.r, // Slightly reduced so buttons fit comfortably
                    color: contentColor,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2.r,
                  ),
                ),
              ],
              if (!glyphOnly) SizedBox(width: 4.r),
            ],
          ),
        ),
      ),
    );
    final name = semanticLabel;
    if (name == null || name.isEmpty) return control;
    return Tooltip(
      message: name,
      // Named once, by the Semantics below.
      excludeFromSemantics: true,
      child: Semantics(
        label: name,
        button: true,
        // The InkWell's own action is excluded with its semantics.
        onTap: busy ? null : onTap,
        excludeSemantics: true,
        child: control,
      ),
    );
  }
}
