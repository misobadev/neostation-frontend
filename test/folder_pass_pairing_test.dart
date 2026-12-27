import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/game_pass_seams.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:path/path.dart' as p;

// Pairing a standalone emulator's folder files with the rows of the
// folder's places, by the folder file identity. Nothing in lib/ uses it yet.

const _root = '/home/deck/Dolphin/GC';
const _place = NeoSyncPlaceRef('custom', 'gc', 'dolphin');
const _legacy = NeoSyncPlaceRef('custom', 'gc');
const _both = {RemoteSaveKind.save, RemoteSaveKind.state};

final _alpha = SaveGame(
  system: 'gc',
  romFileName: 'Alpha.iso',
  extensions: const ['iso'],
);

final _layout = FolderLayout(_root, 'dolphin', context: p.posix);
final _places = FolderPlaces(_place, layout: _layout, legacyPlace: _legacy);

final _at = DateTime.utc(2026, 12, 19, 12);

RemoteSave _row(
  String id,
  String hint, {
  RemoteGameRef game = _place,
  DateTime? at,
  RemoteSaveKind kind = RemoteSaveKind.save,
}) => RemoteSave(
  id: id,
  kind: kind,
  name: hint.split('/').last,
  size: 1,
  serverTime: at ?? _at,
  pathHint: hint,
  game: game,
);

PairingListing _listing(
  List<RemoteSave> rows, {
  Set<RemoteSaveKind> complete = _both,
}) => PairingListing(
  RemoteListing(rows, complete: complete),
  rowFile: _places.rowFile,
);

LocalSaveCandidate<String> _local(String relative) => LocalSaveCandidate(
  _layout.saveFileOf('$_root/$relative')!,
  '$_root/$relative',
);

GamePairing<String> _pair({
  List<String> locals = const [],
  bool localComplete = true,
  List<RemoteSave> rows = const [],
  List<RemoteSave> legacyRows = const [],
  Set<RemoteSaveKind> complete = _both,
  Set<RemoteSaveKind> legacyComplete = _both,
  String system = 'gc',
  String emulator = 'dolphin',
  Iterable<SaveIdentity> recorded = const [],
  int? maxPairs,
}) => pairFolderFiles<String>(
  system: system,
  emulator: emulator,
  library: [_alpha],
  localFiles: [for (final local in locals) _local(local)],
  localComplete: localComplete,
  listing: _listing(rows, complete: complete),
  legacyListing: _listing(legacyRows, complete: legacyComplete),
  places: _places.places,
  recorded: recorded,
  maxPairs: maxPairs,
);

/// [hint] as a test name shows it: control characters spelt out, and a
/// long one cut short.
String _label(String hint) {
  final shown = hint.replaceAllMapped(
    RegExp(r'[\x00-\x1f]'),
    (m) => '\\u${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
  );
  return shown.length > 40 ? '${shown.substring(0, 20)}…' : shown;
}

FolderFileIdentity _id(String relative) =>
    FolderFileIdentity('dolphin', relative.toLowerCase());

