import 'dart:io' show Platform;

/// One RetroArch core, as far as where its saves go.
final class RetroArchCore {
  const RetroArchCore(
    this.libraryName, {
    this.olderNames = const [],
    this.olderNamesNeedProof = false,
    this.ownFolder,
    this.suffixFolders = const {},
    this.formerNames = const {},
  });

  /// The name the core gives itself (`retro_get_system_info`'s
  /// `library_name`), letter for letter: the folder RetroArch keeps its files
  /// in when it sorts them by core, and its overrides in. Empty for a core
  /// that gives none, whose files RetroArch never sorts.
  final String libraryName;

  /// Names the core had before, newest first: those of a recent rename, and
  /// older ones we took for its name. An installation may still have such a
  /// core, so its folder may be the one in use.
  final List<String> olderNames;

  /// Whether a folder under one of [olderNames] is more likely ours, from when
  /// we took it for the core's name, than an old core's: it then counts as in
  /// use only when it holds something other than our downloads.
  final bool olderNamesNeedProof;

  /// The folder the core makes for the saves it writes itself, inside the one
  /// RetroArch gives it (`fbneo`, `mame`); null when it writes them beside
  /// RetroArch's. As the core makes it unless told otherwise: MAME 2003 and
  /// 2003-Plus have an option, on by default, for theirs, and we can't see
  /// how it is set.
  final String? ownFolder;

  /// With an [ownFolder], the folder inside it each save goes to by its
  /// suffix, in lower case (`.nv` to `nvram`); empty for [ownFolder] itself.
  /// A suffix left out is one whose place isn't known.
  final Map<String, String> suffixFolders;

  /// Folder names NeoStation gave the core, taken from its own name for it:
  /// older versions put downloads there, and RetroArch doesn't read them as
  /// far as we know. Never the real name of any core ([isFormerCoreFolder]).
  final Set<String> formerNames;

  /// The folder a save with [suffix] goes to inside the one RetroArch gives
  /// the core, empty for that folder itself; null when it isn't known.
  String? saveFolder(String suffix) {
    final own = ownFolder;
    if (own == null || _byRetroArch.contains(suffix)) return '';
    final inside = suffixFolders[suffix];
    if (inside == null) return null;
    return inside.isEmpty ? own : '$own/$inside';
  }
}

/// The saves RetroArch writes itself, from the core's memory: always in the
/// folder it gives the core.
const Set<String> _byRetroArch = {'.srm', '.rtc'};

/// Whether RetroArch writes the saves with [suffix] itself, not the core.
bool isRetroArchsOwnSave(String suffix) => _byRetroArch.contains(suffix);

/// The core in the library file [coreFile] (`snes9x_libretro.so`,
/// `mednafen_psx_libretro_android.so`, or just `snes9x`), or null when its
/// name isn't surely known ([unknownRetroArchCores], or a core not listed).
///
/// [onAndroid] is the running platform unless given: one core has another
/// name there.
RetroArchCore? retroArchCoreOf(String coreFile, {bool? onAndroid}) {
  final key = retroArchCoreKey(coreFile);
  final onlyThere = (onAndroid ?? Platform.isAndroid)
      ? _androidCores[key]
      : null;
  return onlyThere ?? retroArchCores[key];
}

/// [coreFile] without its folder, `_libretro` and what follows, in lower
/// case: `mednafen_psx`.
String retroArchCoreKey(String coreFile) => coreFile
    .split(RegExp(r'[/\\]'))
    .last
    .toLowerCase()
    .replaceFirst(RegExp(r'_libretro.*$|\.(so|dll|dylib)$'), '');

/// The folder the core named [libraryName] keeps a save with [suffix] in,
/// inside the one RetroArch gives it ([RetroArchCore.saveFolder]). Null when
/// the save goes beside RetroArch's own, or its place isn't surely known.
String? coreOwnSaveFolder(String libraryName, String suffix) {
  final folders = {
    for (final core in retroArchCores.values)
      if (core.libraryName == libraryName) core.saveFolder(suffix),
  };
  final folder = folders.length == 1 ? folders.single : null;
  return folder == null || folder.isEmpty ? null : folder;
}

