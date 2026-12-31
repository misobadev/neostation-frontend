import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/sync/engine/game_save_layout.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/save_path_key.dart';
import 'package:neostation/sync/engine/system_aliases.dart';
import 'package:neostation/utils/cloud_path_builder.dart';
import 'package:neostation/utils/retroarch_core.dart';
import 'package:path/path.dart' as p;

const _reads = EmulatorReads.reads;
const _doesNotRead = EmulatorReads.doesNotRead;
const _unknown = EmulatorReads.unknown;

SaveGame _game(
  String rom, {
  String system = 'snes',
  List<String> extensions = const ['sfc'],
  String? titleId,
}) => SaveGame(
  system: system,
  romFileName: rom,
  extensions: extensions,
  titleId: titleId,
);

const _bsnes = LaunchRetroArch(RetroArchCore('bsnes'));

/// A core whose name isn't known.
const _unnamed = LaunchRetroArch();
const _fbneo = LaunchRetroArch(
  RetroArchCore(
    'FinalBurn Neo',
    ownFolder: 'fbneo',
    suffixFolders: {'.fs': '', '.hi': ''},
  ),
);

GameSaveLayout _layout({
  SaveGame? game,
  List<SaveGame> others = const [],
  LaunchEmulator launch = _bsnes,
  RetroArchSaves? retroArch = const RetroArchSaves(
    savesFolder: '/ra/saves',
    statesFolder: '/ra/states',
    savesSortingRead: true,
    statesSortingRead: true,
  ),
  Map<String, String> custom = const {},
  String? contentDir = 'snes',
  List<KnownSave> known = const [],
  bool knownComplete = true,
  List<String> recorded = const [],
  SavePathPlatform platform = SavePathPlatform.linux,
}) {
  final launched = game ?? _game('Game.sfc');
  return GameSaveLayout(
    SaveLayoutFacts(
      system: launched.system,
      game: launched,
      library: [...others, launched],
      launch: launch,
      retroArch: retroArch,
      customFolders: custom,
      contentDir: contentDir,
      ownCores: const {'bsnes', 'snes9x'},
      otherSystemsCores: const {'gambatte'},
      otherSystemsFolders: const {'nes', 'gb'},
      knownSaves: known,
      knownSavesComplete: knownComplete,
      recordedPaths: recorded,
      platform: platform,
    ),
  );
}

RetroArchSaves _ra({
  bool read = true,
  bool? statesRead,
  bool byCore = false,
  bool byContent = false,
  bool? statesByCore,
  bool? statesByContent,
  bool elsewhere = false,
  Set<String> movedTo = const {},
  String? saves = '/ra/saves',
  String? states = '/ra/states',
  String? cardFolder,
  CardCore cardCore = CardCore.notSetUp,
  Set<String> savesInUse = const {},
  Set<String> statesInUse = const {},
  Set<String> older = const {},
}) => RetroArchSaves(
  savesUnderOtherName: older,
  statesUnderOtherName: older,
  savesFolder: saves,
  statesFolder: states,
  savesSortingRead: read,
  statesSortingRead: statesRead ?? read,
  savesByCore: byCore,
  savesByContent: byContent,
  statesByCore: statesByCore ?? byCore,
  statesByContent: statesByContent ?? byContent,
  savesMovedTo: movedTo,
  statesMovedTo: movedTo,
  savesElsewhere: elsewhere,
  statesElsewhere: elsewhere,
  cardFolder: cardFolder,
  cardCore: cardCore,
  savesInUse: savesInUse,
  statesInUse: statesInUse,
);

/// Files where they were last synced, untouched since.
List<KnownSave> _untouched(List<String> paths) => [
  for (final path in paths) KnownSave(path, sinceRecord: SinceRecord.unchanged),
];

GameSaveIdentity _save(
  SaveGame game,
  String suffix, [
  SaveKind kind = SaveKind.save,
]) => GameSaveIdentity(game.key, kind, suffix);

