import 'dart:async';
import 'dart:io';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../models/romm_asset.dart';
import '../../services/logger_service.dart';
import '../../services/romm_service.dart';
import '../../utils/bounded_body.dart';
import '../../utils/kept_save_copy.dart';
import '../../utils/log_redaction.dart';
import '../../utils/safe_path.dart';
import 'save_transport.dart';

/// [SaveTransport] over a RomM server's `/api/saves` and `/api/states`, as
/// [RommService] reaches them.
///
/// It moves saves the way today's RomM sync does (`RomMSyncProvider` in
/// `lib/sync/providers/romm_provider.dart`): a save is created in the
/// [saveSlot] slot under the [assetLabel] emulator label, a state under the
/// label alone, and an existing row is replaced with a `PUT`, never a second
/// `POST`.
///
/// What RomM gives, and what it lacks:
///
/// * **No revisions and no stale check.** RomM writes over whatever a row
///   holds, so every write and delete lists that kind for the game again
///   just before it acts, and compares ([RemoteSave.movedOnFrom]).
/// * **Hashes for saves only.** `/api/states` has no `content_hash`.
/// * **Dated versions.** RomM time-tags a slotted save
///   (`<name> [YYYY-MM-DD_HH-MM-SS].<ext>`), so one save can have several
///   rows. [RemoteSave.name] drops the tag, and every row is listed with the
///   same name: choosing one is the engine's job.
/// * **Strict listings.** Listings come from [RommService.listSavesStrict]
///   and friends, which fail rather than answer short. A kind is incomplete
///   only when rows were left out here for unsafe names; a kept copy of a
///   save is left out at no cost.
/// * **One connection.** Ids mean something only on the server and account
///   they came from, so the transport belongs to the connection
///   ([RommService.session]) it was made on. Once that changes, every call
///   fails as [SaveTransportFailureReason.connectionChanged] before sending
///   anything, and a call under way stops before its write.
/// * **Uploads name this device,** downloads don't ([RommService.deviceId]).
///   A save matters more than its label, so a device RomM can't register,
///   refuses or no longer knows never fails an upload ([_sendAsDevice]). A
///   listing doesn't say who wrote a row, so [RemoteSave.device] is null.
/// * **Bounded fetches.** RomM names no version or size with the bytes it
///   sends, so a fetch reads no more of a body than the size the listing
///   gave, and never more than [maxFetchBytes].
class RommSaveTransport implements SaveTransport {
  RommSaveTransport(this._svc, {this.maxFetchBytes = defaultMaxFetchBytes})
    : _session = _svc.session;

  final RommService _svc;

  /// The most bytes a fetch reads of one row, however large RomM lists it.
  final int maxFetchBytes;

  /// The connection this transport's ids belong to.
  final int _session;

  static final _log = LoggerService.instance;

  /// The `emulator` sent with every create, as today's RomM sync sends it.
  /// It must be the same on every device: RomM stores the file under it.
  static const String assetLabel = 'neostation';

  /// The `slot` sent with every save created, as today's RomM sync sends it:
  /// the one slot-aware RomM clients pair on. States have no slot.
  static const String saveSlot = 'autosave';

  /// RomM's time tag on a slotted save's name, with the milliseconds RomM 5.5
  /// adds.
  ///
  /// The same pattern as `RomMSyncProvider.localNameForAsset`, which this
  /// engine may not call; a test holds the two to the same answers.
  static final RegExp _datetimeTag = RegExp(
    r' \[\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(?:-\d{3})?\]',
  );

  @override
  SaveTransportCapabilities get capabilities => const SaveTransportCapabilities(
    needsLinking: true,
    hasQuota: false,
    canDelete: true,
    hasRevisions: false,
    hasStateHashes: false,
    knowsGames: true,
    listsKindsApart: true,
    deletesCheckedLikeWrites: true,
  );

