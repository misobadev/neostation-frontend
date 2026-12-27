import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/neosync_save_transport.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/engine/sync_scope.dart';

import 'support/engine_scenario_fakes.dart';
import 'support/fake_neosync_server.dart';

// NeoSync's shapes in the multi-device scenarios (NEO-342), on the real
// NeoSync transport over a fake of the live API: places instead of games,
// the game's name on a create, and a write over a save made again at the
// same path. One account only: the credential store is global, so the
// devices also share one NeoSync device id (registered once, then read back
// from it), which is harmless here: the fake ignores the device id header.

const _savePlace = NeoSyncPlaceRef('save', 'nes', 'retroarch.fceumm');
const _statePlace = NeoSyncPlaceRef('state', 'nes', 'retroarch.fceumm');

final _alpha = SaveGame(
  system: 'nes',
  romFileName: 'Alpha.nes',
  extensions: const ['nes', 'zip'],
);
final _bravo = SaveGame(
  system: 'nes',
  romFileName: 'Bravo.nes',
  extensions: const ['nes', 'zip'],
);

final _srm = GameSaveIdentity(_alpha.key, SaveKind.save, '.srm');
final _st = GameSaveIdentity(_alpha.key, SaveKind.state, '.state');
const _srmFile = 'saves/Alpha.srm';
const _stFile = 'states/Alpha.state';

