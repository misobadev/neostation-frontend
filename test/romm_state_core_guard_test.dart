import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';

import 'database_test_helper.dart';

// NEO-284: RomM's sync refuses to write a state another core wrote over this
// device's (a state only loads in the core that wrote it), but recorded
// nothing when it did. Every pass then fetched the same state again, and the
// session after it ended with the server's state kept as a conflict copy and
// the bell ringing. The refused version is now recorded as dealt with.

Uint8List _fixture(String name) =>
    File('test/fixtures/$name').readAsBytesSync();

/// [rzip], an RZIP-compressed RetroArch state, as the plain RASTATE container
/// inside it, with its last byte changed: another state of the same core.
Uint8List _sameCoreVariant(Uint8List rzip) {
  final raw = Uint8List.fromList(zlib.decode(rzip.sublist(24)));
  raw[raw.length - 1] ^= 1;
  return raw;
}

/// In-memory RomM server that models `content_hash` the way RomM computes it.
class _FakeRommService extends RommService {
  final Map<int, List<RommAsset>> savesByRom = {};
  final Map<int, List<RommAsset>> statesByRom = {};
  final Map<String, List<int>> contentByPath = {};

  final List<String> creates = [];
  final List<int> updates = [];
  final List<String> downloads = [];

  int _nextAssetId = 1;
  int _stampSeq = 0;

  DateTime _stamp() =>
      DateTime.now().toUtc().add(Duration(seconds: ++_stampSeq));

  /// RomM's plain-file hash: `hashlib.md5` over the bytes as stored.
  static String hashOf(List<int> bytes) => md5.convert(bytes).toString();

  /// Plants a save as if another client uploaded it. [contentHash] defaults to
  /// what RomM would compute; pass null for a pre-backfill row.
  RommAsset seedSave(
    int romId,
    String fileName,
    List<int> bytes, {
    required DateTime updatedAt,
    String? slot,
    String? contentHash = '',
  }) {
    final path = 'assets/$romId/${_nextAssetId}_$fileName';
    final asset = RommAsset(
      id: _nextAssetId++,
      fileName: fileName,
      fileSizeBytes: bytes.length,
      isState: false,
      updatedAt: updatedAt,
      slot: slot,
      contentHash: contentHash == '' ? hashOf(bytes) : contentHash,
      downloadPath: path,
    );
    contentByPath[path] = List.of(bytes);
    (savesByRom[romId] ??= []).add(asset);
    return asset;
  }

  /// Plants a state. `/api/states` never returns a `content_hash`, so this
  /// deliberately cannot take one.
  RommAsset seedState(
    int romId,
    String fileName,
    List<int> bytes, {
    required DateTime updatedAt,
  }) {
    final path = 'assets/$romId/${_nextAssetId}_$fileName';
    final asset = RommAsset(
      id: _nextAssetId++,
      fileName: fileName,
      fileSizeBytes: bytes.length,
      isState: true,
      updatedAt: updatedAt,
      downloadPath: path,
    );
    contentByPath[path] = List.of(bytes);
    (statesByRom[romId] ??= []).add(asset);
    return asset;
  }

  @override
  bool get playtimeSyncAvailable => false;

  @override
  Future<List<RommAsset>> listSaves({required int romId}) async =>
      List.of(savesByRom[romId] ?? const []);

  @override
  Future<List<RommAsset>> listStates({required int romId}) async =>
      List.of(statesByRom[romId] ?? const []);

  @override
  Future<RommAsset> uploadSave(
    int romId,
    File file, {
    String? emulator,
    String? slot,
    String? deviceId,
    bool overwrite = true,
  }) async {
    final name = p.basename(file.path);
    creates.add('$romId/$name');
    return seedSave(romId, name, await file.readAsBytes(), updatedAt: _stamp());
  }

  @override
  Future<RommAsset> uploadState(
    int romId,
    File file, {
    String? emulator,
    String? slot,
    String? deviceId,
    bool overwrite = true,
  }) async {
    final name = p.basename(file.path);
    creates.add('$romId/$name');
    return seedState(
      romId,
      name,
      await file.readAsBytes(),
      updatedAt: _stamp(),
    );
  }

  @override
  Future<RommAsset> updateSave(int assetId, File file, {String? deviceId}) =>
      _update(savesByRom, assetId, file, isState: false);

