import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/romm_save_transport.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/sync/providers/romm_provider.dart';

import 'support/fake_romm_service.dart';

// Pairing a game's local save files with the rows servers list, by the save
// identity rule. Nothing in lib/ uses it yet.

const _nes = ['nes', 'zip', '7z'];
const _iso = ['iso', 'chd'];
const _save = RemoteSaveKind.save;
const _state = RemoteSaveKind.state;
const _both = {_save, _state};

SaveGame _game(
  String romFileName, {
  String system = 'nes',
  List<String> extensions = _nes,
  String? titleId,
}) => SaveGame(
  system: system,
  romFileName: romFileName,
  extensions: extensions,
  titleId: titleId,
);

final _at = DateTime.utc(2026, 7, 24, 12);

RemoteSave _row(
  String id,
  String name, {
  RemoteSaveKind kind = _save,
  DateTime? at,
  bool noTime = false,
  String? hash,
  String? pathHint,
  RemoteGameRef? game,
}) => RemoteSave(
  id: id,
  kind: kind,
  name: name,
  size: 1,
  serverTime: noTime ? null : at ?? _at,
  hash: hash,
  pathHint: pathHint,
  game: game,
);

/// A row on a server that keeps no path (RomM): its root by its kind.
SaveFile _byKind(RemoteSave row) =>
    SaveFile('${row.kind == _state ? 'states' : 'saves'}/${row.name}');

/// A NeoSync RetroArch row: its path hint has no root, so the root comes
/// from its kind.
SaveFile _byHint(RemoteSave row) => SaveFile(
  '${row.kind == _state ? 'states' : 'saves'}/${row.pathHint ?? row.name}',
);

/// A NeoSync row from a standalone emulator's folder: its bare path hint.
SaveFile Function(RemoteSave) _inFolder(String emulator) =>
    (row) => SaveFile(row.pathHint ?? row.name, folderEmulator: emulator);

PairingListing _listing(
  List<RemoteSave> rows, {
  Set<RemoteSaveKind> complete = _both,
  SaveFile Function(RemoteSave) rowFile = _byKind,
}) => PairingListing(RemoteListing(rows, complete: complete), rowFile: rowFile);

LocalSaveCandidate<String> _local(
  String path, {
  EmulatorReads reads = EmulatorReads.unknown,
  String? emulator,
}) => LocalSaveCandidate(
  SaveFile(path, folderEmulator: emulator),
  path,
  reads: reads,
);

GamePairing<String> _pair(
  SaveGame game, {
  List<SaveGame>? library,
  String? system,
  List<LocalSaveCandidate<String>> locals = const [],
  bool localComplete = true,
  List<PairingListing> listings = const [],
  PairingListing? cardListing,
  String? cardHome,
  PairingRecord? Function(SaveIdentity)? recordOf,
  List<SaveIdentity> recorded = const [],
}) => pairGameSaves<String>(
  system: system ?? game.system,
  library: library ?? [game],
  game: game.key,
  localFiles: locals,
  localComplete: localComplete,
  listings: listings,
  cardListing: cardListing,
  cardHome: cardHome,
  recordOf: recordOf,
  recorded: recorded,
);

GameSaveIdentity _id(SaveGame game, String suffix, {RemoteSaveKind? kind}) =>
    GameSaveIdentity(
      game.key,
      kind == _state ? SaveKind.state : SaveKind.save,
      suffix,
    );

Matcher _listed(String id, {List<String> others = const []}) =>
    isA<ServerListed>()
        .having((s) => s.row.id, 'row id', id)
        .having((s) => s.others.map((r) => r.id), 'other ids', others);

Matcher _noRow({required bool complete}) =>
    isA<ServerNoRow>().having((s) => s.complete, 'complete', complete);

Matcher _unsettled(ServerUnsettledReason reason) =>
    isA<ServerUnsettled>().having((s) => s.reason, 'reason', reason);

Matcher _active(String handle) =>
    isA<LocalActive<String>>().having((l) => l.handle, 'handle', handle);

Matcher _none({required bool complete}) =>
    isA<LocalNone<String>>().having((l) => l.complete, 'complete', complete);

Matcher _leftRow(String id, LeftAloneReason reason) => isA<LeftAlone<String>>()
    .having((l) => l.row?.id, 'row id', id)
    .having((l) => l.reason, 'reason', reason);

Matcher _leftLocal(String handle, LeftAloneReason reason) =>
    isA<LeftAlone<String>>()
        .having((l) => l.local?.handle, 'handle', handle)
        .having((l) => l.reason, 'reason', reason);

