import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/models/romm_play_session.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/romm_rom_page.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_playtime_repository.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/romm_playtime_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';

import 'database_test_helper.dart';

/// A link to a game id the RomM server no longer has (NEO-315).
///
/// RomM gives a game a new id when an admin deletes it from the database and a
/// later scan finds the file again. The link keeps the old id: creating a save
/// under it answers 404, and so does the game itself. An automatic link is
/// moved to the file's new entry when there is exactly one, and removed
/// otherwise; a link the user picked by hand is kept and left alone for the
/// run. Either way the game is reported as no longer on the server rather than
/// as a failed upload, and its playtime never goes to the gone id.

/// In-memory RomM server, recording what was asked of it.
class _FakeRommService extends RommService {
  final Map<int, List<RommAsset>> savesByRom = {};
  final Map<String, List<int>> contentByPath = {};

  /// Game ids the server no longer has: creating a save under one answers
  /// 404, and so does the game itself.
  final Set<int> goneRoms = {};

  /// What every create throws instead, when set: a 404 for a game the server
  /// still has, a 500, a timeout.
  Object? createError;

  /// What every update throws instead, when set.
  Object? updateError;

  /// What asking for a game throws instead, when set.
  Object? getRomError;

  /// A proxy in front of a restarting RomM: creates and games answer 404
  /// with a page of its own, not RomM's JSON error.
  bool proxy404 = false;

  /// Whether a search still lists the game ids in [goneRoms].
  bool searchListsGone = false;

  /// More answers to every search than it returns, as a full page.
  bool searchOverflows = false;

  /// Runs when a game is asked for, and when a search is made.
  Future<void> Function()? onGetRom;
  Future<void> Function()? onSearch;

  /// The server's games, as a search finds them.
  final List<RommRom> serverRoms = [];

  /// "romId/fileName" per create attempted, refused or not.
  final List<String> createAttempts = [];

  /// "romId/fileName" per create the server took.
  final List<String> creates = [];

  final List<int> updates = [];
  final List<int> listCalls = [];
  final List<int> getRomCalls = [];

  /// Every search: its term and the platforms it was scoped to.
  final List<({String term, List<int> platformIds})> searches = [];

  /// Every play session the server took, by game id.
  final List<int> ingestedRomIds = [];

  int _nextAssetId = 1;
  int _stampSeq = 0;

  DateTime _stamp() =>
      DateTime.now().toUtc().add(Duration(seconds: ++_stampSeq));

  @override
  bool get playtimeSyncAvailable => true;

  @override
  bool get playtimePullAvailable => false;

