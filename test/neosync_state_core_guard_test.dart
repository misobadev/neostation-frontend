import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/retroarch_state_signature.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';

// NEO-284: a RetroArch save state only loads in the core that wrote it. RomM's
// sync already refused to write a state another core wrote over this
// device's; NeoSync had no such check, so a state uploaded by a device
// running another core (an FCEUmm Thor, a Mesen Deck) was downloaded over
// this device's, which the core then couldn't load. NeoSync now leaves this
// device's state alone, remembers the cloud version it looked at, never
// fetches that version again, and still uploads this device's state when it
// changes here.

/// The two fixtures: real states from two cores for one game (see
/// test_pure/retroarch_state_signature_test.dart).
Uint8List _fixture(String name) =>
    File('test/fixtures/$name').readAsBytesSync();

/// [rzip], an RZIP-compressed RetroArch state, as the plain RASTATE container
/// inside it, with its last byte changed: another state of the same core.
Uint8List _sameCoreVariant(Uint8List rzip, {int salt = 1}) {
  final raw = Uint8List.fromList(zlib.decode(rzip.sublist(24)));
  raw[raw.length - 1] ^= salt;
  return raw;
}

String _md5(List<int> bytes) => md5.convert(bytes).toString();

/// Lists [cloud], answers each download with [bytesFor] for its id, and
/// records each upload and each cloud id downloaded. With [realUploads], an
/// upload is NeoSync's own, sent to the server [client] fakes.
class _FakeNeoSync extends NeoSyncService {
  _FakeNeoSync({super.client})
    : super(
        describeDevice: () async => const NeoSyncDeviceDescription(
          name: 'Test deck',
          platform: 'linux',
          appVersion: '1.0.0',
        ),
      );

  bool realUploads = false;
  List<NeoSyncFile> cloud = [];
  final bytesFor = <String, List<int>>{};
  final uploads = <String>[];
  final downloads = <String>[];

  @override
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async =>
      {'success': true, 'files': List<NeoSyncFile>.of(cloud)};

  @override
  Future<Map<String, dynamic>> downloadFile(String fileId) async {
    downloads.add(fileId);
    return {'success': true, 'data': bytesFor[fileId]};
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
    if (realUploads) {
      return super.syncFile(
        file,
        gameName,
        customFilename: customFilename,
        systemId: systemId,
        emulatorId: emulatorId,
        gameHash: gameHash,
        isState: isState,
        scope: scope,
        type: type,
        deadline: deadline,
      );
    }
    // As NeoSync would: this device's copy is now the cloud's.
    final stat = await file.stat();
    await SyncRepository.saveSyncState(
      NeoSyncProvider.kSyncProviderId,
      file.path,
      stat.modified.millisecondsSinceEpoch,
      stat.modified.millisecondsSinceEpoch,
      stat.size,
      fileHash: calculateFileHash(await file.readAsBytes()),
    );
    return {'success': true};
  }
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;
}