void main() {
  test('a file pairs with its row whatever the letter case, and keeps the '
      'spelling found on disk', () {
    final row = _row('1', 'card/gzle.GCI');
    final pairing = _pair(locals: ['Card/GZLE.gci'], rows: [row]);

    final pair = pairing[_id('card/gzle.gci')]!;
    expect((pair.local as LocalActive<String>).handle, '$_root/Card/GZLE.gci');
    expect((pair.server as ServerListed).row, row);
    expect(pairing.pairs, hasLength(1));
  });

  test('two files here named alike but for their letter case are left '
      'alone', () {
    final pairing = _pair(
      locals: ['GZLE.gci', 'gzle.gci'],
      rows: [_row('1', 'GZLE.gci')],
    );

    final pair = pairing[_id('gzle.gci')]!;
    expect(pair.local, isA<LocalUnsettled<String>>());
    expect(
      pairing.leftAlone.map((l) => l.reason),
      everyElement(LeftAloneReason.severalLocalFiles),
    );
    expect(pairing.leftAlone, hasLength(2));
  });

  test('a game\'s save in the folder, file or row, is left to the game\'s '
      'pass', () {
    final pairing = _pair(
      locals: ['Alpha.gci', 'GZLE.gci'],
      rows: [_row('1', 'Alpha.gci')],
    );

    expect(pairing.pairs.map((pair) => pair.identity), [_id('gzle.gci')]);
    expect(pairing.leftAlone.map((l) => l.reason), [
      LeftAloneReason.gameFile,
      LeftAloneReason.gameFile,
    ]);
    // It costs nothing: the folder's own file still reads absent there.
    expect(
      pairing[_id('gzle.gci')]!.server,
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
    );
  });

  test('a shared memory card in the folder is left to the game\'s pass', () {
    final pairing = _pair(
      system: 'ps2',
      emulator: 'aethersx2',
      locals: ['Mcd001.ps2'],
    );

    expect(pairing.pairs, isEmpty);
    expect(pairing.leftAlone.single.reason, LeftAloneReason.gameFile);
    expect(pairing.leftAlone.single.identity, isA<SharedCardIdentity>());
  });

  test('a row filed at another place is dropped, at no cost to '
      'completeness', () {
    final elsewhere = _row(
      '1',
      'GZLE.gci',
      game: const NeoSyncPlaceRef('custom', 'gc', 'other-emulator'),
    );
    final pairing = _pair(locals: ['GZLE.gci'], rows: [elsewhere]);

    expect(pairing.leftAlone.single.reason, LeftAloneReason.otherPlace);
    expect(
      pairing[_id('gzle.gci')]!.server,
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
    );
  });

  test('a legacy row pairs, its v2/custom/<emulator>/ prefix taken off', () {
    final row = _row('1', 'v2/custom/dolphin/card/GZLE.gci', game: _legacy);
    final pairing = _pair(locals: ['card/GZLE.gci'], legacyRows: [row]);

    final pair = pairing[_id('card/gzle.gci')]!;
    expect((pair.server as ServerListed).row, row);
    expect(pair.local, isA<LocalActive<String>>());
  });

  test('of a row at the folder\'s place and a legacy one, the newest by the '
      'server\'s time is the server\'s copy', () {
    final older = _row('1', 'GZLE.gci', at: _at);
    final newer = _row(
      '2',
      'v2/custom/dolphin/GZLE.gci',
      game: _legacy,
      at: _at.add(const Duration(minutes: 1)),
    );
    final pairing = _pair(
      locals: ['GZLE.gci'],
      rows: [older],
      legacyRows: [newer],
    );

    final server = pairing[_id('gzle.gci')]!.server as ServerListed;
    expect(server.row, newer);
    expect(server.others, [older]);
  });

  test('of rows of one time, the higher id is the server\'s copy', () {
    final low = _row('1', 'GZLE.gci');
    final high = _row('2', 'gzle.gci');
    final server =
        _pair(rows: [low, high])[_id('gzle.gci')]!.server as ServerListed;
    expect(server.row, high);
  });

  test('a kept copy\'s row is left out at no cost to completeness', () {
    final pairing = _pair(
      locals: ['GZLE.gci'],
      rows: [_row('1', 'GZLE.gci.neosync.bak')],
    );

    expect(pairing.leftAlone.single.reason, LeftAloneReason.keptCopy);
    expect(
      pairing[_id('gzle.gci')]!.server,
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
    );
  });

  for (final hint in [
    '../GZLE.gci',
    '/abs/GZLE.gci',
    'a//GZLE.gci',
    r'..\GZLE.gci',
    r'a\..\..\GZLE.gci',
    r'\\server\share\GZLE.gci',
    'card/GZ\u0000LE.gci',
    'card/GZ\u0007LE.gci',
    '${List.filled(16, 'd').join('/')}/GZLE.gci',
    '${'d' * 510}/GZLE.gci',
  ]) {
    test('a row whose path is unsafe or out of bounds '
        '(${_label(hint)}) costs '
        'completeness and never pairs', () {
      final pairing = _pair(locals: ['Other.gci'], rows: [_row('1', hint)]);

      expect(pairing.leftAlone.single.reason, LeftAloneReason.unsafeName);
      expect(pairing.pairs.map((pair) => pair.identity), [_id('other.gci')]);
      expect(
        pairing[_id('other.gci')]!.server,
        isA<ServerNoRow>().having((s) => s.complete, 'complete', isFalse),
      );
    });
  }

  test('a state row at the folder\'s place costs completeness', () {
    final pairing = _pair(
      locals: ['Other.gci'],
      rows: [_row('1', 'GZLE.gci', kind: RemoteSaveKind.state)],
    );

    expect(pairing.leftAlone.single.reason, LeftAloneReason.kindMismatch);
    expect(
      pairing[_id('other.gci')]!.server,
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isFalse),
    );
  });

  test('a file is absent from the server only when both places are listed '
      'in full', () {
    ServerPick serverOf(GamePairing<String> pairing) =>
        pairing[_id('gzle.gci')]!.server;

    expect(
      serverOf(_pair(locals: ['GZLE.gci'])),
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
    );
    expect(
      serverOf(_pair(locals: ['GZLE.gci'], legacyComplete: const {})),
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isFalse),
    );
    expect(
      serverOf(_pair(locals: ['GZLE.gci'], complete: const {})),
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isFalse),
    );
  });

  test('a row listed by both places counts once', () {
    final row = _row('1', 'GZLE.gci');
    final server =
        _pair(rows: [row], legacyRows: [row])[_id('gzle.gci')]!.server
            as ServerListed;
    expect(server.row, row);
    expect(server.others, isEmpty);
  });

  test('a legacy row with no file of its own here is left alone, at no cost '
      'to completeness', () {
    final pairing = _pair(
      locals: ['Other.gci'],
      legacyRows: [
        _row('1', 'v2/custom/dolphin/GZLE.gci', game: _legacy),
        _row('2', 'Plain.gci', game: _legacy),
      ],
    );

    expect(pairing.pairs.map((pair) => pair.identity), [_id('other.gci')]);
    expect(pairing.leftAlone.map((l) => l.reason), [
      LeftAloneReason.legacyOnly,
      LeftAloneReason.legacyOnly,
    ]);
    expect(
      pairing[_id('other.gci')]!.server,
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
    );
  });

  test('a legacy row whose prefix names another emulator is left alone, '
      'though a file here has its path', () {
    final pairing = _pair(
      locals: ['GZLE.gci'],
      legacyRows: [_row('1', 'v2/custom/PCSX2/GZLE.gci', game: _legacy)],
    );

    expect(pairing.leftAlone.single.reason, LeftAloneReason.otherPlace);
    expect(
      pairing[_id('gzle.gci')]!.server,
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
    );
  });

  test('a legacy row whose prefix names this emulator in another letter case '
      'pairs', () {
    final row = _row('1', 'v2/custom/Dolphin/GZLE.gci', game: _legacy);
    final pairing = _pair(locals: ['GZLE.gci'], legacyRows: [row]);
    expect((pairing[_id('gzle.gci')]!.server as ServerListed).row, row);
  });

  test('past the most files a pairing pairs, the rest are left alone; the '
      'files paired keep all their facts', () {
    final pairing = _pair(
      locals: ['A.gci', 'B.gci', 'C.gci'],
      rows: [_row('1', 'C.gci')],
      maxPairs: 2,
    );

    expect(pairing.pairs.map((pair) => pair.identity), [
      _id('a.gci'),
      _id('b.gci'),
    ]);
    expect(pairing.leftAlone.map((l) => l.reason), [
      LeftAloneReason.tooMany,
      LeftAloneReason.tooMany,
    ]);
    for (final pair in pairing.pairs) {
      expect(pair.local, isA<LocalActive<String>>());
      expect(
        pair.server,
        isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
      );
    }
  });

  test('a file known only from the record, sorted past the cap, is not '
      'paired, so its record is never dropped', () {
    final pairing = _pair(
      locals: ['A.gci', 'B.gci'],
      recorded: [_id('z.gci')],
      maxPairs: 2,
    );

    expect(pairing.pairs.map((pair) => pair.identity), [
      _id('a.gci'),
      _id('b.gci'),
    ]);
    expect(pairing[_id('z.gci')], isNull);
  });

  test('the files a capped pairing keeps are the first by their path, '
      'whatever order they are met in', () {
    final pairing = _pair(
      locals: ['C.gci', 'A.gci'],
      rows: [_row('1', 'B.gci')],
      maxPairs: 2,
    );

    expect(
      pairing.pairs.map((pair) => pair.identity),
      unorderedEquals([_id('a.gci'), _id('b.gci')]),
    );
    expect(pairing.leftAlone.single.local?.handle, '$_root/C.gci');
    expect(pairing[_id('b.gci')]!.server, isA<ServerListed>());
    expect(
      pairing[_id('b.gci')]!.local,
      isA<LocalNone<String>>().having((l) => l.complete, 'complete', isTrue),
    );
  });

  for (final relative in [
    '${List.filled(16, 'd').join('/')}/GZLE.gci',
    '${'d' * 510}/GZLE.gci',
    'card/GZ\u0001LE.gci',
  ]) {
    test('a file here whose path is out of bounds (${_label(relative)}) is '
        'left alone', () {
      final pairing = _pair(locals: [relative, 'Other.gci']);

      expect(pairing.pairs.map((pair) => pair.identity), [_id('other.gci')]);
      expect(pairing.leftAlone.single.reason, LeftAloneReason.unsafeName);
      expect(pairing.leftAlone.single.local?.handle, '$_root/$relative');
    });
  }

  group('whether the folder holds a path from the record:', () {
    tearDown(() => SavePathPlatform.debugCurrentOverride = null);

    test('by its key: in another letter case where the key folds case', () {
      SavePathPlatform.debugCurrentOverride = SavePathPlatform.macos;
      expect(_layout.holds('/home/deck/dolphin/gc/GZLE.gci'), isTrue);
      expect(_layout.holds('/home/deck/Dolphin/GC2/GZLE.gci'), isFalse);
    });

    test('in exact case where the key keeps it', () {
      SavePathPlatform.debugCurrentOverride = SavePathPlatform.linux;
      expect(_layout.holds('/home/deck/dolphin/gc/GZLE.gci'), isFalse);
      expect(_layout.holds('$_root/card/GZLE.gci'), isTrue);
    });
  });

  group('where a download of a row goes, when no file is here:', () {
    String? placeOf(String hint) => _layout.downloadPathOf(_row('1', hint));

    test('inside the folder, its subfolders kept', () {
      expect(placeOf('card/slot1/GZLE.gci'), '$_root/card/slot1/GZLE.gci');
      expect(
        placeOf('v2/custom/dolphin/card/GZLE.gci'),
        '$_root/card/GZLE.gci',
      );
    });

    for (final hint in [
      '../x.gci',
      '/x.gci',
      'C:/x.gci',
      'a/../x.gci',
      'a/./x.gci',
      r'..\x.gci',
      r'a\..\..\x.gci',
      r'\\server\share\x.gci',
      'content://host/x.gci',
      'content:/x.gci',
      'x.gci:stream',
      'a/\u0000x.gci',
      'a/x\u001f.gci',
      '${List.filled(16, 'd').join('/')}/x.gci',
      '${'d' * 510}/x.gci',
    ]) {
      test('nowhere for ${_label(hint)}', () {
        expect(placeOf(hint), isNull);
      });
    }

    test('at the bounds: 16 parts and 512 characters still go', () {
      expect(placeOf('${List.filled(15, 'd').join('/')}/x.gci'), isNotNull);
      expect(placeOf('${'d' * 506}/x.gci'), isNotNull);
    });
  });

  test('a recorded file with neither a file nor a row is paired; another '
      'folder\'s or a game\'s record is not', () {
    final pairing = _pair(
      recorded: [
        _id('gone.gci'),
        const FolderFileIdentity('other-emulator', 'gone.gci'),
        GameSaveIdentity(_alpha.key, SaveKind.save, '.gci'),
      ],
    );

    final pair = pairing.pairs.single;
    expect(pair.identity, _id('gone.gci'));
    expect(
      pair.local,
      isA<LocalNone<String>>().having((l) => l.complete, 'complete', isTrue),
    );
    expect(
      pair.server,
      isA<ServerNoRow>().having((s) => s.complete, 'complete', isTrue),
    );
  });
}
