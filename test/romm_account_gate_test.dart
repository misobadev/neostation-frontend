import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';

// NEO-311: save sync goes through a game's link, which may be another
// account's until the server has said which account this is. Until then a
// game's sync and the upload sweep don't reach the server at all.
class _FakeRommService extends RommService {
  final List<int> listCalls = [];
  int everySaveCalls = 0;

  @override
  bool get playtimeSyncAvailable => false;

  @override
  Future<List<RommAsset>> listSaves({required int romId}) async {
    listCalls.add(romId);
    return const [];
  }

  @override
  Future<List<RommAsset>> listStates({required int romId}) async => const [];

  @override
  Future<List<RommAsset>> listAllSaves() async {
    everySaveCalls++;
    return const [];
  }

  @override
  Future<RommAsset> uploadSave(
    int romId,
    File file, {
    String? emulator,
    String? slot,
    String? deviceId,
    bool overwrite = true,
  }) async => throw RommException('Upload failed (500)', statusCode: 500);
}

class _FakeBrowse extends RommProvider {
  final RommService fakeService;
  bool accountChecked = false;
  bool unreachable = false;
  int switches = 0;

  /// A check still waiting for the server, when set.
  Completer<bool>? check;

  /// Runs during the check, as setting the links to the account does.
  Future<void> Function()? duringCheck;
  _FakeBrowse(this.fakeService);

  @override
  bool get isConnected => true;

  @override
  RommService get service => fakeService;

  @override
  Future<bool> ensureAccountChecked() async {
    await duringCheck?.call();
    return check != null ? check!.future : accountChecked;
  }

  @override
  bool get accountCheckUnreachable => unreachable;

  @override
  int get accountSwitches => switches;

  void switchAccount() {
    switches++;
    notifyListeners();
  }
}

