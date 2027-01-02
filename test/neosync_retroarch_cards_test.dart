import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/utils/cloud_path_builder.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

// A memory card in the RetroArch saves folder (a PS2 per-game card, or a
// Dreamcast VMU) is uploaded under a fixed cloud path, `PS2/<card>` or
// `dc/<card>`, whatever folder it is in. A game's sync matched cloud files to
// local ones by the card's own folder, so the card never matched the copy it
// had just uploaded: the copy was downloaded again into `<saves>/PS2/`, a
// folder the core doesn't use, and that extra copy could later be uploaded
// over the cloud as if it were the newest.

/// Lists [cloud], answers each download with [cloudBytes], and records the
/// files uploaded and the cloud ids downloaded.
class _FakeNeoSync extends NeoSyncService {
  List<NeoSyncFile> cloud = [];
  List<int> cloudBytes = const [];
  final uploads = <String>[];

  /// How each upload was sent: its game, cloud name, type and whether it is a
  /// save state.
  final sent =
      <({String gameName, String? cloudName, String? type, bool? isState})>[];

  /// What each upload's launch deadline answered when the upload was sent.
  final deadlinesSeen = <SyncDeadline?>[];
  final downloads = <String>[];

  @override
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async =>
      {'success': true, 'files': List<NeoSyncFile>.of(cloud)};

  @override
  Future<Map<String, dynamic>> downloadFile(String fileId) async {
    downloads.add(fileId);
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
    sent.add((
      gameName: gameName,
      cloudName: customFilename,
      type: type,
      isState: isState,
    ));
    deadlinesSeen.add(deadline?.call());
    return {'success': true};
  }
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  final dbHelper = DatabaseTestHelper();
  late Directory root;
  late String saves;
  late _FakeNeoSync service;
  late NeoSyncProvider provider;

  final cloudTime = DateTime(2026, 6, 1);
  const older = [1, 1, 1, 1];
  const inCloud = [2, 2, 2, 2];
  const newer = [9, 9, 9, 9];

  NeoSyncFile cloudCard(
    String cloudPath,
    List<int> bytes, {
    String id = 'cloud-card',
  }) => NeoSyncFile(
    id: id,
    fileName: p.basename(cloudPath),
    filePath: cloudPath,
    fileSize: bytes.length,
    gameName: 'Shared',
    uploadedAt: cloudTime,
    fileModifiedAt: cloudTime,
    fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
    userId: 'player',
    checksum: service.calculateFileHash(bytes),
    type: 'shared',
  );

  /// Records [file] as synced when the cloud held [inCloud], so it now counts
  /// as changed here: a card never synced here takes the cloud's instead
  /// (NEO-266).
  Future<void> syncedBefore(File file) => SyncRepository.saveSyncState(
    NeoSyncProvider.kSyncProviderId,
    file.path,
    DateTime(2026, 1, 1).millisecondsSinceEpoch,
    cloudTime.millisecondsSinceEpoch,
    inCloud.length,
    fileHash: service.calculateFileHash(inCloud),
  );

  /// Records [file] as synced back when it held [older] and the cloud's
  /// copy was older than [cloudTime]: unchanged here since, while the cloud's
  /// moved on.
  Future<void> unchangedSinceSync(File file) => SyncRepository.saveSyncState(
    NeoSyncProvider.kSyncProviderId,
    file.path,
    file.lastModifiedSync().millisecondsSinceEpoch,
    DateTime(2026, 1, 1).millisecondsSinceEpoch,
    older.length,
    fileHash: service.calculateFileHash(older),
  );

