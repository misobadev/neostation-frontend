import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/retroarch_config_model.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/repositories/neosync_save_folder_repository.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';

// NEO-300: the save finder takes a game's name off its ROM's file name. It
// used to cut at the last dot even when the extension was already gone, as it
// is for a game launched from Last Played, search or discovery, so
// "Super Mario Bros. 3" was looked up as "Super Mario Bros" and took that
// game's save as its own (NeoSync on those launches, RomM on every sweep).
// The shared name rule it now uses must still remove a long extension, such
// as Arduboy's, which that rule used to keep.

/// Lists [cloud] and records the cloud ids downloaded.
class _FakeNeoSync extends NeoSyncService {
  List<NeoSyncFile> cloud = [];
  final downloads = <String>[];

  @override
  Future<Map<String, dynamic>> getAllFiles({NeoSyncFileFilter? filter}) async =>
      {'success': true, 'files': List<NeoSyncFile>.of(cloud)};

  @override
  Future<Map<String, dynamic>> downloadFile(String fileId) async {
    downloads.add(fileId);
    return {
      'success': true,
      'data': const [1, 2, 3, 4],
    };
  }
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  final dbHelper = DatabaseTestHelper();
  late Directory folder;

  GameModel game(String romname, String system) => GameModel(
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
    cloudSyncEnabled: true,
  );

  setUp(() async {
    final db = await dbHelper.setUp();
    for (final (id, name, extensions) in [
      ('nes', 'NES', ['nes', 'zip', '7z']),
      ('ard', 'Arduboy', ['hex', 'arduboy']),
    ]) {
      await db.execute(
        'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
        "VALUES ('$id', '$name', '$id', '{\"sync\": true}')",
      );
      await db.execute(
        'INSERT INTO user_detected_systems (app_system_id, actual_folder_name) '
        "VALUES ('$id', '$id')",
      );
      for (final extension in extensions) {
        await db.execute(
          'INSERT INTO app_system_extensions (system_id, extension) '
          "VALUES ('$id', '$extension')",
        );
      }
    }
    folder = await Directory.systemTemp.createTemp('neosync_rom_names_');
    // RetroArch's folders, here: without them the sync looks for this
    // machine's own RetroArch config, and a download lands in its saves.
    final retroArch = p.join(folder.path, 'retroarch');
    RetroArchConfigService().debugSetConfig(
      RetroArchConfig(
        configPath: p.join(retroArch, 'retroarch.cfg'),
        savefileDirectory: p.join(retroArch, 'saves'),
        savestateDirectory: p.join(retroArch, 'states'),
        sortSavefilesByCore: false,
        sortSavefilesByContent: false,
        sortSavestatesByCore: false,
        sortSavestatesByContent: false,
        settingsRead: true,
      ),
    );
    await NeoSyncSaveFolderRepository.saveFolder(
      'nes',
      'nestopia',
      folder.path,
    );
    await NeoSyncSaveFolderRepository.saveFolder('ard', 'arduous', folder.path);
  });

  tearDown(() async {
    RetroArchConfigService().clearCache();
    await folder.delete(recursive: true);
    await dbHelper.tearDown();
  });

  void write(String name) =>
      File(p.join(folder.path, name)).writeAsBytesSync(const [1, 2, 3, 4]);

  Future<List<String>> savesOf(GameModel g) async {
    final provider = NeoSyncProvider(NeoSyncService());
    final saves = await provider.locateGameSaveFiles(g);
    return saves.map((s) => s.fileName).toList()..sort();
  }

  test(
    'a game named without its extension keeps the dot in its title',
    () async {
      write('Super Mario Bros.srm');
      write('Super Mario Bros. 3.srm');

      // As those screens and RomM's sweep named it before NEO-300.
      expect(await savesOf(game('Super Mario Bros. 3', 'nes')), [
        'Super Mario Bros. 3.srm',
      ]);
    },
  );

  test('a game named with its extension finds the same saves', () async {
    write('Super Mario Bros.srm');
    write('Super Mario Bros. 3.srm');

    // As the game lists name it.
    expect(await savesOf(game('Super Mario Bros. 3.nes', 'nes')), [
      'Super Mario Bros. 3.srm',
    ]);
  });

  test('an extension longer than five characters is removed', () async {
    write('Arcodia.srm');

    expect(await savesOf(game('Arcodia.arduboy', 'ard')), ['Arcodia.srm']);
  });

  test('a game named without its extension downloads only its own cloud '
      'saves', () async {
    final cloudTime = DateTime(2026, 6, 1);
    NeoSyncFile inCloud(String id, String name) => NeoSyncFile(
      id: id,
      fileName: name,
      filePath: 'NES/$name',
      fileSize: 4,
      gameName: name,
      uploadedAt: cloudTime,
      fileModifiedAt: cloudTime,
      fileModifiedAtTimestamp: cloudTime.millisecondsSinceEpoch,
      userId: 'player',
      checksum: 'not-checked-here',
      type: 'save',
    );
    final service = _FakeNeoSync()
      ..cloud = [
        inCloud('smb1', 'Super Mario Bros.srm'),
        inCloud('smb3', 'Super Mario Bros. 3.srm'),
      ];
    final provider = NeoSyncProvider(service)..setAuthService(_SignedIn());

    await provider.syncGameSavesBeforeLaunch(
      game('Super Mario Bros. 3', 'nes'),
      deadline: SyncDeadline(const Duration(minutes: 1)),
    );

    expect(service.downloads, ['smb3']);
    expect(
      File(
        p.join(
          folder.path,
          'retroarch',
          'saves',
          'NES',
          'Super Mario Bros. 3.srm',
        ),
      ).existsSync(),
      isTrue,
      reason: "written to this test's RetroArch folder, not the machine's",
    );
  });
}