final _game = GameModel(
  romname: 'Game.nes',
  realname: 'Game',
  name: 'Game',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  romPath: '/roms/nes/Game.nes',
  systemFolderName: 'nes',
  cloudSyncEnabled: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  late Uint8List fceumm;
  late Uint8List mesen;

  setUpAll(() {
    fceumm = _fixture('fceumm_sample.state');
    mesen = _fixture('mesen_sample.state');
  });

  test('the fixtures: two cores, and a same-core variant', () {
    expect(RetroArchStateSignature.differ(fceumm, mesen), isTrue);
    final variant = _sameCoreVariant(fceumm);
    expect(RetroArchStateSignature.differ(fceumm, variant), isFalse);
    expect(_md5(variant), isNot(_md5(fceumm)));
  });

  group('a game\'s own sync', () {
    final dbHelper = DatabaseTestHelper();
    late Directory root;
    late String states;
    late String saves;
    late _FakeNeoSync service;
    late NeoSyncProvider provider;
    // The provider's clock: moved on so a pass lists the cloud again.
    late DateTime clock;

    // The last sync, and the cloud copy another device uploaded since.
    final syncedAt = DateTime(2026, 11, 1, 10);
    final cloudThen = DateTime(2026, 11, 1, 10);
    final cloudNow = DateTime(2026, 11, 2, 15);

    File localState() => File(p.join(states, 'Game.state'));
    File localSave() => File(p.join(saves, 'Game.srm'));

    NeoSyncFile cloudFile(
      List<int> bytes, {
      String id = 'cloud-state',
      String name = 'Game.state',
      String type = 'state',
      DateTime? modified,
      String? checksum,
      bool noChecksum = false,
    }) {
      final at = modified ?? cloudNow;
      service.bytesFor[id] = bytes;
      return NeoSyncFile(
        id: id,
        fileName: name,
        filePath: name,
        fileSize: bytes.length,
        gameName: 'Game',
        uploadedAt: at,
        fileModifiedAt: at,
        fileModifiedAtTimestamp: at.millisecondsSinceEpoch,
        userId: 'player',
        checksum: noChecksum ? null : checksum ?? _md5(bytes),
        type: type,
      );
    }

    /// [file] holds [bytes], synced at [syncedAt] when the cloud held the
    /// same: unchanged here since.
    Future<void> syncedHere(File file, List<int> bytes) async {
      file
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes)
        ..setLastModifiedSync(syncedAt);
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        file.path,
        syncedAt.millisecondsSinceEpoch,
        cloudThen.millisecondsSinceEpoch,
        bytes.length,
        fileHash: _md5(bytes),
      );
    }

    Future<GameSyncStatus?> highlight() async {
      clock = clock.add(const Duration(minutes: 5));
      await provider.detectGameSaveFiles(_game);
      return provider.getGameSyncState(_game.romname)?.status;
    }

    Future<GameSyncStatus?> launch() async {
      clock = clock.add(const Duration(minutes: 5));
      await provider.syncGameSavesBeforeLaunch(
        _game,
        deadline: SyncDeadline(const Duration(minutes: 1)),
      );
      return provider.getGameSyncState(_game.romname)?.status;
    }

    /// Every kept copy of [file] beside it.
    List<File> keptCopiesOf(File file) => file.parent
        .listSync()
        .whereType<File>()
        .where((f) => parseKeptCopyPath(f.path)?.savePath == file.path)
        .toList();

    /// RetroArch's states folder named as [dir] in its configuration.
    void statesFolderNamed(String dir) {
      states = dir;
      File(p.join(root.path, 'retroarch', 'retroarch.cfg')).writeAsStringSync(
        'savefile_directory = "$saves"\n'
        'savestate_directory = "$dir"\n'
        'sort_savefiles_enable = "false"\n'
        'sort_savestates_enable = "false"\n',
      );
      RetroArchConfigService().clearCache();
    }

    Future<String?> seenHash(File file) async =>
        (await SyncRepository.getSyncState(
              NeoSyncProvider.kSyncProviderId,
              file.path,
            ))?['seen_cloud_hash']
            as String?;

    setUp(() async {
      final db = await dbHelper.setUp();
      root = await Directory.systemTemp.createTemp('neosync_state_core_');
      states = p.join(root.path, 'states');
      saves = p.join(root.path, 'saves');
      Directory(states).createSync();
      Directory(saves).createSync();
      final retroArch = Directory(p.join(root.path, 'retroarch'))..createSync();
      File(p.join(retroArch.path, 'retroarch.cfg')).writeAsStringSync(
        'savefile_directory = "$saves"\n'
        'savestate_directory = "$states"\n'
        'sort_savefiles_enable = "false"\n'
        'sort_savestates_enable = "false"\n',
      );
      await db.execute(
        'INSERT INTO user_emulator_config '
        '(emulator_unique_id, emulator_path, is_user_default) '
        'VALUES (?, ?, 1)',
        ['nes.ra.fceumm', p.join(retroArch.path, 'retroarch')],
      );
      await db.execute(
        'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
        'VALUES (?, ?, ?, ?)',
        [
          'nes',
          'nes',
          'nes',
          '{"sync": true, "android_sync_folder": ["{SYNC_DIR}"], '
              '"windows_sync_folder": ["{SYNC_DIR}"], '
              '"linux_sync_folder": ["{SYNC_DIR}"], '
              '"macos_sync_folder": ["{SYNC_DIR}"]}',
        ],
      );
      RetroArchConfigService().clearCache();
      service = _FakeNeoSync();
      clock = DateTime(2026, 12, 1);
      provider = NeoSyncProvider(service, now: () => clock)
        ..setAuthService(_SignedIn());
    });

    tearDown(() async {
      RetroArchConfigService().clearCache();
      await root.delete(recursive: true);
      await dbHelper.tearDown();
    });

    test('another core\'s state is not written over this device\'s', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen)];

      final status = await highlight();

      expect(localState().readAsBytesSync(), fceumm);
      expect(File('${localState().path}.neosync.bak').existsSync(), isFalse);
      expect(status, isNot(GameSyncStatus.error));
      expect(await seenHash(localState()), _md5(mesen));
    });

    test('the version left alone is not fetched again, at a highlight or a '
        'launch', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen)];

      await highlight();
      expect(service.downloads, hasLength(1));

      final again = await highlight();
      final atLaunch = await launch();

      expect(service.downloads, hasLength(1));
      expect(service.uploads, isEmpty);
      expect(again, GameSyncStatus.upToDate);
      expect(atLaunch, GameSyncStatus.upToDate);
      expect(localState().readAsBytesSync(), fceumm);
      final kept = localState().parent.listSync().whereType<File>().where(
        (f) => parseKeptCopyPath(f.path) != null,
      );
      expect(kept, isEmpty, reason: 'no copy kept of either state');
    });

    test('this device\'s state, changed here after, still uploads', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen)];
      await highlight();

      final played = _sameCoreVariant(fceumm);
      localState()
        ..writeAsBytesSync(played)
        ..setLastModifiedSync(cloudNow.add(const Duration(hours: 1)));
      final status = await highlight();

      expect(service.uploads, [localState().path]);
      expect(service.downloads, hasLength(1));
      expect(localState().readAsBytesSync(), played);
      expect(status, GameSyncStatus.upToDate);
    });

    test('a state from the same core still downloads', () async {
      await syncedHere(localState(), fceumm);
      final other = _sameCoreVariant(fceumm);
      service.cloud = [cloudFile(other)];

      await highlight();

      expect(localState().readAsBytesSync(), other);
      expect(await seenHash(localState()), isNull);
    });

    test('a state that can\'t be identified still downloads', () async {
      await syncedHere(localState(), fceumm);
      const unknown = [1, 2, 3, 4, 5];
      service.cloud = [cloudFile(unknown)];

      await highlight();

      expect(localState().readAsBytesSync(), unknown);
    });

    test('a save that isn\'t a state is unaffected', () async {
      await syncedHere(localSave(), fceumm);
      service.cloud = [cloudFile(mesen, name: 'Game.srm', type: 'save')];

      await highlight();

      expect(localSave().readAsBytesSync(), mesen);
    });

    test('a new cloud version is considered afresh', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen)];
      await highlight();

      // Another core's again, a new version: fetched, and left alone.
      final mesenAgain = _sameCoreVariant(mesen);
      service.cloud = [
        cloudFile(mesenAgain, modified: cloudNow.add(const Duration(days: 1))),
      ];
      await highlight();
      expect(service.downloads, hasLength(2));
      expect(localState().readAsBytesSync(), fceumm);
      expect(await seenHash(localState()), _md5(mesenAgain));

      // This core's this time: taken as usual.
      final fceummAgain = _sameCoreVariant(fceumm);
      service.cloud = [
        cloudFile(fceummAgain, modified: cloudNow.add(const Duration(days: 2))),
      ];
      await highlight();
      expect(service.downloads, hasLength(3));
      expect(localState().readAsBytesSync(), fceummAgain);
      expect(await seenHash(localState()), isNull);
    });

    test('a state never synced here, left alone, still uploads on the next '
        'pass', () async {
      // Saved here before the other device's upload, and never synced.
      localState()
        ..writeAsBytesSync(fceumm)
        ..setLastModifiedSync(cloudThen);
      service.cloud = [cloudFile(mesen)];
      await highlight();
      expect(localState().readAsBytesSync(), fceumm);
      expect(service.uploads, isEmpty);

      await highlight();

      expect(service.uploads, [localState().path]);
      expect(service.downloads, hasLength(1));
    });

    test('once this device\'s state is the cloud\'s core, the version left '
        'alone is taken when unchanged here', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen)];
      await highlight();

      // The core switched here to the one that wrote the cloud's state. Its
      // time is the one recorded, so it reads as unchanged here.
      localState()
        ..writeAsBytesSync(_sameCoreVariant(mesen))
        ..setLastModifiedSync(syncedAt);
      await highlight();

      expect(service.downloads, hasLength(2));
      expect(localState().readAsBytesSync(), mesen);
    });

    test('once this device\'s state is the cloud\'s core and changed here, '
        'the version left alone is kept before this one goes up', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen)];
      await highlight();

      final played = _sameCoreVariant(mesen);
      localState()
        ..writeAsBytesSync(played)
        ..setLastModifiedSync(cloudNow.add(const Duration(hours: 1)));
      await highlight();

      final kept = keptCopiesOf(localState());
      expect(kept, hasLength(1));
      expect(kept.single.readAsBytesSync(), mesen);
      expect(service.uploads, [localState().path]);
      expect(localState().readAsBytesSync(), played);
    });

    test('the version left alone is recorded by the bytes judged, not the '
        'list\'s checksum', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen, checksum: 'stale-list-checksum')];

      await highlight();

      expect(await seenHash(localState()), _md5(mesen));
    });

    test(
      'a cloud state listed with no checksum is not fetched again',
      () async {
        await syncedHere(localState(), fceumm);
        service.cloud = [cloudFile(mesen, noChecksum: true)];
        await highlight();
        await highlight();
        await launch();

        expect(service.downloads, hasLength(1));
        expect(localState().readAsBytesSync(), fceumm);

        // A later version, by its time, is considered afresh.
        service.cloud = [
          cloudFile(
            _sameCoreVariant(fceumm),
            noChecksum: true,
            modified: cloudNow.add(const Duration(days: 1)),
          ),
        ];
        await highlight();
        expect(service.downloads, hasLength(2));
        expect(localState().readAsBytesSync(), _sameCoreVariant(fceumm));
      },
    );

    test('listed with no checksum, a version left alone is kept before this '
        'device\'s goes up once this device\'s core changed', () async {
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen, noChecksum: true)];
      await highlight();

      final played = _sameCoreVariant(mesen);
      localState()
        ..writeAsBytesSync(played)
        ..setLastModifiedSync(cloudNow.add(const Duration(hours: 1)));
      await highlight();

      final kept = keptCopiesOf(localState());
      expect(kept, hasLength(1));
      expect(kept.single.readAsBytesSync(), mesen);
      expect(service.uploads, [localState().path]);
    });

    test('a record with no version left alone: a cloud copy at the time '
        'recorded is not a change in the cloud', () async {
      // Synced when the cloud's copy was at cloudNow; nothing left alone.
      localState()
        ..writeAsBytesSync(fceumm)
        ..setLastModifiedSync(syncedAt);
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        localState().path,
        syncedAt.millisecondsSinceEpoch,
        cloudNow.millisecondsSinceEpoch,
        fceumm.length,
        fileHash: _md5(fceumm),
      );
      service.cloud = [cloudFile(_sameCoreVariant(fceumm, salt: 2))];
      final played = _sameCoreVariant(fceumm);
      localState()
        ..writeAsBytesSync(played)
        ..setLastModifiedSync(cloudNow.add(const Duration(hours: 1)));

      await highlight();

      expect(keptCopiesOf(localState()), isEmpty);
      expect(service.uploads, [localState().path]);
      expect(service.downloads, isEmpty);
    });

    test('a version left alone recorded under the normalised path is honoured '
        'for the listed one', () async {
      Directory(p.join(root.path, 'x')).createSync();
      statesFolderNamed(p.join(root.path, 'x', '..', 'states'));
      expect(localState().path, contains('..'));
      localState()
        ..writeAsBytesSync(fceumm)
        ..setLastModifiedSync(syncedAt);
      final normalised = p.normalize(localState().path);
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        normalised,
        syncedAt.millisecondsSinceEpoch,
        cloudThen.millisecondsSinceEpoch,
        fceumm.length,
        fileHash: _md5(fceumm),
      );
      service.cloud = [cloudFile(mesen)];
      await SyncRepository.recordCloudVersionSeen(
        NeoSyncProvider.kSyncProviderId,
        normalised,
        _md5(mesen),
        localToken: RetroArchStateSignature.token(fceumm)!,
      );

      await highlight();

      expect(service.downloads, isEmpty);
      expect(localState().readAsBytesSync(), fceumm);
    });

    test('a refusal over a record kept only under the normalised path adds no '
        'record that would read as changed here', () async {
      Directory(p.join(root.path, 'x')).createSync();
      statesFolderNamed(p.join(root.path, 'x', '..', 'states'));
      localState()
        ..writeAsBytesSync(fceumm)
        ..setLastModifiedSync(syncedAt);
      final normalised = p.normalize(localState().path);
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        normalised,
        syncedAt.millisecondsSinceEpoch,
        cloudThen.millisecondsSinceEpoch,
        fceumm.length,
        fileHash: _md5(fceumm),
      );
      service.cloud = [cloudFile(mesen)];

      await highlight();
      await highlight();

      expect(service.downloads, hasLength(1));
      expect(service.uploads, isEmpty);
      // NEO-320: the listed and normalised spellings of one file share one
      // record now, so the listed path reads the normalised record, not
      // nothing as it did (an intended difference). What this guards is
      // unchanged: no blank record that would read as changed here.
      final listed = await SyncRepository.getSyncState(
        NeoSyncProvider.kSyncProviderId,
        localState().path,
      );
      expect(listed?['file_path'], normalised);
      expect(listed?['file_hash'], _md5(fceumm));
      expect(listed?['local_modified_at'], syncedAt.millisecondsSinceEpoch);
    });

    test('a version left alone recorded only under the normalised path is '
        'ignored once the listed path\'s record has moved on', () async {
      Directory(p.join(root.path, 'x')).createSync();
      statesFolderNamed(p.join(root.path, 'x', '..', 'states'));
      localState()
        ..writeAsBytesSync(fceumm)
        ..setLastModifiedSync(syncedAt);
      final normalised = p.normalize(localState().path);
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        normalised,
        syncedAt.millisecondsSinceEpoch,
        cloudThen.millisecondsSinceEpoch,
        fceumm.length,
        fileHash: _md5(fceumm),
      );
      await SyncRepository.recordCloudVersionSeen(
        NeoSyncProvider.kSyncProviderId,
        normalised,
        _md5(mesen),
        localToken: RetroArchStateSignature.token(fceumm)!,
      );
      // An upload from here then settled the listed path's record, before
      // the cloud's copy came back to the same Mesen version.
      await syncedHere(localState(), fceumm);
      service.cloud = [cloudFile(mesen)];

      await highlight();

      expect(service.downloads, hasLength(1));
      expect(localState().readAsBytesSync(), fceumm);
    });
  });

  group('a game\'s own sync, uploading to NeoSync', () {
    final dbHelper = DatabaseTestHelper();
    late Directory root;
    late String states;
    late _FakeNeoSync service;
    late NeoSyncProvider provider;
    late DateTime clock;
    final uploads = <Map<String, String>>[];
    final bell = GlobalNotificationService();

    File localState() => File(p.join(states, 'Game.state'));

    setUp(() async {
      final db = await dbHelper.setUp();
      CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
      await CredentialStore.write('auth_token', 'stored-jwt');
      bell.dismiss();
      uploads.clear();
      root = await Directory.systemTemp.createTemp('neosync_state_core_http_');
      states = p.join(root.path, 'states');
      final saves = p.join(root.path, 'saves');
      Directory(states).createSync();
      Directory(saves).createSync();
      final retroArch = Directory(p.join(root.path, 'retroarch'))..createSync();
      File(p.join(retroArch.path, 'retroarch.cfg')).writeAsStringSync(
        'savefile_directory = "$saves"\n'
        'savestate_directory = "$states"\n'
        'sort_savefiles_enable = "false"\n'
        'sort_savestates_enable = "false"\n',
      );
      await db.execute(
        'INSERT INTO user_emulator_config '
        '(emulator_unique_id, emulator_path, is_user_default) '
        'VALUES (?, ?, 1)',
        ['nes.ra.fceumm', p.join(retroArch.path, 'retroarch')],
      );
      await db.execute(
        'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
        'VALUES (?, ?, ?, ?)',
        [
          'nes',
          'nes',
          'nes',
          '{"sync": true, "android_sync_folder": ["{SYNC_DIR}"], '
              '"windows_sync_folder": ["{SYNC_DIR}"], '
              '"linux_sync_folder": ["{SYNC_DIR}"], '
              '"macos_sync_folder": ["{SYNC_DIR}"]}',
        ],
      );
      RetroArchConfigService().clearCache();
      http.StreamedResponse respond(int status, Object body) =>
          http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode(body))),
            status,
          );
      // The server holds the Mesen state at revision 2.
      final client = MockClient.streaming((request, body) async {
        await body.toBytes();
        switch (request.url.path) {
          case '/api/v2/devices':
            return respond(201, {'device_id': 'device-1'});
          case '/api/v2/files/check':
            return respond(200, {
              'exists': true,
              'needs_sync': true,
              'remote_newer': true,
              'verdict': 'conflict',
              'revision': 2,
              'metadata': {
                'id': 'cloud-state',
                'file_hash': _md5(mesen),
                'file_size': mesen.length,
                'file_modified_at_timestamp': DateTime(
                  2026,
                  11,
                  2,
                  15,
                ).millisecondsSinceEpoch,
                'revision': 2,
              },
            });
          case '/api/v2/upload':
            uploads.add(Map.of((request as http.MultipartRequest).fields));
            return respond(200, {'result': 'written', 'revision': 3});
        }
        return respond(404, {'error': 'not found'});
      });
      service = _FakeNeoSync(client: client)..realUploads = true;
      addTearDown(service.dispose);
      clock = DateTime(2026, 12, 1);
      provider = NeoSyncProvider(service, now: () => clock)
        ..setAuthService(_SignedIn());
    });

    tearDown(() async {
      bell.dismiss();
      CredentialStore.debugReset();
      RetroArchConfigService().clearCache();
      await root.delete(recursive: true);
      await dbHelper.tearDown();
    });

    test('changed here after a refusal, the state goes up over the server\'s '
        'revision with no copy kept and nothing in the bell', () async {
      final syncedAt = DateTime(2026, 11, 1, 10);
      localState()
        ..writeAsBytesSync(fceumm)
        ..setLastModifiedSync(syncedAt);
      await SyncRepository.saveSyncState(
        NeoSyncProvider.kSyncProviderId,
        localState().path,
        syncedAt.millisecondsSinceEpoch,
        syncedAt.millisecondsSinceEpoch,
        fceumm.length,
        fileHash: _md5(fceumm),
        remoteRevision: 1,
      );
      final cloudAt = DateTime(2026, 11, 2, 15);
      service.bytesFor['cloud-state'] = mesen;
      service.cloud = [
        NeoSyncFile(
          id: 'cloud-state',
          fileName: 'Game.state',
          filePath: 'Game.state',
          fileSize: mesen.length,
          gameName: 'Game',
          uploadedAt: cloudAt,
          fileModifiedAt: cloudAt,
          fileModifiedAtTimestamp: cloudAt.millisecondsSinceEpoch,
          userId: 'player',
          checksum: _md5(mesen),
          type: 'state',
        ),
      ];
      clock = clock.add(const Duration(minutes: 5));
      await provider.detectGameSaveFiles(_game);
      expect(service.downloads, hasLength(1));

      final played = _sameCoreVariant(fceumm);
      localState()
        ..writeAsBytesSync(played)
        ..setLastModifiedSync(cloudAt.add(const Duration(hours: 1)));
      clock = clock.add(const Duration(minutes: 5));
      await provider.detectGameSaveFiles(_game);

      expect(uploads.single['base_revision'], '2');
      expect(service.downloads, hasLength(1));
      expect(localState().readAsBytesSync(), played);
      final beside = localState().parent.listSync().whereType<File>().where(
        (f) => f.path != localState().path,
      );
      expect(beside, isEmpty);
      expect(bell.notifier.value, isEmpty);
      expect(
        provider.getGameSyncState(_game.romname)?.status,
        GameSyncStatus.upToDate,
      );
    });
  });

  group('an upload that finds the cloud\'s copy newer (syncFile)', () {
    final helper = DatabaseTestHelper();
    late Directory dir;
    late File file;
    const signedUrl = 'https://storage.test/state?sig=1';

    late Future<void> Function(String sql) execute;

    setUp(() async {
      final db = await helper.setUp();
      execute = db.execute;
      await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
      CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
      await CredentialStore.write('auth_token', 'stored-jwt');
      dir = await Directory.systemTemp.createTemp('neosync_state_core_up_');
      file = File(p.join(dir.path, 'Game.state'));
      await file.writeAsBytes(fceumm);
      await file.setLastModified(DateTime(2026, 11, 1, 10));
      await SyncRepository.saveSyncState(
        'neosync',
        file.path,
        DateTime(2026, 11, 1, 10).millisecondsSinceEpoch,
        1,
        fceumm.length,
        fileHash: _md5(fceumm),
        remoteRevision: 1,
      );
    });

    tearDown(() async {
      CredentialStore.debugReset();
      await helper.tearDown();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    /// A NeoSync server holding [cloud] at revision 2, answering a check
    /// with [verdict] (none: a server from before save revisions) and
    /// [metadataHash] as the cloud copy's hash. [upload] answers each upload
    /// (by default, written at revision 3); [check] replaces the check's
    /// answer.
    ({
      NeoSyncService service,
      List<http.BaseRequest> sent,
      List<Map<String, String>> uploads,
    })
    server(
      List<int> cloud, {
      required String? verdict,
      bool remoteNewer = true,
      String? metadataHash,
      (int, Map<String, Object?>) Function(Map<String, String> fields)? upload,
      Map<String, Object?>? Function(Map<String, dynamic> body)? check,
      int downloadRevision = 2,
    }) {
      final sent = <http.BaseRequest>[];
      final uploads = <Map<String, String>>[];
      http.StreamedResponse respond(int status, Object body) =>
          http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode(body))),
            status,
          );
      final client = MockClient.streaming((request, body) async {
        sent.add(request);
        final checkBody = await body.toBytes();
        switch (request.url.path) {
          case '/api/v2/devices':
            return respond(201, {'device_id': 'device-1'});
          case '/api/v2/files/check':
            final asked =
                jsonDecode(utf8.decode(checkBody)) as Map<String, dynamic>;
            final answer = check?.call(asked);
            if (answer != null) return respond(200, answer);
            return respond(200, {
              'exists': true,
              'needs_sync': true,
              'remote_newer': remoteNewer,
              'verdict': ?verdict,
              if (verdict != null) 'revision': 2,
              'metadata': {
                'id': 'state-1',
                'file_hash': metadataHash ?? _md5(cloud),
                'file_size': cloud.length,
                'file_modified_at_timestamp': DateTime(
                  2026,
                  11,
                  2,
                ).millisecondsSinceEpoch,
                'revision': 2,
              },
            });
          case '/api/v2/upload':
            final fields = Map.of((request as http.MultipartRequest).fields);
            uploads.add(fields);
            final (status, answer) =
                upload?.call(fields) ??
                (200, {'result': 'written', 'revision': 3});
            return respond(status, answer);
          case '/api/v2/download':
            return respond(200, {
              'download_url': signedUrl,
              'revision': downloadRevision,
              'content_md5': _md5(cloud),
            });
          case '/state':
            return http.StreamedResponse(Stream.value(cloud), 200);
        }
        return respond(404, {'error': 'not found'});
      });
      final s = NeoSyncService(
        client: client,
        describeDevice: () async => const NeoSyncDeviceDescription(
          name: 'Test deck',
          platform: 'linux',
          appVersion: '1.0.0',
        ),
      );
      addTearDown(s.dispose);
      return (service: s, sent: sent, uploads: uploads);
    }

    Iterable<http.BaseRequest> downloadsOf(List<http.BaseRequest> sent) =>
        sent.where((r) => r.url.path == '/api/v2/download');

    /// This device never synced the state: no record of it (NeoSync's
    /// records are in the save-sync record since NEO-320).
    Future<void> helperRecordGone() async {
      await execute('DELETE FROM app_sync_remotes');
      await execute('DELETE FROM app_sync_items');
    }

    List<File> copiesBeside() => dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path != file.path)
        .toList();

    test('another core\'s state is not written over this device\'s', () async {
      final s = server(mesen, verdict: 'download');

      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(result['downloaded'], isNot(true));
      expect(await file.readAsBytes(), fceumm);
      expect(copiesBeside(), isEmpty, reason: 'no .neosync.bak, no copy');
      expect(s.uploads, isEmpty, reason: 'unchanged here: nothing to send');
      final record = await SyncRepository.getSyncState('neosync', file.path);
      expect(record?['seen_cloud_hash'], _md5(mesen));
      expect(record?['file_hash'], _md5(fceumm));
    });

    test('the version left alone is not fetched again', () async {
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);

      final s = server(mesen, verdict: 'download');
      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(downloadsOf(s.sent), isEmpty);
      expect(s.uploads, isEmpty);
      expect(await file.readAsBytes(), fceumm);
    });

    test('changed here, this device\'s state goes up on top of the server\'s '
        'revision, keeping no copy', () async {
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);
      final played = _sameCoreVariant(fceumm);
      await file.writeAsBytes(played);
      await file.setLastModified(DateTime(2026, 11, 3));

      final s = server(mesen, verdict: 'conflict');
      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(result['keptCloudPath'], isNull);
      expect(downloadsOf(s.sent), isEmpty);
      expect(s.uploads.single['base_revision'], '2');
      expect(await file.readAsBytes(), played);
      expect(copiesBeside(), isEmpty);
      final record = await SyncRepository.getSyncState('neosync', file.path);
      expect(record?['remote_revision'], 3);
      expect(record?['seen_cloud_hash'], isNull);
    });

    test('changed here and newer in the cloud: this device\'s goes up rather '
        'than being replaced', () async {
      final played = _sameCoreVariant(fceumm);
      await file.writeAsBytes(played);
      await file.setLastModified(DateTime(2026, 11, 3));

      final s = server(mesen, verdict: 'conflict');
      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(result['downloaded'], isNot(true));
      expect(await file.readAsBytes(), played);
      expect(copiesBeside(), isEmpty);
      expect(s.uploads.single['base_revision'], '2');
    });

    test('never synced, left alone, and the upload over it failed: the next '
        'call still uploads', () async {
      await helperRecordGone();
      final played = _sameCoreVariant(fceumm);
      await file.writeAsBytes(played);
      var failing = true;
      (int, Map<String, Object?>) upload(Map<String, String> fields) => failing
          ? (500, {'error': 'unavailable'})
          : (200, {'result': 'written', 'revision': 3});

      final first = await server(
        mesen,
        verdict: 'conflict',
        upload: upload,
      ).service.syncFile(file, 'Game', isState: true);
      expect(first['success'], isFalse);

      failing = false;
      final s = server(mesen, verdict: 'conflict', upload: upload);
      final second = await s.service.syncFile(file, 'Game', isState: true);

      expect(second['success'], isTrue);
      expect(s.uploads.single['base_revision'], '2');
      expect(await file.readAsBytes(), played);
    });

    test('a version left alone is considered afresh once this device\'s state '
        'is the other core\'s', () async {
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);
      final mesenHere = _sameCoreVariant(mesen);
      await file.writeAsBytes(mesenHere);
      await file.setLastModified(DateTime(2026, 11, 3));

      final s = server(mesen, verdict: 'conflict');
      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(downloadsOf(s.sent), hasLength(1));
      expect(result['downloaded'], isTrue);
      expect(await file.readAsBytes(), mesen);
      expect(result['keptLocalPath'], isA<String>());
      expect(s.uploads, isEmpty);
    });

    test('the version left alone is recorded by the bytes judged, not the '
        'check\'s metadata', () async {
      await server(
        mesen,
        verdict: 'download',
        metadataHash: 'stale-metadata-hash',
      ).service.syncFile(file, 'Game', isState: true);

      final record = await SyncRepository.getSyncState('neosync', file.path);
      expect(record?['seen_cloud_hash'], _md5(mesen));
    });

    test('a server without revisions: a state changed here is not forced up '
        'over its newer copy from another core', () async {
      final played = _sameCoreVariant(fceumm);
      await file.writeAsBytes(played);
      await file.setLastModified(DateTime(2026, 11, 3));

      final s = server(mesen, verdict: null);
      final first = await s.service.syncFile(file, 'Game', isState: true);
      final again = server(mesen, verdict: null);
      final second = await again.service.syncFile(file, 'Game', isState: true);

      expect(first['success'], isTrue);
      expect(second['success'], isTrue);
      expect(s.uploads, isEmpty);
      expect(again.uploads, isEmpty);
      expect(downloadsOf(again.sent), isEmpty, reason: 'seen, not fetched');
      expect(await file.readAsBytes(), played);
    });

    test('a refusal of the upload over the server\'s revision keeps the new '
        'cloud copy and sends this one again, once', () async {
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);
      final played = _sameCoreVariant(fceumm);
      await file.writeAsBytes(played);
      await file.setLastModified(DateTime(2026, 11, 3));
      // Another device wrote revision 3 meanwhile.
      final mesenAgain = _sameCoreVariant(mesen);
      final s = server(
        mesenAgain,
        verdict: 'conflict',
        check: (body) => body['base_revision'] == 0
            ? {
                'exists': true,
                'needs_sync': true,
                'verdict': 'conflict',
                'revision': 3,
                'metadata': {
                  'id': 'state-1',
                  'file_hash': _md5(mesenAgain),
                  'file_size': mesenAgain.length,
                  'file_modified_at_timestamp': DateTime(
                    2026,
                    11,
                    4,
                  ).millisecondsSinceEpoch,
                  'revision': 3,
                },
              }
            : {
                'exists': true,
                'needs_sync': true,
                'remote_newer': true,
                'verdict': 'conflict',
                'revision': 2,
                'metadata': {
                  'id': 'state-1',
                  'file_hash': _md5(mesen),
                  'file_size': mesen.length,
                  'revision': 2,
                },
              },
        upload: (fields) => fields['base_revision'] == '2'
            ? (409, {'error': 'conflict', 'reason': 'stale'})
            : (200, {'result': 'written', 'revision': 4}),
      );

      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(s.uploads.map((u) => u['base_revision']), ['2', '3']);
      expect(
        await File(result['keptCloudPath'] as String).readAsBytes(),
        mesenAgain,
      );
      expect(await file.readAsBytes(), played);
    });

    test(
      'a refusal keeps the record\'s revision as this device\'s base',
      () async {
        await SyncRepository.saveSyncState(
          'neosync',
          file.path,
          DateTime(2026, 11, 1, 10).millisecondsSinceEpoch,
          1,
          fceumm.length,
          fileHash: _md5(fceumm),
          remoteRevision: 7,
        );
        await server(
          mesen,
          verdict: 'download',
        ).service.syncFile(file, 'Game', isState: true);

        final asked = <Map<String, dynamic>>[];
        await server(
          mesen,
          verdict: 'download',
          check: (body) {
            asked.add(body);
            return null;
          },
        ).service.syncFile(file, 'Game', isState: true);

        expect(
          (await SyncRepository.getSyncState(
            'neosync',
            file.path,
          ))?['remote_revision'],
          7,
        );
        expect(asked.single['base_revision'], 7);
      },
    );

    test('changed here, the state goes up over the revision the refused '
        'download was', () async {
      final played = _sameCoreVariant(fceumm);
      await file.writeAsBytes(played);
      await file.setLastModified(DateTime(2026, 11, 3));

      // The check said revision 2; the copy that came down is revision 3.
      final s = server(mesen, verdict: 'conflict', downloadRevision: 3);
      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(s.uploads.single['base_revision'], '3');
    });

    test(
      'the version left alone is known by the check\'s content_md5 too',
      () async {
        await server(
          mesen,
          verdict: 'download',
        ).service.syncFile(file, 'Game', isState: true);

        for (final metadata in [
          {'id': 'state-1', 'file_size': mesen.length},
          {'id': 'state-1', 'file_hash': 'another-hash'},
        ]) {
          final s = server(
            mesen,
            verdict: 'download',
            check: (_) => {
              'exists': true,
              'needs_sync': true,
              'remote_newer': true,
              'verdict': 'download',
              'revision': 2,
              'content_md5': _md5(mesen),
              'metadata': metadata,
            },
          );
          final result = await s.service.syncFile(file, 'Game', isState: true);

          expect(result['skipped'], isTrue);
          expect(downloadsOf(s.sent), isEmpty);
          expect(s.uploads, isEmpty);
        }
        expect(await file.readAsBytes(), fceumm);
      },
    );

    test('a version the check names by no hash is known by its time', () async {
      Map<String, Object?> answer(DateTime at) => {
        'exists': true,
        'needs_sync': true,
        'remote_newer': true,
        'verdict': 'download',
        'revision': 2,
        'metadata': {
          'id': 'state-1',
          'file_size': mesen.length,
          'file_modified_at_timestamp': at.millisecondsSinceEpoch,
        },
      };
      final at = DateTime(2026, 11, 2);
      await server(
        mesen,
        verdict: 'download',
        check: (_) => answer(at),
      ).service.syncFile(file, 'Game', isState: true);

      final again = server(
        mesen,
        verdict: 'download',
        check: (_) => answer(at),
      );
      await again.service.syncFile(file, 'Game', isState: true);
      expect(downloadsOf(again.sent), isEmpty);

      final later = server(
        mesen,
        verdict: 'download',
        check: (_) => answer(at.add(const Duration(days: 1))),
      );
      await later.service.syncFile(file, 'Game', isState: true);
      expect(downloadsOf(later.sent), hasLength(1));
      expect(await file.readAsBytes(), fceumm);
    });

    test('a record kept only under the normalised path is the one an upload '
        'reads', () async {
      Directory(p.join(dir.path, 'x')).createSync();
      final listed = File(p.join(dir.path, 'x', '..', 'Game.state'));
      expect(listed.path, isNot(file.path));
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);

      final s = server(mesen, verdict: 'download');
      final result = await s.service.syncFile(listed, 'Game', isState: true);

      expect(result['skipped'], isTrue);
      expect(downloadsOf(s.sent), isEmpty);
      expect(s.uploads, isEmpty);
      expect(await file.readAsBytes(), fceumm);
    });

    test('with no revision to go on top of, a state changed here is left '
        'alone', () async {
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);
      await file.writeAsBytes(_sameCoreVariant(fceumm));
      await file.setLastModified(DateTime(2026, 11, 3));

      final s = server(
        mesen,
        verdict: 'conflict',
        check: (_) => {
          'exists': true,
          'needs_sync': true,
          'remote_newer': true,
          'verdict': 'conflict',
          'metadata': {
            'id': 'state-1',
            'file_hash': _md5(mesen),
            'file_size': mesen.length,
          },
        },
      );
      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(result['keptCloudPath'], isNull);
      expect(s.uploads, isEmpty);
      expect(copiesBeside(), isEmpty);
    });

    test('a server without revisions still gets this device\'s state, changed '
        'here, over a version left alone', () async {
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);
      await file.writeAsBytes(_sameCoreVariant(fceumm));
      await file.setLastModified(DateTime(2026, 11, 3));

      final s = server(mesen, verdict: null, remoteNewer: false);
      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['success'], isTrue);
      expect(s.uploads, hasLength(1));
      expect(s.uploads.single.containsKey('base_revision'), isFalse);
      expect(s.uploads.single.containsKey('base_hash'), isFalse);
    });

    test('a refusal of a version named by its hash leaves the cloud time seen '
        'as it was', () async {
      await server(
        mesen,
        verdict: 'download',
      ).service.syncFile(file, 'Game', isState: true);

      final record = await SyncRepository.getSyncState('neosync', file.path);
      expect(record?['seen_cloud_hash'], _md5(mesen));
      expect(record?['cloud_updated_at'], 1);
    });

    test(
      'the version left alone is known whatever the case of its hashes',
      () async {
        await server(
          mesen,
          verdict: 'download',
        ).service.syncFile(file, 'Game', isState: true);

        final s = server(
          mesen,
          verdict: 'download',
          check: (_) => {
            'exists': true,
            'needs_sync': true,
            'remote_newer': true,
            'verdict': 'download',
            'revision': 2,
            'content_md5': _md5(mesen).toUpperCase(),
            'metadata': {
              'id': 'state-1',
              'file_hash': _md5(mesen).toUpperCase(),
              'file_size': mesen.length,
            },
          },
        );
        final result = await s.service.syncFile(file, 'Game', isState: true);

        expect(result['skipped'], isTrue);
        expect(downloadsOf(s.sent), isEmpty);
        expect(s.uploads, isEmpty);
      },
    );

    test('a state from the same core is still taken', () async {
      final other = _sameCoreVariant(fceumm);
      final s = server(other, verdict: 'download');

      final result = await s.service.syncFile(file, 'Game', isState: true);

      expect(result['downloaded'], isTrue);
      expect(await file.readAsBytes(), other);
    });
  });
}
