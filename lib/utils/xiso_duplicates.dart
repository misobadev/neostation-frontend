import 'package:path/path.dart' as p;

/// The suffix HakuX gives the trimmed copy it writes next to an Xbox `.iso`
/// the first time it boots it (`Game.iso` -> `Game.xiso.iso`).
const String xisoSuffix = '.xiso.iso';

/// Drops each `<name>.iso` that sits in the same folder as a `<name>.xiso.iso`.
///
/// HakuX converts an Xbox disc image to XISO on first launch and keeps both
/// files, and both launch the same game (issue #661). The library shows one
/// entry per game, and the XISO is the one kept: it is a fraction of the size,
/// and it is the copy left if the user deletes the original to save space.
///
/// Entries are matched by folder and name, ignoring case. [pathOf] gives the
/// entry's path or SAF `content://` URI and [nameOf] its file name. A SAF URI
/// keeps the whole document path in its last segment (`primary:ROMs/xbox/a.iso`,
/// encoded), so its folder comes from that segment, not from the URI's own
/// path, which is the same for every file in the tree.
List<T> dropIsosShadowedByXiso<T>(
  List<T> entries, {
  required String Function(T entry) pathOf,
  required String Function(T entry) nameOf,
}) {
  final xisoKeys = <String>{};
  for (final entry in entries) {
    final name = nameOf(entry).toLowerCase();
    if (!name.endsWith(xisoSuffix)) continue;
    final stem = name.substring(0, name.length - xisoSuffix.length);
    xisoKeys.add(_key(pathOf(entry), '$stem.iso'));
  }
  if (xisoKeys.isEmpty) return List<T>.of(entries);

  return [
    for (final entry in entries)
      if (!_isPlainIso(nameOf(entry)) ||
          !xisoKeys.contains(_key(pathOf(entry), nameOf(entry).toLowerCase())))
        entry,
  ];
}

bool _isPlainIso(String name) {
  final lower = name.toLowerCase();
  return lower.endsWith('.iso') && !lower.endsWith(xisoSuffix);
}

String _key(String entryPath, String lowerName) =>
    '${_folderOf(entryPath).toLowerCase()}\u0000$lowerName';

String _folderOf(String entryPath) {
  if (entryPath.startsWith('content://')) {
    final segments = Uri.parse(entryPath).pathSegments;
    if (segments.isNotEmpty) {
      final documentPath = segments.last;
      final slash = documentPath.lastIndexOf('/');
      return slash < 0 ? '' : documentPath.substring(0, slash);
    }
  }
  return p.dirname(entryPath);
}
