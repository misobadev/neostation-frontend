/// Persisted values for `ConfigModel.secondarySystemArtFit` — how system
/// background artwork scales to fit the secondary display's aspect ratio.
///
/// The labels shown in the UI live in `AppLocale`; these are the raw strings
/// written to `user_config.secondary_system_art_fit` and pushed across the
/// secondary-display state bridge.
class SecondarySystemArtFits {
  /// Fill the display while preserving aspect ratio, cropping overflow edges
  /// (the default, matching the original `BoxFit.cover` behavior).
  static const String cover = 'cover';

  /// Fit the entire artwork inside the display while preserving aspect ratio,
  /// adding bars if the aspect ratios differ so nothing is cut off.
  static const String contain = 'contain';

  /// Stretch the artwork to fill the entire display, ignoring aspect ratio.
  static const String fill = 'fill';

  /// Ordered cycle of supported scaling modes.
  static const List<String> values = [cover, contain, fill];

  /// Coerces an arbitrary persisted value into a valid mode, defaulting to
  /// [cover].
  static String normalize(Object? value) {
    final text = value?.toString();
    return values.contains(text) ? text! : cover;
  }
}
