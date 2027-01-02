import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'support/engine_scenario_fakes.dart';
import 'support/engine_waiting_row.dart';

// NEO-375: a memory card a system's games share that the save sync engine met
// for the first time, and left waiting, is still a card this device never
// synced to the provider code from before the engine, were the switch lost:
// the server's card is taken at the next launch, this device's is kept as the
// kind of copy the tidy never removes, and nothing goes up. Read as a record,
// the engine's row made it a card changed on both sides, and the blank card a
// new device's emulator had just created went up over the real one.
// The same first syncs with no record are in
// test/{neosync,romm}_shared_card_first_sync_test.dart.

const _blank = [1, 1, 1, 1];
const _real = [2, 2, 2, 2];

class _FakeNeoSync extends NeoSyncService {
  List<NeoSyncFile> cloud = [];
  final uploads = <String>[];

  @override
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async =>
      {'success': true, 'files': List<NeoSyncFile>.of(cloud)};

  @override
  Future<Map<String, dynamic>> downloadFile(String fileId) async => {
    'success': true,
    'data': _real,
  };

  @override
  Future<Map<String, dynamic>> syncFile(
    File file,
    String gameName, {
    String? customFilename,
    String? systemId,
    String? emulatorId,
    String? gameHash,
    bool? isState,
    String? scope,
    String? type,
    SyncDeadline? Function()? deadline,
    Future<SaveIdentity?> Function()? identity,
  }) async {
    uploads.add(file.path);
    return {'success': true};
  }
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;
}

class _FakeRomm extends RommService {
  final uploads = <String>[];

  final _card = RommAsset(
    id: 1,
    romId: 1,
    fileName: 'Mcd001.ps2',
    fileSizeBytes: _real.length,
    isState: false,
    updatedAt: DateTime.utc(2026, 6),
    contentHash: md5.convert(_real).toString(),
    downloadPath: 'assets/1/Mcd001.ps2',
  );

  @override
  bool get playtimeSyncAvailable => false;

  @override
  Future<List<RommAsset>> listSaves({required int romId}) async => [
    if (romId == 1) _card,
  ];

  @override
  Future<List<RommAsset>> listAllSaves() async => [_card];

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
    uploads.add(file.path);
    return _card;
  }

  @override
  Future<RommAsset> updateSave(int assetId, File file) async {
    uploads.add(file.path);
    return _card;
  }

  @override
  Future<Uint8List> downloadAssetByPath(String downloadPath) async =>
      Uint8List.fromList(_real);
}

class _FakeBrowse extends RommProvider {
  _FakeBrowse(this.fakeService);

  final RommService fakeService;

  @override
  bool get isConnected => true;

  @override
  RommService get service => fakeService;
}

