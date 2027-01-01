import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/models/sync_models.dart';

import 'database_test_helper.dart';
import 'support/fake_romm_service.dart';

/// RomM 5.5 lists other apps' snapshots among a game's saves and states:
/// RomM's web player pushes one each time it saves. Today's sync takes the
/// newest row of a name, so it took such a snapshot for the save, and RomM
/// then refused every upload to it (NEO-383).
///
/// The rows here are as RomM 5.5.1 lists them: a snapshot has a `channel_id`
/// and no slot; NeoStation's own save keeps its slot, under a channel too;
/// its older saves and its states have neither.
class _Server extends FakeRommService {
  @override
  bool get playtimeSyncAvailable => false;

  @override
  Future<List<RommAsset>> listSaves({required int romId}) =>
      listSavesStrict(romId: romId);

  @override
  Future<List<RommAsset>> listStates({required int romId}) =>
      listStatesStrict(romId: romId);

  @override
  Future<List<RommAsset>> listAllSaves() => listAllSavesStrict();
}

class _Browse extends RommProvider {
  _Browse(this.server);

  final RommService server;

  @override
  bool get isConnected => true;

  @override
  RommService get service => server;
}

const _channel = '01a2d20e-6358-705b-9324-d5b264c1ab9f';

/// A state's name as RomM stores one pushed with a snapshot.
const _pushedState = 'Game [2027-01-01_10-00-00-130].state';

