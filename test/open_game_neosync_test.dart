import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:neostation/sync/i_sync_provider.dart';
import 'package:neostation/sync/open_game_guard.dart';
import 'package:neostation/sync/open_game_return.dart';
import 'package:neostation/sync/providers/neo_sync_adapter.dart';
import 'package:neostation/sync/sync_manager.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

// NEO-285: on Android, NeoStation coming back to the front was taken for the
// game closing. NeoSync's syncs after that (the highlight, the after-close
// sync, an upload that finds a newer cloud copy, a standalone folder's upload)
// then wrote the cloud's newer save over the file a still-running emulator
// had open; the emulator later wrote its own copy back. While a game may
// still be open, only its launch downloads its saves; the others leave them
// for that launch and still upload.

/// Lists [cloud], records uploads and downloads, and answers every download
/// with `cloud <id>`. An upload of a file named in [newerInCloud] finds a
/// newer cloud copy, as the server's check does, and writes it unless the
/// deadline it is handed has passed ([changedHereOnDownload]: what it says
/// of the save it replaced). Any other file is uploaded, as the server takes
/// a file whose time is newer than its copy's: an emulator writing an old
/// save back gives it a new time.
class _FakeNeoSync extends NeoSyncService {
  List<NeoSyncFile> cloud = [];
  final uploads = <String>[];
  final downloads = <String>[];
  final newerInCloud = <String>{};
  bool changedHereOnDownload = false;

  /// The deadline each upload was handed, by file name, asked only by the
  /// test (asking it here would count as a look).
  final deadlines = <String, SyncDeadline? Function()?>{};

  /// Run as an upload starts, with the deadline it was handed (before the
  /// upload asks it), and once it is done.
  Future<void> Function(String name, SyncDeadline? Function()? deadline)?
  onUpload;
  Future<void> Function(String name)? onUploaded;

  @override
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async =>
      {'success': true, 'files': List<NeoSyncFile>.of(cloud)};

  @override
  Future<Map<String, dynamic>> downloadFile(String fileId) async {
    downloads.add(fileId);
    return {'success': true, 'data': 'cloud $fileId'.codeUnits};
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
    final name = p.basename(file.path);
    deadlines[name] = deadline;
    await onUpload?.call(name, deadline);
    if (newerInCloud.contains(name)) {
      if (deadline?.call()?.isExpired ?? false) {
        return {'success': false, 'abandoned': true};
      }
      final before = calculateFileHash(await file.readAsBytes());
      await file.writeAsString('newer $name');
      await onUploaded?.call(name);
      return {
        'success': true,
        'skipped': true,
        'downloaded': true,
        'replacedHash': before,
        'replacedChangedHere': changedHereOnDownload,
      };
    }
    uploads.add(name);
    await onUploaded?.call(name);
    return {'success': true};
  }
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;
}

class _MemoryStore implements OpenGameStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String value) async => this.value = value;
}

GameModel _game(String rom, String system) => GameModel(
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
  cloudSyncEnabled: true,
);

