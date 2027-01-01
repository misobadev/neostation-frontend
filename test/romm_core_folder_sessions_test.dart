import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/retroarch_config_model.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';

/// NEO-414 over several sessions: a game played, closed and launched again,
/// with copies of its save in the folders older versions of the app, or of
/// the core, used. A copy whose record never moves on is downloaded at every
/// launch, and one that is ignored for good stops syncing.

/// One save on a RomM server, and what was asked of it.
class _Server extends RommService {
  _Server(this.now);
  final DateTime Function() now;
  RommAsset? save;
  List<int> bytes = const [];
  int uploads = 0, downloads = 0;

  void put(String name, String text) {
    bytes = text.codeUnits;
    save = RommAsset(
      id: 1,
      romId: 1,
      fileName: name,
      fileSizeBytes: bytes.length,
      isState: false,
      updatedAt: now(),
      contentHash: md5.convert(bytes).toString(),
      downloadPath: 'x',
    );
  }

  String get text => String.fromCharCodes(bytes);

  @override
  bool get playtimeSyncAvailable => false;
  @override
  Future<List<RommAsset>> listSaves({required int romId}) async => [?save];
  @override
  Future<List<RommAsset>> listAllSaves() async => [?save];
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
    uploads++;
    put(p.basename(file.path), file.readAsStringSync());
    return save!;
  }

  @override
  Future<RommAsset> updateSave(int assetId, File file, {String? deviceId}) =>
      uploadSave(1, file);

  @override
  Future<Uint8List> downloadAssetByPath(String downloadPath) async {
    downloads++;
    return Uint8List.fromList(bytes);
  }
}

class _Browse extends RommProvider {
  _Browse(this._service);
  final RommService _service;
  @override
  bool get isConnected => true;
  @override
  RommService get service => _service;
}

/// A device: RetroArch's saves folder, the core a game launches with, and
/// sessions of the game. Every step is a minute after the last.
class _Device {
  _Device(this.root, this.launchCore) {
    Directory(saves).createSync();
    server = _Server(() => _clock);
    sync = RomMSyncProvider(
      _Browse(server),
      NeoSyncProvider(NeoSyncService()),
      systemCardHome: (_) async => null,
      systemCardTarget: (_, _) async => null,
      autoSweep: false,
      locateSaves: (_) async => _found(),
      resolveTargets: (_, name) async => [
        p.joinAll([root.path, ...name.split('/')]),
      ],
      saveFolders: (_) async => const [],
      standaloneSaveFolder: (_) async => (standalone: false, folder: null),
      launchCoreFolder: (_) async => launchCore,
      otherSystemsCoreFolders: (_) async => const {},
    );
  }

  final Directory root;
  final String launchCore;
  late final _Server server;
  late final RomMSyncProvider sync;

  /// Ahead of the real time, which the files the app writes get: a session
  /// is always later than the download before it.
  var _clock = DateTime.now().toUtc().add(const Duration(hours: 1));

  static final game = GameModel(
    romname: 'Game.zip',
    realname: 'Game',
    name: 'Game',
    year: '',
    developer: '',
    publisher: '',
    genre: '',
    players: '',
    rating: 0,
    romPath: '/roms/x/Game.zip',
    systemFolderName: 'x',
    cloudSyncEnabled: true,
  );

  String get saves => p.join(root.path, 'saves');
  File file(String path) => File(p.joinAll([saves, ...path.split('/')]));
  String text(String path) => file(path).readAsStringSync();