GameModel _game(
  String romname, {
  bool cloudSync = true,
  String system = 'snes',
}) => GameModel(
  romname: romname,
  realname: romname,
  name: romname,
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: '/roms/$system/$romname',
  systemFolderName: system,
  cloudSyncEnabled: cloudSync,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory saves;
  late _FakeRommService svc;
  late _FakeBrowse browse;
  late RomMSyncProvider provider;

  final chrono = _game('Chrono Trigger.sfc');
  // Linked, but its sync is off.
  final zelda = _game('Zelda.sfc', cloudSync: false);
  // Sync on, but not linked: not a RomM game.
  final mario = _game('Mario.sfc');
  // Its saves are on the PS2's shared memory card.
  final granTurismo = _game('Gran Turismo.iso', system: 'ps2');

  /// Every game has a save here that was never synced: one to upload.
  Future<List<LocalSaveFile>> locate(GameModel game) async {
    final name = game.systemFolderName == 'ps2'
        ? 'Mcd001.ps2'
        : '${game.romname}.srm';
    final file = File(p.join(saves.path, name));
    if (!file.existsSync()) await file.writeAsString('LOCAL');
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

  RomMSyncProvider build({bool autoSweep = false}) => RomMSyncProvider(
    browse,
    NeoSyncProvider(NeoSyncService()),
    locateSaves: locate,
    resolveTargets: (_, name) async => const [],
    listGames: () async => [chrono, zelda, mario],
    autoSweep: autoSweep,
    // Never within a test: the sweep is driven by hand.
    sweepStartupDelay: const Duration(days: 1),
  );

  setUp(() async {
    db = await helper.setUp();
    saves = await Directory.systemTemp.createTemp('neostation_romm_gate_');
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    for (final (game, id) in [(chrono, 7), (zelda, 8), (granTurismo, 11)]) {
      await RommSaveMapRepository.putMapping(
        source: RommLinkSource.download,
        romname: game.romname,
        systemFolder: game.systemFolderName!,
        rommRomId: id,
      );
    }
    svc = _FakeRommService();
    browse = _FakeBrowse(svc);
    provider = build();
  });

  tearDown(() async {
    await helper.tearDown();
    if (saves.existsSync()) await saves.delete(recursive: true);
  });

  test('a game\'s sync waits for the account check', () async {
    await provider.detectGameSaveFiles(chrono);

    expect(svc.listCalls, isEmpty);
    expect(
      provider.getGameSyncState(chrono.romname)?.status,
      isNot(GameSyncStatus.upToDate),
    );

    browse.accountChecked = true;
    await provider.detectGameSaveFiles(chrono);

    expect(svc.listCalls, [7]);
  });

  test('an unlinked game and a game with sync off stay disabled while the '
      'account is unchecked, and report no failed upload', () async {
    for (final game in [zelda, mario]) {
      await provider.syncGameSavesAfterClose(game);

      expect(
        provider.getGameSyncState(game.romname)?.status,
        GameSyncStatus.disabled,
        reason: game.romname,
      );
    }
    expect(provider.uploadFailures.value.games, isEmpty);
    expect(svc.listCalls, isEmpty);
  });

  test('a launch does not wait past its deadline for the account '
      'check', () async {
    browse.check = Completer<bool>();

    final result = await provider
        .syncGameSavesBeforeLaunch(
          chrono,
          deadline: SyncDeadline(const Duration(milliseconds: 50)),
        )
        .timeout(const Duration(seconds: 5));

    expect(result.success, isFalse);
    expect(svc.listCalls, isEmpty);
  });

  test('the upload sweep waits for the account check', () async {
    final result = await provider.retryPendingUploads();

    expect(result.success, isFalse);
    expect(result.error, SyncError.authRequired);
    expect(svc.listCalls, isEmpty);

    // The same sweep, checked, does look at the game's saves.
    browse.accountChecked = true;
    await provider.retryPendingUploads();
    expect(svc.listCalls, [7]);
  });

  test('a sweep that cannot reach the server for the check reports a network '
      'error', () async {
    browse.unreachable = true;

    final result = await provider.retryPendingUploads();

    expect(result.success, isFalse);
    expect(result.error, SyncError.networkError);
  });

  test('another account behind the connection drops what was known about '
      'each game\'s saves', () async {
    provider.dispose();
    provider = build(autoSweep: true);
    browse.accountChecked = true;
    await provider.syncGameSavesAfterClose(chrono);
    expect(provider.getGameSyncState(chrono.romname), isNotNull);
    expect(provider.uploadFailures.value.games, [chrono.name]);

    browse.switchAccount();

    expect(provider.getGameSyncState(chrono.romname), isNull);
    expect(provider.uploadFailures.value.games, isEmpty);
  });

  test('a game syncs through the link it has once the account is checked, '
      'not the one it had before', () async {
    // The check found another account: this game's link is now that
    // account's, to another id.
    browse.duringCheck = () => db.execute(
      'UPDATE app_romm_rom_map SET romm_rom_id = 99 WHERE romname = ?',
      [chrono.romname],
    );
    browse.accountChecked = true;

    await provider.detectGameSaveFiles(chrono);

    expect(svc.listCalls, [99]);
  });

  test('a game the account check leaves unlinked is not synced', () async {
    // The check set the last account's links aside.
    browse.duringCheck = () => db.execute('DELETE FROM app_romm_rom_map');
    browse.accountChecked = true;

    await provider.syncGameSavesAfterClose(chrono);

    expect(svc.listCalls, isEmpty);
    expect(
      provider.getGameSyncState(chrono.romname)?.status,
      GameSyncStatus.disabled,
    );
    expect(provider.uploadFailures.value.games, isEmpty);
  });

  test('another account behind the connection asks again for every save on '
      'the server', () async {
    provider.dispose();
    provider = build(autoSweep: true);
    browse.accountChecked = true;
    await provider.detectGameSaveFiles(granTurismo);
    await provider.detectGameSaveFiles(granTurismo);
    expect(svc.everySaveCalls, 1, reason: 'kept for a minute');

    browse.switchAccount();
    await provider.detectGameSaveFiles(granTurismo);

    expect(svc.everySaveCalls, 2);
  });
}
