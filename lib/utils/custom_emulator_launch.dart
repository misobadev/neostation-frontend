import '../services/android_service.dart' show AppActivity;

/// A shipped emulator's launch on this platform, which a custom emulator can
/// copy. [config] is its platform block from the systems JSON.
typedef LaunchTemplate = ({
  String uniqueId,
  String name,
  Map<String, dynamic> config,
});

/// Builds the launch of a custom emulator from the app (or program) the user
/// picked and, optionally, the shipped emulator it should launch like.
///
/// Most new emulators are forks: they keep the original's activity class and
/// intent extras and change only the package name, so copying the original's
/// launch with the package swapped is usually all it takes.
abstract final class CustomEmulatorLaunch {
  /// Arguments of the standard Android launch, "open this file".
  static const String standardAndroidArguments =
      '-a android.intent.action.VIEW -d "{file.uri}" '
      '--activity-clear-task --activity-clear-top';

  /// Arguments of the standard desktop launch: the game's path.
  static const String standardDesktopArguments = '"{file.path}"';

  static final RegExp _component = RegExp(r'-n\s+"?([^\s/"]+)/([^\s"]+)"?\s*');

  /// Whether [target] (a package name or program path) is a RetroArch build.
  static bool isRetroArch(String target) =>
      target.toLowerCase().contains('retroarch');

  /// The templates that make sense for [target].
  ///
  /// RetroArch needs a core named in its arguments and nothing else does, so
  /// each kind only sees its own. On Android that also means the entries of the
  /// very variant picked, or every core would be listed once per variant.
  static List<LaunchTemplate> templatesFor(
    String target,
    List<LaunchTemplate> shipped, {
    required bool isAndroid,
  }) {
    bool fits(LaunchTemplate template) {
      if (isAndroid) {
        final package = _package(template);
        if (package == null) return false;
        return isRetroArch(target) ? package == target : !isRetroArch(package);
      }
      // A block without arguments starts the game file itself: nothing to copy.
      if (template.config['args'] == null) return false;
      final executable = template.config['executable']?.toString() ?? '';
      return isRetroArch(executable) == isRetroArch(target);
    }

    return shipped.where(fits).toList();
  }

  /// The template [activities] gives away: a fork still exposes the activity
  /// class the original is launched through. Null when none matches.
  static LaunchTemplate? suggestTemplate(
    List<LaunchTemplate> templates,
    List<AppActivity> activities,
  ) {
    final names = {for (final activity in activities) activity.name};
    for (final template in templates) {
      final component = _componentOf(template);
      if (component == null) continue;
      if (names.contains(_qualified(component.package, component.activity))) {
        return template;
      }
    }
    return null;
  }

  /// The editable arguments [template] starts the user off with (the standard
  /// launch when null), readdressed to [package] on Android.
  static String argumentsFor(
    LaunchTemplate? template, {
    required bool isAndroid,
    String? package,
  }) {
    if (template == null) {
      return isAndroid ? standardAndroidArguments : standardDesktopArguments;
    }
    if (!isAndroid) return template.config['args']?.toString() ?? '';
    return _readdress(
      template.config['launch_arguments'].toString(),
      from: _package(template),
      to: package,
    ).replaceFirst(_component, '').replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Picks the screen of the app to send the game to: the template's own class,
  /// the same class moved to the app's package, one with the same short name,
  /// then whichever opens files, then the launcher screen.
  ///
  /// Null when the app exposes none, which means it cannot be launched.
  static String? resolveActivity(
    LaunchTemplate? template,
    List<AppActivity> activities,
    String package,
  ) {
    final names = [for (final activity in activities) activity.name];
    final component = template == null ? null : _componentOf(template);
    if (component != null) {
      final original = _qualified(component.package, component.activity);
      final moved = original.startsWith('${component.package}.')
          ? '$package${original.substring(component.package.length)}'
          : original;
      if (names.contains(original)) return original;
      if (names.contains(moved)) return moved;
      final shortName = original.split('.').last;
      for (final name in names) {
        if (name.split('.').last == shortName) return name;
      }
    }
    for (final activity in activities) {
      if (activity.opensFiles) return activity.name;
    }
    for (final activity in activities) {
      if (activity.isLauncher) return activity.name;
    }
    return names.firstOrNull;
  }

  /// The Android platform block to store.
  ///
  /// [arguments] may name its own `-n package/activity`, the way out for an app
  /// whose right screen was not found; [activity] is used otherwise.
  static Map<String, dynamic> androidConfig({
    required String package,
    required String? activity,
    required String arguments,
    LaunchTemplate? template,
  }) {
    final trimmed = arguments.trim();
    final directoryArguments = template?.config['directory_launch_arguments'];
    return {
      // Flags that say how the original wants its files (`keep_saf_uri`, …).
      ...?template?.config,
      'launch_arguments': _component.hasMatch(trimmed) || activity == null
          ? trimmed
          : '-n $package/$activity $trimmed'.trim(),
      if (directoryArguments is String)
        'directory_launch_arguments': activity == null
            ? directoryArguments
            : '-n $package/$activity '
                  '${argumentsFor((uniqueId: template!.uniqueId, name: template.name, config: {'launch_arguments': directoryArguments}), isAndroid: true, package: package)}',
    };
  }

  /// The desktop platform block to store.
  static Map<String, dynamic> desktopConfig({
    required String executable,
    required String arguments,
    LaunchTemplate? template,
  }) => {
    ...?template?.config,
    'executable': executable,
    'args': arguments.trim(),
    // These find the original's install, not this one.
  }..removeWhere((key, _) => key == 'flatpak' || key == 'emudeck_launcher');

  /// Whether Android [arguments] say which app to start.
  static bool namesComponent(String arguments) =>
      _component.hasMatch(arguments);

  /// Whether [arguments] hand the game over at all.
  static bool passesGame(String arguments) =>
      RegExp(r'\{(file|tags)\.[^}]+\}').hasMatch(arguments);

  /// The part of stored `launch_arguments` the form shows.
  static String editableArguments(String launchArguments) =>
      launchArguments.replaceFirst(_component, '').trim();

  static ({String package, String activity})? _componentOf(
    LaunchTemplate template,
  ) {
    final match = _component.firstMatch(
      template.config['launch_arguments']?.toString() ?? '',
    );
    if (match == null) return null;
    return (package: match.group(1)!, activity: match.group(2)!);
  }

  static String? _package(LaunchTemplate template) =>
      _componentOf(template)?.package;

  static String _qualified(String package, String activity) =>
      activity.startsWith('.') ? '$package$activity' : activity;

  /// Swaps the original's package for the new one where it stands on its own,
  /// as in a data path; a class name that merely starts with it stays.
  static String _readdress(String arguments, {String? from, String? to}) {
    if (from == null || to == null || from == to) return arguments;
    return arguments.replaceAllMapped(
      RegExp('(?<![\\w.])${RegExp.escape(from)}(?![\\w.])'),
      (_) => to,
    );
  }
}
