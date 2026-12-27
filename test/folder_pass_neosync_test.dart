import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/neosync_save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:path/path.dart' as p;

import 'support/engine_run_fakes.dart';
import 'support/fake_neosync_server.dart';
import 'support/folder_pass_fakes.dart';

// The folder pass over NeoSync's real transport, against a fake of the live
// API: devices taking turns on a folder's files, what a new file is created
// with, and rows filed before rows named their emulator.

List<int> _b(String text) => utf8.encode(text);

final _account = SyncScope.neoSync(FakeNeoSyncServer.userId);

/// One device with its own disk, record and kept copies, on the shared
/// server.
class _Device {
  _Device(FakeNeoSyncServer server, String name, Directory uploads)
    : transport = NeoSyncSaveTransport(
        server.serviceFor(name),
        account: _account,
        currentAccount: () async => _account,
      ) {
    files.makeFolder(folderRoot);
    disk = FakeSaveDisk(files, copies, uploads);
  }

  final NeoSyncSaveTransport transport;
  final files = RunFileFacts(userName: 'deck');
  final store = RunStore();
  final copies = FakeKeptCopies();
  late final FakeSaveDisk disk;
  final connection = SyncConnection.neoSync(_account);

  String path(String relative) => '$folderRoot/$relative';

  void local(String relative, List<int> bytes) =>
      files.write(path(relative), bytes);

  Future<List<int>?> bytesAt(String relative) => files.bytesOf(path(relative));

  final target = FolderPassTarget(
    system: folderSystem,
    emulator: folderEmulator,
    root: folderRoot,
    place: folderPlace,
    legacyPlace: legacyFolderPlace,
    library: [folderGame],
    context: p.posix,
  );

  Future<GamePassResult> pass() async {
    final plan = await GamePassPlanner(
      transport: transport,
      store: store,
      files: files,
      connection: connection,
    ).planFolder(target, emulatorMayBeOpen: () => false);
    expect(plan.failure, isNull);
    return GamePassRunner(
      transport: transport,
      store: store,
      files: files,
      connection: connection,
      copies: copies,
      disk: disk,
    ).runFolder(plan, target: target, emulatorMayBeOpen: () => false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeNeoSyncServer server;
  late Directory uploads;

  setUp(() async {
    FakeNeoSyncServer.signIn();
    server = FakeNeoSyncServer();
    uploads = await Directory.systemTemp.createTemp('folder-pass-neosync');
  });

  tearDown(() async {
    CredentialStore.debugReset();
    if (await uploads.exists()) await uploads.delete(recursive: true);
  });

  Map<String, String> fieldsOf(List<(String, String)> upload) => {
    for (final (key, value) in upload) key: value,
  };

  test('two devices take turns on a folder file', () async {
    final deck = _Device(server, 'A', uploads);
    final handheld = _Device(server, 'B', uploads);

    deck.local('card/GZLE.gci', _b('one'));
    expect(
      (await deck.pass()).saves.single.outcome,
      SaveRunOutcome.uploadedAsNew,
    );

    expect(
      (await handheld.pass()).saves.single.outcome,
      SaveRunOutcome.downloaded,
    );
    expect(await handheld.bytesAt('card/GZLE.gci'), _b('one'));

    handheld.local('card/GZLE.gci', _b('two'));
    expect(
      (await handheld.pass()).saves.single.outcome,
      SaveRunOutcome.uploaded,
    );

    final back = (await deck.pass()).saves.single;
    expect(back.decision!.syncCase, SyncCase.changedOnServer);
    expect(back.outcome, SaveRunOutcome.downloaded);
    expect(await deck.bytesAt('card/GZLE.gci'), _b('two'));

    // In sync on both now: nothing more moves.
    final settled = (await deck.pass()).saves.single;
    expect(settled.outcome, SaveRunOutcome.nothing);
    expect(server.rows, hasLength(1));
  });

  test('changed on both devices: each leaves it alone, waiting', () async {
    final deck = _Device(server, 'A', uploads);
    final handheld = _Device(server, 'B', uploads);
    deck.local('GZLE.gci', _b('one'));
    await deck.pass();
    await handheld.pass();

    handheld.local('GZLE.gci', _b('handheld'));
    await handheld.pass();
    deck.local('GZLE.gci', _b('deck'));

    final save = (await deck.pass()).saves.single;
    expect(save.decision!.syncCase, SyncCase.changedOnBoth);
    expect(save.outcome, SaveRunOutcome.waiting);
    expect(save.bell, isTrue);
    expect(await deck.bytesAt('GZLE.gci'), _b('deck'));
    expect(server.rows.values.single.bytes, _b('handheld'));
  });

  test('a new file is created as today\'s folder upload sends it: its path '
      'in the folder, the custom type, the emulator and a game name', () async {
    final deck = _Device(server, 'A', uploads);
    deck
      ..local('card/GZLE.gci', _b('one'))
      ..local('.gci', _b('dot'));

    await deck.pass();

    final sent = server.uploads.map(fieldsOf).toList();
    expect(sent.map((f) => f['file_path']), ['card/GZLE.gci', '.gci']);
    expect(sent.map((f) => f['game_name']), ['GZLE', 'Shared Save']);
    for (final fields in sent) {
      expect(fields['type'], 'custom');
      expect(fields['system_id'], folderSystem);
      expect(fields['emulator_id'], folderEmulator);
      expect(fields['base_revision'], '0');
    }
  });

  test('two files of one name in two subfolders are two rows', () async {
    final deck = _Device(server, 'A', uploads);
    deck
      ..local('slot1/GZLE.gci', _b('one'))
      ..local('slot2/GZLE.gci', _b('two'));

    final result = await deck.pass();
    expect(
      result.saves.map((s) => s.outcome),
      everyElement(SaveRunOutcome.uploadedAsNew),
    );
    expect(server.rows.values.map((r) => r.filePath), [
      'slot1/GZLE.gci',
      'slot2/GZLE.gci',
    ]);
  });

  test('legacy rows: one holding this device\'s bytes is recorded, one with '
      'no file here never comes down, and one under another emulator\'s '
      'prefix is left alone', () async {
    server
      ..seed(legacyFolderPlace, 'v2/custom/dolphin/card/Old.gci', _b('old'))
      ..seed(legacyFolderPlace, 'Same.gci', _b('same'))
      ..seed(legacyFolderPlace, 'v2/custom/pcsx2/Mine.gci', _b('theirs'));
    final deck = _Device(server, 'A', uploads);
    deck
      ..local('Same.gci', _b('same'))
      ..local('Mine.gci', _b('mine'));

    final result = await deck.pass();
    expect(result[folderFile('Same.gci')]!.outcome, SaveRunOutcome.adopted);
    expect(result[folderFile('card/Old.gci')], isNull);
    expect(await deck.bytesAt('card/Old.gci'), isNull);
    expect(
      result[folderFile('Mine.gci')]!.outcome,
      SaveRunOutcome.uploadedAsNew,
    );
    expect(await deck.bytesAt('Mine.gci'), _b('mine'));
    expect(server.uploads.map((u) => fieldsOf(u)['file_path']), ['Mine.gci']);
  });
}
