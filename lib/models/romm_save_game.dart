import 'romm_asset.dart';
import 'romm_rom.dart';

/// One game's remote inventory, in most-recently-updated order.
class RommSaveGame {
  final String key;
  final int? romId;
  final List<RommAsset> assets;

  const RommSaveGame(this.key, this.romId, this.assets);

  int get saveCount => assets.where((asset) => !asset.isState).length;
  int get stateCount => assets.length - saveCount;

  /// A display-only fallback while metadata loads; never used to match art.
  String get fallbackTitle {
    final file = assets.first;
    var title = file.fileName.replaceFirst(
      RegExp(r'\s*\[\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(?:-\d{3})?\]'),
      '',
    );
    title = title.replaceFirst(
      file.isState ? RegExp(r'\.state(?:\..*|\d*)$') : RegExp(r'\.[^.]+$'),
      '',
    );
    return title.isEmpty ? file.fileName : title;
  }

  /// The [key] of the game [asset] belongs to. Unidentified assets stay
  /// separate rather than borrowing another game's title or artwork on a
  /// filename guess. Save/state IDs can overlap.
  static String keyOf(RommAsset asset) => asset.romId != null
      ? 'rom:${asset.romId}'
      : '${asset.isState ? 'state' : 'save'}:${asset.id}';

  static List<RommSaveGame> group(List<RommAsset> assets) {
    final groups = <String, List<RommAsset>>{};
    for (final asset in assets) {
      (groups[keyOf(asset)] ??= []).add(asset);
    }
    return [
      for (final entry in groups.entries)
        RommSaveGame(
          entry.key,
          entry.value.first.romId,
          List.unmodifiable(entry.value),
        ),
    ];
  }
}

/// Existing metadata/art only. Opening Saves never starts a scrape or import.
class RommSaveGameInfo {
  final RommRom? rom;
  final String? localCover;
  final List<String> serverCovers;

  const RommSaveGameInfo({
    this.rom,
    this.localCover,
    this.serverCovers = const [],
  });
}
