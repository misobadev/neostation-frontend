import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/utils/bounded_body.dart';

/// A [RommService] call [FakeRommService.failNext] can make fail.
enum RommCall {
  listSaves,
  listStates,
  listAllSaves,
  uploadSave,
  uploadState,
  updateSave,
  updateState,
  downloadAssetByPath,
  downloadSaveContent,
  deleteSaves,
  deleteStates,
  getRom,
}

/// One `POST /api/saves` or `/api/states` the fake received.
class RommUploadCall {
  const RommUploadCall({
    required this.romId,
    required this.fileName,
    required this.isState,
    this.emulator,
    this.slot,
    this.deviceId,
  });

  final int romId;

  /// The uploaded file's own name, before any time tag.
  final String fileName;
  final bool isState;
  final String? emulator;
  final String? slot;
  final String? deviceId;
}

/// An in-memory RomM server behind [RommService]'s save and state calls,
/// shared by every test that needs one.
///
/// It models what the sync code relies on, as RomM 5.x does it:
///
/// * **`content_hash` on saves only.** RomM computes an MD5 over a stored save
///   and re-computes it on `PUT`; `/api/states` has no such field.
/// * **`updated_at` moves on every write**, by one second per write from a
///   fixed start, so tests can tell writes apart.
/// * **Slotted saves are time-tagged.** A save uploaded with a `slot` is
///   renamed `<name> [YYYY-MM-DD_HH-MM-SS].<ext>`, so two uploads of one save
///   make two dated rows. States never carry a slot or a tag.
/// * **A `POST` over an existing `(rom_id, file_name)` overwrites** that row in
///   place (same id), as `overwrite=true` does.
/// * **A game it doesn't have** lists no saves and no states (`200 []`, as
///   RomM 5.3.1 answers for a deleted ROM); `GET /api/roms/{id}` and an
///   upload under it answer RomM's JSON 404.
/// * **404s.** A `PUT` or a `/content` download for an id RomM doesn't hold
///   answers RomM's JSON 404 (`rommErrorBody`). A batch
///   delete answers 404 when any id is not the user's, and stops there, and a
///   raw download of a path it no longer has answers 404 too; the service
///   reads neither body, so the flag stays unset there, as in the real one.
/// * **Other apps' snapshots (RomM 5.5).** A row given a `channelId` and no
///   slot is one. A `PUT` to it answers RomM's JSON 409 and changes nothing;
///   so does a delete batch holding one, whole. A row in a slot can have a
///   channel too and is written and deleted as ever, unless a snapshot holds
///   it ([heldSaves]). Checked on RomM 5.5.1.
/// * **Strict listings only.** It answers the strict listings the save sync
///   engine reads ([RommService.listSavesStrict] and friends); the lenient
///   ones throw, so a caller that reached for them is caught.
class FakeRommService extends RommService {
  FakeRommService({DateTime? start})
    : _clock = start ?? DateTime.utc(2026, 1, 1, 12);

  /// The games (ROM ids) the server has. Seeding a row adds its game.
  final Set<int> roms = {};

  /// Adds the game [romId], with nothing saved yet.
  void addRom(int romId) => roms.add(romId);

  /// Runs once, just after the next listing has been read: another client
  /// acting between a caller's check and its write.
  void Function()? afterNextListing;

  /// Runs once, just after the next download has been read.
  void Function()? afterNextDownload;

  void _downloaded() {
    final hook = afterNextDownload;
    afterNextDownload = null;
    hook?.call();
  }

  /// Saves by game, in creation order.
  final Map<int, List<RommAsset>> savesByRom = {};

  /// States by game, in creation order.
  final Map<int, List<RommAsset>> statesByRom = {};

  /// The bytes behind each download path.
  final Map<String, List<int>> contentByPath = {};

  /// The bytes of each save by id, for the `/content` route.
  final Map<int, List<int>> saveContentById = {};

  /// Every upload received, in order.
  final List<RommUploadCall> uploads = [];

  /// Every `PUT`: (isState, id).
  final List<({bool isState, int id})> updates = [];

