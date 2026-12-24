import 'dart:convert';
import 'dart:io';

import 'package:neostation/utils/retroarch_core.dart';
import 'package:test/test.dart';

/// NEO-414: the folder RetroArch keeps a core's saves in is named after the
/// core's own name, which often isn't ours (`PCSX ReARMed` for
/// `PCSX-ReARMed`).
void main() {
  // Every core our entries launch, by core file, with our names for it.
  final launched = <String, Set<String>>{};
  final unread = <String>[];
  for (final file in Directory('assets/systems').listSync().whereType<File>()) {
    if (!file.path.endsWith('.json')) continue;
    final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    for (final entry in json['emulators'] as List? ?? const []) {
      final emulator = entry as Map<String, dynamic>;
      final platforms = emulator['platforms'] as Map<String, dynamic>? ?? {};
      for (final MapEntry(key: os, value: platform) in platforms.entries) {
        final text = jsonEncode(platform);
        final core = os == 'android'
            ? RegExp(r'LIBRETRO\s+(?:\\")?([^"\\\s]+)').firstMatch(text)
            : RegExp(r'([\w.-]+_libretro\.\w+)').firstMatch(text);
        final runsRetroArch =
            text.toLowerCase().contains('com.retroarch') || core != null;
        if (!runsRetroArch) continue;
        if (core == null) {
          unread.add('${file.path} ${emulator['name']} $os');
          continue;
        }
        (launched[retroArchCoreKey(core.group(1)!)] ??= {}).add(
          emulator['name'] as String,
        );
      }
    }
  }
  final ourName = RegExp(r'^RetroArch(?:32|64)?\s+(.+)$');

  test('every core an emulator entry launches is in the table, or listed as '
      'unknown', () {
    expect(unread, isEmpty);
    expect(launched.length, greaterThan(170));
    expect({
      ...retroArchCores.keys,
      ...unknownRetroArchCores.keys,
    }, launched.keys.toSet());
    expect(
      retroArchCores.keys.toSet().intersection(
        unknownRetroArchCores.keys.toSet(),
      ),
      isEmpty,
    );
  });

  // A folder of ours that is no core's must be known for what it is, or its
  // old downloads would be taken for the game's saves.
  test('each of our names is the core\'s own, one it had, or listed as '
      'wrong', () {
    for (final MapEntry(key: file, value: entries) in launched.entries) {
      final core = retroArchCores[file];
      for (final entry in entries) {
        final ours = ourName.firstMatch(entry)?.group(1);
        if (ours == null) continue;
        if (core == null) {
          expect(unknownRetroArchCores[file], ours);
          expect(isFormerCoreFolder(ours, ignoreCase: false), isFalse);
          continue;
        }
        final right =
            ours == core.libraryName || core.olderNames.contains(ours);
        expect(
          right || core.formerNames.contains(ours),
          isTrue,
          reason: '$file: $ours',
        );
        expect(
          isFormerCoreFolder(ours, ignoreCase: false),
          !right,
          reason: '$file: $ours',
        );
      }
    }
  });

  test('cores that share a folder are the ones known to', () {
    final byFolder = <String, Set<String>>{};
    retroArchCores.forEach((file, core) {
      if (core.libraryName.isEmpty) return;
      (byFolder[core.libraryName.toLowerCase()] ??= {}).add(file);
    });
    expect(
      [
        for (final files in byFolder.values)
          if (files.length > 1) files,
      ],
      unorderedEquals([
        {'mame', 'mamearcade', 'mamemess', 'hbmame'},
        {'higan_sfc_balanced', 'nside_sfc_balanced'},
        {
          'mupen64plus_next',
          'mupen64plus_next_gles2',
          'mupen64plus_next_gles3',
        },
        {'bsnes2014_accuracy', 'bsnes2014_balanced', 'bsnes2014_performance'},
        {
          'bsnes_mercury_accuracy',
          'bsnes_mercury_balanced',
          'bsnes_mercury_performance',
        },
        // Two names, one folder only where letter case doesn't count.
        {'bsnes', 'bsnes_cplusplus98'},
      ]),
    );
    expect(retroArchCores['bsnes']!.libraryName, 'bsnes');
    expect(retroArchCores['bsnes_cplusplus98']!.libraryName, 'bSNES');
    // No older name is another core's present one.
    for (final core in retroArchCores.values) {
      for (final older in core.olderNames) {
        expect(
          retroArchCores.values.where(
            (c) =>
                c.libraryName == older ||
                c.libraryName != core.libraryName &&
                    c.olderNames.contains(older),
          ),
          isEmpty,
          reason: older,
        );
      }
    }
  });

  // For the others an old folder may well be a player's own, so it is used
  // whatever is in it.
  test('only Mupen64Plus-Next\'s older folders need proof to be used', () {
    expect(
      {
        for (final MapEntry(:key, :value) in retroArchCores.entries)
          if (value.olderNamesNeedProof) key,
      },
      {'mupen64plus_next_gles2', 'mupen64plus_next_gles3'},
    );
  });

  test('no name has a character that changes the folder it names', () {
    for (final core in retroArchCores.values) {
      for (final name in [core.libraryName, ...core.olderNames]) {
        expect(name, isNot(matches(RegExp(r'[/\\:*?"<>|]|[. ]$'))));
      }
    }
  });

  test('a core is found by its file, however the platform names it', () {
    for (final file in [
      'pcsx_rearmed',
      'pcsx_rearmed_libretro.so',
      'pcsx_rearmed_libretro.dll',
      'pcsx_rearmed_libretro_android.so',
      '/cores/PCSX_ReARMed_libretro.dylib',
      r'C:\cores\pcsx_rearmed_libretro.dll',
    ]) {
      expect(retroArchCoreOf(file)?.libraryName, 'PCSX-ReARMed', reason: file);
    }
    expect(retroArchCoreOf('DoubleCherryGB')?.libraryName, 'DoubleCherryGB');
    for (final file in ['duckstation', 'nestopi', 'no_such_core', '']) {
      expect(retroArchCoreOf(file), isNull, reason: file);
    }
  });

  test('FB Alpha 2012 for the Neo Geo has another name on Android', () {
    String? name(bool android) =>
        retroArchCoreOf('fbalpha2012_neogeo', onAndroid: android)?.libraryName;
    expect(name(true), 'FB Alpha 2012');
    expect(name(false), 'FB Alpha 2012 Neo Geo');
    expect(retroArchCoreOf('snes9x', onAndroid: true)?.libraryName, 'Snes9x');
  });

  // `fbneo` and `FBNeo` are one folder where letter case doesn't count, told
  // apart by where it is and what is in it.
  test('no core makes a folder named as one of our wrong names, but FBNeo', () {
    // PCEE2's `pcsx2` is one LRPS2 had for its name, so it is no wrong one.
    expect(
      {
        for (final core in retroArchCores.values)
          if (core.ownFolder case final own?
              when isFormerCoreFolder(own, ignoreCase: true))
            own,
      },
      {'fbneo'},
    );
    expect(isCoreOwnFolder('fbneo', ignoreCase: false), isTrue);
    expect(isCoreOwnFolder('FBNeo', ignoreCase: false), isFalse);
    expect(isCoreOwnFolder('FBNeo', ignoreCase: true), isTrue);
    expect(isCoreOwnFolder('Snes9x', ignoreCase: true), isFalse);
  });

  test('a core\'s name in another letter case', () {
    expect(coreNameInOtherCase('Swanstation'), 'SwanStation');
    expect(coreNameInOtherCase('SwanStation'), isNull);
    expect(coreNameInOtherCase('bsnes'), isNull);
    expect(coreNameInOtherCase('PCSX ReARMed'), isNull);
  });

  test('a wrong name of ours is told from a core\'s own, past ones '
      'included', () {
    for (final (name, former, formerIgnoringCase) in [
      ('PCSX ReARMed', true, true),
      ('FBNeo', true, true),
      ('MAME/MESS', true, true),
      // Wrong in letter case only: the core's own folder where that doesn't
      // count.
      ('Swanstation', true, false),
      ('PCSX2', true, false),
      // Another core's, or one the core had.
      ('MAME', false, false),
      ('DOSBox', false, false),
      ('hatariB', false, false),
      ('LRPS2', false, false),
      ('HBMAME', false, false),
      ('Mupen64Plus-Next GLES3', false, false),
      // What v0.10 to v0.12 made on Android, for right names too.
      ('FCEUmm (64-bit)', true, true),
      ('PCSX ReARMed (64-bit)', true, true),
      ('Duckstation (64-bit)', true, true),
      ('MAME 2003 (0.78)', false, false),
      ('Duckstation', false, false),
      ('My Saves (64-bit)', false, false),
      ('snes', false, false),
      ('', false, false),
    ]) {
      expect(isFormerCoreFolder(name, ignoreCase: false), former, reason: name);
      expect(
        isFormerCoreFolder(name, ignoreCase: true),
        formerIgnoringCase,
        reason: '$name, ignoring case',
      );
    }
  });

  test('where a save goes: RetroArch\'s own beside, the core\'s by kind', () {
    final fbneo = retroArchCoreOf('fbneo')!;
    expect(fbneo.saveFolder('.srm'), '');
    expect(fbneo.saveFolder('.fs'), 'fbneo');
    expect(fbneo.saveFolder('.nv'), 'fbneo');
    expect(fbneo.saveFolder('.state'), isNull);
    final mame2003 = retroArchCoreOf('mame2003_plus')!;
    expect(mame2003.saveFolder('.nv'), 'mame2003-plus/nvram');
    expect(mame2003.saveFolder('.hi'), 'mame2003-plus/hi');
    expect(retroArchCoreOf('mame')!.saveFolder('.nv'), isNull);
    // No folder of its own, unlike MAME 2003.
    expect(retroArchCoreOf('fbalpha2012')!.saveFolder('.fs'), '');
  });

  // Downloads go by these, so each is one the core's source shows.
  test('the saves kept in a core\'s own folder are these alone', () {
    final kept = {
      for (final name in {
        for (final core in retroArchCores.values) core.libraryName,
      })
        for (final suffix in coreOwnSaveSuffixes)
          '$name $suffix': ?coreOwnSaveFolder(name, suffix),
    };
    expect(kept, {
      'FB Alpha .fs': 'fba',
      for (final suffix in ['.fs', '.nv', '.hi', '.memcard'])
        'FinalBurn Neo $suffix': 'fbneo',
      for (final (name, own) in [
        ('MAME 2003 (0.78)', 'mame2003'),
        ('MAME 2003-Plus', 'mame2003-plus'),
      ]) ...{
        '$name .nv': '$own/nvram',
        '$name .hi': '$own/hi',
        '$name .cfg': '$own/cfg',
        '$name .mem': '$own/memcard',
        '$name .dif': '$own/diff',
      },
      'MAME 2000 .nv': 'mame2000/nvram',
      'MAME 2000 .hi': 'mame2000/hi',
      'MAME 2000 .cfg': 'mame2000/cfg',
    });
    expect(coreOwnSaveSuffixes, isNot(contains('.srm')));
    expect(coreOwnSaveFolder('FinalBurn Neo', '.srm'), isNull);
    expect(coreOwnSaveFolder('No Such Core', '.fs'), isNull);
  });

  // NeoSync files a save under its path as RetroArch keeps it, so a change of
  // name here must not reach those paths.
  test('NeoSync\'s paths don\'t use the core names', () {
    final sources = [
      ...Directory('lib/providers/neosync').listSync().whereType<File>(),
      File('lib/providers/neo_sync_provider.dart'),
      File('lib/utils/cloud_path_builder.dart'),
    ];
    for (final source in sources) {
      expect(
        source.readAsStringSync(),
        isNot(matches(RegExp('coreFolderName|retroArchCoreOf|retroArchCores'))),
        reason: source.path,
      );
    }
  });
}
