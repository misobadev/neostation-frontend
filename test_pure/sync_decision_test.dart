import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:test/test.dart';

/// The record of a save last synced at revision 1, holding `aaa`.
const _record = SyncRecordFacts(
  scoped: true,
  baseHash: 'aaa',
  baseRevision: 1,
  serverTime: 1000,
  serverId: 's1',
);

/// The server's row `s1` at [revision], holding [hash], with a hash that can
/// be compared.
ServerRow _row(
  int revision,
  String hash, {
  RowCore core = const RowCoreNotRead(),
}) => ServerRow(
  id: 's1',
  hash: hash,
  hashComparable: true,
  revision: revision,
  serverTime: revision * 1000,
  core: core,
);

SaveFacts _facts({
  SyncFileKind kind = SyncFileKind.save,
  LocalSide here = const LocalPresent('aaa'),
  SyncRecordFacts? record = _record,
  ServerSide? server,
  bool inSyncElsewhere = false,
  LaunchDownloadFacts? launchDownload,
}) => SaveFacts(
  kind: kind,
  here: here,
  record: record,
  server: server ?? _row(1, 'aaa'),
  inSyncElsewhere: inSyncElsewhere,
  launchDownload: launchDownload,
);

/// One cell's expected answer, short of its case and status.
class _Cell {
  const _Cell(
    this.action,
    this.state, {
    this.kept = KeptCopy.none,
    this.bell = false,
  });

  final SyncAction action;
  final SyncRecordState? state;
  final KeptCopy kept;
  final bool bell;

  @override
  String toString() =>
      '${action.name}, state ${state?.stored}'
      '${kept == KeptCopy.none ? '' : ', keeps ${kept.name}'}'
      '${bell ? ', bell' : ''}';
}

/// One row of the table: the facts that put a save in [syncCase], its
/// status, and the expected answer at each moment.
class _Row {
  const _Row(this.syncCase, this.facts, this.status, this.cells);

  final SyncCase syncCase;
  final SaveFacts facts;
  final SyncStatus status;
  final Map<SyncMoment, _Cell> cells;
}

const _none = SyncAction.none;
const _synced = SyncRecordState.synced;
const _waiting = SyncRecordState.conflictWaiting;
const _goneHere = SyncRecordState.goneHere;
const _goneHereTold = SyncRecordState.goneHereTold;

/// The record of a save gone here (case 10) that no download put back:
/// last synced at revision 1, holding `aaa`.
const _goneHereRecord = SyncRecordFacts(
  scoped: true,
  baseHash: 'aaa',
  baseRevision: 1,
  serverTime: 1000,
  serverId: 's1',
  state: SyncRecordState.goneHere,
);

/// [_goneHereRecord] once the bell said a file appeared (case 10b).
const _told = SyncRecordFacts(
  scoped: true,
  baseHash: 'aaa',
  baseRevision: 1,
  serverTime: 1000,
  serverId: 's1',
  state: SyncRecordState.goneHereTold,
);

const _moments = [
  SyncMoment.launch,
  SyncMoment.returnOrClose,
  SyncMoment.sweep,
  SyncMoment.folderPass,
  SyncMoment.statusOnly,
];

Map<SyncMoment, _Cell> _cells(
  _Cell launch,
  _Cell returnOrClose,
  _Cell sweep,
  _Cell folderPass,
  _Cell statusOnly,
) => {
  SyncMoment.launch: launch,
  SyncMoment.returnOrClose: returnOrClose,
  SyncMoment.sweep: sweep,
  SyncMoment.folderPass: folderPass,
  SyncMoment.statusOnly: statusOnly,
};

final _table = <_Row>[
  _Row(
    SyncCase.inSync,
    _facts(),
    SyncStatus.inSync,
    _cells(
      const _Cell(_none, _synced),
      const _Cell(_none, _synced),
      const _Cell(_none, _synced),
      const _Cell(_none, _synced),
      const _Cell(_none, _synced),
    ),
  ),
  _Row(
    SyncCase.changedHere,
    _facts(here: const LocalPresent('bbb')),
    SyncStatus.uploadDue,
    _cells(
      const _Cell(_none, _synced),
      const _Cell(SyncAction.upload, _synced),
      const _Cell(SyncAction.upload, _synced),
      const _Cell(SyncAction.upload, _synced),
      const _Cell(_none, _synced),
    ),
  ),
  _Row(
    SyncCase.changedOnServer,
    _facts(server: _row(2, 'ccc')),
    SyncStatus.newerOnServer,
    _cells(
      const _Cell(SyncAction.download, _synced),
      const _Cell(_none, _synced),
      const _Cell(_none, _synced),
      const _Cell(SyncAction.download, _synced),
      const _Cell(_none, _synced),
    ),
  ),
  _Row(
    SyncCase.changedOnBoth,
    _facts(here: const LocalPresent('bbb'), server: _row(2, 'ccc')),
    SyncStatus.conflict,
    _cells(
      const _Cell(SyncAction.ask, _synced),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(_none, _synced),
    ),
  ),
  _Row(
    SyncCase.newHere,
    _facts(
      here: const LocalPresent('bbb'),
      record: null,
      server: const ServerAbsent(),
    ),
    SyncStatus.uploadDue,
    _cells(
      const _Cell(_none, null),
      const _Cell(SyncAction.uploadAsNew, _synced),
      const _Cell(SyncAction.uploadAsNew, _synced),
      const _Cell(SyncAction.uploadAsNew, _synced),
      const _Cell(_none, null),
    ),
  ),
  _Row(
    SyncCase.newOnServer,
    _facts(here: const LocalAbsent(), record: null, server: _row(2, 'ccc')),
    SyncStatus.newerOnServer,
    _cells(
      const _Cell(SyncAction.download, _synced),
      const _Cell(_none, null),
      const _Cell(_none, null),
      const _Cell(SyncAction.download, _synced),
      const _Cell(_none, null),
    ),
  ),
  _Row(
    SyncCase.firstMeetingSame,
    _facts(
      here: const LocalPresent('ccc'),
      record: null,
      server: _row(2, 'ccc'),
    ),
    SyncStatus.inSync,
    _cells(
      const _Cell(SyncAction.adopt, _synced),
      const _Cell(SyncAction.adopt, _synced),
      const _Cell(SyncAction.adopt, _synced),
      const _Cell(SyncAction.adopt, _synced),
      const _Cell(_none, null),
    ),
  ),
  _Row(
    SyncCase.firstMeetingDiffers,
    _facts(
      here: const LocalPresent('bbb'),
      record: null,
      server: _row(2, 'ccc'),
    ),
    SyncStatus.conflict,
    _cells(
      const _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.localNeverTidied,
        bell: true,
      ),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.localNeverTidied,
        bell: true,
      ),
      const _Cell(_none, null),
    ),
  ),
  _Row(
    SyncCase.firstMeetingAfterSwitch,
    _facts(
      here: const LocalPresent('bbb'),
      record: null,
      server: _row(2, 'ccc'),
      inSyncElsewhere: true,
    ),
    SyncStatus.conflict,
    _cells(
      const _Cell(SyncAction.ask, null),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(SyncAction.waitForLaunch, _waiting, bell: true),
      const _Cell(_none, null),
    ),
  ),
  _Row(
    SyncCase.deletedOnServer,
    _facts(server: const ServerAbsent()),
    SyncStatus.deletedOnServer,
    _cells(
      const _Cell(_none, SyncRecordState.deletedOnServer),
      const _Cell(_none, SyncRecordState.deletedOnServer),
      const _Cell(_none, SyncRecordState.deletedOnServer),
      const _Cell(_none, SyncRecordState.deletedOnServer),
      const _Cell(_none, _synced),
    ),
  ),
  _Row(
    SyncCase.deletedHere,
    _facts(here: const LocalAbsent()),
    SyncStatus.newerOnServer,
    _cells(
      const _Cell(SyncAction.download, _synced),
      const _Cell(_none, _goneHere),
      const _Cell(_none, _goneHere),
      const _Cell(SyncAction.download, _synced),
      const _Cell(_none, _synced),
    ),
  ),
  // A file appeared while the save was gone here, and the server still has
  // its copy, unchanged since the last sync: settled as case 8a.
  _Row(
    SyncCase.goneHereThenFile,
    _facts(here: const LocalPresent('bbb'), record: _goneHereRecord),
    SyncStatus.conflict,
    _cells(
      const _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.localNeverTidied,
        bell: true,
      ),
      const _Cell(_none, _goneHereTold, bell: true),
      const _Cell(_none, _goneHereTold, bell: true),
      const _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.localNeverTidied,
        bell: true,
      ),
      const _Cell(_none, _goneHere),
    ),
  ),
  _Row(
    SyncCase.goneOnBoth,
    _facts(here: const LocalAbsent(), server: const ServerAbsent()),
    SyncStatus.noSave,
    _cells(
      const _Cell(SyncAction.dropRecord, null),
      const _Cell(SyncAction.dropRecord, null),
      const _Cell(SyncAction.dropRecord, null),
      const _Cell(SyncAction.dropRecord, null),
      const _Cell(_none, _synced),
    ),
  ),
  _Row(
    SyncCase.launchDownloadIgnored,
    _ignoredDownload(),
    SyncStatus.downloadAgain,
    _cells(
      const _Cell(SyncAction.resetThenDownload, _synced, bell: true),
      const _Cell(
        SyncAction.resetRecord,
        SyncRecordState.downloadAgain,
        bell: true,
      ),
      const _Cell(
        SyncAction.resetRecord,
        SyncRecordState.downloadAgain,
        bell: true,
      ),
      const _Cell(SyncAction.resetThenDownload, _synced, bell: true),
      const _Cell(_none, _synced),
    ),
  ),
];

/// A launch downloaded `ddd` over `aaa`, and the file holds `aaa` again. By
/// hashes alone it would be case 2: changed here, unchanged on the server.
SaveFacts _ignoredDownload({
  bool unsyncedHere = false,
  bool chosenServerCopy = false,
}) => _facts(
  record: const SyncRecordFacts(
    scoped: true,
    baseHash: 'ddd',
    baseRevision: 2,
    serverTime: 2000,
    serverId: 's1',
  ),
  server: _row(2, 'ddd'),
  launchDownload: LaunchDownloadFacts(
    beforeHash: 'aaa',
    downloadedHash: 'ddd',
    unsyncedHere: unsyncedHere,
    chosenServerCopy: chosenServerCopy,
  ),
);

/// The answer for [facts] at [moment].
SyncDecision _decide(
  SaveFacts facts,
  SyncMoment moment, {
  bool launchSynced = false,
  PlayerChoice choice = PlayerChoice.none,
}) => decideSync(facts, moment, launchSynced: launchSynced, choice: choice);

/// [_record] with the state and file time given.
SyncRecordFacts _recordOf({
  SyncRecordState state = _synced,
  int? fileTime,
  SeenVersion? seen,
}) => SyncRecordFacts(
  scoped: true,
  baseHash: 'aaa',
  baseRevision: 1,
  serverTime: 1000,
  serverId: 's1',
  state: state,
  fileTime: fileTime,
  seen: seen,
);

String _momentName(SyncMoment moment) => switch (moment) {
  SyncMoment.launch => 'launch',
  SyncMoment.returnOrClose => 'return or close',
  SyncMoment.sweep => 'sweep',
  SyncMoment.folderPass => 'folder pass',
  SyncMoment.statusOnly => 'status only',
};

/// A save state, with this device's state written by core `fceumm`.
SaveFacts _state({
  String hash = 'aaa',
  String? localCore = 'fceumm',
  SyncRecordFacts? record = _record,
  required ServerSide server,
}) => _facts(
  kind: SyncFileKind.state,
  here: LocalPresent(hash, core: localCore),
  record: record,
  server: server,
);