  /// Every delete batch: (isState, ids).
  final List<({bool isState, List<int> ids})> deletes = [];

  /// Every listing call, by name.
  final List<RommCall> listings = [];

  /// Every download: the path or `content:<id>`.
  final List<String> downloads = [];

  /// The most bytes each download in [downloads] was told to read, or null
  /// for one with no limit.
  final List<int?> downloadLimits = [];

  final Map<RommCall, List<Object>> _failures = {};

  int _nextSaveId = 1;
  int _nextStateId = 1;
  DateTime _clock;

  /// RomM's plain-file hash: `hashlib.md5` over the bytes as stored.
  static String hashOf(List<int> bytes) => md5.convert(bytes).toString();

  /// The server's clock, as the last write left it.
  DateTime get now => _clock;

  DateTime _tick() => _clock = _clock.add(const Duration(seconds: 1));

  /// Makes the next [call] throw [error] instead of answering. An [error]
  /// that is an `Object Function()` is called then, and what it returns is
  /// thrown: something that happens while the request is under way.
  void failNext(RommCall call, Object error) =>
      (_failures[call] ??= []).add(error);

  void _maybeFail(RommCall call) {
    final queued = _failures[call];
    if (queued == null || queued.isEmpty) return;
    final error = queued.removeAt(0);
    throw error is Object Function() ? error() : error;
  }

  /// RomM's own JSON 404, as a request for something it doesn't hold answers.
  static RommException notFound([String what = 'Asset']) => RommException(
    '$what not found',
    statusCode: 404,
    kind: RommFailure.serverError,
    rommErrorBody: true,
  );

  /// RomM 5.5's own JSON 409 for changing a row one of its snapshots holds.
  static RommException heldBySnapshot() => RommException(
    'Update failed (409)',
    statusCode: 409,
    kind: RommFailure.serverError,
    rommErrorBody: true,
    heldBySnapshot: true,
  );

  /// The saves in a slot that a snapshot holds: refused as another app's
  /// snapshots are.
  final Set<int> heldSaves = {};

  /// Whether another app that names no emulator has pushed a snapshot of the
  /// games here: RomM then makes each new save in a slot a snapshot itself,
  /// and holds it ([heldSaves]).
  bool holdsNewSaves = false;

  bool _isHeld(RommAsset row) =>
      row.isOtherAppSnapshot || !row.isState && heldSaves.contains(row.id);

  /// RomM's datetime tag for a slotted save, from [at].
  static String tagged(String fileName, DateTime at) {
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp =
        '${at.year}-${two(at.month)}-${two(at.day)}_'
        '${two(at.hour)}-${two(at.minute)}-${two(at.second)}';
    final ext = p.extension(fileName);
    final stem = fileName.substring(0, fileName.length - ext.length);
    return '$stem [$stamp]$ext';
  }

  /// Plants a save as if another client had uploaded it, under exactly
  /// [fileName]. [contentHash] defaults to what RomM computes; pass null for a
  /// row from before RomM's backfill. [withDownloadPath] false leaves only
  /// the `/content` route.
  RommAsset seedSave(
    int romId,
    String fileName,
    List<int> bytes, {
    DateTime? updatedAt,
    String? slot,
    String? channelId,
    String? emulator,
    String? contentHash = '',
    bool withDownloadPath = true,
  }) {
    final id = _nextSaveId++;
    final path = '/api/raw/assets/saves/$romId/$id/$fileName';
    final asset = RommAsset(
      id: id,
      romId: romId,
      fileName: fileName,
      fileSizeBytes: bytes.length,
      isState: false,
      createdAt: updatedAt ?? _tick(),
      updatedAt: updatedAt ?? _clock,
      slot: slot,
      channelId: channelId,
      emulator: emulator,
      contentHash: contentHash == '' ? hashOf(bytes) : contentHash,
      downloadPath: withDownloadPath ? path : null,
    );
    if (withDownloadPath) contentByPath[path] = List.of(bytes);
    saveContentById[id] = List.of(bytes);
    roms.add(romId);
    (savesByRom[romId] ??= []).add(asset);
    return asset;
  }

