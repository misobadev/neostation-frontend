import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Where this install's NeoSync device id is kept, next to the account's
/// token. Removed at logout: the device was registered under that account.
const String neoSyncDeviceIdKey = 'neosync_device_id';

/// The preferences key the signed-in NeoSync user's id is kept under, so the
/// sync engine can tell whose records are whose without the network. Not a
/// secret, so not in the keyring with the token and the device id. Removed
/// at logout.
const String neoSyncUserIdKey = 'neosync_user_id';

/// How this install describes itself when it registers with NeoSync, so the
/// cloud can say which device wrote a save ("last updated on Steam Deck").
class NeoSyncDeviceDescription {
  const NeoSyncDeviceDescription({
    required this.name,
    required this.platform,
    required this.appVersion,
  });

  /// A name a person recognises: the model on Android, the computer's name
  /// elsewhere. At most 100 characters.
  final String name;

  /// `android`, `windows`, `linux`, `macos` or `ios`; null on a platform
  /// NeoSync doesn't know, which then doesn't register.
  final String? platform;

  /// The app version, or empty when it can't be read.
  final String appVersion;

  static const _platforms = {'android', 'windows', 'linux', 'macos', 'ios'};

  /// Describes this install. Never throws: what can't be read falls back to
  /// the host name and an empty version.
  static Future<NeoSyncDeviceDescription> current() async {
    String? name;
    try {
      final plugin = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final a = await plugin.androidInfo;
        final maker = a.manufacturer.trim();
        final model = a.model.trim();
        name = model.toLowerCase().startsWith(maker.toLowerCase())
            ? model
            : '$maker $model';
      } else if (Platform.isWindows) {
        name = (await plugin.windowsInfo).computerName;
      } else if (Platform.isMacOS) {
        name = (await plugin.macOsInfo).computerName;
      } else if (Platform.isIOS) {
        name = (await plugin.iosInfo).name;
      }
    } catch (_) {
      // Falls back to the host name.
    }
    name = name?.trim();
    if (name == null || name.isEmpty) {
      try {
        name = Platform.localHostname.trim();
      } catch (_) {
        name = '';
      }
    }
    if (name.isEmpty) name = 'NeoStation';
    if (name.length > 100) name = name.substring(0, 100);

    var version = '';
    try {
      version = (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      // Left empty.
    }
    if (version.length > 30) version = version.substring(0, 30);

    final os = Platform.operatingSystem;
    return NeoSyncDeviceDescription(
      name: name,
      platform: _platforms.contains(os) ? os : null,
      appVersion: version,
    );
  }
}