  /// Lists [game]'s saves and states, apart.
  ///
  /// RomM lists a game it no longer has (deleted from its database) as
  /// `200 []`, just as it lists a game with nothing saved. So when nothing
  /// came back, RomM is asked for the game itself: its own 404 fails the
  /// listing as [SaveTransportFailureReason.notFound] (the link is stale,
  /// which is not "no saves"), and any other failure fails the listing.
  /// RomM answers that request with the game's whole record, larger than a
  /// listing, so a game with nothing on the server costs one such request on
  /// every listing.
  @override
  Future<RemoteListing> listGame(RemoteGameRef game) async {
    final romId = _romIdOf(game);
    if (romId == null) throw _unsupported(game);
    _checkConnection();
    final complete = <RemoteSaveKind>{};
    final failures = <RemoteSaveKind, SaveTransportFailure>{};
    var anyRows = false;

    // Saves and states apart, as today's sync keeps them: a states error
    // must not stop the saves.
    Future<List<RemoteSave>> read(RemoteSaveKind kind) async {
      try {
        final assets = await _rowsNow(romId, kind);
        if (assets.isNotEmpty) anyRows = true;
        final (rows, whole) = _shown(assets, (_) => game);
        if (whole) complete.add(kind);
        return rows;
      } catch (e) {
        failures[kind] = _failure(e);
        return const [];
      }
    }

    final parts = await Future.wait([
      read(RemoteSaveKind.save),
      read(RemoteSaveKind.state),
    ]);
    _checkConnection();
    if (failures.length == 2) throw mostActionable(failures.values);
    if (!anyRows) await _confirmGame(romId);
    return RemoteListing(
      [...parts[0], ...parts[1]],
      complete: complete,
      failures: failures,
    );
  }

  @override
  Future<RemoteListing> listAllSaves() async {
    _checkConnection();
    try {
      final assets = await _svc.listAllSavesStrict();
      _checkConnection();
      final (rows, whole) = _shown(
        assets,
        (a) => a.romId == null ? null : RommGameRef(a.romId!),
      );
      return RemoteListing(rows, complete: {if (whole) RemoteSaveKind.save});
    } catch (e) {
      throw _failure(e);
    }
  }