  @override
  Future<RommAsset> updateState(int assetId, File file, {String? deviceId}) =>
      _update(statesByRom, assetId, file, isState: true);

  Future<RommAsset> _update(
    Map<int, List<RommAsset>> byRom,
    int assetId,
    File file, {
    required bool isState,
  }) async {
    for (final entry in byRom.entries) {
      final i = entry.value.indexWhere((a) => a.id == assetId);
      if (i < 0) continue;
      final old = entry.value[i];
      final bytes = await file.readAsBytes();
      updates.add(assetId);
      contentByPath[old.downloadPath!] = List.of(bytes);
      // RomM's `update_save` re-scans the written file, so the row's hash and
      // size follow the new bytes; `update_state` has no hash to re-scan.
      final updated = RommAsset(
        id: old.id,
        fileName: old.fileName,
        fileSizeBytes: bytes.length,
        isState: old.isState,
        updatedAt: _stamp(),
        slot: old.slot,
        contentHash: isState ? null : hashOf(bytes),
        downloadPath: old.downloadPath,
      );
      entry.value[i] = updated;
      return updated;
    }
    throw StateError('no asset with id $assetId');
  }

  @override
  Future<Uint8List> downloadAssetByPath(String downloadPath) async {
    downloads.add(downloadPath);
    return Uint8List.fromList(contentByPath[downloadPath]!);
  }

  @override
  Future<Uint8List> downloadSaveContent(int assetId) async =>
      throw UnimplementedError('tests always provide download_path');
}

class _FakeBrowse extends RommProvider {
  final RommService fakeService;
  bool connected = true;
  _FakeBrowse(this.fakeService);

  @override
  bool get isConnected => connected;

  @override
  RommService get service => fakeService;
}

/// NeoSync path resolution over a temp directory holding both `saves/` and
/// `states/`, statted live so mtime comparisons see the current file.
class _TempSavePaths {
  _TempSavePaths(this.root);

  final String root;

  Future<List<LocalSaveFile>> locate(GameModel game) async {
    final out = <LocalSaveFile>[];
    for (final kind in const ['saves', 'states']) {
      final dir = Directory(p.join(root, kind));
      if (!dir.existsSync()) continue;
      for (final f in dir.listSync().whereType<File>()) {
        final stat = f.statSync();
        out.add(
          LocalSaveFile(
            filePath: f.path,
            fileName: p.basename(f.path),
            fileSize: stat.size,
            lastModified: stat.modified,
            gameName: game.name,
            isSynced: false,
            relativePath: '$kind/${p.basename(f.path)}',
          ),
        );
      }
    }
    return out;
  }

  Future<List<String>> resolveTargets(
    GameModel game,
    String relativeName,
  ) async => [p.join(root, relativeName)];
}

GameModel _game(String romname) => GameModel(
  romname: romname,
  realname: romname,
  name: p.basenameWithoutExtension(romname),
  year: '1996',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: '/roms/nes/$romname',
  systemFolderName: 'nes',
  cloudSyncEnabled: true,
);

