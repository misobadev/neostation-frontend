import 'dart:convert';

/// An emulator the user added by hand to one system.
///
/// Rows live in `user_custom_emulators`, which the systems sync never writes
/// to: `app_emulators` mirrors the systems JSON and drops whatever the JSON
/// does not list, so a custom emulator is re-applied to it from here after
/// every sync.
class CustomEmulatorModel {
  /// Marks a custom emulator's unique id: `<system>.custom.<slug>-<suffix>`.
  static const String idMarker = '.custom.';

  /// Stable id, shared with `app_emulators.unique_identifier`.
  final String uniqueId;

  /// Folder name of the system it belongs to, which is also the systems JSON
  /// id (`3ds`).
  final String systemFolderName;

  /// Platform it was added on, spelled as in the systems JSON (`android`).
  final String osName;

  /// Name shown in the emulator lists.
  final String name;

  /// The platform block of a systems JSON entry: `launch_arguments` and its
  /// flags on Android, `executable` and `args` on desktop.
  final Map<String, dynamic> launchConfig;

  /// Unique id of the shipped emulator the launch was copied from, or null for
  /// the standard "open this file" launch.
  final String? basedOn;

  const CustomEmulatorModel({
    required this.uniqueId,
    required this.systemFolderName,
    required this.osName,
    required this.name,
    required this.launchConfig,
    this.basedOn,
  });

  /// Whether [uniqueId] names an emulator the user added.
  static bool isCustomId(String uniqueId) => uniqueId.contains(idMarker);

  /// Builds a unique id for an emulator called [name].
  ///
  /// The trailing number keeps two emulators with the same name apart, and
  /// keeps the id clear of the `%ra`-style patterns that recognise RetroArch.
  static String createId(String systemFolderName, String name, DateTime now) {
    final slug = name
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return '$systemFolderName$idMarker${slug.isEmpty ? 'emulator' : slug}'
        '-${now.millisecondsSinceEpoch}';
  }

  /// Desktop program path, or null on Android.
  String? get executable => launchConfig['executable']?.toString();

  /// The `package/activity` pair an Android launch is addressed to.
  ({String package, String activity})? get androidComponent {
    final match = RegExp(r'-n\s+"?([^\s/"]+)/([^\s"]+)')
        .firstMatch(launchConfig['launch_arguments']?.toString() ?? '');
    if (match == null) return null;
    final package = match.group(1)!;
    final activity = match.group(2)!;
    return (
      package: package,
      activity: activity.startsWith('.') ? '$package$activity' : activity,
    );
  }

  /// Cloud-save slug. Prefixed so an emulator the user happens to call
  /// "Dolphin" never shares a cloud folder with the shipped one.
  String get neosyncSlug => 'custom-${uniqueId.split('.').last}';

  /// This emulator as an entry of a systems JSON `emulators` list, so the
  /// launcher handles it exactly like a shipped one.
  Map<String, dynamic> toSystemsJsonEntry() => {
    'name': name,
    'unique_id': uniqueId,
    'is_retroachievements_compatible': false,
    'platforms': {osName: Map<String, dynamic>.of(launchConfig)},
  };

  factory CustomEmulatorModel.fromMap(Map<String, Object?> map) {
    final config = jsonDecode(map['launch_config'].toString());
    return CustomEmulatorModel(
      uniqueId: map['unique_id'].toString(),
      systemFolderName: map['system_folder_name'].toString(),
      osName: map['os_name'].toString(),
      name: map['name'].toString(),
      launchConfig: Map<String, dynamic>.from(config as Map),
      basedOn: map['based_on']?.toString(),
    );
  }

  Map<String, Object?> toMap() => {
    'unique_id': uniqueId,
    'system_folder_name': systemFolderName,
    'os_name': osName,
    'name': name,
    'launch_config': jsonEncode(launchConfig),
    'based_on': basedOn,
  };
}
