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
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/open_game_guard.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

/// NEO-324: another game's saves are not synced under this game.
///
/// NeoSync's save finder takes any file whose name *contains* the game's name,
/// so for "Pac-Man (USA)" it also finds "Ms. Pac-Man (USA).srm". RomM used to
/// keep every name that didn't *start* with the game's name, so it uploaded
/// Ms. Pac-Man's save under Pac-Man, and at Pac-Man's launch brought another
/// device's older copy of it down over this device's newer one.
///
/// Runs the real finder and provider (no `locateSaves` override) over a
/// standalone emulator's save folder.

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

class _MemoryStore implements OpenGameStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String value) async => this.value = value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  final helper = DatabaseTestHelper();
  late Directory folder;
  late _FakeRommService svc;
  late RomMSyncProvider provider;

  GameModel game(String romname) => GameModel(
    romname: romname,
    realname: romname,
    name: p.basenameWithoutExtension(romname),
    year: '',
    developer: '',
    publisher: '',
    genre: '',
    players: '',
    rating: 0,
    romPath: '/roms/nes/$romname',
    systemFolderName: 'nes',
    cloudSyncEnabled: true,
  );

  final pacMan = game('Pac-Man (USA).nes');
  final msPacMan = game('Ms. Pac-Man (USA).nes');

  File save(String name) => File(p.join(folder.path, name));

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    await db.execute(
      'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
      "VALUES ('nes', 'NES', 'nes', '{\"sync\": true}')",
    );
    await db.execute(
      'INSERT INTO user_detected_systems (app_system_id, actual_folder_name) '
      "VALUES ('nes', 'nes')",
    );
    for (final e in ['nes', 'zip', '7z']) {
      await db.execute(
        'INSERT INTO app_system_extensions (system_id, extension) '
        "VALUES ('nes', '$e')",
      );
    }
    folder = await Directory.systemTemp.createTemp('romm_other_games_');
    await NeoSyncSaveFolderRepository.saveFolder(
      'nes',
      'nestopia',
      folder.path,
    );
    await RommSaveMapRepository.putMapping(
      source: RommLinkSource.download,
      romname: pacMan.romname,
      systemFolder: 'nes',
      rommRomId: 1,
    );
    await RommSaveMapRepository.putMapping(
      source: RommLinkSource.download,
      romname: msPacMan.romname,
      systemFolder: 'nes',
      rommRomId: 2,
    );
    svc = _FakeRommService();
    provider = RomMSyncProvider(
      _FakeBrowse(svc),
      NeoSyncProvider(NeoSyncService()),
      resolveTargets: (g, rel) async => [p.join(folder.path, p.basename(rel))],
      autoSweep: false,
    );
  });

  tearDown(() async {
    provider.dispose();
    await folder.delete(recursive: true);
    await helper.tearDown();
  });

  test('closing a game uploads only its own save, not one whose name '
      'contains its name', () async {
    save('Pac-Man (USA).srm').writeAsStringSync('PAC');
    save('Ms. Pac-Man (USA).srm').writeAsStringSync('MS');

    await provider.syncGameSavesAfterClose(pacMan);

    expect(svc.creates, ['1/Pac-Man (USA).srm']);
  });

  test("another device's older copy of the other game's save, under this "
      "game, does not come down over this device's save", () async {
    final ms = save('Ms. Pac-Man (USA).srm');
    save('Pac-Man (USA).srm').writeAsStringSync('PAC');
    ms.writeAsStringSync('CURRENT');
    // This device plays Ms. Pac-Man: its save goes up under its own entry.
    await provider.syncGameSavesAfterClose(msPacMan);
    expect(svc.creates, ['2/Ms. Pac-Man (USA).srm']);
    // Another device, on a version that took it for Pac-Man's, uploaded its
    // older Ms. Pac-Man save under Pac-Man later.
    final stale = svc.seedSave(
      1,
      'Ms. Pac-Man (USA).srm',
      'OLDER'.codeUnits,
      updatedAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
    );

    // This device launches Pac-Man.
    await provider.syncGameSavesBeforeLaunch(pacMan);

    expect(svc.downloads, isNot(contains(stale.downloadPath)));
    expect(ms.readAsStringSync(), 'CURRENT');
  });

  test("on a device without it, another game's save under this game is not "
      'placed', () async {
    svc.seedSave(
      1,
      'Ms. Pac-Man (USA).srm',
      'OLDER'.codeUnits,
      updatedAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
    );

    await provider.syncGameSavesBeforeLaunch(pacMan);

    expect(svc.downloads, isEmpty);
    expect(save('Ms. Pac-Man (USA).srm').existsSync(), isFalse);
  });

  test("the game's own save, only on the server, still comes down", () async {
    svc.seedSave(
      1,
      'Pac-Man (USA).srm',
      'SERVER'.codeUnits,
      updatedAt: DateTime.now().toUtc(),
    );

    await provider.syncGameSavesBeforeLaunch(pacMan);

    expect(save('Pac-Man (USA).srm').readAsStringSync(), 'SERVER');
  });

  test('a save in a folder named after the game still comes down onto its '
      'file', () async {
    final local = File(p.join(folder.path, 'Pac-Man (USA)', 'battery.sav'));
    local.createSync(recursive: true);
    local.writeAsStringSync('OLD');
    await local.setLastModified(DateTime.utc(2026, 1, 1));
    svc.seedSave(
      1,
      'battery.sav',
      'NEW'.codeUnits,
      updatedAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
    );

    await provider.syncGameSavesBeforeLaunch(pacMan);

    expect(local.readAsStringSync(), 'NEW');
    expect(save('battery.sav').existsSync(), isFalse);
    // The server's copy is this save's, so the game reads as synced.
    expect(
      provider.getGameSyncState(pacMan.romname)?.status,
      GameSyncStatus.upToDate,
    );
  });

  test("another game's save, the only one under this game, does not make it "
      'read as on the server', () async {
    svc.seedSave(
      1,
      'Ms. Pac-Man (USA).srm',
      'OLDER'.codeUnits,
      updatedAt: DateTime.now().toUtc(),
    );

    await provider.detectGameSaveFiles(pacMan);

    expect(
      provider.getGameSyncState(pacMan.romname)?.status,
      GameSyncStatus.noSaveFound,
    );
  });

  test("another game's save is not left for the next launch while the game "
      'may still be open', () async {
    final guard = OpenGameGuard(
      store: _MemoryStore(),
      bootMarker: () async => 'count:1',
      recordsLaunches: true,
    );
    await guard.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: pacMan.romname,
      systemFolder: 'nes',
      emulatorName: 'RetroArch',
    );
    final mayBeOpen = RomMSyncProvider(
      _FakeBrowse(svc),
      NeoSyncProvider(NeoSyncService()),
      resolveTargets: (g, rel) async => [p.join(folder.path, p.basename(rel))],
      autoSweep: false,
      openGames: guard,
    );
    addTearDown(mayBeOpen.dispose);
    svc.seedSave(
      1,
      'Ms. Pac-Man (USA).srm',
      'OLDER'.codeUnits,
      updatedAt: DateTime.now().toUtc(),
    );

    await mayBeOpen.syncGameSavesAfterClose(pacMan);

    expect(svc.downloads, isEmpty);
    expect(
      mayBeOpen.getGameSyncState(pacMan.romname)?.status,
      GameSyncStatus.noSaveFound,
    );
  });

  test("a new save of another game does not make this game's upload "
      'pending for the sweep', () async {
    final sweeping = RomMSyncProvider(
      _FakeBrowse(svc),
      NeoSyncProvider(NeoSyncService()),
      resolveTargets: (g, rel) async => [p.join(folder.path, p.basename(rel))],
      listGames: () async => [pacMan],
      autoSweep: false,
    );
    addTearDown(sweeping.dispose);
    save('Pac-Man (USA).srm').writeAsStringSync('PAC');
    await sweeping.syncGameSavesAfterClose(pacMan);
    expect(svc.creates, ['1/Pac-Man (USA).srm']);
    // Ms. Pac-Man is played on this device; only Pac-Man is in the library
    // the sweep looks at.
    save('Ms. Pac-Man (USA).srm').writeAsStringSync('MS');

    final result = await sweeping.retryPendingUploads();

    expect(result.message, 'Nothing pending');
    expect(svc.creates, ['1/Pac-Man (USA).srm']);
  });
}