  /// Plants a state. A real `/api/states` row never has a `content_hash`;
  /// [contentHash] exists only to prove a caller ignores one.
  RommAsset seedState(
    int romId,
    String fileName,
    List<int> bytes, {
    DateTime? updatedAt,
    String? channelId,
    String? emulator,
    String? contentHash,
    bool withDownloadPath = true,
  }) {
    final id = _nextStateId++;
    final path = '/api/raw/assets/states/$romId/$id/$fileName';
    final asset = RommAsset(
      id: id,
      romId: romId,
      fileName: fileName,
      fileSizeBytes: bytes.length,
      isState: true,
      createdAt: updatedAt ?? _tick(),
      updatedAt: updatedAt ?? _clock,
      channelId: channelId,
      emulator: emulator,
      contentHash: contentHash,
      downloadPath: withDownloadPath ? path : null,
    );
    if (withDownloadPath) contentByPath[path] = List.of(bytes);
    roms.add(romId);
    (statesByRom[romId] ??= []).add(asset);
    return asset;
  }

  /// Replaces the row with [id] by [change] of it, as another client or the
  /// server itself might, without touching its bytes.
  void alter(
    int id, {
    required bool isState,
    required RommAsset Function(RommAsset old) change,
  }) {
    final byRom = isState ? statesByRom : savesByRom;
    for (final rows in byRom.values) {
      final i = rows.indexWhere((a) => a.id == id);
      if (i < 0) continue;
      rows[i] = change(rows[i]);
      return;
    }
    throw StateError('no ${isState ? 'state' : 'save'} $id');
  }

  /// Removes the row with [id], and its bytes, as another client's delete
  /// would.
  void remove(int id, {required bool isState}) {
    final gone = find(id, isState: isState);
    if (gone == null) return;
    final byRom = isState ? statesByRom : savesByRom;
    for (final rows in byRom.values) {
      rows.removeWhere((a) => a.id == id);
    }
    if (gone.downloadPath != null) contentByPath.remove(gone.downloadPath);
    if (!isState) saveContentById.remove(id);
  }

  /// The row with [id], or null.
  RommAsset? find(int id, {required bool isState}) {
    final byRom = isState ? statesByRom : savesByRom;
    for (final rows in byRom.values) {
      for (final a in rows) {
        if (a.id == id) return a;
      }
    }
    return null;
  }

  @override
  bool get playtimeSyncAvailable => false;

  @override
  Future<List<RommAsset>> listSavesStrict({required int romId}) async =>
      _listing(
        RommCall.listSaves,
        () => List.of(savesByRom[romId] ?? const []),
      );

  @override
  Future<List<RommAsset>> listStatesStrict({required int romId}) async =>
      _listing(
        RommCall.listStates,
        () => List.of(statesByRom[romId] ?? const []),
      );

  @override
  Future<List<RommAsset>> listAllSavesStrict() async => _listing(
    RommCall.listAllSaves,
    () => [for (final rows in savesByRom.values) ...rows],
  );

  List<RommAsset> _listing(RommCall call, List<RommAsset> Function() read) {
    listings.add(call);
    _maybeFail(call);
    final result = read();
    final hook = afterNextListing;
    afterNextListing = null;
    hook?.call();
    return result;
  }

  @override
  Future<List<RommAsset>> listSaves({required int romId}) =>
      throw StateError('the save sync engine reads strict listings');

  @override
  Future<List<RommAsset>> listStates({required int romId}) =>
      throw StateError('the save sync engine reads strict listings');

  @override
  Future<List<RommAsset>> listAllSaves() =>
      throw StateError('the save sync engine reads strict listings');

  @override
  Future<RommAsset> uploadSave(
    int romId,
    File file, {
    String? emulator,
    String? slot,
    String? deviceId,
    bool overwrite = true,
  }) => _upload(
    RommCall.uploadSave,
    romId,
    file,
    isState: false,
    emulator: emulator,
    slot: slot,
    deviceId: deviceId,
    overwrite: overwrite,
  );

