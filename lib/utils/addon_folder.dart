/// Directory names conventionally used for game add-ons (DLC, updates,
/// patches, mods) rather than base playable ROMs — matching RomM's multifile
/// bundle layout (`<game>/dlc/`, `<game>/update/`) and common Switch library
/// layouts (`switch/dlc/`, `switch/updates/`).
final RegExp addOnFolderPattern = RegExp(
  r'^(dlcs?|updates?|patch(es)?|add-?ons?|mods?)$',
  caseSensitive: false,
);

/// Filename tags conventionally used to mark updates, patches, or DLC.
final RegExp addOnTagPattern = RegExp(
  r'[\[(](dlc|upd|update|patch)[\])]|\[v(?!0\])\d+\]',
  caseSensitive: false,
);

/// Whether [segment] is a conventional add-on folder name (`dlc`, `updates`,
/// `patch`, `addons`, `mods`, etc.).
bool isAddOnFolderName(String segment) =>
    addOnFolderPattern.hasMatch(segment.trim());

/// Normalizes a desktop path or URL-encoded Android SAF `content://` URI into
/// forward-slash form with no trailing separator (matching `normalizeRomPath`).
String _normalizePath(String path) {
  var p = path;

  const marker = '/document/';
  final docIdx = p.indexOf(marker);
  if (p.startsWith('content://') && docIdx != -1) {
    var doc = p.substring(docIdx + marker.length);
    try {
      doc = Uri.decodeComponent(doc);
    } catch (_) {
      // Leave undecodable ids as-is rather than dropping the entry.
    }
    final colon = doc.indexOf(':');
    if (colon != -1) doc = doc.substring(colon + 1);
    p = doc;
  }

  p = p.replaceAll('\\', '/');
  while (p.length > 1 && p.endsWith('/')) {
    p = p.substring(0, p.length - 1);
  }
  return p;
}

/// Whether any parent directory segment of [romPath] strictly beneath its
/// system root is a conventional add-on folder.
///
/// Handles desktop paths (POSIX and Windows) as well as URL-encoded Android
/// SAF `content://` URIs. When [systemRoots] is provided, only segments
/// strictly below the matching root are inspected so an ancestor folder
/// outside the library (for example `/home/user/updates/roms/switch/Game.nsp`)
/// never triggers a false positive. When [systemRoots] is empty, only segments
/// strictly after the last folder matching [fallbackSystemFolders] are
/// inspected.
bool isInAddOnSubfolder(
  String romPath, {
  List<String> systemRoots = const [],
  Iterable<String> fallbackSystemFolders = const [],
}) {
  final normalized = _normalizePath(romPath);
  final lastSlash = normalized.lastIndexOf('/');
  if (lastSlash <= 0) return false;
  final dirPath = normalized.substring(0, lastSlash);
  final lowerDirPath = dirPath.toLowerCase();

  String? relativeDir;
  if (systemRoots.isNotEmpty) {
    final normalizedRoots =
        systemRoots.map(_normalizePath).where((r) => r.isNotEmpty).toList()
          ..sort((a, b) => b.length.compareTo(a.length));
    for (final root in normalizedRoots) {
      final lowerRoot = root.toLowerCase();
      if (lowerDirPath == lowerRoot) {
        relativeDir = '';
        break;
      }
      if (lowerDirPath.startsWith('$lowerRoot/')) {
        relativeDir = dirPath.substring(root.length + 1);
        break;
      }
    }
  } else if (fallbackSystemFolders.isNotEmpty) {
    final lowerFolders = {
      for (final folder in fallbackSystemFolders) folder.toLowerCase(),
    };
    final segments = dirPath.split('/');
    for (var i = segments.length - 1; i >= 0; i--) {
      if (lowerFolders.contains(segments[i].toLowerCase())) {
        relativeDir = segments.sublist(i + 1).join('/');
        break;
      }
    }
  }

  if (relativeDir == null || relativeDir.isEmpty) return false;
  return relativeDir.split('/').any(isAddOnFolderName);
}
