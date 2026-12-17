/// Reading the track files out of a Dreamcast `.gdi` descriptor.
///
/// A `.gdi` is a track count on its first line, then one line per track:
/// `number lba type sector_size filename offset`. The filename is quoted when
/// it has spaces in it.
///
/// Pure string work: resolving a file against the descriptor's own directory is
/// the caller's job, because that differs between a desktop path and an Android
/// SAF URI.
library;

final RegExp _trackLine = RegExp(
  r'^\s*\d+\s+\d+\s+\d+\s+\d+\s+("([^"]*)"|(\S+))\s+-?\d+\s*$',
);

/// The track files a `.gdi` names, in order and without repeats.
///
/// Lines that are not track lines (the count, blank lines, junk) are skipped.
List<String> parseGdiFiles(String content) {
  final files = <String>[];
  for (final line in content.split('\n')) {
    final match = _trackLine.firstMatch(line.trimRight());
    if (match == null) continue;
    final file = match.group(2) ?? match.group(3)!;
    if (file.isNotEmpty && !files.contains(file)) files.add(file);
  }
  return files;
}
