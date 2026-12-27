import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

/// The platforms whose path rules [savePathKey] knows.
enum SavePathPlatform {
  android,
  linux,
  macos,
  windows;

  /// Taken for [current] while set, so a test can key paths as another
  /// platform does (an Android device's database upgraded on a Linux test
  /// host). Tests reset it to null when done.
  @visibleForTesting
  static SavePathPlatform? debugCurrentOverride;

  /// The platform this app is running on. Any other host (iOS, Fuchsia) is
  /// keyed as Linux: POSIX paths, letter case kept.
  static SavePathPlatform get current {
    final override = debugCurrentOverride;
    if (override != null) return override;
    if (Platform.isAndroid) return android;
    if (Platform.isWindows) return windows;
    if (Platform.isMacOS) return macos;
    return linux;
  }
}

/// The spellings of Android's primary shared storage that name the same
/// folder as [_androidPrimary] for the device's owner (user 0). On a handheld
/// the owner is the only user, so that is the storage NeoStation sees:
///
/// - `/sdcard`: AOSP links it to `/storage/self/primary`
///   (`system/core/rootdir/Android.mk`, `ln -sf /storage/self/primary
///   $(TARGET_ROOT_OUT)/sdcard`). `androidVolumeRoot` in
///   `lib/utils/user_data_startup_check.dart` already reads it this way.
/// - `/mnt/sdcard`: AOSP's `init.rc` links it to `/storage/self/primary` "to
///   keep legacy apps working in multi-user world".
/// - `/storage/self/primary`: the current user's primary storage, which is
///   `/storage/emulated/<user>`; user 0 on a handheld.
/// - `/mnt/user/0/emulated/0`: AOSP's `init.rc` bind-mounts `/mnt/user/0`
///   onto `/storage` (`mount none /mnt/user/0 /storage bind rec`), so this is
///   the same folder under its mount source.
///
/// SD cards and USB drives (`/storage/XXXX-XXXX`) have one spelling: no alias
/// maps onto them, though their letter case is folded like the rest of
/// `/storage/`.
const List<String> _androidPrimaryAliases = [
  '/sdcard',
  '/mnt/sdcard',
  '/storage/self/primary',
  '/mnt/user/0/emulated/0',
];

/// How Android's primary shared storage is spelled in a key: the path an
/// AYN Thor records, and what Android's own APIs return.
const String _androidPrimary = '/storage/emulated/0';

/// The prefix of a Windows extended-length path, which Windows takes
/// literally.
const String _windowsExtendedLength = r'\\?\';

/// A URI scheme followed by `//`, as in `content://` or `file://`. Two
/// letters at least, so a Windows drive written `C://Saves` is not taken
/// for one.
final RegExp _uriScheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]+://');