  /// Fetches [save]'s bytes: from its download path when it has one, else,
  /// for a save, from RomM's `/content` route. The facts are [save]'s own:
  /// RomM names no version on a download.
  ///
  /// So once the bytes are in, that kind is listed again for [save]'s game:
  /// a row that moved on from [save] (or went) since fails as
  /// [SaveTransportFailureReason.stale], since the bytes may be a later
  /// version's, even one of the same size. A write between the download and
  /// that listing moves the row on, so bytes given back belong to [save].
  /// Only bytes short of an unchanged row, or past it, are
  /// [SaveTransportFailureReason.damaged]. A row with no game (a library
  /// listing's row RomM filed under none) can't be listed again; its size is
  /// still checked.
  ///
  /// No body is read past the smaller of [save]'s size and [maxFetchBytes]:
  /// RomM sending more than it listed can't make the app hold the rest. A
  /// body larger than that is judged as a short one is, with nothing of it
  /// kept: the kind is listed again, so a row that moved on or went is
  /// [SaveTransportFailureReason.stale], and an unchanged one (or one with
  /// no game) [SaveTransportFailureReason.damaged].
  ///
  /// A 404 is asked about: when the row is gone from a fresh listing it is
  /// [SaveTransportFailureReason.notFound]; when RomM still lists it, the 404
  /// says nothing about the row (a proxy, a file missing behind it), and is
  /// a server failure.
  @override
  Future<RemoteFetch> fetch(RemoteSave save) async {
    _checkConnection();
    final location = save.location;
    final limit = min(save.size, maxFetchBytes);
    // Stays null for a body larger than [limit], which is not read past it.
    Uint8List? bytes;
    try {
      if (location != null && location.isNotEmpty) {
        bytes = await _svc.downloadAssetByPathWithin(location, maxBytes: limit);
      } else if (save.kind == RemoteSaveKind.save) {
        bytes = await _svc.downloadSaveContentWithin(
          _assetIdOf(save),
          maxBytes: limit,
        );
      } else {
        // Only saves have the `/content` route: a state RomM lists without a
        // download path cannot be read, which is RomM's data, not a retry.
        throw SaveTransportFailure(
          SaveTransportFailureReason.server,
          'RomM listed state ${save.id} (${save.name}) with no download path',
        );
      }
    } on BodyTooLargeException {
      // Judged below, once the row has been listed again.
    } catch (e) {
      throw await _askedAbout404(save, _failure(e));
    }
    _checkConnection();
    final game = save.game;
    final romId = game == null ? null : _romIdOf(game);
    if (romId != null) {
      final List<RommAsset> rows;
      try {
        rows = await _rowsNow(romId, save.kind);
      } catch (e) {
        throw _failure(e);
      }
      final row = _withId(rows, _assetIdOf(save));
      if (row == null || _factsOf(row, game).movedOnFrom(save)) {
        throw SaveTransportFailure(
          SaveTransportFailureReason.stale,
          'RomM ${save.kind.name} ${save.id} '
          '${row == null ? 'went' : 'moved on'} since it was listed',
        );
      }
    }
    if (bytes == null) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.damaged,
        'RomM ${save.kind.name} ${save.id}: sent more than $limit bytes, '
        'listed ${save.size}',
      );
    }
    if (bytes.length != save.size) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.damaged,
        'RomM ${save.kind.name} ${save.id}: fetched ${bytes.length} bytes, '
        'listed ${save.size}',
      );
    }
    return RemoteFetch(bytes, save);
  }

  /// Creates [file] for [game] when RomM holds no row of [kind] with its name.
  ///
  /// RomM would not refuse: a state `POST` over an existing name replaces
  /// that row in place, and a save `POST` adds another dated version. So
  /// that kind is listed for the game first, and a row with the name (the
  /// newest, among dated versions) answers [SaveWriteStale] with nothing
  /// written. Rows left out of listings for their names can't share the
  /// name: leaving them out keys on what the name holds, which the tag
  /// doesn't change.
  ///
  /// That leaves a window from the listing until RomM has taken the whole
  /// file, which for a large state over a slow link can be minutes: a row of
  /// the name created by another device meanwhile is written over (a state)
  /// or gains a dated version beside it (a save), unseen. Nothing on RomM's
  /// side can close it.
  @override
  Future<SaveWriteResult> create(
    RemoteGameRef game,
    RemoteSaveKind kind,
    File file, {
    String? pathHint,
    SaveCreateMetadata? metadata,
  }) async {
    final romId = _romIdOf(game);
    if (romId == null) return SaveWriteFailed(_unsupported(game));
    try {
      final device = await _device();
      final name = p.basename(file.path);
      RommAsset? existing;
      for (final asset in await _rowsNow(romId, kind)) {
        if (_localName(asset) != name) continue;
        if (existing == null || _newer(asset, existing)) existing = asset;
      }
      if (existing != null) return SaveWriteStale(_factsOf(existing, game));
      final asset = await _sendAsDevice(
        device,
        (deviceId) => kind == RemoteSaveKind.state
            ? _svc.uploadState(
                romId,
                file,
                emulator: assetLabel,
                deviceId: deviceId,
              )
            : _svc.uploadSave(
                romId,
                file,
                emulator: assetLabel,
                slot: saveSlot,
                deviceId: deviceId,
              ),
      );
      return SaveWritten(_factsOf(asset, game));
    } catch (e) {
      return SaveWriteFailed(_failure(e));
    }
  }

  /// Writes [file] over [base]'s row when RomM still holds it as [base] says.
  ///
  /// RomM's `PUT` has no stale check of its own, so that kind is listed for
  /// the game first: a row that is gone answers [SaveWriteMissing], one that
  /// moved on ([RemoteSave.movedOnFrom]) answers [SaveWriteStale] with its
  /// current facts, and only an unchanged row is written.
  ///
  /// That leaves a window from the listing until RomM has taken the whole
  /// file, which for a large state over a slow link can be minutes: another
  /// device writing the row meanwhile is overwritten unseen, as it is today.
  /// Nothing on RomM's side can close it. A row deleted inside the window
  /// answers the `PUT` with RomM's 404, which is [SaveWriteMissing] too.
  ///
  /// A [base] with no game can't be listed again, so it is not written.
  @override
  Future<SaveWriteResult> update(RemoteSave base, File file) async {
    final game = base.game;
    final romId = game == null ? null : _romIdOf(game);
    if (romId == null) return SaveWriteFailed(_unsupported(game));
    try {
      final assetId = _assetIdOf(base);
      final device = await _device();
      final row = _withId(await _rowsNow(romId, base.kind), assetId);
      if (row == null) return const SaveWriteMissing();
      final current = _factsOf(row, game!);
      if (current.movedOnFrom(base)) return SaveWriteStale(current);
      try {
        final written = await _sendAsDevice(
          device,
          (deviceId) => base.kind == RemoteSaveKind.state
              ? _svc.updateState(assetId, file, deviceId: deviceId)
              : _svc.updateSave(assetId, file, deviceId: deviceId),
        );
        return SaveWritten(_factsOf(written, game));
      } catch (e) {
        final failure = _failure(e);
        if (failure.reason == SaveTransportFailureReason.notFound) {
          return const SaveWriteMissing();
        }
        return SaveWriteFailed(failure);
      }
    } catch (e) {
      return SaveWriteFailed(_failure(e));
    }
  }

  /// Deletes [save]'s row when RomM still holds it as [save] says, in a
  /// request of its own: RomM stops a batch at the first id it doesn't hold.
  ///
  /// As with [update], that kind is listed for the game first: a row that is
  /// gone answers [SaveDeleteMissing] and one that moved on
  /// [SaveDeleteStale], with nothing sent. The same window stays open, one
  /// request wide: a write by another device in it is deleted with the row.
  /// A 404 for the delete is asked about as [fetch] asks: gone from a fresh
  /// listing is [SaveDeleteMissing], still listed a server failure.
  @override
  Future<SaveDeleteResult> delete(RemoteSave save) async {
    final game = save.game;
    final romId = game == null ? null : _romIdOf(game);
    if (romId == null) return SaveDeleteFailed(_unsupported(game));
    try {
      final assetId = _assetIdOf(save);
      final row = _withId(await _rowsNow(romId, save.kind), assetId);
      if (row == null) return const SaveDeleteMissing();
      final current = _factsOf(row, game!);
      if (current.movedOnFrom(save)) return SaveDeleteStale(current);
      _checkConnection();
      try {
        if (save.kind == RemoteSaveKind.state) {
          await _svc.deleteStates([assetId]);
        } else {
          await _svc.deleteSaves([assetId]);
        }
        return const SaveDeleted();
      } catch (e) {
        final failure = await _askedAbout404(save, _failure(e));
        if (failure.reason == SaveTransportFailureReason.notFound) {
          return const SaveDeleteMissing();
        }
        return SaveDeleteFailed(failure);
      }
    } catch (e) {
      return SaveDeleteFailed(_failure(e));
    }
  }

  /// Why [error], thrown by [RommService] or the file system, failed a call.
  ///
  /// A 404 is [SaveTransportFailureReason.notFound] only when RomM's own JSON
  /// error says so ([RommException.rommErrorBody]): a reverse proxy in front
  /// of a restarting RomM answers 404 too, and that says nothing about the
  /// row. RomM's delete and raw download never read their error bodies, so
  /// their 404s are asked about instead (see [fetch]). A 404 for the device
  /// an upload named ([RommException.unknownDevice]) is a server failure.
  static SaveTransportFailure failureOf(Object error) {
    if (error is SaveTransportFailure) return error;
    if (error is RommException) {
      final answered = error.serverResponse;
      final message = answered == null
          ? '$error'
          : '$error; answered $answered';
      final status = error.statusCode;
      SaveTransportFailure withReason(SaveTransportFailureReason reason) =>
          SaveTransportFailure(reason, message, statusCode: status);
      if (status == 401 ||
          status == 403 ||
          error.kind == RommFailure.invalidCredentials ||
          error.kind == RommFailure.invalidApiKey) {
        return withReason(SaveTransportFailureReason.auth);
      }
      if (status == 404 && error.rommErrorBody && !error.unknownDevice) {
        return withReason(SaveTransportFailureReason.notFound);
      }
      if (status != null ||
          error.kind == RommFailure.notRomm ||
          error.kind == RommFailure.serverError ||
          error.kind == RommFailure.unexpectedStatus) {
        return withReason(SaveTransportFailureReason.server);
      }
      return switch (error.kind) {
        RommFailure.timeout ||
        RommFailure.unreachable ||
        RommFailure.tls => withReason(SaveTransportFailureReason.network),
        _ => withReason(SaveTransportFailureReason.other),
      };
    }
    final message = '$error';
    if (error is FileSystemException) {
      return SaveTransportFailure(
        SaveTransportFailureReason.localFile,
        message,
      );
    }
    if (error is TimeoutException ||
        error is SocketException ||
        error is HandshakeException ||
        error is http.ClientException) {
      return SaveTransportFailure(SaveTransportFailureReason.network, message);
    }
    if (error is FormatException || error is TypeError) {
      // An answer that wasn't the JSON RomM sends.
      return SaveTransportFailure(SaveTransportFailureReason.server, message);
    }
    return SaveTransportFailure(SaveTransportFailureReason.other, message);
  }

  /// [failureOf] [error], unless the connection has changed since this
  /// transport was made: then whatever failed, it is that.
  SaveTransportFailure _failure(Object error) =>
      _svc.session == _session ? failureOf(error) : _connectionChanged;

  static const _connectionChanged = SaveTransportFailure(
    SaveTransportFailureReason.connectionChanged,
    'The RomM connection changed; its ids belong to the old one',
  );

  void _checkConnection() {
    if (_svc.session != _session) throw _connectionChanged;
  }

  /// This install's RomM device id, or null for none, as when RomM can't be
  /// reached to register it. Asked before the listing a write is checked
  /// with: registering must not widen the window between the two.
  Future<String?> _device() async {
    _checkConnection();
    String? id;
    try {
      id = await _svc.deviceId();
    } catch (e) {
      // What keeps RomM from answering will fail the upload itself.
      _log.w(
        'RomM: uploading without a device: '
        '${e is RommException ? e.kind.name : e.runtimeType}',
      );
    }
    _checkConnection();
    return id;
  }

  /// Whether an upload was refused with and without a device alike: later
  /// refusals aren't about the device either, and each costs a sign-in.
  bool _refusesAnyway = false;

  /// Uploads with [send], under [device] when there is one.
  ///
  /// RomM answers 403 to a device id it doesn't take from this account, and
  /// 404 to one it doesn't know (the player deleted the device there), as it
  /// does for a save or game that is gone. So after either the file is sent
  /// once more without an id, at once, and only that answer is about the save:
  /// no failure that leaves here is about the device.
  Future<RommAsset> _sendAsDevice(
    String? device,
    Future<RommAsset> Function(String? deviceId) send,
  ) async {
    _checkConnection();
    if (device == null) return send(null);
    final bool refused;
    try {
      return await send(device);
    } on RommException catch (e) {
      refused = e.statusCode == 403;
      if (refused && _refusesAnyway) rethrow;
      if (!refused && !(e.statusCode == 404 && e.rommErrorBody)) rethrow;
      _checkConnection();
      if (e.unknownDevice) _svc.forgetDeviceId(device);
    }
    final RommAsset asset;
    try {
      asset = await send(null);
    } on RommException catch (e) {
      if (refused && e.statusCode == 403) _refusesAnyway = true;
      rethrow;
    }
    // It went through without the id, so the id was what RomM didn't take.
    if (_svc.session == _session) {
      refused ? _svc.dropDeviceId() : _svc.forgetDeviceId(device);
    }
    return asset;
  }

  /// The name of the NeoStation device that wrote [save], ready to show, for
  /// the question at a launch. Null when that can't be told: [save] is a
  /// state, RomM holds another version by now, this device or several wrote
  /// it, or there is no answer within [limit].
  ///
  /// It costs two requests, so ask only when the name is about to show. The
  /// name is personal: never log it.
  Future<String?> writerName(RemoteSave save, {required Duration limit}) async {
    final id = int.tryParse(save.id);
    if (save.kind != RemoteSaveKind.save || id == null) return null;
    if (_svc.session != _session) return null;
    final writer = await _svc.saveWriter(id, limit: limit);
    if (writer == null || _svc.session != _session) return null;
    final now = _factsOf(writer.save, save.game);
    return now.movedOnFrom(save) ? null : writer.device;
  }

  /// Fails unless RomM has the game [romId]: its own 404 as
  /// [SaveTransportFailureReason.notFound], anything else as it maps.
  Future<void> _confirmGame(int romId) async {
    try {
      await _svc.getRom(romId);
    } catch (e) {
      throw _failure(e);
    }
    _checkConnection();
  }

  /// [failure], or, for a 404, what a fresh listing says of [save]'s row:
  /// gone is [SaveTransportFailureReason.notFound]; still there (or no
  /// answer) leaves [failure].
  Future<SaveTransportFailure> _askedAbout404(
    RemoteSave save,
    SaveTransportFailure failure,
  ) async {
    if (failure.statusCode != 404) return failure;
    final game = save.game;
    final romId = game == null ? null : _romIdOf(game);
    final assetId = int.tryParse(save.id);
    if (romId == null || assetId == null) return failure;
    try {
      final rows = await _rowsNow(romId, save.kind);
      if (_withId(rows, assetId) != null) return failure;
      return SaveTransportFailure(
        SaveTransportFailureReason.notFound,
        'RomM ${save.kind.name} ${save.id} is gone',
        statusCode: 404,
      );
    } catch (e) {
      return _svc.session == _session ? failure : _connectionChanged;
    }
  }

  /// The rows of [kind] RomM holds for [romId] now, read strictly, on this
  /// transport's connection.
  Future<List<RommAsset>> _rowsNow(int romId, RemoteSaveKind kind) async {
    _checkConnection();
    final rows = kind == RemoteSaveKind.state
        ? await _svc.listStatesStrict(romId: romId)
        : await _svc.listSavesStrict(romId: romId);
    _checkConnection();
    return rows;
  }

  /// The facts of [assets] a caller may see, filed under [gameOf] each, and
  /// whether that is all of them.
  ///
  /// Left out, as today's sync leaves them out (`syncableRemote`): a name that
  /// is not one safe file name, and a kept copy of a save, judged on both
  /// RomM's name and the name it becomes here, since dropping the tag can
  /// make either. An unsafe name makes the kind incomplete: that row may be
  /// a save. A kept copy doesn't: it is never a save, so leaving it out hides
  /// nothing the engine looks for (NEO-343).
  (List<RemoteSave>, bool) _shown(
    List<RommAsset> assets,
    RemoteGameRef? Function(RommAsset) gameOf,
  ) {
    final shown = <RemoteSave>[];
    var whole = true;
    for (final asset in assets) {
      final name = _localName(asset);
      if (!isSafeFileName(asset.fileName) || !isSafeFileName(name)) {
        _log.w('RomM: leaving out unsafe name ${oneLine(asset.fileName)}');
        whole = false;
        continue;
      }
      if (isKeptCopyPath(asset.fileName) || isKeptCopyPath(name)) {
        _log.i('RomM: leaving out kept copy ${asset.fileName}');
        continue;
      }
      shown.add(_factsOf(asset, gameOf(asset)));
    }
    return (shown, whole);
  }

  /// [game]'s RomM ROM id, or null for a reference RomM has no use for.
  static int? _romIdOf(RemoteGameRef game) =>
      game is RommGameRef ? game.romId : null;

  static SaveTransportFailure _unsupported(RemoteGameRef? game) =>
      SaveTransportFailure(
        SaveTransportFailureReason.other,
        'RomM files saves under a game; it has no use for $game',
      );

  static int _assetIdOf(RemoteSave save) {
    final id = int.tryParse(save.id);
    if (id == null) {
      throw SaveTransportFailure(
        SaveTransportFailureReason.other,
        'Not a RomM ${save.kind.name} id: ${save.id}',
      );
    }
    return id;
  }

  static RommAsset? _withId(List<RommAsset> rows, int id) {
    for (final asset in rows) {
      if (asset.id == id) return asset;
    }
    return null;
  }

  /// Whether [a] is newer than [b]: later on RomM's clock, then the higher id.
  static bool _newer(RommAsset a, RommAsset b) =>
      a.updatedAtMs > b.updatedAtMs ||
      (a.updatedAtMs == b.updatedAtMs && a.id > b.id);

  /// [asset]'s name as this device writes it: a save without RomM's time tag.
  static String _localName(RommAsset asset) => asset.isState
      ? asset.fileName
      : asset.fileName.replaceAll(_datetimeTag, '');

  /// The facts of [asset], filed under [game].
  static RemoteSave _factsOf(RommAsset asset, RemoteGameRef? game) =>
      RemoteSave(
        id: '${asset.id}',
        kind: asset.isState ? RemoteSaveKind.state : RemoteSaveKind.save,
        name: _localName(asset),
        size: asset.fileSizeBytes,
        serverTime: asset.updatedAt,
        // `content_hash` is a save's; a state never has a real one.
        hash: asset.isState ? null : asset.contentHash,
        game: game,
        location: asset.downloadPath,
      );
}
