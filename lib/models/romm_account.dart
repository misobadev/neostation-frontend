/// The RomM account a connection signs in as, as `GET /api/users/me` reports
/// it: what tells NeoStation that the game links it holds were made on this
/// server.
///
/// RomM game ids belong to one server and RomM has no server id of its own.
/// An account's id and the time it was created survive a restart, a change of
/// address and a restore from backup, but a different server, or the same one
/// rebuilt with a fresh database, creates its accounts anew: its first admin
/// is id 1 again, created at another time.
class RommAccount {
  final int id;

  /// When the account was created, in UTC. Null when the server's answer had
  /// no readable time.
  final DateTime? createdAt;

  /// What the account may do at most, as RomM names it (`devices.write`);
  /// empty when the server didn't say. A token or key may do less.
  final Set<String> permissions;

  const RommAccount({
    required this.id,
    this.createdAt,
    this.permissions = const {},
  });

  /// Whether the server says that the account doesn't have [permission]: no
  /// token or key of it has it then.
  bool lacks(String permission) =>
      permissions.isNotEmpty && !permissions.contains(permission);

  /// The account in a `/api/users/me` answer, or null when it names none.
  ///
  /// RomM 5 sends `created_at` in ISO 8601 with its UTC offset; RomM 4 sends
  /// it without one, meaning UTC. Both are read as the same instant.
  static RommAccount? fromJson(Map<String, dynamic> json) {
    final rawId = json['id'];
    final id = rawId is int ? rawId : int.tryParse('${rawId ?? ''}');
    if (id == null) return null;
    final permissions = json['oauth_scopes'];
    return RommAccount(
      id: id,
      createdAt: _utc(json['created_at']),
      permissions: {
        if (permissions is List) ...permissions.whereType<String>(),
      },
    );
  }

  static DateTime? _utc(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    final text = raw.trim();
    final hasZone = _zone.hasMatch(text);
    final parsed = DateTime.tryParse(hasZone ? text : '${text}Z');
    return parsed?.toUtc();
  }

  /// A trailing `Z` or `±hh:mm` / `±hhmm` / `±hh` after the time.
  static final RegExp _zone = RegExp(r'(Z|[+-]\d{2}(:?\d{2})?)$');

  /// The key the links, queued play sessions and playtime ledger are kept
  /// under: the id and the creation time to the second, since databases keep
  /// different fractions of a second.
  String get scope {
    final created = createdAt;
    if (created == null) return 'romm-account:$id';
    return 'romm-account:$id@${created.millisecondsSinceEpoch ~/ 1000}';
  }

  /// As [scope], but the same when the creation time is read in another time
  /// zone ([sameAccount]): for what must stay as it is when a server starts to
  /// send its offset. Accounts of two servers can, rarely, share one.
  String get zonelessScope {
    final created = createdAt;
    if (created == null) return 'romm-account:$id';
    final seconds = created.millisecondsSinceEpoch ~/ 1000;
    return 'romm-account:$id@${seconds % _zoneStep}';
  }

  /// Whether the scopes [a] and [b] name the same account although they
  /// differ: the ids match and either has no time, or the times are a whole
  /// number of quarter hours apart, at most [_maxZoneOffset].
  ///
  /// A RomM 4 server in a container with a time zone set stored creation
  /// times in local time without saying so, so the same account reads hours
  /// off once the server sends the time with its offset (and an answer can
  /// lack the time altogether). Every time zone is a whole number of quarter
  /// hours from UTC. A rebuilt server's account is created anew: its time is
  /// all but never a whole number of quarter hours from the old one's, to the
  /// second.
  static bool sameAccount(String a, String b) {
    if (a == b) return true;
    final first = _parseScope(a);
    final second = _parseScope(b);
    if (first == null || second == null || first.id != second.id) return false;
    final firstTime = first.seconds;
    final secondTime = second.seconds;
    if (firstTime == null || secondTime == null) return true;
    final apart = (firstTime - secondTime).abs();
    return apart % _zoneStep == 0 && apart <= _maxZoneOffset;
  }

  /// Whether [scope] is spelled exactly as this class writes one: an id,
  /// and optionally a creation time in seconds, each a number that can be
  /// read and written in its plain form (no leading zero, no `-0`). Stricter
  /// than [sameAccount], which reads a time too large to hold as no time.
  static bool isScope(String scope) {
    final match = _scopePattern.firstMatch(scope);
    if (match == null || !_isPlainNumber(match.group(1)!)) return false;
    final time = match.group(2);
    return time == null || _isPlainNumber(time);
  }

  static bool _isPlainNumber(String digits) =>
      '${int.tryParse(digits)}' == digits;

  /// The step every time zone's offset is a whole number of, in seconds.
  static const int _zoneStep = 15 * 60;

  /// The largest offset from UTC a time zone has (UTC+14), in seconds.
  static const int _maxZoneOffset = 14 * 60 * 60;

  static final RegExp _scopePattern = RegExp(
    r'^romm-account:(-?\d+)(?:@(-?\d+))?$',
  );

  /// The id and the creation time in seconds that [scope] holds, or null
  /// when it is not a scope this class wrote.
  static ({int id, int? seconds})? _parseScope(String scope) {
    final match = _scopePattern.firstMatch(scope);
    if (match == null) return null;
    final id = int.tryParse(match.group(1)!);
    if (id == null) return null;
    final time = match.group(2);
    return (id: id, seconds: time == null ? null : int.tryParse(time));
  }

  @override
  String toString() => 'RommAccount($scope)';
}