  @override
  Future<RommAsset> uploadState(
    int romId,
    File file, {
    String? emulator,
    String? slot,
    String? deviceId,
    bool overwrite = true,
  }) => _upload(
    RommCall.uploadState,
    romId,
    file,
    isState: true,
    emulator: emulator,
    slot: slot,
    deviceId: deviceId,
    overwrite: overwrite,
  );

  Future<RommAsset> _upload(
    RommCall call,
    int romId,
    File file, {
    required bool isState,
    String? emulator,
    String? slot,
    String? deviceId,
    required bool overwrite,
  }) async {
    _maybeFail(call);
    final bytes = await file.readAsBytes();
    final name = p.basename(file.path);
    uploads.add(
      RommUploadCall(
        romId: romId,
        fileName: name,
        isState: isState,
        emulator: emulator,
        slot: slot,
        deviceId: deviceId,
      ),
    );
    return store(
      romId,
      name,
      bytes,
      isState: isState,
      emulator: emulator,
      slot: slot,
      overwrite: overwrite,
    );
  }

  /// Stores [bytes] as RomM's `POST` does, at once: as another client's
  /// upload, or the end of one of ours.
  ///
  /// A save with a [slot] is time-tagged, so it is a new dated row; a state
  /// ignores [slot]. An untagged name the game already holds is written over
  /// in place when [overwrite] is set.
  RommAsset store(
    int romId,
    String name,
    List<int> bytes, {
    required bool isState,
    String? emulator,
    String? slot,
    bool overwrite = true,
  }) {
    if (!roms.contains(romId)) throw notFound('Rom');
    final at = _tick();
    final stored = isState || slot == null ? name : tagged(name, at);
    final rows = (isState ? statesByRom : savesByRom)[romId] ??= [];
    final i = rows.indexWhere((a) => a.fileName == stored);
    if (i >= 0 && overwrite) return _rewrite(rows, i, bytes, at);
    if (isState) {
      return seedState(romId, stored, bytes, updatedAt: at, emulator: emulator);
    }
    final save = seedSave(
      romId,
      stored,
      bytes,
      updatedAt: at,
      slot: slot,
      emulator: emulator,
    );
    if (holdsNewSaves && slot != null) heldSaves.add(save.id);
    return save;
  }

  /// Writes [bytes] over the row with [id], as another client's `PUT` would.
  RommAsset rewrite(int id, List<int> bytes, {required bool isState}) {
    for (final rows in (isState ? statesByRom : savesByRom).values) {
      final i = rows.indexWhere((a) => a.id == id);
      if (i >= 0) return _rewrite(rows, i, bytes, _tick());
    }
    throw StateError('no ${isState ? 'state' : 'save'} $id');
  }

  /// Removes the game [romId] and everything saved under it, as deleting it
  /// from RomM's database does.
  void removeRom(int romId) {
    roms.remove(romId);
    for (final a in [...?savesByRom[romId]]) {
      remove(a.id, isState: false);
    }
    for (final a in [...?statesByRom[romId]]) {
      remove(a.id, isState: true);
    }
  }

  /// Every `GET /api/roms/{id}`, in order.
  final List<int> romLookups = [];

  @override
  Future<RommRom> getRom(int id) async {
    romLookups.add(id);
    _maybeFail(RommCall.getRom);
    if (!roms.contains(id)) throw notFound('Rom');
    return RommRom(
      id: id,
      name: 'Game $id',
      platformId: 1,
      platformSlug: 'nes',
      fsName: 'Game $id.nes',
      fsNameNoExt: 'Game $id',
      fsExtension: 'nes',
    );
  }

  @override
  Future<RommAsset> updateSave(int assetId, File file) async {
    _maybeFail(RommCall.updateSave);
    return _put(savesByRom, assetId, file, isState: false);
  }

  @override
  Future<RommAsset> updateState(int assetId, File file) async {
    _maybeFail(RommCall.updateState);
    return _put(statesByRom, assetId, file, isState: true);
  }

  Future<RommAsset> _put(
    Map<int, List<RommAsset>> byRom,
    int assetId,
    File file, {
    required bool isState,
  }) async {
    updates.add((isState: isState, id: assetId));
    final bytes = await file.readAsBytes();
    for (final rows in byRom.values) {
      final i = rows.indexWhere((a) => a.id == assetId);
      if (i < 0) continue;
      if (_isHeld(rows[i])) throw heldBySnapshot();
      return _rewrite(rows, i, bytes, _tick());
    }
    throw notFound();
  }

