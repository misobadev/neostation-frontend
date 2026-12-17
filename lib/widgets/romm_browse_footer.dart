import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../l10n/app_locale.dart';
import 'core_footer.dart';
import 'footer_label_pill.dart';

/// Footer for the RomM browser's platform and ROM views.
///
/// The app's footer shape — focused item in a pill on the left, gamepad
/// controls on the right — kept here after the systems screen dropped its own
/// footer to give the cards that vertical space. RomM's grid cards are artwork
/// only, so this is the one place the focused item is named.
///
/// Start opens the Options menu (game info, view mode, sync all), as it does
/// across the app; B steps back and A confirms. Y and X no longer act here.
class RommBrowseFooter extends CoreFooter {
  /// Name shown in the pill: the focused platform or collection, or the
  /// focused ROM while ROMs are being browsed.
  final String label;

  /// Optional chip beside the name: a game count, or the focused ROM's system
  /// where a list mixes systems.
  final String? countText;

  /// Label for the A button — "Enter" in the platform view, "Download" in the
  /// ROM view.
  final String confirmLabel;
  final VoidCallback onConfirm;
  final VoidCallback onBack;

  /// Start — opens the Options menu. Null where it has nothing to offer.
  final VoidCallback? onOptions;

  const RommBrowseFooter({
    super.key,
    required this.label,
    required this.confirmLabel,
    required this.onConfirm,
    required this.onBack,
    this.countText,
    this.onOptions,
  });

  @override
  bool get centerControls => false;

  @override
  bool get showVersion => false;

  @override
  Widget? buildLeftContent(BuildContext context) =>
      FooterLabelPill(label: label, countText: countText);

  @override
  List<Widget> buildControls(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final quiet = scheme.surfaceContainerHighest.withValues(alpha: 0.3);

    // A sits far right in every footer in the app, so the confirm action is
    // always in the same place; the lesser actions queue up to its left.
    return [
      if (onOptions != null) ...[
        GamepadControl(
          label: AppLocale.hintOptions.getString(context),
          iconPath: 'assets/images/gamepad/Xbox_Menu_button.png',
          onTap: onOptions,
          textColor: scheme.onSurface,
          backgroundColor: quiet,
        ),
        SizedBox(width: 8.r),
      ],
      GamepadControl(
        label: AppLocale.hintBack.getString(context),
        iconPath: 'assets/images/gamepad/Xbox_B_button.png',
        onTap: onBack,
        textColor: scheme.onSurface,
        backgroundColor: quiet,
      ),
      SizedBox(width: 8.r),
      GamepadControl(
        label: confirmLabel,
        iconPath: 'assets/images/gamepad/Xbox_A_button.png',
        onTap: onConfirm,
        textColor: scheme.onTertiary,
        backgroundColor: scheme.tertiary,
      ),
    ];
  }
}
