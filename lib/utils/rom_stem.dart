/// [romname] without its file extension, removed once: "Game.gb" and "Game"
/// are one ROM.
///
/// NeoSync's save finder matches a game's saves by this name (RomM's filter
/// uses [cutExtension]), so it must neither cut into the title nor leave the
/// extension on. With the system's [extensions] (as
/// `SystemModel.extensions` lists them), the longest one the name ends with is
/// removed, whatever its length: "Arcodia.arduboy", "Lemmings.fs-uae". A name
/// that ends with none of them falls back to the rule without the list (an
/// extension the list doesn't have, such as after a systems update).
///
/// Without the list, only an extension of one to five letters or digits is
/// removed: a title that ends in a period ("Mr. Do.") or has one inside
/// ("Dr. Mario", "Super Mario Bros. 3") keeps it.
String romStem(String romname, {Iterable<String>? extensions}) {
  final dot = romname.lastIndexOf('.');
  if (dot <= 0) return romname;
  if (extensions != null) {
    final lower = romname.toLowerCase();
    var longest = 0;
    for (final listed in extensions) {
      final ext = listed.trim().toLowerCase().replaceFirst(_leadingDot, '');
      // A name made of the extension alone (".nes") has no stem to keep.
      if (ext.isEmpty || lower.length <= ext.length + 1) continue;
      if (ext.length > longest && lower.endsWith('.$ext')) longest = ext.length;
    }
    if (longest > 0) return romname.substring(0, romname.length - longest - 1);
  }
  final ext = romname.substring(dot);
  return _extension.hasMatch(ext) ? romname.substring(0, dot) : romname;
}

/// [name] without a last part that looks like a file extension: letters,
/// digits, `-` or `_` after the last dot, of any length. From a full file
/// name this gives the library's short form (`DatabaseGameModel.romname`,
/// the file name cut at its last dot), including for an extension [romStem]
/// keeps without the system's list ("Arcodia.arduboy", "Lemmings.fs-uae").
/// A dot followed by a space or by nothing stays: "Super Mario Bros. 3",
/// "Mr. Do.".
String cutExtension(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return name;
  return _extensionPart.hasMatch(name.substring(dot + 1))
      ? name.substring(0, dot)
      : name;
}

final RegExp _extension = RegExp(r'^\.[A-Za-z0-9]{1,5}$');
final RegExp _extensionPart = RegExp(r'^[A-Za-z0-9_-]+$');
final RegExp _leadingDot = RegExp(r'^\.');