  void write(String path, String text) {
    _clock = _clock.add(const Duration(minutes: 1));
    file(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(text)
      ..setLastModifiedSync(_clock);
  }

  /// Another device's session reaches the server.
  void playedElsewhere(String text) {
    _clock = _clock.add(const Duration(minutes: 1));
    server.put('Game.srm', text);
  }

  /// [path] as an earlier version of the app downloaded it.
  Future<void> downloaded(String path, String text) async {
    write(path, text);
    await SyncRepository.saveSyncState(
      RomMSyncProvider.kProviderId,
      file(path).path,
      _clock.millisecondsSinceEpoch,
      server.save?.updatedAtMs ?? _clock.millisecondsSinceEpoch,
      text.length,
      fileHash: md5.convert(text.codeUnits).toString(),
    );
  }

  Future<void> launch() async {
    _clock = _clock.add(const Duration(minutes: 1));
    await sync.syncGameSavesBeforeLaunch(game);
  }

  Future<void> close() async {
    _clock = _clock.add(const Duration(minutes: 1));
    await sync.syncGameSavesAfterClose(game);
  }

  /// [sessions] of the game, in each of which the core writes [path]. What
  /// each cost: its downloads and uploads.
  Future<List<(int, int)>> play(String path, int sessions) async {
    final cost = <(int, int)>[];
    for (var i = 1; i <= sessions; i++) {
      server
        ..downloads = 0
        ..uploads = 0;
      await launch();
      write(path, 'session $i');
      await close();
      expect(server.text, 'session $i', reason: 'the session just played');
      cost.add((server.downloads, server.uploads));
    }
    return cost;
  }

  List<LocalSaveFile> _found() => [
    for (final f in Directory(
      saves,
    ).listSync(recursive: true).whereType<File>())
      if (!isKeptCopyPath(f.path) && p.basename(f.path).startsWith('Game.'))
        LocalSaveFile(
          filePath: f.path,
          fileName: p.basename(f.path),
          fileSize: f.lengthSync(),
          lastModified: f.lastModifiedSync(),
          gameName: 'Game',
          isSynced: false,
          relativePath: p
              .relative(f.path, from: root.path)
              .replaceAll('\\', '/'),
        ),
  ];
}

void main() {
  final helper = DatabaseTestHelper();
  late Directory tmp;

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    await RommSaveMapRepository.putMapping(
      source: RommLinkSource.download,
      romname: 'Game.zip',
      systemFolder: 'x',
      rommRomId: 1,
    );
    tmp = await Directory.systemTemp.createTemp('romm_sessions_');
    RomMSyncProvider.debugFoldersIgnoreCase = false;
  });

  tearDown(() async {
    RomMSyncProvider.debugFoldersIgnoreCase = null;
    RetroArchConfigService().clearCache();
    await helper.tearDown();
    await tmp.delete(recursive: true);
  });

  _Device device(String core, {bool byCore = true}) {
    RetroArchConfigService().debugSetConfig(
      RetroArchConfig(
        configPath: '',
        savefileDirectory: p.join(tmp.path, 'saves'),
        savestateDirectory: p.join(tmp.path, 'states'),
        sortSavefilesByCore: byCore,
        settingsRead: true,
      ),
    );
    return _Device(tmp, core);
  }

  const upOnly = (0, 1);

  test('a save where RetroArch reads it: one upload a session', () async {
    final d = device('PCSX-ReARMed');
    expect(await d.play('PCSX-ReARMed/Game.srm', 3), [upOnly, upOnly, upOnly]);
  });

  group('beside it, a copy in a folder of the core\'s older name', () {
    for (final (core, older) in [
      ('DOSBox-X', 'DOSBox'),
      ('Mupen64Plus-Next', 'Mupen64Plus-Next GLES3'),
    ]) {
      test('$older/: nothing is downloaded, and nothing lost', () async {
        final d = device(core);
        d.playedElsewhere('start');
        await d.downloaded('$older/Game.srm', 'start');
        await d.downloaded('$core/Game.srm', 'start');
        expect(await d.play('$core/Game.srm', 4), List.filled(4, upOnly));
        expect(d.text('$older/Game.srm'), 'start');

        d.playedElsewhere('elsewhere');
        await d.launch();
        expect(d.server.downloads, 1);
        expect(d.text('$core/Game.srm'), 'elsewhere');
        d.server.downloads = 0;
        await d.launch();
        await d.launch();
        expect(d.server.downloads, 0);
      });
    }
  });

  group('an older session never synced, in an old place', () {
    for (final (core, old) in [
      ('PCSX-ReARMed', 'PCSX ReARMed'),
      ('Mupen64Plus-Next', 'Mupen64Plus-Next GLES3'),
      ('DOSBox-X', 'DOSBox'),
    ]) {
      test('$old/: never goes up over the one played after it, though the '
          'launch between didn\'t sync', () async {
        final d = device(core);
        d.playedElsewhere('start');
        await d.downloaded('$old/Game.srm', 'start');
        await d.downloaded('$core/Game.srm', 'start');
        d.write('$old/Game.srm', 'offline, on the older core');
        d.write('$core/Game.srm', 'the newest');
        await d.close();
        expect(d.server.text, 'the newest');
        await d.close();
        expect(d.server.text, 'the newest');
        await d.launch();
        expect(d.server.text, 'the newest');
        expect(d.text('$core/Game.srm'), 'the newest');
        expect(d.text('$old/Game.srm'), 'offline, on the older core');
      });
    }
  });

  group('a core that writes where we thought none does', () {
    for (final (core, path) in [
      ('PCSX-ReARMed', 'PCSX ReARMed/Game.srm'),
      ('FinalBurn Neo', 'FinalBurn Neo/Game.fs'),
      ('DOSBox-X', 'DOSBox/Game.srm'),
      ('MAME', 'HBMAME/Game.srm'),
    ]) {
      test('$path: every session goes up', () async {
        final d = device(core);
        d.server.put(p.basename(path), 'start');
        await d.downloaded(path, 'start');
        final cost = await d.play(path, 4);
        // At most the copy where RetroArch should read, brought along.
        for (final (downloads, uploads) in cost) {
          expect(uploads, 1);
          expect(downloads, lessThan(2));
        }
      });
    }

    // Where letter case doesn't count, the core's own folder is also what our
    // wrong name for it was.
    test('fbneo/Game.fs, letter case ignored: every session goes up', () async {
      RomMSyncProvider.debugFoldersIgnoreCase = true;
      addTearDown(() => RomMSyncProvider.debugFoldersIgnoreCase = null);
      final d = device('FinalBurn Neo');
      d.server.put('Game.fs', 'start');
      await d.downloaded('fbneo/Game.fs', 'start');
      for (final (down, up) in await d.play('fbneo/Game.fs', 4)) {
        expect(up, 1);
        expect(down, lessThan(2));
      }
    });

    test('with sorting off, and a folder of the core\'s present name '
        'there', () async {
      final unsorted = device('PCSX-ReARMed', byCore: false);
      unsorted.playedElsewhere('start');
      await unsorted.downloaded('PCSX ReARMed/Game.srm', 'start');
      for (final (down, up) in await unsorted.play(
        'PCSX ReARMed/Game.srm',
        4,
      )) {
        expect(up, 1);
        expect(down, lessThan(2));
      }
    });

    test('beside the present name\'s folder', () async {
      final d = device('MAME');
      d.playedElsewhere('start');
      await d.downloaded('HBMAME/Game.srm', 'start');
      await d.downloaded('MAME/Game.srm', 'start');
      for (final (down, up) in await d.play('HBMAME/Game.srm', 4)) {
        expect(up, 1);
        expect(down, lessThan(2));
      }
      // Then another device plays: here once, and only once.
      d.playedElsewhere('elsewhere');
      d.server.downloads = 0;
      await d.launch();
      await d.launch();
      await d.launch();
      expect(d.server.downloads, 1);
      expect(d.text('MAME/Game.srm'), 'elsewhere');
    });

    test('until the core that reads the right place is played', () async {
      final d = device('PCSX-ReARMed');
      d.playedElsewhere('start');
      await d.downloaded('PCSX ReARMed/Game.srm', 'start');
      await d.play('PCSX ReARMed/Game.srm', 2);
      await d.launch();
      expect(d.text('PCSX-ReARMed/Game.srm'), 'session 2');
      expect(await d.play('PCSX-ReARMed/Game.srm', 3), [
        upOnly,
        upOnly,
        upOnly,
      ]);
    });
  });

  test(
    'an old download, then the real core: one download, then none',
    () async {
      final d = device('PCSX-ReARMed');
      d.playedElsewhere('start');
      await d.downloaded('PCSX ReARMed/Game.srm', 'start');
      await d.launch();
      expect(d.server.downloads, 1);
      expect(d.text('PCSX-ReARMed/Game.srm'), 'start');
      expect(await d.play('PCSX-ReARMed/Game.srm', 3), [
        upOnly,
        upOnly,
        upOnly,
      ]);
      expect(d.text('PCSX ReARMed/Game.srm'), 'start');
    },
  );

  group('only our own Mupen64Plus-Next GLES3 folder there', () {
    const ours = 'Mupen64Plus-Next GLES3';
    const real = 'Mupen64Plus-Next';

    test('with what we downloaded alone: the save goes to the real one, '
        'once', () async {
      final d = device(real);
      d.playedElsewhere('start');
      await d.downloaded('$ours/Game.srm', 'start');
      await d.downloaded('$ours/Other.srm', 'other');
      // The app's copies and RetroArch's thumbnails are no saves.
      d.write('$ours/Other.srm.neosync.bak', 'kept');
      d.write('$ours/Other.state.png', 'thumbnail');
      await d.launch();
      expect(d.text('$real/Game.srm'), 'start');
      expect(await d.play('$real/Game.srm', 3), [upOnly, upOnly, upOnly]);
    });

    for (final (name, synced) in [
      ('changed since its sync', true),
      ('never synced', false),
    ]) {
      test('with another game\'s save $name: an old core\'s, and '
          'used', () async {
        final d = device(real);
        d.playedElsewhere('start');
        if (synced) await d.downloaded('$ours/Other.srm', 'other');
        d.write('$ours/Other.srm', 'played');
        await d.launch();
        expect(d.text('$ours/Game.srm'), 'start');
        expect(await d.play('$ours/Game.srm', 3), [upOnly, upOnly, upOnly]);
        expect(d.file('$real/Game.srm').existsSync(), isFalse);
      });
    }
  });

  // DOSBox was the real name until December 2026.
  test('only a DOSBox folder there: used, whatever is in it', () async {
    final d = device('DOSBox-X');
    d.playedElsewhere('start');
    await d.downloaded('DOSBox/Other.srm', 'other');
    await d.launch();
    expect(d.text('DOSBox/Game.srm'), 'start');
    expect(await d.play('DOSBox/Game.srm', 3), [upOnly, upOnly, upOnly]);
  });

  test('a copy in the root and one under our wrong name, neither synced: one '
      'upload', () async {
    final d = device('PCSX-ReARMed');
    d.write('Game.srm', 'root');
    d.write('PCSX ReARMed/Game.srm', 'played');
    await d.close();
    expect(d.server.uploads, 1);
    expect(d.server.text, 'played');
    expect(await d.play('PCSX-ReARMed/Game.srm', 3), [(1, 1), upOnly, upOnly]);
  });
}