String _md5(String text) => md5.convert(text.codeUnits).toString();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  final dbHelper = DatabaseTestHelper();
  late Directory gcFolder;
  late _FakeNeoSync service;
  late OpenGameGuard guard;
  late NeoSyncProvider provider;

  final game = _game('GameA.iso', 'gc');
  final cloudTime = DateTime(2026, 10, 1);

  NeoSyncFile cloudSave(String name, {DateTime? modified}) => NeoSyncFile(
    id: name,
    fileName: name,
    filePath: name,
    type: 'custom',
    fileSize: 4,
    gameName: name,
    uploadedAt: DateTime(2026, 10, 1),
    fileModifiedAtTimestamp: (modified ?? cloudTime).millisecondsSinceEpoch,
    userId: 'player',
    checksum: '',
    systemName: 'gc',
    emulator: 'dolphin',
  );

  File gcSave(String name) => File(p.join(gcFolder.path, name));

  /// The save as it was before the other device's newer one, older than it.
  /// [synced]: as this device last synced it (else never synced: changes not
  /// yet synced, as far as NeoSync can tell).
  Future<File> olderLocalSave({bool synced = true}) async {
    final save = gcSave('GameA.sav')
      ..writeAsStringSync('local save')
      ..setLastModifiedSync(DateTime(2026, 1, 1));
    if (synced) {
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        save.path,
        DateTime(2026, 1, 1).millisecondsSinceEpoch,
        DateTime(2025, 12, 1).millisecondsSinceEpoch,
        10,
        fileHash: _md5('local save'),
      );
    }
    return save;
  }

  Future<void> gameMayBeOpen() => guard.recordLaunch(
    package: 'org.dolphinemu.dolphinemu',
    romname: 'GameA.iso',
    systemFolder: 'gc',
    emulatorName: 'Dolphin',
  );

  GameSyncStatus? status() => provider.getGameSyncState('GameA.iso')?.status;

  List<String> cloudCopiesOf(File save) =>
      save.parent.listSync().whereType<File>().map((f) => f.path).where((path) {
        final name = parseKeptCopyPath(path);
        return name != null &&
            name.savePath == save.path &&
            name.source == KeptCopySource.otherDevice;
      }).toList();

  GlobalNotificationData? bellFor(File save) {
    for (final n in GlobalNotificationService().notifier.value) {
      if (n.id == 'open-game-ignored-download-${save.path}') return n;
    }
    return null;
  }

  setUp(() async {
    final db = await dbHelper.setUp();
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name, neosync_json) "
      "VALUES ('gc', 'GameCube', 'gc', '{\"sync\": true}')",
    );
    await db.execute(
      "INSERT INTO user_detected_systems (app_system_id, actual_folder_name) "
      "VALUES ('gc', 'gc')",
    );
    gcFolder = await Directory.systemTemp.createTemp('open_game_neosync_');
    await NeoSyncSaveFolderRepository.saveFolder(
      'gc',
      'dolphin',
      gcFolder.path,
    );
    service = _FakeNeoSync();
    guard = OpenGameGuard(
      store: _MemoryStore(),
      bootMarker: () async => 'count:1',
      recordsLaunches: true,
    );
    provider = NeoSyncProvider(service, openGames: guard)
      ..setAuthService(_SignedIn());
    GlobalNotificationService().dismiss();
  });

  tearDown(() async {
    GlobalNotificationService().dismiss();
    await gcFolder.delete(recursive: true);
    await dbHelper.tearDown();
  });

  test('a game not open: the highlight still downloads the newer cloud save, '
      'as before', () async {
    final local = await olderLocalSave();
    service.cloud = [cloudSave('GameA.sav')];

    await provider.detectGameSaveFiles(game);

    expect(local.readAsStringSync(), 'cloud GameA.sav');
  });

  group('a game that may still be open', () {
    setUp(gameMayBeOpen);

    test('the highlight downloads nothing over its save and shows it as left '
        'for a launch, not failed', () async {
      final local = await olderLocalSave();
      service.cloud = [cloudSave('GameA.sav')];

      await provider.detectGameSaveFiles(game);

      expect(local.readAsStringSync(), 'local save');
      expect(service.downloads, isEmpty);
      expect(status(), GameSyncStatus.cloudOnly);
    });

    test('a cloud save it has no copy of is not placed either', () async {
      service.cloud = [cloudSave('GameA.sav')];

      await provider.detectGameSaveFiles(game);

      expect(gcSave('GameA.sav').existsSync(), isFalse);
      expect(service.downloads, isEmpty, reason: 'not even fetched');
      expect(status(), GameSyncStatus.cloudOnly);
    });

    test('the sync after it closed uploads what changed', () async {
      gcSave('GameA.sav').writeAsStringSync('played here');

      await provider.syncGameSavesAfterClose(game);

      expect(service.uploads, contains('GameA.sav'));
      expect(service.downloads, isEmpty);
    });

    test('an upload that finds a newer cloud copy writes nothing and is left '
        'for a launch, not failed', () async {
      final local = gcSave('GameA.sav')..writeAsStringSync('played here');
      service.newerInCloud.add('GameA.sav');

      await provider.detectGameSaveFiles(game);

      expect(local.readAsStringSync(), 'played here');
      expect(status(), GameSyncStatus.cloudOnly);
    });

    test('turning cloud sync on downloads nothing over its save', () async {
      final local = await olderLocalSave();
      service.cloud = [cloudSave('GameA.sav')];

      // What the Cloud sync toggle runs: the launch sync, with no launch.
      await NeoSyncAdapter(provider).syncGameSavesBeforeLaunch(game);

      expect(local.readAsStringSync(), 'local save');
      expect(service.downloads, isEmpty);
      expect(status(), GameSyncStatus.cloudOnly, reason: 'left for a launch');
    });

    test("a standalone folder's upload that finds a newer cloud copy writes "
        'nothing and is not a failure', () async {
      await (await SqliteService.getDatabase()).execute(
        'INSERT INTO user_roms (app_system_id, app_emulator_unique_id, '
        'app_emulator_os_id, filename, rom_path, cloud_sync_enabled) '
        "VALUES ('gc', 'gc.dolphin', 3, 'GameA.iso', '/roms/gc/GameA.iso', 1)",
      );
      final local = gcSave('GameA.sav')..writeAsStringSync('played here');
      service.newerInCloud.add('GameA.sav');

      final outcome = await provider.syncCustomSaveFolder('gc', 'dolphin');

      expect(local.readAsStringSync(), 'played here');
      expect(outcome, CustomFolderUploadOutcome.uploaded);
      expect(provider.savesLeftForLaunchFiles, 1);
      expect(provider.leftForLaunchFiles, 0, reason: "no memory card");
    });

    group('its launch', () {
      Future<void> launch() => provider.syncGameSavesBeforeLaunch(
        game,
        deadline: SyncDeadline(const Duration(minutes: 1)),
      );

      test('downloads the newer cloud save, keeps the cloud copy in Save '
          'history and records the download', () async {
        final local = await olderLocalSave();
        service.cloud = [cloudSave('GameA.sav')];

        await launch();

        expect(local.readAsStringSync(), 'cloud GameA.sav');
        final kept = cloudCopiesOf(local);
        expect(kept, hasLength(1));
        expect(File(kept.single).readAsStringSync(), 'cloud GameA.sav');
        final download = guard.downloadsOf('GameA.iso', 'gc').single;
        expect(download.providerId, NeoSyncProvider.kSyncProviderId);
        expect(download.path, local.path);
        expect(download.beforeHash, _md5('local save'));
        expect(download.downloadedHash, _md5('cloud GameA.sav'));
      });

      test('an upload that took a newer cloud copy is kept and recorded '
          'too', () async {
        final local = gcSave('GameA.sav')..writeAsStringSync('played here');
        service.newerInCloud.add('GameA.sav');

        await launch();

        expect(local.readAsStringSync(), 'newer GameA.sav');
        final kept = cloudCopiesOf(local);
        expect(kept, hasLength(1));
        expect(File(kept.single).readAsStringSync(), 'newer GameA.sav');
        final download = guard.downloadsOf('GameA.iso', 'gc').single;
        expect(download.beforeHash, _md5('played here'));
        expect(download.downloadedHash, _md5('newer GameA.sav'));
      });

      test('the emulator ignored it (the save back to its old bytes): not '
          'uploaded, the bell says so, and the next launch downloads the '
          'cloud save again', () async {
        final local = await olderLocalSave();
        service.cloud = [cloudSave('GameA.sav')];
        await launch();
        // The emulator, still holding the old save, writes it back.
        local.writeAsStringSync('local save');

        final ignored = await OpenGameReturn.checkLaunchDownloads(
          guard: guard,
          providerFor: (_) => NeoSyncAdapter(provider),
        );
        await provider.syncGameSavesAfterClose(game);

        expect(ignored, 1);
        expect(service.uploads, isEmpty, reason: 'not over the cloud copy');
        expect(local.readAsStringSync(), 'local save');
        expect(status(), GameSyncStatus.cloudOnly);
        expect(guard.downloadsOf('GameA.iso', 'gc'), isEmpty);
        final bell = bellFor(local);
        expect(bell, isNotNull);
        expect(bell!.title, game.name);
        expect(
          bell.message,
          AppLocale.openGameIgnoredDownload.getStringForCurrentLocale(),
        );

        service.downloads.clear();
        await launch();

        expect(service.downloads, contains('GameA.sav'));
        expect(local.readAsStringSync(), 'cloud GameA.sav');
      });

      test('a save changed since the download is uploaded as usual, with '
          'the cloud copy kept', () async {
        final local = await olderLocalSave();
        service.cloud = [cloudSave('GameA.sav')];
        await launch();
        local.writeAsStringSync('played after the download');

        final ignored = await OpenGameReturn.checkLaunchDownloads(
          guard: guard,
          providerFor: (_) => NeoSyncAdapter(provider),
        );
        await provider.syncGameSavesAfterClose(game);

        expect(ignored, 0);
        expect(guard.downloadsOf('GameA.iso', 'gc'), isEmpty);
        expect(service.uploads, contains('GameA.sav'));
        expect(cloudCopiesOf(local), hasLength(1));
        expect(bellFor(local), isNull);
      });

      test('a save still holding the download is checked again at the next '
          'return', () async {
        final local = await olderLocalSave();
        service.cloud = [cloudSave('GameA.sav')];
        await launch();

        final ignored = await OpenGameReturn.checkLaunchDownloads(
          guard: guard,
          providerFor: (_) => NeoSyncAdapter(provider),
        );

        expect(ignored, 0);
        expect(guard.downloadsOf('GameA.iso', 'gc'), hasLength(1));
        expect(local.readAsStringSync(), 'cloud GameA.sav');
      });

      // NEO-320: with no NeoSync account known (offline before any sign-in
      // was confirmed, or signed out), or another account signed in than the
      // one the save was downloaded under, nothing is written and the entry
      // is kept, so a later check, with that account, does it.
      group("with NeoSync's account told by a resolver", () {
        final account = SyncScope.neoSync('player');

        setUp(() {
          SyncRepository.registerNeoSyncAccount(() async => account);
        });

        tearDown(() => SyncRepository.registerNeoSyncAccount(null));

        /// A check while no account is known, then the account known again.
        Future<int> checkAtStart() async {
          SyncRepository.registerNeoSyncAccount(() async => null);
          try {
            return await OpenGameReturn.checkLaunchDownloads(
              guard: guard,
              providerFor: (_) => NeoSyncAdapter(provider),
            );
          } finally {
            SyncRepository.registerNeoSyncAccount(() async => account);
          }
        }

        test('NeoSync tells the check it can write no record', () async {
          final adapter = NeoSyncAdapter(provider);
          expect(await adapter.canRecordLaunchDownloadsFor(null), isTrue);
          expect(
            await adapter.canRecordLaunchDownloadsFor(account.key),
            isTrue,
          );
          expect(
            await adapter.canRecordLaunchDownloadsFor('neosync-user:other'),
            isFalse,
          );
          SyncRepository.registerNeoSyncAccount(() async => null);
          expect(await adapter.canRecordLaunchDownloadsFor(null), isFalse);
          expect(
            await adapter.canRecordLaunchDownloadsFor(account.key),
            isFalse,
          );
        });

        test('its launch download is recorded with the signed-in '
            'account', () async {
          await olderLocalSave();
          service.cloud = [cloudSave('GameA.sav')];
          await launch();

          expect(guard.downloads.single.account, account.key);
        });

        test('under another account, a save the emulator wrote back is left '
            "alone, writing that account no record; the first account's "
            'check resets it', () async {
          final local = await olderLocalSave();
          service.cloud = [cloudSave('GameA.sav')];
          await launch();
          local.writeAsStringSync('local save');
          final other = SyncScope.neoSync('someone-else');
          SyncRepository.registerNeoSyncAccount(() async => other);

          final ignored = await OpenGameReturn.checkLaunchDownloads(
            guard: guard,
            providerFor: (_) => NeoSyncAdapter(provider),
          );

          expect(ignored, 0);
          expect(guard.downloads, hasLength(1));
          expect(bellFor(local), isNull);
          final db = await SqliteService.getDatabase();
          expect(
            await db.query(
              'app_sync_remotes',
              where: 'scope = ?',
              whereArgs: [other.key],
            ),
            isEmpty,
          );

          SyncRepository.registerNeoSyncAccount(() async => account);
          expect(
            await OpenGameReturn.checkLaunchDownloads(
              guard: guard,
              providerFor: (_) => NeoSyncAdapter(provider),
            ),
            1,
          );
          expect(guard.downloads, isEmpty);
          final record = await SyncRepository.getSyncState(
            NeoSyncProvider.kSyncProviderId,
            local.path,
          );
          expect(record?['cloud_updated_at'], 0, reason: 'download again');
          expect(record?['file_hash'], _md5('local save'));
        });

        test('a save the emulator wrote back is left for the next check, '
            'which resets it', () async {
          final local = await olderLocalSave();
          service.cloud = [cloudSave('GameA.sav')];
          await launch();
          local.writeAsStringSync('local save');

          expect(await checkAtStart(), 0);
          expect(guard.downloadsOf('GameA.iso', 'gc'), hasLength(1));
          expect(bellFor(local), isNull);

          final ignored = await OpenGameReturn.checkLaunchDownloads(
            guard: guard,
            providerFor: (_) => NeoSyncAdapter(provider),
          );

          expect(ignored, 1);
          expect(guard.downloadsOf('GameA.iso', 'gc'), isEmpty);
          final record = await SyncRepository.getSyncState(
            NeoSyncProvider.kSyncProviderId,
            local.path,
          );
          expect(record?['cloud_updated_at'], 0, reason: 'download again');
          expect(record?['file_hash'], _md5('local save'));
        });

        test('a save with changes not yet synced, written back, is left for '
            'the next check too', () async {
          final local = await olderLocalSave(synced: false);
          service.cloud = [cloudSave('GameA.sav')];
          await launch();
          expect(guard.downloads.single.unsyncedHere, isTrue);
          local.writeAsStringSync('local save');

          expect(await checkAtStart(), 0);
          expect(guard.downloads, hasLength(1));

          await OpenGameReturn.checkLaunchDownloads(
            guard: guard,
            providerFor: (_) => NeoSyncAdapter(provider),
          );

          expect(guard.downloads, isEmpty);
          final record = await SyncRepository.getSyncState(
            NeoSyncProvider.kSyncProviderId,
            local.path,
          );
          expect(record?['local_modified_at'], 0, reason: 'changed on both');
          expect(record?['file_hash'], isNull);
        });
      });

      test('a save never synced from here, written back: not taken for an '
          'ignored download; it goes up, with the cloud copy kept as a dated '
          'copy, as for any save changed on both sides', () async {
        final local = await olderLocalSave(synced: false);
        service.cloud = [cloudSave('GameA.sav')];
        await launch();
        expect(guard.downloads.single.unsyncedHere, isTrue);
        local.writeAsStringSync('local save');

        final ignored = await OpenGameReturn.checkLaunchDownloads(
          guard: guard,
          providerFor: (_) => NeoSyncAdapter(provider),
        );

        await provider.syncGameSavesAfterClose(game);

        expect(ignored, 0);
        expect(bellFor(local), isNull);
        expect(guard.downloads, isEmpty);
        expect(service.uploads, ['GameA.sav']);
        final dated = cloudCopiesOf(local)
            .where((c) => !parseKeptCopyPath(c)!.launch)
            .toList();
        expect(dated, hasLength(1), reason: 'counted, not the launch copy');
        expect(File(dated.single).readAsStringSync(), 'cloud GameA.sav');
      });

      test('an upload that took a newer cloud copy over changes not yet '
          'synced records them as such', () async {
        gcSave('GameA.sav').writeAsStringSync('played here');
        service.newerInCloud.add('GameA.sav');
        service.changedHereOnDownload = true;

        await launch();

        expect(guard.downloads.single.unsyncedHere, isTrue);
      });

      test('a later launch replaces its launch copy', () async {
        final local = await olderLocalSave();
        service.cloud = [cloudSave('GameA.sav')];
        await launch();
        // A NeoStation started later, so the cloud list is fetched again.
        provider = NeoSyncProvider(service, openGames: guard)
          ..setAuthService(_SignedIn());
        // The cloud's next copy of the same save, under a new id.
        service.cloud = [
          NeoSyncFile(
            id: 'GameA.sav v2',
            fileName: 'GameA.sav',
            filePath: 'GameA.sav',
            type: 'custom',
            fileSize: 4,
            gameName: 'GameA.sav',
            uploadedAt: DateTime(2026, 10, 5),
            fileModifiedAtTimestamp: DateTime(
              2026,
              10,
              5,
            ).millisecondsSinceEpoch,
            userId: 'player',
            checksum: '',
            systemName: 'gc',
            emulator: 'dolphin',
          ),
        ];

        await launch();

        expect(local.readAsStringSync(), 'cloud GameA.sav v2');
        final kept = cloudCopiesOf(local);
        expect(kept, hasLength(1));
        expect(File(kept.single).readAsStringSync(), 'cloud GameA.sav v2');
        expect(guard.downloads.single.beforeHash, _md5('local save'));
      });

      test(
        'a download of the bytes the save already holds (no cloud '
        'checksum to tell first) keeps no copy and records nothing',
        () async {
          final local = gcSave('GameA.sav')
            ..writeAsStringSync('cloud GameA.sav')
            ..setLastModifiedSync(DateTime(2026, 1, 1));
          service.cloud = [cloudSave('GameA.sav')];

          await launch();

          expect(service.downloads, contains('GameA.sav'));
          expect(local.readAsStringSync(), 'cloud GameA.sav');
          expect(cloudCopiesOf(local), isEmpty);
          expect(guard.downloads, isEmpty);
        },
      );
    });

    test('a cloud save it has no copy of, beside one in sync, is not even '
        'fetched, and the game is left for a launch, not failed', () async {
      gcSave('GameA.sav').writeAsStringSync('in sync');
      // In sync: the cloud copy's checksum is the save's.
      service.cloud = [
        NeoSyncFile(
          id: 'GameA.sav',
          fileName: 'GameA.sav',
          filePath: 'GameA.sav',
          type: 'custom',
          fileSize: 7,
          gameName: 'GameA.sav',
          uploadedAt: DateTime(2026, 10, 1),
          fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
          userId: 'player',
          checksum: _md5('in sync'),
          systemName: 'gc',
          emulator: 'dolphin',
        ),
        cloudSave('GameA.srm'),
      ];

      await provider.detectGameSaveFiles(game);

      expect(service.downloads, isEmpty);
      expect(gcSave('GameA.srm').existsSync(), isFalse);
      expect(status(), GameSyncStatus.cloudOnly);
    });

    group("a standalone folder's upload", () {
      setUp(() async {
        await (await SqliteService.getDatabase()).execute(
          'INSERT INTO user_roms (app_system_id, app_emulator_unique_id, '
          'app_emulator_os_id, filename, rom_path, cloud_sync_enabled) '
          "VALUES ('gc', 'gc.dolphin', 3, 'GameA.iso', '/roms/gc/GameA.iso', 1)",
        );
      });

      test('does not send a save the emulator wrote back over an ignored '
          'download (its record reset), newer by its time, with no cloud copy '
          'left', () async {
        final local = gcSave('GameA.sav')..writeAsStringSync('old save');
        await provider.rebaselineIgnoredDownload(local.path);

        final outcome = await provider.syncCustomSaveFolder('gc', 'dolphin');

        expect(service.uploads, isEmpty);
        expect(outcome, CustomFolderUploadOutcome.uploaded);
        expect(provider.savesLeftForLaunchFiles, 1);
        expect(provider.leftForLaunchFiles, 0, reason: "no memory card");
      });

      test(
        'does not send a save whose cloud copy is newer, nor fetch it',
        () async {
          await olderLocalSave();
          service.cloud = [cloudSave('GameA.sav')];

          final outcome = await provider.syncCustomSaveFolder('gc', 'dolphin');

          expect(service.uploads, isEmpty);
          expect(service.downloads, isEmpty);
          expect(outcome, CustomFolderUploadOutcome.uploaded);
          expect(provider.savesLeftForLaunchFiles, 1);
          expect(provider.leftForLaunchFiles, 0, reason: "no memory card");
        },
      );

      test('still sends what changed here', () async {
        gcSave('GameA.sav').writeAsStringSync('played here');

        await provider.syncCustomSaveFolder('gc', 'dolphin');

        expect(service.uploads, ['GameA.sav']);
      });
    });
  });

  test("a standalone folder's upload never sends a save whose record was "
      'reset for the next launch, even once its game is closed', () async {
    await (await SqliteService.getDatabase()).execute(
      'INSERT INTO user_roms (app_system_id, app_emulator_unique_id, '
      'app_emulator_os_id, filename, rom_path, cloud_sync_enabled) '
      "VALUES ('gc', 'gc.dolphin', 3, 'GameA.iso', '/roms/gc/GameA.iso', 1)",
    );
    final local = gcSave('GameA.sav')..writeAsStringSync('old save');
    await provider.rebaselineIgnoredDownload(local.path);
    service.cloud = [cloudSave('GameA.sav')];

    final outcome = await provider.syncCustomSaveFolder('gc', 'dolphin');

    expect(guard.mayBeOpen('GameA.iso', 'gc'), isFalse);
    expect(service.uploads, isEmpty);
    expect(outcome, CustomFolderUploadOutcome.uploaded);
    expect(provider.savesLeftForLaunchFiles, 1);
    expect(provider.leftForLaunchFiles, 0, reason: "no memory card");
  });

  test('the next launch checks first, so its pre-launch sync never sends a '
      'save the emulator wrote back over the last launch download, and '
      'downloads the cloud copy again', () async {
    final adapter = NeoSyncAdapter(provider);
    SyncManager.instance.register(adapter);
    addTearDown(
      () => SyncManager.instance.unregister(NeoSyncAdapter.kProviderId),
    );
    await gameMayBeOpen();
    final local = await olderLocalSave();
    service.cloud = [cloudSave('GameA.sav')];
    await provider.syncGameSavesBeforeLaunch(
      game,
      deadline: SyncDeadline(const Duration(minutes: 1)),
    );
    // The emulator writes the old save back, with a new time; NeoStation is
    // started again (a fresh cloud list) and the game launched.
    local.writeAsStringSync('local save');
    provider = NeoSyncProvider(service, openGames: guard)
      ..setAuthService(_SignedIn());
    service.downloads.clear();

    await OpenGameReturn.syncBeforeLaunch(
      game,
      NeoSyncAdapter(provider),
      guard: guard,
    );

    expect(service.uploads, isEmpty);
    expect(service.downloads, contains('GameA.sav'));
    expect(local.readAsStringSync(), 'cloud GameA.sav');
  });

  test('the highlight checks first, so it never sends a save the emulator '
      'wrote back over its launch download', () async {
    final adapter = NeoSyncAdapter(provider);
    SyncManager.instance.register(adapter);
    addTearDown(
      () => SyncManager.instance.unregister(NeoSyncAdapter.kProviderId),
    );
    await gameMayBeOpen();
    final local = await olderLocalSave();
    service.cloud = [cloudSave('GameA.sav')];
    await provider.syncGameSavesBeforeLaunch(
      game,
      deadline: SyncDeadline(const Duration(minutes: 1)),
    );
    // The emulator writes the old save back, with a new time.
    local.writeAsStringSync('local save');

    await provider.detectGameSaveFiles(game);

    expect(service.uploads, isEmpty);
    expect(guard.downloads, isEmpty);
    expect(bellFor(local), isNotNull);
    expect(status(), GameSyncStatus.cloudOnly);
  });

  test(
    'a game launched from Last Played or search (named without its '
    'extension) still gets its return sync, under the list\'s name',
    () async {
      await (await SqliteService.getDatabase()).execute(
        'INSERT INTO user_roms (app_system_id, app_emulator_unique_id, '
        'app_emulator_os_id, filename, rom_path, cloud_sync_enabled) '
        "VALUES ('gc', 'gc.dolphin', 3, 'GameA.iso', '/roms/gc/GameA.iso', 1)",
      );
      await guard.recordLaunch(
        package: 'org.dolphinemu.dolphinemu',
        romname: 'GameA',
        systemFolder: 'gc',
        romPath: '/roms/gc/GameA.iso',
      );
      final sync = _AfterCloseOnly();
      OpenGameReturn.resetForTesting();
      addTearDown(OpenGameReturn.resetForTesting);

      await OpenGameReturn.runReturnSync(guard: guard, provider: sync);

      expect(sync.afterClose, ['GameA.iso']);
    },
  );

  test('a launch that goes ahead while the save is being backed up writes '
      'nothing over it', () async {
    final local = await olderLocalSave();
    service.cloud = [cloudSave('GameA.sav')];

    await provider.syncGameSavesBeforeLaunch(
      game,
      // Open when the file is in, passed by the time it would be written.
      deadline: _ScriptedDeadline(1),
    );

    expect(local.readAsStringSync(), 'local save');
    expect(service.downloads, contains('GameA.sav'));
  });

  // NEO-372: a custom folder's file is named after no game (a Dolphin GCI, a
  // PPSSPP save folder), so a game that may still be open never held it: the
  // folder's sync wrote a newer cloud copy over the file a paused emulator
  // had open. While a launch the guard keeps went through one of the folder
  // emulator's Android packages, its newer cloud copies are left alone; this
  // device's newer files still upload.
  group("a standalone folder whose emulator may still be open", () {
    const dolphinId = 'gc.org.dolphinemu.dolphinemu';
    const dolphinPackage = 'org.dolphinemu.dolphinemu';
    late Directory dolphinFolder;

    NeoSyncFile folderCloudSave(String name) => NeoSyncFile(
      id: name,
      fileName: name,
      filePath: name,
      type: 'custom',
      fileSize: 4,
      gameName: name,
      uploadedAt: DateTime(2026, 10, 1),
      fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
      userId: 'player',
      checksum: '',
      systemName: 'gc',
      emulator: dolphinId,
    );

    File folderFile(String name) => File(p.join(dolphinFolder.path, name));

    /// A folder file as this device last synced it, older than the cloud's.
    Future<File> syncedFolderFile(String name) async {
      final file = folderFile(name)
        ..writeAsStringSync('local card')
        ..setLastModifiedSync(DateTime(2026, 1, 1));
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        file.path,
        DateTime(2026, 1, 1).millisecondsSinceEpoch,
        DateTime(2025, 12, 1).millisecondsSinceEpoch,
        10,
        fileHash: _md5('local card'),
      );
      return file;
    }

    Future<void> launched(String package) => guard.recordLaunch(
      package: package,
      romname: 'Other.iso',
      systemFolder: 'gc',
      emulatorName: 'Some emulator',
    );

    setUp(() async {
      final db = await SqliteService.getDatabase();
      await db.execute("INSERT INTO app_os (id, name) VALUES (1, 'linux')");
      await db.execute("INSERT INTO app_os (id, name) VALUES (2, 'android')");
      await db.execute(
        'INSERT INTO app_emulators (system_id, os_id, name, '
        'unique_identifier, android_package_name) VALUES '
        "('gc', 2, 'Dolphin', '$dolphinId', '$dolphinPackage'), "
        "('gc', 2, 'RetroArch Dolphin', 'gc.ra64.dolphin', "
        "'com.retroarch.aarch64'), "
        "('gc', 2, 'No package', 'gc.no.package', NULL)",
      );
      dolphinFolder = await Directory.systemTemp.createTemp(
        'open_game_neosync_folder_',
      );
      await NeoSyncSaveFolderRepository.saveFolder(
        'gc',
        dolphinId,
        dolphinFolder.path,
      );
    });

    tearDown(() async {
      await dolphinFolder.delete(recursive: true);
    });

    group("after a launch through the folder emulator's package", () {
      setUp(() => launched(dolphinPackage));

      test('a newer cloud copy is neither written nor fetched, and is left, '
          'not failed', () async {
        final local = await syncedFolderFile('GALE01.gci');
        service.cloud = [folderCloudSave('GALE01.gci')];
        service.newerInCloud.add('GALE01.gci');

        final outcome = await provider.syncCustomSaveFolder('gc', dolphinId);

        expect(local.readAsStringSync(), 'local card');
        expect(service.downloads, isEmpty, reason: 'not even fetched');
        expect(service.uploads, isEmpty);
        expect(outcome, CustomFolderUploadOutcome.uploaded);
        expect(provider.heldForOpenEmulatorFiles, 1);
        expect(
          provider.savesLeftForLaunchFiles,
          0,
          reason: 'no launch takes it',
        );
        expect(provider.leftForLaunchFiles, 0, reason: 'no memory card');
        expect(
          provider.processedItems,
          contains(
            'Left while its emulator may still be open: GALE01.gci (the '
            'cloud copy is newer)',
          ),
        );
      });

      test("the next folder's upload starts its count afresh", () async {
        await syncedFolderFile('GALE01.gci');
        service.cloud = [folderCloudSave('GALE01.gci')];
        service.newerInCloud.add('GALE01.gci');
        await provider.syncCustomSaveFolder('gc', dolphinId);
        expect(provider.heldForOpenEmulatorFiles, 1);

        // The other folder of the system holds nothing.
        await provider.syncCustomSaveFolder('gc', 'dolphin');

        expect(provider.heldForOpenEmulatorFiles, 0);
      });

      test('a file changed here still uploads, and the upload is handed a '
          'deadline that has passed', () async {
        folderFile('GALE01.gci').writeAsStringSync('played here');

        await provider.syncCustomSaveFolder('gc', dolphinId);

        expect(service.uploads, ['GALE01.gci']);
        expect(service.deadlines['GALE01.gci']?.call()?.isExpired, isTrue);
      });

      test('an upload that finds a newer cloud copy writes nothing and is '
          'left, not failed', () async {
        final local = folderFile('GALE01.gci')
          ..writeAsStringSync('played here');
        service.newerInCloud.add('GALE01.gci');

        final outcome = await provider.syncCustomSaveFolder('gc', dolphinId);

        expect(local.readAsStringSync(), 'played here');
        expect(outcome, CustomFolderUploadOutcome.uploaded);
        expect(provider.heldForOpenEmulatorFiles, 1);
        expect(provider.savesLeftForLaunchFiles, 0);
        expect(
          provider.processedItems,
          contains('Left while its emulator may still be open: GALE01.gci'),
        );
      });

      test('the automatic upload of every folder writes no newer cloud copy '
          'either', () async {
        final local = folderFile('GALE01.gci')
          ..writeAsStringSync('played here');
        service.newerInCloud.add('GALE01.gci');

        await provider.autoSyncUploads();

        expect(local.readAsStringSync(), 'played here');
        expect(service.deadlines['GALE01.gci']?.call()?.isExpired, isTrue);
      });
    });

    test('a launch through its package that starts during the sync holds the '
        'files after it', () async {
      final first = await syncedFolderFile('GALE01.gci');
      final second = await syncedFolderFile('GALE02.gci');
      service.cloud = [
        folderCloudSave('GALE01.gci'),
        folderCloudSave('GALE02.gci'),
      ];
      service.newerInCloud.addAll(['GALE01.gci', 'GALE02.gci']);
      // The user starts Dolphin once the first file is written.
      service.onUploaded = (_) async {
        service.onUploaded = null;
        await launched(dolphinPackage);
      };

      final outcome = await provider.syncCustomSaveFolder('gc', dolphinId);

      final contents = [first.readAsStringSync(), second.readAsStringSync()];
      expect(
        contents.where((c) => c.startsWith('newer ')),
        hasLength(1),
        reason: 'only the file before the launch takes the cloud copy',
      );
      expect(contents, contains('local card'));
      expect(provider.heldForOpenEmulatorFiles, 1);
      expect(outcome, CustomFolderUploadOutcome.uploaded);
    });

    test("a running launch's own deadline wins over the folder's hold", () async {
      await launched(dolphinPackage);
      await (await SqliteService.getDatabase()).execute(
        'INSERT INTO user_roms (app_system_id, app_emulator_unique_id, '
        'app_emulator_os_id, filename, rom_path, cloud_sync_enabled) '
        "VALUES ('gc', '$dolphinId', 2, 'GameB.iso', '/roms/gc/GameB.iso', 1)",
      );
      folderFile('GameB.sav').writeAsStringSync('played here');
      final launchDeadline = SyncDeadline(const Duration(minutes: 1));
      Future<void>? launch;
      SyncDeadline? handed;
      // GameB is launched while the folder's upload of its save is out.
      service.onUpload = (name, deadline) async {
        service.onUpload = null;
        launch = provider.syncGameSavesBeforeLaunch(
          _game('GameB.iso', 'gc'),
          deadline: launchDeadline,
        );
        handed = deadline?.call();
      };

      await provider.syncCustomSaveFolder('gc', dolphinId);
      await launch;

      expect(handed, same(launchDeadline));
    });

    test('when the emulator packages cannot be read, a launch the guard keeps '
        'holds the folder', () async {
      final local = await syncedFolderFile('GALE01.gci');
      service.cloud = [folderCloudSave('GALE01.gci')];
      service.newerInCloud.add('GALE01.gci');
      await launched('com.retroarch.aarch64');
      await (await SqliteService.getDatabase()).execute(
        'DROP TABLE app_emulators',
      );

      await provider.syncCustomSaveFolder('gc', dolphinId);

      expect(local.readAsStringSync(), 'local card');
      expect(provider.heldForOpenEmulatorFiles, 1);
    });

    test('when the emulator packages cannot be read and no launch is kept, '
        'the newer cloud copy is written, as before', () async {
      final local = await syncedFolderFile('GALE01.gci');
      service.cloud = [folderCloudSave('GALE01.gci')];
      service.newerInCloud.add('GALE01.gci');
      await (await SqliteService.getDatabase()).execute(
        'DROP TABLE app_emulators',
      );

      await provider.syncCustomSaveFolder('gc', dolphinId);

      expect(local.readAsStringSync(), 'newer GALE01.gci');
      expect(provider.heldForOpenEmulatorFiles, 0);
    });

    test('a launch through another package (RetroArch, on the same system) '
        'does not hold the folder', () async {
      await launched('com.retroarch.aarch64');
      final local = await syncedFolderFile('GALE01.gci');
      service.cloud = [folderCloudSave('GALE01.gci')];
      service.newerInCloud.add('GALE01.gci');

      await provider.syncCustomSaveFolder('gc', dolphinId);

      expect(local.readAsStringSync(), 'newer GALE01.gci');
      expect(provider.savesLeftForLaunchFiles, 0);
      expect(provider.heldForOpenEmulatorFiles, 0);
      expect(service.deadlines['GALE01.gci']?.call(), isNull);
    });

    test(
      'with no launch, the newer cloud copy is written, as before',
      () async {
        final local = await syncedFolderFile('GALE01.gci');
        service.cloud = [folderCloudSave('GALE01.gci')];
        service.newerInCloud.add('GALE01.gci');

        await provider.syncCustomSaveFolder('gc', dolphinId);

        expect(local.readAsStringSync(), 'newer GALE01.gci');
        expect(provider.savesLeftForLaunchFiles, 0);
        expect(provider.heldForOpenEmulatorFiles, 0);
        expect(service.deadlines['GALE01.gci']?.call(), isNull);
      },
    );

    test('a folder whose emulator has no Android package syncs as before, '
        'whatever is open', () async {
      await launched(dolphinPackage);
      await NeoSyncSaveFolderRepository.saveFolder(
        'gc',
        'gc.no.package',
        dolphinFolder.path,
      );
      final local = await syncedFolderFile('GALE01.gci');
      service.cloud = [
        NeoSyncFile(
          id: 'GALE01.gci',
          fileName: 'GALE01.gci',
          filePath: 'GALE01.gci',
          type: 'custom',
          fileSize: 4,
          gameName: 'GALE01.gci',
          uploadedAt: DateTime(2026, 10, 1),
          fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
          userId: 'player',
          checksum: '',
          systemName: 'gc',
          emulator: 'gc.no.package',
        ),
      ];
      service.newerInCloud.add('GALE01.gci');

      await provider.syncCustomSaveFolder('gc', 'gc.no.package');

      expect(local.readAsStringSync(), 'newer GALE01.gci');
      expect(provider.savesLeftForLaunchFiles, 0);
    });
  });
}

/// A deadline that is still open for its first [openFor] looks and has passed
/// after that.
class _ScriptedDeadline extends SyncDeadline {
  _ScriptedDeadline(this.openFor) : super(const Duration(hours: 1));

  final int openFor;
  int looks = 0;

  @override
  bool get isExpired => ++looks > openFor;
}

/// Records the games it is asked to sync after they close.
class _AfterCloseOnly implements ISyncProvider {
  final afterClose = <String>[];

  @override
  bool get isAuthenticated => true;

  @override
  Future<SyncResult> syncGameSavesAfterClose(GameModel game) async {
    afterClose.add(game.romname);
    return SyncResult.ok();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