void main() {
  group('RommAsset reads a row\'s channel:', () {
    RommAsset row(Map<String, dynamic> fields, {bool isState = false}) =>
        RommAsset.fromJson({
          'id': 1,
          'rom_id': 7,
          'file_name': 'Game.srm',
          ...fields,
        }, isState: isState);

    test('in a channel and no slot, it is another app\'s snapshot', () {
      for (final isState in [false, true]) {
        final asset = row({
          'slot': null,
          'channel_id': _channel,
        }, isState: isState);
        expect(asset.channelId, _channel);
        expect(asset.isOtherAppSnapshot, isTrue);
      }
    });

    test('in a slot, it is a client\'s own save, channel or not', () {
      expect(
        row({'slot': 'autosave', 'channel_id': _channel}).isOtherAppSnapshot,
        isFalse,
      );
      expect(
        row({'slot': 'autosave', 'channel_id': null}).isOtherAppSnapshot,
        isFalse,
      );
    });

    test('with no channel, it is not one: RomM before 5.5 names none', () {
      expect(row({'slot': null}).isOtherAppSnapshot, isFalse);
      expect(
        row({'slot': null, 'channel_id': null}).isOtherAppSnapshot,
        isFalse,
      );
      expect(row({'channel_id': ''}).isOtherAppSnapshot, isFalse);
      for (final odd in [0, false, <Object>[], <String, Object>{}]) {
        expect(row({'channel_id': odd}).isOtherAppSnapshot, isFalse);
      }
      expect(row({}, isState: true).isOtherAppSnapshot, isFalse);
    });
  });

  group('RomM\'s refusal to change a row a snapshot holds', () {
    late Directory dir;
    late File file;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('romm_held');
      file = File(p.join(dir.path, 'Game.srm'));
      await file.writeAsString('SAVE');
    });

    tearDown(() async {
      RommService.debugUseHttpClient(null);
      await dir.delete(recursive: true);
    });

    Future<bool> held(int status, String body) async {
      RommService.debugUseHttpClient(
        MockClient((request) async => http.Response(body, status)),
      );
      final service = RommService()
        ..configure(serverUrl: 'http://romm.test', apiKey: 'k');
      try {
        await service.updateSave(3, file);
      } on RommException catch (e) {
        expect(e.statusCode, status);
        return e.heldBySnapshot;
      }
      fail('updateSave should have thrown');
    }

    // RomM 5.5.1's own words, for a file with a tag of its own.
    const detail =
        "Game [2027-01-01_10-00-00-123].srm belongs to a sync channel and "
        "can't be changed directly";

    test('is told by its words: it has no code', () async {
      expect(await held(409, jsonEncode({'detail': detail})), isTrue);
    });

    test('is not any other conflict, answer or server', () async {
      for (final (status, body) in [
        (409, jsonEncode({'detail': 'Save has been updated since your sync'})),
        (409, jsonEncode({'detail': null})),
        (409, jsonEncode([detail])),
        (409, detail),
        (409, ''),
        (500, jsonEncode({'detail': detail})),
      ]) {
        expect(await held(status, body), isFalse, reason: '$status $body');
      }
    });
  });

  group('today\'s sync', () {
    final helper = DatabaseTestHelper();
    late Directory root;
    late _Server server;
    late RomMSyncProvider provider;

    final game = GameModel(
      romname: 'Game.nes',
      realname: 'Game.nes',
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

    File save() => File(p.join(root.path, 'saves', 'Game.srm'));
    File state() => File(p.join(root.path, 'states', 'Game.state'));

    Future<List<LocalSaveFile>> locate(GameModel game) async => [
      for (final kind in ['saves', 'states'])
        for (final f in Directory(
          p.join(root.path, kind),
        ).listSync().whereType<File>())
          LocalSaveFile(
            filePath: f.path,
            fileName: p.basename(f.path),
            fileSize: f.statSync().size,
            lastModified: f.statSync().modified,
            gameName: game.name,
            isSynced: false,
            relativePath: '$kind/${p.basename(f.path)}',
          ),
    ];

    setUp(() async {
      final db = await helper.setUp();
      await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
      await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
      root = await Directory.systemTemp.createTemp('romm_snapshots');
      for (final kind in ['saves', 'states']) {
        await Directory(p.join(root.path, kind)).create();
      }
      await RommSaveMapRepository.putMapping(
        source: RommLinkSource.download,
        romname: 'Game.nes',
        systemFolder: 'nes',
        rommRomId: 7,
      );
      server = _Server()..addRom(7);
      provider = RomMSyncProvider(
        _Browse(server),
        NeoSyncProvider(NeoSyncService()),
        locateSaves: (game) async =>
            RomMSyncProvider.syncableSaves(game, await locate(game)),
        resolveTargets: (game, name) async => [p.join(root.path, name)],
        listGames: () async => [game],
        autoSweep: false,
      );
    });

    tearDown(() async {
      await helper.tearDown();
      await root.delete(recursive: true);
    });

    // Each session ends a minute after the last one did.
    var sessions = 0;
    Future<void> played(File file, String bytes) async {
      await file.writeAsString(bytes);
      await file.setLastModified(
        DateTime.now().add(Duration(minutes: ++sessions)),
      );
    }

    Future<void> launch() async {
      final result = await provider.syncGameSavesBeforeLaunch(
        game,
        deadline: SyncDeadline(const Duration(minutes: 1)),
      );
      expect(result.success, isTrue, reason: result.message);
    }

    Future<void> close() async {
      final result = await provider.syncGameSavesAfterClose(game);
      expect(result.success, isTrue, reason: result.message);
      expect(provider.uploadFailures.value.isEmpty, isTrue);
    }

    String bytesOf(int id, {bool isState = false}) => String.fromCharCodes(
      server.contentByPath[server.find(id, isState: isState)!.downloadPath!]!,
    );

    /// The save and the state this device has synced, as RomM 5.5 files them.
    Future<(int, int)> synced() async {
      await played(save(), 'save 1');
      await played(state(), 'state 1');
      await close();
      final own = server.savesByRom[7]!.single;
      expect(own.slot, 'autosave');
      server.alter(
        own.id,
        isState: false,
        change: (old) => RommAsset(
          id: old.id,
          romId: old.romId,
          fileName: old.fileName,
          fileSizeBytes: old.fileSizeBytes,
          isState: false,
          createdAt: old.createdAt,
          updatedAt: old.updatedAt,
          slot: old.slot,
          channelId: _channel,
          contentHash: old.contentHash,
          downloadPath: old.downloadPath,
        ),
      );
      return (own.id, server.statesByRom[7]!.single.id);
    }

    /// What another app leaves on the server, newer than anything there.
    void otherAppSaves({String stateName = 'Game.state'}) {
      final at = DateTime.now().toUtc().add(const Duration(hours: 1));
      server.seedSave(
        7,
        'Game [2027-01-01_10-00-00-123].srm',
        'theirs'.codeUnits,
        channelId: _channel,
        emulator: 'fceumm',
        updatedAt: at,
      );
      // RomM tags a pushed state's name. A plain one pairs with this
      // device's by name, so it is the harder case.
      server.seedState(
        7,
        stateName,
        'their state'.codeUnits,
        channelId: _channel,
        emulator: 'fceumm',
        updatedAt: at,
      );
    }

    test('a launch leaves a newer snapshot on the server', () async {
      await synced();
      otherAppSaves();
      server.downloads.clear();

      await launch();

      expect(save().readAsStringSync(), 'save 1');
      expect(state().readAsStringSync(), 'state 1');
      expect(server.downloads, isEmpty);
    });

    test('a session goes up to this device\'s own rows, past it', () async {
      final (own, ownState) = await synced();
      otherAppSaves();
      await played(save(), 'save 2');
      await played(state(), 'state 2');

      await close();

      expect(bytesOf(own), 'save 2');
      expect(bytesOf(ownState, isState: true), 'state 2');
      expect(server.updates, [
        (isState: false, id: own),
        (isState: true, id: ownState),
      ]);
      expect(root.listSync(recursive: true).whereType<File>(), hasLength(2));
    });

    test('another NeoStation device\'s save still arrives past it', () async {
      final (own, _) = await synced();
      otherAppSaves();
      server.rewrite(own, 'from the other device'.codeUnits, isState: false);
      server.alter(
        own,
        isState: false,
        change: (old) => RommAsset(
          id: old.id,
          romId: old.romId,
          fileName: old.fileName,
          fileSizeBytes: old.fileSizeBytes,
          isState: false,
          updatedAt: DateTime.now().toUtc().add(const Duration(minutes: 30)),
          slot: old.slot,
          channelId: old.channelId,
          contentHash: old.contentHash,
          downloadPath: old.downloadPath,
        ),
      );

      await launch();

      expect(save().readAsStringSync(), 'from the other device');
    });

    test('with only snapshots there, this device\'s saves get rows of their '
        'own', () async {
      otherAppSaves(stateName: _pushedState);
      await played(save(), 'save 1');
      await played(state(), 'state 1');

      await close();

      expect(server.uploads.map((u) => (u.fileName, u.slot)), [
        ('Game.srm', 'autosave'),
        ('Game.state', null),
      ]);
      expect(server.updates, isEmpty);
    });

    test('with only snapshots there, a device with no save gets none, and the '
        'game has none', () async {
      otherAppSaves(stateName: _pushedState);

      await launch();

      expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
      expect(server.downloads, isEmpty);
      await provider.detectGameSaveFiles(game);
      expect(
        provider.getGameSyncState(game.romname)?.status,
        GameSyncStatus.noSaveFound,
      );
    });

    test('a save with no slot and no channel is still read: an older one of '
        'NeoStation\'s, or one uploaded by hand', () async {
      server.seedSave(7, 'Game.srm', 'by hand'.codeUnits);
      otherAppSaves();

      await launch();

      expect(save().readAsStringSync(), 'by hand');
      expect(state().existsSync(), isFalse);
    });

    test('a save of this device\'s that a snapshot holds goes up as a new '
        'version at each session, and the newest one comes down', () async {
      server.holdsNewSaves = true;
      for (final bytes in ['save 1', 'save 2', 'save 3']) {
        await played(save(), bytes);
        await close();
      }

      expect(
        [for (final row in server.savesByRom[7]!) bytesOf(row.id)],
        ['save 1', 'save 2', 'save 3'],
      );
      expect(server.savesByRom[7]!.map((row) => row.slot).toSet(), {
        'autosave',
      });
      // Nothing changed since: nothing is sent again.
      await close();
      expect(server.savesByRom[7], hasLength(3));

      await save().delete();
      await launch();
      expect(save().readAsStringSync(), 'save 3');
    });

    test('a save refused once the player has connected elsewhere goes '
        'nowhere', () async {
      await synced();
      server.failNext(RommCall.updateSave, () {
        server.configure(serverUrl: 'http://other.test', apiKey: 'k');
        return FakeRommService.heldBySnapshot();
      });
      await played(save(), 'save 2');
      server.uploads.clear();

      await provider.syncGameSavesAfterClose(game);

      expect(server.uploads, isEmpty);
      expect(provider.uploadFailures.value.games, ['Game']);
    });

    test('a refused state is a failed upload: it has no versions', () async {
      final (_, ownState) = await synced();
      server.failNext(RommCall.updateState, FakeRommService.heldBySnapshot());
      await played(state(), 'state 2');

      await provider.syncGameSavesAfterClose(game);

      expect(provider.uploadFailures.value.games, ['Game']);
      expect(server.statesByRom[7]!.map((row) => row.id), [ownState]);
    });

    test('any other refusal of a save is a failed upload', () async {
      await synced();
      server.failNext(
        RommCall.updateSave,
        RommException('Update failed (409)', statusCode: 409),
      );
      await played(save(), 'save 2');

      await provider.syncGameSavesAfterClose(game);

      expect(provider.uploadFailures.value.games, ['Game']);
      expect(server.savesByRom[7], hasLength(1));
    });

    test('the provider\'s listing doesn\'t offer them', () async {
      final (own, ownState) = await synced();
      otherAppSaves();

      final files = await provider.listSaves(gameId: '7');

      expect(files.map((f) => f.id), ['$own', '$ownState']);
    });

    test('another device\'s version that can\'t be read, even with a 404, is '
        'never written over', () async {
      final (own, _) = await synced();
      server.rewrite(own, 'theirs'.codeUnits, isState: false);
      server.alter(
        own,
        isState: false,
        change: (old) => RommAsset(
          id: old.id,
          romId: old.romId,
          fileName: old.fileName,
          fileSizeBytes: old.fileSizeBytes,
          isState: false,
          updatedAt: DateTime.now().toUtc().add(const Duration(minutes: 30)),
          slot: old.slot,
          channelId: old.channelId,
          contentHash: old.contentHash,
          downloadPath: old.downloadPath,
        ),
      );
      await played(save(), 'save 2');
      server.failNext(
        RommCall.downloadAssetByPath,
        RommException('Download failed (404)', statusCode: 404),
      );

      await provider.syncGameSavesAfterClose(game);

      expect(bytesOf(own), 'theirs');
      expect(provider.uploadFailures.value.games, ['Game']);
    });

    group('a device that took a snapshot before', () {
      /// Syncs the save 'save 1', then takes another app's 'theirs' over it,
      /// as the sync did before NEO-383, and plays on. Returns the id of this
      /// device's own row, which still holds 'save 1'. With [pruned], RomM
      /// has let that snapshot go since, for a later one.
      Future<int> tookSnapshot({bool pruned = false}) async {
        final (own, _) = await synced();
        final theirs = server.seedSave(
          7,
          'Game [2027-01-01_10-00-00-123].srm',
          'theirs'.codeUnits,
          slot: 'autosave',
          updatedAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        );
        await launch();
        expect(save().readAsStringSync(), 'theirs');
        server.alter(
          theirs.id,
          isState: false,
          change: (old) => RommAsset(
            id: old.id,
            romId: old.romId,
            fileName: old.fileName,
            fileSizeBytes: old.fileSizeBytes,
            isState: false,
            updatedAt: old.updatedAt,
            channelId: _channel,
            contentHash: old.contentHash,
            downloadPath: old.downloadPath,
          ),
        );
        if (pruned) {
          server.remove(theirs.id, isState: false);
          server.seedSave(
            7,
            'Game [2027-01-01_12-00-00-456].srm',
            'theirs, later'.codeUnits,
            channelId: _channel,
            updatedAt: DateTime.now().toUtc().add(const Duration(hours: 2)),
          );
        }
        await played(save(), 'theirs, played on');
        return own;
      }

      List<String> kept() => [
        for (final f in Directory(
          p.join(root.path, 'saves'),
        ).listSync().whereType<File>())
          if (f.path.contains(RomMSyncProvider.conflictBackupMarker))
            f.readAsStringSync(),
      ];

      test('keeps what its own row holds before writing over it, '
          'once', () async {
        final own = await tookSnapshot();

        await close();

        expect(bytesOf(own), 'theirs, played on');
        expect(kept(), ['save 1']);
        await played(save(), 'and on');
        await close();
        expect(bytesOf(own), 'and on');
        expect(kept(), ['save 1'], reason: 'the row is its own again');
      });

      test('does so when RomM no longer has that snapshot, but a later '
          'one', () async {
        final own = await tookSnapshot(pruned: true);

        await close();

        expect(bytesOf(own), 'theirs, played on');
        expect(kept(), ['save 1']);
      });

      test('does so at a sweep too, where its refused uploads are '
          'retried', () async {
        final own = await tookSnapshot();

        final result = await provider.retryPendingUploads();

        expect(result.success, isTrue, reason: result.message);
        expect(bytesOf(own), 'theirs, played on');
        expect(kept(), ['save 1']);
      });

      test('waits when its own row can\'t be read now', () async {
        final own = await tookSnapshot();
        server.failNext(
          RommCall.downloadAssetByPath,
          const SocketException('server unreachable'),
        );

        await provider.syncGameSavesAfterClose(game);

        expect(provider.uploadFailures.value.games, ['Game']);
        expect(bytesOf(own), 'save 1');
        await close();
        expect(bytesOf(own), 'theirs, played on');
        expect(kept(), ['save 1']);
      });

      test('goes ahead when RomM has lost what its own row held', () async {
        final own = await tookSnapshot();
        server.failNext(
          RommCall.downloadAssetByPath,
          RommException('Download failed (404)', statusCode: 404),
        );

        await close();

        expect(bytesOf(own), 'theirs, played on');
        expect(kept(), isEmpty);
      });
    });
  });
}