void main() {
  final helper = DatabaseTestHelper();
  late Directory tempDir;
  late _FakeRommService svc;
  late _FakeBrowse browse;
  late _TempSavePaths paths;
  late RomMSyncProvider provider;
  late Uint8List fceumm;
  late Uint8List mesen;

  final game = _game('Game.nes');

  File localState() => File(p.join(tempDir.path, 'states', 'Game.state'));

  /// Every file beside the state: a kept copy of it, of either side.
  List<String> besideState() => localState().parent
      .listSync()
      .whereType<File>()
      .map((f) => f.path)
      .where((path) => path != localState().path)
      .toList();

  /// The other device's state, written by another core, uploaded at [at].
  void otherDeviceUploads(List<int> bytes, {required DateTime at}) {
    final asset = svc.statesByRom[1]!.single;
    svc.contentByPath[asset.downloadPath!] = List.of(bytes);
    svc.statesByRom[1] = [
      RommAsset(
        id: asset.id,
        fileName: asset.fileName,
        fileSizeBytes: bytes.length,
        isState: true,
        updatedAt: at,
        downloadPath: asset.downloadPath,
      ),
    ];
  }

  setUpAll(() {
    fceumm = _fixture('fceumm_sample.state');
    mesen = _fixture('mesen_sample.state');
  });

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    tempDir = await Directory.systemTemp.createTemp('romm_state_core_test');
    await Directory(p.join(tempDir.path, 'saves')).create(recursive: true);
    await Directory(p.join(tempDir.path, 'states')).create(recursive: true);

    await RommSaveMapRepository.putMapping(
      source: RommLinkSource.download,
      romname: 'Game.nes',
      systemFolder: 'nes',
      rommRomId: 1,
    );

    svc = _FakeRommService();
    browse = _FakeBrowse(svc);
    paths = _TempSavePaths(tempDir.path);
    provider = RomMSyncProvider(
      browse,
      NeoSyncProvider(NeoSyncService()),
      locateSaves: paths.locate,
      resolveTargets: paths.resolveTargets,
      autoSweep: false,
    );
    GlobalNotificationService().dismiss();
  });

  tearDown(() async {
    GlobalNotificationService().dismiss();
    await helper.tearDown();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  final serverNewer = DateTime.now().toUtc().add(const Duration(hours: 1));
  final beforeServer = serverNewer.subtract(const Duration(minutes: 30));

  /// This device's FCEUmm state, synced, then another device's Mesen state
  /// uploaded over it on the server.
  Future<void> syncedThenOtherCoreUploads() async {
    await localState().writeAsBytes(fceumm);
    await provider.syncGameSavesAfterClose(game);
    await localState().setLastModified(beforeServer);
    otherDeviceUploads(mesen, at: serverNewer);
  }

  test('another core\'s state is left alone, and not fetched again', () async {
    await syncedThenOtherCoreUploads();

    await provider.syncGameSavesBeforeLaunch(game);
    expect(localState().readAsBytesSync(), fceumm);
    expect(svc.downloads, hasLength(1));

    await provider.syncGameSavesBeforeLaunch(game);
    expect(svc.downloads, hasLength(1));
    expect(localState().readAsBytesSync(), fceumm);
  });

  test('the session after a refusal keeps no copy and rings no bell, and '
      'uploads nothing unchanged', () async {
    await syncedThenOtherCoreUploads();
    await provider.syncGameSavesBeforeLaunch(game);
    final updatesBefore = List.of(svc.updates);

    await provider.syncGameSavesAfterClose(game);

    expect(besideState(), isEmpty);
    expect(GlobalNotificationService().notifier.value, isEmpty);
    expect(svc.updates, updatesBefore);
    expect(svc.downloads, hasLength(1));
  });

  test('this device\'s state, changed here after a refusal, goes up with no '
      'copy kept', () async {
    await syncedThenOtherCoreUploads();
    await provider.syncGameSavesBeforeLaunch(game);

    final played = _sameCoreVariant(fceumm);
    await localState().writeAsBytes(played);
    await localState().setLastModified(
      serverNewer.add(const Duration(minutes: 5)),
    );
    await provider.syncGameSavesAfterClose(game);

    final asset = svc.statesByRom[1]!.single;
    expect(svc.contentByPath[asset.downloadPath!], played);
    expect(besideState(), isEmpty);
    expect(GlobalNotificationService().notifier.value, isEmpty);
    expect(svc.downloads, hasLength(1));
  });

  test('a state changed here before the refusal still goes up', () async {
    await localState().writeAsBytes(fceumm);
    await provider.syncGameSavesAfterClose(game);
    // Played offline here, before the other device's session.
    final played = _sameCoreVariant(fceumm);
    await localState().writeAsBytes(played);
    await localState().setLastModified(beforeServer);
    otherDeviceUploads(mesen, at: serverNewer);

    await provider.syncGameSavesBeforeLaunch(game);
    expect(localState().readAsBytesSync(), played);

    await provider.syncGameSavesAfterClose(game);
    final asset = svc.statesByRom[1]!.single;
    expect(svc.contentByPath[asset.downloadPath!], played);
    expect(besideState(), isEmpty);
  });

  test('a new version from the server is considered afresh', () async {
    await syncedThenOtherCoreUploads();
    await provider.syncGameSavesBeforeLaunch(game);

    final fceummAgain = _sameCoreVariant(fceumm);
    otherDeviceUploads(
      fceummAgain,
      at: serverNewer.add(const Duration(hours: 1)),
    );
    await provider.syncGameSavesBeforeLaunch(game);

    expect(svc.downloads, hasLength(2));
    expect(localState().readAsBytesSync(), fceummAgain);
  });
}