/// The conflict table as pure rules: which case a save is in, and what the
/// engine does in that case at each moment. Nothing in lib/ uses it yet.
void main() {
  group('the table', () {
    for (final row in _table) {
      test('case ${row.syncCase.number} is classified from its facts', () {
        expect(classifySave(row.facts), row.syncCase);
      });
      for (final moment in _moments) {
        final cell = row.cells[moment]!;
        test(
          'case ${row.syncCase.number} at ${_momentName(moment)}: $cell',
          () {
            expect(
              _decide(row.facts, moment),
              SyncDecision(
                syncCase: row.syncCase,
                action: cell.action,
                state: cell.state,
                status: row.status,
                kept: cell.kept,
                bell: cell.bell,
              ),
            );
          },
        );
      }
    }

    test('covers every case of the table, 1 to 12 with 8a, 8b and 10b', () {
      expect(_table.map((row) => row.syncCase.number), [
        '1',
        '2',
        '3',
        '4',
        '5',
        '6',
        '7',
        '8a',
        '8b',
        '9',
        '10',
        '10b',
        '11',
        '12',
      ]);
    });
  });

  group('case 4 on return', () {
    final facts = _facts(
      here: const LocalPresent('bbb'),
      server: _row(2, 'ccc'),
    );

    test('case 4 at return or close after a synced launch: uploads this '
        "device's, keeps the server's copy and rings the bell", () {
      expect(
        _decide(facts, SyncMoment.returnOrClose, launchSynced: true),
        const SyncDecision(
          syncCase: SyncCase.changedOnBoth,
          action: SyncAction.upload,
          state: _synced,
          status: SyncStatus.conflict,
          kept: KeptCopy.server,
          bell: true,
        ),
      );
    });

    test('case 4 at return or close after a launch that did not sync: '
        'nothing moves, it waits for a launch, and the bell says so', () {
      expect(
        _decide(facts, SyncMoment.returnOrClose, launchSynced: false),
        const SyncDecision(
          syncCase: SyncCase.changedOnBoth,
          action: SyncAction.waitForLaunch,
          state: _waiting,
          status: SyncStatus.conflict,
          bell: true,
        ),
      );
    });

    test('"the launch synced" changes nothing at the other moments', () {
      for (final moment in [SyncMoment.launch, SyncMoment.sweep]) {
        expect(
          _decide(facts, moment, launchSynced: true),
          _decide(facts, moment),
        );
      }
    });
  });

  group('changed on the server', () {
    test('a revision decides over the hash: the same revision is unchanged, '
        'whatever the hash says', () {
      final facts = _facts(
        server: const ServerRow(
          id: 's1',
          hash: 'ccc',
          hashComparable: true,
          revision: 1,
          serverTime: 1000,
        ),
      );
      expect(classifySave(facts), SyncCase.inSync);
    });

    test('a revision decides over the hash: another revision has moved on, '
        'whatever the hash says', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        server: const ServerRow(
          id: 's1',
          hash: 'aaa',
          hashComparable: true,
          revision: 2,
          serverTime: 1000,
        ),
      );
      expect(classifySave(facts), SyncCase.changedOnBoth);
    });

    test('a revision is compared for equality only, not as a counter', () {
      final facts = _facts(
        server: const ServerRow(
          id: 's1',
          hash: 'ccc',
          hashComparable: true,
          revision: 0,
        ),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
    });

    test('without a revision on both sides, a hash that can be compared '
        "decides, and the server's time is not read", () {
      const record = SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        serverTime: 1000,
        serverId: 's1',
      );
      final unchanged = _facts(
        record: record,
        server: const ServerRow(
          id: 's1',
          hash: 'AAA',
          hashComparable: true,
          revision: 7,
          serverTime: 5000,
        ),
      );
      expect(classifySave(unchanged), SyncCase.inSync);
      final moved = _facts(
        record: record,
        server: const ServerRow(
          id: 's1',
          hash: 'ccc',
          hashComparable: true,
          serverTime: 1000,
        ),
      );
      expect(classifySave(moved), SyncCase.changedOnServer);
    });

    test('a hash that cannot be compared decides nothing: the server time '
        'does', () {
      const record = SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        serverTime: 1000,
        serverId: 's1',
      );
      final moved = _facts(
        record: record,
        server: const ServerRow(id: 's1', hash: 'aaa', serverTime: 2000),
      );
      expect(classifySave(moved), SyncCase.changedOnServer);
      final unchanged = _facts(
        here: const LocalPresent('bbb'),
        record: record,
        server: const ServerRow(id: 's1', hash: 'ccc', serverTime: 1000),
      );
      expect(classifySave(unchanged), SyncCase.changedHere);
    });

    test('a hash that cannot be compared never makes two copies the same', () {
      final facts = _facts(
        here: const LocalPresent('ccc'),
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          serverTime: 1000,
          serverId: 's1',
        ),
        server: const ServerRow(id: 's1', hash: 'ccc', serverTime: 2000),
      );
      expect(classifySave(facts), SyncCase.changedOnBoth);
    });

    test("another row's revision and time say nothing about this one", () {
      final facts = _facts(
        server: const ServerRow(id: 's2', revision: 1, serverTime: 1000),
      );
      expect(classifySave(facts), SyncCase.uncompared);
    });

    test("another row with this device's content is in sync, and its id is "
        'taken', () {
      final facts = _facts(
        server: const ServerRow(
          id: 's2',
          hash: 'AAA',
          hashComparable: true,
          revision: 1,
        ),
      );
      expect(classifySave(facts), SyncCase.inSync);
      expect(_decide(facts, SyncMoment.returnOrClose).action, SyncAction.adopt);
    });
  });

  group('changed here', () {
    test('goes by the hash only', () {
      expect(
        classifySave(_facts(here: const LocalPresent('AAA'))),
        SyncCase.inSync,
      );
      expect(
        classifySave(_facts(here: const LocalPresent('bbb'))),
        SyncCase.changedHere,
      );
    });
  });

  group('a record carried over by the update', () {
    const carried = SyncRecordFacts(scoped: true, baseHash: 'aaa');

    test("with the server's content takes its id and revision, with no "
        'transfer', () {
      for (final moment in [
        SyncMoment.launch,
        SyncMoment.returnOrClose,
        SyncMoment.sweep,
        SyncMoment.folderPass,
      ]) {
        expect(
          _decide(_facts(record: carried, server: _row(4, 'aaa')), moment),
          const SyncDecision(
            syncCase: SyncCase.inSync,
            action: SyncAction.adopt,
            state: _synced,
            status: SyncStatus.inSync,
          ),
          reason: _momentName(moment),
        );
      }
    });

    test('with other content follows the table', () {
      expect(
        classifySave(_facts(record: carried, server: _row(4, 'ccc'))),
        SyncCase.changedOnServer,
      );
    });

    test('a record that already holds the row takes nothing', () {
      expect(_decide(_facts(), SyncMoment.sweep).action, SyncAction.none);
    });
  });

  group('case 9', () {
    test('case 9 holds with no server id recorded', () {
      final facts = _facts(
        record: const SyncRecordFacts(scoped: true, baseHash: 'aaa'),
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.deletedOnServer);
      expect(
        _decide(facts, SyncMoment.returnOrClose),
        const SyncDecision(
          syncCase: SyncCase.deletedOnServer,
          action: SyncAction.none,
          state: SyncRecordState.deletedOnServer,
          status: SyncStatus.deletedOnServer,
        ),
      );
    });

    test('case 9 keeps a save that was in sync, and uploads it as a new save '
        'only once it changes', () {
      const record = SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        state: SyncRecordState.deletedOnServer,
      );
      final unchanged = _facts(record: record, server: const ServerAbsent());
      final changed = _facts(
        here: const LocalPresent('bbb'),
        record: record,
        server: const ServerAbsent(),
      );
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        expect(_decide(unchanged, moment).action, SyncAction.none);
        expect(
          _decide(changed, moment),
          const SyncDecision(
            syncCase: SyncCase.deletedOnServer,
            action: SyncAction.uploadAsNew,
            state: _synced,
            status: SyncStatus.uploadDue,
          ),
        );
      }
    });

    test('case 9 changed here at a launch: nothing moves until a return', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        server: const ServerAbsent(),
      );
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.none);
    });
  });

  group('absence needs proof', () {
    final incomplete = {
      'case 5': _facts(record: null, server: const ServerUnknown()),
      'case 9': _facts(server: const ServerUnknown()),
      'case 11': _facts(
        here: const LocalAbsent(),
        server: const ServerUnknown(),
      ),
    };
    for (final entry in incomplete.entries) {
      test('${entry.key} with an incomplete listing does nothing', () {
        expect(classifySave(entry.value), SyncCase.undetermined);
        for (final moment in _moments) {
          final decision = _decide(entry.value, moment);
          expect(decision.action, SyncAction.none, reason: moment.name);
          // A synced save whose file is gone here records that (NEO-366),
          // except at status only, which writes nothing.
          final gone =
              entry.key == 'case 11' && moment != SyncMoment.statusOnly;
          expect(
            decision.state,
            gone ? _goneHere : entry.value.record?.state,
            reason: moment.name,
          );
          expect(decision.bell, isFalse);
          expect(decision.status, SyncStatus.unknown);
        }
      });
    }

    test('a file whose presence is unknown does nothing', () {
      for (final facts in [
        _facts(here: const LocalUnknown()),
        _facts(here: const LocalUnknown(), server: _row(2, 'ccc')),
        _facts(here: const LocalUnknown(), server: const ServerAbsent()),
        _facts(here: const LocalUnknown(), record: null),
      ]) {
        expect(classifySave(facts), SyncCase.undetermined);
        for (final moment in _moments) {
          expect(_decide(facts, moment).action, SyncAction.none);
        }
      }
    });

    test('no file, no record and no row is nothing to sync', () {
      final facts = _facts(
        here: const LocalAbsent(),
        record: null,
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.noSave);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.none);
    });
  });

  group('folder files', () {
    test('the folder pass takes the server\'s copy in case 8a and keeps this '
        "device's for good", () {
      final decision = _decide(
        _facts(
          here: const LocalPresent('bbb'),
          record: null,
          server: _row(2, 'ccc'),
        ),
        SyncMoment.folderPass,
      );
      expect(decision.action, SyncAction.download);
      expect(decision.kept, KeptCopy.localNeverTidied);
      expect(decision.bell, isTrue);
    });

    test('the folder pass leaves case 4 alone, with the bell', () {
      final decision = _decide(
        _facts(here: const LocalPresent('bbb'), server: _row(2, 'ccc')),
        SyncMoment.folderPass,
        choice: PlayerChoice.server,
      );
      expect(decision.action, SyncAction.waitForLaunch);
      expect(decision.bell, isTrue);
    });

    test('the folder pass leaves case 8b alone, with the bell', () {
      final decision = _decide(
        _facts(
          here: const LocalPresent('bbb'),
          record: null,
          server: _row(2, 'ccc'),
          inSyncElsewhere: true,
        ),
        SyncMoment.folderPass,
        choice: PlayerChoice.server,
      );
      expect(decision.action, SyncAction.waitForLaunch);
      expect(decision.bell, isTrue);
    });

    test('the folder pass rings once for a file already waiting', () {
      final decision = _decide(
        _facts(
          here: const LocalPresent('bbb'),
          record: const SyncRecordFacts(
            scoped: true,
            baseHash: 'aaa',
            baseRevision: 1,
            serverId: 's1',
            state: _waiting,
          ),
          server: _row(2, 'ccc'),
        ),
        SyncMoment.folderPass,
      );
      expect(decision.action, SyncAction.waitForLaunch);
      expect(decision.bell, isFalse);
    });
  });

  group('case 12', () {
    test('case 12 comes before every other case', () {
      final facts = _ignoredDownload();
      expect(classifySave(facts), SyncCase.launchDownloadIgnored);
      // Without the launch download it is case 2, which uploads.
      expect(
        classifySave(_facts(record: facts.record, server: facts.server)),
        SyncCase.changedHere,
      );
      for (final moment in _moments) {
        expect(
          _decide(facts, moment).action,
          isNot(SyncAction.upload),
          reason: moment.name,
        );
      }
    });

    test('case 12 comes before an incomplete listing and a missing row', () {
      for (final server in [const ServerAbsent(), const ServerUnknown()]) {
        final facts = _facts(
          server: server,
          launchDownload: const LaunchDownloadFacts(
            beforeHash: 'aaa',
            downloadedHash: 'ddd',
          ),
        );
        expect(classifySave(facts), SyncCase.launchDownloadIgnored);
      }
    });

    test('case 12 with changes not yet synced waits for a launch instead of '
        'being reset', () {
      final facts = _ignoredDownload(unsyncedHere: true);
      expect(
        _decide(facts, SyncMoment.returnOrClose),
        const SyncDecision(
          syncCase: SyncCase.launchDownloadIgnored,
          action: SyncAction.waitForLaunch,
          state: _waiting,
          status: SyncStatus.conflict,
          bell: true,
        ),
      );
    });

    test('a download the file still holds is not case 12', () {
      final facts = _facts(
        here: const LocalPresent('DDD'),
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'ddd',
          baseRevision: 2,
          serverTime: 2000,
          serverId: 's1',
        ),
        server: _row(2, 'ddd'),
        launchDownload: const LaunchDownloadFacts(
          beforeHash: 'aaa',
          downloadedHash: 'ddd',
        ),
      );
      expect(classifySave(facts), SyncCase.inSync);
    });

    test('after a reset, the next launch downloads and the return uploads '
        'nothing', () {
      final facts = _facts(
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 2,
          serverTime: 2000,
          serverId: 's1',
          state: SyncRecordState.downloadAgain,
        ),
        server: _row(2, 'ddd'),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.download);
      expect(_decide(facts, SyncMoment.returnOrClose).action, SyncAction.none);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.none);
      expect(
        _decide(facts, SyncMoment.statusOnly).status,
        SyncStatus.downloadAgain,
      );
    });

    test('a save waiting for a launch counts as changed on both sides when '
        'its file isn\'t the last synced one', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: _recordOf(state: _waiting),
        // Unchanged on the server.
        server: _row(1, 'aaa'),
      );
      expect(classifySave(facts), SyncCase.changedOnBoth);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.ask);
    });

    test('a save waiting for a launch, its file the last synced one, is '
        'judged by the server\'s side: unmoved, it is in sync', () {
      for (final server in [
        _row(1, 'aaa'),
        // No hash to compare: the time tells, and nothing is fetched.
        const ServerRow(id: 's1', serverTime: 1000),
      ]) {
        final facts = _facts(
          record: _recordOf(state: _waiting),
          server: server,
        );
        for (final moment in _moments) {
          final decision = _decide(facts, moment);
          expect(decision.syncCase, SyncCase.inSync);
          expect(decision.action, isNot(SyncAction.fetch));
          expect(
            decision.state,
            moment == SyncMoment.statusOnly ? _waiting : _synced,
          );
        }
      }
    });

    test('a save waiting for a launch, its file the last synced one, comes '
        'down at a launch when the server\'s moved on, with no question', () {
      final facts = _facts(
        record: _recordOf(state: _waiting),
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
      expect(
        _decide(facts, SyncMoment.launch),
        const SyncDecision(
          syncCase: SyncCase.changedOnServer,
          action: SyncAction.download,
          state: _synced,
          status: SyncStatus.newerOnServer,
        ),
      );
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        final decision = _decide(facts, moment);
        expect(decision.action, SyncAction.none);
        expect(decision.state, _waiting);
        expect(decision.bell, isFalse);
      }
    });

    test('a save waiting for a launch with the same content on both sides '
        'is in sync', () {
      final facts = _facts(
        here: const LocalPresent('ccc'),
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          state: _waiting,
        ),
        server: _row(2, 'ccc'),
      );
      expect(
        _decide(facts, SyncMoment.sweep),
        const SyncDecision(
          syncCase: SyncCase.inSync,
          action: SyncAction.adopt,
          state: _synced,
          status: SyncStatus.inSync,
        ),
      );
    });
  });

  group('save states from another core', () {
    final fromMesen = _row(2, 'ccc', core: const RowCoreKnown('mesen'));

    test('another core\'s state is never downloaded', () {
      for (final moment in [SyncMoment.launch, SyncMoment.folderPass]) {
        expect(
          _decide(_state(server: fromMesen), moment),
          const SyncDecision(
            syncCase: SyncCase.changedOnServer,
            action: SyncAction.recordSeen,
            state: _synced,
            status: SyncStatus.otherCore,
          ),
          reason: _momentName(moment),
        );
      }
    });

    test("another core's state never raises the dialog", () {
      for (final facts in [
        _state(hash: 'bbb', server: fromMesen),
        _state(hash: 'bbb', record: null, server: fromMesen),
        _facts(
          kind: SyncFileKind.state,
          here: const LocalPresent('bbb', core: 'fceumm'),
          record: null,
          server: fromMesen,
          inSyncElsewhere: true,
        ),
      ]) {
        for (final choice in PlayerChoice.values) {
          final decision = _decide(facts, SyncMoment.launch, choice: choice);
          expect(decision.action, SyncAction.recordSeen);
          expect(decision.bell, isFalse);
        }
      }
    });

    test("a state changed here goes up over another core's, on return", () {
      expect(
        _decide(
          _state(hash: 'bbb', server: fromMesen),
          SyncMoment.returnOrClose,
        ),
        const SyncDecision(
          syncCase: SyncCase.changedOnBoth,
          action: SyncAction.upload,
          state: _synced,
          status: SyncStatus.otherCore,
        ),
      );
    });

    test('a state whose server core is not read yet is fetched at a launch, '
        'not downloaded', () {
      final facts = _state(server: _row(2, 'ccc'));
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
      expect(_decide(facts, SyncMoment.folderPass).action, SyncAction.fetch);
      expect(_decide(facts, SyncMoment.returnOrClose).action, SyncAction.none);
    });

    test('a seen version is not looked at again while this core is the '
        'same', () {
      final facts = _state(
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          seen: SeenVersion(hash: 'ccc', localCore: 'fceumm'),
        ),
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.inSync);
      // Nothing is fetched or downloaded, and the record keeps its base.
      for (final moment in [SyncMoment.launch, SyncMoment.sweep]) {
        expect(_decide(facts, moment).action, SyncAction.none);
      }
    });

    test('a state changed here over a seen version goes up as case 2', () {
      final facts = _state(
        hash: 'bbb',
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          seen: SeenVersion(hash: 'ccc', localCore: 'fceumm'),
        ),
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.changedHere);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.upload);
    });

    test("once this device's core changes, the server's version is looked "
        'at afresh', () {
      const record = SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        baseRevision: 1,
        serverId: 's1',
        seen: SeenVersion(hash: 'ccc', localCore: 'fceumm'),
      );
      final facts = _state(
        localCore: 'mesen',
        record: record,
        server: _row(2, 'ccc', core: const RowCoreKnown('mesen')),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.download);
    });

    test('a newer version than the one seen is looked at afresh', () {
      final facts = _state(
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          seen: SeenVersion(hash: 'ccc', localCore: 'fceumm'),
        ),
        server: _row(3, 'eee'),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
    });

    test("a state whose core can't be read follows the table", () {
      final unreadableHere = _state(
        localCore: null,
        server: _row(2, 'ccc', core: const RowCoreKnown('mesen')),
      );
      expect(
        _decide(unreadableHere, SyncMoment.launch).action,
        SyncAction.download,
      );
      final unreadableThere = _state(
        server: _row(2, 'ccc', core: const RowCoreUnreadable()),
      );
      expect(
        _decide(unreadableThere, SyncMoment.launch).action,
        SyncAction.download,
      );
    });

    test("the same core's state follows the table", () {
      final facts = _state(
        server: _row(2, 'ccc', core: const RowCoreKnown('fceumm')),
      );
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.download);
    });

    test('a save is never held back by a core', () {
      final facts = _facts(
        server: _row(2, 'ccc', core: const RowCoreKnown('mesen')),
      );
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.download);
    });
  });

  group('the seven record states', () {
    test('have fixed stored names', () {
      expect(
        {for (final s in SyncRecordState.values) s: s.stored},
        {
          SyncRecordState.synced: 'synced',
          SyncRecordState.uploadWaiting: 'upload_waiting',
          SyncRecordState.conflictWaiting: 'conflict_waiting',
          SyncRecordState.deletedOnServer: 'deleted_on_server',
          SyncRecordState.downloadAgain: 'download_again',
          SyncRecordState.goneHere: 'gone_here',
          SyncRecordState.goneHereTold: 'gone_here_told',
        },
      );
    });

    test('are read back from their stored names, and nothing else', () {
      for (final state in SyncRecordState.values) {
        expect(SyncRecordState.fromStored(state.stored), state);
      }
      expect(SyncRecordState.fromStored(null), isNull);
      expect(SyncRecordState.fromStored('Synced'), isNull);
      expect(SyncRecordState.fromStored('downloadAgain'), isNull);
    });

    test('a failed upload waiting for the sweep goes up there', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          state: SyncRecordState.uploadWaiting,
        ),
      );
      expect(
        _decide(facts, SyncMoment.sweep),
        const SyncDecision(
          syncCase: SyncCase.changedHere,
          action: SyncAction.upload,
          state: _synced,
          status: SyncStatus.uploadDue,
        ),
      );
    });
  });

  group('case 11', () {
    test("case 11 drops this provider's record only, whatever other records "
        'say', () {
      final facts = _facts(
        here: const LocalAbsent(),
        server: const ServerAbsent(),
        inSyncElsewhere: true,
      );
      final decision = _decide(facts, SyncMoment.sweep);
      expect(decision.action, SyncAction.dropRecord);
      expect(decision.state, isNull);
    });
  });

  group("the sweep's bell", () {
    test('rings when a save starts waiting for a launch', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        server: _row(2, 'ccc'),
      );
      expect(_decide(facts, SyncMoment.sweep).bell, isTrue);
    });

    test('does not ring again for a save already waiting', () {
      const waiting = SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        baseRevision: 1,
        serverId: 's1',
        state: _waiting,
      );
      final changedOnBoth = _facts(
        here: const LocalPresent('bbb'),
        record: waiting,
        server: _row(2, 'ccc'),
      );
      final decision = _decide(changedOnBoth, SyncMoment.sweep);
      expect(decision.action, SyncAction.waitForLaunch);
      expect(decision.bell, isFalse);

      // A first meeting waits in a record that holds nothing from a sync.
      for (final inSyncElsewhere in [false, true]) {
        final firstMeeting = _facts(
          here: const LocalPresent('bbb'),
          record: const SyncRecordFacts(
            scoped: true,
            everSynced: false,
            state: _waiting,
          ),
          server: _row(2, 'ccc'),
          inSyncElsewhere: inSyncElsewhere,
        );
        expect(
          classifySave(firstMeeting),
          inSyncElsewhere
              ? SyncCase.firstMeetingAfterSwitch
              : SyncCase.firstMeetingDiffers,
        );
        final again = _decide(firstMeeting, SyncMoment.sweep);
        expect(again.action, SyncAction.waitForLaunch);
        expect(again.bell, isFalse);
      }
    });
  });

  group('a first meeting whose hashes cannot be compared', () {
    final facts = _facts(
      here: const LocalPresent('bbb'),
      record: null,
      server: const ServerRow(id: 's1', hash: 'zip', serverTime: 2000),
    );

    test('is fetched and compared at a launch', () {
      expect(classifySave(facts), SyncCase.uncompared);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
      expect(_decide(facts, SyncMoment.folderPass).action, SyncAction.fetch);
    });

    test('waits for a launch on return and in the sweep: nothing moves', () {
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        expect(
          _decide(facts, moment),
          const SyncDecision(
            syncCase: SyncCase.uncompared,
            action: SyncAction.none,
            state: null,
            status: SyncStatus.unknown,
          ),
        );
      }
    });

    test('once fetched, the MD5 of the bytes settles case 7 or 8', () {
      final fetched = _facts(
        here: const LocalPresent('bbb'),
        record: null,
        server: const ServerRow(id: 's1', hash: 'bbb', hashComparable: true),
      );
      expect(classifySave(fetched), SyncCase.firstMeetingSame);
    });
  });

  group('case 8a', () {
    final facts = _facts(
      here: const LocalPresent('bbb'),
      record: null,
      server: _row(2, 'ccc'),
    );

    test("case 8a at launch: the server's copy wins, this device's is kept "
        'for good, and the bell rings', () {
      for (final choice in [PlayerChoice.none, PlayerChoice.server]) {
        expect(
          _decide(facts, SyncMoment.launch, choice: choice),
          const SyncDecision(
            syncCase: SyncCase.firstMeetingDiffers,
            action: SyncAction.download,
            state: _synced,
            status: SyncStatus.conflict,
            kept: KeptCopy.localNeverTidied,
            bell: true,
          ),
        );
      }
    });

    test('case 8a on return and in the sweep never uploads: it waits', () {
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        expect(
          _decide(facts, moment, launchSynced: true).action,
          SyncAction.waitForLaunch,
        );
      }
    });
  });

  group("the player's choice", () {
    final cases = {
      '4': _facts(here: const LocalPresent('bbb'), server: _row(2, 'ccc')),
      '8b': _facts(
        here: const LocalPresent('bbb'),
        record: null,
        server: _row(2, 'ccc'),
        inSyncElsewhere: true,
      ),
    };
    for (final entry in cases.entries) {
      test("case ${entry.key} at launch with no choice yet: asks", () {
        final decision = _decide(entry.value, SyncMoment.launch);
        expect(decision.action, SyncAction.ask);
        expect(decision.state, entry.value.record?.state);
        expect(decision.bell, isFalse);
      });

      test("case ${entry.key} at launch, this device's chosen: uploads and "
          "keeps the server's copy", () {
        final decision = _decide(
          entry.value,
          SyncMoment.launch,
          choice: PlayerChoice.thisDevice,
        );
        expect(decision.action, SyncAction.upload);
        expect(decision.kept, KeptCopy.server);
        expect(decision.state, _synced);
        expect(decision.bell, isTrue);
      });

      test("case ${entry.key} at launch, the server's chosen: downloads and "
          "keeps this device's copy", () {
        final decision = _decide(
          entry.value,
          SyncMoment.launch,
          choice: PlayerChoice.server,
        );
        expect(decision.action, SyncAction.download);
        expect(decision.kept, KeptCopy.local);
        expect(decision.state, _synced);
        expect(decision.bell, isTrue);
      });
    }
  });

  group('status only', () {
    test('never writes or rings', () {
      for (final row in _table) {
        final decision = _decide(row.facts, SyncMoment.statusOnly);
        expect(decision.action, SyncAction.none);
        expect(decision.state, row.facts.record?.state);
        expect(decision.bell, isFalse);
      }
    });
  });

  group('case 12 at every moment', () {
    const moved = [
      SyncMoment.launch,
      SyncMoment.returnOrClose,
      SyncMoment.sweep,
      SyncMoment.folderPass,
    ];

    test('case 12 at a launch resets the record and downloads in that same '
        'launch, with the bell', () {
      expect(
        _decide(_ignoredDownload(), SyncMoment.launch),
        const SyncDecision(
          syncCase: SyncCase.launchDownloadIgnored,
          action: SyncAction.resetThenDownload,
          state: _synced,
          status: SyncStatus.downloadAgain,
          bell: true,
        ),
      );
    });

    test('case 12 in the sweep resets the record, with the bell', () {
      expect(
        _decide(_ignoredDownload(), SyncMoment.sweep),
        const SyncDecision(
          syncCase: SyncCase.launchDownloadIgnored,
          action: SyncAction.resetRecord,
          state: SyncRecordState.downloadAgain,
          status: SyncStatus.downloadAgain,
          bell: true,
        ),
      );
    });

    test('case 12 with changes not yet synced waits for a launch at every '
        'moment but a launch, with the bell', () {
      final facts = _ignoredDownload(unsyncedHere: true);
      for (final moment in [
        SyncMoment.returnOrClose,
        SyncMoment.sweep,
        SyncMoment.folderPass,
      ]) {
        expect(
          _decide(facts, moment),
          const SyncDecision(
            syncCase: SyncCase.launchDownloadIgnored,
            action: SyncAction.waitForLaunch,
            state: _waiting,
            status: SyncStatus.conflict,
            bell: true,
          ),
          reason: _momentName(moment),
        );
      }
    });

    test('case 12 with changes not yet synced at a launch asks the player, '
        'and the save waits until answered', () {
      final facts = _ignoredDownload(unsyncedHere: true);
      expect(
        _decide(facts, SyncMoment.launch),
        const SyncDecision(
          syncCase: SyncCase.launchDownloadIgnored,
          action: SyncAction.ask,
          state: _waiting,
          status: SyncStatus.conflict,
        ),
      );
      final server = _decide(
        facts,
        SyncMoment.launch,
        choice: PlayerChoice.server,
      );
      expect(server.action, SyncAction.download);
      expect(server.kept, KeptCopy.local);
      final mine = _decide(
        facts,
        SyncMoment.launch,
        choice: PlayerChoice.thisDevice,
      );
      expect(mine.action, SyncAction.upload);
      expect(mine.kept, KeptCopy.server);
    });

    test("case 12 after the player chose the server's copy, or case 8a let "
        'it win, resets even with changes not yet synced', () {
      final facts = _ignoredDownload(
        unsyncedHere: true,
        chosenServerCopy: true,
      );
      for (final moment in moved) {
        final decision = _decide(facts, moment);
        expect(
          decision.action,
          moment == SyncMoment.launch || moment == SyncMoment.folderPass
              ? SyncAction.resetThenDownload
              : SyncAction.resetRecord,
          reason: _momentName(moment),
        );
        expect(decision.state, isNot(_waiting));
        expect(decision.status, SyncStatus.downloadAgain);
        expect(decision.bell, isTrue);
      }
    });

    test('case 12 with a choice made and nothing unsynced resets as usual', () {
      final facts = _ignoredDownload(chosenServerCopy: true);
      expect(
        _decide(facts, SyncMoment.returnOrClose).action,
        SyncAction.resetRecord,
      );
    });

    test('case 12 at status only writes nothing', () {
      for (final facts in [
        _ignoredDownload(),
        _ignoredDownload(unsyncedHere: true),
      ]) {
        final decision = _decide(facts, SyncMoment.statusOnly);
        expect(decision.action, SyncAction.none);
        expect(decision.bell, isFalse);
      }
    });
  });

  group('case 9 needs an account', () {
    const unscoped = SyncRecordFacts(scoped: false, baseHash: 'aaa');

    test('an unscoped record with no server id, missing from a complete '
        'listing, is case 5 and goes up', () {
      final facts = _facts(record: unscoped, server: const ServerAbsent());
      expect(classifySave(facts), SyncCase.newHere);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.none);
      for (final moment in [
        SyncMoment.returnOrClose,
        SyncMoment.sweep,
        SyncMoment.folderPass,
      ]) {
        expect(
          _decide(facts, moment),
          const SyncDecision(
            syncCase: SyncCase.newHere,
            action: SyncAction.uploadAsNew,
            state: _synced,
            status: SyncStatus.uploadDue,
          ),
        );
      }
    });

    test('a record with an account is case 9, with or without a server id', () {
      for (final record in [
        const SyncRecordFacts(scoped: true, baseHash: 'aaa'),
        const SyncRecordFacts(scoped: true, baseHash: 'aaa', serverId: 's1'),
      ]) {
        expect(
          classifySave(_facts(record: record, server: const ServerAbsent())),
          SyncCase.deletedOnServer,
        );
      }
    });

    test('an unscoped record that knows the server id is case 9', () {
      final facts = _facts(
        record: const SyncRecordFacts(
          scoped: false,
          baseHash: 'aaa',
          serverId: 's1',
        ),
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.deletedOnServer);
    });

    test(
      'an unscoped record with an incomplete listing still does nothing',
      () {
        final facts = _facts(record: unscoped, server: const ServerUnknown());
        expect(classifySave(facts), SyncCase.undetermined);
      },
    );
  });

  group("another core's state with no state here", () {
    final fromMesen = _row(2, 'ccc', core: const RowCoreKnown('mesen'));

    test('follows the table as case 6, and downloads at a launch', () {
      final facts = _facts(
        kind: SyncFileKind.state,
        here: const LocalAbsent(),
        record: null,
        server: fromMesen,
      );
      expect(classifySave(facts), SyncCase.newOnServer);
      expect(
        _decide(facts, SyncMoment.launch),
        const SyncDecision(
          syncCase: SyncCase.newOnServer,
          action: SyncAction.download,
          state: _synced,
          status: SyncStatus.newerOnServer,
        ),
      );
    });

    test('follows the table as case 10, and downloads at a launch', () {
      final facts = _facts(
        kind: SyncFileKind.state,
        here: const LocalAbsent(),
        server: fromMesen,
      );
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.download);
    });
  });

  group('case 4 against another core', () {
    test("case 4 against another core's state uploads this device's with no "
        'copy kept: the one exception to keeping the losing copy', () {
      final facts = _state(
        hash: 'bbb',
        server: _row(2, 'ccc', core: const RowCoreKnown('mesen')),
      );
      for (final moment in [
        SyncMoment.returnOrClose,
        SyncMoment.sweep,
        SyncMoment.folderPass,
      ]) {
        expect(
          _decide(facts, moment, launchSynced: true),
          const SyncDecision(
            syncCase: SyncCase.changedOnBoth,
            action: SyncAction.upload,
            state: _synced,
            status: SyncStatus.otherCore,
          ),
          reason: _momentName(moment),
        );
      }
    });
  });

  group('a row that cannot tell whether it moved on', () {
    const record = SyncRecordFacts(
      scoped: true,
      baseHash: 'aaa',
      serverId: 's1',
    );
    final rows = {
      'no revision, hash or time': const ServerRow(id: 's1'),
      'a hash that cannot be compared and no time': const ServerRow(
        id: 's1',
        hash: 'aaa',
      ),
    };

    for (final entry in rows.entries) {
      test('with ${entry.key}: fetched at a launch or folder pass, never '
          "downloaded over this device's file", () {
        for (final here in ['aaa', 'bbb']) {
          final facts = _facts(
            here: LocalPresent(here),
            record: record,
            server: entry.value,
          );
          expect(classifySave(facts), SyncCase.uncompared);
          expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
          expect(
            _decide(facts, SyncMoment.folderPass).action,
            SyncAction.fetch,
          );
        }
      });

      test('with ${entry.key}: nothing on return or in the sweep, and the '
          'status is unknown', () {
        for (final here in ['aaa', 'bbb']) {
          final facts = _facts(
            here: LocalPresent(here),
            record: record,
            server: entry.value,
          );
          for (final moment in [
            SyncMoment.returnOrClose,
            SyncMoment.sweep,
            SyncMoment.statusOnly,
          ]) {
            final decision = _decide(facts, moment);
            expect(decision.action, SyncAction.none);
            expect(decision.status, SyncStatus.unknown);
            expect(decision.bell, isFalse);
          }
        }
      });
    }

    test('once fetched, the MD5 of the bytes decides', () {
      final fetched = _facts(
        record: record,
        server: const ServerRow(id: 's1', hash: 'ccc', hashComparable: true),
      );
      expect(classifySave(fetched), SyncCase.changedOnServer);
    });
  });

  group('a record that synced but lost its base hash', () {
    const lostBase = SyncRecordFacts(scoped: true);

    test('with the same content on both sides is case 7', () {
      final facts = _facts(
        here: const LocalPresent('ccc'),
        record: lostBase,
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.firstMeetingSame);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.adopt);
    });

    test('with other content is case 4, never 8a', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: lostBase,
        server: _row(1, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.changedOnBoth);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.ask);
    });

    test('with a hash that cannot be compared is fetched at a launch', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: lostBase,
        server: const ServerRow(id: 's1', hash: 'zip', revision: 1),
      );
      expect(classifySave(facts), SyncCase.uncompared);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
    });

    test('a record that never synced is still a first meeting: case 8a', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: const SyncRecordFacts(
          scoped: true,
          everSynced: false,
          state: _waiting,
        ),
        server: _row(1, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.firstMeetingDiffers);
    });
  });

  group('the bell on starting to wait', () {
    final waits = <String, SaveFacts Function(SyncRecordState? state)>{
      '4': (state) => _facts(
        here: const LocalPresent('bbb'),
        record: SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          state: state ?? _synced,
        ),
        server: _row(2, 'ccc'),
      ),
      '8a': (state) => _facts(
        here: const LocalPresent('bbb'),
        record: state == null
            ? null
            : SyncRecordFacts(scoped: true, everSynced: false, state: state),
        server: _row(2, 'ccc'),
      ),
      '8b': (state) => _facts(
        here: const LocalPresent('bbb'),
        record: state == null
            ? null
            : SyncRecordFacts(scoped: true, everSynced: false, state: state),
        server: _row(2, 'ccc'),
        inSyncElsewhere: true,
      ),
    };

    for (final entry in waits.entries) {
      test('case ${entry.key} at return or close rings when the save starts '
          'waiting', () {
        final decision = _decide(entry.value(null), SyncMoment.returnOrClose);
        expect(decision.action, SyncAction.waitForLaunch);
        expect(decision.bell, isTrue);
      });

      test('case ${entry.key} already waiting never rings again', () {
        for (final moment in [
          SyncMoment.returnOrClose,
          SyncMoment.sweep,
          SyncMoment.folderPass,
        ]) {
          final decision = _decide(entry.value(_waiting), moment);
          if (decision.action != SyncAction.waitForLaunch) continue;
          expect(decision.bell, isFalse, reason: _momentName(moment));
        }
      });
    }

    test('a launch asks rather than rings', () {
      expect(_decide(waits['4']!(null), SyncMoment.launch).bell, isFalse);
      expect(_decide(waits['8b']!(null), SyncMoment.launch).bell, isFalse);
    });
  });

  group('a save deleted on the server, listed again', () {
    const deleted = SyncRecordFacts(
      scoped: true,
      baseHash: 'aaa',
      baseRevision: 1,
      serverTime: 1000,
      serverId: 's1',
      state: SyncRecordState.deletedOnServer,
    );

    test('clears the state and follows cases 1 to 4', () {
      final cases = {
        SyncCase.inSync: _facts(record: deleted, server: _row(1, 'aaa')),
        SyncCase.changedHere: _facts(
          here: const LocalPresent('bbb'),
          record: deleted,
          server: _row(1, 'aaa'),
        ),
        SyncCase.changedOnServer: _facts(
          record: deleted,
          server: _row(2, 'ccc'),
        ),
        SyncCase.changedOnBoth: _facts(
          here: const LocalPresent('bbb'),
          record: deleted,
          server: _row(2, 'ccc'),
        ),
      };
      for (final entry in cases.entries) {
        expect(classifySave(entry.value), entry.key);
        for (final moment in [SyncMoment.launch, SyncMoment.returnOrClose]) {
          expect(
            _decide(entry.value, moment).state,
            isNot(SyncRecordState.deletedOnServer),
            reason: '${entry.key.number} at ${_momentName(moment)}',
          );
        }
      }
      expect(
        _decide(
          cases[SyncCase.changedOnServer]!,
          SyncMoment.returnOrClose,
        ).state,
        _synced,
      );
    });

    test('is case 10 when gone here, and downloads at a launch', () {
      final facts = _facts(
        here: const LocalAbsent(),
        record: deleted,
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.deletedHere);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.download);
      expect(_decide(facts, SyncMoment.sweep).state, _goneHere);
    });

    test('is case 11 when gone here and missing from a complete listing', () {
      final facts = _facts(
        here: const LocalAbsent(),
        record: deleted,
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.goneOnBoth);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.dropRecord);
    });
  });

  group('a seen version without a hash', () {
    const record = SyncRecordFacts(
      scoped: true,
      baseHash: 'aaa',
      serverTime: 1000,
      serverId: 's1',
      seen: SeenVersion(serverTime: 5000, localCore: 'fceumm'),
    );

    test('matches a row with no hash by the server time', () {
      final facts = _state(
        record: record,
        server: const ServerRow(id: 's1', serverTime: 5000),
      );
      expect(classifySave(facts), SyncCase.inSync);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.none);
    });

    test('a row at another time is looked at afresh', () {
      final facts = _state(
        record: record,
        server: const ServerRow(id: 's1', serverTime: 6000),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
    });

    test('a row with a hash is never matched by time', () {
      final facts = _state(
        record: record,
        server: const ServerRow(id: 's1', hash: 'ccc', serverTime: 5000),
      );
      // Not seen, so the server's time says it moved on.
      expect(classifySave(facts), SyncCase.changedOnServer);
    });

    test("a version seen by time is looked at afresh once this device's "
        'core changes', () {
      final facts = _state(
        localCore: 'mesen',
        record: record,
        server: const ServerRow(id: 's1', serverTime: 5000),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
    });
  });

  group('a seen version with its server row', () {
    SaveFacts met(SeenVersion seen, ServerRow row) => _state(
      record: SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        serverTime: 1000,
        serverId: 's1',
        seen: seen,
      ),
      server: row,
    );

    const byTime = SeenVersion(
      serverId: 's1',
      serverTime: 5000,
      localCore: 'fceumm',
    );

    test('a row with no hash matches by the same id and time', () {
      final facts = met(byTime, const ServerRow(id: 's1', serverTime: 5000));
      expect(classifySave(facts), SyncCase.inSync);
    });

    test('a row with no hash at another time is looked at afresh', () {
      final facts = met(byTime, const ServerRow(id: 's1', serverTime: 6000));
      expect(classifySave(facts), SyncCase.changedOnServer);
    });

    test('another row with no hash at the same time is not the one '
        'seen', () {
      final facts = met(byTime, const ServerRow(id: 's2', serverTime: 5000));
      // The record's own row is another one, so its time can't tell either.
      expect(classifySave(facts), SyncCase.uncompared);
    });

    test('a row with no hash never matches where a time is missing', () {
      const noTime = SeenVersion(serverId: 's1', localCore: 'fceumm');
      expect(
        classifySave(met(noTime, const ServerRow(id: 's1', serverTime: 5000))),
        SyncCase.changedOnServer,
      );
      // Neither side knows one: two unknown times are not the same time.
      expect(
        classifySave(met(noTime, const ServerRow(id: 's1'))),
        SyncCase.uncompared,
      );
    });

    test('a row with no hash of another size is another version, even at the '
        'same time', () {
      const sized = SeenVersion(
        serverId: 's1',
        serverTime: 5000,
        serverSize: 100,
        localCore: 'fceumm',
      );
      SyncCase at(SeenVersion seen, int? size) => classifySave(
        met(seen, ServerRow(id: 's1', serverTime: 5000, size: size)),
      );
      expect(at(sized, 100), SyncCase.inSync);
      expect(at(sized, 101), SyncCase.changedOnServer);
      // 0 is a size.
      expect(at(sized, 0), SyncCase.changedOnServer);
      // Unknown on either side: the time decides.
      expect(at(sized, null), SyncCase.inSync);
      expect(at(byTime, 100), SyncCase.inSync);
    });

    test('a row with a hash matches by it, whatever its size', () {
      const byHash = SeenVersion(
        serverId: 's1',
        hash: 'ccc',
        serverSize: 100,
        localCore: 'fceumm',
      );
      final facts = met(
        byHash,
        const ServerRow(id: 's1', hash: 'ccc', hashComparable: true, size: 101),
      );
      expect(classifySave(facts), SyncCase.inSync);
    });

    test('another row with the hash seen is not the one seen', () {
      const byHash = SeenVersion(
        serverId: 's1',
        hash: 'ccc',
        localCore: 'fceumm',
      );
      SyncCase met2(String id) => classifySave(
        met(byHash, ServerRow(id: id, hash: 'ccc', hashComparable: true)),
      );
      expect(met2('s1'), SyncCase.inSync);
      expect(met2('s2'), SyncCase.changedOnServer);
    });

    test('a version seen with no row recorded matches any row by its '
        'hash', () {
      final facts = met(
        const SeenVersion(hash: 'ccc', localCore: 'fceumm'),
        const ServerRow(id: 's2', hash: 'ccc', hashComparable: true),
      );
      expect(classifySave(facts), SyncCase.inSync);
    });
  });

  group('moved on by time', () {
    const record = SyncRecordFacts(
      scoped: true,
      baseHash: 'aaa',
      serverTime: 1000,
      baseSize: 100,
      serverId: 's1',
    );

    test("a size that differs from the base's counts as moved on", () {
      final facts = _facts(
        record: record,
        server: const ServerRow(id: 's1', serverTime: 1000, size: 120),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
    });

    test('the same time and size are unchanged', () {
      final facts = _facts(
        record: record,
        server: const ServerRow(id: 's1', serverTime: 1000, size: 100),
      );
      expect(classifySave(facts), SyncCase.inSync);
    });

    test('a size unknown on one side leaves the time to decide', () {
      final facts = _facts(
        record: record,
        server: const ServerRow(id: 's1', serverTime: 1000),
      );
      expect(classifySave(facts), SyncCase.inSync);
    });

    test('an earlier server time has moved on too: times are compared for '
        'equality, never as later', () {
      final facts = _facts(
        record: record,
        server: const ServerRow(id: 's1', serverTime: 999, size: 100),
      );
      expect(classifySave(facts), SyncCase.changedOnServer);
    });
  });

  group('hashes compare whatever their letter case', () {
    test("the base, the server's hash and this device's hash", () {
      final facts = _facts(
        here: const LocalPresent('AAA'),
        server: const ServerRow(
          id: 's1',
          hash: 'AaA',
          hashComparable: true,
          revision: 1,
          serverTime: 1000,
        ),
      );
      expect(classifySave(facts), SyncCase.inSync);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.none);
    });

    test('a first meeting with the same bytes in other case is case 7', () {
      final facts = _facts(
        here: const LocalPresent('ABC'),
        record: null,
        server: const ServerRow(id: 's1', hash: 'abc', hashComparable: true),
      );
      expect(classifySave(facts), SyncCase.firstMeetingSame);
    });

    test('a seen version and a launch download', () {
      final seen = _state(
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          seen: SeenVersion(hash: 'CCC', localCore: 'fceumm'),
        ),
        server: _row(2, 'ccc'),
      );
      expect(classifySave(seen), SyncCase.inSync);
      final ignored = _facts(
        here: const LocalPresent('AAA'),
        launchDownload: const LaunchDownloadFacts(
          beforeHash: 'aaa',
          downloadedHash: 'ddd',
        ),
      );
      expect(classifySave(ignored), SyncCase.launchDownloadIgnored);
    });
  });

  group("the player's choice covers every file whose sides differ", () {
    final cases = <String, SaveFacts>{
      '2': _facts(here: const LocalPresent('bbb')),
      '3': _facts(server: _row(2, 'ccc')),
      '5': _facts(
        here: const LocalPresent('bbb'),
        record: null,
        server: const ServerAbsent(),
      ),
      '6': _facts(
        here: const LocalAbsent(),
        record: null,
        server: _row(2, 'ccc'),
      ),
      '10': _facts(here: const LocalAbsent(), server: _row(2, 'ccc')),
      '8a': _facts(
        here: const LocalPresent('bbb'),
        record: null,
        server: _row(2, 'ccc'),
      ),
      '10b': _facts(here: const LocalPresent('bbb'), record: _goneHereRecord),
    };
    const thisDevice = {
      '2': _Cell(SyncAction.upload, _synced, kept: KeptCopy.server, bell: true),
      '3': _Cell(SyncAction.upload, _synced, kept: KeptCopy.server, bell: true),
      '5': _Cell(SyncAction.uploadAsNew, _synced),
      '6': _Cell(_none, null),
      '10': _Cell(_none, _goneHere),
      '8a': _Cell(
        SyncAction.upload,
        _synced,
        kept: KeptCopy.server,
        bell: true,
      ),
      '10b': _Cell(
        SyncAction.upload,
        _synced,
        kept: KeptCopy.server,
        bell: true,
      ),
    };
    const server = {
      '2': _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.local,
        bell: true,
      ),
      '3': _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.local,
        bell: true,
      ),
      '5': _Cell(_none, null),
      '6': _Cell(SyncAction.download, _synced),
      '10': _Cell(SyncAction.download, _synced),
      '8a': _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.localNeverTidied,
        bell: true,
      ),
      '10b': _Cell(
        SyncAction.download,
        _synced,
        kept: KeptCopy.localNeverTidied,
        bell: true,
      ),
    };

    for (final entry in cases.entries) {
      for (final (choice, cells) in [
        (PlayerChoice.thisDevice, thisDevice),
        (PlayerChoice.server, server),
      ]) {
        final cell = cells[entry.key]!;
        test('case ${entry.key} at launch, ${choice.name} chosen: $cell', () {
          final decision = _decide(
            entry.value,
            SyncMoment.launch,
            choice: choice,
          );
          expect(decision.action, cell.action);
          expect(decision.state, cell.state);
          expect(decision.kept, cell.kept);
          expect(decision.bell, cell.bell);
        });
      }
    }

    test('a choice never downloads when this device\'s copy is chosen', () {
      for (final facts in cases.values) {
        expect(
          _decide(
            facts,
            SyncMoment.launch,
            choice: PlayerChoice.thisDevice,
          ).action,
          isNot(SyncAction.download),
        );
      }
    });

    test('a choice matters only at a launch', () {
      for (final facts in cases.values) {
        for (final moment in [
          SyncMoment.returnOrClose,
          SyncMoment.sweep,
          SyncMoment.folderPass,
        ]) {
          for (final choice in PlayerChoice.values) {
            expect(
              _decide(facts, moment, choice: choice),
              _decide(facts, moment),
            );
          }
        }
      }
    });

    test('a choice leaves cases 1, 7 and 11 and an undecided save alone', () {
      final alone = [
        _facts(),
        _facts(
          here: const LocalPresent('ccc'),
          record: null,
          server: _row(2, 'ccc'),
        ),
        _facts(here: const LocalAbsent(), server: const ServerAbsent()),
        _facts(record: null, server: const ServerUnknown()),
        _facts(here: const LocalUnknown()),
        _facts(
          here: const LocalPresent('bbb'),
          record: null,
          server: const ServerRow(id: 's1', hash: 'zip'),
        ),
      ];
      for (final facts in alone) {
        for (final choice in PlayerChoice.values) {
          expect(
            _decide(facts, SyncMoment.launch, choice: choice),
            _decide(facts, SyncMoment.launch),
          );
        }
      }
    });

    test('a case 12 correcting an ignored download is put right with no choice '
        "or the server's; under this device's it only resets", () {
      for (final choice in [PlayerChoice.none, PlayerChoice.server]) {
        expect(
          _decide(_ignoredDownload(), SyncMoment.launch, choice: choice).action,
          SyncAction.resetThenDownload,
          reason: choice.name,
        );
      }
      expect(
        _decide(
          _ignoredDownload(),
          SyncMoment.launch,
          choice: PlayerChoice.thisDevice,
        ).action,
        SyncAction.resetRecord,
      );
    });

    test("a choice never takes another core's state", () {
      final fromMesen = _row(2, 'ccc', core: const RowCoreKnown('mesen'));
      for (final choice in PlayerChoice.values) {
        // Case 3: recorded as seen, never uploaded over or downloaded.
        expect(
          _decide(
            _state(server: fromMesen),
            SyncMoment.launch,
            choice: choice,
          ).action,
          SyncAction.recordSeen,
        );
        // Case 2: this device's state stays, as the table says.
        final changedHere = _decide(
          _state(
            hash: 'bbb',
            server: _row(1, 'aaa', core: const RowCoreKnown('mesen')),
          ),
          SyncMoment.launch,
          choice: choice,
        );
        expect(changedHere.action, _none);
        expect(changedHere.kept, KeptCopy.none);
      }
    });

    test("the server's copy chosen for a state whose core isn't read yet "
        'fetches it first', () {
      final decision = _decide(
        _state(hash: 'bbb', server: _row(1, 'aaa')),
        SyncMoment.launch,
        choice: PlayerChoice.server,
      );
      expect(decision.action, SyncAction.fetch);
    });
  });

  group('a row learnt after a fetch', () {
    test('a RomM state with no hash, its recorded row gone, and the newest '
        "row holding the base's bytes: the row is learnt, and the change "
        'here goes up on return', () {
      const record = SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        serverTime: 1000,
        serverId: 's1',
      );
      // The listing: the recorded row is gone, the newest has no hash.
      final listed = _state(
        hash: 'bbb',
        record: record,
        server: const ServerRow(id: 's2', serverTime: 3000, size: 10),
      );
      expect(classifySave(listed), SyncCase.uncompared);
      expect(_decide(listed, SyncMoment.launch).action, SyncAction.fetch);
      expect(_decide(listed, SyncMoment.returnOrClose).action, _none);

      // Fetched: the bytes are the base's.
      final fetched = _state(
        hash: 'bbb',
        record: record,
        server: const ServerRow(
          id: 's2',
          hash: 'aaa',
          hashComparable: true,
          serverTime: 3000,
          size: 10,
        ),
      );
      expect(classifySave(fetched), SyncCase.changedHere);
      expect(
        _decide(fetched, SyncMoment.launch),
        const SyncDecision(
          syncCase: SyncCase.changedHere,
          action: SyncAction.adoptRow,
          state: _synced,
          status: SyncStatus.uploadDue,
        ),
      );

      // With the row learnt, the next listing tells by time: case 2.
      final learnt = _state(
        hash: 'bbb',
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          serverTime: 3000,
          baseSize: 10,
          serverId: 's2',
        ),
        server: const ServerRow(id: 's2', serverTime: 3000, size: 10),
      );
      expect(classifySave(learnt), SyncCase.changedHere);
      expect(
        _decide(learnt, SyncMoment.returnOrClose).action,
        SyncAction.upload,
      );
      expect(_decide(learnt, SyncMoment.sweep).action, SyncAction.upload);
      expect(_decide(learnt, SyncMoment.launch).action, _none);
    });

    test('case 2 at a launch with the row already held learns nothing', () {
      expect(
        _decide(
          _facts(here: const LocalPresent('bbb')),
          SyncMoment.launch,
        ).action,
        _none,
      );
    });

    test("a seen version is never learnt as this device's row", () {
      final facts = _state(
        hash: 'bbb',
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          seen: SeenVersion(hash: 'ccc', localCore: 'fceumm'),
        ),
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.changedHere);
      expect(_decide(facts, SyncMoment.launch).action, _none);
    });
  });

  group('a record that already holds the row', () {
    test('the same row and content at a new revision is adopted', () {
      final facts = _facts(
        server: const ServerRow(
          id: 's1',
          hash: 'aaa',
          hashComparable: true,
          revision: 2,
          serverTime: 1000,
        ),
      );
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.adopt);
    });

    test('the same row and content at a new server time is adopted', () {
      final facts = _facts(
        server: const ServerRow(
          id: 's1',
          hash: 'aaa',
          hashComparable: true,
          revision: 1,
          serverTime: 2000,
        ),
      );
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.adopt);
    });
  });

  group('a carried-over record with no server id', () {
    test('decides by the hash before the revision: the same revision with '
        'other bytes and a change here is case 4', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: const SyncRecordFacts(
          scoped: false,
          baseHash: 'aaa',
          baseRevision: 1,
        ),
        server: _row(1, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.changedOnBoth);
    });

    test('with no hash to compare, the revision still decides', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: const SyncRecordFacts(
          scoped: false,
          baseHash: 'aaa',
          baseRevision: 1,
        ),
        server: const ServerRow(id: 's1', hash: 'zip', revision: 1),
      );
      expect(classifySave(facts), SyncCase.changedHere);
    });
  });

  group('case 4 at a launch without a hash to compare', () {
    final facts = _facts(
      here: const LocalPresent('bbb'),
      server: const ServerRow(id: 's1', hash: 'zip', revision: 2),
    );

    test('fetches before asking', () {
      expect(classifySave(facts), SyncCase.changedOnBoth);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
    });

    test('once fetched with the same bytes, is in sync with no question', () {
      final fetched = _facts(
        here: const LocalPresent('bbb'),
        server: const ServerRow(
          id: 's1',
          hash: 'bbb',
          hashComparable: true,
          revision: 2,
        ),
      );
      expect(_decide(fetched, SyncMoment.launch).action, SyncAction.adopt);
    });

    test('once fetched with other bytes, asks', () {
      final fetched = _facts(
        here: const LocalPresent('bbb'),
        server: const ServerRow(
          id: 's1',
          hash: 'ccc',
          hashComparable: true,
          revision: 2,
        ),
      );
      expect(_decide(fetched, SyncMoment.launch).action, SyncAction.ask);
    });
  });

  group('recording a seen version', () {
    test('keeps a failed upload waiting', () {
      final facts = _state(
        hash: 'bbb',
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          state: SyncRecordState.uploadWaiting,
        ),
        server: _row(2, 'ccc', core: const RowCoreKnown('mesen')),
      );
      final decision = _decide(facts, SyncMoment.launch);
      expect(decision.action, SyncAction.recordSeen);
      expect(decision.state, SyncRecordState.uploadWaiting);
    });

    test('a seen version shows as another core\'s', () {
      final facts = _state(
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          baseRevision: 1,
          serverId: 's1',
          seen: SeenVersion(hash: 'ccc', localCore: 'fceumm'),
        ),
        server: _row(2, 'ccc'),
      );
      expect(
        _decide(facts, SyncMoment.statusOnly).status,
        SyncStatus.otherCore,
      );
    });
  });

  group('a changed file older than the last synced one', () {
    const hour = 3600 * 1000;
    const synced = 100 * hour;

    SaveFacts at(
      int? time, {
      String hash = 'bbb',
      int? recorded = synced,
      ServerSide? server,
    }) => _facts(
      here: LocalPresent(hash, fileTime: time),
      record: _recordOf(fileTime: recorded),
      server: server,
    );

    const older = synced - 5 * hour - 60000;

    test('counts as changed on both sides, the server unmoved: a launch asks, '
        'and elsewhere it waits, with one bell', () {
      final facts = at(older);
      expect(classifySave(facts), SyncCase.changedOnBoth);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.ask);
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        final decision = _decide(facts, moment);
        expect(decision.action, SyncAction.waitForLaunch);
        expect(decision.state, _waiting);
        expect(decision.bell, isTrue);
      }
    });

    test('waits on return even when the launch synced the save', () {
      for (final server in [_row(1, 'aaa'), _row(2, 'ccc')]) {
        final decision = _decide(
          at(older, server: server),
          SyncMoment.returnOrClose,
          launchSynced: true,
        );
        expect(decision.action, SyncAction.waitForLaunch);
      }
    });

    test('never picks a winner: the player\'s choice does', () {
      expect(
        _decide(
          at(older),
          SyncMoment.launch,
          choice: PlayerChoice.thisDevice,
        ).action,
        SyncAction.upload,
      );
      expect(
        _decide(
          at(older),
          SyncMoment.launch,
          choice: PlayerChoice.server,
        ).action,
        SyncAction.download,
      );
    });

    test('is nothing when unchanged, whatever its time', () {
      expect(classifySave(at(older, hash: 'aaa')), SyncCase.inSync);
      expect(
        classifySave(
          at(
            older,
            hash: 'aaa',
            server: const ServerRow(id: 's1', serverTime: 1000),
          ),
        ),
        SyncCase.inSync,
      );
      expect(
        classifySave(at(older, hash: 'aaa', server: _row(2, 'ccc'))),
        SyncCase.changedOnServer,
      );
    });

    for (final (what, time, recorded) in [
      ('newer', synced + 1, synced),
      ('of the same time', synced, synced),
      ('older by a step of a coarse file time', synced - 2000, synced),
      ('of no known time', null, synced),
      ('with no time recorded', older, null),
    ]) {
      test('$what is a change made here', () {
        expect(
          classifySave(at(time, recorded: recorded)),
          SyncCase.changedHere,
        );
      });
    }

    for (final (what, time) in [
      ('just more than a step', synced - 2001),
      ('exactly an hour', synced - hour),
      ('exactly a day', synced - 24 * hour),
    ]) {
      test('older by $what is one', () {
        expect(classifySave(at(time)), SyncCase.changedOnBoth);
      });
    }

    test('a state never goes up over another core\'s', () {
      SaveFacts state({
        SeenVersion? seen,
        RowCore core = const RowCoreNotRead(),
      }) => _facts(
        kind: SyncFileKind.state,
        here: const LocalPresent('bbb', core: 'fceumm', fileTime: older),
        record: _recordOf(fileTime: synced, seen: seen),
        server: _row(2, 'ccc', core: core),
      );
      for (final moment in _moments) {
        for (final launchSynced in [false, true]) {
          final seen = _decide(
            state(
              seen: const SeenVersion(
                serverId: 's1',
                hash: 'ccc',
                localCore: 'fceumm',
              ),
            ),
            moment,
            launchSynced: launchSynced,
          );
          expect(seen.action, SyncAction.none);
          expect(seen.bell, isFalse);
          expect(
            _decide(
              state(core: const RowCoreKnown('mesen')),
              moment,
              launchSynced: launchSynced,
            ).action,
            isNot(SyncAction.upload),
          );
        }
      }
    });
  });

  group('small cases', () {
    test('a waiting first meeting whose file and row are both gone drops its '
        'record: case 11', () {
      final facts = _facts(
        here: const LocalAbsent(),
        record: const SyncRecordFacts(
          scoped: true,
          everSynced: false,
          state: _waiting,
        ),
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.goneOnBoth);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.dropRecord);
    });

    test('case 4 in the folder pass waits, even after a synced launch', () {
      final decision = _decide(
        _facts(here: const LocalPresent('bbb'), server: _row(2, 'ccc')),
        SyncMoment.folderPass,
        launchSynced: true,
      );
      expect(decision.action, SyncAction.waitForLaunch);
    });

    test('case 12 with no row to download resets only', () {
      for (final server in [const ServerAbsent(), const ServerUnknown()]) {
        final facts = _facts(
          server: server,
          launchDownload: const LaunchDownloadFacts(
            beforeHash: 'aaa',
            downloadedHash: 'ddd',
          ),
        );
        for (final moment in [SyncMoment.launch, SyncMoment.folderPass]) {
          expect(
            _decide(facts, moment).action,
            SyncAction.resetRecord,
            reason: _momentName(moment),
          );
        }
      }
    });

    test('a save waiting for a launch, now gone from the server, is case 9 '
        'and goes up as new once changed', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'aaa',
          serverId: 's1',
          state: _waiting,
        ),
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.deletedOnServer);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.uploadAsNew);
    });
  });
  group('the choice and states from another core', () {
    const seenRecord = SyncRecordFacts(
      scoped: true,
      baseHash: 'aaa',
      baseRevision: 1,
      serverId: 's1',
      seen: SeenVersion(hash: 'ccc', localCore: 'fceumm'),
    );

    test('a state changed here over a seen version never follows a choice: '
        'no copy of it is kept and it is not fetched again', () {
      final facts = _state(
        hash: 'bbb',
        record: seenRecord,
        server: _row(2, 'ccc'),
      );
      for (final choice in PlayerChoice.values) {
        final decision = _decide(facts, SyncMoment.launch, choice: choice);
        expect(decision.action, _none, reason: choice.name);
        expect(decision.kept, KeptCopy.none, reason: choice.name);
        expect(decision.bell, isFalse, reason: choice.name);
      }
    });

    test("a state changed here, its row's core not read yet, is fetched "
        'first under either choice', () {
      final facts = _state(hash: 'bbb', server: _row(1, 'aaa'));
      for (final choice in [PlayerChoice.thisDevice, PlayerChoice.server]) {
        expect(
          _decide(facts, SyncMoment.launch, choice: choice).action,
          SyncAction.fetch,
          reason: choice.name,
        );
      }
    });
  });

  group('case 12 at a launch, with the dialog', () {
    test('a waiting case 12 with no row on the server never asks about it', () {
      final absent = _facts(
        server: const ServerAbsent(),
        launchDownload: const LaunchDownloadFacts(
          beforeHash: 'aaa',
          downloadedHash: 'ddd',
          unsyncedHere: true,
        ),
      );
      final none = _decide(absent, SyncMoment.launch);
      expect(none.action, _none);
      expect(none.state, _waiting);
      expect(none.bell, isFalse);
      final mine = _decide(
        absent,
        SyncMoment.launch,
        choice: PlayerChoice.thisDevice,
      );
      expect(mine.action, SyncAction.uploadAsNew);
      expect(mine.kept, KeptCopy.none);
      expect(
        _decide(absent, SyncMoment.launch, choice: PlayerChoice.server).action,
        _none,
      );

      final unknown = _facts(
        server: const ServerUnknown(),
        launchDownload: const LaunchDownloadFacts(
          beforeHash: 'aaa',
          downloadedHash: 'ddd',
          unsyncedHere: true,
        ),
      );
      for (final choice in PlayerChoice.values) {
        expect(
          _decide(unknown, SyncMoment.launch, choice: choice).action,
          _none,
          reason: choice.name,
        );
      }
    });

    test("a case 12 being put right downloads nothing when this device's "
        'copies are chosen: it is reset, and the next launch downloads', () {
      final facts = _ignoredDownload();
      final mine = _decide(
        facts,
        SyncMoment.launch,
        choice: PlayerChoice.thisDevice,
      );
      expect(mine.action, SyncAction.resetRecord);
      expect(mine.state, SyncRecordState.downloadAgain);
      expect(mine.bell, isTrue);
      expect(
        _decide(facts, SyncMoment.launch, choice: PlayerChoice.server).action,
        SyncAction.resetThenDownload,
      );
    });
  });

  group('the choice, further cases', () {
    test('case 4 at a launch without a hash to compare fetches first, even '
        'under a choice', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        server: const ServerRow(id: 's1', hash: 'zip', revision: 2),
      );
      for (final choice in PlayerChoice.values) {
        expect(
          _decide(facts, SyncMoment.launch, choice: choice).action,
          SyncAction.fetch,
          reason: choice.name,
        );
      }
    });

    test("a save deleted on the server and changed here goes up as new "
        "under this device's choice; unchanged, it stays", () {
      final changed = _facts(
        here: const LocalPresent('bbb'),
        server: const ServerAbsent(),
      );
      expect(classifySave(changed), SyncCase.deletedOnServer);
      final mine = _decide(
        changed,
        SyncMoment.launch,
        choice: PlayerChoice.thisDevice,
      );
      expect(mine.action, SyncAction.uploadAsNew);
      expect(mine.kept, KeptCopy.none);
      expect(
        _decide(changed, SyncMoment.launch, choice: PlayerChoice.server).action,
        _none,
      );
      final unchanged = _facts(server: const ServerAbsent());
      expect(
        _decide(
          unchanged,
          SyncMoment.launch,
          choice: PlayerChoice.thisDevice,
        ).action,
        _none,
      );
    });
  });

  group('a save gone here (NEO-366)', () {
    const writing = [
      SyncMoment.launch,
      SyncMoment.returnOrClose,
      SyncMoment.sweep,
      SyncMoment.folderPass,
    ];

    test('case 10 records gone here wherever nothing downloads, whatever '
        'state it waited in', () {
      for (final state in SyncRecordState.values) {
        final facts = _facts(
          here: const LocalAbsent(),
          record: SyncRecordFacts(
            scoped: true,
            baseHash: 'aaa',
            baseRevision: 1,
            serverTime: 1000,
            serverId: 's1',
            state: state,
          ),
        );
        expect(classifySave(facts), SyncCase.deletedHere, reason: state.name);
        for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
          final decision = _decide(facts, moment);
          expect(decision.action, _none, reason: state.name);
          expect(
            decision.state,
            state == _goneHereTold ? _goneHereTold : _goneHere,
            reason: state.name,
          );
          expect(decision.bell, isFalse, reason: state.name);
        }
        expect(_decide(facts, SyncMoment.launch).action, SyncAction.download);
        expect(_decide(facts, SyncMoment.launch).state, _synced);
      }
    });

    test('case 10 at status only writes nothing: the state as recorded', () {
      final facts = _facts(here: const LocalAbsent());
      expect(_decide(facts, SyncMoment.statusOnly).state, _synced);
      final gone = _facts(here: const LocalAbsent(), record: _goneHereRecord);
      expect(_decide(gone, SyncMoment.statusOnly).state, _goneHere);
    });

    test('case 2 without the state is unchanged: a file changed here goes '
        'up', () {
      final facts = _facts(here: const LocalPresent('bbb'));
      expect(classifySave(facts), SyncCase.changedHere);
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        expect(
          _decide(facts, moment),
          const SyncDecision(
            syncCase: SyncCase.changedHere,
            action: SyncAction.upload,
            state: _synced,
            status: SyncStatus.uploadDue,
          ),
        );
      }
    });

    test('a file gone here then back, with the server moved on too, is '
        'still 10b, not case 4', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: _goneHereRecord,
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.goneHereThenFile);
      expect(
        _decide(facts, SyncMoment.launch),
        const SyncDecision(
          syncCase: SyncCase.goneHereThenFile,
          action: SyncAction.download,
          state: _synced,
          status: SyncStatus.conflict,
          kept: KeptCopy.localNeverTidied,
          bell: true,
        ),
      );
      expect(_decide(facts, SyncMoment.returnOrClose).action, _none);
      expect(_decide(facts, SyncMoment.returnOrClose).state, _goneHereTold);
    });

    test('a file holding the base again is 10b too: the record says it was '
        'gone', () {
      final facts = _facts(
        here: const LocalPresent('aaa'),
        record: _goneHereRecord,
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.goneHereThenFile);
    });

    test('10b on return waits for a launch, still gone here (and told), '
        'after a launch that synced or not', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: _goneHereRecord,
      );
      for (final launchSynced in [true, false]) {
        expect(
          _decide(facts, SyncMoment.returnOrClose, launchSynced: launchSynced),
          const SyncDecision(
            syncCase: SyncCase.goneHereThenFile,
            action: SyncAction.none,
            state: _goneHereTold,
            status: SyncStatus.conflict,
            bell: true,
          ),
        );
      }
    });

    test('the same content as the server is adopted, as case 7', () {
      final facts = _facts(
        here: const LocalPresent('ccc'),
        record: _goneHereRecord,
        server: _row(2, 'ccc'),
      );
      expect(classifySave(facts), SyncCase.firstMeetingSame);
      for (final moment in writing) {
        expect(
          _decide(facts, moment),
          const SyncDecision(
            syncCase: SyncCase.firstMeetingSame,
            action: SyncAction.adopt,
            state: _synced,
            status: SyncStatus.inSync,
          ),
          reason: _momentName(moment),
        );
      }
      // The same bytes as the base, on the server unchanged: adopted too.
      final back = _facts(
        here: const LocalPresent('aaa'),
        record: _goneHereRecord,
      );
      expect(_decide(back, SyncMoment.sweep).action, SyncAction.adopt);
      expect(_decide(back, SyncMoment.sweep).state, _synced);
    });

    test('with the server\'s copy gone too, in a complete listing, it is new '
        'here (case 5), not case 9', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: _goneHereRecord,
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.newHere);
      expect(
        _decide(facts, SyncMoment.launch),
        const SyncDecision(
          syncCase: SyncCase.newHere,
          action: SyncAction.none,
          state: _goneHere,
          status: SyncStatus.uploadDue,
        ),
      );
      for (final moment in [
        SyncMoment.returnOrClose,
        SyncMoment.sweep,
        SyncMoment.folderPass,
      ]) {
        expect(
          _decide(facts, moment),
          const SyncDecision(
            syncCase: SyncCase.newHere,
            action: SyncAction.uploadAsNew,
            state: _synced,
            status: SyncStatus.uploadDue,
          ),
          reason: _momentName(moment),
        );
      }
    });

    test('with a listing that is not complete, nothing happens', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: _goneHereRecord,
        server: const ServerUnknown(),
      );
      expect(classifySave(facts), SyncCase.undetermined);
      for (final moment in _moments) {
        final decision = _decide(facts, moment);
        expect(decision.action, _none, reason: _momentName(moment));
        expect(decision.state, _goneHere, reason: _momentName(moment));
      }
    });

    test('a row without a hash to compare is fetched at a launch, and left '
        'alone, still gone here, elsewhere', () {
      final facts = _facts(
        here: const LocalPresent('bbb'),
        record: _goneHereRecord,
        server: const ServerRow(id: 's1', hash: 'zip', revision: 1),
      );
      expect(classifySave(facts), SyncCase.uncompared);
      expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
      expect(_decide(facts, SyncMoment.folderPass).action, SyncAction.fetch);
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        final decision = _decide(facts, moment);
        expect(decision.action, _none);
        expect(decision.state, _goneHere);
      }
    });

    test('case 12 still comes first', () {
      final facts = _facts(
        record: const SyncRecordFacts(
          scoped: true,
          baseHash: 'ddd',
          baseRevision: 2,
          serverTime: 2000,
          serverId: 's1',
          state: SyncRecordState.goneHere,
        ),
        server: _row(2, 'ddd'),
        launchDownload: const LaunchDownloadFacts(
          beforeHash: 'aaa',
          downloadedHash: 'ddd',
        ),
      );
      expect(classifySave(facts), SyncCase.launchDownloadIgnored);
    });

    test('a file that can\'t be told decides nothing', () {
      final facts = _facts(here: const LocalUnknown(), record: _goneHereRecord);
      expect(classifySave(facts), SyncCase.undetermined);
    });

    test('case 11 drops the record', () {
      final facts = _facts(
        here: const LocalAbsent(),
        record: _goneHereRecord,
        server: const ServerAbsent(),
      );
      expect(classifySave(facts), SyncCase.goneOnBoth);
      expect(_decide(facts, SyncMoment.sweep).action, SyncAction.dropRecord);
      expect(_decide(facts, SyncMoment.sweep).state, isNull);
    });

    test('10b rings the bell once, when it starts waiting, then stays '
        'quiet until a launch settles it', () {
      final waiting = _facts(
        here: const LocalPresent('bbb'),
        record: _goneHereRecord,
      );
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        final first = _decide(waiting, moment);
        expect(first.state, _goneHereTold, reason: _momentName(moment));
        expect(first.bell, isTrue, reason: _momentName(moment));
      }
      final told = _facts(here: const LocalPresent('bbb'), record: _told);
      for (final moment in [SyncMoment.returnOrClose, SyncMoment.sweep]) {
        expect(
          _decide(told, moment),
          const SyncDecision(
            syncCase: SyncCase.goneHereThenFile,
            action: SyncAction.none,
            state: _goneHereTold,
            status: SyncStatus.conflict,
          ),
          reason: _momentName(moment),
        );
      }
      expect(_decide(waiting, SyncMoment.statusOnly).bell, isFalse);
      // A launch settles it whether told or not.
      for (final facts in [waiting, told]) {
        expect(
          _decide(facts, SyncMoment.launch),
          const SyncDecision(
            syncCase: SyncCase.goneHereThenFile,
            action: SyncAction.download,
            state: _synced,
            status: SyncStatus.conflict,
            kept: KeptCopy.localNeverTidied,
            bell: true,
          ),
        );
      }
    });

    test('told, it is gone here in every other way', () {
      final cases = {
        SyncCase.newHere: _facts(
          here: const LocalPresent('bbb'),
          record: _told,
          server: const ServerAbsent(),
        ),
        SyncCase.firstMeetingSame: _facts(
          here: const LocalPresent('aaa'),
          record: _told,
        ),
        SyncCase.undetermined: _facts(
          here: const LocalPresent('bbb'),
          record: _told,
          server: const ServerUnknown(),
        ),
        SyncCase.deletedHere: _facts(here: const LocalAbsent(), record: _told),
        SyncCase.goneOnBoth: _facts(
          here: const LocalAbsent(),
          record: _told,
          server: const ServerAbsent(),
        ),
      };
      for (final entry in cases.entries) {
        expect(classifySave(entry.value), entry.key);
      }
      expect(
        _decide(cases[SyncCase.newHere]!, SyncMoment.sweep).action,
        SyncAction.uploadAsNew,
      );
      expect(
        _decide(cases[SyncCase.deletedHere]!, SyncMoment.launch).state,
        _synced,
      );
      expect(
        _decide(cases[SyncCase.goneOnBoth]!, SyncMoment.sweep).action,
        SyncAction.dropRecord,
      );
    });

    group('while the server\'s side can\'t be told', () {
      final unknown = _facts(
        here: const LocalAbsent(),
        server: const ServerUnknown(),
      );

      test('a synced save gone here records it, at every moment that '
          'writes, and nothing else', () {
        expect(classifySave(unknown), SyncCase.undetermined);
        for (final moment in writing) {
          expect(
            _decide(unknown, moment),
            const SyncDecision(
              syncCase: SyncCase.undetermined,
              action: SyncAction.none,
              state: _goneHere,
              status: SyncStatus.unknown,
            ),
            reason: _momentName(moment),
          );
        }
        expect(_decide(unknown, SyncMoment.statusOnly).state, _synced);
      });

      test('told stays told', () {
        final facts = _facts(
          here: const LocalAbsent(),
          record: _told,
          server: const ServerUnknown(),
        );
        expect(_decide(facts, SyncMoment.sweep).state, _goneHereTold);
      });

      test('never for a record that hasn\'t synced, nor with no record', () {
        for (final record in [
          const SyncRecordFacts(
            scoped: true,
            everSynced: false,
            state: SyncRecordState.conflictWaiting,
          ),
          null,
        ]) {
          final facts = _facts(
            here: const LocalAbsent(),
            record: record,
            server: const ServerUnknown(),
          );
          for (final moment in writing) {
            expect(_decide(facts, moment).state, record?.state);
          }
        }
      });

      test('never for a file that can\'t be told, nor one present', () {
        for (final here in [const LocalUnknown(), const LocalPresent('bbb')]) {
          final facts = _facts(here: here, server: const ServerUnknown());
          for (final moment in writing) {
            expect(_decide(facts, moment).state, _synced);
          }
        }
      });

      test('later: a row gives 10, 10b or 7; no row gives 11, or 5 once a '
          'file appears; unknown decides nothing', () {
        expect(
          classifySave(
            _facts(here: const LocalAbsent(), record: _goneHereRecord),
          ),
          SyncCase.deletedHere,
        );
        expect(
          classifySave(
            _facts(here: const LocalPresent('bbb'), record: _goneHereRecord),
          ),
          SyncCase.goneHereThenFile,
        );
        expect(
          classifySave(
            _facts(here: const LocalPresent('aaa'), record: _goneHereRecord),
          ),
          SyncCase.firstMeetingSame,
        );
        expect(
          classifySave(
            _facts(
              here: const LocalAbsent(),
              record: _goneHereRecord,
              server: const ServerAbsent(),
            ),
          ),
          SyncCase.goneOnBoth,
        );
        // The accepted difference: the base's bytes restored, with the
        // server's copy gone, go up as new where case 9 would wait.
        final restored = _facts(
          here: const LocalPresent('aaa'),
          record: _goneHereRecord,
          server: const ServerAbsent(),
        );
        expect(classifySave(restored), SyncCase.newHere);
        expect(
          _decide(restored, SyncMoment.sweep).action,
          SyncAction.uploadAsNew,
        );
        final stillUnknown = _facts(
          here: const LocalPresent('bbb'),
          record: _goneHereRecord,
          server: const ServerUnknown(),
        );
        for (final moment in _moments) {
          expect(_decide(stillUnknown, moment).action, _none);
          expect(_decide(stillUnknown, moment).state, _goneHere);
        }
      });
    });

    group('states from another core keep their rule', () {
      test('a state whose server copy is unread is fetched at a launch', () {
        final facts = _state(
          hash: 'bbb',
          record: _goneHereRecord,
          server: _row(1, 'aaa'),
        );
        expect(classifySave(facts), SyncCase.goneHereThenFile);
        expect(_decide(facts, SyncMoment.launch).action, SyncAction.fetch);
        expect(_decide(facts, SyncMoment.returnOrClose).action, _none);
        expect(_decide(facts, SyncMoment.returnOrClose).state, _goneHereTold);
      });

      test('another core\'s server copy is never downloaded over this '
          'device\'s state: recorded as seen', () {
        final facts = _state(
          hash: 'bbb',
          record: _goneHereRecord,
          server: _row(1, 'aaa', core: const RowCoreKnown('mesen')),
        );
        final decision = _decide(facts, SyncMoment.launch);
        expect(decision.syncCase, SyncCase.goneHereThenFile);
        expect(decision.action, SyncAction.recordSeen);
        expect(decision.state, _synced);
        expect(decision.status, SyncStatus.otherCore);
      });

      test('the same core\'s server copy is taken as 10b', () {
        final facts = _state(
          hash: 'bbb',
          record: _goneHereRecord,
          server: _row(1, 'aaa', core: const RowCoreKnown('fceumm')),
        );
        final decision = _decide(facts, SyncMoment.launch);
        expect(decision.action, SyncAction.download);
        expect(decision.kept, KeptCopy.localNeverTidied);
      });

      test('a version already seen as another core\'s is compared as '
          'before, not as 10b', () {
        final facts = _state(
          hash: 'bbb',
          record: const SyncRecordFacts(
            scoped: true,
            baseHash: 'aaa',
            baseRevision: 1,
            serverTime: 1000,
            serverId: 's1',
            state: SyncRecordState.goneHere,
            seen: SeenVersion(hash: 'mmm', localCore: 'fceumm'),
          ),
          server: _row(2, 'mmm'),
        );
        expect(classifySave(facts), SyncCase.changedHere);
      });
    });
  });

  test('the same row and content at a new size is adopted', () {
    final facts = _facts(
      record: const SyncRecordFacts(
        scoped: true,
        baseHash: 'aaa',
        baseRevision: 1,
        serverTime: 1000,
        baseSize: 10,
        serverId: 's1',
      ),
      server: const ServerRow(
        id: 's1',
        hash: 'aaa',
        hashComparable: true,
        revision: 1,
        serverTime: 1000,
        size: 12,
      ),
    );
    expect(_decide(facts, SyncMoment.sweep).action, SyncAction.adopt);
  });
}
