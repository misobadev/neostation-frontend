import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../services/logger_service.dart';
import '../../services/neosync/neo_sync_service.dart';
import '../../utils/kept_save_copy.dart';
import '../../utils/log_redaction.dart';
import '../../utils/safe_path.dart';
import 'save_transport.dart';
import 'sync_scope.dart';

/// [SaveTransport] over today's NeoSync service, as [NeoSyncService] reaches
/// it.
///
/// What NeoSync gives, and what it lacks:
///
/// * **Places, not games.** NeoSync files a row under its `type`, system and
///   emulator ([NeoSyncPlaceRef]) and keys it on its path (`file_path`). A
///   place with nothing in it is simply empty, never gone.
/// * **Revisions.** Every row has one, and an upload names the revision it
///   writes over (`base_revision`; 0 for a new row): the server refuses a
///   write whose base has moved on (409 `stale`) or gone (409 `missing`) as
///   it writes. It knows the base by its path and revision, not by its id,
///   so a row deleted and made again at the same path, at the same
///   revision, in that window is written over, and what it held is lost on
///   the server: the server can't refuse that until an upload names the row
///   it means, which the backend has agreed to add. The transport then
///   reports the write as stale, never as written, and says the bytes went
///   over another row ([SaveWriteStale.wroteOver]). Deletes carry no base, so a delete is checked by listing just
///   before it, which leaves a window one request wide.
/// * **One listing for both kinds.** `GET /api/v2/files` without a limit
///   answers every row at once. A listing is complete only when every row
///   it gave can be read and shown (kept copies of saves aside, which are
///   never saves), no id comes twice, and their number is the `total` the
///   server gives. Anything else leaves it incomplete, never a short
///   complete one.
/// * **A content hash.** `content_md5` names the bytes a row holds; rows
///   written before revisions have none, and their `file_hash` stands in.
///   A fetch checks the bytes it receives against it, and a write checks
///   that the row now holds the bytes it sent.
/// * **A size with every download.** A download names the row it sends, so
///   a fetch reads no more of a body than that row's size, and never more
///   than [maxFetchBytes].
/// * **One account.** Ids mean something only under the account the
///   transport was made for. Before every request, and again before it
///   answers, it asks who is signed in: nobody fails as
///   [SaveTransportFailureReason.auth], someone else as
///   [SaveTransportFailureReason.connectionChanged], with nothing sent.
///
/// Server names and paths are untrusted. Rows whose name or path is not
/// safe, or that can't be read, are left out, which makes the listing
/// incomplete. Kept copies of saves are left out too, at no cost to
/// completeness: they are never saves. Ids that are not uuids are never put
/// in a request.
/// No message holds the token or a download's signed address.
class NeoSyncSaveTransport implements SaveTransport {
  NeoSyncSaveTransport(
    this._svc, {
    required this.account,
    required this.currentAccount,
    this.maxFetchBytes = defaultMaxFetchBytes,
  });

  /// A transport for the account signed in now, as [currentAccount] tells
  /// it, or null when none is.
  static Future<NeoSyncSaveTransport?> forCurrentAccount(
    NeoSyncService svc,
    Future<SyncScope?> Function() currentAccount, {
    int maxFetchBytes = defaultMaxFetchBytes,
  }) async {
    final SyncScope? account;
    try {
      account = await currentAccount();
    } catch (_) {
      return null;
    }
    if (account == null || account.provider != SyncScopeProvider.neoSync) {
      return null;
    }
    return NeoSyncSaveTransport(
      svc,
      account: account,
      currentAccount: currentAccount,
      maxFetchBytes: maxFetchBytes,
    );
  }

  final NeoSyncService _svc;

  /// The account this transport's ids belong to.
  final SyncScope account;

  /// Who is signed in now.
  final Future<SyncScope?> Function() currentAccount;

  /// The most bytes a fetch reads of one row, however large the server
  /// says it is.
  final int maxFetchBytes;

  static final _log = LoggerService.instance;

  @override
  SaveTransportCapabilities get capabilities => const SaveTransportCapabilities(
    needsLinking: false,
    hasQuota: true,
    canDelete: true,
    hasRevisions: true,
    hasStateHashes: true,
    knowsGames: false,
    listsKindsApart: false,
    deletesCheckedLikeWrites: false,
  );

  static const _bothKinds = {RemoteSaveKind.save, RemoteSaveKind.state};

