import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart' as neo_sync;
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

// NEO-272: NeoSync lists a game's saves from the disk but skips any file over
// 10 MB, so a large save (a PS2 memory card from PCSX2 and its forks is 16, 32
// or 64 MB) was taken for missing, and the cloud's copy of the same name was
// downloaded straight over it, with only the single before-download copy kept.
// A cloud save is now never placed where something is already on disk that
// the listing didn't return: the save there stays as it is.

/// Lists [cloud], answers each download with [cloudBytes], and records each
/// upload and the cloud ids downloaded.
class _FakeNeoSync extends NeoSyncService {
  List<NeoSyncFile> cloud = [];
  List<int> cloudBytes = const [];
  bool downloadsFail = false;
  bool uploadsFail = false;
  final uploads = <String>[];
  final downloads = <String>[];

  /// Runs while a download is being fetched.
  void Function()? whileFetching;

  @override
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async =>
      {'success': true, 'files': List<NeoSyncFile>.of(cloud)};

  @override
  Future<Map<String, dynamic>> downloadFile(String fileId) async {
    downloads.add(fileId);
    whileFetching?.call();
    if (downloadsFail) return {'success': false, 'message': 'offline'};
    return {'success': true, 'data': cloudBytes};
  }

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
    if (uploadsFail) return {'success': false, 'message': 'offline'};
    return {'success': true};
  }
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;
}