void main() {
  test('systemsCountingAs lists both ids of a console, from either', () {
    expect(systemsCountingAs('md'), unorderedEquals(['genesis', 'md']));
    expect(systemsCountingAs('GENESIS'), unorderedEquals(['genesis', 'md']));
    expect(systemsCountingAs('gba'), ['gba']);
    expect(systemsCountingAs('md-hacks'), ['md-hacks']);
    for (final system in [...saveSystemAliases.keys, 'gb']) {
      for (final counted in systemsCountingAs(system)) {
        expect(canonicalSaveSystem(counted), canonicalSaveSystem(system));
      }
    }
  });

  group('what is copied into the pure rules stays in step with', () {
    test('RetroArchConfigService.saveSubfolder', () {
      for (final content in [null, '', 'snes']) {
        for (final core in [null, '', 'bsnes']) {
          expect(
            retroArchSubfolder(contentDir: content, core: core),
            RetroArchConfigService.saveSubfolder(
              contentDir: content,
              core: core,
            ),
          );
        }
      }
    });

    test('CloudPathBuilder.isRetroArchSystemCardName', () {
      for (final system in ['ps2', 'dc', 'snes']) {
        for (final name in [
          'Mcd001.ps2',
          'MCD12.PS2',
          'Mcd.ps2',
          'xMcd001.ps2',
          'Mcd001.ps2.bak',
          'Game.ps2',
          'vmu_save_A1.bin',
          'VMU_SAVE_d2.BIN',
          'vmu_save_E1.bin',
          'vmu_save_A1.bin.x',
        ]) {
          expect(
            isRetroArchSystemCard(system, name),
            CloudPathBuilder.isRetroArchSystemCardName(system, name),
            reason: '$system $name',
          );
        }
      }
    });
  });

  // Every game against every file: whatever the full rule, asked of the whole
  // library, gives a game or its system's cards, the layout keeps.
  test('the own-name filter never changes the full rule\'s answer', () {
    final random = Random(379);
    const stems = [
      'Game',
      'Game 2',
      'Game_1',
      'game',
      'Super Mario Bros',
      'Super Mario Bros. 3',
      'Dr. Mario',
      'Pokemon v1',
      'Pokemon v1.1',
      'Mr. Do.',
      'saves',
      'Mcd001',
    ];
    const suffixes = [
      '.srm',
      '.SRM',
      '_1.mcd',
      '.1.srm',
      '.state',
      '.state.auto',
      '.state1.png',
      '.zip.eeprom',
      ' 3.srm',
      '-1.srm',
      '',
      '.srm.romm-conflict-2026-01-01_00-00-00',
      '.srm.neosync.bak',
      '.A1.bin',
      '.ps2',
    ];
    const ids = ['0100000000010000', '0100000000020000'];
    for (final system in ['snes', 'md', 'switch', 'ps2', 'dc']) {
      final library = [
        for (final (i, stem) in stems.indexed)
          _game(
            '$stem.sfc',
            system: system == 'md' && i.isEven ? 'genesis' : system,
            titleId: system == 'switch' && i < 5 ? ids[i % 2] : null,
          ),
      ];
      final files = [
        for (var i = 0; i < 600; i++)
          [
            random.nextInt(4) == 0 ? 'states' : 'saves',
            for (var d = random.nextInt(4); d > 0; d--)
              ['snes', 'bsnes', 'nes', 'user', ids[0], ids[1]][random.nextInt(
                6,
              )],
            random.nextInt(12) == 0
                ? ['Mcd001.ps2', 'vmu_save_A1.bin', 'main'][random.nextInt(3)]
                : '${stems[random.nextInt(stems.length)]}'
                      '${suffixes[random.nextInt(suffixes.length)]}',
          ].join('/'),
      ];
      var kept = 0;
      for (final game in library) {
        final layout = _layout(
          game: game,
          others: [
            for (final g in library)
              if (!identical(g, game)) g,
          ],
        );
        for (final file in files) {
          final full = identifySave(
            SaveFile(file),
            system: system,
            games: library,
          );
          final wanted = switch (full) {
            GameSaveIdentity(game: final key) => key == game.key,
            SharedCardIdentity() => true,
            _ => false,
          };
          final passed = layout.saveFileOf('/ra/$file');
          if (wanted) {
            kept++;
            expect(passed, isNotNull, reason: '$file of ${game.romFileName}');
          }
          if (passed != null) {
            expect(
              identifySave(passed, system: system, games: library),
              full,
              reason: file,
            );
          }
        }
      }
      expect(kept, greaterThan(100), reason: system);
    }
  });

  // A download must be found again by the next scan, as the same save, and
  // read; and where the emulator writes isn't guessed.
  test('a new save reads back as itself in every sorting, or has no '
      'place', () {
    var placed = 0, none = 0;
    void check(GameSaveLayout layout, SaveIdentity identity, String? folder) {
      final ra = layout.facts.retroArch!;
      final why =
          '$identity core ${ra.savesByCore} content ${ra.savesByContent} '
          '${layout.facts.contentDir} ${ra.savesFolder} ${ra.statesFolder}';
      final path = layout.newSavePath(identity);
      if (folder == null) {
        expect(path, isNull, reason: why);
        none++;
        return;
      }
      expect(path, isNotNull, reason: why);
      expect(p.posix.dirname(path!), folder, reason: why);
      expect(
        layout.folders.any((f) => p.posix.isWithin(f.path, path)),
        isTrue,
        reason: why,
      );
      expect(
        identifySave(
          layout.saveFileOf(path)!,
          system: layout.facts.system,
          games: layout.facts.library,
        ),
        identity,
        reason: why,
      );
      expect(layout.readsOf(path), _reads, reason: '$why: $path');
      placed++;
    }

    final game = _game('Game.sfc');
    const bools = [false, true];
    for (final byCore in bools) {
      for (final byContent in bools) {
        for (final launch in [
          _bsnes,
          _fbneo,
          _unnamed,
          const LaunchNotKnown(),
        ]) {
          final core = launch is LaunchRetroArch ? launch.core : null;
          // A content folder named like the core's own folder too.
          for (final contentDir in [null, 'snes', 'fbneo', 'nes']) {
            for (final (saves, states) in [
              ('/ra/saves', '/ra/states'),
              ('/ra', '/ra'),
              ('/ra', '/ra/states'),
              ('/ra/states/saves', '/ra/states'),
            ]) {
              final layout = _layout(
                game: game,
                launch: launch,
                contentDir: contentDir,
                retroArch: _ra(
                  byCore: byCore,
                  byContent: byContent,
                  statesByCore: !byCore,
                  saves: saves,
                  states: states,
                ),
              );
              String? folder(String root, bool sorted, [String? inside = '']) =>
                  launch is LaunchNotKnown ||
                      sorted && core == null ||
                      byContent && contentDir == null ||
                      inside == null
                  ? null
                  : p.posix.joinAll([
                      root,
                      if (byContent) contentDir!,
                      if (sorted) core!.libraryName,
                      if (inside.isNotEmpty) inside,
                    ]);
              check(layout, _save(game, '.srm'), folder(saves, byCore));
              check(
                layout,
                _save(game, '.fs'),
                folder(
                  saves,
                  byCore,
                  core == null ? null : core.ownFolder ?? '',
                ),
              );
              check(
                layout,
                _save(game, '.nv'),
                folder(
                  saves,
                  byCore,
                  core == null || core.ownFolder != null ? null : '',
                ),
              );
              for (final suffix in ['.state', '.state3', '.state.auto']) {
                check(
                  layout,
                  _save(game, suffix, SaveKind.state),
                  folder(states, !byCore),
                );
              }
            }
          }
        }
      }
    }
    expect(placed, greaterThan(400));
    expect(none, greaterThan(400));
  });

  group('the folder a core makes for its saves (FBNeo)', () {
    final game = _game('mslug.zip', system: 'fbneo', extensions: ['zip']);
    GameSaveLayout fbneo({
      bool byCore = false,
      bool read = true,
      List<KnownSave> known = const [],
      List<String> recorded = const [],
    }) => _layout(
      game: game,
      recorded: recorded,
      launch: _fbneo,
      contentDir: 'fbneo-roms',
      retroArch: _ra(byCore: byCore, read: read),
      known: known,
    );

    test('takes new saves, not states', () {
      expect(
        fbneo().newSavePath(_save(game, '.fs')),
        '/ra/saves/fbneo/mslug.fs',
      );
      expect(
        fbneo(byCore: true).newSavePath(_save(game, '.fs')),
        '/ra/saves/FinalBurn Neo/fbneo/mslug.fs',
      );
      expect(
        fbneo(byCore: true).newSavePath(_save(game, '.state', SaveKind.state)),
        '/ra/states/FinalBurn Neo/mslug.state',
      );
    });

    test('is read; the folder around it is RetroArch\'s own', () {
      final layout = fbneo(byCore: true);
      expect(layout.readsOf('/ra/saves/FinalBurn Neo/fbneo/mslug.fs'), _reads);
      expect(layout.readsOf('/ra/saves/FinalBurn Neo/mslug.srm'), _reads);
      // Where today's RomM sync put it: nothing ever wrote it there.
      expect(
        layout.isInFormerPlace('/ra/saves/FinalBurn Neo/mslug.fs'),
        isTrue,
      );
      expect(
        layout.newSavePath(_save(game, '.srm')),
        '/ra/saves/FinalBurn Neo/mslug.srm',
      );
      // An older sorting's inner folder.
      expect(layout.readsOf('/ra/saves/fbneo/mslug.fs'), _doesNotRead);
      expect(
        layout.readsOf('/ra/states/FinalBurn Neo/fbneo/mslug.state'),
        isNot(_reads),
      );
    });

    test('for a kind whose folder isn\'t known: where a file or a record '
        'shows it, else nowhere', () {
      final nv = _save(game, '.nv');
      const at = '/ra/saves/fbneo/nvram/mslug.nv';
      expect(fbneo().newSavePath(nv), isNull);
      expect(fbneo().readsOf(at), _unknown);
      expect(fbneo().readsOf('/ra/saves/mslug.nv'), _unknown);
      for (final layout in [
        fbneo(known: const [KnownSave(at)]),
        fbneo(recorded: [at]),
      ]) {
        expect(layout.newSavePath(nv), at);
        expect(layout.readsOf(at), _reads);
      }
      // Two places tell nothing.
      final two = fbneo(
        known: const [KnownSave(at), KnownSave('/ra/saves/fbneo/mslug.nv')],
      );
      expect(two.newSavePath(nv), isNull);
      expect(two.readsOf(at), _unknown);
      // A record in an old sorting's folder is no place.
      expect(
        fbneo(recorded: ['/ra/saves/FinalBurn Neo/fbneo/nvram/mslug.nv'])
            .newSavePath(nv),
        isNull,
      );
    });

    test('by suffix, as the table gives them', () {
      final mame = _layout(
        game: game,
        launch: const LaunchRetroArch(
          RetroArchCore(
            'MAME',
            ownFolder: 'mame',
            suffixFolders: {'.nv': 'nvram', '.hi': 'hi'},
          ),
        ),
        retroArch: _ra(),
      );
      expect(
        mame.newSavePath(_save(game, '.nv')),
        '/ra/saves/mame/nvram/mslug.nv',
      );
      expect(
        mame.newSavePath(_save(game, '.hi')),
        '/ra/saves/mame/hi/mslug.hi',
      );
      expect(mame.newSavePath(_save(game, '.cfg')), isNull);
      expect(mame.readsOf('/ra/saves/mame/nvram/mslug.nv'), _reads);
      expect(mame.readsOf('/ra/saves/mame/hi/mslug.nv'), _unknown);
      expect(mame.isInFormerPlace('/ra/saves/mslug.nv'), isTrue);
    });
  });

  group('RetroArch\'s settings not read', () {
    const root = '/ra/saves/Game.srm';
    const sub = '/ra/saves/snes/Game.srm';
    List<EmulatorReads> of(
      KnownSave a,
      KnownSave b, {
      bool complete = true,
      LaunchEmulator launch = _bsnes,
    }) {
      final layout = _layout(
        launch: launch,
        retroArch: _ra(read: false),
        known: [a, b],
        knownComplete: complete,
      );
      return [layout.readsOf(root), layout.readsOf(sub)];
    }

    test('the newest copy is the save', () {
      for (final since in [SinceRecord.noRecord, SinceRecord.unchanged]) {
        expect(
          of(
            const KnownSave(root, modifiedMs: 100000),
            KnownSave(sub, modifiedMs: 50000, sinceRecord: since),
          ),
          [_reads, _doesNotRead],
        );
        expect(
          of(
            KnownSave(root, modifiedMs: 50000, sinceRecord: since),
            const KnownSave(sub, modifiedMs: 100000),
          ),
          [_doesNotRead, _reads],
        );
      }
    });

    test('unless the older one changed since its sync, or that can\'t be '
        'told', () {
      for (final since in [SinceRecord.changed, SinceRecord.unknown]) {
        expect(
          of(
            KnownSave(root, modifiedMs: 50000, sinceRecord: since),
            const KnownSave(sub, modifiedMs: 100000),
          ),
          [_unknown, _unknown],
        );
      }
      // The newest one's own changes don't matter.
      expect(
        of(
          const KnownSave(root, modifiedMs: 50000),
          const KnownSave(
            sub,
            modifiedMs: 100000,
            sinceRecord: SinceRecord.changed,
          ),
        ),
        [_doesNotRead, _reads],
      );
    });

    test('nor when their times are too close, or not known', () {
      const both = [_unknown, _unknown];
      expect(
        of(
          const KnownSave(root, modifiedMs: 50000),
          const KnownSave(sub, modifiedMs: 52000),
        ),
        both,
      );
      expect(
        of(const KnownSave(root), const KnownSave(sub, modifiedMs: 1)),
        both,
      );
    });

    test('a folder that couldn\'t be looked in leaves it unknown', () {
      expect(
        of(
          const KnownSave(root, modifiedMs: 100000),
          const KnownSave(sub, modifiedMs: 50000),
          complete: false,
        ),
        [_unknown, _unknown],
      );
    });

    test('a new save has a place beside a folder that couldn\'t be looked '
        'in, and it is read', () {
      final layout = _layout(
        retroArch: _ra(read: false, savesInUse: {''}),
        knownComplete: false,
      );
      final path = layout.newSavePath(_save(_game('Game.sfc'), '.srm'));
      expect(path, root);
      expect(layout.readsOf(path!), _reads);
    });

    test('while the copies can\'t be told apart, a new one has no place', () {
      final layout = _layout(
        retroArch: _ra(read: false, savesInUse: {'bsnes'}),
        known: const [
          KnownSave(root, modifiedMs: 1),
          KnownSave(sub, modifiedMs: 1),
        ],
      );
      expect(layout.readsOf('/ra/saves/bsnes/Game.srm'), _unknown);
      expect(layout.newSavePath(_save(_game('Game.sfc'), '.srm')), isNull);
    });

    test('a launch emulator that can\'t be told: nothing is said to be '
        'read', () {
      expect(
        of(
          const KnownSave(root, modifiedMs: 100000),
          const KnownSave(sub, modifiedMs: 50000),
          launch: const LaunchNotKnown(),
        ),
        [_unknown, _doesNotRead],
      );
    });

    test('with no name for the core, any of the system\'s cores\' folders may '
        'be its', () {
      const own = '/ra/saves/Snes9x/Game.srm';
      final layout = _layout(
        launch: _unnamed,
        retroArch: _ra(read: false),
        known: const [
          KnownSave(root, modifiedMs: 1),
          KnownSave(own, modifiedMs: 100000),
        ],
      );
      expect(layout.readsOf(root), _doesNotRead);
      expect(layout.readsOf(own), _reads);
    });

    test('a new save goes where the disk shows RetroArch puts them', () {
      String? place(
        Set<String> inUse, {
        List<String> known = const [],
        LaunchEmulator launch = _bsnes,
      }) => _layout(
        launch: launch,
        retroArch: _ra(read: false, savesInUse: inUse),
        known: [for (final path in known) KnownSave(path)],
      ).newSavePath(_save(_game('Game.sfc'), '.srm'));
      // Nothing there; or folders of a sorting, with none for this core.
      expect(place({}), isNull);
      for (final folder in ['Snes9x', 'Gambatte', 'nes', 'snes']) {
        expect(place({'', folder}), isNull, reason: folder);
      }
      // Files in the folder itself, whatever else a core made there.
      expect(place({''}), root);
      expect(place({'', 'PSP'}), root);
      expect(place({'', 'bsnes'}), '/ra/saves/bsnes/Game.srm');
      expect(
        place({'bsnes', 'snes', 'snes/bsnes'}),
        '/ra/saves/snes/bsnes/Game.srm',
      );
      expect(place({'bsnes'}, launch: _unnamed), isNull);
      // The game's own files, unless other games' say otherwise.
      expect(place({'snes'}, known: ['/ra/saves/snes/Game.rtc']), sub);
      expect(
        place({'bsnes', 'snes'}, known: ['/ra/saves/snes/Game.rtc']),
        isNull,
      );
      expect(place({'Snes9x'}, known: ['/ra/saves/Snes9x/Game.rtc']), isNull);
      expect(
        place(
          {'Snes9x'},
          known: ['/ra/saves/Snes9x/Game.rtc'],
          launch: _unnamed,
        ),
        '/ra/saves/Snes9x/Game.srm',
      );
    });

    test('a record is no proof of where RetroArch puts them', () {
      final srm = _save(_game('Game.sfc'), '.srm');
      for (final recorded in [root, sub, '/ra/saves/bsnes/Game.srm']) {
        for (final launch in [_bsnes, _unnamed]) {
          final layout = _layout(
            launch: launch,
            retroArch: _ra(read: false),
            recorded: [recorded],
          );
          expect(layout.newSavePath(srm), isNull, reason: recorded);
        }
      }
      // It says how the name was spelt, all the same.
      expect(
        _layout(
          platform: SavePathPlatform.android,
          retroArch: _ra(read: false, savesInUse: {'bsnes'}),
          recorded: ['/ra/saves/GAME.srm'],
        ).newSavePath(srm),
        '/ra/saves/bsnes/GAME.srm',
      );
    });

    test('but it is of the folder inside a core\'s own, in the one RetroArch '
        'is seen to use', () {
      final game = _game('mslug.zip', system: 'fbneo', extensions: ['zip']);
      const inRoot = '/ra/saves/fbneo/nvram/mslug.nv';
      const sorted = '/ra/saves/FinalBurn Neo/fbneo/nvram/mslug.nv';
      for (final (inUse, recorded, expected) in [
        ({''}, inRoot, inRoot),
        ({'FinalBurn Neo'}, sorted, sorted),
        ({'FinalBurn Neo'}, inRoot, isNull),
        (<String>{}, inRoot, isNull),
        (<String>{}, sorted, isNull),
      ]) {
        expect(
          _layout(
            game: game,
            launch: _fbneo,
            retroArch: _ra(read: false, savesInUse: inUse),
            recorded: [recorded],
          ).newSavePath(_save(game, '.nv')),
          expected,
          reason: '$inUse $recorded',
        );
      }
    });

    test('a file in the folder itself that may be our download shows '
        'nothing', () {
      const rtc = '/ra/saves/Game.rtc';
      for (final (since, inUse, expected) in [
        (SinceRecord.unchanged, <String>{}, isNull),
        (SinceRecord.unchanged, {'bsnes'}, '/ra/saves/bsnes/Game.srm'),
        (SinceRecord.changed, <String>{}, root),
        (SinceRecord.changed, {'bsnes'}, isNull),
        (SinceRecord.noRecord, <String>{}, root),
      ]) {
        final layout = _layout(
          retroArch: _ra(read: false, savesInUse: inUse),
          known: [KnownSave(rtc, sinceRecord: since)],
        );
        expect(
          layout.newSavePath(_save(_game('Game.sfc'), '.srm')),
          expected,
          reason: '${since.name} $inUse',
        );
        // The lone copy is still the save.
        expect(layout.readsOf(rtc), _reads);
      }
    });

    test('for one kind alone: the other goes by its own', () {
      final game = _game('Game.sfc');
      final srm = _save(game, '.srm');
      final state = _save(game, '.state', SaveKind.state);
      final noSaves = _layout(retroArch: _ra(read: false, statesRead: true));
      expect(noSaves.newSavePath(srm), isNull);
      expect(noSaves.newSavePath(state), '/ra/states/Game.state');
      expect(noSaves.readsOf('/ra/saves/bsnes/Game.srm'), _reads);
      expect(noSaves.readsOf('/ra/states/bsnes/Game.state'), _doesNotRead);
      final noStates = _layout(retroArch: _ra(statesRead: false));
      expect(noStates.newSavePath(srm), root);
      expect(noStates.newSavePath(state), isNull);
      expect(noStates.readsOf('/ra/states/bsnes/Game.state'), _reads);
    });

    test('a save and a state, or two saves, are not each other\'s copies', () {
      final layout = _layout(
        retroArch: _ra(read: false),
        known: const [
          KnownSave(root, modifiedMs: 1),
          KnownSave('/ra/states/snes/Game.srm', modifiedMs: 100000),
          KnownSave('/ra/saves/snes/Game.rtc', modifiedMs: 100000),
        ],
      );
      expect(layout.readsOf(root), _reads);
      expect(layout.readsOf('/ra/saves/snes/Game.rtc'), _reads);
    });
  });

  group('core sorting read', () {
    GameSaveLayout with_(List<String> paths, {bool complete = true}) => _layout(
      retroArch: _ra(byCore: true),
      known: [for (final path in paths) KnownSave(path)],
      knownComplete: complete,
    );
    const launch = '/ra/saves/bsnes/Game.srm';
    const own = '/ra/saves/Snes9x/Game.srm';
    const renamed = '/ra/saves/bsnes (new)/Game.srm';

    test('the launch core\'s copy is read; another core\'s only where it is '
        'the one there is', () {
      expect(with_([launch, own]).readsOf(launch), _reads);
      expect(with_([launch, own]).readsOf(own), _unknown);
      expect(with_([own]).readsOf(own), _reads);
      expect(with_([renamed]).readsOf(renamed), _reads);
      expect(with_([own, renamed]).readsOf(own), _unknown);
      expect(with_([own], complete: false).readsOf(own), _unknown);
    });

    test('two saves alone in two other cores\' folders are each the save', () {
      final layout = with_(['/ra/saves/Snes9x/Game.rtc', renamed]);
      expect(layout.readsOf('/ra/saves/Snes9x/Game.rtc'), _reads);
      expect(layout.readsOf(renamed), _reads);
    });

    test('a new save goes to the launch core\'s folder, whatever others the '
        'game\'s files are in', () {
      expect(
        with_([own]).newSavePath(_save(_game('Game.sfc'), '.rtc')),
        '/ra/saves/bsnes/Game.rtc',
      );
      // Its own old file, too, or the record of it.
      final srm = _save(_game('Game.sfc'), '.srm');
      expect(with_([own]).newSavePath(srm), launch);
      expect(
        _layout(retroArch: _ra(byCore: true), recorded: [own]).newSavePath(srm),
        launch,
      );
    });
  });

  group('core sorting read, the core\'s name not known', () {
    final srm = _save(_game('Game.sfc'), '.srm');
    GameSaveLayout unnamed({
      List<String> known = const [],
      List<String> recorded = const [],
      bool byContent = false,
      bool complete = true,
    }) => _layout(
      launch: _unnamed,
      retroArch: _ra(byCore: true, byContent: byContent),
      known: [for (final path in known) KnownSave(path)],
      knownComplete: complete,
      recorded: recorded,
    );
    const own = '/ra/saves/Snes9x/Game.srm';
    const rtc = '/ra/saves/Snes9x/Game.rtc';
    const other = '/ra/saves/Other/Game.srm';

    test('a new save has no place, and the root isn\'t read', () {
      expect(unnamed().newSavePath(srm), isNull);
      expect(unnamed(byContent: true).newSavePath(srm), isNull);
      expect(unnamed().readsOf('/ra/saves/Game.srm'), _doesNotRead);
    });

    test('unless the game\'s own files, or records, show the folder', () {
      for (final layout in [
        unnamed(known: [rtc]),
        unnamed(recorded: [rtc]),
        unnamed(recorded: [own]),
      ]) {
        expect(layout.newSavePath(srm), own);
        expect(layout.readsOf(own), _reads);
        expect(layout.readsOf(other), _unknown);
      }
      // Its own file, though another save of the game is elsewhere.
      expect(unnamed(known: [rtc, other]).newSavePath(srm), other);
      expect(
        unnamed(known: [rtc, '/ra/saves/Other/Game.sav']).newSavePath(srm),
        isNull,
      );
      expect(unnamed(known: [rtc], complete: false).newSavePath(srm), isNull);
      // A state, or a folder no core's file is in, shows nothing.
      expect(
        unnamed(known: ['/ra/states/Snes9x/Game.state', '/ra/saves/Game.rtc'])
            .newSavePath(srm),
        isNull,
      );
    });

    test('a copy is unknown, or read when it is the only one', () {
      expect(unnamed(known: [own]).readsOf(own), _reads);
      final two = unnamed(known: [own, other]);
      expect([two.readsOf(own), two.readsOf(other)], [_unknown, _unknown]);
    });

    test('unsorted, only RetroArch\'s own saves have a sure place', () {
      final layout = _layout(launch: _unnamed);
      expect(layout.newSavePath(srm), '/ra/saves/Game.srm');
      final game = _game('Game.sfc');
      expect(layout.newSavePath(_save(game, '.sav')), isNull);
      expect(
        layout.newSavePath(_save(game, '.state', SaveKind.state)),
        '/ra/states/Game.state',
      );
    });
  });

  // A copy where only an old download or an older core would have put it
  // counts when something has written it since.
  group('a copy in a former place', () {
    for (final (name, launch, path, at) in [
      (
        'under a wrong name of ours',
        const LaunchRetroArch(RetroArchCore('PCSX-ReARMed')),
        '/ra/saves/PCSX ReARMed/Game.srm',
        '/ra/saves/PCSX-ReARMed/Game.srm',
      ),
      (
        'beside the folder the core keeps it in',
        _fbneo,
        '/ra/saves/FinalBurn Neo/Game.fs',
        '/ra/saves/FinalBurn Neo/fbneo/Game.fs',
      ),
      (
        'under a name the core had',
        const LaunchRetroArch(
          RetroArchCore('DOSBox-X', olderNames: ['DOSBox']),
        ),
        '/ra/saves/DOSBox/Game.srm',
        '/ra/saves/DOSBox-X/Game.srm',
      ),
    ]) {
      GameSaveLayout with_(List<KnownSave> known) =>
          _layout(launch: launch, retroArch: _ra(byCore: true), known: known);
      final identity = _save(_game('Game.sfc'), p.posix.extension(path));

      test('$name: not read when unchanged since its sync, else unknown', () {
        for (final (since, reads) in [
          (SinceRecord.unchanged, _doesNotRead),
          (SinceRecord.changed, _unknown),
          (SinceRecord.noRecord, _unknown),
          (SinceRecord.unknown, _unknown),
        ]) {
          final layout = with_([KnownSave(path, sinceRecord: since)]);
          expect(layout.isInFormerPlace(path), isTrue);
          expect(layout.readsOf(path), reads, reason: since.name);
          // A new one goes to the real place all the same.
          expect(layout.newSavePath(identity), at, reason: since.name);
        }
        // One the gatherer didn't see.
        expect(with_([]).readsOf(path), _unknown);
      });

      test('$name: not read beside one RetroArch reads, changed or not', () {
        final layout = with_([
          KnownSave(path, sinceRecord: SinceRecord.changed),
          KnownSave(at),
        ]);
        expect(layout.readsOf(path), _doesNotRead);
        expect(layout.readsOf(at), _reads);
        expect(layout.isInFormerPlace(at), isFalse);
        // Unless that one is as the app left it: then the other, written
        // since, is the save. Not one written before it: that is progress
        // from before what the app put there.
        for (final (written, left, expected, hasPlace) in [
          (3000, 2000, [_reads, _doesNotRead], false),
          (2000, 2000, [_doesNotRead, _reads], true),
          (1000, 2000, [_doesNotRead, _reads], true),
          (null, 2000, [_unknown, _unknown], false),
          (3000, null, [_unknown, _unknown], false),
        ]) {
          final live = with_([
            KnownSave(
              path,
              sinceRecord: SinceRecord.changed,
              modifiedMs: written,
            ),
            KnownSave(at, sinceRecord: SinceRecord.unchanged, modifiedMs: left),
          ]);
          expect(
            [live.readsOf(path), live.readsOf(at)],
            expected,
            reason: '$written $left',
          );
          expect(live.newSavePath(identity), hasPlace ? at : isNull);
        }
        for (final since in [SinceRecord.noRecord, SinceRecord.unknown]) {
          final layout = with_([
            KnownSave(path, sinceRecord: since),
            KnownSave(at, sinceRecord: SinceRecord.unchanged),
          ]);
          expect(
            [layout.readsOf(path), layout.readsOf(at)],
            [_doesNotRead, _reads],
            reason: since.name,
          );
        }
        // Another save's copy there says nothing.
        expect(
          with_([
            KnownSave(path, sinceRecord: SinceRecord.changed),
            KnownSave(p.posix.setExtension(at, '.other')),
          ]).readsOf(path),
          _unknown,
        );
      });
    }

    test('beside a copy in another core\'s folder: that tells nothing', () {
      const path = '/ra/saves/PCSX ReARMed/Game.srm';
      final layout = _layout(
        retroArch: _ra(byCore: true),
        known: const [
          KnownSave(path, sinceRecord: SinceRecord.changed),
          KnownSave('/ra/saves/Some Core/Game.srm'),
        ],
      );
      expect(layout.readsOf(path), _unknown);
    });

    test('and another written since: neither is told to be the save', () {
      const read = '/ra/saves/bsnes/Game.srm';
      const both = [
        '/ra/saves/PCSX ReARMed/Game.srm',
        '/ra/saves/FBNeo/Game.srm',
      ];
      final layout = _layout(
        retroArch: _ra(byCore: true),
        known: [
          for (final path in both)
            KnownSave(path, sinceRecord: SinceRecord.changed, modifiedMs: 2000),
          const KnownSave(
            read,
            sinceRecord: SinceRecord.unchanged,
            modifiedMs: 1000,
          ),
        ],
      );
      expect(
        [for (final path in both) layout.readsOf(path)],
        [_unknown, _unknown],
      );
      expect(layout.readsOf(read), _doesNotRead);
    });

    test('never synced, beside one written since: not read', () {
      const never = '/ra/saves/FBNeo/Game.srm';
      const written = '/ra/saves/PCSX ReARMed/Game.srm';
      final layout = _layout(
        retroArch: _ra(byCore: true),
        known: [
          const KnownSave(never),
          const KnownSave(
            written,
            sinceRecord: SinceRecord.changed,
            modifiedMs: 2000,
          ),
          const KnownSave(
            '/ra/saves/bsnes/Game.srm',
            sinceRecord: SinceRecord.unchanged,
            modifiedMs: 1000,
          ),
        ],
      );
      expect(layout.readsOf(never), _doesNotRead);
      expect(layout.readsOf(written), _reads);
    });

    test('recorded there: no place among those the save was in', () {
      const sub = '/ra/saves/Snes9x/Game.srm';
      expect(
        _layout(
          launch: _unnamed,
          retroArch: _ra(byCore: true),
          recorded: ['/ra/saves/PCSX ReARMed/Game.srm', sub],
        ).newSavePath(_save(_game('Game.sfc'), '.srm')),
        sub,
      );
    });

    test('is no new place, for a file or a record there', () {
      const path = '/ra/saves/PCSX ReARMed/Game.srm';
      for (final layout in [
        _layout(
          launch: _unnamed,
          retroArch: _ra(byCore: true),
          recorded: [path],
        ),
        _layout(
          launch: _unnamed,
          retroArch: _ra(byCore: true),
          known: const [KnownSave(path)],
        ),
      ]) {
        expect(layout.newSavePath(_save(_game('Game.sfc'), '.srm')), isNull);
      }
    });
  });

  test('folders our own wrong names made are not read, once the core\'s '
      'name is known', () {
    for (final (read, byCore) in [
      (true, true),
      (true, false),
      (false, false),
    ]) {
      for (final platform in [
        SavePathPlatform.linux,
        SavePathPlatform.android,
      ]) {
        final layout = _layout(
          launch: const LaunchRetroArch(RetroArchCore('PicoDrive')),
          platform: platform,
          retroArch: _ra(read: read, byCore: byCore),
          known: _untouched([
            '/ra/saves/PCSX ReARMed/Game.srm',
            if (platform == SavePathPlatform.linux)
              '/ra/saves/Picodrive/Game.srm',
          ]),
        );
        expect(layout.readsOf('/ra/saves/PCSX ReARMed/Game.srm'), _doesNotRead);
        // One folder with the core's own where letter case doesn't count.
        expect(
          layout.readsOf('/ra/saves/Picodrive/Game.srm'),
          platform == SavePathPlatform.android && (byCore || !read)
              ? _reads
              : _doesNotRead,
          reason: '$platform $read $byCore',
        );
      }
    }
  });

  test('nor the ones with the build in their name, nor MAME/MESS\'s inner '
      'one', () {
    for (final retroArch in [
      _ra(),
      _ra(byCore: true),
      _ra(read: false),
      _ra(elsewhere: true),
    ]) {
      for (final folder in ['Snes9x (64-bit)', 'MAME/MESS', 'snes/FBNeo']) {
        final layout = _layout(
          retroArch: retroArch,
          known: _untouched(['/ra/saves/$folder/Game.srm']),
        );
        expect(
          layout.readsOf('/ra/saves/$folder/Game.srm'),
          _doesNotRead,
          reason: folder,
        );
      }
    }
  });

  // Where letter case doesn't count, a ROM folder can have one of our wrong
  // names.
  test('a content folder of such a name is the game\'s own', () {
    GameSaveLayout gw(RetroArchSaves retroArch) => _layout(
      launch: const LaunchRetroArch(RetroArchCore('Game & Watch')),
      contentDir: 'gw',
      platform: SavePathPlatform.android,
      retroArch: retroArch,
    );
    const path = '/ra/saves/gw/Game.srm';
    expect(gw(_ra(byContent: true)).readsOf(path), _reads);
    expect(gw(_ra(read: false)).readsOf(path), _reads);
    expect(gw(_ra(byCore: true)).readsOf(path), _doesNotRead);
  });

  // Where letter case doesn't count, FBNeo's own folder is called what our
  // wrong name for it was.
  test('a folder a core makes itself is not taken for a wrong name', () {
    for (final launch in [_fbneo, _unnamed]) {
      for (final retroArch in [_ra(), _ra(read: false), _ra(byContent: true)]) {
        final layout = _layout(
          launch: launch,
          platform: SavePathPlatform.android,
          retroArch: retroArch,
        );
        final reads = launch == _fbneo ? _reads : isNot(_doesNotRead);
        if (!retroArch.savesByContent) {
          expect(layout.readsOf('/ra/saves/fbneo/Game.fs'), reads);
          // RetroArch's own there may be an old download of ours.
          expect(
            layout.isInFormerPlace('/ra/saves/FBNeo/Game.srm'),
            launch == _unnamed,
          );
        }
        if (retroArch.savesByContent || !retroArch.savesSortingRead) {
          expect(layout.readsOf('/ra/saves/snes/fbneo/Game.fs'), reads);
          // Whatever is in it.
          expect(
            layout.readsOf('/ra/saves/snes/fbneo/Game.srm'),
            isNot(_doesNotRead),
          );
        }
      }
    }
  });

  test('a core with no name is never sorted', () {
    final game = _game('Game.sfc');
    for (final retroArch in [
      _ra(byCore: true, byContent: true),
      _ra(read: false, savesInUse: {'PUAE'}),
    ]) {
      final layout = _layout(
        launch: const LaunchRetroArch(RetroArchCore('')),
        retroArch: retroArch,
      );
      expect(layout.newSavePath(_save(game, '.srm')), '/ra/saves/Game.srm');
      expect(
        layout.newSavePath(_save(game, '.state', SaveKind.state)),
        '/ra/states/Game.state',
      );
      expect(layout.readsOf('/ra/saves/Game.srm'), _reads);
      expect(layout.readsOf('/ra/saves/snes/Game.srm'), _doesNotRead);
    }
    // What says they are elsewhere still does.
    expect(
      _layout(
        launch: const LaunchRetroArch(RetroArchCore('')),
        retroArch: _ra(elsewhere: true),
      ).newSavePath(_save(game, '.srm')),
      isNull,
    );
  });

  group('a core renamed lately', () {
    const dosbox = LaunchRetroArch(
      RetroArchCore('DOSBox-X', olderNames: ['DOSBox', 'Box']),
    );
    const now = '/ra/saves/DOSBox-X/Game.srm';
    const then = '/ra/saves/DOSBox/Game.srm';
    final srm = _save(_game('Game.sfc'), '.srm');

    test('with its older folder in use: that one', () {
      for (final read in [true, false]) {
        final layout = _layout(
          launch: dosbox,
          retroArch: _ra(
            read: read,
            byCore: true,
            savesInUse: {'DOSBox'},
            older: {'DOSBox'},
          ),
        );
        expect(layout.newSavePath(srm), then);
        expect(layout.readsOf(then), _reads);
        expect(layout.isInFormerPlace(now), isTrue);
        expect(layout.isInFormerPlace('/ra/saves/Box/Game.srm'), isTrue);
      }
    });

    test('else the present one', () {
      final layout = _layout(launch: dosbox, retroArch: _ra(byCore: true));
      expect(layout.newSavePath(srm), now);
      expect(layout.readsOf(now), _reads);
      expect(layout.isInFormerPlace(then), isTrue);
    });

    test('told for the content folder and the root apart', () {
      const inContent = '/ra/saves/snes/DOSBox/Game.srm';
      for (final (older, expected) in [
        ('snes/DOSBox', inContent),
        ('DOSBox', '/ra/saves/snes/DOSBox-X/Game.srm'),
        ('nes/DOSBox', '/ra/saves/snes/DOSBox-X/Game.srm'),
      ]) {
        final layout = _layout(
          launch: dosbox,
          retroArch: _ra(byCore: true, byContent: true, older: {older}),
        );
        expect(layout.newSavePath(srm), expected, reason: older);
      }
      expect(
        _layout(
          launch: dosbox,
          retroArch: _ra(
            read: false,
            savesInUse: {'snes', 'snes/DOSBox'},
            older: {'snes/DOSBox'},
          ),
        ).newSavePath(srm),
        inContent,
      );
    });
  });

  group('saves kept elsewhere, by an override or beside the content', () {
    final srm = _save(_game('Game.sfc'), '.srm');
    GameSaveLayout moved({
      List<String> known = const [],
      List<String> recorded = const [],
    }) => _layout(
      retroArch: _ra(elsewhere: true),
      known: [for (final path in known) KnownSave(path)],
      recorded: recorded,
    );
    const root = '/ra/saves/Game.srm';
    const sub = '/ra/saves/snes/Game.srm';

    test('no new place, and no folder is told read or left over', () {
      expect(moved().newSavePath(srm), isNull);
      expect(moved().readsOf(root), _unknown);
      expect(moved().readsOf(sub), _unknown);
      expect(moved().readsOf('/ra/saves/nes/Game.srm'), _doesNotRead);
      expect(moved(known: ['/ra/saves/Game.rtc']).newSavePath(srm), isNull);
    });

    test('but where its one file is; a record is no proof', () {
      for (final layout in [
        moved(known: [sub]),
        moved(known: [sub], recorded: [root]),
      ]) {
        expect(layout.newSavePath(srm), sub);
        expect(layout.readsOf(sub), _reads);
      }
      expect(moved(recorded: [sub]).newSavePath(srm), isNull);
      expect(moved(recorded: [sub]).readsOf(sub), _unknown);
      // Another system's folder is none of its places.
      expect(
        moved(known: ['/ra/saves/nes/Game.srm', sub]).newSavePath(srm),
        sub,
      );
      // Under the name the emulator writes now.
      expect(moved(known: ['/ra/saves/snes/GAME.srm']).newSavePath(srm), sub);
      expect(moved(known: [root, sub]).newSavePath(srm), isNull);
    });

    test('nor is a file in the folder itself that may be our download', () {
      for (final (since, place, reads) in [
        (SinceRecord.unchanged, isNull, _unknown),
        (SinceRecord.changed, root, _reads),
        (SinceRecord.noRecord, root, _reads),
      ]) {
        final layout = _layout(
          retroArch: _ra(elsewhere: true),
          known: [KnownSave(root, sinceRecord: since)],
        );
        expect(layout.newSavePath(srm), place, reason: since.name);
        expect(layout.readsOf(root), reads, reason: since.name);
      }
    });

    test('an override\'s folder is not another system\'s, others stay', () {
      GameSaveLayout to(
        Set<String> folders, {
        List<String> known = const [],
        SavePathPlatform platform = SavePathPlatform.linux,
      }) => _layout(
        platform: platform,
        retroArch: _ra(elsewhere: true, movedTo: folders),
        known: [for (final path in known) KnownSave(path)],
      );
      final gb = to({'/ra/saves/gb'});
      for (final (folder, reads) in [
        ('gb', _unknown),
        ('gb/snes', _unknown),
        ('gb/bsnes', _unknown),
        ('gb/snes/bsnes', _unknown),
        ('gb/nes', _doesNotRead),
        ('gb/snes/nes', _doesNotRead),
        ('nes', _doesNotRead),
        ('snes/gb', _doesNotRead),
        ('GB', _doesNotRead),
        ('snes', _unknown),
      ]) {
        expect(gb.readsOf('/ra/saves/$folder/Game.srm'), reads, reason: folder);
      }
      // With no folder named, or another one, it is another system's.
      for (final folders in [
        <String>{},
        {'/ra/saves'},
        {'/x/gb'},
      ]) {
        expect(
          to(folders).readsOf('/ra/saves/gb/Game.srm'),
          _doesNotRead,
          reason: '$folders',
        );
      }
      // Spelt otherwise, where that is one folder.
      expect(
        to({
          '/ra/saves/gb',
        }, platform: SavePathPlatform.macos).readsOf('/ra/saves/GB/Game.srm'),
        _unknown,
      );
      // Its one file there is the save; a leftover beside it tells nothing.
      const at = '/ra/saves/gb/Game.srm';
      expect(to({'/ra/saves/gb'}, known: [at]).readsOf(at), _reads);
      expect(to({'/ra/saves/gb'}, known: [at]).newSavePath(srm), at);
      final both = to({'/ra/saves/gb'}, known: [at, root]);
      expect([both.readsOf(at), both.readsOf(root)], [_unknown, _unknown]);
      // The longer of two, one in the other.
      expect(
        to({'/ra/saves/gb', '/ra/saves/gb/nes'})
            .readsOf('/ra/saves/gb/nes/Game.srm'),
        _unknown,
      );
    });

    test('a copy an override left behind is not read, unless something has '
        'written it since', () {
      const at = '/ra/saves/gb/Game.srm';
      List<EmulatorReads> of(
        SinceRecord since, {
        String left = root,
        SinceRecord there = SinceRecord.changed,
        String place = at,
        Set<String> movedTo = const {'/ra/saves/gb'},
      }) {
        final layout = _layout(
          retroArch: _ra(elsewhere: true, movedTo: movedTo),
          known: [
            KnownSave(left, sinceRecord: since),
            KnownSave(place, sinceRecord: there),
          ],
        );
        if (place == at) {
          expect(
            layout.newSavePath(srm),
            layout.readsOf(at) == _reads ? at : isNull,
          );
        }
        return [layout.readsOf(left), layout.readsOf(place)];
      }

      for (final left in [root, sub, '/ra/saves/mine/Game.srm']) {
        for (final there in SinceRecord.values) {
          expect(of(SinceRecord.unchanged, left: left, there: there), [
            _doesNotRead,
            _reads,
          ], reason: '$left ${there.name}');
        }
        for (final since in [
          SinceRecord.changed,
          SinceRecord.noRecord,
          SinceRecord.unknown,
        ]) {
          expect(of(since, left: left), [
            _unknown,
            _unknown,
          ], reason: '$left ${since.name}');
        }
      }
      // Both inside, or no save there, or another's, or no folder named.
      const both = [_unknown, _unknown];
      expect(
        of(SinceRecord.unchanged, left: '/ra/saves/gb/snes/Game.srm'),
        both,
      );
      expect(of(SinceRecord.unchanged, place: '/ra/saves/mine/Game.srm'), both);
      expect(of(SinceRecord.unchanged, movedTo: {}).first, _unknown);
      expect(
        of(SinceRecord.unchanged, place: '/ra/saves/gb/Game.rtc').first,
        _unknown,
      );
      expect(
        of(SinceRecord.unchanged, place: '/ra/saves/gb/nes/Game.srm').first,
        _unknown,
      );
    });

    test('an override counts though the sorting isn\'t known', () {
      final layout = _layout(
        retroArch: _ra(read: false, elsewhere: true, savesInUse: {''}),
      );
      expect(layout.newSavePath(srm), isNull);
      expect(layout.readsOf(root), _unknown);
    });
  });

  test('content sorting with no content folder tells nothing', () {
    final layout = _layout(contentDir: null, retroArch: _ra(byContent: true));
    expect(layout.newSavePath(_save(_game('Game.sfc'), '.srm')), isNull);
    expect(layout.readsOf('/ra/saves/Game.srm'), _unknown);
    expect(layout.readsOf('/ra/saves/snes/Game.srm'), _unknown);
    expect(layout.readsOf('/ra/saves/nes/Game.srm'), _doesNotRead);
  });

  test('an old sorting\'s copy, and another system\'s, are not read', () {
    for (final (retroArch, folder, reads) in [
      (_ra(), 'snes', _doesNotRead),
      (_ra(), 'bsnes', _doesNotRead),
      (_ra(), 'Snes9x', _doesNotRead),
      (_ra(), 'snes/bsnes', _doesNotRead),
      (_ra(), 'nes', _doesNotRead),
      (_ra(), 'GB/deep/er', _doesNotRead),
      (_ra(), 'Gambatte', _doesNotRead),
      (_ra(), 'mine', _unknown),
      (_ra(), 'snes/mine', _unknown),
      (_ra(byCore: true), '', _doesNotRead),
      (_ra(byCore: true), 'snes', _doesNotRead),
      (_ra(byCore: true), 'snes/bsnes', _doesNotRead),
      (_ra(byCore: true), 'mine', _unknown),
      (_ra(byCore: true), 'bsnes', _reads),
      (_ra(byContent: true), '', _doesNotRead),
      (_ra(byContent: true), 'mine', _doesNotRead),
      (_ra(byContent: true), 'snes', _reads),
      (_ra(byContent: true), 'snes/bsnes', _doesNotRead),
      (_ra(byContent: true), 'snes/mine', _unknown),
      (_ra(byCore: true, byContent: true), 'snes', _doesNotRead),
      (_ra(byCore: true, byContent: true), 'bsnes', _doesNotRead),
      (_ra(byCore: true, byContent: true), 'snes/Gambatte', _doesNotRead),
      (_ra(byCore: true, byContent: true), 'snes/bsnes', _reads),
      (_ra(read: false), 'snes/bsnes', _reads),
      (_ra(read: false), 'bsnes', _reads),
      (_ra(read: false), 'nes', _doesNotRead),
      (_ra(read: false), 'snes/Gambatte', _doesNotRead),
      (_ra(read: false), 'Snes9x', _unknown),
    ]) {
      final path = [
        '/ra/saves',
        if (folder != '') folder,
        'Game.srm',
      ].join('/');
      final layout = _layout(retroArch: retroArch);
      expect(layout.saveFileOf(path), isNotNull, reason: path);
      expect(
        layout.readsOf(path),
        reads,
        reason:
            '$folder, read ${retroArch.savesSortingRead}, core '
            '${retroArch.savesByCore}, content ${retroArch.savesByContent}',
      );
    }
  });

  test('saves and states follow their own settings', () {
    final layout = _layout(
      retroArch: _ra(statesByCore: true, statesByContent: false),
    );
    expect(layout.readsOf('/ra/saves/Game.srm'), _reads);
    expect(layout.readsOf('/ra/states/Game.state'), _doesNotRead);
    expect(layout.readsOf('/ra/states/bsnes/Game.state'), _reads);
  });

  group('one folder for saves and states', () {
    test('tells them apart by name', () {
      final layout = _layout(
        retroArch: _ra(saves: '/ra', states: '/ra'),
      );
      expect(layout.folders, hasLength(1));
      expect(layout.saveFileOf('/ra/Game.srm')!.kind, SaveKind.save);
      for (final name in ['Game.state', 'Game.state12', 'Game.STATE.auto']) {
        expect(layout.saveFileOf('/ra/$name')!.kind, SaveKind.state);
      }
    });

    test('one inside the other: the innermost has the file', () {
      final layout = _layout(
        retroArch: _ra(saves: '/ra', states: '/ra/states'),
      );
      expect(layout.saveFileOf('/ra/states/Game.srm')!.kind, SaveKind.state);
      expect(layout.saveFileOf('/ra/Game.srm')!.kind, SaveKind.save);
    });
  });

  group('the folders', () {
    List<(String, bool)> shown(GameSaveLayout layout) => [
      for (final f in layout.folders) (f.path, f.recursive),
    ];

    test('are normalised, each once', () {
      expect(
        shown(
          _layout(
            retroArch: _ra(saves: '/ra/./saves/', states: '/ra/x/../saves'),
          ),
        ),
        [('/ra/saves', true)],
      );
    });

    test('Android\'s names of one storage are one folder', () {
      expect(
        shown(
          _layout(
            platform: SavePathPlatform.android,
            retroArch: _ra(
              saves: '/storage/emulated/0/RetroArch/saves',
              states: '/sdcard/retroarch/SAVES',
            ),
          ),
        ),
        [('/storage/emulated/0/RetroArch/saves', true)],
      );
    });

    test('the card folder is looked in at its top alone, and kept inside '
        'the saves folder', () {
      final game = _game('Game.iso', system: 'ps2', extensions: ['iso']);
      for (final core in [CardCore.setUp, CardCore.unknown]) {
        expect(
          shown(
            _layout(
              game: game,
              retroArch: _ra(
                states: null,
                cardFolder: '/ra/saves/pcsx2/memcards',
                cardCore: core,
              ),
            ),
          ),
          [('/ra/saves', true), ('/ra/saves/pcsx2/memcards', false)],
        );
      }
      expect(
        shown(
          _layout(
            game: game,
            retroArch: _ra(states: null, cardFolder: '/ra/system/pcsx2'),
          ),
        ),
        [('/ra/saves', true)],
      );
    });

    test('a standalone emulator\'s own, and no other', () {
      expect(
        shown(
          _layout(
            launch: const LaunchStandalone('a', '/sa/a'),
            custom: const {'a': '/sa/a', 'b': '/sa/b'},
          ),
        ),
        [('/sa/a', true)],
      );
    });

    test('every one that may hold it, when the launch emulator can\'t be '
        'told', () {
      final layout = _layout(
        launch: const LaunchNotKnown(),
        custom: const {'a': '/sa/a'},
      );
      expect(shown(layout), [
        ('/ra/saves', true),
        ('/ra/states', true),
        ('/sa/a', true),
      ]);
      expect(layout.readsOf('/ra/saves/Game.srm'), _unknown);
      expect(layout.readsOf('/sa/a/Game.srm'), _unknown);
      expect(layout.saveFileOf('/sa/a/Game.srm')!.folderEmulator, 'a');
    });
  });

  group('a standalone emulator', () {
    final game = _game('Game.iso', system: 'ps2', extensions: ['iso']);

    test('with no folder set has no folders, no place, and says why', () {
      for (final folder in [null, '']) {
        final layout = _layout(
          game: game,
          launch: LaunchStandalone('a', folder),
          custom: const {'b': '/sa/b'},
        );
        expect(layout.gap, SaveLayoutGap.standaloneFolderNotSet);
        expect(layout.folders, isEmpty);
        expect(layout.saveFileOf('/ra/saves/Game.srm'), isNull);
        expect(layout.newSavePath(_save(game, '.srm')), isNull);
      }
      expect(_layout().gap, isNull);
    });

    test('reads its folder at any depth, not another\'s inside it', () {
      final layout = _layout(
        game: game,
        launch: const LaunchStandalone('ps2.net.aethersx2', '/sa'),
        custom: const {'ps2.net.aethersx2': '/sa', 'ps2.other': '/sa/other'},
      );
      const deep = '/sa/x/y/z/Game.srm';
      expect(layout.saveFileOf(deep)!.relativePath, 'x/y/z/Game.srm');
      expect(layout.readsOf(deep), _reads);
      expect(layout.readsOf('/sa/other/Game.srm'), _doesNotRead);
      expect(layout.saveFileOf('/ra/saves/Game.srm'), isNull);
      // A file of no game is the folder pass's.
      expect(layout.saveFileOf('/sa/x/ICON0.PNG'), isNull);
      expect(
        layout.newSavePath(
          const SharedCardIdentity('ps2', 'pcsx2', 'mcd001.ps2'),
        ),
        '/sa/Mcd001.ps2',
      );
      // Another format's card, and a state.
      expect(
        layout.newSavePath(
          const SharedCardIdentity('ps2', retroArchCardHome, 'mcd001.ps2'),
        ),
        isNull,
      );
      expect(layout.newSavePath(_save(game, '.state', SaveKind.state)), isNull);
    });

    test('sharing its folder with another is the one launched', () {
      final layout = _layout(
        game: game,
        launch: const LaunchStandalone('b', '/sa'),
        custom: const {'a': '/sa', 'b': '/sa'},
      );
      expect(layout.saveFileOf('/sa/Game.srm')!.folderEmulator, 'b');
      expect(layout.readsOf('/sa/Game.srm'), _reads);
    });
  });

  group('a custom folder and a game that launches with RetroArch', () {
    test('inside the saves folder: the other emulator\'s, not read', () {
      final layout = _layout(custom: const {'a': '/ra/saves/mine'});
      const path = '/ra/saves/mine/Game.srm';
      expect(layout.saveFileOf(path)!.folderEmulator, 'a');
      expect(layout.readsOf(path), _doesNotRead);
    });

    test('RetroArch\'s own folder, or one it reads or is in: still '
        'RetroArch\'s', () {
      for (final custom in ['/ra/saves', '/ra', '/ra/saves/bsnes']) {
        final layout = _layout(
          retroArch: _ra(byCore: true),
          custom: {'a': custom},
        );
        const path = '/ra/saves/bsnes/Game.srm';
        expect(layout.saveFileOf(path)!.folderEmulator, isNull);
        expect(layout.readsOf(path), _reads, reason: custom);
      }
    });

    test('RetroArch\'s own folder: a file it doesn\'t read is still its', () {
      for (final custom in ['/ra/saves', '/ra']) {
        final layout = _layout(custom: {'a': custom});
        const path = '/ra/saves/mine/Game.srm';
        expect(layout.saveFileOf(path)!.folderEmulator, isNull);
        expect(layout.readsOf(path), _unknown, reason: custom);
      }
    });

    test('elsewhere: no file of the pass', () {
      final layout = _layout(custom: const {'a': '/sa'});
      expect(layout.saveFileOf('/sa/Game.srm'), isNull);
    });
  });

  group('shared cards', () {
    final game = _game('Game.iso', system: 'ps2', extensions: ['iso']);
    final dc = _game('Game.gdi', system: 'dc', extensions: ['gdi']);
    SharedCardIdentity card(String name, [String system = 'ps2']) =>
        SharedCardIdentity(system, retroArchCardHome, name);
    GameSaveLayout cards(
      CardCore core, {
      SaveGame? of,
      SavePathPlatform platform = SavePathPlatform.linux,
      List<String> recorded = const [],
    }) => _layout(
      game: of ?? game,
      retroArch: _ra(cardFolder: '/ra/system/cards', cardCore: core),
      platform: platform,
      recorded: recorded,
    );

    test('are read at the top of the card folder alone', () {
      final layout = cards(CardCore.setUp);
      expect(layout.readsOf('/ra/system/cards/Mcd001.ps2'), _reads);
      expect(layout.saveFileOf('/ra/system/cards/sub/Mcd001.ps2'), isNull);
      expect(layout.saveFileOf('/ra/system/cards/Custom.ps2'), isNull);
      expect(layout.saveFileOf('/ra/system/cards/Game.srm'), isNull);
      expect(layout.readsOf('/ra/saves/Mcd001.ps2'), _doesNotRead);
      expect(layout.readsOf('/ra/saves/PS2/Mcd001.ps2'), _doesNotRead);
      // A game's own card is RetroArch's, in the saves folder.
      expect(layout.readsOf('/ra/saves/Game.ps2'), _reads);
    });

    test('have no sure place while the core can\'t be told', () {
      final layout = cards(CardCore.unknown);
      expect(layout.readsOf('/ra/system/cards/Mcd001.ps2'), _unknown);
      expect(layout.readsOf('/ra/saves/Mcd001.ps2'), _unknown);
      expect(layout.newSavePath(card('mcd001.ps2')), isNull);
      expect(layout.newSavePath(card('game.ps2')), '/ra/saves/Game.ps2');
    });

    test('are spelt as the core spells them', () {
      for (final platform in SavePathPlatform.values) {
        final windows = platform == SavePathPlatform.windows;
        String at(String path) => windows ? path.replaceAll('/', r'\') : path;
        GameSaveLayout on(SaveGame of) => _layout(
          game: of,
          platform: platform,
          retroArch: _ra(
            saves: windows ? r'C:\ra\saves' : '/ra/saves',
            cardFolder: windows ? r'C:\ra\cards' : '/ra/cards',
            cardCore: CardCore.setUp,
          ),
        );
        final root = windows ? 'C:/ra' : '/ra';
        expect(
          on(game).newSavePath(card('mcd001.ps2')),
          at('$root/cards/Mcd001.ps2'),
        );
        expect(
          on(dc).newSavePath(card('vmu_save_b2.bin', 'dc')),
          at('$root/cards/vmu_save_B2.bin'),
        );
        // The game's own, as its ROM; one named freely only where letter case
        // names no other file.
        expect(
          on(game).newSavePath(card('game.ps2')),
          at('$root/saves/Game.ps2'),
        );
        expect(
          on(game).newSavePath(card('my card.ps2')),
          platform == SavePathPlatform.linux
              ? isNull
              : at('$root/saves/my card.ps2'),
        );
      }
    });

    test('a recorded name names a card the core doesn\'t', () {
      final layout = cards(
        CardCore.setUp,
        recorded: ['/ra/saves/MCD001.ps2', '/ra/saves/My Card.ps2'],
      );
      // Where letter case counts, the core's own name is the file it opens.
      expect(
        layout.newSavePath(card('mcd001.ps2')),
        '/ra/system/cards/Mcd001.ps2',
      );
      expect(layout.newSavePath(card('my card.ps2')), '/ra/saves/My Card.ps2');
    });
  });

  group('a new save\'s name', () {
    final game = _game('GaMe.sfc');
    String? name(
      SavePathPlatform platform, {
      List<KnownSave> known = const [],
      List<String> recorded = const [],
    }) => _layout(
      game: game,
      platform: platform,
      known: known,
      recorded: recorded,
      retroArch: _ra(byContent: true),
    ).newSavePath(_save(game, '.srm'));

    test('where letter case doesn\'t count: a file\'s here, then the '
        'record\'s, then the ROM\'s', () {
      const on = SavePathPlatform.android;
      expect(name(on), '/ra/saves/snes/GaMe.srm');
      expect(
        name(on, recorded: ['/x/GAME.rtc', '/x/GAME.srm']),
        '/ra/saves/snes/GAME.srm',
      );
      expect(
        name(
          on,
          known: const [KnownSave('/ra/saves/game.SRM')],
          recorded: ['/x/GAME.srm'],
        ),
        '/ra/saves/snes/game.SRM',
      );
    });

    test('where it does: the ROM\'s, as the emulator writes it now', () {
      const on = SavePathPlatform.linux;
      const old = '/ra/saves/snes/GAME.srm';
      expect(
        name(on, known: const [KnownSave(old)], recorded: [old]),
        '/ra/saves/snes/GaMe.srm',
      );
      // The old name's file isn't the one it reads.
      final layout = _layout(
        game: game,
        retroArch: _ra(byContent: true),
        known: const [KnownSave(old)],
      );
      expect(layout.saveFileOf(old), isNotNull);
      expect(layout.readsOf(old), _unknown);
    });
  });

  test('a name or folder that would leave its folder has no place', () {
    final game = _game('Game.sfc');
    for (final suffix in [
      '/../../evil.srm',
      r'\..\evil.srm',
      '/x.srm',
      '.srm\u0000',
      '',
    ]) {
      expect(
        _layout().newSavePath(_save(game, suffix)),
        isNull,
        reason: suffix,
      );
    }
    final ps2 = _game('Game.iso', system: 'ps2');
    for (final name in [
      '../mcd001.ps2',
      'a/b.ps2',
      '/etc/x.ps2',
      'x\u0001.ps2',
    ]) {
      expect(
        _layout(
          game: ps2,
          platform: SavePathPlatform.android,
        ).newSavePath(SharedCardIdentity('ps2', retroArchCardHome, name)),
        isNull,
        reason: name,
      );
    }
    // Neither another game's, another system's card, nor a folder's file.
    expect(_layout().newSavePath(_save(_game('Other.sfc'), '.srm')), isNull);
    expect(
      _layout().newSavePath(
        const SharedCardIdentity('dc', retroArchCardHome, 'vmu_save_a1.bin'),
      ),
      isNull,
    );
    expect(_layout().newSavePath(const FolderFileIdentity('a', 'x')), isNull);
    // A core's folder is ours, but only a plain name is one.
    expect(
      _layout(
        launch: const LaunchRetroArch(RetroArchCore('../bsnes')),
        retroArch: _ra(byCore: true),
      ).newSavePath(_save(game, '.srm')),
      isNull,
    );
  });

  group('a Switch game', () {
    const id = '0100000000010000';
    final game = _game(
      'Game.nsp',
      system: 'switch',
      extensions: ['nsp'],
      titleId: id.toUpperCase(),
    );
    const path = '/nand/save/0000/00AA/$id/main';
    GameSaveLayout switchLayout({List<String> recorded = const []}) => _layout(
      game: game,
      others: [
        _game(
          'Game EU.xci',
          system: 'switch',
          extensions: ['xci'],
          titleId: id,
        ),
      ],
      launch: const LaunchStandalone('eden', '/nand/save'),
      custom: const {'eden': '/nand/save'},
      retroArch: null,
      recorded: recorded,
    );
    final identity = _save(game, '00aa/$id/main');

    test('has its title id\'s files, and its ROMs\' names', () {
      final layout = switchLayout();
      expect(layout.readsOf(path), _reads);
      expect(
        identifySave(
          layout.saveFileOf(path)!,
          system: 'switch',
          games: layout.facts.library,
        ),
        identity,
      );
      expect(layout.saveFileOf('/nand/save/Game EU.sav'), isNotNull);
      expect(layout.saveFileOf('/nand/save/0100000000020000/main'), isNull);
    });

    test('gets such a save back only where it was recorded', () {
      expect(switchLayout().newSavePath(identity), isNull);
      expect(switchLayout(recorded: [path]).newSavePath(identity), path);
      expect(
        switchLayout(recorded: ['/old/00AA/$id/main']).newSavePath(identity),
        isNull,
      );
    });
  });

  test('5,000 files against a library of 3,000', () {
    final others = [
      for (var i = 0; i < 3000; i++) _game('Some Other Game $i.sfc'),
    ];
    final paths = [
      for (var i = 0; i < 4990; i++)
        '/storage/emulated/0/RetroArch/saves/snes/Some Other Game $i.srm',
      for (var i = 0; i < 10; i++)
        '/storage/emulated/0/RetroArch/saves/snes/Game.$i.srm',
    ];
    final layout = _layout(
      others: others,
      platform: SavePathPlatform.android,
      retroArch: _ra(
        read: false,
        saves: '/storage/emulated/0/RetroArch/saves',
        states: '/storage/emulated/0/RetroArch/states',
      ),
    );
    final clock = Stopwatch()..start();
    var kept = 0;
    for (final path in paths) {
      if (layout.saveFileOf(path) == null) continue;
      layout.readsOf(path);
      kept++;
    }
    expect(kept, 10);
    // Far below what matching every file against the library takes.
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
  });
}