GameModel _game({String? emulator}) => GameModel(
  romname: 'GameA.iso',
  realname: 'GameA',
  name: 'GameA',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: '/roms/ps2/GameA.iso',
  systemFolderName: 'ps2',
  emulatorName: emulator,
  cloudSyncEnabled: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory root;
  late File card;

  setUp(() async {
    GlobalNotificationService().dismiss();
    db = await helper.setUp();
    root = await Directory.systemTemp.createTemp('engine_card_');
  });

  tearDown(() async {
    GlobalNotificationService().dismiss();
    SyncRepository.registerNeoSyncAccount(null);
    RetroArchConfigService().clearCache();
    await helper.tearDown();
    if (await root.exists()) await root.delete(recursive: true);
  });

  void writeCard(String path) => card = File(path)
    ..createSync(recursive: true)
    ..writeAsBytesSync(_blank)
    ..setLastModifiedSync(DateTime(2026, 9));

  /// Every kept copy beside the card.
  List<String> kept() => [
    for (final entry in card.parent.listSync())
      if (entry.path != card.path) entry.path,
  ];

  /// The server's card is here, this device's kept for good, nothing sent.
  Future<void> expectServersTaken(String provider, List<String> uploads) async {
    expect(uploads, isEmpty);
    expect(card.readAsBytesSync(), _real);
    final copy = kept().single;
    expect(File(copy).readAsBytesSync(), _blank);
    expect(parseKeptCopyPath(copy)?.savePath, card.path);
    expect(parseKeptCopyPath(copy)?.firstSync, isTrue);
    expect(
      (await SyncRepository.getSyncState(provider, card.path))?['file_hash'],
      md5.convert(_real).toString(),
    );
    expect(await db.query('app_sync_remotes'), hasLength(1));
  }

  /// Nothing moved, and the card is as it was.
  void expectLeftAlone(List<String> uploads) {
    expect(uploads, isEmpty);
    expect(card.readAsBytesSync(), _blank);
    expect(kept(), isEmpty);
  }

  for (final wait in EngineWait.values) {
    group('a card the engine left at ${wait.state.stored}', () {
      group('on NeoSync:', () {
        const kind = ServerKind.revisions;
        late _FakeNeoSync service;
        late NeoSyncProvider provider;
        final game = _game(emulator: 'ps2.ra.lrps2');

        setUp(() async {
          final saves = p.join(root.path, 'saves');
          final retroArch = p.join(root.path, 'retroarch');
          Directory(retroArch).createSync();
          File(p.join(retroArch, 'retroarch.cfg')).writeAsStringSync(
            'savefile_directory = "$saves"\n'
            'savestate_directory = "${p.join(root.path, 'states')}"\n'
            'sort_savefiles_enable = "true"\n',
          );
          RetroArchConfigService().clearCache();
          await db.insert('user_emulator_config', {
            'emulator_unique_id': 'ps2.ra.lrps2',
            'emulator_path': p.join(retroArch, 'retroarch'),
            'is_user_default': 1,
          });
          await db.insert('app_systems', {
            'id': 'ps2',
            'real_name': 'ps2',
            'folder_name': 'ps2',
            'neosync_json':
                '{"sync": true, "android_sync_folder": ["{SYNC_DIR}"], '
                '"windows_sync_folder": ["{SYNC_DIR}"], '
                '"linux_sync_folder": ["{SYNC_DIR}"], '
                '"macos_sync_folder": ["{SYNC_DIR}"]}',
          });
          writeCard(p.join(saves, 'LRPS2', 'Mcd001.ps2'));
          final cloudTime = DateTime(2026, 6);
          service = _FakeNeoSync();
          service.cloud = [
            NeoSyncFile(
              id: 'cloud-card',
              fileName: 'Mcd001.ps2',
              filePath: 'PS2/Mcd001.ps2',
              fileSize: _real.length,
              gameName: 'Shared',
              uploadedAt: cloudTime,
              fileModifiedAt: cloudTime,
              fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
              userId: 'user-1',
              checksum: service.calculateFileHash(_real),
              type: 'shared',
            ),
          ];
          SyncRepository.registerNeoSyncAccount(
            () async => kind.connection.account,
          );
          await putEngineRemote(
            db,
            card.path,
            await engineWaitingRemote(kind, wait),
          );
          provider = NeoSyncProvider(service)..setAuthService(_SignedIn());
        });

        test('a launch takes the server\'s and keeps this one for '
            'good', () async {
          await provider.syncGameSavesBeforeLaunch(
            game,
            deadline: SyncDeadline(const Duration(minutes: 1)),
          );
          await expectServersTaken('neosync', service.uploads);
        });

        test('the sync after a game leaves it alone', () async {
          await provider.syncGameSavesAfterClose(game);
          expectLeftAlone(service.uploads);
        });
      });

      group('on RomM:', () {
        const kind = ServerKind.rommLike;
        late _FakeRomm service;
        late RomMSyncProvider provider;
        final game = _game();

        setUp(() async {
          await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
          await RommSaveMapRepository.putMapping(
            source: RommLinkSource.download,
            romname: game.romname,
            systemFolder: 'ps2',
            rommRomId: 1,
          );
          writeCard(p.join(root.path, 'saves', 'Mcd001.ps2'));
          final account = kind.connection.account!;
          await db.insert('app_romm_link_scope', {
            'id': 1,
            'scope': account.key,
          });
          await putEngineRemote(
            db,
            card.path,
            await engineWaitingRemote(kind, wait),
          );
          service = _FakeRomm();
          provider = RomMSyncProvider(
            _FakeBrowse(service),
            NeoSyncProvider(NeoSyncService()),
            systemCardHome: (_) async => null,
            systemCardTarget: (_, _) async => null,
            locateSaves: (game) async => [
              LocalSaveFile(
                filePath: card.path,
                fileName: 'Mcd001.ps2',
                fileSize: card.statSync().size,
                lastModified: card.statSync().modified,
                gameName: game.name,
                isSynced: false,
                relativePath: 'saves/Mcd001.ps2',
              ),
            ],
            resolveTargets: (_, _) async => [card.path],
            listGames: () async => [game],
            autoSweep: false,
          );
        });

        test('a launch takes the server\'s and keeps this one for '
            'good', () async {
          await provider.syncGameSavesBeforeLaunch(
            game,
            deadline: SyncDeadline(const Duration(minutes: 1)),
          );
          await expectServersTaken('romm', service.uploads);
        });

        test('the sync after a game leaves it alone', () async {
          await provider.syncGameSavesAfterClose(game);
          expectLeftAlone(service.uploads);
        });

        test('the upload sweep leaves it alone', () async {
          await provider.retryPendingUploads();
          expectLeftAlone(service.uploads);
        });
      });
    });
  }
}