GameModel _game(String rom, String system, String emulator) => GameModel(
  romname: rom,
  realname: rom,
  name: rom,
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: '/roms/$system/$rom',
  systemFolderName: system,
  emulatorName: emulator,
  cloudSyncEnabled: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  final dbHelper = DatabaseTestHelper();
  final bell = GlobalNotificationService();
  late Directory root;
  late String saves;
  late _FakeNeoSync service;
  late NeoSyncProvider provider;

  final cloudTime = DateTime(2026, 6, 1);
  const inCloud = [2, 2, 2, 2];

  /// One byte over the size the listing takes.
  const overCap = 10 * 1024 * 1024 + 1;

  for (final (system, raEmulator, cardName, cloudFolder) in [
    ('ps2', 'ps2.ra.lrps2', 'Mcd001.ps2', 'PS2'),
    ('dc', 'dc.ra.flycast', 'vmu_save_A1.bin', 'dc'),
  ]) {
    GameModel game() => _game('GameA.iso', system, raEmulator);

    NeoSyncFile cloudCard(
      String path,
      List<int> bytes, {
      String id = 'cloud-card',
      String type = 'shared',
      String? emulator,
    }) => NeoSyncFile(
      id: id,
      fileName: p.basename(path),
      filePath: path,
      fileSize: bytes.length,
      gameName: 'Shared',
      uploadedAt: cloudTime,
      fileModifiedAt: cloudTime,
      fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
      userId: 'player',
      checksum: service.calculateFileHash(bytes),
      type: type,
      emulator: emulator,
    );

    /// A card too large for the listing (sparse: it takes no space), marked
    /// in its first bytes so a write over it shows.
    File largeCard(String folder) {
      final file = File(p.join(folder, cardName))..createSync(recursive: true);
      final raf = file.openSync(mode: FileMode.write)
        ..writeFromSync([7, 7, 7, 7])
        ..truncateSync(overCap);
      raf.closeSync();
      return file;
    }

    void expectUntouched(File card) {
      expect(card.lengthSync(), overCap);
      expect(card.openSync().readSync(4), [7, 7, 7, 7]);
      expect(File('${card.path}.neosync.bak').existsSync(), isFalse);
    }

    Future<void> writeConfig() async {
      final retroArch = Directory(p.join(root.path, 'retroarch'))
        ..createSync(recursive: true);
      File(p.join(retroArch.path, 'retroarch.cfg')).writeAsStringSync(
        'savefile_directory = "$saves"\n'
        'savestate_directory = "${p.join(root.path, 'states')}"\n'
        'sort_savefiles_enable = "true"\n',
      );
      RetroArchConfigService().clearCache();
    }

    group('$system:', () {
      setUp(() async {
        bell.dismiss();
        final db = await dbHelper.setUp();
        root = await Directory.systemTemp.createTemp('neosync_unlisted_');
        saves = p.join(root.path, 'saves');
        Directory(saves).createSync();
        await writeConfig();
        await db.execute(
          'INSERT INTO user_emulator_config '
          '(emulator_unique_id, emulator_path, is_user_default) '
          'VALUES (?, ?, 1)',
          [raEmulator, p.join(root.path, 'retroarch', 'retroarch')],
        );
        await db.execute(
          'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
          'VALUES (?, ?, ?, ?)',
          [
            system,
            system,
            system,
            '{"sync": true, "android_sync_folder": ["{SYNC_DIR}"], '
                '"windows_sync_folder": ["{SYNC_DIR}"], '
                '"linux_sync_folder": ["{SYNC_DIR}"], '
                '"macos_sync_folder": ["{SYNC_DIR}"]}',
          ],
        );
        service = _FakeNeoSync();
        provider = NeoSyncProvider(service)..setAuthService(_SignedIn());
      });

      tearDown(() async {
        bell.dismiss();
        RetroArchConfigService().clearCache();
        await root.delete(recursive: true);
        await dbHelper.tearDown();
      });

      for (final (pass, run)
          in <(String, Future<void> Function(NeoSyncProvider))>[
            (
              'before a launch',
              (provider) => provider.syncGameSavesBeforeLaunch(
                game(),
                deadline: SyncDeadline(const Duration(minutes: 1)),
              ),
            ),
            (
              'after the game closes',
              (provider) => provider.syncGameSavesAfterClose(game()),
            ),
            (
              'when the game is selected',
              (provider) => provider.detectGameSaveFiles(game()),
            ),
          ]) {
        test('a card too large to list, the only save there, is not written '
            'over $pass', () async {
          final card = largeCard(p.join(saves, cloudFolder));
          service
            ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
            ..cloudBytes = inCloud;

          await run(provider);

          expectUntouched(card);
          expect(service.downloads, isEmpty, reason: 'not even fetched');
          expect(
            provider.getGameSyncState(game().romname)?.status,
            neo_sync.GameSyncStatus.upToDate,
          );
        });

        test('a card too large to list, beside a listed one, is not written '
            'over $pass', () async {
          final card = largeCard(p.join(saves, cloudFolder));
          // Another card of the game, small, the same here as in the cloud.
          final other = cardName.replaceFirst('1', '2');
          File(p.join(saves, cloudFolder, other))
            ..writeAsBytesSync(inCloud)
            ..setLastModifiedSync(cloudTime);
          service
            ..cloud = [
              cloudCard('$cloudFolder/$cardName', inCloud),
              cloudCard('$cloudFolder/$other', inCloud, id: 'cloud-other'),
            ]
            ..cloudBytes = inCloud;

          await run(provider);

          expectUntouched(card);
          expect(service.downloads, isNot(contains('cloud-card')));
          expect(
            provider.getGameSyncState(game().romname)?.status,
            neo_sync.GameSyncStatus.upToDate,
          );
        });
      }

      test('a card too large to list in a standalone emulator\'s folder is not '
          'written over', () async {
        final folder = p.join(root.path, 'standalone');
        await NeoSyncSaveFolderRepository.saveFolder(
          system,
          'standalone',
          folder,
        );
        final card = largeCard(folder);
        service
          ..cloud = [
            cloudCard(
              cardName,
              inCloud,
              type: 'custom',
              emulator: 'standalone',
            ),
          ]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expectUntouched(card);
        expect(service.downloads, isEmpty);
      });

      test('a link where the card goes is not written through', () async {
        final elsewhere = p.join(root.path, 'elsewhere', cardName);
        Directory(p.dirname(elsewhere)).createSync(recursive: true);
        Directory(p.join(saves, cloudFolder)).createSync(recursive: true);
        // Points at a file that isn't there: the listing can't read it.
        final link = Link(p.join(saves, cloudFolder, cardName))
          ..createSync(elsewhere);
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expect(File(elsewhere).existsSync(), isFalse);
        expect(link.targetSync(), elsewhere);
        expect(service.downloads, isEmpty);
      });

      test('a card that appears while the cloud\'s is fetched is not written '
          'over', () async {
        final target = p.join(saves, cloudFolder, cardName);
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud
          // An emulator creates its first card meanwhile.
          ..whileFetching = () => File(target)
            ..createSync(recursive: true)
            ..writeAsBytesSync([5, 5, 5, 5]);

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expect(File(target).readAsBytesSync(), [5, 5, 5, 5]);
        expect(
          Directory(p.dirname(target))
              .listSync()
              .map((e) => p.basename(e.path)),
          [cardName],
          reason: 'nothing left beside it',
        );
        // Nothing recorded for it: the card there is not the cloud's.
        expect(
          await SyncRepository.getSyncState(
            NeoSyncProvider.kSyncProviderId,
            target,
          ),
          isNull,
        );
        expect(
          provider.getGameSyncState(game().romname)?.status,
          neo_sync.GameSyncStatus.upToDate,
        );
      });

      test('a link where the download is first written is not written '
          'through', () async {
        final target = p.join(saves, cloudFolder, cardName);
        final elsewhere = File(p.join(root.path, 'elsewhere.bin'))
          ..writeAsBytesSync([3, 3, 3, 3]);
        Directory(p.dirname(target)).createSync(recursive: true);
        Link(neoSyncPartialPath(target)).createSync(elsewhere.path);
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expect(elsewhere.readAsBytesSync(), [3, 3, 3, 3]);
        expect(
          FileSystemEntity.typeSync(target, followLinks: false),
          FileSystemEntityType.notFound,
        );
        expect(
          provider.getGameSyncState(game().romname)?.status,
          neo_sync.GameSyncStatus.error,
        );
      });

      test('a download whose first place to be written is taken leaves '
          'nothing where the card goes, so the next sync fetches it '
          'again', () async {
        final target = p.join(saves, cloudFolder, cardName);
        // Where the download is written first, taken: the write fails.
        Directory(neoSyncPartialPath(target)).createSync(recursive: true);
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expect(
          FileSystemEntity.typeSync(target),
          FileSystemEntityType.notFound,
        );
        expect(
          provider.getGameSyncState(game().romname)?.status,
          neo_sync.GameSyncStatus.error,
        );

        Directory(neoSyncPartialPath(target)).deleteSync();
        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expect(File(target).readAsBytesSync(), inCloud);
        expect(File(neoSyncPartialPath(target)).existsSync(), isFalse);
      });

      test('a partial download left from before is replaced', () async {
        final target = p.join(saves, cloudFolder, cardName);
        File(neoSyncPartialPath(target))
          ..createSync(recursive: true)
          ..writeAsBytesSync([8, 8]);
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expect(File(target).readAsBytesSync(), inCloud);
        expect(File(neoSyncPartialPath(target)).existsSync(), isFalse);
      });

      test('a partial download left beside a card that is now there is '
          'cleared away, and the card is left as it is', () async {
        final card = largeCard(p.join(saves, cloudFolder));
        // From a write cut short before the card appeared.
        File(neoSyncPartialPath(card.path)).writeAsBytesSync([8, 8]);
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expectUntouched(card);
        expect(File(neoSyncPartialPath(card.path)).existsSync(), isFalse);
      });

      test('a link beside a card that is now there, where a download is '
          'first written, is left alone', () async {
        final card = largeCard(p.join(saves, cloudFolder));
        final elsewhere = File(p.join(root.path, 'elsewhere.bin'))
          ..writeAsBytesSync([3, 3, 3, 3]);
        final link = Link(neoSyncPartialPath(card.path))
          ..createSync(elsewhere.path);
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expectUntouched(card);
        expect(link.existsSync(), isTrue);
        expect(elsewhere.readAsBytesSync(), [3, 3, 3, 3]);
      });

      test('a card that isn\'t there is still downloaded', () async {
        service
          ..cloud = [cloudCard('$cloudFolder/$cardName', inCloud)]
          ..cloudBytes = inCloud;

        await provider.syncGameSavesBeforeLaunch(
          game(),
          deadline: SyncDeadline(const Duration(minutes: 1)),
        );

        expect(
          File(p.join(saves, cloudFolder, cardName)).readAsBytesSync(),
          inCloud,
        );
      });
    });
  }
}