  /// Writes [bytes] over row [i] of [rows] at [at]. RomM's `update_save`
  /// re-scans the written file, so a save's hash follows the bytes; a state
  /// has no hash to re-scan. The name, slot and path stay.
  RommAsset _rewrite(
    List<RommAsset> rows,
    int i,
    List<int> bytes,
    DateTime at,
  ) {
    final old = rows[i];
    final updated = RommAsset(
      id: old.id,
      romId: old.romId,
      fileName: old.fileName,
      fileSizeBytes: bytes.length,
      isState: old.isState,
      createdAt: old.createdAt,
      updatedAt: at,
      emulator: old.emulator,
      slot: old.slot,
      channelId: old.channelId,
      contentHash: old.isState ? null : hashOf(bytes),
      downloadPath: old.downloadPath,
    );
    rows[i] = updated;
    if (old.downloadPath != null) {
      contentByPath[old.downloadPath!] = List.of(bytes);
    }
    if (!old.isState) saveContentById[old.id] = List.of(bytes);
    return updated;
  }

  @override
  Future<Uint8List> downloadAssetByPath(String downloadPath) =>
      _downloadByPath(downloadPath, null);

  @override
  Future<Uint8List> downloadAssetByPathWithin(
    String downloadPath, {
    required int maxBytes,
  }) => _downloadByPath(downloadPath, maxBytes);

  Future<Uint8List> _downloadByPath(String downloadPath, int? maxBytes) async {
    _maybeFail(RommCall.downloadAssetByPath);
    downloads.add(downloadPath);
    downloadLimits.add(maxBytes);
    final bytes = contentByPath[downloadPath];
    if (bytes == null) {
      // The raw-asset route's 404 is read for its status only.
      throw RommException('Request failed (404)', statusCode: 404);
    }
    _downloaded();
    return _within(bytes, maxBytes);
  }

  @override
  Future<Uint8List> downloadSaveContent(int assetId) =>
      _downloadContent(assetId, null);

  @override
  Future<Uint8List> downloadSaveContentWithin(
    int assetId, {
    required int maxBytes,
  }) => _downloadContent(assetId, maxBytes);

  Future<Uint8List> _downloadContent(int assetId, int? maxBytes) async {
    _maybeFail(RommCall.downloadSaveContent);
    downloads.add('content:$assetId');
    downloadLimits.add(maxBytes);
    if (find(assetId, isState: false) == null) throw notFound('Save');
    final bytes = saveContentById[assetId]!;
    _downloaded();
    return _within(bytes, maxBytes);
  }

  /// [bytes] as a download told to read no more than [maxBytes] gives them:
  /// content longer than the limit is not read, as in the real service.
  static Uint8List _within(List<int> bytes, int? maxBytes) {
    if (maxBytes != null && bytes.length > maxBytes) {
      throw BodyTooLargeException(limit: maxBytes);
    }
    return Uint8List.fromList(bytes);
  }

  @override
  Future<void> deleteSaves(List<int> assetIds) async {
    _maybeFail(RommCall.deleteSaves);
    _delete(assetIds, isState: false);
  }

  @override
  Future<void> deleteStates(List<int> assetIds) async {
    _maybeFail(RommCall.deleteStates);
    _delete(assetIds, isState: true);
  }

  void _delete(List<int> assetIds, {required bool isState}) {
    deletes.add((isState: isState, ids: List.of(assetIds)));
    // The whole batch is checked first; the service reads no body here.
    for (final id in assetIds) {
      final row = find(id, isState: isState);
      if (row != null && _isHeld(row)) {
        throw RommException('Delete failed (409)', statusCode: 409);
      }
    }
    for (final id in assetIds) {
      if (find(id, isState: isState) == null) {
        throw RommException('Delete failed (404)', statusCode: 404);
      }
      remove(id, isState: isState);
    }
  }
}