  /// Lists the rows filed at [game], a [NeoSyncPlaceRef].
  ///
  /// The server is asked for the place's system (and emulator, when it has
  /// one), and the rows are then held to the place exactly. A place holds one
  /// kind, so a complete listing is complete for both: the other kind can't
  /// be filed there.
  @override
  Future<RemoteListing> listGame(RemoteGameRef game) async {
    final place = _placeOf(game);
    if (place == null) throw _unsupported(game);
    final listed = await _list(
      system: place.system.isEmpty ? null : place.system,
      emulator: place.emulator,
    );
    return RemoteListing([
      for (final row in listed.rows)
        if (row.facts.game == place) row.facts,
    ], complete: listed.whole ? _bothKinds : const {});
  }

  /// Every save (not state) of the account, whatever its place.
  @override
  Future<RemoteListing> listAllSaves() async {
    final listed = await _list();
    return RemoteListing(
      [
        for (final row in listed.rows)
          if (row.facts.kind == RemoteSaveKind.save) row.facts,
      ],
      complete: {if (listed.whole) RemoteSaveKind.save},
    );
  }

  /// Fetches [save]'s bytes and the facts the download names for them.
  ///
  /// The bytes must have the MD5 the download names (its `content_md5`,
  /// else the row's hash: its `content_md5`, else, for a row written before
  /// revisions, its `file_hash`) and the size of the row it describes, or
  /// the fetch fails as [SaveTransportFailureReason.damaged]. A download
  /// whose own `content_md5` and its row's differ is a server failure. Only
  /// a row with no hash at all has its bytes' own hash taken.
  ///
  /// No body is read past the smaller of the size the download names for
  /// its row and [maxFetchBytes]. The download may name a newer, larger
  /// version than [save]: that is read up to the size named with it. A body
  /// larger than that fails as [SaveTransportFailureReason.damaged] with
  /// nothing of it kept, once the download has named a row that can be read
  /// as [save]'s (otherwise it is a server failure, as for a body read
  /// whole); the place is not listed again for it.
  ///
  /// A row already gone fails as [SaveTransportFailureReason.notFound]:
  /// NeoSync answers 400 for it, so a refusal is asked about by listing the
  /// row's place again. A refusal of the account (401, 403) or a full
  /// account is not asked about: it says nothing about the row.
  @override
  Future<RemoteFetch> fetch(RemoteSave save) async {
    final id = _idOf(save);
    await _checkAccount();
    await _checkToken();
    final download = await _svc.downloadFileWithin(id, maxBytes: maxFetchBytes);
    await _checkAccount();
    if (download['success'] != true && download['too_large'] == true) {
      // Not a refusal: the server sent more than the row it named holds, or
      // than this transport reads. Listing again would say nothing new.
      final named = download['metadata'];
      final row = named is Map ? parseRow(named) : null;
      if (row == null || row.facts.id != id) {
        throw SaveTransportFailure(
          SaveTransportFailureReason.server,
          'NeoSync download of $id named no row it could be read as',
        );
      }
      throw SaveTransportFailure(
        SaveTransportFailureReason.damaged,
        'NeoSync download of $id: sent more bytes than the row holds '
        '(${row.facts.size}) or than a fetch reads ($maxFetchBytes)',
      );
    }
    if (download['success'] != true) {
      throw await _refused(
        id,
        _placeOfSave(save),
        status: _intOrNull(download['status_code']),
        network: download['network'] == true,
        message: 'download',
        // Without a status the message may hold the signed address.
        detail: download['status_code'] is int ? download['message'] : null,
      );
    }
    final data = download['data'];
    final metadata = download['metadata'];
    final row = metadata is Map ? parseRow(metadata) : null;
    if (data is! List<int> || row == null || row.facts.id != id) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.server,
        'NeoSync download of $id named no row it could be read as',
      );
    }
    final bytes = Uint8List.fromList(data);
    final named = _hashOrNull(download['content_md5']);
    if (download['content_md5'] != null && named == null) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.server,
        'NeoSync download of $id named an MD5 that is not one',
      );
    }
    final rowMd5 = _hashOrNull((metadata as Map)['content_md5']);
    if (named != null && rowMd5 != null && named != rowMd5) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.server,
        'NeoSync download of $id named two different MD5s',
      );
    }
    final expected = named ?? row.facts.hash;
    final got = md5.convert(bytes).toString();
    if (expected != null && expected != got) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.damaged,
        'NeoSync download of $id: the bytes are not the ones it named',
      );
    }
    if (bytes.length != row.facts.size) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.damaged,
        'NeoSync download of $id: fetched ${bytes.length} bytes, the row '
        'holds ${row.facts.size}',
      );
    }
    final revision = download['raw_revision'];
    return RemoteFetch(
      bytes,
      _withFacts(
        row.facts,
        hash: expected ?? got,
        revision: revision is int ? revision : row.facts.revision,
      ),
    );
  }

  /// Creates [file] at [game], a [NeoSyncPlaceRef] that holds [kind], at
  /// [pathHint] (its name alone when not given).
  ///
  /// It is sent from revision 0, so the server refuses it when the path
  /// already holds a row, as it writes: that answers [SaveWriteStale] with
  /// the row's facts, read from a fresh listing.
  @override
  Future<SaveWriteResult> create(
    RemoteGameRef game,
    RemoteSaveKind kind,
    File file, {
    String? pathHint,
    SaveCreateMetadata? metadata,
  }) async {
    final place = _placeOf(game);
    if (place == null) return SaveWriteFailed(_unsupported(game));
    if (place.kind != kind) {
      return SaveWriteFailed(
        SaveTransportFailure(
          SaveTransportFailureReason.other,
          'NeoSync files no ${kind.name} at $place',
        ),
      );
    }
    try {
      final name = p.basename(file.path);
      final path = pathHint ?? name;
      // A kept copy is never a save: a listing would leave it out.
      if (!_isSafePath(path) ||
          p.posix.basename(path) != name ||
          isKeptCopyPath(path) ||
          isKeptCopyPath(name)) {
        return SaveWriteFailed(
          SaveTransportFailure(
            SaveTransportFailureReason.other,
            'Not a path NeoSync may file ${oneLine(name)} under: '
            '${oneLine(path)}',
          ),
        );
      }
      final bytes = await file.readAsBytes();
      final modified = await file.lastModified();
      final answer = await _upload(
        place: place,
        path: path,
        bytes: bytes,
        modified: modified,
        baseRevision: 0,
        gameName: metadata?.gameName,
        gameHash: metadata?.gameHash,
        scope: metadata?.scope,
      );
      return await _written(
        answer,
        place: place,
        sent: md5.convert(bytes).toString(),
      );
    } catch (e) {
      return SaveWriteFailed(_failureOf(e));
    }
  }

  /// Writes [file] over [base]'s row, from [base]'s revision.
  ///
  /// The place is listed first: a row that is gone answers
  /// [SaveWriteMissing], one that moved on [SaveWriteStale], with nothing
  /// sent. That listing also gives the game's name and hash, sent again
  /// unchanged. A listing doesn't say a row's `scope`, so none is sent:
  /// today's sync sends `shared` or `game` again for a save whose cloud path
  /// has one. The server then checks the revision again as it writes, so
  /// another device's write to the row after the listing is refused.
  ///
  /// It knows the row by its path and revision, though, not by its id: a
  /// row deleted and made again at the same path, at the base's revision,
  /// after the listing is written over, and what that row held is lost on
  /// the server. The server can't refuse that until an upload names the row
  /// it means, which the backend has agreed to add. Until then a write whose
  /// row is not [base]'s, or does not hold the bytes sent, is reported as
  /// [SaveWriteStale], never as written; when the bytes did go over another
  /// row, with [SaveWriteStale.wroteOver] set.
  @override
  Future<SaveWriteResult> update(RemoteSave base, File file) async {
    final place = base.game == null ? null : _placeOf(base.game!);
    if (place == null) return SaveWriteFailed(_unsupported(base.game));
    try {
      final id = _idOf(base);
      final revision = base.revision;
      if (revision == null || revision < 1) {
        return SaveWriteFailed(
          SaveTransportFailure(
            SaveTransportFailureReason.other,
            'NeoSync ${base.kind.name} $id has no revision to write over',
          ),
        );
      }
      final bytes = await file.readAsBytes();
      final modified = await file.lastModified();
      final (row, whole) = await _rowAt(place, id);
      if (row == null) {
        return whole ? const SaveWriteMissing() : SaveWriteFailed(_unsure(id));
      }
      final current = row.facts;
      if (current.movedOnFrom(base)) return SaveWriteStale(current);
      final answer = await _upload(
        place: place,
        path: current.pathHint!,
        bytes: bytes,
        modified: modified,
        baseRevision: revision,
        gameName: row.gameName,
        gameHash: row.gameHash,
      );
      return await _written(
        answer,
        place: place,
        sent: md5.convert(bytes).toString(),
        baseId: id,
      );
    } catch (e) {
      return SaveWriteFailed(_failureOf(e));
    }
  }

  /// Deletes [save]'s row when the server still holds it as [save] says.
  ///
  /// NeoSync deletes whatever it is asked to, with no base, so the place is
  /// listed first: a row that is gone answers [SaveDeleteMissing], one that
  /// moved on [SaveDeleteStale], with nothing sent. Another device's write
  /// between that listing and the delete goes with the row
  /// ([SaveTransportCapabilities.deletesCheckedLikeWrites]). A refused delete
  /// is asked about by listing again, as a fetch is.
  @override
  Future<SaveDeleteResult> delete(RemoteSave save) async {
    final place = save.game == null ? null : _placeOf(save.game!);
    if (place == null) return SaveDeleteFailed(_unsupported(save.game));
    try {
      final id = _idOf(save);
      final (row, whole) = await _rowAt(place, id);
      if (row == null) {
        return whole
            ? const SaveDeleteMissing()
            : SaveDeleteFailed(_unsure(id));
      }
      if (row.facts.movedOnFrom(save)) return SaveDeleteStale(row.facts);
      await _checkAccount();
      await _checkToken();
      final result = await _svc.deleteFile(Uri.encodeComponent(id));
      await _checkAccount();
      if (result['success'] == true) return const SaveDeleted();
      final failure = await _refused(
        id,
        place,
        status: _intOrNull(result['status_code']),
        network: result['network'] == true,
        message: 'delete',
        detail: result['status_code'] is int ? result['message'] : null,
      );
      if (failure.reason == SaveTransportFailureReason.notFound) {
        return const SaveDeleteMissing();
      }
      return SaveDeleteFailed(failure);
    } catch (e) {
      return SaveDeleteFailed(_failureOf(e));
    }
  }

  // ── Listing ─────────────────────────────────────────────────────────────

  /// One listing, in one request: the rows that can be shown, and whether
  /// they are every row the server holds for what was asked.
  Future<({List<NeoSyncRow> rows, bool whole})> _list({
    String? system,
    String? emulator,
  }) async {
    await _checkAccount();
    final NeoSyncAnswer answer;
    try {
      answer = await _svc.listFilesStrict(system: system, emulator: emulator);
    } catch (e) {
      throw _failureOf(e);
    }
    await _checkAccount();
    final listing = parseListing(answer);
    if (!listing.whole) {
      _log.w('NeoSync: the listing is incomplete (${listing.why})');
    }
    return (rows: listing.rows, whole: listing.whole);
  }

  /// The row [id] at [place] now, and whether the listing that looked was
  /// complete (so that a row it lacks is gone).
  Future<(NeoSyncRow?, bool)> _rowAt(NeoSyncPlaceRef place, String id) async {
    final listed = await _list(
      system: place.system.isEmpty ? null : place.system,
      emulator: place.emulator,
    );
    for (final row in listed.rows) {
      if (row.facts.id == id) return (row, listed.whole);
    }
    return (null, listed.whole);
  }

  /// The row [id] now, and whether the listing that looked was complete.
  ///
  /// Looked for at [place], where it is known, and only there unless
  /// [orAnywhere]: then a row not at [place] is looked for across the whole
  /// account, in a second listing. That is for a row the server names by
  /// the path it holds (a 409, or an upload's `file_id`): NeoSync keys rows
  /// on their path, so the row a path holds may be filed at another place.
  Future<(NeoSyncRow?, bool)> _rowFor(
    String id,
    NeoSyncPlaceRef? place, {
    bool orAnywhere = false,
  }) async {
    if (place != null) {
      final (row, whole) = await _rowAt(place, id);
      if (row != null || !orAnywhere) return (row, whole);
    }
    final listed = await _list();
    for (final row in listed.rows) {
      if (row.facts.id == id) return (row, listed.whole);
    }
    return (null, listed.whole);
  }

  /// The rows of a listing's [answer] that can be shown, and whether they
  /// are all of them (kept copies left out don't count against that); [why]
  /// says what made it incomplete.
  ///
  /// Throws a [SaveTransportFailure] when the answer is not a listing at all.
  @visibleForTesting
  static ({List<NeoSyncRow> rows, bool whole, String why}) parseListing(
    NeoSyncAnswer answer,
  ) {
    if (answer.statusCode != 200) {
      throw _answered(answer, 'listing');
    }
    final json = answer.json;
    final files = json is Map ? json['files'] : null;
    if (files is! List) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.server,
        'NeoSync answered a listing without its files',
        statusCode: answer.statusCode,
      );
    }
    final reasons = <String>[];
    final total = (json as Map)['total'];
    if (total is! int) {
      reasons.add('no total');
    } else if (total != files.length) {
      reasons.add('${files.length} rows of $total');
    }
    final rows = <NeoSyncRow>[];
    final ids = <String>{};
    var left = 0;
    var twice = 0;
    for (final raw in files) {
      final read = raw is Map ? _readRow(raw) : null;
      final row = read?.row;
      if (row == null) {
        // A kept copy is never a save: leaving it out costs nothing.
        if (read?.keptCopy != true) left++;
        continue;
      }
      if (!ids.add(row.facts.id)) {
        twice++;
        continue;
      }
      rows.add(row);
    }
    if (left > 0) reasons.add('$left rows left out');
    if (twice > 0) reasons.add('$twice ids listed twice');
    return (rows: rows, whole: reasons.isEmpty, why: reasons.join(', '));
  }

  /// A uuid, as NeoSync gives row ids.
  static final RegExp _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
    r'[0-9a-fA-F]{12}$',
  );

  /// An MD5 hex.
  static final RegExp _md5 = RegExp(r'^[0-9a-fA-F]{32}$');

  /// The facts of one NeoSync [row], or null when it can't be shown: a
  /// field missing or of the wrong shape, an id that is not a uuid, a name
  /// or path that is not safe, or a kept copy of a save.
  ///
  /// The hash is `content_md5`, or, on a row written before revisions,
  /// which has none, `file_hash`; lower case either way. A row with neither
  /// has no hash.
  @visibleForTesting
  static NeoSyncRow? parseRow(Map<dynamic, dynamic> row) => _readRow(row).row;

  /// What [parseRow] makes of [row], and whether a row left out was left
  /// out only for being a kept copy of a save: a listing that leaves out
  /// nothing else is still complete, since a kept copy is never a save
  /// (NEO-343).
  static ({NeoSyncRow? row, bool keptCopy}) _readRow(
    Map<dynamic, dynamic> row,
  ) {
    final id = row['id'];
    final path = row['file_path'];
    final type = row['type'];
    final size = row['file_size'];
    final revision = row['revision'];
    if (id is! String || !_uuid.hasMatch(id)) return _leftOut(row, 'its id');
    if (path is! String || type is! String || size is! int || size < 0) {
      return _leftOut(row, 'a field');
    }
    if (!NeoSyncPlaceRef.scopes.contains(type)) {
      return _leftOut(row, 'its type');
    }
    if (revision is! int || revision < 1) return _leftOut(row, 'its revision');
    final String? hash;
    if (row['content_md5'] != null) {
      hash = _hashOrNull(row['content_md5']);
      if (hash == null) return _leftOut(row, 'its content_md5');
    } else {
      final fileHash = row['file_hash'];
      hash = _hashOrNull(fileHash);
      if (fileHash != null && hash == null) {
        return _leftOut(row, 'its file_hash');
      }
    }
    DateTime? serverTime;
    final at = row['content_updated_at'];
    if (at != null) {
      serverTime = at is String ? DateTime.tryParse(at) : null;
      if (serverTime == null) return _leftOut(row, 'its content time');
    }
    final system = row['system_name'];
    final emulator = row['emulator'];
    if ((system != null && system is! String) ||
        (emulator != null && emulator is! String)) {
      return _leftOut(row, 'its place');
    }
    final device = row['updated_by_device'];
    final deviceId = device is Map ? device['id'] : null;
    final otherName = row['file_name'] ?? row['original_name'];
    final name = path.split('/').last;
    if (!_isSafePath(path)) {
      _log.w('NeoSync: leaving out unsafe path ${oneLine(path)}');
      return (row: null, keptCopy: false);
    }
    final keptByPath = isKeptCopyPath(path) || isKeptCopyPath(name);
    if (keptByPath || (otherName is String && isKeptCopyPath(otherName))) {
      _log.i('NeoSync: leaving out kept copy ${oneLine(path)}');
      // Free only when its own path says so: a row filed at a save's path
      // whose other name merely looks like a kept copy may yet be a save,
      // so leaving it out still costs completeness.
      return (row: null, keptCopy: keptByPath);
    }
    final gameName = row['game_name'];
    final gameHash = row['game_hash'];
    final shown = NeoSyncRow(
      RemoteSave(
        id: id,
        kind: type == 'state' ? RemoteSaveKind.state : RemoteSaveKind.save,
        name: name,
        size: size,
        serverTime: serverTime,
        hash: hash,
        revision: revision,
        device: deviceId is String && deviceId.isNotEmpty ? deviceId : null,
        deviceName: _deviceName(device is Map ? device['name'] : null),
        pathHint: path,
        game: NeoSyncPlaceRef(
          type,
          (system as String?) ?? '',
          emulator is String && emulator.isNotEmpty ? emulator : null,
        ),
      ),
      gameName: gameName is String && gameName.isNotEmpty ? gameName : null,
      gameHash: gameHash is String && gameHash.isNotEmpty ? gameHash : null,
    );
    return (row: shown, keptCopy: false);
  }

  /// The most characters of a device's name kept.
  static const int _maxDeviceName = 40;

  /// Characters that turn the direction of the text after them, or take no room.
  static final RegExp _unseen = RegExp(
    r'[\u061c\u200b\u200e\u200f\u202a-\u202e\u2060-\u2069\ufeff]',
  );

  /// The joiners some scripts and emoji need, which show nothing by themselves.
  static final RegExp _joiners = RegExp(r'[\u200c\u200d\ufe00-\ufe0f]');

  /// [value] as a device's name to show: one line, at most [_maxDeviceName]
  /// characters, or null when there is nothing to show. Its owner may have
  /// typed anything.
  static String? _deviceName(Object? value) {
    if (value is! String) return null;
    final name = oneLine(value)
        .replaceAll(_unseen, '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (name.replaceAll(_joiners, '').trim().isEmpty) return null;
    if (name.runes.length <= _maxDeviceName) return name;
    final cut = String.fromCharCodes(name.runes.take(_maxDeviceName - 1));
    return '${cut.trimRight()}…';
  }

  static ({NeoSyncRow? row, bool keptCopy}) _leftOut(
    Map<dynamic, dynamic> row,
    String what,
  ) {
    final id = row['id'];
    _log.w(
      'NeoSync: leaving out a row that could not be read '
      '(${oneLine(id is String ? id : '?')}: $what)',
    );
    return (row: null, keptCopy: false);
  }

  /// [value] as a lower-case MD5 hex, or null when it is not one.
  static String? _hashOrNull(Object? value) =>
      value is String && _md5.hasMatch(value) ? value.toLowerCase() : null;

  /// Whether [path] is a relative path of safe names, separated by `/`.
  static bool _isSafePath(String path) =>
      path.isNotEmpty && path.split('/').every(isSafeFileName);

  // ── Writing ─────────────────────────────────────────────────────────────

  /// Uploads [bytes] to [path] at [place], from [baseRevision], with the
  /// fields today's sync sends, in its order.
  Future<NeoSyncAnswer> _upload({
    required NeoSyncPlaceRef place,
    required String path,
    required Uint8List bytes,
    required DateTime modified,
    required int baseRevision,
    String? gameName,
    String? gameHash,
    String? scope,
  }) async {
    final fields = <String, String>{
      'file_path': path,
      'type': place.scope,
      'game_name': gameName ?? '',
      'file_hash': md5.convert(bytes).toString(),
      'file_size': '${bytes.length}',
      'file_modified_at_timestamp': '${modified.millisecondsSinceEpoch}',
      if (place.system.isNotEmpty) 'system_id': place.system,
      'emulator_id': ?place.emulator,
      if (gameHash != null && gameHash.isNotEmpty) 'game_hash': gameHash,
      'is_state': '${place.kind == RemoteSaveKind.state}',
      if (scope != null && scope.isNotEmpty) 'scope': scope,
      'base_revision': '$baseRevision',
    };
    await _checkAccount();
    final answer = await _svc.uploadFile(
      fields: fields,
      bytes: bytes,
      filePath: path,
    );
    await _checkAccount();
    return answer;
  }

  /// What an upload's [answer] means.
  ///
  /// * 200 `written` (or, for an update, `unchanged`): written, with the
  ///   row's facts from its `metadata`, when that row is [baseId]'s (for an
  ///   update) and holds the bytes sent ([sent], their MD5). Otherwise the
  ///   bytes went to another row at the path, or the row holds others:
  ///   stale, with that row's facts, never written.
  /// * 200 `unchanged` for a create: the path held those bytes already, so
  ///   nothing was created: stale.
  /// * 200 `skipped_remote_newer`: the server kept its copy: stale.
  /// * A 200 without `result` or `revision`: a server failure, since this
  ///   server keeps revisions.
  /// * 409 `stale`: the row moved on (or, for a create, exists): stale, with
  ///   the row's facts from a fresh listing.
  /// * 409 `missing`: the row is gone.
  /// * 422: the bytes arrived damaged; the row is unchanged.
  Future<SaveWriteResult> _written(
    NeoSyncAnswer answer, {
    required NeoSyncPlaceRef place,
    required String sent,
    String? baseId,
  }) async {
    final creating = baseId == null;
    final json = answer.json is Map ? answer.json as Map : const {};
    final status = answer.statusCode;
    if (status == 200 || status == 201) {
      final result = json['result'];
      if (result is! String || json['revision'] is! int) {
        throw SaveTransportFailure(
          SaveTransportFailureReason.server,
          'NeoSync answered an upload without its result or revision',
          statusCode: status,
        );
      }
      final metadata = json['metadata'];
      final row = metadata is Map ? parseRow(metadata) : null;
      final facts = row?.facts ?? await _factsOfId(json['file_id'], place);
      final named = json['content_md5'];
      if ((result == 'written' || result == 'unchanged') &&
          ((baseId != null && facts.id != baseId) ||
              facts.hash != sent ||
              (named != null && _hashOrNull(named) != sent))) {
        _log.w(
          'NeoSync: an upload went to a row that is not its base, or that '
          'does not hold the bytes sent; reporting it as stale',
        );
        return SaveWriteStale(
          facts,
          wroteOver: baseId != null && facts.id != baseId && facts.hash == sent,
        );
      }
      return switch (result) {
        'written' => SaveWritten(facts),
        'unchanged' => creating ? SaveWriteStale(facts) : SaveWritten(facts),
        'skipped_remote_newer' => SaveWriteStale(facts),
        _ => throw SaveTransportFailure(
          SaveTransportFailureReason.server,
          'NeoSync answered an upload with an unknown result',
          statusCode: status,
        ),
      };
    }
    if (status == 409) {
      final reason = json['reason'];
      if (reason == 'missing') {
        if (!creating) return const SaveWriteMissing();
        throw SaveTransportFailure(
          SaveTransportFailureReason.server,
          'NeoSync called a new row missing',
          statusCode: status,
        );
      }
      if (reason == 'stale') {
        final current = json['current'];
        final id = current is Map ? current['file_id'] : null;
        if (id is! String || !_uuid.hasMatch(id)) {
          throw SaveTransportFailure(
            SaveTransportFailureReason.server,
            'NeoSync refused an upload as stale without naming the row',
            statusCode: status,
          );
        }
        final (row, whole) = await _rowFor(id, place, orAnywhere: true);
        if (row != null) return SaveWriteStale(row.facts);
        if (whole && !creating) return const SaveWriteMissing();
        throw SaveTransportFailure(
          SaveTransportFailureReason.stale,
          'NeoSync refused an upload as stale, and its row is not listed now',
          statusCode: status,
        );
      }
    }
    if (status == 422) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.damaged,
        'The upload reached NeoSync damaged',
        statusCode: status,
      );
    }
    throw _answered(answer, 'upload');
  }

  /// The facts of the row [id] names, from a fresh listing of [place] (or
  /// of the account, when it is not there).
  Future<RemoteSave> _factsOfId(Object? id, NeoSyncPlaceRef place) async {
    if (id is String && _uuid.hasMatch(id)) {
      final (row, _) = await _rowFor(id, place, orAnywhere: true);
      if (row != null) return row.facts;
    }
    throw const SaveTransportFailure(
      SaveTransportFailureReason.server,
      'NeoSync answered an upload without the row it wrote',
    );
  }

  // ── Failures ────────────────────────────────────────────────────────────

  /// Why a request about row [id], filed at [place], that did not succeed
  /// failed. A refusal with a status is asked about: NeoSync answers 400 for
  /// a row that is gone, so a fresh, complete listing of [place] without it
  /// makes it [SaveTransportFailureReason.notFound]; still listed, or a
  /// listing that can't tell, leaves a server failure. Only a row whose
  /// place is not known is looked for across the account. A refusal of the
  /// account or a full account is not asked about.
  Future<SaveTransportFailure> _refused(
    String id,
    NeoSyncPlaceRef? place, {
    required int? status,
    required bool network,
    required String message,
    required Object? detail,
  }) async {
    final said = detail is String ? ': ${redactSecrets(oneLine(detail))}' : '';
    if (status == null) {
      return SaveTransportFailure(
        network
            ? SaveTransportFailureReason.network
            : SaveTransportFailureReason.server,
        'NeoSync $message of $id failed${network ? ' (network)' : ''}',
      );
    }
    final failure = SaveTransportFailure(
      _reasonOf(status, said),
      'NeoSync $message of $id answered $status$said',
      statusCode: status,
    );
    if (failure.reason != SaveTransportFailureReason.server) return failure;
    final (row, whole) = await _rowFor(id, place);
    if (row == null && whole) {
      return SaveTransportFailure(
        SaveTransportFailureReason.notFound,
        'NeoSync row $id is gone',
        statusCode: status,
      );
    }
    return failure;
  }

  /// The failure an [answer] that was not what was asked for means.
  static SaveTransportFailure _answered(NeoSyncAnswer answer, String what) {
    final json = answer.json;
    final error = json is Map ? (json['error'] ?? json['message']) : null;
    final said = error is String ? ': ${redactSecrets(oneLine(error))}' : '';
    return SaveTransportFailure(
      _reasonOf(answer.statusCode, said),
      'NeoSync $what answered ${answer.statusCode}$said',
      statusCode: answer.statusCode,
    );
  }

  /// What a refusal with [status] and server message [said] means. A full
  /// account says so in its message (or answers 507).
  static SaveTransportFailureReason _reasonOf(int status, String said) {
    if (status == 401 || status == 403) return SaveTransportFailureReason.auth;
    if (status == 507 || said.toLowerCase().contains('quota')) {
      return SaveTransportFailureReason.quota;
    }
    return SaveTransportFailureReason.server;
  }

  /// Why [error], thrown by the service or the file system, failed a call.
  static SaveTransportFailure _failureOf(Object error) {
    if (error is SaveTransportFailure) return error;
    if (error is NeoSyncNoToken) {
      return const SaveTransportFailure(
        SaveTransportFailureReason.auth,
        'Signed out of NeoSync: no token to send',
      );
    }
    final message = redactSecrets(oneLine('$error'));
    if (error is FileSystemException) {
      return SaveTransportFailure(
        SaveTransportFailureReason.localFile,
        message,
      );
    }
    if (isNeoSyncNetworkError(error)) {
      return SaveTransportFailure(SaveTransportFailureReason.network, message);
    }
    if (error is FormatException || error is TypeError) {
      return SaveTransportFailure(SaveTransportFailureReason.server, message);
    }
    return SaveTransportFailure(SaveTransportFailureReason.other, message);
  }

  static SaveTransportFailure _unsure(String id) => SaveTransportFailure(
    SaveTransportFailureReason.server,
    'NeoSync row $id is not in an incomplete listing; it may still be there',
  );

  // ── The account ────────────────────────────────────────────────────────

  static const _signedOut = SaveTransportFailure(
    SaveTransportFailureReason.auth,
    'Signed out of NeoSync',
  );

  static const _connectionChanged = SaveTransportFailure(
    SaveTransportFailureReason.connectionChanged,
    'The NeoSync account changed; its ids belong to the old one',
  );

  /// Fails as [SaveTransportFailureReason.auth] when there is no token to
  /// send, so that no request goes out without one.
  Future<void> _checkToken() async {
    if (!await _svc.hasToken()) {
      throw const SaveTransportFailure(
        SaveTransportFailureReason.auth,
        'Signed out of NeoSync: no token to send',
      );
    }
  }

  /// Fails unless the account signed in now is the one this transport was
  /// made for.
  Future<void> _checkAccount() async {
    final SyncScope? now;
    try {
      now = await currentAccount();
    } catch (_) {
      throw const SaveTransportFailure(
        SaveTransportFailureReason.auth,
        'Could not tell which NeoSync account is signed in',
      );
    }
    if (now == null) throw _signedOut;
    if (!now.sameAs(account)) throw _connectionChanged;
  }

  // ── Small helpers ───────────────────────────────────────────────────────

  /// [game] as a place NeoSync files rows at, or null. An empty emulator is
  /// no emulator, as a listing gives it.
  static NeoSyncPlaceRef? _placeOf(RemoteGameRef game) {
    if (game is! NeoSyncPlaceRef ||
        !NeoSyncPlaceRef.scopes.contains(game.scope)) {
      return null;
    }
    final emulator = game.emulator;
    return emulator != null && emulator.isEmpty
        ? NeoSyncPlaceRef(game.scope, game.system)
        : game;
  }

  /// [save]'s place, when it has one NeoSync files rows at.
  static NeoSyncPlaceRef? _placeOfSave(RemoteSave save) {
    final game = save.game;
    return game == null ? null : _placeOf(game);
  }

  /// The `scope` today's sync sends for a row at [place]: `shared` for a
  /// shared memory card, `game` for a game's save or state, and none for a
  /// custom folder's file.
  static SaveTransportFailure _unsupported(RemoteGameRef? game) =>
      SaveTransportFailure(
        SaveTransportFailureReason.other,
        'NeoSync files saves at a place; it has no use for $game',
      );

  /// [save]'s id, when it is a uuid; anything else is never sent.
  static String _idOf(RemoteSave save) {
    if (!_uuid.hasMatch(save.id)) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.other,
        'Not a NeoSync id: ${oneLine(save.id)}',
      );
    }
    return save.id;
  }

  static int? _intOrNull(Object? value) => value is int ? value : null;

  static RemoteSave _withFacts(
    RemoteSave save, {
    required String? hash,
    required int? revision,
  }) => RemoteSave(
    id: save.id,
    kind: save.kind,
    name: save.name,
    size: save.size,
    serverTime: save.serverTime,
    hash: hash,
    revision: revision,
    device: save.device,
    deviceName: save.deviceName,
    pathHint: save.pathHint,
    game: save.game,
    location: save.location,
  );
}

/// One row of a NeoSync listing: its facts, and what NeoSync keeps of its
/// game, which an update sends again.
@visibleForTesting
class NeoSyncRow {
  const NeoSyncRow(this.facts, {this.gameName, this.gameHash});

  final RemoteSave facts;
  final String? gameName;
  final String? gameHash;
}