/// The suffixes some core keeps in a folder of its own
/// ([coreOwnSaveFolder]).
final Set<String> coreOwnSaveSuffixes = {
  for (final core in retroArchCores.values) ...core.suffixFolders.keys,
};

/// Whether [name] is a folder some core makes itself, inside the one
/// RetroArch gives it ([RetroArchCore.ownFolder]).
bool isCoreOwnFolder(String name, {required bool ignoreCase}) =>
    retroArchCores.values.any(
      (core) => ignoreCase
          ? core.ownFolder?.toLowerCase() == name.toLowerCase()
          : core.ownFolder == name,
    );

/// Whether [name] is the folder of a RetroArch core, on any platform: a name a
/// core gives itself or did before, or one NeoStation once took for it
/// ([isFormerCoreFolder]). In any letter case.
bool isCoreFolder(String name) {
  final folded = name.toLowerCase();
  return _realNames
      .followedBy(_formerNames)
      .any((known) => known.toLowerCase() == folded);
}

/// The core name that differs from [name] in letter case only, or null. The
/// two are one folder on a disk that ignores case, whatever the platform.
String? coreNameInOtherCase(String name) => _realNames.contains(name)
    ? null
    : _realNames
          .where((real) => real.toLowerCase() == name.toLowerCase())
          .firstOrNull;

/// Whether [name] is a folder NeoStation made for a core under a wrong name:
/// one of [RetroArchCore.formerNames], or a core's name with the ` (64-bit)`
/// that v0.10 to v0.12 left on. Never one a core really has or had, in any
/// letter case when [ignoreCase] is set.
///
/// By name alone, so two things are the caller's to tell apart: a folder a
/// core makes itself can be called the same ([isCoreOwnFolder]: `fbneo`), and
/// without [ignoreCase] a name wrong in letter case only may still be the
/// core's own folder on such a disk ([coreNameInOtherCase]).
bool isFormerCoreFolder(String name, {required bool ignoreCase}) {
  String fold(String s) => ignoreCase ? s.toLowerCase() : s;
  final folded = fold(name);
  bool isIn(Iterable<String> names) => names.any((n) => fold(n) == folded);
  if (isIn(_realNames)) return false;
  return isIn(_formerNames) ||
      isIn([
        for (final n in _realNames.followedBy(_formerNames)) '$n (64-bit)',
      ]);
}

/// Every name a core has or had. Those of [unknownRetroArchCores] are ours:
/// they may well be right.
final Set<String> _realNames = {
  for (final core in retroArchCores.values.followedBy(_androidCores.values))
    if (core.libraryName.isNotEmpty) ...[core.libraryName, ...core.olderNames],
  ...unknownRetroArchCores.values,
};

final Set<String> _formerNames = {
  for (final core in retroArchCores.values) ...core.formerNames,
};

/// The cores our emulator entries launch whose name couldn't be told from
/// their source or a build, and our names for them. They are handled by those,
/// as every core once was.
const Map<String, String> unknownRetroArchCores = {
  'citra_canary': 'Citra Canary',
  'duckstation': 'Duckstation',
  'goosestation': 'GooseStation',
  // A misspelling of `nestopia` in our entries: there is no such core.
  'nestopi': 'Nestopia',
};

const _mameSuffixes = {
  '.nv': 'nvram',
  '.hi': 'hi',
  '.cfg': 'cfg',
  '.mem': 'memcard',
  '.dif': 'diff',
};

/// Cores named otherwise on Android: FB Alpha 2012 for the Neo Geo is built
/// there without the end of its name.
const _androidCores = {
  'fbalpha2012_neogeo': RetroArchCore(
    'FB Alpha 2012',
    formerNames: {'FBAlpha 2012 NeoGeo'},
  ),
};