List<int> _b(String text) => utf8.encode(text);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final account = SyncScope.neoSync(FakeNeoSyncServer.userId);
  final fceumm = File('test/fixtures/fceumm_sample.state').readAsBytesSync();

  late FakeNeoSyncServer server;
  late SaveVersions versions;

  setUp(() {
    FakeNeoSyncServer.signIn();
    server = FakeNeoSyncServer();
    versions = SaveVersions();
  });

  tearDown(CredentialStore.debugReset);

  SimulatedDevice device(String name) => SimulatedDevice(
    name: name,
    transport: NeoSyncSaveTransport(
      server.serviceFor(name),
      account: account,
      currentAccount: () async => account,
    ),
    connection: SyncConnection.neoSync(account),
    places: ScenarioPlaces(
      [_savePlace, _statePlace],
      statePlace: _statePlace,
      pathHintFor: (name) => 'fceumm/$name',
      gameName: 'Alpha',
    ),
    game: _alpha,
    library: [_alpha, _bravo],
  )..versions = versions;

  /// The fields of the upload sent for [path].
  Map<String, String> uploadOf(String path) {
    final fields = server.uploads
        .map((u) => {for (final (k, v) in u) k: v})
        .where((u) => u['file_path'] == path)
        .toList();
    return fields.single;
  }

  Iterable<List<int>> rowsHeld() => server.rows.values.map((r) => r.bytes);

  test('two devices take turns; each create sends the game\'s name', () async {
    final a = device('A');
    final b = device('B');

    await a.play(_srmFile, _b('A1'));
    await a.play(_stFile, fceumm);
    var step = await a.launch();
    expect(step.caseOf(_srm), SyncCase.newHere);
    step = await a.close();
    expect(step.outcomeOf(_srm), SaveRunOutcome.uploadedAsNew);
    expect(step.outcomeOf(_st), SaveRunOutcome.uploadedAsNew);
    final save = uploadOf('fceumm/Alpha.srm');
    expect(save['game_name'], 'Alpha');
    expect(save['type'], 'save');
    expect(save['base_revision'], '0');
    final state = uploadOf('fceumm/Alpha.state');
    expect(state['game_name'], 'Alpha');
    expect(state['type'], 'state');
    expect(state['is_state'], 'true');

    // B, with neither: both new on the server (case 6).
    step = await b.launch();
    expect(step.caseOf(_srm), SyncCase.newOnServer);
    expect(step.caseOf(_st), SyncCase.newOnServer);
    expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
    expect(step.outcomeOf(_st), SaveRunOutcome.downloaded);
    expect(await b.bytesAt(_srmFile), _b('A1'));
    expect(await b.bytesAt(_stFile), fceumm);
    await b.play(_srmFile, _b('B1'));
    step = await b.close();
    expect(step.caseOf(_srm), SyncCase.changedHere);
    expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
    expect(step.caseOf(_st), SyncCase.inSync);
    final row = server.rows.values.singleWhere(
      (r) => r.filePath == 'fceumm/Alpha.srm',
    );
    expect(row.bytes, _b('B1'));
    expect(row.revision, 2);

    // A again: changed on the server only, over a slot copy (case 3).
    step = await a.launch();
    expect(step.caseOf(_srm), SyncCase.changedOnServer);
    expect(step.outcomeOf(_srm), SaveRunOutcome.downloaded);
    expect(await a.bytesAt(_srmFile), _b('B1'));
    expect(await a.slotOf(_srmFile), _b('A1'));
    await a.play(_srmFile, _b('A2'));
    step = await a.close();
    expect(step.outcomeOf(_srm), SaveRunOutcome.uploaded);
    expect(row.bytes, _b('A2'));
    expect(server.rows, hasLength(2));

    await expectNoSaveLost(versions, devices: [a, b], elsewhere: rowsHeld());
  });

  test('another game\'s rows in a place are left alone', () async {
    final bravo = server.seed(
      _savePlace,
      'fceumm/Bravo.srm',
      _b('bravo'),
      gameName: 'Bravo',
    );
    versions.add(bravo.bytes);
    final a = device('A');
    await a.play(_srmFile, _b('A1'));

    var step = await a.launch();
    expect(step.plan.leftAlone, [LeftAloneReason.anotherGame]);
    expect(step.plan[_srm]!.listedInFull, isTrue);
    expect(step.caseOf(_srm), SyncCase.newHere);
    step = await a.close();
    expect(step.outcomeOf(_srm), SaveRunOutcome.uploadedAsNew);
    expect(step.result.saves.map((s) => s.identity), [_srm]);

    expect(bravo.bytes, _b('bravo'));
    expect(bravo.revision, 1);
    expect(server.uploads, hasLength(1));
    expect(await a.bytesAt('saves/Bravo.srm'), isNull);

    await expectNoSaveLost(versions, devices: [a], elsewhere: rowsHeld());
  });

  test('an update over a save made again at its path (wroteOver) is '
      'adopted; fragile but passing', () async {
    // The device that made it again keeps its bytes only in the
    // before-download slot.
    final a = device('A');
    final b = device('B');
    await a.play(_srmFile, _b('A1'));
    await a.launch();
    await a.close();
    await b.launch();
    await b.close();
    final first = server.rows.values.single;
    expect(first.revision, 1);

    // B deletes the save and makes it again at the same path, at revision
    // 1, after A's transport listed the row and before the server writes
    // A's update from revision 1.
    await b.play(_srmFile, _b('made again'));
    await a.play(_srmFile, _b('A2'));
    late RemoteSave bWrote;
    late String againId;
    server.beforeNextWrite = () {
      server.rows.remove(first.id);
      final again = server.seed(
        _savePlace,
        'fceumm/Alpha.srm',
        _b('made again'),
        gameName: 'Alpha',
      );
      againId = again.id;
      bWrote = NeoSyncSaveTransport.parseRow(again.toJson())!.facts;
    };
    var step = await a.close();
    await recordWritten(b, _srmFile, _srm, bWrote);

    // The bytes went over the row made again: the transport says stale with
    // wroteOver, and the run, deciding again, finds A's own bytes there
    // (case 1) and adopts the row.
    expect(step.caseOf(_srm), SyncCase.changedHere);
    expect(step.outcomeOf(_srm), SaveRunOutcome.adopted);
    final row = server.rows.values.single;
    expect(row.id, againId);
    expect(row.bytes, _b('A2'));
    final item = (await a.store.findItem(a.path(_srmFile)) as SyncItemOne).item;
    final remote = await a.store.remoteOf(item.id, a.connection);
    expect(remote!.serverId, againId);
    expect(remote.baseHash, md5.convert(_b('A2')).toString());
    expect(step[_srm]!.decision!.syncCase, SyncCase.inSync);

    // B's next launch takes A's: B's "made again" is kept, but only in the
    // slot the next download replaces (a decided limit).
    step = await b.launch();
    expect(step.caseOf(_srm), SyncCase.changedOnServer);
    expect(await b.bytesAt(_srmFile), _b('A2'));
    expect(await b.slotOf(_srmFile), _b('made again'));

    await expectNoSaveLost(versions, devices: [a, b], elsewhere: rowsHeld());
  });
}
