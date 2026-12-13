import 'package:neostation/models/romm_rom.dart';

/// The shape of RomM game tiles: which height-to-width ratio a browse view's
/// tiles take, given the ROMs it shows.
///
/// RomM's regular cover comes from SteamGridDB or IGDB, which crop every game
/// to one tall shape whatever the system. The real box art
/// ([RommRom.box2dPath]) keeps each system's own shape, so a view whose games
/// mostly have it takes that system's shape, and any other view keeps the
/// tall one.
///
/// One shape per view, not per tile: the grid's controller navigation and
/// paging work off rows of equal height, and every game on one system shares
/// roughly one box shape anyway. The tile draws its art with `BoxFit.contain`,
/// so a box that differs a little (a European SNES box is tall where the US
/// one is wide) is shown whole with thin bars rather than cropped.
abstract final class RommBoxArt {
  /// Height/width of SteamGridDB and IGDB covers (IGDB's are 264x374), and of
  /// a system with no entry in [_boxHOverW].
  static const double coverHOverW = 1.417;

  /// How many of a view's first ROMs decide its shape. The first page is
  /// enough to tell, and leaving later pages out means loading more games
  /// never reshapes the rows already on screen.
  static const int sampleSize = 60;

  /// Box height/width per RomM platform slug, for systems whose boxes are not
  /// the usual tall shape. Approximate front-cover proportions of each
  /// system's North American box, which is the region RomM picks first by
  /// default. A system missing here uses [coverHOverW].
  static const Map<String, double> _boxHOverW = {
    // Wide cardboard boxes.
    'snes': 0.72,
    'n64': 0.72,
    // Close to square: small cartridge boxes and CD jewel cases.
    'gb': 1.0,
    'gbc': 1.0,
    'gba': 1.0,
    'psx': 1.0,
    'dc': 1.0,
    'segacd': 1.0,
    'neo-geo-pocket': 1.0,
    'neo-geo-pocket-color': 1.0,
    // DS and 3DS cases are a little taller than wide.
    'nds': 1.1,
    '3ds': 1.1,
    // Blu-ray and Vita cases.
    'ps3': 1.25,
    'ps4': 1.25,
    'ps5': 1.25,
    'psvita': 1.25,
    // Narrow cases.
    'switch': 1.6,
    'switch-2': 1.6,
    'psp': 1.7,
  };

  /// Box height/width for the RomM platform [slug].
  static double boxHOverWFor(String slug) => _boxHOverW[slug] ?? coverHOverW;

  /// Tile height/width for a view showing [roms].
  ///
  /// When at least half of the first [sampleSize] ROMs have real box art, the
  /// tiles take the box shape of the system most of those ROMs belong to. A
  /// collection that mixes systems takes its most common one. Otherwise the
  /// tiles take the cover shape, because the covers drawn there will be
  /// SteamGridDB or IGDB ones.
  static double tileHOverW(List<RommRom> roms) =>
      listThumbHOverW(roms) ?? coverHOverW;

  /// Thumbnail height/width for the list view showing [roms], or null when
  /// the view's games mostly lack box art and the list keeps its square
  /// cover thumbnail.
  ///
  /// Same rule as [tileHOverW], so switching between the grid and the list
  /// keeps one shape: a view of SNES box art is wide in both.
  static double? listThumbHOverW(List<RommRom> roms) {
    final slug = _boxArtSlug(roms);
    return slug == null ? null : boxHOverWFor(slug);
  }

  /// The platform slug whose box shape a view showing [roms] takes, or null
  /// when fewer than half of its first [sampleSize] ROMs have box art.
  static String? _boxArtSlug(List<RommRom> roms) {
    final sample = roms.length > sampleSize
        ? roms.sublist(0, sampleSize)
        : roms;
    final counts = <String, int>{};
    var withBox = 0;
    for (final rom in sample) {
      if (rom.box2dPath == null) continue;
      withBox++;
      counts.update(rom.platformSlug, (n) => n + 1, ifAbsent: () => 1);
    }
    if (withBox == 0 || withBox * 2 < sample.length) return null;
    var best = '';
    var bestCount = 0;
    counts.forEach((slug, n) {
      if (n > bestCount) {
        best = slug;
        bestCount = n;
      }
    });
    return best;
  }
}
