import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/retroarch_config_model.dart';
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/models/sync_record.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/emulator_repository.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/repositories/sync_repository.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/retroarch_config_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/engine/game_save_layout.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/save_pairing.dart';
import 'package:neostation/sync/engine/sync_record_store.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/sync/save_layout_gatherer.dart';
import 'package:neostation/utils/launch_save_placement.dart';
import 'package:path/path.dart' as p;

import 'database_test_helper.dart';
import 'support/memory_sync_record_store.dart';

/// Where today's RomM sync puts and takes a game's saves, against the save
/// sync engine's layout: one table of cases, each run through both, from the
/// placement tests (`romm_retroarch_save_folders_test`,
/// `romm_standalone_folder_download_test`, `romm_retroarch_system_cards_test`,
/// `neosync_retroarch_cards_test`, `neosync_retroarch_system_cards_test`).
/// They answer alike, except where a case gives the layout's own answer and
/// the reason.

// Why the two differ. The first three are the decisions NEO-379 was given.
const _launchDecides =
    'the emulator the game launches with decides, with the '
    'folder FBNeo and MAME make';
const _noFolder = 'a standalone emulator with no save folder set syncs nothing';
const _oldSorting =
    'the only copy is where an older sorting put it: RetroArch doesn\'t '
    'read it';
// Follow from the plan's rules.
// The engine takes a new save's empty place as proof that it isn't here.
const _notSure =
    'a new save goes exactly where the emulator writes it, or nowhere: here '
    'that isn\'t known';
const _notShown =
    'settings not read: a new save goes only where the disk shows RetroArch '
    'puts them';
const _oldName =
    'a lone copy written since its last sync, or never synced, is the save '
    'wherever it is, so it is the one replaced';
const _othersFolder = 'a folder known to be another system\'s holds its saves';
const _changedSince =
    'settings not read, and the older copy changed since its sync: which is '
    'the save can\'t be told';
const _newestWins = 'settings not read and no record: the newest copy is it';
const _olderVersions =
    'RetroArch\'s own default for sorting by core differs between versions';
const _namedByOverride =
    'the override names that folder, so it isn\'t another system\'s';
const _overrideUnsure =
    'an override sorts otherwise, and the save has two copies: which one '
    'RetroArch uses can\'t be told, so neither is touched';
const _oneGoesUp =
    'one copy is the save, where today sends our own download as well';
const _oneCopy =
    'settings not read: one copy is the save, where today writes them all';
const _unknownFolder =
    'nothing says whose the folder is, so its lone copy is the save';

/// A file on disk before the sync: how many hours old, and whether it was
/// synced before and changed since. Its content is its own path.
class _File {
  const _File(this.path, {this.age = 24, this.synced, this.changed = false});
  final String path;
  final int age;
  final bool? synced;
  final bool changed;
}

class _Case {
  const _Case(
    this.name, {
    this.system = 'snes',
    this.launch = 'snes.ra.bsnes',
    this.byCore = false,
    this.byContent = false,
    this.read = true,
    this.hasSortKeys = true,
    this.ignoreCase,
    this.files = const [],
    this.folders = const [],
    this.custom = const {},
    this.systemFolder = 'system',
    this.savesInContent = false,
    this.overrides = const {},
    this.server,
    required this.today,
    this._layout = _same,
    this.why,
  });

  final String name;
  final String system;

  /// The emulator the game launches with; null when it can't be told.
  final String? launch;

  /// Both kinds alike.
  final bool byCore;
  final bool byContent;
  final bool read;

  /// Whether the settings read say how files are sorted by core.
  final bool hasSortKeys;
  final bool? ignoreCase;
  final List<_File> files;

  /// Empty folders.
  final List<String> folders;
  final Map<String, String> custom;
  final String? systemFolder;
  final bool savesInContent;

  /// RetroArch's override files, by path under its `config` folder.
  final Map<String, String> overrides;

  /// With a name, the server has a newer copy: the answers are the path it is
  /// written to (all of them, should it be several). With none, it has nothing: the answers are the files sent.
  final String? server;
  final Object? today;
  final Object? _layout;
  final String? why;

  static const _same = Object();
  Object? get layout => identical(_layout, _same) ? today : _layout;
}

/// Said by the layout side when it leaves the save alone.
const _leftAlone = 'left alone';