/// Every core our emulator entries launch, by its file ([retroArchCoreKey]).
///
/// The names were read in each core's source and in the string its nightly
/// builds return (December 2026), never in its `.info` file, whose `corename`
/// often differs. Cores built from one source share a name, and so a folder:
/// the MAME ones, and the variants of bsnes 2014, bsnes-mercury, higan and
/// Mupen64Plus-Next.
const Map<String, RetroArchCore> retroArchCores = {
  '81': RetroArchCore('EightyOne', formerNames: {'ZX81'}),
  'a5200': RetroArchCore('a5200'),
  'applewin': RetroArchCore('AppleWin'),
  'ardens': RetroArchCore('Ardens'),
  'arduous': RetroArchCore('arduous', formerNames: {'Arduous'}),
  'atari800': RetroArchCore('Atari800', formerNames: {'atari800'}),
  'azahar': RetroArchCore('Azahar', ownFolder: 'Azahar'),
  'b2': RetroArchCore('b2'),
  'blastem': RetroArchCore('BlastEm'),
  'bluemsx': RetroArchCore('blueMSX', formerNames: {'BlueMSX', 'bluemsx'}),
  'bnes': RetroArchCore('bnes'),
  'bsnes': RetroArchCore('bsnes', formerNames: {'Bsnes'}),
  'bsnes-jg': RetroArchCore('bsnes-jg'),
  'bsnes2014_accuracy': RetroArchCore(
    'bsnes2014',
    formerNames: {'bsnes 2014 Accuracy'},
  ),
  'bsnes2014_balanced': RetroArchCore(
    'bsnes2014',
    formerNames: {'bsnes 2014 Balanced'},
  ),
  'bsnes2014_performance': RetroArchCore(
    'bsnes2014',
    formerNames: {'bsnes 2014 Performance'},
  ),
  'bsnes_cplusplus98': RetroArchCore('bSNES', formerNames: {'bsnes C++98'}),
  'bsnes_hd_beta': RetroArchCore(
    'bsnes-hd beta',
    formerNames: {'bsnes HD Beta'},
  ),
  'bsnes_mercury_accuracy': RetroArchCore(
    'bsnes-mercury',
    formerNames: {'bsnes Mercury Accuracy'},
  ),
  'bsnes_mercury_balanced': RetroArchCore(
    'bsnes-mercury',
    formerNames: {'bsnes Mercury Balanced'},
  ),
  'bsnes_mercury_performance': RetroArchCore(
    'bsnes-mercury',
    formerNames: {'bsnes Mercury Performance'},
  ),
  'cap32': RetroArchCore('cap32', formerNames: {'Caprice32'}),
  'cdi2015': RetroArchCore(
    'Philips CD-i 2015',
    ownFolder: 'cdi2015',
    formerNames: {'CDi 2015'},
  ),
  'citra': RetroArchCore('Citra', ownFolder: 'Citra'),
  'citra2018': RetroArchCore('Citra2018', ownFolder: 'Citra'),
  'clownmdemu': RetroArchCore('ClownMDEmu'),
  'crocods': RetroArchCore('crocods', formerNames: {'CrocoDS'}),
  'daphne': RetroArchCore('Daphne'),
  'desmume': RetroArchCore('DeSmuME'),
  'desmume2015': RetroArchCore('DeSmuME 2015'),
  'dice': RetroArchCore('dice', formerNames: {'DICE'}),
  'dolphin': RetroArchCore(
    'dolphin-emu',
    ownFolder: 'User',
    formerNames: {'Dolphin'},
  ),
  'dosbox': RetroArchCore('DOSBox-X', olderNames: ['DOSBox']),
  'dosbox_core': RetroArchCore(
    'DOSBox-core',
    ownFolder: 'DOSBox-core',
    formerNames: {'dosbox_core'},
  ),
  'dosbox_pure': RetroArchCore('DOSBox-pure', formerNames: {'dosbox_pure'}),
  'dosbox_svn': RetroArchCore('DOSBox-SVN', formerNames: {'dosbox_svn'}),
  'doublecherrygb': RetroArchCore('DoubleCherryGB'),
  'easyrpg': RetroArchCore('EasyRPG Player', formerNames: {'easyRPG'}),
  'ep128emu_core': RetroArchCore('ep128emu', formerNames: {'Ep128emu'}),
  'fake08': RetroArchCore(
    'fake-08',
    ownFolder: 'cdata',
    formerNames: {'Fake08'},
  ),
  'fbalpha': RetroArchCore(
    'FB Alpha',
    ownFolder: 'fba',
    suffixFolders: {'.fs': ''},
  ),
  'fbalpha2012': RetroArchCore(
    'FB Alpha 2012',
    formerNames: {'FBAlpha 2012', 'FBAlpha2012'},
  ),
  'fbalpha2012_cps1': RetroArchCore(
    'FB Alpha 2012 CPS-1',
    formerNames: {'FBAlpha2012 CPS1'},
  ),
  'fbalpha2012_cps2': RetroArchCore(
    'FB Alpha 2012 CPS-2',
    formerNames: {'FBAlpha2012 CPS2'},
  ),
  'fbalpha2012_cps3': RetroArchCore(
    'FB Alpha 2012 CPS-3',
    formerNames: {'FBAlpha2012 CPS3'},
  ),
  'fbalpha2012_neogeo': RetroArchCore(
    'FB Alpha 2012 Neo Geo',
    formerNames: {'FBAlpha 2012 NeoGeo'},
  ),
  'fbneo': RetroArchCore(
    'FinalBurn Neo',
    ownFolder: 'fbneo',
    suffixFolders: {'.fs': '', '.nv': '', '.hi': '', '.memcard': ''},
    formerNames: {'FBNeo'},
  ),
  'fceumm': RetroArchCore('FCEUmm'),
  'fixgb': RetroArchCore('fixGB'),
  'fixnes': RetroArchCore('fixNES'),
  'flycast': RetroArchCore('Flycast', ownFolder: 'reicast'),
  'fmsx': RetroArchCore('fMSX'),
  'freechaf': RetroArchCore('FreeChaF'),
  'freeintv': RetroArchCore('freeintv', olderNames: ['FreeIntv']),
  'frodo': RetroArchCore('Frodo', formerNames: {'frodo'}),
  'fsuae': RetroArchCore('', formerNames: {'FS-UAE'}),
  'fuse': RetroArchCore('Fuse', formerNames: {'FUSE'}),
  'gambatte': RetroArchCore('Gambatte'),
  'gearboy': RetroArchCore('Gearboy'),
  'gearcoleco': RetroArchCore('Gearcoleco', formerNames: {'GearColeco'}),
  'geargrafx': RetroArchCore('Geargrafx'),
  'gearlynx': RetroArchCore('Gearlynx'),
  'gearsystem': RetroArchCore('Gearsystem', formerNames: {'gearsystem'}),
  'genesis_plus_gx': RetroArchCore('Genesis Plus GX'),
  'genesis_plus_gx_wide': RetroArchCore('Genesis Plus GX Wide'),
  'geolith': RetroArchCore('Geolith'),
  'gpsp': RetroArchCore('gpSP', formerNames: {'gpsp'}),
  'gw': RetroArchCore('Game & Watch', formerNames: {'GW'}),
  'handy': RetroArchCore('Handy'),
  'hatari': RetroArchCore('hatari'),
  'hatarib': RetroArchCore('hatarib', olderNames: ['hatariB']),
  // What it was called before July 2026 isn't known, so ours may be right.
  'hbmame': RetroArchCore('MAME', olderNames: ['HBMAME'], ownFolder: 'mame'),
  'higan_sfc': RetroArchCore(
    'higan (Super Famicom Accuracy)',
    formerNames: {'higan'},
  ),
  'higan_sfc_balanced': RetroArchCore(
    'higan (Super Famicom Balanced)',
    formerNames: {'higan balanced'},
  ),
  'holani': RetroArchCore('holani', formerNames: {'Holani'}),
  'ishiiruka': RetroArchCore('Ishiiruka', ownFolder: 'User'),
  'jollycv': RetroArchCore('JollyCV'),
  'kronos': RetroArchCore('Kronos', ownFolder: 'kronos'),
  'mame': RetroArchCore(
    'MAME',
    ownFolder: 'mame',
    formerNames: {'MAME (Current)'},
  ),
  'mame2000': RetroArchCore(
    'MAME 2000',
    ownFolder: 'mame2000',
    suffixFolders: {'.nv': 'nvram', '.hi': 'hi', '.cfg': 'cfg'},
  ),
  'mame2003': RetroArchCore(
    'MAME 2003 (0.78)',
    ownFolder: 'mame2003',
    suffixFolders: _mameSuffixes,
    formerNames: {'MAME 2003'},
  ),
  'mame2003_midway': RetroArchCore('MAME 2003 Midway', ownFolder: 'mame2003'),
  'mame2003_plus': RetroArchCore(
    'MAME 2003-Plus',
    ownFolder: 'mame2003-plus',
    suffixFolders: _mameSuffixes,
    formerNames: {'MAME 2003 Plus'},
  ),
  'mame2010': RetroArchCore('MAME 2010', ownFolder: 'mame2010'),
  'mame2015': RetroArchCore('MAME 2015', ownFolder: 'mame2015'),
  'mame2016': RetroArchCore('MAME 2016', ownFolder: 'mame2016'),
  'mamearcade': RetroArchCore('MAME', ownFolder: 'mame'),
  'mamemess': RetroArchCore(
    'MAME',
    ownFolder: 'mame',
    formerNames: {'MAME/MESS', 'MESS'},
  ),
  'mednafen_gba': RetroArchCore('Beetle GBA'),
  'mednafen_lynx': RetroArchCore('Beetle Lynx'),
  'mednafen_ngp': RetroArchCore('Beetle NeoPop'),
  'mednafen_pce': RetroArchCore('Beetle PCE'),
  'mednafen_pce_fast': RetroArchCore('Beetle PCE Fast'),
  'mednafen_pcfx': RetroArchCore('Beetle PC-FX'),
  'mednafen_psx': RetroArchCore('Beetle PSX'),
  'mednafen_psx_hw': RetroArchCore('Beetle PSX HW'),
  'mednafen_saturn': RetroArchCore('Beetle Saturn'),
  'mednafen_snes': RetroArchCore(
    'Mednafen bSNES',
    formerNames: {'Beetle SNES'},
  ),
  'mednafen_supafaust': RetroArchCore(
    'Beetle Supafaust',
    formerNames: {'Beetle Supepafaust'},
  ),
  'mednafen_supergrafx': RetroArchCore('Beetle SuperGrafx'),
  'mednafen_vb': RetroArchCore('Beetle VB'),
  'mednafen_wswan': RetroArchCore(
    'Beetle WonderSwan',
    formerNames: {'Beetle Cygne'},
  ),
  'melonds': RetroArchCore('melonDS', formerNames: {'MelonDS'}),
  'melondsds': RetroArchCore(
    'melonDS DS',
    ownFolder: 'melonDS DS',
    formerNames: {'MelonDSDS'},
  ),
  'mesen': RetroArchCore('Mesen'),
  'mesen-s': RetroArchCore('Mesen-S'),
  'meteor': RetroArchCore('Meteor GBA', formerNames: {'Meteor'}),
  'mgba': RetroArchCore('mGBA'),
  'mu': RetroArchCore('Mu', formerNames: {'MU'}),
  'mupen64plus_next': RetroArchCore('Mupen64Plus-Next'),
  'mupen64plus_next_gles2': RetroArchCore(
    'Mupen64Plus-Next',
    olderNames: ['Mupen64Plus-Next GLES2', 'Mupen64Plus-Next GLES3'],
    olderNamesNeedProof: true,
  ),
  'mupen64plus_next_gles3': RetroArchCore(
    'Mupen64Plus-Next',
    olderNames: ['Mupen64Plus-Next GLES3', 'Mupen64Plus-Next GLES2'],
    olderNamesNeedProof: true,
  ),
  'nekop2': RetroArchCore('Neko Project II'),
  'neocd': RetroArchCore('NeoCD'),
  'nestopia': RetroArchCore('Nestopia'),
  'np2kai': RetroArchCore('Neko Project II kai'),
  'nside_sfc_balanced': RetroArchCore(
    'higan (Super Famicom Balanced)',
    formerNames: {'nSide Balanced'},
  ),
  'o2em': RetroArchCore('O2EM'),
  'opera': RetroArchCore('Opera', ownFolder: 'opera'),
  'parallel_n64': RetroArchCore('ParaLLEl N64'),
  'pcee2': RetroArchCore('PCEE2', ownFolder: 'pcsx2'),
  'pcem': RetroArchCore('PCem'),
  'pcsx2': RetroArchCore(
    'ParaLLEl PS2',
    olderNames: ['LRPS2', 'pcsx2'],
    formerNames: {'PCSX2'},
  ),
  'pcsx_rearmed': RetroArchCore('PCSX-ReARMed', formerNames: {'PCSX ReARMed'}),
  'picodrive': RetroArchCore('PicoDrive', formerNames: {'Picodrive'}),
  'play': RetroArchCore('Play!'),
  'pokemini': RetroArchCore('PokeMini', formerNames: {'Pokémini'}),
  'potator': RetroArchCore('Potator'),
  'ppsspp': RetroArchCore('PPSSPP', ownFolder: 'PSP'),
  'prosystem': RetroArchCore('ProSystem'),
  'puae': RetroArchCore('PUAE', formerNames: {'puae'}),
  'puae2021': RetroArchCore('PUAE 2021', formerNames: {'puae2021'}),
  'px68k': RetroArchCore('PX68K', formerNames: {'PX68k'}),
  'quasi88': RetroArchCore('QUASI88'),
  'quicknes': RetroArchCore('QuickNES'),
  'race': RetroArchCore('RACE'),
  'retro8': RetroArchCore('retro-8 (alpha)', formerNames: {'Retro8'}),
  'same_cdi': RetroArchCore('SAME_CDI', ownFolder: 'same_cdi'),
  'sameboy': RetroArchCore('SameBoy'),
  'sameduck': RetroArchCore('SameDuck'),
  'scummvm': RetroArchCore('ScummVM'),
  'smsplus': RetroArchCore('SMS Plus GX', formerNames: {'SMS Plus'}),
  'snes9x': RetroArchCore('Snes9x', formerNames: {'snes9x'}),
  'snes9x2002': RetroArchCore('Snes9x 2002'),
  'snes9x2005': RetroArchCore('Snes9x 2005'),
  'snes9x2005_plus': RetroArchCore('Snes9x 2005 Plus'),
  'snes9x2010': RetroArchCore('Snes9x 2010'),
  'stella': RetroArchCore('Stella'),
  'stella2014': RetroArchCore('Stella 2014', formerNames: {'Stella2014'}),
  'stella2023': RetroArchCore('Stella 2023', formerNames: {'Stella2023'}),
  'supermodel': RetroArchCore('Supermodel'),
  'swanstation': RetroArchCore('SwanStation', formerNames: {'Swanstation'}),
  'tgbdual': RetroArchCore('TGB Dual'),
  'tic80': RetroArchCore('TIC-80', formerNames: {'TIC80'}),
  'uzem': RetroArchCore('Uzem'),
  'vba_next': RetroArchCore('VBA Next'),
  'vbam': RetroArchCore('VBA-M'),
  'vboycolor': RetroArchCore('VBoy Color'),
  'vecx': RetroArchCore('VecX', formerNames: {'Vecx'}),
  'vice_x64': RetroArchCore('VICE x64', formerNames: {'vice_x64'}),
  'vice_x64sc': RetroArchCore('VICE x64sc', formerNames: {'vice_x64sc'}),
  'vice_xpet': RetroArchCore('VICE xpet', formerNames: {'Vice XPet'}),
  'vice_xplus4': RetroArchCore('VICE xplus4', formerNames: {'Vice XPlus4'}),
  'vice_xscpu64': RetroArchCore('VICE xscpu64'),
  'vice_xvic': RetroArchCore('VICE xvic', formerNames: {'VICE XVIC'}),
  'virtualjaguar': RetroArchCore('Virtual Jaguar'),
  'virtualxt': RetroArchCore('VirtualXT'),
  'wasm4': RetroArchCore('WASM-4'),
  'x1': RetroArchCore('x1', formerNames: {'X1'}),
  'yabasanshiro': RetroArchCore('YabaSanshiro', ownFolder: 'yabasanshiro'),
  'yabause': RetroArchCore('Yabause'),
};