  RommAsset seedSave(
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
      isState: false,
      updatedAt: updatedAt,
      downloadPath: path,
    );
    contentByPath[path] = List.of(bytes);
    (savesByRom[romId] ??= [])
      ..removeWhere((a) => a.fileName == fileName)
      ..add(asset);
    return asset;
  }

  @override
  Future<List<RommAsset>> listSaves({required int romId}) async {
    listCalls.add(romId);
    return List.of(savesByRom[romId] ?? const []);
  }

  @override
  Future<List<RommAsset>> listStates({required int romId}) async => const [];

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
    createAttempts.add('$romId/$name');
    final error = createError;
    if (error != null) throw error;
    if (proxy404) {
      throw RommException('Upload failed (404)', statusCode: 404);
    }
    if (goneRoms.contains(romId)) {
      // What `_uploadAsset` throws for RomM's RomNotFoundInDatabaseException.
      throw RommException(
        'Upload failed (404)',
        statusCode: 404,
        rommErrorBody: true,
      );
    }
    creates.add('$romId/$name');
    return seedSave(romId, name, await file.readAsBytes(), updatedAt: _stamp());
  }

  @override
  Future<RommAsset> updateSave(
    int assetId,
    File file, {
    String? deviceId,
  }) async {
    final error = updateError;
    if (error != null) throw error;
    for (final entry in savesByRom.entries) {
      final i = entry.value.indexWhere((a) => a.id == assetId);
      if (i < 0) continue;
      final old = entry.value[i];
      final bytes = await file.readAsBytes();
      updates.add(assetId);
      contentByPath[old.downloadPath!] = List.of(bytes);
      final updated = RommAsset(
        id: old.id,
        fileName: old.fileName,
        fileSizeBytes: bytes.length,
        isState: old.isState,
        updatedAt: _stamp(),
        downloadPath: old.downloadPath,
      );
      entry.value[i] = updated;
      return updated;
    }
    throw StateError('no asset with id $assetId');
  }

  @override
  Future<RommAsset> uploadState(
    int romId,
    File file, {
    String? emulator,
    String? slot,
    String? deviceId,
    bool overwrite = true,
  }) async => throw UnimplementedError('no states in these tests');

  @override
  Future<RommAsset> updateState(
    int assetId,
    File file, {
    String? deviceId,
  }) async => throw UnimplementedError('no states in these tests');

  @override
  Future<Uint8List> downloadAssetByPath(String downloadPath) async =>
      Uint8List.fromList(contentByPath[downloadPath]!);

  @override
  Future<Uint8List> downloadSaveContent(int assetId) async =>
      throw UnimplementedError('tests always provide download_path');

  @override
  Future<RommRom> getRom(int id) async {
    getRomCalls.add(id);
    await onGetRom?.call();
    final error = getRomError;
    if (error != null) throw error;
    if (proxy404) {
      throw RommException(
        'Request failed (404)',
        statusCode: 404,
        kind: RommFailure.serverError,
      );
    }
    if (goneRoms.contains(id)) {
      // What `_authedGet` throws for RomM's 404.
      throw RommException(
        'Request failed (404)',
        statusCode: 404,
        kind: RommFailure.serverError,
        rommErrorBody: true,
      );
    }
    return _rom(id, fsName: 'Still here.sfc');
  }

  @override
  Future<RommRomPage> getRomsPage({
    List<int> platformIds = const [],
    int? collectionId,
    String? virtualCollectionId,
    String? search,
    List<String> genres = const [],
    List<String> companies = const [],
    int limit = 50,
    int offset = 0,
  }) async {
    final term = (search ?? '').trim().toLowerCase();
    searches.add((term: search ?? '', platformIds: List.of(platformIds)));
    await onSearch?.call();
    final found = [
      for (final rom in serverRoms)
        if (platformIds.contains(rom.platformId) &&
            (searchListsGone || !goneRoms.contains(rom.id)) &&
            (rom.fsName.toLowerCase().contains(term) ||
                rom.name.toLowerCase().contains(term)))
          rom,
    ];
    return RommRomPage(
      items: found,
      total: found.length + (searchOverflows ? limit : 0),
    );
  }

  @override
  Future<RommPlaySessionIngestResult> ingestPlaySessions(
    List<RommPlaySession> sessions,
  ) async {
    ingestedRomIds.addAll(sessions.map((s) => s.romId));
    return RommPlaySessionIngestResult(
      acceptedIndexes: {for (var i = 0; i < sessions.length; i++) i},
      rejectedIndexes: const {},
      createdCount: sessions.length,
      skippedCount: 0,
    );
  }
}

class _FakeBrowse extends RommProvider {
  final RommService fakeService;
  _FakeBrowse(this.fakeService);

  /// The server's platforms for each local system folder.
  final Map<String, List<int>> platformIds = {};

  int switches = 0;

  /// [RommProvider.idEpoch], and whether links may be written for it.
  int epoch = 0;
  bool mayWrite = true;

  /// When above 0, the epoch rises once this many more reads have seen it:
  /// an account switch that sets the links aside before the ids change.
  int bumpAfterReads = 0;

  /// Runs as a link is about to be written.
  Future<void> Function()? beforeWrite;

  @override
  int get idEpoch {
    final seen = epoch;
    if (bumpAfterReads > 0 && --bumpAfterReads == 0) epoch++;
    return seen;
  }

  @override
  Future<bool> mayWriteLinksFrom(int from) async {
    await beforeWrite?.call();
    return mayWrite && from == epoch;
  }

  @override
  bool get isConnected => true;

  @override
  RommService get service => fakeService;

  @override
  Future<bool> ensureAccountChecked() async => true;

  @override
  int get accountSwitches => switches;

  @override
  Future<List<int>> platformIdsForSystemFolder(String folder) async =>
      platformIds[folder] ?? const [];

  void switchAccount() {
    switches++;
    notifyListeners();
  }
}

RommRom _rom(int id, {required String fsName, int platformId = 10}) => RommRom(
  id: id,
  name: p.basenameWithoutExtension(fsName),
  platformId: platformId,
  platformSlug: 'snes',
  fsName: fsName,
  fsNameNoExt: p.basenameWithoutExtension(fsName),
  fsExtension: p.extension(fsName).replaceFirst('.', ''),
);

