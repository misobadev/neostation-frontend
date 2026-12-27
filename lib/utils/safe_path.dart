import 'package:path/path.dart' as p;

/// Containment checks for file names that come from outside the app.
///
/// Servers (NeoSync, RomM, NeoAssets, ScreenScraper) and archives supply the
/// names of the files we write, and `path.join` trusts them completely: an
/// absolute name replaces the root outright and `..` walks out of it. These
/// helpers refuse any name that would land outside the intended directory,
/// and any name the file system would turn into another file's.
///
/// Both `/` and `\` count as separators on every platform. A name built for
/// Windows must not slip past a check that only knows POSIX separators (and
/// then escape when Windows joins it), and a backslash is never part of a
/// genuine save, ROM or asset name.

final RegExp _driveLetter = RegExp(r'^[A-Za-z]:');

/// C0 control characters and DEL. A NUL ends a path where Dart hands it to
/// the operating system, so `Game.srm` followed by a NUL and more would be
/// written as `Game.srm`.
final RegExp _controlCharacter = RegExp('[\\x00-\\x1F\\x7F]');

/// The names Windows keeps for devices, matched on the part before the first
/// dot (`AUX.ps2` is `AUX`). Windows folds a dotless `ı` to `I`; Dart doesn't.
final RegExp _windowsDeviceName = RegExp(
  r'^(con|prn|aux|nul|con[iı]n\$|conout\$|com[0-9¹²³]|lpt[0-9¹²³])$',
  caseSensitive: false,
);

/// Characters Windows never allows in a name.
final RegExp _windowsInvalidCharacter = RegExp(r'[<>"|?*:]');

/// The shape of a Windows 8.3 short name (`GAMESA~1.SRM`, `A~BC~1.TXT`),
/// which can be another file's second name on an NTFS volume: up to eight
/// characters, a `~` and a number among them, and up to three after a dot.
final RegExp _windowsShortName = RegExp(
  r'^(?=[^.]{3,8}(\.|$))[^ .]{1,6}~[1-9][0-9]{0,5}(\.[^ .]{1,3})?$',
);

/// Resolves [untrusted] — a file name or relative path supplied by a server,
/// catalog or archive — under [root], or returns null if it would land
/// anywhere else.
///
/// Refused: empty names, absolute paths (`/x`, `\x`, `\\server\share`, `C:x`),
/// and any `..` segment, even one that would stay inside [root]. `.` and empty
/// segments are dropped; every other segment must be a safe file name
/// ([isSafeFileName], for [context]'s platform). The result is a normalised
/// path strictly inside [root]; [root] itself is never returned.
String? safeJoin(String root, String untrusted, {p.Context? context}) {
  final ctx = context ?? p.context;
  final relative = untrusted.replaceAll('\\', '/');
  if (relative.isEmpty ||
      relative.startsWith('/') ||
      _driveLetter.hasMatch(relative)) {
    return null;
  }
  final segments = relative.split('/').where((s) => s.isNotEmpty && s != '.');
  // The drive check above covers the whole path; a later part like
  // `R: Racing Evolution.iso` is an ordinary name outside Windows.
  if (segments.isEmpty ||
      segments.any((s) => !_isSafeName(s, ctx, driveChecked: true))) {
    return null;
  }

  final base = ctx.normalize(ctx.absolute(root));
  final resolved = ctx.normalize(ctx.joinAll([base, ...segments]));
  return ctx.isWithin(base, resolved) ? resolved : null;
}

/// Whether [name] is a single, ordinary file or folder name: not empty, not
/// `.` or `..`, no `/` or `\`, no drive prefix, and no control character.
///
/// For Windows ([context]'s style; the platform's by default) it also refuses
/// a name ending in a dot or a space (Windows drops them, so `Game.srm.` would
/// be `Game.srm`), any `:` (a drive, or `Game.srm:x`, a stream of `Game.srm`)
/// and the other characters Windows never allows, the device names (`CON`,
/// `AUX.ps2`, `COM1`…), and the shape of an 8.3 short name, which can be
/// another file's second name. Elsewhere those are ordinary names: a ROM
/// called `Zelda: Link's Awakening.gb` or a folder called `Monsters, Inc.` is
/// fine on Linux and Android. (A FAT or exFAT card there may still drop a
/// trailing dot.)
bool isSafeFileName(String name, {p.Context? context}) =>
    _isSafeName(name, context ?? p.context, driveChecked: false);

bool _isSafeName(String name, p.Context context, {required bool driveChecked}) {
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains('\\') ||
      (!driveChecked && _driveLetter.hasMatch(name)) ||
      _controlCharacter.hasMatch(name)) {
    return false;
  }
  // By name: a context copied into another isolate has a copy of its style.
  if (context.style.name != p.Style.windows.name) return true;
  return !name.endsWith('.') &&
      !name.endsWith(' ') &&
      !_windowsInvalidCharacter.hasMatch(name) &&
      !_windowsDeviceName.hasMatch(name.split('.').first.trim()) &&
      !_windowsShortName.hasMatch(name);
}