final _cases = [
  // ── romm_retroarch_save_folders: a save not here yet ──
  _Case('no sorting', server: 'Game.srm', today: 'saves/Game.srm'),
  _Case(
    'content sorting',
    byContent: true,
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
  ),
  _Case(
    'core sorting',
    byCore: true,
    server: 'Game.srm',
    today: 'saves/bsnes/Game.srm',
  ),
  _Case(
    'both sortings',
    byCore: true,
    byContent: true,
    server: 'Game.srm',
    today: 'saves/snes/bsnes/Game.srm',
  ),
  _Case(
    'both sortings, a launch emulator that can\'t be told',
    launch: null,
    byCore: true,
    byContent: true,
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
    layout: null,
    why: _notSure,
  ),
  _Case(
    'a state, both sortings',
    byCore: true,
    byContent: true,
    server: 'Game.state.auto',
    today: 'states/snes/bsnes/Game.state.auto',
  ),
  _Case(
    'the core folder the game\'s other saves are in wins',
    byCore: true,
    byContent: true,
    files: [_File('saves/snes/Snes9x/Game.rtc')],
    server: 'Game.srm',
    today: 'saves/snes/Snes9x/Game.srm',
    layout: 'saves/snes/bsnes/Game.srm',
    why: _launchDecides,
  ),
  _Case(
    'a core folder from another sorting is not taken',
    byCore: true,
    byContent: true,
    files: [_File('saves/Snes9x/Game.rtc')],
    server: 'Game.srm',
    today: 'saves/snes/bsnes/Game.srm',
  ),
  _Case(
    'a two-level folder is not taken with core sorting alone',
    byCore: true,
    files: [_File('saves/snes/Snes9x/Game.rtc')],
    server: 'Game.srm',
    today: 'saves/bsnes/Game.srm',
  ),
  _Case(
    'a core folder under another content folder is not taken',
    byCore: true,
    byContent: true,
    files: [_File('saves/old/Snes9x/Game.rtc')],
    server: 'Game.srm',
    today: 'saves/snes/bsnes/Game.srm',
  ),
  // ── A save already here ──
  _Case(
    'replaced where it is, content sorting',
    byContent: true,
    files: [_File('saves/snes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
  ),
  _Case(
    'a copy RetroArch no longer reads gets nothing',
    files: [_File('saves/snes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
  ),
  _Case(
    'a root save goes to the content folder once sorted by it',
    byContent: true,
    files: [_File('saves/Game.srm')],
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
  ),
  _Case(
    'a root copy beside the one read',
    byContent: true,
    files: [_File('saves/Game.srm', age: 1), _File('saves/snes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
  ),
  _Case(
    'sorting off, the root copy is the save',
    files: [_File('saves/snes/Game.srm', age: 1), _File('saves/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
  ),
  _Case(
    'another system\'s namesake is not written over, core sorting',
    byCore: true,
    files: [
      _File('saves/Gambatte/Game.srm', age: 1),
      _File('saves/Snes9x/Game.srm'),
    ],
    server: 'Game.srm',
    today: 'saves/Snes9x/Game.srm',
  ),
  _Case(
    'another system\'s namesake alone, core sorting',
    byCore: true,
    files: [_File('saves/Gambatte/Game.srm')],
    server: 'Game.srm',
    today: 'saves/bsnes/Game.srm',
  ),
  _Case(
    'another game\'s namesake is not written over, content sorting',
    byContent: true,
    files: [_File('saves/nes/Game.srm', age: 1), _File('saves/snes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
  ),
  _Case(
    'a core folder no system has is this game\'s',
    byCore: true,
    files: [_File('saves/Snes9x Renamed/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Snes9x Renamed/Game.srm',
  ),
  _Case(
    'sorting off, a folder nothing knows',
    files: [_File('saves/backup/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: 'saves/backup/Game.srm',
    why: _unknownFolder,
  ),
  // ── Settings not read ──
  _Case(
    'not read: replaced in the content folder',
    read: false,
    files: [_File('saves/snes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
  ),
  _Case(
    'not read: a state replaced in the content folder',
    read: false,
    files: [_File('states/snes/Game.state.auto')],
    server: 'Game.state.auto',
    today: 'states/snes/Game.state.auto',
  ),
  _Case(
    'not read: replaced in the launch core\'s folder',
    read: false,
    files: [_File('saves/bsnes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/bsnes/Game.srm',
  ),
  _Case(
    'not read: replaced in the core\'s folder in the content folder',
    read: false,
    files: [_File('saves/snes/bsnes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/snes/bsnes/Game.srm',
  ),
  _Case(
    'not read: another system\'s folder is not written over',
    read: false,
    files: [_File('saves/nes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _notShown,
  ),
  _Case(
    'not read: into the launch core\'s folder in use',
    read: false,
    files: [_File('saves/bsnes/Other.srm')],
    server: 'Game.srm',
    today: 'saves/bsnes/Game.srm',
  ),
  _Case(
    'not read: into the core\'s folder in the content folder in use',
    read: false,
    files: [
      _File('saves/bsnes/Other.srm'),
      _File('saves/snes/bsnes/Other.srm'),
    ],
    server: 'Game.srm',
    today: 'saves/snes/bsnes/Game.srm',
  ),
  _Case(
    'not read: other folders say nothing',
    read: false,
    files: [_File('saves/Snes9x/Other.srm'), _File('saves/snes/Other.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _notShown,
  ),
  _Case(
    'not read: an empty core folder is no sign',
    read: false,
    folders: ['saves/bsnes', 'saves/snes/bsnes'],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _notShown,
  ),
  _Case(
    'not read: a state doesn\'t look in the saves folder',
    read: false,
    files: [_File('saves/bsnes/Other.srm')],
    server: 'Game.state.auto',
    today: 'states/Game.state.auto',
    layout: null,
    why: _notShown,
  ),
  _Case(
    'not read: launch emulator not told, a core folder in use',
    launch: null,
    read: false,
    files: [_File('saves/bsnes/Other.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _notSure,
  ),
  _Case(
    'not read: a core folder in its own letter case, where case is ignored',
    read: false,
    ignoreCase: true,
    files: [_File('saves/BSNES/Other.srm')],
    server: 'Game.srm',
    today: 'saves/BSNES/Game.srm',
  ),
  _Case(
    'not read: a core folder in another letter case, where case counts',
    read: false,
    ignoreCase: false,
    files: [_File('saves/BSNES/Other.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _notShown,
  ),
  _Case(
    'not read: an older root copy as last synced is left out',
    read: false,
    files: [
      _File('saves/snes/Game.srm', age: 1, synced: true),
      _File('saves/Game.srm', synced: true),
    ],
    server: 'Game.srm',
    today: 'saves/snes/Game.srm',
  ),
  _Case(
    'not read: a newer root copy is the save, even as last synced',
    read: false,
    files: [
      _File('saves/Game.srm', age: 1, synced: true),
      _File('saves/snes/Game.srm', age: 72, synced: true),
    ],
    server: 'Game.srm',
    today: 'saves/Game.srm and saves/snes/Game.srm',
    layout: 'saves/Game.srm',
    why: _oneCopy,
  ),
  _Case(
    'not read: an older root copy changed since its sync',
    read: false,
    files: [
      _File('saves/snes/Game.srm', age: 1, synced: true),
      _File('saves/Game.srm', synced: true, changed: true),
    ],
    server: 'Game.srm',
    today: 'saves/Game.srm and saves/snes/Game.srm',
    layout: _leftAlone,
    why: _changedSince,
  ),
  _Case(
    'not read: an older root copy with no record',
    read: false,
    files: [_File('saves/snes/Game.srm', age: 1), _File('saves/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm and saves/snes/Game.srm',
    layout: 'saves/snes/Game.srm',
    why: _newestWins,
  ),
  // ── FBNeo and MAME ──
  _Case(
    'an FBNeo save, no sorting',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    server: 'Game.fs',
    today: 'saves/fbneo/Game.fs',
  ),
  _Case(
    'an FBNeo save, core sorting',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    byCore: true,
    server: 'Game.fs',
    today: 'saves/FinalBurn Neo/fbneo/Game.fs',
  ),
  _Case(
    'an FBNeo state, core sorting',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    byCore: true,
    server: 'Game.state',
    today: 'states/FinalBurn Neo/Game.state',
  ),
  _Case(
    'an FBNeo save where the app put it before, as last synced',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    files: [_File('saves/Game.fs', synced: true)],
    server: 'Game.fs',
    today: 'saves/fbneo/Game.fs',
  ),
  _Case(
    'an FBNeo save where the app put it before',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    files: [_File('saves/Game.fs')],
    server: 'Game.fs',
    today: 'saves/Game.fs',
  ),
  _Case(
    'an FBNeo save where the app put it before, changed since its sync',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    files: [_File('saves/Game.fs', synced: true, changed: true)],
    server: 'Game.fs',
    today: 'saves/Game.fs',
  ),
  // As tried on an Android handheld (NEO-414), where letter case doesn't
  // count: the core's own `fbneo` is also what our wrong name for it made.
  _Case(
    'an FBNeo nvram save, core sorting',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    ignoreCase: true,
    byCore: true,
    server: 'Game.nv',
    today: 'saves/FinalBurn Neo/fbneo/Game.nv',
  ),
  _Case(
    'an FBNeo save in the folder our wrong name made, as last synced',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    ignoreCase: true,
    byCore: true,
    files: [_File('saves/FBNeo/Game.nv', synced: true)],
    server: 'Game.nv',
    today: 'saves/FinalBurn Neo/fbneo/Game.nv',
  ),
  _Case(
    'an FBNeo save in a ROM folder called as the core\'s own, as last synced',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    ignoreCase: true,
    byContent: true,
    files: [_File('saves/fbneo/Game.nv', synced: true)],
    server: 'Game.nv',
    today: 'saves/fbneo/fbneo/Game.nv',
  ),
  _Case(
    'an FBNeo save in a ROM folder called as the core\'s own, both sortings',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    ignoreCase: true,
    byCore: true,
    byContent: true,
    files: [_File('saves/fbneo/Game.nv', synced: true)],
    server: 'Game.nv',
    today: 'saves/fbneo/FinalBurn Neo/fbneo/Game.nv',
  ),
  _Case(
    'an FBNeo save going up, sorting turned off by an override',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    ignoreCase: true,
    byCore: true,
    overrides: {
      'FinalBurn Neo/FinalBurn Neo.cfg': 'sort_savefiles_enable = "false"',
    },
    files: [
      _File('saves/fbneo/Game.nv', age: 1, synced: true, changed: true),
      _File('saves/FinalBurn Neo/fbneo/Game.nv', synced: true),
    ],
    today: {'saves/fbneo/Game.nv', 'saves/FinalBurn Neo/fbneo/Game.nv'},
    layout: <String>{},
    why: _overrideUnsure,
  ),
  _Case(
    'an FBNeo battery save, which RetroArch writes itself',
    system: 'fbneo',
    launch: 'fbneo.ra.fbneo',
    server: 'Game.srm',
    today: 'saves/Game.srm',
  ),
  for (final (name, suffix) in [('nvram', '.nv'), ('high scores', '.hi')]) ...[
    _Case(
      'MAME $name, not here yet',
      system: 'mame',
      launch: 'mame.ra.mame',
      server: 'Game$suffix',
      today: 'saves/Game$suffix',
      layout: null,
      why: _notSure,
    ),
    _Case(
      'MAME $name, in the core\'s folder for them',
      system: 'mame',
      launch: 'mame.ra.mame',
      files: [_File('saves/mame/$name/Game$suffix')],
      server: 'Game$suffix',
      today: 'saves/Game$suffix',
      layout: 'saves/mame/$name/Game$suffix',
      why: _launchDecides,
    ),
  ],
  // ── Core names ──
  _Case(
    'a core we name wrongly',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    server: 'Game.srm',
    today: 'saves/PCSX-ReARMed/Game.srm',
  ),
  _Case(
    'a save in the folder our wrong name made, as last synced',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [_File('saves/PCSX ReARMed/Game.srm', synced: true)],
    server: 'Game.srm',
    today: 'saves/PCSX-ReARMed/Game.srm',
  ),
  _Case(
    'a save in the folder our wrong name made',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [_File('saves/PCSX ReARMed/Game.srm')],
    server: 'Game.srm',
    today: 'saves/PCSX ReARMed/Game.srm',
  ),
  _Case(
    'a save in the folder our wrong name made, changed since its sync',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [_File('saves/PCSX ReARMed/Game.srm', synced: true, changed: true)],
    server: 'Game.srm',
    today: 'saves/PCSX ReARMed/Game.srm',
  ),
  _Case(
    'a save in the folder our wrong name made, going up, as last synced',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [_File('saves/PCSX ReARMed/Game.srm', synced: true)],
    today: <String>{},
  ),
  _Case(
    'a save in the folder our wrong name made, going up',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [_File('saves/PCSX ReARMed/Game.srm')],
    today: {'saves/PCSX ReARMed/Game.srm'},
  ),
  _Case(
    'a save in the folder our wrong name made, going up, changed since its sync',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [_File('saves/PCSX ReARMed/Game.srm', synced: true, changed: true)],
    today: {'saves/PCSX ReARMed/Game.srm'},
  ),
  _Case(
    'the real folder beside the one our wrong name made',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [
      _File('saves/PCSX ReARMed/Game.srm', age: 1),
      _File('saves/PCSX-ReARMed/Game.srm'),
    ],
    server: 'Game.srm',
    today: 'saves/PCSX-ReARMed/Game.srm',
  ),
  _Case(
    'a core whose name isn\'t known, sorted by core',
    system: 'ps1',
    launch: 'ps1.ra.duckstation',
    byCore: true,
    server: 'Game.srm',
    today: 'saves/Duckstation/Game.srm',
    layout: null,
    why: _notSure,
  ),
  _Case(
    'a core whose name isn\'t known, its folder shown by another save',
    system: 'ps1',
    launch: 'ps1.ra.duckstation',
    byCore: true,
    files: [_File('saves/DuckStation/Game.rtc')],
    server: 'Game.srm',
    today: 'saves/DuckStation/Game.srm',
  ),
  _Case(
    'a core whose name isn\'t known, unsorted',
    system: 'ps1',
    launch: 'ps1.ra.duckstation',
    server: 'Game.srm',
    today: 'saves/Game.srm',
  ),
  _Case(
    'a MAME 2003-Plus save, not here yet',
    system: 'mame',
    launch: 'mame.ra.mame2003_plus',
    byCore: true,
    server: 'Game.nv',
    today: 'saves/MAME 2003-Plus/mame2003-plus/nvram/Game.nv',
  ),
  _Case(
    'a MAME 2003-Plus save goes up, not the copy beside its folder',
    system: 'mame',
    launch: 'mame.ra.mame2003_plus',
    files: [
      _File('saves/mame2003-plus/hi/Game.hi'),
      _File('saves/Game.hi', age: 1),
    ],
    today: {'saves/mame2003-plus/hi/Game.hi'},
  ),
  _Case(
    'a core with no name is never sorted',
    system: 'amiga',
    launch: 'amiga.ra.fsuae',
    byCore: true,
    byContent: true,
    server: 'Game.srm',
    today: 'saves/Game.srm',
  ),
  _Case(
    'a renamed core, neither folder there',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    byCore: true,
    server: 'Game.srm',
    today: 'saves/ParaLLEl PS2/Game.srm',
  ),
  for (final read in [true, false])
    _Case(
      'a renamed core, its older folder in use, settings read $read',
      system: 'ps2',
      launch: 'ps2.ra.lrps2',
      byCore: true,
      read: read,
      files: [_File('saves/LRPS2/Other.srm')],
      server: 'Game.srm',
      today: 'saves/LRPS2/Game.srm',
    ),
  _Case(
    'a renamed core, a save in its older folder',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    byCore: true,
    files: [_File('saves/LRPS2/Game.srm')],
    server: 'Game.srm',
    today: 'saves/LRPS2/Game.srm',
  ),
  _Case(
    'a renamed core, a save in its older folder beside its present '
    'one, as last synced',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    byCore: true,
    files: [
      _File('saves/LRPS2/Game.srm', synced: true),
      _File('saves/ParaLLEl PS2/Other.srm'),
    ],
    server: 'Game.srm',
    today: 'saves/ParaLLEl PS2/Game.srm',
  ),
  _Case(
    'a renamed core, a save in its older folder beside its present one',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    byCore: true,
    files: [
      _File('saves/LRPS2/Game.srm'),
      _File('saves/ParaLLEl PS2/Other.srm'),
    ],
    server: 'Game.srm',
    today: 'saves/ParaLLEl PS2/Game.srm',
    layout: 'saves/LRPS2/Game.srm',
    why: _oldName,
  ),
  _Case(
    'a renamed core, a save in its older folder beside its present one, '
    'going up',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    byCore: true,
    files: [
      _File('saves/LRPS2/Game.srm'),
      _File('saves/ParaLLEl PS2/Other.srm'),
    ],
    today: {'saves/LRPS2/Game.srm'},
  ),
  // ── Overrides ──
  for (final (name, file) in [
    ('the core\'s', 'bsnes/bsnes.cfg'),
    ('the content folder\'s', 'bsnes/snes.cfg'),
    ('the game\'s', 'bsnes/Game.cfg'),
  ])
    _Case(
      '$name override sorts otherwise',
      overrides: {file: 'sort_savefiles_enable = "true"'},
      server: 'Game.srm',
      today: 'saves/Game.srm',
      layout: null,
      why: _notSure,
    ),
  _Case(
    'an override that moves states only',
    overrides: {'bsnes/bsnes.cfg': 'savestate_directory = "/elsewhere"'},
    server: 'Game.srm',
    today: 'saves/Game.srm',
  ),
  _Case(
    'an override of another core, or of nothing that matters',
    overrides: {
      'Snes9x/Snes9x.cfg': 'sort_savefiles_enable = "true"',
      'bsnes/bsnes.cfg': 'sort_savefiles_enable = "false"\nvideo_smooth = "1"',
    },
    server: 'Game.srm',
    today: 'saves/Game.srm',
  ),
  _Case(
    'an override, and the save\'s one file',
    overrides: {'bsnes/bsnes.cfg': 'sort_savefiles_enable = "true"'},
    files: [_File('saves/bsnes/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: 'saves/bsnes/Game.srm',
    why: 'the override says why it is there',
  ),
  _Case(
    'an override to another system\'s folder, the save there',
    overrides: {'bsnes/bsnes.cfg': 'savefile_directory = "{saves}/gb"'},
    files: [_File('saves/gb/Game.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: 'saves/gb/Game.srm',
    why: _namedByOverride,
  ),
  _Case(
    'an override to another system\'s folder, going up',
    overrides: {'bsnes/bsnes.cfg': 'savefile_directory = "{saves}/gb"'},
    files: [_File('saves/gb/Game.srm')],
    today: {'saves/gb/Game.srm'},
  ),
  _Case(
    'an override to one system\'s folder, a namesake in another\'s',
    overrides: {'bsnes/bsnes.cfg': 'savefile_directory = "{saves}/gb"'},
    files: [_File('saves/nes/Game.srm')],
    today: {'saves/nes/Game.srm'},
    layout: <String>{},
    why: _othersFolder,
  ),
  // ── Beside the one RetroArch reads, as we left it ──
  _Case(
    'a save in the folder our wrong name made, changed after our copy',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [
      _File('saves/PCSX ReARMed/Game.srm', age: 1, synced: true, changed: true),
      _File('saves/PCSX-ReARMed/Game.srm', age: 24, synced: true),
    ],
    today: {'saves/PCSX ReARMed/Game.srm', 'saves/PCSX-ReARMed/Game.srm'},
    layout: {'saves/PCSX ReARMed/Game.srm'},
    why: _oneGoesUp,
  ),
  _Case(
    'a save in the folder our wrong name made, changed before our copy',
    system: 'ps1',
    launch: 'ps1.ra.pcsx_rearmed',
    byCore: true,
    files: [
      _File(
        'saves/PCSX ReARMed/Game.srm',
        age: 24,
        synced: true,
        changed: true,
      ),
      _File('saves/PCSX-ReARMed/Game.srm', age: 1, synced: true),
    ],
    today: {'saves/PCSX-ReARMed/Game.srm'},
  ),
  _Case(
    'an override added after the first sync: the copy left behind',
    overrides: {'bsnes/bsnes.cfg': 'savefile_directory = "{saves}/gb"'},
    files: [
      _File('saves/Game.srm', synced: true),
      _File('saves/gb/Game.srm', age: 1),
    ],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: 'saves/gb/Game.srm',
    why: _namedByOverride,
  ),
  // ── Settings with no key for core sorting ──
  _Case(
    'no sort key: a save not here yet',
    hasSortKeys: false,
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _olderVersions,
  ),
  _Case(
    'no sort key: into the launch core\'s folder in use',
    hasSortKeys: false,
    files: [_File('saves/bsnes/Other.srm')],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: 'saves/bsnes/Game.srm',
    why: _olderVersions,
  ),
  _Case(
    'no sort key: the core folder\'s copy goes up',
    hasSortKeys: false,
    files: [_File('saves/bsnes/Game.srm')],
    today: {'saves/bsnes/Game.srm'},
  ),
  _Case(
    'not read: only our own download in the root',
    read: false,
    files: [_File('saves/Other.srm', synced: true)],
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _notShown,
  ),
  _Case(
    'saves kept beside the content',
    savesInContent: true,
    server: 'Game.srm',
    today: 'saves/Game.srm',
    layout: null,
    why: _notSure,
  ),
  // ── Shared cards ──
  _Case(
    'a PS2 card, core set up',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    folders: ['system/pcsx2'],
    server: 'Mcd001.ps2',
    today: 'system/pcsx2/memcards/Mcd001.ps2',
  ),
  _Case(
    'a Dreamcast card, core set up',
    system: 'dc',
    launch: 'dc.ra.flycast',
    folders: ['system/dc'],
    server: 'vmu_save_A1.bin',
    today: 'system/dc/vmu_save_A1.bin',
  ),
  _Case(
    'a PS2 card, core set up, a copy in the saves folder',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    folders: ['system/pcsx2'],
    files: [_File('saves/PS2/Mcd001.ps2')],
    server: 'Mcd001.ps2',
    today: 'system/pcsx2/memcards/Mcd001.ps2',
  ),
  _Case(
    'a PS2 card, core not set up',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    server: 'Mcd001.ps2',
    today: 'saves/Mcd001.ps2',
  ),
  _Case(
    'a PS2 card, RetroArch\'s system folder not known',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    systemFolder: null,
    server: 'Mcd001.ps2',
    today: 'saves/Mcd001.ps2',
  ),
  _Case(
    'a game\'s own PS2 card stays in the saves folder',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    folders: ['system/pcsx2'],
    server: 'Game.ps2',
    today: 'saves/Game.ps2',
  ),
  _Case(
    'the card folder\'s card goes up, not a copy elsewhere',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    files: [
      _File('system/pcsx2/memcards/Mcd001.ps2'),
      _File('saves/Mcd001.ps2', age: 1),
    ],
    today: {'system/pcsx2/memcards/Mcd001.ps2'},
  ),
  _Case(
    'a custom folder set to the card folder: still the core\'s card',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    custom: {'ps2.standalone': 'system/pcsx2/memcards'},
    files: [_File('system/pcsx2/memcards/Mcd001.ps2')],
    today: {'system/pcsx2/memcards/Mcd001.ps2'},
  ),
  // ── Standalone emulators ──
  _Case(
    'a standalone emulator\'s folder',
    system: 'ps2',
    launch: 'ps2.standalone',
    custom: {'ps2.standalone': 'sa'},
    folders: ['sa'],
    server: 'Mcd001.ps2',
    today: 'sa/Mcd001.ps2',
  ),
  _Case(
    'a save in a subfolder of it',
    system: 'ps2',
    launch: 'ps2.standalone',
    custom: {'ps2.standalone': 'sa'},
    files: [_File('sa/a/b/Mcd001.ps2')],
    server: 'Mcd001.ps2',
    today: 'sa/a/b/Mcd001.ps2',
  ),
  _Case(
    'a copy in RetroArch\'s folder doesn\'t take the download',
    system: 'ps2',
    launch: 'ps2.standalone',
    custom: {'ps2.standalone': 'sa'},
    files: [_File('saves/Mcd001.ps2')],
    folders: ['sa'],
    server: 'Mcd001.ps2',
    today: 'sa/Mcd001.ps2',
  ),
  _Case(
    'a save state for a standalone emulator',
    system: 'ps2',
    launch: 'ps2.standalone',
    custom: {'ps2.standalone': 'sa'},
    folders: ['sa'],
    server: 'Game.state',
    today: null,
  ),
  _Case(
    'a standalone emulator with no folder gets nothing',
    system: 'ps2',
    launch: 'ps2.standalone',
    server: 'Mcd001.ps2',
    today: null,
  ),
  _Case(
    'a RetroArch game, a card in a standalone emulator\'s folder',
    system: 'ps2',
    launch: 'ps2.ra.lrps2',
    custom: {'ps2.standalone': 'sa'},
    files: [_File('sa/Mcd001.ps2')],
    server: 'Mcd001.ps2',
    today: 'sa/Mcd001.ps2',
    layout: 'saves/Mcd001.ps2',
    why: _launchDecides,
  ),
  // ── What goes up ──
  _Case(
    'a root save goes up',
    files: [_File('saves/Game.srm')],
    today: {'saves/Game.srm'},
  ),
  _Case(
    'another content folder\'s namesake doesn\'t go up',
    byContent: true,
    files: [_File('saves/nes/Game.srm')],
    today: <String>{},
  ),
  _Case(
    'another system\'s core\'s namesake doesn\'t go up',
    byCore: true,
    files: [_File('saves/Gambatte/Game.srm')],
    today: <String>{},
  ),
  _Case(
    'content sorting, a root copy alone',
    byContent: true,
    files: [_File('saves/Game.srm')],
    today: {'saves/Game.srm'},
    layout: <String>{},
    why: _oldSorting,
  ),
  _Case(
    'core sorting, a root copy alone',
    byCore: true,
    files: [_File('saves/Game.srm')],
    today: {'saves/Game.srm'},
    layout: <String>{},
    why: _oldSorting,
  ),
  _Case(
    'core sorting, a copy in the content folder alone',
    byCore: true,
    files: [_File('saves/snes/Game.srm')],
    today: {'saves/snes/Game.srm'},
    layout: <String>{},
    why: _oldSorting,
  ),
  _Case(
    'sorting off, a copy in a core\'s folder alone',
    files: [_File('saves/Snes9x/Game.srm')],
    today: {'saves/Snes9x/Game.srm'},
    layout: <String>{},
    why: _oldSorting,
  ),
  _Case(
    'sorting off, a copy in both sortings\' folder alone',
    files: [_File('saves/snes/bsnes/Game.srm')],
    today: {'saves/snes/bsnes/Game.srm'},
    layout: <String>{},
    why: _oldSorting,
  ),
  _Case(
    'sorting off, a namesake in another system\'s folder',
    files: [_File('saves/nes/Game.srm')],
    today: {'saves/nes/Game.srm'},
    layout: <String>{},
    why: _othersFolder,
  ),
  _Case(
    'not read, a namesake in another system\'s folder',
    read: false,
    files: [_File('saves/nes/Game.srm')],
    today: {'saves/nes/Game.srm'},
    layout: <String>{},
    why: _othersFolder,
  ),
  _Case(
    'sorting off, a folder nothing knows, going up',
    files: [_File('saves/backup/Game.srm')],
    today: {'saves/backup/Game.srm'},
  ),
  _Case(
    'a standalone emulator with no folder, a copy in RetroArch\'s',
    system: 'ps2',
    launch: 'ps2.standalone',
    files: [_File('saves/Mcd001.ps2')],
    today: {'saves/Mcd001.ps2'},
    layout: <String>{},
    why: _noFolder,
  ),
  _Case(
    'a RetroArch game, a save in a standalone emulator\'s folder',
    custom: {'snes.standalone': 'sa'},
    files: [_File('sa/Game.srm')],
    today: {'sa/Game.srm'},
    layout: <String>{},
    why: _launchDecides,
  ),
];

class _Server extends RommService {
  final assets = <RommAsset>[];
  final sent = <String>{};

  @override
  bool get playtimeSyncAvailable => false;
  @override
  Future<List<RommAsset>> listSaves({required int romId}) async => [
    for (final a in assets)
      if (!a.isState) a,
  ];
  @override
  Future<List<RommAsset>> listAllSaves() => listSaves(romId: 1);
  @override
  Future<List<RommAsset>> listStates({required int romId}) async => [
    for (final a in assets)
      if (a.isState) a,
  ];
  @override
  Future<Uint8List> downloadAssetByPath(String downloadPath) async =>
      Uint8List.fromList('NEW'.codeUnits);
  @override
  Future<RommAsset> uploadSave(
    int romId,
    File file, {
    String? emulator,
    String? slot,
    String? deviceId,
    bool overwrite = true,
  }) async {
    // A file's content is its own path.
    sent.add(file.readAsStringSync());
    return RommAsset(
      id: 99,
      fileName: p.basename(file.path),
      fileSizeBytes: 1,
      isState: false,
      updatedAt: DateTime.now().toUtc(),
      downloadPath: 'x',
    );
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final helper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late Directory tmp;

  const roms = {
    'snes': 'Game.sfc',
    'fbneo': 'Game.zip',
    'mame': 'Game.zip',
    'ps1': 'Game.cue',
    'amiga': 'Game.adf',
    'ps2': 'Game.iso',
    'dc': 'Game.gdi',
  };
  GameModel gameOf(String system) => GameModel(
    romname: roms[system]!,
    realname: 'Game',
    name: 'Game',
    year: '',
    developer: '',
    publisher: '',
    genre: '',
    players: '',
    rating: 0,
    romPath: '/roms/$system/${roms[system]}',
    systemFolderName: system,
    cloudSyncEnabled: true,
  );

  setUp(() async {
    db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppRommRomMapTableSql);
    tmp = await Directory.systemTemp.createTemp('save_layout_parity_');
    for (final folder in ['saves', 'states', 'system']) {
      Directory(p.join(tmp.path, folder)).createSync();
    }
    await db.execute(
      "INSERT INTO app_os (id, name) VALUES (1, '${SqliteService.getCurrentOs()}')",
    );
    for (final system in [...roms.keys, 'nes', 'gb']) {
      await db.execute(
        'INSERT INTO app_systems (id, real_name, folder_name, neosync_json) '
        'VALUES (?, ?, ?, ?)',
        [
          system,
          system,
          system,
          '{"sync": true, "android_sync_folder": ["{SYNC_DIR}"], '
              '"windows_sync_folder": ["{SYNC_DIR}"], '
              '"linux_sync_folder": ["{SYNC_DIR}"], '
              '"macos_sync_folder": ["{SYNC_DIR}"]}',
        ],
      );
    }
    for (final MapEntry(key: system, value: rom) in roms.entries) {
      await db.execute(
        'INSERT INTO app_system_extensions (system_id, extension) '
        'VALUES (?, ?)',
        [system, p.extension(rom).substring(1)],
      );
      await db.execute(
        'INSERT INTO user_roms (filename, rom_path, app_system_id, '
        'cloud_sync_enabled) VALUES (?, ?, ?, 1)',
        [rom, '/roms/$system/$rom', system],
      );
      await RommSaveMapRepository.putMapping(
        source: RommLinkSource.download,
        romname: rom,
        systemFolder: system,
        rommRomId: 1,
      );
    }
    for (final (system, id, name, standalone, core) in [
      ('snes', 'snes.ra.bsnes', 'RetroArch bsnes', 0, 'bsnes'),
      ('snes', 'snes.ra.snes9x', 'RetroArch Snes9x', 0, 'snes9x'),
      ('snes', 'snes.standalone', 'Standalone Snes', 1, null),
      ('gb', 'gb.ra.gambatte', 'RetroArch Gambatte', 0, 'gambatte'),
      ('fbneo', 'fbneo.ra.fbneo', 'RetroArch FBNeo', 0, 'fbneo'),
      ('ps2', 'ps2.ra.lrps2', 'RetroArch LRPS2', 0, 'pcsx2'),
      ('ps2', 'ps2.standalone', 'Standalone PS2', 1, null),
      ('mame', 'mame.ra.mame', 'RetroArch MAME', 0, 'mame'),
      (
        'mame',
        'mame.ra.mame2003_plus',
        'RetroArch MAME 2003 Plus',
        0,
        'mame2003_plus',
      ),
      ('amiga', 'amiga.ra.fsuae', 'RetroArch FS-UAE', 0, 'fsuae'),
      (
        'ps1',
        'ps1.ra.pcsx_rearmed',
        'RetroArch PCSX ReARMed',
        0,
        'pcsx_rearmed',
      ),
      ('ps1', 'ps1.ra.duckstation', 'RetroArch Duckstation', 0, 'duckstation'),
      ('dc', 'dc.ra.flycast', 'RetroArch Flycast', 0, 'flycast'),
    ]) {
      await db.execute(
        'INSERT INTO app_emulators (system_id, os_id, name, '
        'unique_identifier, is_standalone, core_filename) '
        'VALUES (?, 1, ?, ?, ?, ?)',
        [
          system,
          name,
          id,
          standalone,
          core == null ? null : '${core}_libretro.so',
        ],
      );
    }
  });

  tearDown(() async {
    RomMSyncProvider.debugFoldersIgnoreCase = null;
    RetroArchConfigService().clearCache();
    await helper.tearDown();
    await tmp.delete(recursive: true);
  });

  String at(String relative) => p.joinAll([tmp.path, ...relative.split('/')]);
  String shown(String path) =>
      p.relative(path, from: tmp.path).replaceAll('\\', '/');

  RetroArchConfig configOf(_Case c) => RetroArchConfig(
    configPath: c.read ? at('retroarch.cfg') : '',
    savefileDirectory: at('saves'),
    savestateDirectory: at('states'),
    systemDirectory: c.systemFolder == null ? null : at(c.systemFolder!),
    sortSavefilesByCore: c.byCore,
    sortSavefilesByContent: c.byContent,
    sortSavestatesByCore: c.byCore,
    sortSavestatesByContent: c.byContent,
    settingsRead: c.read,
    hasSortSavefilesByCore: c.read && c.hasSortKeys,
    hasSortSavestatesByCore: c.read && c.hasSortKeys,
    savefilesInContentDir: c.savesInContent,
  );

  /// Puts [c]'s settings, folders and files in place, and records what it
  /// says was synced, for both sides.
  Future<SyncRecordStore> arrange(_Case c, SyncConnection connection) async {
    RetroArchConfigService().debugSetConfig(configOf(c));
    for (final MapEntry(:key, :value) in c.overrides.entries) {
      File(at('config/$key'))
        ..createSync(recursive: true)
        ..writeAsStringSync('${value.replaceAll('{saves}', at('saves'))}\n');
    }
    for (final folder in c.folders) {
      Directory(at(folder)).createSync(recursive: true);
    }
    for (final MapEntry(:key, :value) in c.custom.entries) {
      await db.execute(
        'INSERT INTO user_custom_save_folders '
        '(system_folder_name, emulator_slug, folder_path) VALUES (?, ?, ?)',
        [c.system, key, at(value)],
      );
    }
    final store = MemorySyncRecordStore();
    for (final f in c.files) {
      final file = File(at(f.path))
        ..createSync(recursive: true)
        ..writeAsStringSync(f.path);
      file.setLastModifiedSync(DateTime.now().subtract(Duration(hours: f.age)));
      if (f.synced != true) continue;
      final hash = md5
          .convert((f.changed ? 'as it was' : f.path).codeUnits)
          .toString();
      final stat = file.statSync();
      await SyncRepository.saveSyncState(
        RomMSyncProvider.kProviderId,
        file.path,
        stat.modified.millisecondsSinceEpoch,
        DateTime.now().millisecondsSinceEpoch,
        stat.size,
        fileHash: hash,
      );
      final item = (await store.createItem(file.path) as SyncItemOne).item;
      await store.saveRemote(
        connection,
        SyncRemote(itemId: item.id, provider: SyncRemote.romm, baseHash: hash),
      );
    }
    return store;
  }

  /// What the layout does: the files it takes for the game's saves, and
  /// where the server's copy goes.
  Future<Object?> byLayout(_Case c) async {
    final connection = SyncConnection.romm();
    final store = await arrange(c, connection);
    final layout = await SaveLayoutGatherer(
      store: store,
      connection: connection,
      foldersIgnoreCase: c.ignoreCase,
      retroArchConfig: () async => configOf(c),
      launchEmulatorId: (_, _) async => c.launch,
    ).gather(gameOf(c.system));
    expect(layout.gap, isNot(SaveLayoutGap.couldNotTell));
    final facts = layout.facts;
    final found = <LocalSaveCandidate<String>>[];
    final seen = <String>{};
    for (final folder in layout.folders) {
      final scan = await IoLocalFileFacts().scan(
        folder.path,
        recursive: folder.recursive,
      );
      for (final f in scan.files) {
        final file = layout.saveFileOf(f.path);
        if (file == null || !seen.add(f.path)) continue;
        found.add(
          LocalSaveCandidate(file, f.path, reads: layout.readsOf(f.path)),
        );
      }
    }
    final server = c.server;
    final wanted = server == null
        ? null
        : identifySave(
            SaveFile(
              '${server.contains('.state') ? 'states' : 'saves'}/$server',
              folderEmulator:
                  facts.launch is LaunchStandalone && !server.contains('.state')
                  ? c.launch
                  : null,
            ),
            system: c.system,
            games: facts.library,
          );
    final pairing = pairGameSaves<String>(
      system: c.system,
      library: facts.library,
      game: facts.game.key,
      localFiles: found,
      localComplete: true,
      listings: const [],
      recorded: [?wanted],
    );
    if (wanted == null) {
      return {
        for (final pair in pairing.pairs)
          if (pair.local case LocalActive(:final handle)) shown(handle),
      };
    }
    final path = switch (pairing[wanted]!.local) {
      LocalActive(:final handle) => handle,
      LocalNone() => layout.newSavePath(wanted),
      LocalUnsettled() => _leftAlone,
    };
    return path == null || path == _leftAlone ? path : shown(path);
  }

  /// What today's RomM sync does with the same disk.
  Future<Object?> byToday(_Case c) async {
    RomMSyncProvider.debugFoldersIgnoreCase = c.ignoreCase;
    final server = c.server;
    final romm = _Server();
    if (server != null) {
      romm.assets.add(
        RommAsset(
          id: 1,
          romId: 1,
          fileName: server,
          fileSizeBytes: 3,
          isState: server.contains('.state'),
          updatedAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
          downloadPath: 'x',
        ),
      );
    }
    final emulators = await EmulatorRepository.getEmulatorsForSystemCurrentOs(
      c.system,
    );
    final custom = {for (final e in c.custom.entries) e.key: at(e.value)};
    final launch = c.launch;
    final provider = RomMSyncProvider(
      _Browse(romm),
      NeoSyncProvider(NeoSyncService()),
      autoSweep: false,
      standaloneSaveFolder: (_) async => launch == null
          ? (standalone: false, folder: null)
          : standaloneSaveFolderFor(
              uniqueId: launch,
              emulators: emulators,
              folders: custom,
            ),
      launchCoreFolder: (_) async => launch == null
          ? null
          : RomMSyncProvider.launchCoreFolderFor(
              uniqueId: launch,
              emulators: emulators,
            ),
    );
    final game = gameOf(c.system);
    if (server == null) {
      await provider.syncGameSavesAfterClose(game);
      return romm.sent;
    }
    await provider.syncGameSavesBeforeLaunch(
      game,
      deadline: SyncDeadline(const Duration(minutes: 1)),
    );
    final written = [
      for (final f in tmp.listSync(recursive: true).whereType<File>())
        if (f.readAsStringSync() == 'NEW') shown(f.path),
    ];
    return written.isEmpty ? null : (written..sort()).join(' and ');
  }

  for (final c in _cases) {
    test('${c.name}${c.why == null ? '' : ' (differs)'}', () async {
      expect(
        c.why == null,
        identical(c.layout, c.today),
        reason: 'a difference needs its reason',
      );
      // The layout only reads, so it goes first.
      expect(await byLayout(c), c.layout, reason: 'the layout');
      expect(await byToday(c), c.today, reason: 'today');
    });
  }

  // The files today's NeoSync finder takes for the game, among which it
  // pairs by path, against the one the layout takes.
  group('NeoSync\'s finder, against the layout', () {
    for (final (name, found) in [
      ('a root save goes up', {'saves/Game.srm'}),
      (
        'another content folder\'s namesake doesn\'t go up',
        {'saves/nes/Game.srm'},
      ),
      ('content sorting, a root copy alone', {'saves/Game.srm'}),
      (
        'sorting off, a namesake in another system\'s folder',
        {'saves/nes/Game.srm'},
      ),
      (
        'a standalone emulator with no folder, a copy in RetroArch\'s',
        {'saves/Mcd001.ps2'},
      ),
      (
        'a RetroArch game, a save in a standalone emulator\'s folder',
        {'sa/Game.srm'},
      ),
      (
        'the card folder\'s card goes up, not a copy elsewhere',
        {'system/pcsx2/memcards/Mcd001.ps2', 'saves/Mcd001.ps2'},
      ),
      (
        'a save in the folder our wrong name made, going up',
        {'saves/PCSX ReARMed/Game.srm'},
      ),
    ]) {
      test(name, () async {
        final c = _cases.singleWhere((c) => c.name == name);
        final layout = await byLayout(c) as Set<String>;
        expect(layout, c.layout);
        expect(found, containsAll(layout));
        final files = await NeoSyncProvider(NeoSyncService())
            .locateGameSaveFiles(gameOf(c.system));
        expect({for (final f in files) shown(f.filePath)}, found);
      });
    }
  });

  // NeoSync places a row by the path the uploading device filed it under;
  // the layout by this device's settings.
  group('a NeoSync row, against the layout', () {
    Future<List<String>> neoSyncPlaces(
      String system,
      String filePath, {
      String type = 'save',
      String? emulator,
    }) async => [
      for (final path
          in await NeoSyncProvider(NeoSyncService())
              .resolveCloudFileToLocalPath(
                gameOf(system),
                NeoSyncFile(
                  id: '1',
                  fileName: p.posix.basename(filePath),
                  filePath: filePath,
                  fileSize: 1,
                  gameName: 'Game',
                  uploadedAt: DateTime.now(),
                  userId: 'u',
                  type: type,
                  emulator: emulator,
                ),
              ))
        shown(path),
    ];

    for (final (name, c, cloudPath, neoSync) in [
      (
        'FBNeo, sorted alike',
        _cases.singleWhere((c) => c.name == 'an FBNeo save, core sorting'),
        'FinalBurn Neo/fbneo/Game.fs',
        'saves/FinalBurn Neo/fbneo/Game.fs',
      ),
      (
        'FBNeo, unsorted alike',
        _cases.singleWhere((c) => c.name == 'an FBNeo save, no sorting'),
        'fbneo/Game.fs',
        'saves/fbneo/Game.fs',
      ),
      (
        'a card, core set up',
        _cases.singleWhere((c) => c.name == 'a PS2 card, core set up'),
        'PS2/Mcd001.ps2',
        'system/pcsx2/memcards/Mcd001.ps2',
      ),
    ]) {
      test('$name: the same place', () async {
        expect(await byLayout(c), neoSync);
        expect(await neoSyncPlaces(c.system, cloudPath), [neoSync]);
      });
    }

    for (final (name, c, cloudPath, neoSync) in [
      (
        'sorted by another device ($_launchDecides)',
        _cases.singleWhere((c) => c.name == 'no sorting'),
        'Snes9x/Game.srm',
        'saves/Snes9x/Game.srm',
      ),
      (
        'a card, core not set up ($_launchDecides)',
        _cases.singleWhere((c) => c.name == 'a PS2 card, core not set up'),
        'PS2/Mcd001.ps2',
        'saves/PS2/Mcd001.ps2',
      ),
    ]) {
      test('$name: differs', () async {
        expect(await byLayout(c), c.layout);
        expect(c.layout, isNot(neoSync));
        expect(await neoSyncPlaces(c.system, cloudPath), [neoSync]);
      });
    }
  });
}
