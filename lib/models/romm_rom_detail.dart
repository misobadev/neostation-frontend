/// What RomM knows about one game, read from its detail endpoint
/// (`GET /api/roms/{id}`), for the game info panel in the RomM browser.
///
/// [RommRom] is what the browse list carries for every tile; this is the extra
/// a single game's panel shows, fetched only when that panel opens. Every
/// field is optional: RomM fills in only what its metadata providers matched,
/// and the panel leaves out whatever is empty rather than showing blanks.
class RommRomDetail {
  /// The game's description, from RomM's `summary`.
  final String? summary;

  final List<String> genres;

  /// RomM keeps one company list, not developer and publisher apart.
  final List<String> companies;

  /// Series the game belongs to (`metadatum.franchises`).
  final List<String> franchises;

  /// Single player, multiplayer, co-op and so on (`metadatum.game_modes`).
  final List<String> gameModes;

  /// Age ratings such as "PEGI 12" (`metadatum.age_ratings`).
  final List<String> ageRatings;

  /// Player count as RomM words it, such as "1-2" (`metadatum.player_count`).
  final String? playerCount;

  /// Average of the providers' ratings, out of 10 (RomM's 0–100 values are
  /// scaled down), or null when none rated it.
  final double? averageRating;

  /// First release date (UTC), from `metadatum.first_release_date`.
  final DateTime? releaseDate;

  /// Other titles the game is known by, such as its Japanese name.
  final List<String> alternativeNames;

  /// Regions read from the file name tags, such as "USA".
  final List<String> regions;

  /// Screenshot paths or URLs, in RomM's order (`merged_screenshots`).
  final List<String> screenshots;

  /// HowLongToBeat estimates, in seconds, or null when unknown.
  final int? hltbMainSeconds;
  final int? hltbExtraSeconds;
  final int? hltbCompletionistSeconds;

  /// Whether RomM holds a manual for the game.
  final bool hasManual;

  const RommRomDetail({
    this.summary,
    this.genres = const [],
    this.companies = const [],
    this.franchises = const [],
    this.gameModes = const [],
    this.ageRatings = const [],
    this.playerCount,
    this.averageRating,
    this.releaseDate,
    this.alternativeNames = const [],
    this.regions = const [],
    this.screenshots = const [],
    this.hltbMainSeconds,
    this.hltbExtraSeconds,
    this.hltbCompletionistSeconds,
    this.hasManual = false,
  });

  /// Whether HowLongToBeat gave any estimate.
  bool get hasTimeToBeat =>
      hltbMainSeconds != null ||
      hltbExtraSeconds != null ||
      hltbCompletionistSeconds != null;

  factory RommRomDetail.fromJson(Map<String, dynamic> json) {
    final md = json['metadatum'];
    final meta = md is Map ? md : const {};
    final hltb = json['hltb_metadata'];
    final hltbMap = hltb is Map ? hltb : const {};

    final summary = json['summary']?.toString().trim();
    final players = meta['player_count']?.toString().trim();
    final rating = meta['average_rating'];
    final released = meta['first_release_date'];

    return RommRomDetail(
      summary: (summary == null || summary.isEmpty) ? null : summary,
      genres: _strings(meta['genres']),
      companies: _strings(meta['companies']),
      franchises: _strings(meta['franchises']),
      gameModes: _strings(meta['game_modes']),
      ageRatings: _strings(meta['age_ratings']),
      playerCount: (players == null || players.isEmpty) ? null : players,
      averageRating: (rating is num && rating > 0)
          ? (rating > 10 ? rating / 10 : rating.toDouble())
          : null,
      releaseDate: released is num
          ? DateTime.fromMillisecondsSinceEpoch(released.toInt(), isUtc: true)
          : null,
      alternativeNames: _strings(json['alternative_names']),
      regions: _strings(json['regions']),
      screenshots: _strings(json['merged_screenshots']),
      hltbMainSeconds: _positive(hltbMap['main_story']),
      hltbExtraSeconds: _positive(hltbMap['main_plus_extra']),
      hltbCompletionistSeconds: _positive(hltbMap['completionist']),
      hasManual: json['has_manual'] == true,
    );
  }

  /// The non-empty, trimmed strings in [raw] when it is a list, without
  /// repeats, in order. Anything else gives an empty list.
  static List<String> _strings(Object? raw) {
    if (raw is! List) return const [];
    final seen = <String>{};
    return [
      for (final v in raw)
        if (v != null && v.toString().trim().isNotEmpty)
          if (seen.add(v.toString().trim())) v.toString().trim(),
    ];
  }

  static int? _positive(Object? raw) =>
      (raw is num && raw > 0) ? raw.toInt() : null;
}