GameModel _game(String romname, {String system = 'snes'}) => GameModel(
  romname: romname,
  realname: romname,
  name: romname,
  year: '1991',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: '/roms/$system/$romname',
  systemFolderName: system,
  cloudSyncEnabled: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory tempDir;
  late _FakeRommService svc;
  late _FakeBrowse browse;
  late RomMSyncProvider provider;
  late List<GameModel> library;

  /// Every change to [RomMSyncProvider.gamesNotOnServer], in order.
  late List<List<String>> notOnServerReports;

  String pathFor(GameModel game) =>
      p.join(tempDir.path, game.systemFolderName, '${game.romname}.srm');

  Future<List<LocalSaveFile>> locate(GameModel game) async {
    final file = File(pathFor(game));
    if (!file.existsSync()) return [];
    final stat = file.statSync();
    return [
      LocalSaveFile(
        filePath: file.path,
        fileName: p.basename(file.path),
        fileSize: stat.size,
        lastModified: stat.modified,
        gameName: game.name,
        isSynced: false,
        relativePath: 'saves/${p.basename(file.path)}',
      ),
    ];
  }

  /// A game with a save on disk, linked to [romId] by [source] under the
  /// server name [fsName].
  Future<GameModel> linked(
    String romname, {
    required int romId,
    RommLinkSource source = RommLinkSource.download,
    String? fsName,
  }) async {
    final game = _game(romname);
    if (source == RommLinkSource.manual) {
      await RommSaveMapRepository.putManualMapping(
        romname: romname,
        systemFolder: game.systemFolderName!,
        rommRomId: romId,
        fsName: fsName ?? romname,
      );
    } else {
      await RommSaveMapRepository.putMapping(
        source: source,
        romname: romname,
        systemFolder: game.systemFolderName!,
        rommRomId: romId,
        fsName: fsName ?? romname,
      );
    }
    final save = File(pathFor(game));
    await save.parent.create(recursive: true);
    await save.writeAsString('LOCAL $romname');
    library.add(game);
    return game;
  }

  Future<void> touch(GameModel game, String contents) async {
    final file = File(pathFor(game));
    await file.writeAsString(contents);
    await file.setLastModified(DateTime.now().add(const Duration(seconds: 30)));
  }

  Future<RommSaveMapping?> mappingOf(GameModel game) =>
      RommSaveMapRepository.getMapping(game.romname, game.systemFolderName!);

  /// A finished half-hour session of [game], queued as the game-exit path
  /// queues it.
  Future<void> played(GameModel game, {int hoursAgo = 2}) async {
    final start = DateTime.now().subtract(Duration(hours: hoursAgo));
    final queued = await RommPlaytimeService.recordCompletedSession(
      romname: game.romname,
      systemFolder: game.systemFolderName!,
      romPath: game.romPath!,
      startTime: start,
      endTime: start.add(const Duration(minutes: 30)),
    );
    expect(queued, isTrue, reason: 'the session must have been queued');
  }

  Future<List<int>> queuedRomIds() async => [
    for (final row in await RommPlaytimeRepository.pendingSessions())
      int.parse(row['romm_rom_id'].toString()),
  ];

  List<String> failed() => provider.uploadFailures.value.games;

  void recordReports() {
    provider.gamesNotOnServer.addListener(
      () => notOnServerReports.add(provider.gamesNotOnServer.value),
    );
  }

  setUp(() async {
    db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    await db.execute(SqliteMigrations.createAppRommPlaySessionsTableSql);
    await db.execute(SqliteMigrations.createAppRommPlaytimeStateTableSql);
    tempDir = await Directory.systemTemp.createTemp('romm_gone_link_test');
    RommPlaytimeService.releaseGoneRoms();

    svc = _FakeRommService();
    browse = _FakeBrowse(svc)..platformIds['snes'] = [10, 11];
    library = [];
    notOnServerReports = [];
    provider = RomMSyncProvider(
      browse,
      NeoSyncProvider(NeoSyncService()),
      locateSaves: locate,
      resolveTargets: (game, name) async => [
        p.join(tempDir.path, game.systemFolderName, p.basename(name)),
      ],
      listGames: () async => List.of(library),
      // Listening for account switches, with the connect-time sweep never
      // due within a test: the sweeps here are driven by hand.
      sweepStartupDelay: const Duration(days: 1),
    );
    recordReports();
  });

  tearDown(() async {
    provider.dispose();
    RommPlaytimeService.releaseGoneRoms();
    await helper.tearDown();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  group('an automatic link to a game the server no longer has', () {
    test('moves to the file\'s one new entry, and the save goes up there after '
        'the game closes', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.addAll([
        _rom(2, fsName: 'Zelda.sfc'),
        _rom(3, fsName: 'Zelda II.sfc'),
      ]);

      final result = await provider.syncGameSavesAfterClose(game);

      final mapping = await mappingOf(game);
      expect(mapping?.rommRomId, 2);
      expect(mapping?.source, RommLinkSource.download);
      expect(mapping?.fsName, 'Zelda.sfc');
      expect(svc.getRomCalls, [1], reason: 'the 404 is confirmed first');
      expect(svc.createAttempts, ['1/Zelda.sfc.srm', '2/Zelda.sfc.srm']);
      expect(svc.creates, ['2/Zelda.sfc.srm']);
      expect(svc.searches.first.platformIds, [10, 11]);
      expect(result.success, isTrue);
      expect(failed(), isEmpty);
      expect(provider.gamesNotOnServer.value, isEmpty);
      expect(notOnServerReports, isEmpty);
    });

    test(
      'moves from an auto link too, keeping it auto, from a sweep',
      () async {
        final game = await linked(
          'Metroid.sfc',
          romId: 4,
          source: RommLinkSource.auto,
        );
        svc.goneRoms.add(4);
        svc.serverRoms.add(_rom(5, fsName: 'Metroid.sfc', platformId: 11));

        final result = await provider.retryPendingUploads();

        final mapping = await mappingOf(game);
        expect(mapping?.rommRomId, 5);
        expect(mapping?.source, RommLinkSource.auto);
        expect(svc.creates, ['5/Metroid.sfc.srm']);
        expect(result.success, isTrue);
        expect(failed(), isEmpty);
        expect(provider.gamesNotOnServer.value, isEmpty);
      },
    );

    test('with no entry for the file, is removed and reported as no longer on '
        'the server, and nothing retries it', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(3, fsName: 'Zelda II.sfc'));

      await provider.syncGameSavesAfterClose(game);

      expect(await mappingOf(game), isNull);
      expect(failed(), isEmpty, reason: 'not a connection problem');
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);
      expect(notOnServerReports, hasLength(1));

      svc.createAttempts.clear();
      svc.listCalls.clear();
      await provider.retryPendingUploads();
      await provider.syncGameSavesAfterClose(game);
      await provider.retryPendingUploads();

      expect(svc.createAttempts, isEmpty);
      expect(svc.listCalls, isEmpty);
      expect(failed(), isEmpty);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);
      expect(notOnServerReports, hasLength(1), reason: 'reported once a run');
    });

    test('with two entries for the file, is removed rather than '
        'guessed', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.addAll([
        _rom(2, fsName: 'Zelda.sfc', platformId: 10),
        _rom(6, fsName: 'Zelda.sfc', platformId: 11),
      ]);

      await provider.retryPendingUploads();

      expect(await mappingOf(game), isNull);
      expect(svc.creates, isEmpty);
      expect(failed(), isEmpty);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);
    });

    test('found by the server name it was linked from', () async {
      // A multi-disc download: the playlist is the game here, the folder is
      // the entry on the server.
      final game = await linked(
        'Chrono Trigger.m3u',
        romId: 7,
        fsName: 'Chrono Trigger (USA)',
      );
      svc.goneRoms.add(7);
      svc.serverRoms.add(_rom(8, fsName: 'Chrono Trigger (USA)'));

      await provider.syncGameSavesAfterClose(game);

      expect((await mappingOf(game))?.rommRomId, 8);
      expect(svc.creates, ['8/Chrono Trigger.m3u.srm']);
    });
  });

  group('the not-on-server list', () {
    test('drops a game once it syncs through a new link, and goes empty when '
        'none is left', () async {
      final zelda = await linked('Zelda.sfc', romId: 1);
      final mario = await linked('Mario.sfc', romId: 3);
      svc.goneRoms.addAll({1, 3});
      await provider.syncGameSavesAfterClose(zelda);
      await provider.syncGameSavesAfterClose(mario);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc', 'Mario.sfc']);

      // Linked again from the RomM library; highlighting it syncs its state.
      await RommSaveMapRepository.putMappingIfAbsent(
        romname: 'Zelda.sfc',
        systemFolder: 'snes',
        rommRomId: 2,
      );
      await provider.detectGameSaveFiles(zelda);
      expect(provider.gamesNotOnServer.value, ['Mario.sfc']);

      await RommSaveMapRepository.putMappingIfAbsent(
        romname: 'Mario.sfc',
        systemFolder: 'snes',
        rommRomId: 4,
      );
      await provider.syncGameSavesAfterClose(mario);
      expect(provider.gamesNotOnServer.value, isEmpty);
      expect(notOnServerReports, [
        ['Zelda.sfc'],
        ['Zelda.sfc', 'Mario.sfc'],
        ['Mario.sfc'],
        <String>[],
      ]);
    });

    test('drops a hand-picked link once it is picked again and '
        'syncs', () async {
      final game = await linked(
        'Zelda.sfc',
        romId: 1,
        source: RommLinkSource.manual,
      );
      svc.goneRoms.add(1);
      await provider.syncGameSavesAfterClose(game);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);

      await RommSaveMapRepository.putManualMapping(
        romname: 'Zelda.sfc',
        systemFolder: 'snes',
        rommRomId: 2,
      );
      await provider.retryPendingUploads();

      expect(svc.creates, ['2/Zelda.sfc.srm']);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });

    test('keeps a game that is still not linked', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      await provider.syncGameSavesAfterClose(game);

      await provider.detectGameSaveFiles(game);
      await provider.syncGameSavesAfterClose(game);
      await provider.retryPendingUploads();

      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);
      expect(notOnServerReports, hasLength(1));
    });
  });

  group('a link picked by hand to a game the server no longer has', () {
    test('is kept, reported once, and left alone for the run', () async {
      final game = await linked(
        'Zelda.sfc',
        romId: 1,
        source: RommLinkSource.manual,
      );
      svc.goneRoms.add(1);
      // A new entry is there, but the user chose this one.
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));

      await provider.syncGameSavesAfterClose(game);

      final mapping = await mappingOf(game);
      expect(mapping?.rommRomId, 1);
      expect(mapping?.source, RommLinkSource.manual);
      expect(failed(), isEmpty);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);

      svc.createAttempts.clear();
      svc.listCalls.clear();
      svc.getRomCalls.clear();
      await touch(game, 'MORE PROGRESS');
      await provider.retryPendingUploads();
      await provider.syncGameSavesAfterClose(game);
      await provider.retryPendingUploads();

      expect(svc.createAttempts, isEmpty);
      expect(svc.listCalls, isEmpty);
      expect(svc.getRomCalls, isEmpty);
      expect(failed(), isEmpty);
      expect(notOnServerReports, [
        ['Zelda.sfc'],
      ]);
    });

    test('syncs again once it is linked to another game', () async {
      final game = await linked(
        'Zelda.sfc',
        romId: 1,
        source: RommLinkSource.manual,
      );
      svc.goneRoms.add(1);
      await provider.syncGameSavesAfterClose(game);

      // The user picks the new entry from the game's settings.
      await RommSaveMapRepository.putManualMapping(
        romname: 'Zelda.sfc',
        systemFolder: 'snes',
        rommRomId: 2,
      );
      await provider.syncGameSavesAfterClose(game);

      expect(svc.creates, ['2/Zelda.sfc.srm']);
    });

    test('is tried again after an account switch, which clears the '
        'report', () async {
      final game = await linked(
        'Zelda.sfc',
        romId: 1,
        source: RommLinkSource.manual,
      );
      svc.goneRoms.add(1);
      await provider.syncGameSavesAfterClose(game);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);

      browse.switchAccount();

      expect(provider.gamesNotOnServer.value, isEmpty);
      svc.createAttempts.clear();
      svc.goneRoms.clear();
      await provider.syncGameSavesAfterClose(game);
      expect(svc.createAttempts, ['1/Zelda.sfc.srm']);
    });
  });

  group('failures that are not a gone game stay ordinary failures', () {
    test(
      'a refused update, even for a game the server no longer has',
      () async {
        final game = await linked('Zelda.sfc', romId: 1);
        await provider.syncGameSavesAfterClose(game);
        expect(svc.creates, ['1/Zelda.sfc.srm']);
        await touch(game, 'NEWER');
        svc.goneRoms.add(1);
        svc.updateError = RommException(
          'Update failed (404)',
          statusCode: 404,
          rommErrorBody: true,
        );

        await provider.syncGameSavesAfterClose(game);

        expect(svc.getRomCalls, isEmpty);
        expect((await mappingOf(game))?.rommRomId, 1);
        expect(failed(), ['Zelda.sfc']);
        expect(provider.gamesNotOnServer.value, isEmpty);
      },
    );

    test('a create refused with 404 for a game the server still has', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.createError = RommException(
        'Upload failed (404)',
        statusCode: 404,
        rommErrorBody: true,
      );
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));

      await provider.syncGameSavesAfterClose(game);

      expect(svc.getRomCalls, [1]);
      expect(svc.searches, isEmpty);
      expect((await mappingOf(game))?.rommRomId, 1);
      expect(failed(), ['Zelda.sfc']);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });

    for (final (what, error) in [
      ('a server error', RommException('Upload failed (500)', statusCode: 500)),
      ('a timeout', RommException('Timed out', kind: RommFailure.timeout)),
    ]) {
      test('$what on a create', () async {
        final game = await linked('Zelda.sfc', romId: 1);
        svc.goneRoms.add(1);
        svc.createError = error;

        await provider.syncGameSavesAfterClose(game);
        await provider.retryPendingUploads();

        expect(svc.getRomCalls, isEmpty);
        expect((await mappingOf(game))?.rommRomId, 1);
        expect(failed(), ['Zelda.sfc']);
        expect(provider.gamesNotOnServer.value, isEmpty);
      });
    }

    test('a server that cannot be searched leaves the link as it '
        'was', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      // No platform for the system: whether the file has a new entry can't
      // be told.
      browse.platformIds.clear();

      await provider.syncGameSavesAfterClose(game);

      expect((await mappingOf(game))?.rommRomId, 1);
      expect(failed(), ['Zelda.sfc']);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });
  });

  group('404s that don\'t mean gone, and links changed mid-settle', () {
    test(
      'a 404 from a proxy in front of RomM is an ordinary failure',
      () async {
        final game = await linked('Zelda.sfc', romId: 1);
        svc.proxy404 = true;
        svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));

        await provider.syncGameSavesAfterClose(game);

        expect((await mappingOf(game))?.rommRomId, 1);
        expect(svc.searches, isEmpty);
        expect(RommPlaytimeService.isHeld(1), isFalse);
        expect(failed(), ['Zelda.sfc']);
        expect(provider.gamesNotOnServer.value, isEmpty);
      },
    );

    test('RomM\'s 404 on a create, then a proxy\'s on the game, is an ordinary '
        'failure', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));
      svc.getRomError = RommException(
        'Request failed (404)',
        statusCode: 404,
        kind: RommFailure.serverError,
      );

      await provider.syncGameSavesAfterClose(game);

      expect(svc.getRomCalls, [1]);
      expect(svc.searches, isEmpty);
      expect((await mappingOf(game))?.rommRomId, 1);
      expect(RommPlaytimeService.isHeld(1), isFalse);
      expect(failed(), ['Zelda.sfc']);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });

    test('a pass whose ids change before it holds anything leaves another '
        'pass\'s hold of the same game id', () async {
      // Two files linked to one game id, which the server no longer has.
      final zelda = await linked(
        'Zelda.sfc',
        romId: 1,
        source: RommLinkSource.manual,
      );
      final rev1 = await linked('Zelda (Rev 1).sfc', romId: 1);
      svc.goneRoms.add(1);
      await provider.syncGameSavesAfterClose(zelda);
      expect(RommPlaytimeService.isHeld(1), isTrue);

      // A reconnect to the same account while the second is asked about.
      svc.onGetRom = () async => browse.epoch++;
      await provider.syncGameSavesAfterClose(rev1);

      expect(RommPlaytimeService.isHeld(1), isTrue);
      // The pass really went stale: its link was left as it was, not
      // removed as a settle that ran to the end would have done.
      expect(browse.epoch, greaterThan(0));
      expect((await mappingOf(rev1))?.rommRomId, 1);
    });

    test('a link set aside by an account switch while its pass writes is '
        'not reported as removed', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));
      browse.beforeWrite = () async {
        // The switch sets this account's links aside, then the ids change:
        // after the pass's checks around its write, while it reads the link
        // again.
        await RommSaveMapRepository.removeMapping('Zelda.sfc', 'snes');
        browse.bumpAfterReads = 2;
      };

      await provider.syncGameSavesAfterClose(game);

      expect(provider.gamesNotOnServer.value, isEmpty);
      expect(failed(), ['Zelda.sfc']);
      expect(RommPlaytimeService.isHeld(1), isFalse);
    });

    test('a search that still lists the game says it is not gone', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.searchListsGone = true;
      svc.serverRoms.addAll([
        _rom(1, fsName: 'Zelda.sfc'),
        _rom(2, fsName: 'Zelda.sfc'),
      ]);

      await provider.syncGameSavesAfterClose(game);

      expect((await mappingOf(game))?.rommRomId, 1);
      expect(RommPlaytimeService.isHeld(1), isFalse);
      expect(failed(), ['Zelda.sfc']);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });

    test('a hand-picked link read before the ids changed is left alone, and '
        'nothing is held or reported', () async {
      final game = await linked(
        'Zelda.sfc',
        romId: 1,
        source: RommLinkSource.manual,
      );
      svc.goneRoms.add(1);
      // Another account behind the connection, found while the game is
      // asked about.
      svc.onGetRom = () async => browse.epoch++;

      await provider.syncGameSavesAfterClose(game);

      expect(RommPlaytimeService.isHeld(1), isFalse);
      expect(provider.gamesNotOnServer.value, isEmpty);
      expect(failed(), ['Zelda.sfc']);
      svc.onGetRom = null;
      svc.createAttempts.clear();
      await provider.syncGameSavesAfterClose(game);
      expect(svc.createAttempts, ['1/Zelda.sfc.srm'], reason: 'not skipped');
    });

    test('an automatic link whose ids changed during the search is left as it '
        'was', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));
      svc.onSearch = () async => browse.epoch++;

      await provider.syncGameSavesAfterClose(game);

      expect((await mappingOf(game))?.rommRomId, 1);
      expect(RommPlaytimeService.isHeld(1), isFalse);
      expect(failed(), ['Zelda.sfc']);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });

    test('a link that may not be written now is left as it was', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));
      browse.mayWrite = false;

      await provider.syncGameSavesAfterClose(game);

      expect((await mappingOf(game))?.rommRomId, 1);
      expect(failed(), ['Zelda.sfc']);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });

    test('a search with more answers than one page removes the link', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));
      svc.searchOverflows = true;

      await provider.syncGameSavesAfterClose(game);

      expect(await mappingOf(game), isNull);
      expect(failed(), isEmpty);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);
    });

    test('a pass that finds its link removed by another meanwhile reports it '
        'as no longer on the server', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));
      svc.onSearch = () async {
        await RommSaveMapRepository.removeMapping('Zelda.sfc', 'snes');
      };

      await provider.syncGameSavesAfterClose(game);

      expect(await mappingOf(game), isNull);
      expect(failed(), isEmpty);
      expect(provider.gamesNotOnServer.value, ['Zelda.sfc']);
    });

    test('a pass that finds its link moved by another meanwhile syncs '
        'there', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(5, fsName: 'Zelda.sfc'));
      svc.onSearch = () async {
        await RommSaveMapRepository.repointAutomaticLink(
          romname: 'Zelda.sfc',
          systemFolder: 'snes',
          fromRomId: 1,
          toRomId: 2,
        );
      };

      await provider.syncGameSavesAfterClose(game);

      expect((await mappingOf(game))?.rommRomId, 2);
      expect(svc.creates, ['2/Zelda.sfc.srm']);
      expect(failed(), isEmpty);
      expect(provider.gamesNotOnServer.value, isEmpty);
    });
  });

  // Nothing of the last run is remembered: the push asks the server, once a
  // run, whether each game id it holds sessions for is still there.
  group('playtime queued before a restart', () {
    Future<void> queuedFor(int romId, {int hoursAgo = 2}) {
      final start = DateTime.now().toUtc().subtract(Duration(hours: hoursAgo));
      return RommPlaytimeRepository.enqueueSession(
        rommRomId: romId,
        romPath: '/roms/snes/Zelda.sfc',
        startTime: start,
        endTime: start.add(const Duration(minutes: 30)),
        durationMs: 1800000,
      );
    }

    test('for a game id the server answers 404 for is held, and asked about '
        'once', () async {
      await queuedFor(1);
      svc.goneRoms.add(1);

      await RommPlaytimeService.flushQueuedSessions(svc);
      await RommPlaytimeService.flushQueuedSessions(svc);

      expect(svc.ingestedRomIds, isEmpty);
      expect(await queuedRomIds(), [1]);
      expect(svc.getRomCalls, [1]);
    });

    test('for a game the server still has is sent, and asked about '
        'once', () async {
      await queuedFor(1, hoursAgo: 3);
      await RommPlaytimeService.flushQueuedSessions(svc);
      await queuedFor(1);
      await RommPlaytimeService.flushQueuedSessions(svc);

      expect(svc.ingestedRomIds, [1, 1]);
      expect(await queuedRomIds(), isEmpty);
      expect(svc.getRomCalls, [1]);
    });

    test('is sent as before when a proxy answers 404 for the game', () async {
      await queuedFor(1);
      svc.proxy404 = true;

      await RommPlaytimeService.flushQueuedSessions(svc);

      expect(svc.ingestedRomIds, [1]);
      expect(RommPlaytimeService.isHeld(1), isFalse);
      expect(await queuedRomIds(), isEmpty);
    });

    test('is sent as before when the server can\'t say', () async {
      await queuedFor(1);
      svc.getRomError = RommException(
        'Request failed (500)',
        statusCode: 500,
        kind: RommFailure.serverError,
      );

      await RommPlaytimeService.flushQueuedSessions(svc);

      expect(svc.ingestedRomIds, [1]);
      expect(await queuedRomIds(), isEmpty);
    });

    test('held for a gone id goes to the game the file is linked to '
        'next', () async {
      await queuedFor(1);
      svc.goneRoms.add(1);
      await RommPlaytimeService.flushQueuedSessions(svc);
      expect(svc.ingestedRomIds, isEmpty);

      final game = await linked('Zelda.sfc', romId: 2);
      await provider.syncGameSavesAfterClose(game);

      expect(svc.ingestedRomIds, [2]);
      expect(await queuedRomIds(), isEmpty);
    });

    test('an account switch asks again', () async {
      await queuedFor(1);
      svc.goneRoms.add(1);
      await RommPlaytimeService.flushQueuedSessions(svc);

      browse.switchAccount();
      svc.goneRoms.clear();
      await RommPlaytimeService.flushQueuedSessions(svc);

      expect(svc.getRomCalls, [1, 1]);
      expect(svc.ingestedRomIds, [1]);
    });
  });

  group('playtime never goes to a gone id', () {
    test('queued play follows the link to the new entry', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      await played(game);
      svc.goneRoms.add(1);
      svc.serverRoms.add(_rom(2, fsName: 'Zelda.sfc'));

      await provider.syncGameSavesAfterClose(game);

      expect(svc.ingestedRomIds, [2]);
      expect(await queuedRomIds(), isEmpty);
    });

    test('queued play of a removed link is held, neither sent nor '
        'dropped', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      final other = await linked('Mario.sfc', romId: 3);
      await played(game, hoursAgo: 3);
      await played(other);
      svc.goneRoms.add(1);

      await provider.syncGameSavesAfterClose(game);
      await RommPlaytimeService.flushQueuedSessions(svc);

      expect(svc.ingestedRomIds, [3], reason: 'the rest of the queue goes up');
      expect(await queuedRomIds(), [1]);
    });

    test('play recorded for a gone hand-picked link is held', () async {
      final game = await linked(
        'Zelda.sfc',
        romId: 1,
        source: RommLinkSource.manual,
      );
      svc.goneRoms.add(1);
      await provider.syncGameSavesAfterClose(game);

      await played(game);
      await RommPlaytimeService.flushQueuedSessions(svc);
      await provider.syncGameSavesAfterClose(game);

      expect(svc.ingestedRomIds, isEmpty);
      expect(await queuedRomIds(), [1]);
    });

    test('held play goes to the entry the game is linked to next', () async {
      final game = await linked('Zelda.sfc', romId: 1);
      await played(game);
      svc.goneRoms.add(1);
      await provider.syncGameSavesAfterClose(game);
      expect(await mappingOf(game), isNull);

      // Linked again from the RomM library.
      await RommSaveMapRepository.putMappingIfAbsent(
        romname: 'Zelda.sfc',
        systemFolder: 'snes',
        rommRomId: 2,
      );
      await provider.syncGameSavesAfterClose(game);

      expect(svc.ingestedRomIds, [2]);
      expect(await queuedRomIds(), isEmpty);
    });
  });
}