void main() {
  final game = _game('Game.nes');
  final gameSave = _id(game, '.srm');

  group('a listed row\'s identity', () {
    test('the longest ROM name wins', () {
      final longer = _game('Game_1.nes');
      final library = [game, longer];
      final rows = [_row('1', 'Game.srm'), _row('2', 'Game_1.srm')];
      final locals = [_local('saves/Game.srm'), _local('saves/Game_1.srm')];

      final short = _pair(
        game,
        library: library,
        locals: locals,
        listings: [_listing(rows)],
      );
      expect(short.pairs.map((p) => p.identity), [gameSave]);
      expect(short[gameSave]!.server, _listed('1'));
      expect(short[gameSave]!.local, _active('saves/Game.srm'));
      expect(
        short.leftAlone,
        containsAll([
          _leftRow('2', LeftAloneReason.anotherGame),
          _leftLocal('saves/Game_1.srm', LeftAloneReason.anotherGame),
        ]),
      );

      final long = _pair(
        longer,
        library: library,
        locals: locals,
        listings: [_listing(rows)],
      );
      expect(long[_id(longer, '.srm')]!.server, _listed('2'));
      expect(long[_id(longer, '.srm')]!.local, _active('saves/Game_1.srm'));
    });

    test('another game\'s save of a similar name is not paired', () {
      final pacMan = _game('Pac-Man (USA).nes');
      final msPacMan = _game('Ms. Pac-Man (USA).nes');
      final pairing = _pair(
        pacMan,
        library: [pacMan, msPacMan],
        listings: [
          _listing([
            _row('1', 'Ms. Pac-Man (USA).srm'),
            _row('2', 'Unknown Game.srm'),
          ]),
        ],
      );

      expect(pairing.pairs, isEmpty);
      expect(pairing.leftAlone, [
        _leftRow('1', LeftAloneReason.anotherGame),
        _leftRow('2', LeftAloneReason.noIdentity),
      ]);
    });

    test('another game\'s save of the same name, in the listing of all '
        'saves, is not paired', () {
      final pairing = _pair(
        game,
        listings: [_listing(const [])],
        cardListing: _listing(
          [_row('8', 'Game.srm', game: const RommGameRef(99))],
          complete: {_save},
        ),
        recorded: [gameSave],
      );

      expect(pairing[gameSave]!.server, _noRow(complete: true));
      expect(pairing.leftAlone, isEmpty, reason: 'dropped, not reported');
    });

    test('names pair whatever their letter case', () {
      final pairing = _pair(
        game,
        locals: [_local('saves/game.srm')],
        listings: [
          _listing([_row('1', 'GAME.SRM')]),
        ],
      );

      expect(pairing.pairs, hasLength(1));
      expect(pairing[gameSave]!.local, _active('saves/game.srm'));
      expect(pairing[gameSave]!.server, _listed('1'));
    });

    test('md and genesis are one system', () {
      final sonic = _game('Sonic.md', system: 'md', extensions: ['md']);
      final onGenesis = _game(
        'Sonic.md',
        system: 'genesis',
        extensions: ['md'],
      );
      final pairing = pairGameSaves<String>(
        system: 'genesis',
        library: [onGenesis],
        game: sonic.key,
        localFiles: [_local('saves/Sonic.srm')],
        localComplete: true,
        listings: [
          _listing([_row('1', 'Sonic.srm')]),
        ],
      );

      final pair = pairing[_id(sonic, '.srm')]!;
      expect(pair.server, _listed('1'));
      expect(pair.local, _active('saves/Sonic.srm'));
    });

    test('a game of another system is refused', () {
      expect(
        () => pairGameSaves<String>(
          system: 'snes',
          library: [game],
          game: game.key,
          localFiles: const [],
          localComplete: true,
          listings: const [],
        ),
        throwsArgumentError,
      );
    });

    test('a row whose kind disagrees with its path is left alone, and '
        'leaves the kind incomplete', () {
      // A standalone folder's file is a save, whatever the row says.
      final pairing = _pair(
        game,
        locals: [
          _local('Game.sav', emulator: 'melonds'),
          _local('states/Game.state1'),
        ],
        listings: [
          _listing([
            _row('1', 'Game.sav', kind: _state, pathHint: 'Game.sav'),
          ], rowFile: _inFolder('melonds')),
        ],
      );

      expect(pairing[_id(game, '.sav')]!.server, _noRow(complete: false));
      // The row's own kind too: whose state it is can't be told.
      expect(
        pairing[_id(game, '.state1', kind: _state)]!.server,
        _noRow(complete: false),
      );
      expect(pairing.leftAlone, [_leftRow('1', LeftAloneReason.kindMismatch)]);
    });

    test('a NeoSync state row has no root in its hint', () {
      final pairing = _pair(
        game,
        locals: [_local('states/Game.state1')],
        listings: [
          _listing([
            _row('1', 'Game.state1', kind: _state, pathHint: 'Game.state1'),
          ], rowFile: _byHint),
        ],
      );

      expect(pairing[_id(game, '.state1', kind: _state)]!.server, _listed('1'));
      expect(pairing.leftAlone, isEmpty);
    });

    test("a NeoSync folder row whose hint has a `states` folder of its own "
        'pairs, read with its emulator or as a RetroArch row', () {
      final row = _row('1', 'Game.sav', pathHint: 'states/Game.sav');
      final local = _local('states/Game.sav', emulator: 'melonds');

      final inFolder = _pair(
        game,
        locals: [local],
        listings: [
          _listing([row], rowFile: _inFolder('melonds')),
        ],
      );
      final asRetroArch = _pair(
        game,
        locals: [local],
        listings: [
          _listing([row], rowFile: _byHint),
        ],
      );

      expect(inFolder[_id(game, '.sav')]!.server, _listed('1'));
      // With the root taken from its kind, the hint's own `states` folder is
      // only a folder: the row is the game's save either way, as is a
      // standalone folder's file of a game in the library.
      expect(asRetroArch[_id(game, '.sav')]!.server, _listed('1'));
      expect(asRetroArch[_id(game, '.sav')]!.local, isA<LocalActive<String>>());
    });

    test('a Switch save on RomM has no title-id folder, so it never pairs', () {
      // A known limit: RomM keeps only the file name.
      final zelda = _game(
        'Zelda.nsp',
        system: 'switch',
        extensions: ['nsp'],
        titleId: '01007EF00011E000',
      );
      final pairing = _pair(
        zelda,
        locals: [_local('UID0/01007EF00011E000/0/save.dat', emulator: 'eden')],
        listings: [
          _listing([_row('1', 'save.dat')]),
        ],
      );

      expect(pairing.pairs, hasLength(1));
      expect(pairing.pairs.single.server, _noRow(complete: true));
      expect(pairing.leftAlone, [_leftRow('1', LeftAloneReason.noIdentity)]);
    });
  });

  group('unsafe names and kept copies', () {
    test('an unsafe name never pairs', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([
            _row('1', 'Game.srm', pathHint: r'..\..\Game.srm'),
            _row('2', 'Game.srm', pathHint: '../Game.srm'),
            _row('3', '../Game.srm', pathHint: 'Game.srm'),
            _row('4', 'Game.srm', pathHint: '/saves/Game.srm'),
            _row('5', 'Game.srm', pathHint: r'C:\saves\Game.srm'),
            _row('6', 'C:Game.srm'),
            _row('7', 'Game.srm', pathHint: 'saves//Game.srm'),
            _row('8', ''),
          ], rowFile: _byHint),
        ],
        recorded: [gameSave],
      );

      expect(pairing[gameSave]!.server, _noRow(complete: false));
      expect(pairing.leftAlone, [
        for (var id = 1; id <= 8; id++)
          _leftRow('$id', LeftAloneReason.unsafeName),
      ]);
    });

    test('an unsafe path hint is refused whatever the row file is', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([
            _row('1', 'Game.srm', pathHint: '../../Game.srm'),
          ], rowFile: _byKind),
        ],
      );
      expect(pairing.pairs, isEmpty);
      expect(pairing.leftAlone, [_leftRow('1', LeftAloneReason.unsafeName)]);
    });

    test('an unsafe row of another kind leaves this kind complete', () {
      final pairing = _pair(
        game,
        locals: [_local('saves/Game.srm')],
        listings: [
          _listing([_row('1', '../Game.state1', kind: _state)]),
        ],
      );
      expect(pairing[gameSave]!.server, _noRow(complete: true));
    });

    test('a recorded row now listed with an unsafe or kept-copy name: '
        'unknown', () {
      for (final name in [
        '../Game.srm',
        'Game.srm.romm-conflict-2026-07-24_12-00-00',
      ]) {
        final pairing = _pair(
          game,
          listings: [
            _listing([_row('12', name)]),
          ],
          recordOf: (_) => const PairingRecord(serverId: '12'),
          recorded: [gameSave],
        );
        expect(
          pairing[gameSave]!.server,
          _unsettled(ServerUnsettledReason.recordedRowElsewhere),
          reason: name,
        );
      }
    });

    test('a kept copy is left alone, on the server and here', () {
      final pairing = _pair(
        game,
        locals: [_local('saves/Game.srm.romm-conflict-2026-07-24_12-00-00')],
        listings: [
          _listing([
            _row('1', 'Game.srm.romm-conflict-2026-07-24_12-00-00'),
            _row('2', 'Game.srm.neosync.bak'),
          ]),
        ],
      );

      expect(pairing.pairs, isEmpty);
      expect(
        _pair(
          game,
          listings: [
            _listing([_row('1', 'Game.srm.romm-conflict-2026-07-24_12-00-00')]),
          ],
          recorded: [gameSave],
        )[gameSave]!.server,
        _noRow(complete: true),
        reason: 'a kept copy is no save, so the kind stays complete',
      );
      expect(pairing.leftAlone, [
        _leftLocal(
          'saves/Game.srm.romm-conflict-2026-07-24_12-00-00',
          LeftAloneReason.keptCopy,
        ),
        _leftRow('1', LeftAloneReason.keptCopy),
        _leftRow('2', LeftAloneReason.keptCopy),
      ]);
    });
  });

  group('the server\'s copy of several rows', () {
    test('RomM\'s dated versions: the newest wins', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([
            _row('1', 'Game.srm', at: DateTime.utc(2026, 7, 24, 1)),
            _row('3', 'Game.srm', at: DateTime.utc(2026, 7, 24, 3)),
            _row('2', 'Game.srm', at: DateTime.utc(2026, 7, 24, 2)),
          ]),
        ],
      );

      expect(pairing[gameSave]!.server, _listed('3', others: ['2', '1']));
    });

    group('two rows of one identity under different paths', () {
      final rows = [
        _row(
          '1',
          'Game.srm',
          pathHint: 'Game.srm',
          at: DateTime.utc(2026, 7, 24, 1),
          hash: 'aa',
        ),
        _row(
          '2',
          'Game.srm',
          pathHint: 'FCEUmm/Game.srm',
          at: DateTime.utc(2026, 7, 24, 2),
          hash: 'bb',
        ),
      ];

      test('with no record, the newest', () {
        final pairing = _pair(
          game,
          listings: [_listing(rows, rowFile: _byHint)],
        );
        expect(pairing[gameSave]!.server, _listed('2', others: ['1']));
      });

      test('with a record of the older, still the newest', () {
        final pairing = _pair(
          game,
          listings: [_listing(rows, rowFile: _byHint)],
          recordOf: (_) => const PairingRecord(serverId: '1'),
        );
        expect(pairing[gameSave]!.server, _listed('2', others: ['1']));
      });

      test('with the base hash of the older, still the newest', () {
        final pairing = _pair(
          game,
          listings: [_listing(rows, rowFile: _byHint)],
          recordOf: (_) => const PairingRecord(baseHash: 'AA'),
        );
        expect(pairing[gameSave]!.server, _listed('2', others: ['1']));
      });
    });

    test('ids compare as numbers: 10 is newer than 9', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([_row('9', 'Game.srm'), _row('10', 'Game.srm')]),
        ],
      );
      expect(pairing[gameSave]!.server, _listed('10', others: ['9']));
    });

    test('ids that aren\'t both numbers compare as strings', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([_row('b', 'Game.srm'), _row('10', 'Game.srm')]),
        ],
      );
      expect(pairing[gameSave]!.server, _listed('b', others: ['10']));
    });

    test('mixed ids rank in one order, whatever the listing\'s order', () {
      // Numbers before other ids, each in its own order: so '1a' outranks
      // '10', which outranks '9'.
      const ids = ['1a', '9', '10'];
      for (final order in [
        [0, 1, 2],
        [0, 2, 1],
        [1, 0, 2],
        [1, 2, 0],
        [2, 0, 1],
        [2, 1, 0],
      ]) {
        final pairing = _pair(
          game,
          listings: [
            _listing([for (final i in order) _row(ids[i], 'Game.srm')]),
          ],
        );
        expect(
          pairing[gameSave]!.server,
          _listed('1a', others: ['10', '9']),
          reason: '$order',
        );
      }
    });

    test('times compare in whole milliseconds', () {
      final ms = DateTime.utc(2026, 7, 24, 12, 0, 0, 5);
      final pairing = _pair(
        game,
        listings: [
          _listing([
            _row(
              '1',
              'Game.srm',
              at: ms.add(const Duration(microseconds: 900)),
            ),
            _row(
              '2',
              'Game.srm',
              at: ms.add(const Duration(microseconds: 100)),
            ),
          ]),
        ],
      );
      expect(pairing[gameSave]!.server, _listed('2', others: ['1']));
      expect(
        (pairing[gameSave]!.server as ServerListed).serverTimeMs,
        ms.millisecondsSinceEpoch,
      );
    });

    test('a row with no time is the oldest', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([
            _row('9', 'Game.srm', noTime: true),
            _row('1', 'Game.srm', at: DateTime.utc(2000)),
          ]),
        ],
      );
      expect(pairing[gameSave]!.server, _listed('1', others: ['9']));
    });

    group('rows of the same time', () {
      // RomM keeps times to the second, so two rows written in one second
      // tie; so do two rows with no time.
      final rows = [
        _row('9', 'Game.srm', hash: 'aa'),
        _row('10', 'Game.srm', hash: 'bb'),
      ];
      PairingRecord? Function(SaveIdentity) record(PairingRecord value) =>
          (_) => value;

      test('the recorded row wins over a higher id', () {
        final pairing = _pair(
          game,
          listings: [_listing(rows)],
          recordOf: record(const PairingRecord(serverId: '9', baseHash: 'bb')),
        );
        expect(pairing[gameSave]!.server, _listed('9', others: ['10']));
      });

      test('with no record, the base hash wins over a higher id', () {
        final pairing = _pair(
          game,
          listings: [_listing(rows)],
          recordOf: record(const PairingRecord(baseHash: 'AA')),
        );
        expect(pairing[gameSave]!.server, _listed('9', others: ['10']));
      });

      test('a recorded id that is neither row leaves it to the base hash', () {
        final pairing = _pair(
          game,
          listings: [_listing(rows)],
          recordOf: record(const PairingRecord(serverId: '3', baseHash: 'aa')),
        );
        expect(pairing[gameSave]!.server, _listed('9', others: ['10']));
      });

      test('with no record and no hash, the higher id wins', () {
        expect(
          _pair(game, listings: [_listing(rows)])[gameSave]!.server,
          _listed('10', others: ['9']),
        );
        expect(
          _pair(
            game,
            listings: [_listing(rows)],
            recordOf: record(const PairingRecord(baseHash: 'cc')),
          )[gameSave]!.server,
          _listed('10', others: ['9']),
        );
      });

      test('rows with no time tie too', () {
        final untimed = [
          _row('9', 'Game.srm', noTime: true),
          _row('10', 'Game.srm', noTime: true),
        ];
        expect(
          _pair(
            game,
            listings: [_listing(untimed)],
            recordOf: record(const PairingRecord(serverId: '9')),
          )[gameSave]!.server,
          _listed('9', others: ['10']),
        );
        expect(
          _pair(game, listings: [_listing(untimed)])[gameSave]!.server,
          _listed('10', others: ['9']),
        );
      });
    });

    test('a row listed twice counts once', () {
      final row = _row('1', 'Game.srm');
      final pairing = _pair(
        game,
        listings: [
          _listing([row]),
          _listing([row]),
        ],
      );
      expect(pairing[gameSave]!.server, _listed('1'));
    });

    test('the game reference is passed through untouched', () {
      const ref = RommGameRef(7);
      final row = _row('1', 'Game.srm', game: ref);
      final pairing = _pair(
        game,
        listings: [
          _listing([row]),
        ],
      );

      final listed = pairing[gameSave]!.server as ServerListed;
      expect(identical(listed.row, row), isTrue);
      expect(identical(listed.row.game, ref), isTrue);
    });
  });

  group('the recorded row', () {
    test('listed but with no identity now: unknown, never absent', () {
      // RomM 5.5's millisecond tag isn't stripped, so the name is no save.
      final pairing = _pair(
        game,
        listings: [
          _listing([_row('12', 'Game [2026-07-24_01-20-16-123].srm')]),
        ],
        recordOf: (_) => const PairingRecord(serverId: '12'),
        recorded: [gameSave],
      );

      expect(
        pairing[gameSave]!.server,
        _unsettled(ServerUnsettledReason.recordedRowElsewhere),
      );
    });

    test('listed under no identity beside a row of the save: unknown', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([
            _row('12', 'Game [2026-07-24_01-20-16-123].srm'),
            _row('13', 'Game.srm'),
          ]),
        ],
        recordOf: (_) => const PairingRecord(serverId: '12'),
      );

      expect(
        pairing[gameSave]!.server,
        isA<ServerUnsettled>()
            .having(
              (s) => s.reason,
              'reason',
              ServerUnsettledReason.recordedRowElsewhere,
            )
            .having((s) => s.rows.map((r) => r.id), 'rows', ['13']),
      );
    });

    test('gone from a complete listing that has another row of the save: '
        'that row', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([_row('13', 'Game.srm')]),
        ],
        recordOf: (_) => const PairingRecord(serverId: '12'),
      );
      expect(pairing[gameSave]!.server, _listed('13'));
    });

    test('gone from an incomplete kind that has another row of the save: '
        'unknown', () {
      final pairing = _pair(
        game,
        listings: [
          _listing([_row('13', 'Game.srm')], complete: {_state}),
        ],
        recordOf: (_) => const PairingRecord(serverId: '12'),
      );
      expect(
        pairing[gameSave]!.server,
        _unsettled(ServerUnsettledReason.recordedRowNotListed),
      );
    });

    test('gone from a complete listing with no other row: absent', () {
      final pairing = _pair(
        game,
        listings: [_listing(const [])],
        recordOf: (_) => const PairingRecord(serverId: '12'),
        recorded: [gameSave],
      );
      expect(pairing[gameSave]!.server, _noRow(complete: true));
    });

    test('an id matches within its kind only', () {
      // RomM numbers saves and states apart: state 5 is not save 5.
      final pairing = _pair(
        game,
        listings: [
          _listing([
            _row('6', 'Game.srm'),
            _row('5', 'Other.state', kind: _state),
          ]),
        ],
        recordOf: (identity) => remoteKindOf(identity) == _save
            ? const PairingRecord(serverId: '5')
            : null,
      );
      expect(pairing[gameSave]!.server, _listed('6'));
    });

    test('a recorded identity of another game is skipped', () {
      final other = _game('Other.nes');
      final pairing = _pair(
        game,
        library: [game, other],
        listings: [_listing(const [])],
        recorded: [_id(other, '.srm'), gameSave],
      );
      expect(pairing.pairs.map((p) => p.identity), [gameSave]);
    });
  });

  group('completeness', () {
    test('is carried per kind', () {
      final pairing = _pair(
        game,
        locals: [_local('saves/Game.srm'), _local('states/Game.state1')],
        listings: [
          _listing(const [], complete: {_save}),
        ],
      );

      expect(pairing[gameSave]!.server, _noRow(complete: true));
      expect(
        pairing[_id(game, '.state1', kind: _state)]!.server,
        _noRow(complete: false),
      );
    });

    test('every listing of the game must hold the kind in full', () {
      final pairing = _pair(
        game,
        locals: [_local('saves/Game.srm')],
        listings: [
          _listing(const []),
          _listing(const [], complete: {_state}),
        ],
      );
      expect(pairing[gameSave]!.server, _noRow(complete: false));
    });

    test('no listing says nothing', () {
      final pairing = _pair(game, locals: [_local('saves/Game.srm')]);
      expect(pairing[gameSave]!.server, _noRow(complete: false));
    });
  });

  group('the active local file', () {
    test('a lone file: active unless marked as not read', () {
      for (final reads in EmulatorReads.values) {
        final pairing = _pair(
          game,
          locals: [_local('saves/Game.srm', reads: reads)],
        );
        if (reads == EmulatorReads.doesNotRead) {
          expect(pairing[gameSave]!.local, _none(complete: true));
          expect(pairing.leftAlone, [
            _leftLocal('saves/Game.srm', LeftAloneReason.notRead),
          ]);
        } else {
          expect(pairing[gameSave]!.local, _active('saves/Game.srm'));
          expect(pairing.leftAlone, isEmpty);
        }
      }
    });

    test('a root copy and a core-folder copy, by their marks', () {
      const root = 'saves/Game.srm';
      const core = 'saves/FCEUmm/Game.srm';
      const r = EmulatorReads.reads;
      const n = EmulatorReads.doesNotRead;
      const u = EmulatorReads.unknown;
      // The active file, or null when they are left alone.
      const expected = {
        (r, r): null,
        (r, n): root,
        (r, u): root,
        (n, r): core,
        (n, n): null,
        (n, u): null,
        (u, r): core,
        (u, n): null,
        (u, u): null,
      };
      for (final MapEntry(key: (rootMark, coreMark), value: active)
          in expected.entries) {
        final pairing = _pair(
          game,
          locals: [
            _local(root, reads: rootMark),
            _local(core, reads: coreMark),
          ],
        );
        final local = pairing[gameSave]!.local;
        final marks = '$rootMark, $coreMark';
        if ((rootMark, coreMark) == (n, n)) {
          // None of them is the save, and none may be: it has no file here.
          for (final complete in [true, false]) {
            final unread = _pair(
              game,
              locals: [
                _local(root, reads: n),
                _local(core, reads: n),
              ],
              localComplete: complete,
            );
            expect(
              unread[gameSave]!.local,
              isA<LocalNone<String>>().having(
                (l) => l.complete,
                'complete',
                complete,
              ),
            );
            expect(unread.leftAlone, [
              _leftLocal(root, LeftAloneReason.severalLocalFiles),
              _leftLocal(core, LeftAloneReason.severalLocalFiles),
            ]);
          }
        } else if (active == null) {
          expect(
            local,
            isA<LocalUnsettled<String>>().having(
              (l) => l.files.map((f) => f.handle),
              'files',
              [root, core],
            ),
            reason: marks,
          );
          expect(pairing.leftAlone, [
            _leftLocal(root, LeftAloneReason.severalLocalFiles),
            _leftLocal(core, LeftAloneReason.severalLocalFiles),
          ], reason: marks);
        } else {
          expect(local, _active(active), reason: marks);
          expect(pairing.leftAlone, [
            _leftLocal(active == root ? core : root, LeftAloneReason.notRead),
          ], reason: marks);
        }
      }
    });

    test('no local file is absent only after a complete scan', () {
      final row = _row('1', 'Game.srm');
      expect(
        _pair(
          game,
          listings: [
            _listing([row]),
          ],
        )[gameSave]!.local,
        _none(complete: true),
      );
      expect(
        _pair(
          game,
          localComplete: false,
          listings: [
            _listing([row]),
          ],
        )[gameSave]!.local,
        _none(complete: false),
      );
    });

    test('a local file of no game, or of a folder, is left alone', () {
      final pairing = _pair(
        game,
        locals: [
          _local('saves/Unknown.srm'),
          _local('SAVEDATA/ULUS10041/DATA.BIN', emulator: 'ppsspp'),
        ],
      );
      expect(pairing.pairs, isEmpty);
      expect(pairing.leftAlone, [
        _leftLocal('saves/Unknown.srm', LeftAloneReason.noIdentity),
        _leftLocal('SAVEDATA/ULUS10041/DATA.BIN', LeftAloneReason.folderFile),
      ]);
    });
  });

  group('shared memory cards', () {
    final ffx = _game('Final Fantasy X.iso', system: 'ps2', extensions: _iso);
    const card = SharedCardIdentity('ps2', 'retroarch', 'mcd001.ps2');
    const pcsx2Card = SharedCardIdentity('ps2', 'pcsx2', 'mcd001.ps2');

    test('a card filed under another game pairs', () {
      const other = RommGameRef(99);
      final row = _row('40', 'Mcd001.ps2', game: other);
      final pairing = _pair(
        ffx,
        locals: [_local('saves/Mcd001.ps2')],
        listings: [_listing(const [])],
        cardListing: _listing(
          [row, _row('41', 'Other Game.srm', game: other)],
          complete: {_save},
        ),
        cardHome: retroArchCardHome,
      );

      final server = pairing[card]!.server as ServerListed;
      expect(identical(server.row, row), isTrue);
      expect(identical(server.row.game, other), isTrue);
      expect(pairing[card]!.local, _active('saves/Mcd001.ps2'));
      expect(pairing.leftAlone, isEmpty);
    });

    test('this game\'s copy and another game\'s: the newest', () {
      final pairing = _pair(
        ffx,
        listings: [
          _listing([_row('40', 'Mcd001.ps2', at: DateTime.utc(2026, 1, 1))]),
        ],
        cardListing: _listing(
          [
            _row('40', 'Mcd001.ps2', at: DateTime.utc(2026, 1, 1)),
            _row('41', 'Mcd001.ps2', at: DateTime.utc(2026, 2, 1)),
          ],
          complete: {_save},
        ),
      );
      expect(pairing[card]!.server, _listed('41', others: ['40']));
    });

    test('RomM\'s card takes the home its caller gives', () {
      final row = _row('40', 'Mcd001.ps2');
      final pairing = _pair(
        ffx,
        locals: [_local('memcards/Mcd001.ps2', emulator: 'aethersx2')],
        listings: [_listing(const [])],
        cardListing: _listing([row], complete: {_save}),
        cardHome: 'pcsx2',
      );
      expect(pairing.pairs.map((p) => p.identity), [pcsx2Card]);
      expect(pairing[pcsx2Card]!.server, _listed('40'));
    });

    test('with a card home given, a local card of another home is never '
        'absent', () {
      // RomM keeps no home, so its rows are the launch emulator's cards: an
      // AetherSX2 card here says nothing when the game launches in
      // RetroArch.
      final pairing = _pair(
        ffx,
        locals: [
          _local('memcards/Mcd001.ps2', emulator: 'aethersx2'),
          _local('saves/Mcd001.ps2'),
        ],
        listings: [_listing(const [])],
        cardListing: _listing(const [], complete: {_save}),
        cardHome: retroArchCardHome,
      );
      expect(pairing[pcsx2Card]!.server, _noRow(complete: false));
      expect(pairing[card]!.server, _noRow(complete: true));
    });

    test('an unsafe row in the listing of all saves leaves the cards '
        'unknown', () {
      final pairing = _pair(
        ffx,
        locals: [_local('saves/Mcd001.ps2')],
        listings: [_listing(const [])],
        cardListing: _listing([_row('40', '../Mcd001.ps2')], complete: {_save}),
      );
      expect(pairing[card]!.server, _noRow(complete: false));
    });

    test('an unsafe row in a game listing leaves the cards unknown too', () {
      // Whose row it is can't be told: it may be a card filed under the
      // game.
      final pairing = _pair(
        ffx,
        locals: [_local('saves/Mcd001.ps2')],
        listings: [
          _listing([_row('40', '../Mcd001.ps2')]),
        ],
        cardListing: _listing(const [], complete: {_save}),
      );
      expect(pairing[card]!.server, _noRow(complete: false));
    });

    test('a card row of the wrong kind in the listing of all saves leaves '
        "the cards unknown; in a game listing, the game's saves stay "
        'complete', () {
      final wrongKind = _row('40', 'Mcd001.ps2', kind: _state);
      final inAll = _pair(
        ffx,
        locals: [_local('saves/Mcd001.ps2')],
        listings: [_listing(const [])],
        cardListing: _listing([wrongKind], complete: _both),
      );
      expect(inAll[card]!.server, _noRow(complete: false));

      final inGame = _pair(
        ffx,
        locals: [_local('states/Final Fantasy X.state1')],
        listings: [
          _listing([wrongKind]),
        ],
      );
      expect(
        inGame[_id(ffx, '.state1', kind: _state)]!.server,
        _noRow(complete: true),
      );
    });

    test('a card home given as the emulator\'s id works as its card '
        'format', () {
      final pairing = _pair(
        ffx,
        locals: [_local('memcards/Mcd001.ps2', emulator: 'aethersx2')],
        listings: [_listing(const [])],
        cardListing: _listing([_row('40', 'Mcd001.ps2')], complete: {_save}),
        cardHome: 'aethersx2',
      );
      expect(pairing[pcsx2Card]!.server, _listed('40'));
    });

    test('a NeoSync card row from a standalone folder needs its emulator', () {
      final row = _row('40', 'Mcd001.ps2', pathHint: 'memcards/Mcd001.ps2');
      final local = _local('memcards/Mcd001.ps2', emulator: 'aethersx2');
      final withEmulator = _pair(
        ffx,
        locals: [local],
        cardListing: _listing(
          [row],
          complete: {_save},
          rowFile: _inFolder('aethersx2'),
        ),
      );
      final without = _pair(
        ffx,
        locals: [local],
        cardListing: _listing([row], complete: {_save}, rowFile: _byHint),
      );

      expect(withEmulator[pcsx2Card]!.server, _listed('40'));
      expect(without[pcsx2Card]!.server, _noRow(complete: true));
      expect(without[card]!.server, _listed('40'));
    });

    test('absent only from a complete listing of all saves', () {
      final local = _local('saves/Mcd001.ps2');
      expect(
        _pair(
          ffx,
          locals: [local],
          listings: [_listing(const [])],
          cardListing: _listing(const [], complete: const {}),
        )[card]!.server,
        _noRow(complete: false),
        reason: 'a complete game listing beside an incomplete one of all saves',
      );
      expect(
        _pair(
          ffx,
          locals: [local],
          listings: [_listing(const [])],
        )[card]!.server,
        _noRow(complete: false),
        reason: 'no listing of all saves',
      );
      expect(
        _pair(
          ffx,
          locals: [local],
          listings: [_listing(const [], complete: const {})],
          cardListing: _listing(const [], complete: {_save}),
        )[card]!.server,
        _noRow(complete: true),
      );
    });

    test('a card\'s recorded row gone from an incomplete listing of all '
        'saves, beside another row of it: unknown', () {
      final pairing = _pair(
        ffx,
        listings: [
          _listing([_row('41', 'Mcd001.ps2')]),
        ],
        cardListing: _listing(const [], complete: const {}),
        recordOf: (_) => const PairingRecord(serverId: '40'),
      );
      expect(
        pairing[card]!.server,
        _unsettled(ServerUnsettledReason.recordedRowNotListed),
      );
    });

    test('two local cards of one name are left alone', () {
      final pairing = _pair(
        ffx,
        locals: [_local('saves/Mcd001.ps2'), _local('saves/PS2/Mcd001.ps2')],
      );
      expect(pairing[card]!.local, isA<LocalUnsettled<String>>());
    });
  });

  group('today\'s RomM newest row of a name', () {
    // Where the two rules overlap (one game, names of no other game), the
    // pairing's server copy is the row today's RomM sync picks.
    test('the pairing picks the row latestPerLocalName keeps', () async {
      final svc = FakeRommService()..addRom(7);
      final t = DateTime.utc(2026, 7, 24, 12);
      // Ids 1 to 8 go to another game, so the tie below is between 9 and 10.
      for (var i = 0; i < 8; i++) {
        svc.seedSave(8, 'Filler $i.srm', [i], updatedAt: t);
      }
      final nine = svc.seedSave(7, 'Game [2026-07-24_01-00-00].srm', [
        1,
      ], updatedAt: t);
      final ten = svc.seedSave(7, 'Game [2026-07-24_02-00-00].srm', [
        2,
      ], updatedAt: t);
      expect((nine.id, ten.id), (9, 10));
      svc
        ..seedSave(7, 'Game.srm', [3], updatedAt: DateTime.utc(2026, 7, 1))
        ..seedSave(7, 'Game (Rev 1) [2026-07-24_03-00-00].srm', [
          4,
        ], updatedAt: t.add(const Duration(microseconds: 900)))
        ..seedSave(7, 'Game (Rev 1).srm', [
          5,
        ], updatedAt: t.add(const Duration(microseconds: 100)))
        ..seedSave(7, 'Game.srm.romm-conflict-2026-07-24_12-00-00', [6])
        ..seedState(7, 'Game.state1', [7], updatedAt: DateTime.utc(2026, 7, 2))
        ..seedState(7, 'Game.state1', [8], updatedAt: DateTime.utc(2026, 7, 3))
        ..seedState(7, 'Game.state1', [9], updatedAt: DateTime.utc(2026, 7, 1))
        ..seedState(7, 'Game (Rev 1).state', [10], updatedAt: t)
        ..seedState(7, 'Game (Rev 1).state', [11], updatedAt: t);

      final today = RomMSyncProvider.latestPerLocalName(
        RomMSyncProvider.syncableRemote([
          ...await svc.listSavesStrict(romId: 7),
          ...await svc.listStatesStrict(romId: 7),
        ]),
      );
      final expected = {
        for (final a in today)
          (a.isState, RomMSyncProvider.localNameForAsset(a)): '${a.id}',
      };

      final listing = await RommSaveTransport(svc)
          .listGame(const RommGameRef(7));
      final library = [game, _game('Game (Rev 1).nes')];
      final paired = <(bool, String), String>{};
      for (final g in library) {
        final pairing = _pair(
          g,
          library: library,
          listings: [PairingListing(listing, rowFile: _byKind)],
        );
        for (final pair in pairing.pairs) {
          final row = (pair.server as ServerListed).row;
          paired[(row.kind == _state, row.name)] = row.id;
        }
      }

      expect(expected, hasLength(4));
      expect(paired, expected);
      expect(expected[(false, 'Game.srm')], '10');
    });
  });
}