/// The key a sync record finds the save file at [path] by: one key for every
/// spelling of the same file on [platform] (the running one by default).
///
/// Pure: it never touches the file system, so it neither resolves symbolic
/// links nor makes a relative path absolute. Callers pass absolute paths: a
/// relative one, or a Windows drive-relative one (`C:Saves`), is keyed as
/// given, so it only matches the same spelling. The rules, applied in order:
///
/// - **Separators, `.` and `..`:** repeated and trailing separators are
///   dropped and `.`/`..` resolved, as `package:path` does. On Windows a
///   forward slash is a separator like a backslash, and the key spells every
///   separator as a backslash, the form Windows itself and `p.normalize`
///   there produce (a network share written `//nas/share` keys as
///   `\\nas\share`). Elsewhere a backslash is part of a file name. A Windows
///   extended-length path (`\\?\C:\…`) is the exception: Windows resolves
///   neither `.` nor `..` in one, nor turns its slashes, so its key is the
///   path with only its letter case folded, as below. It is a different key
///   from the same file written without the prefix.
/// - **Android aliases:** `/sdcard`, `/mnt/sdcard`, `/storage/self/primary`
///   and `/mnt/user/0/emulated/0` become `/storage/emulated/0`; see
///   [_androidPrimaryAliases] for why each is the same folder. They are
///   matched whatever their letter case, so a key maps to itself.
/// - **Letter case:** folded to lower case on Windows and macOS, whose file
///   systems ignore it by default, and on Android under `/storage/`, once
///   the aliases are matched. Checked on an AYN Thor (Android 13,
///   2026-12-04): the FUSE-backed primary storage, `Android/data` included
///   (`/storage/emulated/0/ANDROID/DATA`,
///   `…/android/data/COM.RETROARCH.AARCH64` and `…/FILES` all resolve), and
///   an exFAT SD card find a folder whatever its letter case. Kept on
///   Linux, and on Android outside `/storage/` (`/data` is ext4 or f2fs,
///   where it tells files apart). Folding under `/storage/` assumes every
///   volume there ignores case, as Android's own vfat and exFAT mounts do; a
///   device that mounts a case-sensitive volume there (some builds offer
///   ext4 or NTFS for SD cards and USB drives) could give two files one key.
///   Only `A` to `Z` are folded. Each file system has its own rule for other
///   letters, and none is Dart's `toLowerCase`, which gives the Kelvin sign
///   and `K`, `ẞ` and `ß`, or `İ` and `i̇` one key though the file systems
///   keep them apart. Left as they are, such letters can at worst give one
///   file two keys.
///
/// Not covered: a URI (a SAF `content://` one, or `file://`) is returned
/// unchanged, since sync records hold plain paths and rewriting a URI could
/// only give a wrong key; an empty path is returned as it is. Unicode
/// normalisation (macOS NFD against NFC) is not applied.
///
/// Applying it to a key gives the same key back.
///
/// With [foldCase] false the letter case is kept everywhere, and every other
/// rule still applies (an Android alias is still matched whatever its letter
/// case, and spelt as [_androidPrimary]). Two paths with the same such key
/// differ only in how they are spelt, never in a letter, so they are surely
/// one file: what the sync record's copy (NEO-319) merges on, where a key
/// alone could join two files of a case-sensitive volume. A Windows drive
/// letter is the exception: it is lowered even then, as Windows never tells
/// `C:` from `c:`.
///
/// The sync record stores keys (`app_sync_items.path_key`): a change to
/// these rules needs a migration that recomputes them, or a stored key no
/// longer finds its file.
String savePathKey(
  String path, {
  SavePathPlatform? platform,
  bool foldCase = true,
}) {
  if (path.isEmpty || _uriScheme.hasMatch(path)) return path;
  String fold(String text) => foldCase ? _foldAscii(text) : text;
  switch (platform ?? SavePathPlatform.current) {
    case SavePathPlatform.windows:
      if (path.startsWith(_windowsExtendedLength)) {
        if (foldCase) return _foldAscii(path);
        final rest = path.substring(_windowsExtendedLength.length);
        return '$_windowsExtendedLength${_lowerDriveLetter(rest)}';
      }
      final normalised = p.windows.normalize(path.replaceAll('/', r'\'));
      return foldCase ? _foldAscii(normalised) : _lowerDriveLetter(normalised);
    case SavePathPlatform.macos:
      return fold(p.posix.normalize(path));
    case SavePathPlatform.linux:
      return p.posix.normalize(path);
    case SavePathPlatform.android:
      final mapped = _androidPrimaryPath(p.posix.normalize(path));
      return mapped.startsWith('/storage/') ? fold(mapped) : mapped;
  }
}

/// What the key of every path under [folder] starts with, and no other
/// path's does: the folder's key and one separator (`/` and `C:\` end in
/// theirs already). So `saves2` is not under `saves`, and only the folder
/// itself, when it is a root, has the prefix for its key. Null for an empty
/// path, which has nothing under it.
String? savePathKeyPrefix(String folder, {SavePathPlatform? platform}) {
  if (folder.isEmpty) return null;
  final on = platform ?? SavePathPlatform.current;
  final key = savePathKey(folder, platform: on);
  final separator = on == SavePathPlatform.windows ? r'\' : '/';
  return key.endsWith(separator) ? key : '$key$separator';
}

/// The part of [path] inside [folder], its letter case kept, or null when it
/// isn't under it ([savePathKeyPrefix]): the two may spell the folder in
/// different ways.
String? savePathInside(
  String folder,
  String path, {
  SavePathPlatform? platform,
}) {
  final prefix = savePathKeyPrefix(folder, platform: platform);
  if (prefix == null ||
      !savePathKey(path, platform: platform).startsWith(prefix)) {
    return null;
  }
  // Folding letter case keeps the length, so the prefix's applies.
  return savePathKey(
    path,
    platform: platform,
    foldCase: false,
  ).substring(prefix.length);
}

final RegExp _asciiUpper = RegExp('[A-Z]+');

final RegExp _driveLetter = RegExp('^[A-Z]:');

/// [path] with a leading Windows drive letter lowered.
String _lowerDriveLetter(String path) => path.startsWith(_driveLetter)
    ? '${path[0].toLowerCase()}${path.substring(1)}'
    : path;

/// [text] with `A` to `Z` lowered and every other character left as it is.
String _foldAscii(String text) =>
    text.replaceAllMapped(_asciiUpper, (match) => match[0]!.toLowerCase());

/// [normalised] with a leading alias of Android's primary storage, in any
/// letter case, replaced by [_androidPrimary]. An alias only counts as whole
/// path segments, so `/sdcard2` is left alone.
String _androidPrimaryPath(String normalised) {
  // Folding A to Z keeps the length, so the alias's length still applies.
  final folded = _foldAscii(normalised);
  for (final alias in _androidPrimaryAliases) {
    if (folded == alias) return _androidPrimary;
    if (folded.startsWith('$alias/')) {
      return '$_androidPrimary${normalised.substring(alias.length)}';
    }
  }
  return normalised;
}