  File card(String relative, List<int> bytes, DateTime modified) =>
      File(p.joinAll([saves, ...relative.split('/')]))
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes)
        ..setLastModifiedSync(modified);

  tearDown(() async {
    RetroArchConfigService().clearCache();
    await root.delete(recursive: true);
    await dbHelper.tearDown();
  });

  /// RetroArch set up for [system] with [emulator], its saves and states
  /// folders under [root], and a signed-in NeoSync over a fake service.
  Future<void> setUpRetroArch(String system, String emulator) async {
    final db = await dbHelper.setUp();
    root = await Directory.systemTemp.createTemp('neosync_ra_cards_');
    saves = p.join(root.path, 'saves');
    Directory(saves).createSync();

    // RetroArch is found through its executable's folder, which holds the
    // retroarch.cfg naming the saves folder.
    final retroArch = Directory(p.join(root.path, 'retroarch'))..createSync();
    File(p.join(retroArch.path, 'retroarch.cfg')).writeAsStringSync(
      'savefile_directory = "$saves"\n'
      'savestate_directory = "${p.join(root.path, 'states')}"\n'
      'sort_savefiles_enable = "true"\n',
    );
    await db.execute(
      'INSERT INTO user_emulator_config '
      '(emulator_unique_id, emulator_path, is_user_default) '
      'VALUES (?, ?, 1)',
      [emulator, p.join(retroArch.path, 'retroarch')],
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
    RetroArchConfigService().clearCache();

    service = _FakeNeoSync();
    provider = NeoSyncProvider(service)..setAuthService(_SignedIn());
  }

  for (final (system, emulator, coreFolder, cardName, cloudFolder) in [
    ('ps2', 'ps2.ra.lrps2', 'LRPS2', 'Game.ps2', 'PS2'),
    ('dc', 'dc.ra.flycast', 'Flycast', 'vmu_save_A1.bin', 'dc'),
  ]) {
    group('a $system card in the RetroArch saves folder', () {
      final cloudPath = '$cloudFolder/$cardName';

      setUp(() => setUpRetroArch(system, emulator));

      for (final (layout, folder) in [
        ('its core folder', '$coreFolder/'),
        ('a flat saves folder', ''),
      ]) {
        test('in $layout matches its cloud copy, so nothing is downloaded '
            'into a second folder', () async {
          const bytes = [1, 2, 3, 4];
          card('$folder$cardName', bytes, cloudTime);
          service.cloud = [cloudCard(cloudPath, bytes)];

          await provider.detectGameSaveFiles(_game('GameA.iso', system));

          expect(service.downloads, isEmpty);
          expect(service.uploads, isEmpty);
          expect(Directory(p.join(saves, cloudFolder)).existsSync(), isFalse);
        });
      }

      test(
        'sent during a launch, is handed that launch\'s deadline, so a newer '
        'cloud copy its upload finds is not written late',
        () async {
          await syncedBefore(
            card('$cloudFolder/$cardName', newer, DateTime(2026, 9, 1)),
          );
          service.cloud = [cloudCard(cloudPath, inCloud)];
          final deadline = SyncDeadline(const Duration(minutes: 1));

          await provider.syncGameSavesBeforeLaunch(
            _game('GameA.iso', system),
            deadline: deadline,
          );

          expect(service.deadlinesSeen, isNotEmpty);
          for (final seen in service.deadlinesSeen) {
            expect(seen, same(deadline));
          }
        },
      );

      test('in the folder its cloud path names, as the only copy, is still '
          'synced', () async {
        final only = card(
          '$cloudFolder/$cardName',
          newer,
          DateTime(2026, 9, 1),
        );
        await syncedBefore(only);
        service.cloud = [cloudCard(cloudPath, inCloud)];

        await provider.detectGameSaveFiles(_game('GameA.iso', system));

        expect(service.uploads, [only.path]);
        expect(service.downloads, isEmpty);
        expect(only.readAsBytesSync(), newer);
      });

      test('takes a newer cloud copy into the card the core uses', () async {
        final real = card('$coreFolder/$cardName', older, DateTime(2026, 1, 1));
        await unchangedSinceSync(real);
        service
          ..cloud = [cloudCard(cloudPath, inCloud)]
          ..cloudBytes = inCloud;

        await provider.detectGameSaveFiles(_game('GameA.iso', system));

        expect(service.downloads, ['cloud-card']);
        expect(real.readAsBytesSync(), inCloud);
        expect(Directory(p.join(saves, cloudFolder)).existsSync(), isFalse);
        expect(service.uploads, isEmpty);
      });

      test('syncs the real card, not a copy NeoStation downloaded into a '
          'second folder before', () async {
        final real = card('$coreFolder/$cardName', older, DateTime(2026, 1, 1));
        await unchangedSinceSync(real);
        // The stale copy was written when it was downloaded, so it looks
        // newer than the cloud.
        final extra = card(
          '$cloudFolder/$cardName',
          newer,
          DateTime(2026, 9, 1),
        );
        service
          ..cloud = [cloudCard(cloudPath, inCloud)]
          ..cloudBytes = inCloud;

        await provider.detectGameSaveFiles(_game('GameA.iso', system));

        expect(service.uploads, isEmpty, reason: 'the stale copy stays local');
        expect(real.readAsBytesSync(), inCloud);
        expect(extra.readAsBytesSync(), newer);
      });

      test('leaves a cloud card with no local copy to be downloaded', () async {
        card('$coreFolder/$cardName', inCloud, cloudTime);
        final otherName = cardName.replaceFirst(
          system == 'ps2' ? 'Game' : 'A1',
          system == 'ps2' ? 'Other' : 'B1',
        );
        service
          ..cloud = [
            cloudCard(cloudPath, inCloud),
            cloudCard('$cloudFolder/$otherName', newer, id: 'other-card'),
          ]
          ..cloudBytes = newer;

        await provider.detectGameSaveFiles(_game('GameA.iso', system));

        expect(service.downloads, ['other-card']);
      });

      test('leaves every copy to RomM, which pairs files by name', () async {
        card('$coreFolder/$cardName', older, DateTime(2026, 1, 1));
        card('$cloudFolder/$cardName', newer, DateTime(2026, 9, 1));

        final located = await provider.locateGameSaveFiles(
          _game('GameA.iso', system),
        );

        expect(located, hasLength(2));
      });

      test(
        'never leaves out every copy in the folder its cloud path names',
        () async {
          await syncedBefore(
            card('$cloudFolder/$cardName', newer, DateTime(2026, 9, 1)),
          );
          card(
            '$cloudFolder/${cardName.toUpperCase()}',
            older,
            DateTime(2026, 1, 1),
          );

          final found = await provider.locateGameSaveFiles(
            _game('GameA.iso', system),
          );
          expect(found, hasLength(2));
          service.cloud = [cloudCard(cloudPath, inCloud)];

          await provider.detectGameSaveFiles(_game('GameA.iso', system));

          expect(service.uploads, isNotEmpty);
        },
        // Two names that differ only in case need a case-sensitive file
        // system.
        skip: Platform.isWindows || Platform.isMacOS,
      );

      test('in a standalone save folder inside the saves folder keeps its own '
          'path', () async {
        await NeoSyncSaveFolderRepository.saveFolder(
          system,
          'standalone',
          p.join(saves, 'standalone'),
        );
        card('standalone/$cardName', inCloud, cloudTime);
        service.cloud = [
          NeoSyncFile(
            id: 'standalone-card',
            fileName: cardName,
            filePath: cardName,
            fileSize: inCloud.length,
            gameName: 'Shared',
            uploadedAt: cloudTime,
            fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
            userId: 'player',
            checksum: service.calculateFileHash(inCloud),
            type: 'custom',
          ),
        ];

        await provider.detectGameSaveFiles(_game('GameA.iso', system));

        expect(service.uploads, isEmpty);
        expect(service.downloads, isEmpty);
      });
    });

    // NEO-271: the save states of a PS2 or Dreamcast game were never synced:
    // the games of these systems share their memory cards, and the sync
    // matched only the cards. A state is the game's own, as on any other
    // system, and is synced as one.
    group('a $system save state in the RetroArch states folder', () {
      final card = system == 'ps2' ? 'Mcd001.ps2' : 'vmu_save_A1.bin';
      final gameA = _game('GameA.iso', system);

      File write(
        String folder,
        String relative,
        List<int> bytes,
        DateTime at,
      ) => File(p.joinAll([root.path, folder, ...relative.split('/')]))
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes)
        ..setLastModifiedSync(at);
      File state(String relative, List<int> bytes, DateTime at) =>
          write('states', relative, bytes, at);
      File savesCard(List<int> bytes) => write('saves', card, bytes, cloudTime);

      NeoSyncFile cloudState(String cloudPath, List<int> bytes, String id) =>
          NeoSyncFile(
            id: id,
            fileName: p.basename(cloudPath),
            filePath: cloudPath,
            fileSize: bytes.length,
            gameName: 'Game',
            uploadedAt: cloudTime,
            fileModifiedAt: cloudTime,
            fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
            userId: 'player',
            checksum: service.calculateFileHash(bytes),
            type: 'state',
          );

      setUp(() => setUpRetroArch(system, emulator));

      test('is listed for its game beside the shared card, with or without a '
          'core folder; another game\'s state is not', () async {
        savesCard(inCloud);
        state('$coreFolder/GameA.state', newer, cloudTime);
        state('$coreFolder/GameA.state.auto', newer, cloudTime);
        state('GameA.state1', newer, cloudTime);
        state('$coreFolder/GameB.state', newer, cloudTime);

        final found = await provider.locateGameSaveFiles(gameA);

        expect(
          found.map((f) => f.fileName),
          unorderedEquals([
            card,
            'GameA.state',
            'GameA.state.auto',
            'GameA.state1',
          ]),
        );
      });

      test('is listed as its game\'s, not as the shared card', () async {
        savesCard(inCloud);
        state('$coreFolder/GameA.state', newer, cloudTime);

        final found = await provider.locateGameSaveFiles(gameA);

        final listedState = found.singleWhere(
          (f) => f.fileName == 'GameA.state',
        );
        expect(listedState.gameName, 'GameA.iso');
        expect(listedState.cloudPath, isNull);
        final listedCard = found.singleWhere((f) => f.fileName == card);
        expect(listedCard.gameName, '$system Shared');
        expect(
          listedCard.cloudPath,
          CloudPathBuilder.sharedCardPath(system, card),
        );
      });

      if (system == 'dc') {
        // Flycast names a per-game VMU after the disc's product number, and
        // deletes one named after the ROM (NEO-264): not synced as a save.
        test(
          'a per-game VMU named after the ROM is still not listed',
          () async {
            write('saves', 'GameA.A1.bin', newer, cloudTime);

            final found = await provider.locateGameSaveFiles(gameA);

            expect(found, isEmpty);
          },
        );
      }

      /// Every file under [folder] of [root], relative to it, sorted.
      List<String> filesUnder(String folder) {
        final dir = Directory(p.join(root.path, folder));
        if (!dir.existsSync()) return const [];
        return dir
            .listSync(recursive: true)
            .whereType<File>()
            .map((f) => p.relative(f.path, from: dir.path))
            .toList()
          ..sort();
      }

      for (final (layout, folder) in [
        ('its core folder', '$coreFolder/'),
        ('a flat states folder', ''),
      ]) {
        test('in the cloud, in $layout, is fetched for its game only, into the '
            'states folder; the shared card for every game', () async {
          // The cloud keeps a state's path without the `states/` root.
          service
            ..cloud = [
              cloudState('${folder}GameA.state', inCloud, 'a-state'),
              cloudState('${folder}GameB.state', inCloud, 'b-state'),
              cloudCard('$cloudFolder/$card', inCloud),
              if (system == 'dc')
                // A Flycast per-game VMU named after the ROM (NEO-264).
                NeoSyncFile(
                  id: 'a-vmu',
                  fileName: 'GameA.A1.bin',
                  filePath: '${folder}GameA.A1.bin',
                  fileSize: inCloud.length,
                  gameName: 'GameA',
                  uploadedAt: cloudTime,
                  fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
                  userId: 'player',
                  checksum: service.calculateFileHash(inCloud),
                  type: 'save',
                ),
            ]
            ..cloudBytes = inCloud;

          await provider.detectGameSaveFiles(gameA);

          expect(service.downloads, unorderedEquals(['a-state', 'cloud-card']));
          expect(filesUnder('states'), [
            p.joinAll([
              ...folder.split('/').where((s) => s.isNotEmpty),
              'GameA.state',
            ]),
          ]);
          expect(
            File(
              p.joinAll([
                root.path,
                'states',
                ...'${folder}GameA.state'.split('/'),
              ]),
            ).readAsBytesSync(),
            inCloud,
          );
          expect(filesUnder('saves'), [
            p.joinAll([...cloudFolder.split('/'), card]),
          ], reason: 'only the card lands in the saves folder');
        });
      }

      test('only in the cloud is fetched at every selection, not once a '
          'session as a shared card is', () async {
        savesCard(inCloud);
        service
          ..cloud = [
            cloudCard('$cloudFolder/$card', inCloud),
            cloudState('$coreFolder/GameA.state', inCloud, 'a-state'),
          ]
          ..cloudBytes = inCloud;
        await provider.detectGameSaveFiles(gameA);
        expect(service.downloads, ['a-state']);
        expect(
          File(p.join(root.path, 'states', coreFolder, 'GameA.state'))
              .readAsBytesSync(),
          inCloud,
        );
        final fetched = (await provider.locateGameSaveFiles(gameA))
            .singleWhere((f) => f.fileName == 'GameA.state');
        File(fetched.filePath).deleteSync();

        await provider.detectGameSaveFiles(gameA);

        expect(service.downloads, ['a-state', 'a-state']);
      });

      test('never synced here goes up at a selection, as its game\'s state, '
          'while a card never synced here waits for a launch', () async {
        savesCard(older);
        final mine = state('$coreFolder/GameA.state', newer, cloudTime);

        await provider.detectGameSaveFiles(gameA);

        expect(service.uploads, [mine.path]);
        final upload = service.sent.single;
        expect(upload.gameName, 'GameA.iso');
        expect(upload.type, 'state');
        expect(upload.isState, isTrue);
        expect(upload.cloudName, startsWith('states/'));
        expect(
          provider.getGameSyncState('GameA.iso')?.status,
          GameSyncStatus.localOnly,
        );
      });

      test('is checked at every selection, not once a session as a shared '
          'card is', () async {
        final mine = state('$coreFolder/GameA.state', older, cloudTime);
        await provider.detectGameSaveFiles(gameA);
        mine
          ..writeAsBytesSync(newer)
          ..setLastModifiedSync(DateTime(2026, 9, 1));

        await provider.detectGameSaveFiles(gameA);

        expect(service.uploads, [mine.path, mine.path]);
      });

      test(
        'never synced here and newer than the cloud\'s goes up at a '
        'launch: the cloud\'s is not taken over it as a card\'s would be',
        () async {
          final mine = state(
            '$coreFolder/GameA.state',
            newer,
            DateTime(2026, 9, 1),
          );
          service
            ..cloud = [
              cloudState('$coreFolder/GameA.state', inCloud, 'a-state'),
            ]
            ..cloudBytes = inCloud;

          await provider.syncGameSavesBeforeLaunch(
            gameA,
            deadline: SyncDeadline(const Duration(minutes: 1)),
          );

          expect(service.uploads, [mine.path]);
          expect(service.downloads, isEmpty);
          expect(mine.readAsBytesSync(), newer);
          expect(mine.parent.listSync().map((f) => p.basename(f.path)), [
            'GameA.state',
          ], reason: 'no copy of this device\'s state is kept');
        },
      );
    });
  }
}
